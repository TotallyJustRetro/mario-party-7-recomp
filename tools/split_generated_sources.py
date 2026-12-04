#!/usr/bin/env python3
"""Split oversized generated C++ translation units at function boundaries.

The generated sources are private build inputs. This script runs after they
are extracted and before CMake discovers the source files.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

FUNCTION_RE = re.compile(
    r"^void\\s+[A-Za-z_][A-Za-z0-9_]*\\(PPCContext\\* ctx, Memory\\* mem\\) \\{$",
    re.MULTILINE,
)
NAMESPACE_CLOSE_RE = re.compile(
    r"^}\\s*//\\s*namespace\\s+[A-Za-z_][A-Za-z0-9_]*\\s*$", re.MULTILINE
)


def split_file(path: Path, max_bytes: int) -> bool:
    raw = path.read_bytes()
    if len(raw) <= max_bytes:
        return False

    text = raw.decode("utf-8")
    matches = list(FUNCTION_RE.finditer(text))
    namespace_closes = list(NAMESPACE_CLOSE_RE.finditer(text))
    if len(matches) < 2 or not namespace_closes:
        raise RuntimeError(f"Cannot safely split {path}: expected function definitions and a namespace close")

    close_start = namespace_closes[-1].start()
    if matches[-1].start() >= close_start:
        raise RuntimeError(f"Cannot safely split {path}: namespace close precedes final function")

    prefix = text[:matches[0].start()]
    suffix = text[close_start:]
    prefix_size = len(prefix.encode("utf-8"))
    suffix_size = len(suffix.encode("utf-8"))
    blocks: list[str] = []
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else close_start
        block = text[match.start():end]
        block_size = len(block.encode("utf-8"))
        if block_size + prefix_size + suffix_size > max_bytes:
            raise RuntimeError(
                f"Single function in {path} is too large to fit under {max_bytes} bytes ({block_size} bytes)"
            )
        blocks.append(block)

    chunks: list[list[str]] = []
    current: list[str] = []
    current_bytes = prefix_size + suffix_size
    for block in blocks:
        block_size = len(block.encode("utf-8"))
        if current and current_bytes + block_size > max_bytes:
            chunks.append(current)
            current = []
            current_bytes = prefix_size + suffix_size
        current.append(block)
        current_bytes += block_size
    if current:
        chunks.append(current)

    if len(chunks) < 2:
        return False

    outputs: list[tuple[Path, int]] = []
    for part_index, chunk in enumerate(chunks):
        output = path.with_name(f"{path.stem}_part{part_index:03d}{path.suffix}")
        if output.exists():
            raise RuntimeError(f"Refusing to overwrite existing generated source: {output}")
        content = prefix + "".join(chunk) + suffix
        output.write_text(content, encoding="utf-8", newline="\\n")
        outputs.append((output, len(content.encode("utf-8"))))

    backup = path.with_name(path.name + ".split-original")
    if backup.exists():
        raise RuntimeError(f"Refusing to overwrite existing source backup: {backup}")
    path.rename(backup)

    sizes = ", ".join(f"{p.name}={size / (1024 * 1024):.2f} MiB" for p, size in outputs)
    print(
        f"SPLIT {path.name}: {len(raw) / (1024 * 1024):.2f} MiB, "
        f"{len(matches)} functions -> {len(chunks)} files ({sizes})"
    )
    return True


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True, type=Path, help="Extracted generated source directory")
    parser.add_argument("--max-source-bytes", type=int, default=6 * 1024 * 1024)
    args = parser.parse_args()
    if args.max_source_bytes < 1024 * 1024:
        parser.error("--max-source-bytes must be at least 1 MiB")
    if not args.root.is_dir():
        parser.error(f"generated source directory does not exist: {args.root}")

    candidates = sorted(args.root.glob("recomp_[0-9]*.cpp")) + sorted(args.root.glob("rel_*.cpp"))
    changed = 0
    for path in candidates:
        try:
            changed += split_file(path, args.max_source_bytes)
        except Exception as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return 1
    print(f"Generated-source split pass complete: {changed} original translation units split.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
