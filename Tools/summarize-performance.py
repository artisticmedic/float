#!/usr/bin/env python3
"""Summarize Flotilla stage timings and opening outcomes from a unified-log stream.

Record a log while you use the app, then summarize it:

    /usr/bin/log stream --level info --style compact \
      --predicate 'subsystem == "com.timgailey.flotilla"' > flotilla.log
    python3 Tools/summarize-performance.py flotilla.log
"""

import argparse
from collections import defaultdict
from dataclasses import dataclass, field
import math
from pathlib import Path
import re
import statistics


@dataclass
class Stage:
    completed: list[float] = field(default_factory=list)
    cancelled: int = 0
    failed: int = 0
    skipped: int = 0


@dataclass
class Summary:
    stages: dict[str, Stage]
    sources: dict[str, list[float]]
    reached: int = 0
    presented: int = 0
    abandoned: int = 0
    pending: int = 0
    unpaired: int = 0
    unscoped: int = 0


def parse_log(lines):
    stages = {name: Stage() for name in [
        "Summon to panel ordered", "Summon to show returned", "Fleet AX enumeration",
        "Lane attribution", "Thumbnail cache paint", "Capture pass",
    ]}
    summary = Summary(stages, defaultdict(list))
    openings = defaultdict(list)
    day_offset = 0
    previous_time = 0
    for line in lines:
        clock = re.search(r"(\d{2}):(\d{2}):(\d{2}\.\d+)", line)
        timestamp = None
        if clock:
            hours, minutes, seconds = clock.groups()
            wall_time = int(hours) * 3600 + int(minutes) * 60 + float(seconds)
            if previous_time - wall_time > 12 * 3600:
                day_offset += 24 * 3600
            previous_time = wall_time
            timestamp = wall_time + day_offset
        process = re.search(r"Flotilla\[(\d+)[:\]]", line)
        process = process.group(1) if process else "unknown"
        request = re.search(r"\brequest=(\S+)", line)
        request = request.group(1) if request else None
        source = re.search(r"\bsource=(\S+)", line)
        source = source.group(1) if source else "unknown"

        if "summon reached" in line:
            summary.reached += 1
            openings[process].append((request, timestamp, source))
        elif "overlay shown" in line or "overlay show skipped" in line:
            queue = openings[process]
            index = next((i for i, opening in enumerate(queue) if opening[0] == request), None) if request else (0 if queue else None)
            opening = queue.pop(index) if index is not None else None
            if "overlay show skipped" in line:
                summary.abandoned += 1
            else:
                summary.presented += 1
                if opening and opening[1] is not None and timestamp is not None:
                    elapsed = (timestamp - opening[1]) * 1000
                    stages["Summon to panel ordered"].completed.append(elapsed)
                    summary.sources[opening[2]].append(elapsed)
                else:
                    summary.unpaired += 1

        elapsed = re.search(r"elapsed=([\d.]+)ms", line)
        if "capture pass skipped" in line:
            stages["Capture pass"].skipped += 1
        if not elapsed:
            continue
        value = float(elapsed.group(1))
        if "summon ready" in line:
            stages["Summon to show returned"].completed.append(value)
        elif "enumerate —" in line:
            if "scope=fleet" in line:
                stages["Fleet AX enumeration"].completed.append(value)
            elif "scope=pid" not in line:
                summary.unscoped += 1
        elif "lane attribution cancelled" in line:
            stages["Lane attribution"].cancelled += 1
        elif "lane attribution unavailable" in line:
            stages["Lane attribution"].failed += 1
        elif "lane attribution —" in line:
            stages["Lane attribution"].completed.append(value)
        elif "thumbnail cache ready" in line:
            stages["Thumbnail cache paint"].completed.append(value)
        elif "thumbnail pass cancelled" in line:
            stages["Capture pass"].cancelled += 1
        elif "thumbnail pass failed" in line:
            stages["Capture pass"].failed += 1
        elif "thumbnail pass finished" in line:
            stages["Capture pass"].completed.append(value)
    summary.pending = sum(len(queue) for queue in openings.values())
    return summary


def percentiles(values):
    ordered = sorted(values)
    return statistics.median(ordered), ordered[math.ceil(0.95 * len(ordered)) - 1], ordered[-1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    args = parser.parse_args()
    summary = parse_log(args.log.read_text().splitlines())
    print(f"Openings: reached={summary.reached} presented={summary.presented} abandoned={summary.abandoned} pending={summary.pending} unpaired={summary.unpaired}")
    print("Completed-only timings; cancellation/failure durations are excluded from percentiles.")
    print("Stage                          done cancel failed skip    p50 ms    p95 ms    max ms")
    for name, stage in summary.stages.items():
        counts = f"{len(stage.completed):4} {stage.cancelled:6} {stage.failed:6} {stage.skipped:4}"
        if stage.completed:
            p50, p95, maximum = percentiles(stage.completed)
            print(f"{name:30} {counts} {p50:9.1f} {p95:9.1f} {maximum:9.1f}")
        else:
            print(f"{name:30} {counts} n=0 (no completed samples logged)")
    if summary.sources:
        print("\nOpening times by source (summon reached to panel ordered):")
        for source, values in sorted(summary.sources.items()):
            p50, p95, maximum = percentiles(values)
            print(f"{source}: n={len(values)} p50={p50:.1f}ms p95={p95:.1f}ms max={maximum:.1f}ms")
    if summary.unscoped:
        print(f"\nIgnored {summary.unscoped} enumeration samples without fleet/pid scope (older build).")


if __name__ == "__main__":
    main()
