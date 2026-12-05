#!/usr/bin/env python3
"""Instrument direct generated calls inside one recompiled guest function."""

from __future__ import annotations

import argparse
import re
from pathlib import Path


def instrument(source_path: Path, function_name: str) -> int:
    source = source_path.read_text(encoding="utf-8")
    marker = f"MP7_CALL_TRACE_BEGIN_{function_name}"
    if marker in source:
        return 0

    signature = f"void {function_name}(PPCContext* ctx, Memory* mem) {{"
    start = source.find(signature)
    if start < 0:
        raise RuntimeError(f"Function definition not found: {function_name}")

    # Generated functions end immediately before the next address-comment banner.
    end_match = re.search(r"\n}\s*\n\s*// ---- (?:fn|func)_", source[start + len(signature):])
    if not end_match:
        raise RuntimeError(f"Could not locate end of function: {function_name}")
    body_start = start
    body_end = start + len(signature) + end_match.start() + 2
    body = source[body_start:body_end]

    call_pattern = re.compile(
        r"(?m)^(?P<indent>[ \t]*)ctx->lr = (?P<lr>0x[0-9A-Fa-f]+u); "
        r"(?P<callee>[A-Za-z_]\w*)\(ctx, mem\); // bl\s*$"
    )
    matches = list(call_pattern.finditer(body))
    if not matches:
        raise RuntimeError(f"No direct calls found in {function_name}")

    pieces: list[str] = []
    cursor = 0
    for match in matches:
        pieces.append(body[cursor:match.start()])
        indent = match.group("indent")
        lr = match.group("lr").removesuffix("u")
        callee = match.group("callee")
        pieces.append(
            f'{indent}std::fprintf(stderr, "[MP7 resource trace] before {callee} '
            f'LR={lr} r3=%08X r4=%08X r5=%08X r6=%08X\\n", '
            f'ctx->r[3], ctx->r[4], ctx->r[5], ctx->r[6]);\n'
            f'{indent}std::fflush(stderr);\n'
        )
        pieces.append(body[match.start():match.end()])
        pieces.append(
            f'\n{indent}std::fprintf(stderr, "[MP7 resource trace] after {callee} '
            f'r3=%08X\\n", ctx->r[3]);\n'
            f'{indent}std::fflush(stderr);'
        )
        cursor = match.end()
    pieces.append(body[cursor:])
    patched_body = "".join(pieces)
    patched_body = patched_body.replace(
        signature,
        signature
        + f'\n    // {marker}\n'
        + f'    std::fprintf(stderr, "[MP7 resource trace] entered {function_name} '
          'r3=%08X r4=%08X\\n", ctx->r[3], ctx->r[4]);\n'
        + '    std::fflush(stderr);',
        1,
    )
    closing = patched_body.rfind("\n}")
    if closing < 0:
        raise RuntimeError(f"Could not find closing brace for {function_name}")
    patched_body = (
        patched_body[:closing]
        + f'\n    std::fprintf(stderr, "[MP7 resource trace] returned {function_name} '
          'r3=%08X\\n", ctx->r[3]);\\n'
        + '    std::fflush(stderr);'
        + patched_body[closing:]
    )
    if "#include <cstdio>" not in source:
        include_match = re.search(r"(?m)^#include .+$", source)
        if not include_match:
            raise RuntimeError("No include directive found for adding <cstdio>")
        source = (
            source[:include_match.start()]
            + "#include <cstdio>\n"
            + source[include_match.start():]
        )
        # The include shifts offsets only before the function; recompute.
        start = source.find(signature)
        end_match = re.search(r"\n}\s*\n\s*// ---- (?:fn|func)_", source[start + len(signature):])
        body_end = start + len(signature) + end_match.start() + 2

    source = source[:start] + patched_body + source[body_end:]
    source_path.write_text(source, encoding="utf-8", newline="")
    return len(matches)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--function", required=True)
    args = parser.parse_args()
    count = instrument(args.source, args.function)
    print(f"Instrumented {count} direct calls in {args.function}: {args.source}")


if __name__ == "__main__":
    main()
