#!/usr/bin/env python3
"""Instrument direct calls and optional guest C-string input in generated PPC code."""

from __future__ import annotations

import argparse
import re
from pathlib import Path


def locate_source(source_dir: Path, function_name: str) -> Path:
    signature = f"void {function_name}(PPCContext* ctx, Memory* mem) {{"
    matches = [p for p in source_dir.glob("recomp_*.cpp") if signature in p.read_text(encoding="utf-8")]
    if len(matches) != 1:
        raise RuntimeError(
            f"Expected exactly one generated source for {function_name}, found {len(matches)}"
        )
    return matches[0]


def instrument(
    source_path: Path,
    function_name: str,
    log_cstr_reg: int | None = None,
    log_indirect: bool = False,
    log_context_restore: bool = False,
) -> int:
    source = source_path.read_text(encoding="utf-8")
    marker = f"MP7_CALL_TRACE_BEGIN_{function_name}"
    if marker in source:
        return 0

    signature = f"void {function_name}(PPCContext* ctx, Memory* mem) {{"
    start = source.find(signature)
    if start < 0:
        raise RuntimeError(f"Function definition not found: {function_name}")

    end_match = re.search(r"\n}\s*\n\s*// ---- (?:fn|func)_", source[start + len(signature):])
    if not end_match:
        raise RuntimeError(f"Could not locate end of function: {function_name}")
    body_end = start + len(signature) + end_match.start() + 2
    body = source[start:body_end]

    call_pattern = re.compile(
        r"(?m)^(?P<indent>[ \t]*)ctx->lr = (?P<lr>0x[0-9A-Fa-f]+u); "
        r"(?P<callee>[A-Za-z_]\w*)\(ctx, mem\); // bl[ \t]*$"
    )
    matches = list(call_pattern.finditer(body))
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

    if log_context_restore:
        if function_name != "func_8000B7A0":
            raise RuntimeError("--log-context-restore is only supported for func_8000B7A0")
        restore_lr_line = "    ctx->lr = ctx->r[5];"
        if restore_lr_line not in patched_body:
            raise RuntimeError("Could not find the saved-LR restore in func_8000B7A0")
        restore_lr_probe = (
            restore_lr_line + "\n" +
            '    if (_mp7_context_trace) {\n'
            '        std::fprintf(stderr, "[MP7 context restore] loaded context=%08X target_lr=%08X saved_cr=%08X saved_sp=%08X saved_r2=%08X saved_r13=%08X flag=%08X\\n",\n'
            '                     _mp7_context_ptr, ctx->lr, mem->read32(_mp7_context_ptr + 4),\n'
            '                     mem->read32(_mp7_context_ptr + 8), mem->read32(_mp7_context_ptr + 12),\n'
            '                     mem->read32(_mp7_context_ptr + 20), ctx->r[4]);\n'
            '        std::fflush(stderr);\n'
            '    }'
        )
        patched_body = patched_body.replace(restore_lr_line, restore_lr_probe, 1)
        branch_line = "    if (!ctx->get_cr_bit(2)) return; // bclr bf cr2"
        if branch_line not in patched_body:
            raise RuntimeError("Could not find the conditional bclr in func_8000B7A0")
        branch_probe = (
            "    if (!ctx->get_cr_bit(2)) {\n"
            '        if (_mp7_context_trace) {\n'
            '            std::fprintf(stderr, "[MP7 context restore] branch=taken target_lr=%08X restored_sp=%08X restored_r13=%08X cr=%08X r3=%08X r4=%08X\\n",\n'
            '                         ctx->lr, ctx->r[1], ctx->r[13], ctx->cr, ctx->r[3], ctx->r[4]);\n'
            '            std::fflush(stderr);\n'
            '        }\n'
            "        return; // bclr bf cr2\n"
            "    }\n"
            '    if (_mp7_context_trace) {\n'
            '        std::fprintf(stderr, "[MP7 context restore] branch=not-taken target_lr=%08X restored_sp=%08X restored_r13=%08X cr=%08X r3=%08X r4=%08X\\n",\n'
            '                     ctx->lr, ctx->r[1], ctx->r[13], ctx->cr, ctx->r[3], ctx->r[4]);\n'
            '        std::fflush(stderr);\n'
            "    }"
        )
        patched_body = patched_body.replace(branch_line, branch_probe, 1)

    # Indirect calls use a callback target loaded from guest memory. Trace the
    # exact target and whether control returns from it without changing PPC state.
    if log_indirect:
        indirect_pattern = re.compile(
            r"(?m)^(?P<indent>[ \t]*)\{ uint32_t (?P<target>[A-Za-z_]\w*) = ctx->lr; "
            r"ctx->lr = (?P<lr>0x[0-9A-Fa-f]+u); "
            r"CALL_INDIRECT\((?P=target), ctx, mem\); \} // blrl[ \t]*$"
        )
        indirect_matches = list(indirect_pattern.finditer(patched_body))
        if not indirect_matches:
            raise RuntimeError(
                f"No generated indirect-call site found to trace in {function_name}"
            )
        for match in reversed(indirect_matches):
            indent = match.group("indent")
            target = match.group("target")
            return_lr = match.group("lr")
            replacement = (
                f"{indent}{{ uint32_t {target} = ctx->lr;\n"
                f'{indent}    std::fprintf(stderr, "[MP7 indirect trace] {function_name} '
                f'before target=%08X return_lr={return_lr} r1=%08X r3=%08X r4=%08X r5=%08X r6=%08X\\n", '
                f"{target}, ctx->r[1], ctx->r[3], ctx->r[4], ctx->r[5], ctx->r[6]);\n"
                f"{indent}    std::fflush(stderr);\n"
                f"{indent}    ctx->lr = {return_lr}; CALL_INDIRECT({target}, ctx, mem);\n"
                f'{indent}    std::fprintf(stderr, "[MP7 indirect trace] {function_name} '
                f'after target=%08X r1=%08X r3=%08X r4=%08X r5=%08X r6=%08X\\n", '
                f"{target}, ctx->r[1], ctx->r[3], ctx->r[4], ctx->r[5], ctx->r[6]);\n"
                f"{indent}    std::fflush(stderr);\n"
                f"{indent}}} // blrl"
            )
            patched_body = (
                patched_body[:match.start()]
                + replacement
                + patched_body[match.end():]
            )

    if log_context_restore:
        entry_lines = [
            "    // MP7_CONTEXT_RESTORE_TRACE",
            "    static std::atomic<unsigned> _mp7_context_trace_count{0};",
            "    const bool _mp7_context_trace = _mp7_context_trace_count.fetch_add(1, std::memory_order_relaxed) < 128;",
            "    const uint32_t _mp7_context_ptr = ctx->r[3];",
            '    if (_mp7_context_trace) {',
            '        std::fprintf(stderr, "[MP7 context restore] enter context=%08X caller_lr=%08X caller_sp=%08X flag=%08X caller_r13=%08X cr=%08X\\n",',
            '                     _mp7_context_ptr, ctx->lr, ctx->r[1], ctx->r[4], ctx->r[13], ctx->cr);',
            "        std::fflush(stderr);",
            "    }",
        ]
    else:
        entry_lines = [
            f"    // {marker}",
            f'    std::fprintf(stderr, "[MP7 parser trace] entered {function_name} '
            'r1=%08X r3=%08X r4=%08X r5=%08X r6=%08X\\n", '
            'ctx->r[1], ctx->r[3], ctx->r[4], ctx->r[5], ctx->r[6]);',
            "    std::fflush(stderr);",
        ]
    if log_cstr_reg is not None:
        entry_lines.extend([
            f'    std::fprintf(stderr, "[MP7 parser trace] arg{log_cstr_reg} bytes=");',
            f"    for (uint32_t _mp7_i = 0; _mp7_i < 128; ++_mp7_i) {{",
            f"        const uint32_t _mp7_byte = MEM_READ8(ctx->r[{log_cstr_reg}] + _mp7_i);",
            '        std::fprintf(stderr, "%02X", static_cast<unsigned>(_mp7_byte));',
            "        if (_mp7_byte == 0) break;",
            "    }",
            '    std::fprintf(stderr, "\\n");',
            "    std::fflush(stderr);",
        ])
    entry = "\n".join(entry_lines) + "\n"
    patched_body = patched_body.replace(signature, signature + "\n" + entry, 1)

    # Log each normal generated return, preserving its original register result.
    return_pattern = re.compile(r"(?m)^(?P<indent>[ \t]*)return;[ \t]*$")
    return_matches = list(return_pattern.finditer(patched_body))
    for return_index, match in reversed(list(enumerate(return_matches, start=1))):
        indent = match.group("indent")
        log = (
            f'{indent}std::fprintf(stderr, "[MP7 parser trace] {function_name} '
            f'return#{return_index} r3=%08X\\n", ctx->r[3]);\n'
            f'{indent}std::fflush(stderr);\n'
        )
        patched_body = patched_body[:match.start()] + log + patched_body[match.start():]

    includes_to_add = []
    if "#include <cstdio>" not in source:
        includes_to_add.append("#include <cstdio>")
    if log_context_restore and "#include <atomic>" not in source:
        includes_to_add.append("#include <atomic>")
    if includes_to_add:
        include_match = re.search(r"(?m)^#include .+$", source)
        if not include_match:
            raise RuntimeError("No include directive found for adding trace headers")
        source = source[:include_match.start()] + "\n".join(includes_to_add) + "\n" + source[include_match.start():]
        start = source.find(signature)
        end_match = re.search(r"\n}\s*\n\s*// ---- (?:fn|func)_", source[start + len(signature):])
        body_end = start + len(signature) + end_match.start() + 2

    source = source[:start] + patched_body + source[body_end:]
    source_path.write_text(source, encoding="utf-8", newline="")
    return len(matches)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", type=Path)
    parser.add_argument("--source-dir", type=Path)
    parser.add_argument("--function", required=True)
    parser.add_argument("--log-cstr-reg", type=int)
    parser.add_argument(
        "--log-indirect",
        action="store_true",
        help="trace generated CALL_INDIRECT targets and returns",
    )
    parser.add_argument(
        "--log-context-restore",
        action="store_true",
        help="trace the restored LR and conditional bclr in func_8000B7A0",
    )
    args = parser.parse_args()

    if args.source is None and args.source_dir is None:
        parser.error("one of --source or --source-dir is required")
    source_path = args.source or locate_source(args.source_dir, args.function)
    count = instrument(
        source_path,
        args.function,
        args.log_cstr_reg,
        args.log_indirect,
        args.log_context_restore,
    )
    print(f"Instrumented {count} direct calls in {args.function}: {source_path}")
    print(f"SOURCE_PATH={source_path}")


if __name__ == "__main__":
    main()
