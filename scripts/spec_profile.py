"""Join Crystal's require graph with per-example times from a single test run."""

import argparse
from collections import defaultdict
import csv
import json
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import sys
import xml.etree.ElementTree as ET


def timings(report, output):
    # Keep example names, failure messages and machine-specific paths out of CI artifacts.
    output.writerow(("file", "line", "seconds"))
    reports = sorted(report.rglob("*.xml")) if report.is_dir() else [report]
    for xml in reports:
        write_cases(xml, output)


def write_cases(xml, output):
    root = Path.cwd()
    for _, case in ET.iterparse(xml):
        if case.tag != "testcase":
            continue
        path = Path(os.path.abspath(case.get("file", "")))
        if root / "spec" not in path.parents:
            case.clear()
            continue
        path = path.relative_to(root)
        output.writerow((path.as_posix(), case.attrib["line"], case.get("time", "")))
        case.clear()


def graph(files):
    # --verbose keeps repeated edges. Without it only the first spec requiring
    # a shared helper would have that helper in its transitive closure.
    names = (json.dumps("./" + p, ensure_ascii=False).replace("#{", "\\#{") for p in files)
    source = "".join(f"require {name}\n" for name in names)
    dot = subprocess.check_output(
        ["crystal", "tool", "dependencies", "--format", "dot", "--verbose",
         "--include", "lib", "--stdin-filename", "spec"], input=source, text=True)
    edges = defaultdict(set)
    for line in dot.splitlines():
        edge = re.match(r'^  ("(?:[^"\\]|\\.)*") -> ("(?:[^"\\]|\\.)*")', line)
        if edge:
            parent, child = map(json.loads, edge.groups())
            if child.startswith(("src/", "spec/", "lib/")):
                edges[parent].add(child)
    return edges


def closure(edges, root):
    seen = {root}
    stack = [root]
    while stack:
        for child in edges.get(stack.pop(), ()):
            if child not in seen:
                seen.add(child)
                stack.append(child)
    seen.remove(root)
    return seen


def report(profiles, output):
    files = sorted(p.as_posix() for p in Path("spec").rglob("*_spec.cr"))
    edges = graph(files)
    times = defaultdict(list)
    for profile in profiles:
        with profile.open(encoding="utf-8", newline="") as stream:
            for row in csv.DictReader(stream, delimiter="\t"):
                if row["seconds"]:
                    times[row["file"]].append(float(row["seconds"]))
    output.writerow(("file", "direct", "transitive", "app_sources", "full_app",
                     "timed_examples", "seconds"))
    for path in files:
        deps = closure(edges, path)
        elapsed = times[path]
        output.writerow((path, len(edges[path]), len(deps),
                         sum(p.startswith("src/") for p in deps), int("src/gori.cr" in deps),
                         len(elapsed), f"{sum(elapsed):.9f}" if elapsed else ""))


def sample_times(profiles):
    samples = defaultdict(list)
    latest = {}
    for path in profiles:
        with path.open(encoding="utf-8", newline="") as stream:
            latest = {r["file"]: r for r in csv.DictReader(stream, delimiter="\t")}
        for name, row in latest.items():
            if row["seconds"]:
                samples[name].append(float(row["seconds"]))
    return latest, samples


def seconds(samples):
    # Let the source size estimate cover short, noisy examples.
    duration = median(samples) if samples else 0
    return int(duration + 0.5) if duration >= 2 else 0


def weights(profiles, windows, output):
    # Only the latest Linux inventory controls membership. A slow file on
    # one platform should not move a batch on the other platform.
    latest, linux = sample_times(profiles)
    _, win = sample_times(windows)
    header = ["file", "light", "seconds"]
    if windows:
        header.append("windows_seconds")
    output.writerow(header)
    for name, row in sorted(latest.items()):
        light = row["full_app"] == "0"
        elapsed = seconds(linux[name])
        win_elapsed = seconds(win[name])
        if light or elapsed or win_elapsed:
            values = [name, int(light), elapsed]
            if windows:
                values.append(win_elapsed)
            output.writerow(values)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--junit", type=Path, help="extract one XML file or batch directory as a timing TSV")
    mode.add_argument("--weights", action="store_true", help="refresh shard weights from Linux inventories, newest last")
    parser.add_argument("--windows", type=Path, action="append", default=[],
                        help="Windows inventory for --weights, repeat for multiple runs")
    parser.add_argument("profiles", nargs="*", type=Path, help="timing TSVs or, with --weights, file inventories")
    args = parser.parse_args()
    if args.windows and not args.weights:
        parser.error("--windows requires --weights")
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    if args.junit:
        timings(args.junit, writer)
    elif args.weights:
        if not args.profiles:
            parser.error("--weights needs at least one Linux inventory")
        weights(args.profiles, args.windows, writer)
    else:
        report(args.profiles, writer)
