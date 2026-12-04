#!/usr/bin/env python3
"""Create deterministic, size-balanced source manifests for parallel CI jobs."""
from __future__ import annotations

import argparse
import heapq
import sys
from pathlib import Path


def discover(root: Path) -> tuple[list[Path], list[Path]]:
    dol = sorted(root.glob("recomp_[0-9]*.cpp"), key=lambda p: p.name.casefold())
    registration = root / "recomp_register.cpp"
    rel = sorted(root.glob("rel_*.cpp"), key=lambda p: p.name.casefold())
    if not dol:
        raise RuntimeError(f"No recomp_####.cpp files found under {root}")
    if not registration.is_file():
        raise RuntimeError(f"Missing required generated registration file: {registration}")
    if not rel:
        raise RuntimeError(f"No rel_*.cpp files found under {root}")
    dol.append(registration)
    return dol, rel


def make_rel_groups(rel: list[Path], count: int) -> list[list[Path]]:
    buckets: list[list[Path]] = [[] for _ in range(count)]
    heap: list[tuple[int, int]] = [(0, i) for i in range(count)]
    heapq.heapify(heap)
    for path in sorted(rel, key=lambda p: (-p.stat().st_size, p.name.casefold())):
        current_bytes, index = heapq.heappop(heap)
        buckets[index].append(path)
        heapq.heappush(heap, (current_bytes + path.stat().st_size, index))
    return buckets


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--group", required=True, help="dol or rel-N (zero-based)")
    parser.add_argument("--rel-groups", type=int, default=8)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if args.rel_groups < 1 or args.rel_groups > 16:
        parser.error("--rel-groups must be between 1 and 16")
    root = args.root.resolve()
    if not root.is_dir():
        parser.error(f"source directory does not exist: {root}")
    try:
        dol, rel = discover(root)
        rel_groups = make_rel_groups(rel, args.rel_groups)
        if args.group == "dol":
            selected = dol
        elif args.group.startswith("rel-"):
            try:
                index = int(args.group[4:])
            except ValueError:
                parser.error("REL group must be rel-N")
            if index < 0 or index >= args.rel_groups:
                parser.error(f"REL group index must be 0..{args.rel_groups - 1}")
            selected = rel_groups[index]
        else:
            parser.error("--group must be dol or rel-N")
        if not selected:
            raise RuntimeError(f"Selected group {args.group} is empty")
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(
            "".join(p.as_posix() + "\n" for p in selected),
            encoding="utf-8",
            newline="\n",
        )
        group_bytes = sum(p.stat().st_size for p in selected)
        print(
            f"Group {args.group}: {len(selected)} source files, "
            f"{group_bytes:,} bytes ({group_bytes / 1024 / 1024:.2f} MiB)"
        )
        if args.group == "dol":
            print("Included DOL recomp_register.cpp exactly once.")
        else:
            print("REL load balance:")
            for i, bucket in enumerate(rel_groups):
                size = sum(p.stat().st_size for p in bucket)
                largest = max(bucket, key=lambda p: p.stat().st_size)
                print(
                    f"  rel-{i}: {len(bucket):3d} files, {size / 1024 / 1024:7.2f} MiB, "
                    f"largest {largest.name} ({largest.stat().st_size / 1024 / 1024:.2f} MiB)"
                )
        return 0
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
