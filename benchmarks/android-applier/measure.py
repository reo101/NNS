#!/usr/bin/env python3
"""Compare packaged appliers with host fixtures or read-only Android queries."""

import argparse
import json
import math
import os
import platform
import re
import statistics
import subprocess
import tempfile
import time
from pathlib import Path


def sample(command, env):
    """Measure wall time without a timer process in the timed path."""
    start = time.perf_counter_ns()
    subprocess.run(command, env=env, stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL, check=True)
    return (time.perf_counter_ns() - start) / 1e6


def sample_rss(command, env, timer):
    # Python's fork can give wait4 an inherited RSS floor. Read native time's
    # child measurement instead, in a separate run from the wall-time samples.
    result = subprocess.run([timer, "-v", *command], env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                            text=True, check=True)
    match = re.search(r"(?:Max RSS \(KiB\)|Maximum resident set size \(kbytes\)):\s*(\d+)",
                      result.stderr)
    if match is None:
        raise RuntimeError(f"No RSS in native timer output: {result.stderr}")
    return int(match.group(1))


def summarize(samples, rss_samples):
    elapsed = sorted(samples)
    result = {
        "runs": len(samples),
        "wall_ms_median": round(statistics.median(elapsed), 3),
        "wall_ms_p95": round(elapsed[math.ceil(0.95 * len(elapsed)) - 1], 3),
    }
    if rss_samples:
        result["peak_rss_kib_median"] = statistics.median(rss_samples)
        result["rss_runs"] = len(rss_samples)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--python", required=True, type=Path, help="Packaged Python applier")
    parser.add_argument("--zig", required=True, type=Path, help="Packaged Zig applier")
    parser.add_argument("--runs", default=100, type=int)
    parser.add_argument("--warmup", default=5, type=int)
    parser.add_argument("--shell", default="/bin/sh", help="Shell for the command fixture")
    parser.add_argument("--real-settings", action="store_true",
                        help="Read real Android settings instead of the host fixture (plan only)")
    parser.add_argument("--python-safe-path", action="store_true",
                        help="Control run: omit the script directory from Python's import path")
    parser.add_argument("--rss-time", help="GNU or Toybox time executable for separate RSS runs")
    parser.add_argument("--rss-runs", type=int, default=5)
    args = parser.parse_args()
    if args.runs < 1 or args.warmup < 0 or args.rss_runs < 1:
        parser.error("runs/rss-runs must be positive and warmup must be nonnegative")
    programs = {"python": str(args.python.resolve()), "zig": str(args.zig.resolve())}
    result = {"platform": platform.platform(), "driver_python_version": platform.python_version(),
              "warmup": args.warmup, "programs": programs, "fixture_shell": args.shell,
              "real_settings": args.real_settings,
              "python_safe_path": args.python_safe_path,
              "rss_timer": args.rss_time,
              "scenarios": {}}
    with tempfile.TemporaryDirectory(prefix="nns-applier-measure-") as temporary:
        root = Path(temporary)
        commands = root / "bin"
        commands.mkdir()
        settings = commands / "settings"
        # A shell builtin gives each query a process boundary without Python in the fixture.
        settings.write_text(f"#!{args.shell}\nprintf 'null\\n'\n")
        settings.chmod(0o755)
        env = dict(os.environ)
        if args.python_safe_path:
            env["PYTHONSAFEPATH"] = "1"
        if not args.real_settings:
            env["PATH"] = f"{commands}:{os.environ.get('PATH', '')}"
        for name, count in (("empty-plan", 0), ("raw-settings-plan-20", 20)):
            profile = root / f"{name}.json"
            profile.write_text(json.dumps({
                "schemaVersion": 1,
                "android": {"user": 0, "settings": {"raw": {"system": {
                    f"nns_probe_{index}": index for index in range(count)
                }}}},
            }))
            samples = {key: [] for key in programs}
            # Alternate execution order to limit drift and thermal bias.
            for index in range(args.warmup + args.runs):
                order = list(programs) if index % 2 == 0 else list(reversed(programs))
                for key in order:
                    state = root / f"{name}-{key}-state"
                    command = [programs[key], "plan", "--profile", str(profile),
                               "--state", str(state)]
                    measurement = sample(command, env)
                    if index >= args.warmup:
                        samples[key].append(measurement)
            result["scenarios"][name] = {}
            for key, values in samples.items():
                state = root / f"{name}-{key}-state"
                command = [programs[key], "plan", "--profile", str(profile), "--state", str(state)]
                rss_samples = ([sample_rss(command, env, args.rss_time)
                                for _ in range(args.rss_runs)] if args.rss_time else [])
                result["scenarios"][name][key] = summarize(values, rss_samples)
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
