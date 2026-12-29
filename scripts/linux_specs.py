"""Run disjoint groups of files from one compiled Linux spec batch."""

from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


# Keep sub-second wall-clock assertions up to 100 ms away from competing
# workers. This is only a scheduling hint, never an example selector.
SHORT_BUDGET = re.compile(
    rb"\.should be < (?:\d{1,2}|100)\.milliseconds\b"
    rb"|\.total_milliseconds\.should be < (?:\d{1,2}|100)\.0\b"
)


def locations(report):
    # Generated examples can share a line. Filter once, verify every occurrence.
    files = defaultdict(Counter)
    for case in ET.parse(report).iter("testcase"):
        files[os.path.relpath(case.attrib["file"])][case.attrib["line"]] += 1
    return files


def partition(files, workers):
    # Only the current executable determines membership. Use the Linux weights
    # for slow files and a small cost per example to spread the unlisted ones.
    weights = Path(__file__).with_name("spec_weights.tsv")
    seconds = {}
    if weights.is_file():
        for row in weights.read_text(encoding="utf-8").splitlines():
            fields = row.split("\t")
            if len(fields) >= 3 and fields[2].isdigit():
                seconds[fields[0]] = int(fields[2])
    # Long files can leave the other processes idle. Match the planner's
    # Linux estimate in spec_shard.sh. Explicit local counts stay fixed.
    if workers == "auto":
        long_files = sum(seconds.get(f, 0) >= 15 for f in files)
        workers = 4 + min(2, long_files)
    costs = {f: seconds.get(f, 0) + sum(lines.values()) * 0.01 for f, lines in files.items()}
    groups = [{} for _ in range(min(workers, len(files)))]
    loads = [0] * len(groups)
    for file in sorted(files, key=costs.get, reverse=True):
        i = loads.index(min(loads))
        groups[i][file] = files[file]
        loads[i] += costs[file]
    return groups


def run(runner, workers, temp, reports):
    inventory = temp / "inventory.xml"
    env = dict(os.environ, CRYSTAL_WORKERS="1", TMPDIR=str(temp))
    result = subprocess.run([runner, "--dry-run", "--junit_output", inventory],
                            env=env, stdout=subprocess.DEVNULL)
    if result.returncode:
        raise ValueError("spec discovery failed")
    files = locations(inventory)
    if not files:
        raise ValueError("no examples discovered")
    serial = {f: files.pop(f) for f in list(files) if SHORT_BUDGET.search(Path(f).read_bytes())}
    groups = partition(files, workers)
    parallel = len(groups)
    if workers == "auto":
        print(f"Linux spec pool: {parallel} workers", flush=True)
    if serial:
        groups.insert(0, serial)
    timed = Path("/usr/bin/time").is_file()

    def execute(i):
        work = temp / str(i)
        work.mkdir()
        command = [runner, "--junit_output", reports / f"{i}.xml"]
        for file, lines in groups[i].items():
            for line in lines:
                command.extend(("--location", f"{file}:{line}"))
        if timed:
            command = ["/usr/bin/time", "-f", "%M", "-o", work / "rss", *command]
        child = dict(env, TMPDIR=str(work))
        # The isolated group can use the full GC budget. Avoid multiplying
        # that budget by the number of workers during parallel execution.
        if serial and i == 0:
            child.setdefault("GC_MARKERS", "4")
            # Keep early heap growth out of the short wall-clock checks.
            child.setdefault("GC_INITIAL_HEAP_SIZE", "32M")
        else:
            child.setdefault("GC_MARKERS", "1")
        # Keep each worker's output together, including crash diagnostics.
        with (work / "log").open("wb") as log:
            return subprocess.call(command, env=child,
                                   stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)

    results = [execute(0)] if serial else []
    if parallel:
        with ThreadPoolExecutor(max_workers=parallel) as pool:
            results.extend(pool.map(execute, range(len(results), len(groups))))
    for i in range(len(groups)):
        with (temp / str(i) / "log").open("rb") as log:
            shutil.copyfileobj(log, sys.stdout.buffer)
    if timed:
        peaks = [int((temp / str(i) / "rss").read_text().splitlines()[-1]) for i in range(len(groups))]
        peak = max(peaks[0], sum(peaks[1:])) if serial else sum(peaks)
        print(f"Linux tests: sum of concurrent worker peak RSS {peak} KiB")
    for i, status in enumerate(results):
        if status not in (0, 1):
            raise ValueError(f"spec worker {i} exited with {status}")
        actual = locations(reports / f"{i}.xml")
        expected = groups[i]
        for file in actual.keys() | expected.keys():
            if actual.get(file) != expected.get(file):
                raise ValueError(f"spec worker {i} returned unexpected examples for {file}")
    return max(results)


if __name__ == "__main__":
    try:
        workers = sys.argv[2]
        if workers != "auto":
            if workers not in ("2", "3", "4"):
                raise ValueError("expected 2, 3, 4 or auto for spec workers")
            workers = int(workers)
        with tempfile.TemporaryDirectory() as directory:
            temp = Path(directory).resolve()
            reports = temp / "results"
            reports.mkdir()
            status = run(sys.argv[1], workers, temp, reports)
            if len(sys.argv) > 3 and sys.argv[3]:
                shutil.move(reports, sys.argv[3])
            sys.exit(status)
    except (ValueError, KeyError, OSError, ET.ParseError) as error:
        print(f"Linux specs: {error}", file=sys.stderr)
        sys.exit(2)
