"""Run a Windows spec executable once per file, retrying failures alone."""

from collections import deque
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


TIMEOUT = 400
# The 20 ms check and the drip-feed deadline have failed under load and
# passed alone. Run these files before starting competing spec processes.
SERIAL = {
    "spec/decoder/serialized/dotnet_viewstate_spec.cr",
    "spec/repeater/dripped_frame_spec.cr",
}
EXAMPLE = re.compile(rb"^\s*it(?:\(|\s+[^=\s])")


def schedule(files):
    # Long files near the end of a batch can leave the other workers idle.
    # Keep ties in input order and never use the snapshot to select files.
    weights = Path(__file__).with_name("spec_weights.tsv")
    seconds = {}
    if weights.is_file():
        for row in weights.read_text(encoding="utf-8").splitlines():
            fields = row.split("\t")
            if len(fields) in (3, 4) and fields[-1].isdigit():
                seconds[fields[0]] = int(fields[-1])
    ordered = sorted(files, key=lambda file: -seconds.get(file, 0))
    # Several long files can spend most of the run waiting on I/O. Keep
    # short batches at their usual concurrency. Match spec_shard.sh.
    workers = 4
    if os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted":
        long_files = sum(seconds.get(file, 0) >= 10 for file in ordered)
        workers = 5 + min(5, long_files)
    return ordered, workers


def locations(file):
    args = []
    with open(file, "rb") as source:
        for number, line in enumerate(source, 1):
            if EXAMPLE.match(line):
                args.extend(("--location", f"{file}:{number}"))
    # An unfiltered invocation would run every spec in the binary.
    if not args:
        raise SystemExit(f"No example locations in {file}")
    return args


def run(runner, args):
    # One process per file. On Windows a native FAST_FAIL can abort the
    # executable while unwinding an exception. Keep all other results.
    command = [runner, "--verbose", *args]
    # Keep verbose output off the Python heap. Waiting for a pipe to close
    # can hang after a timeout if another process inherited the write end.
    with tempfile.TemporaryFile() as log:
        try:
            result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=log,
                                    stderr=subprocess.STDOUT, timeout=TIMEOUT)
            if result.returncode == 0:
                return None
        except subprocess.TimeoutExpired:
            log.write(f"\nTIMEOUT: still running after {TIMEOUT}s\n".encode())
        log.seek(0)
        return b"".join(deque(log, maxlen=60)).decode("utf-8", errors="replace").rstrip()


def results(runner, cases, workers):
    parallel = {}
    for file, args in cases.items():
        if Path(file).as_posix() in SERIAL:
            yield file, run(runner, args)
        else:
            parallel[file] = args
    if parallel:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            jobs = {pool.submit(run, runner, args): file for file, args in parallel.items()}
            for job in as_completed(jobs):
                yield jobs[job], job.result()


def attempt(runner, cases, workers, log):
    failed = []
    with open(log, "w", encoding="utf-8") as stream:
        for file, output in results(runner, cases, workers):
            if output is not None:
                message = f"::group::FAIL {file}\n{output}\n::endgroup::"
                print(message, flush=True)
                print(message, file=stream)
                failed.append(file)
    return failed


def main(runner, files):
    if not files:
        raise SystemExit("No spec files supplied")
    start = time.monotonic()
    ordered, workers = schedule(files)
    cases = {file: locations(file) for file in ordered}
    report = os.environ.get("GORI_SPEC_JUNIT_DIR")
    if report:
        # Crystal's JUnit formatter creates the parent on startup. On
        # Windows simultaneous mkdir calls can abort an otherwise good run.
        for directory in {Path(file).parent for file in cases}:
            (Path(report) / directory).mkdir(parents=True, exist_ok=True)
        for file, args in cases.items():
            args.extend(("--junit_output", f"{report}/{file}.xml"))
    print(f"Windows spec pool: {workers} workers", flush=True)
    retry = attempt(runner, cases, workers, "spec-results.txt")
    Path("retry.txt").write_text("".join(f"{file}\n" for file in retry), encoding="utf-8")
    # Heavy specs can time out under contention. Wait for all workers
    # to finish before retrying each failure once in isolation.
    failed = attempt(runner, {f: cases[f] for f in retry}, 1, "spec-retry.txt")
    elapsed = round(time.monotonic() - start)
    print(f"{len(cases)} spec files in {elapsed}s; failing: {len(failed)} (of {len(retry)} retried alone)")
    return int(bool(failed))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.stdin.buffer.read().decode("utf-8").splitlines()))
