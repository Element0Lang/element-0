#!/usr/bin/env python3
"""Run Element 0 benchmarks, write JSON/Markdown reports, and compare baselines."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import subprocess
import sys
from pathlib import Path


def git_info() -> tuple[str, str]:
    def run_git(*args: str) -> str:
        try:
            res = subprocess.run(
                ["git", *args],
                check=True,
                capture_output=True,
                text=True,
            )
            return res.stdout.strip()
        except (OSError, subprocess.CalledProcessError):
            return "unknown"

    return run_git("rev-parse", "--short", "HEAD"), run_git(
        "rev-parse", "--abbrev-ref", "HEAD"
    )


def parse_bench_json(stderr: str, path: Path) -> dict:
    for line in reversed(stderr.splitlines()):
        stripped = line.strip()
        if stripped.startswith("{") and stripped.endswith("}"):
            return json.loads(stripped)
    raise ValueError(f"no JSON metrics found in stderr for {path}:\n{stderr}")


def ensure_parent(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)


def render_markdown(report: dict) -> str:
    lines = [
        "### Benchmark Results",
        "",
        f"Commit `{report['commit']}` on `{report['branch']}`, {report['iters']} iterations per benchmark.",
        "",
        "| Benchmark | Best (ms) | Median (ms) | P95 (ms) | Worst (ms) | GC Collections | Heap Used (bytes) |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for b in report["benchmarks"]:
        lines.append(
            f"| {b['name']} | {b['best_ms']:.3f} | {b['median_ms']:.3f} | "
            f"{b['p95_ms']:.3f} | {b['worst_ms']:.3f} | {b['gc_collections']} | "
            f"{b['heap_bytes_used']} |"
        )
    lines.append("")
    return "\n".join(lines)


def print_summary_table(benchmarks: list[dict]) -> None:
    name_w = max([len("Benchmark"), *(len(b["name"]) for b in benchmarks)])
    header = (
        f"{'Benchmark':<{name_w}}  {'Best (ms)':>10}  {'Median (ms)':>11}  "
        f"{'P95 (ms)':>9}  {'Worst (ms)':>10}  {'GC':>4}  {'Heap (bytes)':>12}"
    )
    print(header)
    print("-" * len(header))
    for b in benchmarks:
        print(
            f"{b['name']:<{name_w}}  {b['best_ms']:>10.3f}  {b['median_ms']:>11.3f}  "
            f"{b['p95_ms']:>9.3f}  {b['worst_ms']:>10.3f}  {b['gc_collections']:>4}  "
            f"{b['heap_bytes_used']:>12}"
        )


def compare_reports(
    baseline_path: Path,
    current_benchmarks: list[dict],
    threshold_pct: float,
    min_delta_ms: float,
) -> tuple[bool, list[str]]:
    baseline_data = json.loads(baseline_path.read_text(encoding="utf-8"))
    baseline_map = {b["name"]: b for b in baseline_data.get("benchmarks", [])}

    regressions: list[str] = []
    rows: list[tuple[str, float, float, float, float, str]] = []
    for cur in current_benchmarks:
        name = cur["name"]
        base = baseline_map.get(name)
        if base is None:
            continue
        base_ms = float(base["median_ms"])
        cur_ms = float(cur["median_ms"])
        delta_ms = cur_ms - base_ms
        pct = (delta_ms / base_ms * 100.0) if base_ms > 0 else 0.0
        status = "ok"
        if pct > threshold_pct and delta_ms >= min_delta_ms:
            status = "REGRESSION"
            regressions.append(name)
        rows.append((name, base_ms, cur_ms, delta_ms, pct, status))

    if not rows:
        print("\nNo matching benchmarks found in baseline.")
        return False, regressions

    name_w = max([len("Benchmark"), *(len(r[0]) for r in rows)])
    print("\nComparison against baseline:")
    header = (
        f"{'Benchmark':<{name_w}}  {'Baseline':>10}  {'Current':>10}  "
        f"{'Delta (ms)':>10}  {'Delta (%)':>9}  Status"
    )
    print(header)
    print("-" * len(header))
    for name, base_ms, cur_ms, delta_ms, pct, status in rows:
        print(
            f"{name:<{name_w}}  {base_ms:>10.3f}  {cur_ms:>10.3f}  "
            f"{delta_ms:>+10.3f}  {pct:>+8.1f}%  {status}"
        )

    return bool(regressions), regressions


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Run Element 0 benchmarks and collect structured results."
    )
    parser.add_argument(
        "--bin",
        default="./zig-out/bin/elz-repl",
        help="Path to the elz-repl binary.",
    )
    parser.add_argument(
        "--bench-dir",
        default="benches",
        help="Directory containing bench-*.elz files.",
    )
    parser.add_argument(
        "--iters",
        type=int,
        default=3,
        help="Number of iterations per benchmark.",
    )
    parser.add_argument(
        "--timeout-ms",
        type=int,
        default=10_000,
        help="Per-iteration timeout in milliseconds.",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=None,
        help="Path to write the full JSON report.",
    )
    parser.add_argument(
        "--gh-bench-output",
        type=Path,
        default=None,
        help="Path to write github-action-benchmark customSmallerIsBetter JSON.",
    )
    parser.add_argument(
        "--history",
        type=Path,
        default=None,
        help="Path to a JSONL file where the report line is appended.",
    )
    parser.add_argument(
        "--markdown-summary",
        type=Path,
        default=None,
        help="Path to write a Markdown summary table.",
    )
    parser.add_argument(
        "--compare",
        type=Path,
        default=None,
        help="Path to a baseline JSON report for regression checking.",
    )
    parser.add_argument(
        "--threshold",
        type=float,
        default=20.0,
        help="Regression threshold in percent (default 20.0).",
    )
    parser.add_argument(
        "--min-delta-ms",
        type=float,
        default=5.0,
        help="Minimum median increase in milliseconds to flag a regression (default 5.0).",
    )
    parser.add_argument(
        "--no-fail-on-regression",
        action="store_true",
        help="Report regressions without exiting nonzero.",
    )
    args = parser.parse_args()

    if args.iters <= 0:
        print("--iters must be positive.", file=sys.stderr)
        return 2
    if args.timeout_ms <= 0:
        print("--timeout-ms must be positive.", file=sys.stderr)
        return 2

    bench_dir = Path(args.bench_dir)
    bench_files = sorted(bench_dir.glob("bench-*.elz"))
    if not bench_files:
        print(f"No bench-*.elz files found in {bench_dir}.", file=sys.stderr)
        return 1

    benchmarks: list[dict] = []
    for path in bench_files:
        cmd = [
            args.bin,
            "--bench",
            str(args.iters),
            "--bench-json",
            "--bench-timeout-ms",
            str(args.timeout_ms),
            "--file",
            os.fspath(path),
        ]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            print(f"Benchmark {path} failed with exit code {res.returncode}.", file=sys.stderr)
            if res.stdout:
                print(res.stdout, file=sys.stderr)
            if res.stderr:
                print(res.stderr, file=sys.stderr)
            return res.returncode or 1
        benchmarks.append(parse_bench_json(res.stderr, path))

    commit, branch = git_info()
    report = {
        "timestamp": dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
        "commit": commit,
        "branch": branch,
        "iters": args.iters,
        "benchmarks": benchmarks,
    }

    print_summary_table(benchmarks)

    if args.output is not None:
        ensure_parent(args.output)
        args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    if args.gh_bench_output is not None:
        gh_entries = [
            {
                "name": b["name"],
                "unit": "ms",
                "value": b["median_ms"],
                "range": f"{b['best_ms']:.3f}..{b['worst_ms']:.3f}",
                "extra": f"gc_collections={b['gc_collections']} heap_bytes_used={b['heap_bytes_used']}",
            }
            for b in benchmarks
        ]
        ensure_parent(args.gh_bench_output)
        args.gh_bench_output.write_text(json.dumps(gh_entries, indent=2) + "\n", encoding="utf-8")

    if args.history is not None:
        ensure_parent(args.history)
        with args.history.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(report, separators=(",", ":")) + "\n")

    if args.markdown_summary is not None:
        ensure_parent(args.markdown_summary)
        args.markdown_summary.write_text(render_markdown(report), encoding="utf-8")

    if args.compare is not None:
        has_regression, regressions = compare_reports(
            args.compare,
            benchmarks,
            args.threshold,
            args.min_delta_ms,
        )
        if has_regression and not args.no_fail_on_regression:
            print(f"\nRegressions detected: {', '.join(regressions)}", file=sys.stderr)
            return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
