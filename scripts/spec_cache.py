"""Reuse local Crystal executables. Always run the selected specs."""

import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zlib

ROOTS = ["src", "spec", "lib", "scripts", "eval", "docs/content/playbooks", ".quic-deps/lib"]
# Store compressed executables so more, smaller batches fit the same disk
# budget. Decompress only the current batch, with a bounded copy buffer.
MAX_BYTES = 640 * 1024 * 1024
BUFFER = 128 * 1024
# The optional compiler's path includes the toolchain and source digest.
COMPILER_KEY = os.environ.pop("GORI_SPEC_COMPILER_KEY", "")


def inputs():
    yield "shard.yml"
    yield "shard.lock"
    visited = set()
    for root in ROOTS:
        if not os.path.isdir(root):
            continue
        for directory, folders, files in os.walk(root, followlinks=True, onerror=unreadable):
            # Shards links lib/<shard>/lib back to lib.
            info = os.stat(directory)
            identity = (info.st_dev, info.st_ino)
            if identity in visited:
                folders.clear()
                continue
            visited.add(identity)
            folders[:] = sorted(name for name in folders
                                if name not in {".git", "__pycache__"}
                                and os.path.join(directory, name) != "eval/out")
            for name in sorted(files):
                yield os.path.join(directory, name)


def unreadable(error):
    # Never silently skip a subtree when deciding whether to use a binary.
    raise error


def can_skip(path, mode):
    # Collect candidate hashes separately. The compiler's dependency
    # listing determines which of them can actually be left out.
    return bool(mode) and (
        (path.startswith("spec/") and path.endswith("_spec.cr"))
        or (path.startswith("src/") and path.endswith(".cr"))
    )


def snapshot(source, mode):
    # Hash the actual worktree, including uncommitted changes and embedded assets.
    # The batch planner's approximate import graph is not a build manifest.
    digest = hashlib.sha256(source)
    compiler = shutil.which("crystal")
    config = [os.getcwd(), compiler, os.stat(compiler).st_mtime_ns,
              COMPILER_KEY,
              os.getenv("PKG_CONFIG_PATH"), os.getenv("CC"), os.getenv("LDFLAGS")]
    digest.update(json.dumps(config).encode())
    digest.update(subprocess.check_output(["crystal", "env"]))
    sources = {}
    for filename in inputs():
        digest.update(os.fsencode(filename) + b"\0")
        with open(filename, "rb") as stream:
            content = hashlib.sha256()
            for chunk in iter(lambda: stream.read(131072), b""):
                content.update(chunk)
            # Names always count so additions and removals invalidate glob imports.
            if can_skip(filename, mode):
                sources[filename] = content.digest()
            else:
                digest.update(content.digest())
    return digest.digest(), sources


def fingerprint(state, deps):
    base, sources = state
    digest = hashlib.sha256(base)
    for path, content in sources.items():
        if deps is None or path in deps:
            digest.update(os.fsencode(path) + b"\0" + content)
    return digest.hexdigest()


def dependencies(source, files, sources, mode):
    # Ask Crystal about the exact virtual program, including conditional and
    # wildcard requires. An unsupported tool or incomplete listing falls back
    # to hashing every source. Macro file reads are outside the require graph.
    command = ["crystal", "tool", "dependencies", "--format", "flat",
               "--include", "lib", "--stdin-filename", "spec"]
    result = subprocess.run(command, input=source, stdout=subprocess.PIPE)
    paths = set(os.fsdecode(result.stdout).splitlines())
    if result.returncode or not paths.issuperset(files):
        return None
    # Specs also import programs under scripts/ and eval/. Use the same
    # inventory as snapshot() so excluded paths such as eval/out stay out.
    if not paths.issubset(inputs()):
        return None
    for path in paths:
        if can_skip(path, mode) and path not in sources:
            return None
        # Literal non-Crystal assets are always hashed. A computed path
        # or a macro program could consume arbitrary project source files.
        text = Path(path).read_bytes()
        # Exclude documentation lines mentioning macro syntax. Preserve
        # interpolation, compiler directives, and code with trailing comments.
        text = re.sub(rb"(?m)^[ \t]*# [^\n]*", b"", text)
        text = re.sub(rb'read_file\("#\{__DIR__\}/[\w./-]+\.(?:yml|txt|md|tsv)"\)', b"", text)
        if b"read_file" in text or re.search(rb"\{[%{][^}]*?(?:\brun\s*\(|`)", text):
            return None
    # A full run can now contain entire batches of isolated specs. Rely on
    # the actual imports, never the planner's potentially stale weights.
    deps = paths.intersection(sources)
    if mode == "--batch" and ("spec/support/unit.cr" not in paths or "src/gori.cr" in paths):
        deps.update(path for path in sources if path.startswith("src/"))
    return deps


def read_dependencies(path):
    if path.is_file():
        return set(path.read_text(encoding="utf-8").splitlines())
    return None


def prune(directory):
    total = 0
    entries = [(p.stat().st_mtime_ns, p) for p in directory.iterdir()
               if p.name.endswith((".bin.gz", ".bin", ".deps"))]
    for _, path in sorted(entries, reverse=True):
        total += path.stat().st_size
        if total > MAX_BYTES:
            path.unlink()


def restore(archive, target):
    if not archive.is_file():
        return False
    try:
        with gzip.open(archive, "rb") as src, target.open("wb") as dest:
            shutil.copyfileobj(src, dest, BUFFER)
        if target.stat().st_size == 0:
            raise EOFError
    except (EOFError, gzip.BadGzipFile, zlib.error):
        # Rebuild a damaged entry before handing anything to the OS.
        target.unlink()
        return False
    target.chmod(0o700)
    os.utime(archive, None)
    return True


def run(files, mode, workers):
    # Match the virtual "spec" source used by the uncached runner.
    names = (json.dumps("./" + f, ensure_ascii=False) for f in files)
    source = "\n".join("require " + name.replace("#{", "\\#{") for name in names).encode()
    directory = Path(os.getenv("XDG_CACHE_HOME") or Path.home() / ".cache") / "gori/spec"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    # A manifest only narrows the lookup. Its selected paths and contents
    # still have to produce the exact key of a successfully compiled binary.
    selection = hashlib.sha256(os.fsencode(os.getcwd()) + b"\0" + mode.encode() + b"\0" + source).hexdigest()
    manifest = directory / (selection + ".deps")
    state = snapshot(source, mode)
    deps = read_dependencies(manifest) if mode else None
    if deps is not None and not deps.issuperset(files):
        deps = None
    archive = directory / (fingerprint(state, deps) + ".bin.gz")
    with tempfile.TemporaryDirectory(dir=directory) as temp:
        target = Path(temp) / "spec"
        if restore(archive, target):
            print("Spec cache hit", flush=True)
        else:
            print("Spec cache miss", flush=True)
            # The compiler flags live in run_specs.sh, included in snapshot().
            build = ["scripts/run_specs.sh", "compile", target, COMPILER_KEY, *files]
            result = subprocess.run(build, input=source)
            if result.returncode:
                return result.returncode
            deps = dependencies(source, files, state[1], mode) if mode else None
            if snapshot(source, mode) != state:
                sys.exit("Build inputs changed during compilation. Rerun the specs.")
            archive = directory / (fingerprint(state, deps) + ".bin.gz")
            pending = Path(temp) / "spec.gz"
            with target.open("rb") as src, gzip.open(pending, "wb", compresslevel=1) as dest:
                shutil.copyfileobj(src, dest, BUFFER)
            os.replace(pending, archive)
            if mode:
                if deps is None:
                    if manifest.exists():
                        manifest.unlink()
                else:
                    pending = Path(temp) / "deps"
                    pending.write_text("\n".join(sorted(deps)), encoding="utf-8")
                    os.replace(pending, manifest)
        os.environ.setdefault("CRYSTAL_SPEC_COMPILER_BIN", shutil.which("crystal"))
        command = [target]
        if workers:
            command = [sys.executable, "scripts/linux_specs.py", target, workers]
        status = subprocess.call(command)
    try:
        prune(directory)
    except OSError as error:
        print(f"Could not prune spec cache: {error}", file=sys.stderr)
    return status


if __name__ == "__main__":
    files = sys.argv[1:]
    workers = None
    if files[0] == "--workers":
        workers = files[1]
        files = files[2:]
    mode = files.pop(0) if files[0] in {"--isolated", "--batch"} else ""
    try:
        sys.exit(run(files, mode, workers))
    except OSError as error:
        print(f"Spec cache unavailable: {error}", file=sys.stderr)
        os.execv("scripts/run_specs.sh", ["scripts/run_specs.sh", "batch", *files])
