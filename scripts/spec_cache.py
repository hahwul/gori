"""Reuse local Crystal executables. Always run the selected specs."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

FLAGS = ["--no-debug", "--threads", "1"]
ROOTS = ["src", "spec", "lib", "scripts", "eval", "docs/content/playbooks", ".quic-deps/lib"]
MAX_BYTES = 512 * 1024 * 1024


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


def snapshot(source):
    # Hash the actual worktree, including uncommitted changes and embedded assets.
    # The batch planner's approximate import graph is not a build manifest.
    digest = hashlib.sha256(source)
    compiler = shutil.which("crystal")
    config = [os.getcwd(), compiler, os.stat(compiler).st_mtime_ns, FLAGS,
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
            if filename.startswith("src/") and filename.endswith(".cr"):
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


def dependencies(source, files, sources):
    # Ask Crystal about the exact virtual program, including conditional and
    # wildcard requires. An unsupported tool or incomplete listing falls back
    # to hashing every source. Macro file reads are outside the require graph.
    command = ["crystal", "tool", "dependencies", "--format", "flat",
               "--include", "lib", "--stdin-filename", "spec"]
    result = subprocess.run(command, input=source, stdout=subprocess.PIPE)
    paths = set(os.fsdecode(result.stdout).splitlines())
    if result.returncode or not paths.issuperset(files):
        return None
    for path in paths:
        if not path.startswith(("src/", "spec/", "lib/")) or not os.path.isfile(path):
            return None
        if path.startswith("src/") and path not in sources:
            return None
        # Literal non-Crystal assets are always hashed. A computed path
        # or a macro program could consume arbitrary project source files.
        text = Path(path).read_bytes()
        text = re.sub(rb'read_file\("#\{__DIR__\}/[\w./-]+\.(?:yml|txt|md|tsv)"\)', b"", text)
        if b"read_file" in text or re.search(rb"\{[%{][^}]*?(?:\brun\s*\(|`)", text):
            return None
    return paths.intersection(sources)


def read_dependencies(path):
    if path.is_file():
        return set(path.read_text(encoding="utf-8").splitlines())
    return None


def prune(directory):
    total = 0
    entries = [(p.stat().st_mtime_ns, p) for p in directory.iterdir()
               if p.suffix in {".bin", ".deps"}]
    for _, path in sorted(entries, reverse=True):
        total += path.stat().st_size
        if total > MAX_BYTES:
            path.unlink()


def run(files, isolated):
    # Match Crystal's virtual "spec" source and keep its incremental object cache.
    names = (json.dumps("./" + f, ensure_ascii=False) for f in files)
    source = "\n".join("require " + name.replace("#{", "\\#{") for name in names).encode()
    directory = Path(os.getenv("XDG_CACHE_HOME") or Path.home() / ".cache") / "gori/spec"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    # A manifest only narrows the lookup. Its selected paths and contents
    # still have to produce the exact key of a successfully compiled binary.
    selection = hashlib.sha256(os.fsencode(os.getcwd()) + b"\0" + source).hexdigest()
    manifest = directory / (selection + ".deps")
    state = snapshot(source)
    deps = read_dependencies(manifest) if isolated else None
    binary = directory / (fingerprint(state, deps) + ".bin")
    if binary.is_file():
        print("Spec cache hit", flush=True)
        os.utime(binary, None)
    else:
        print("Spec cache miss", flush=True)
        with tempfile.TemporaryDirectory(dir=directory) as temp:
            target = Path(temp) / "spec"
            build = ["crystal", "build", *FLAGS, "--stdin-filename", "spec", "-o", target]
            result = subprocess.run(build, input=source)
            if result.returncode:
                return result.returncode
            deps = dependencies(source, files, state[1]) if isolated else None
            if snapshot(source) != state:
                sys.exit("Build inputs changed during compilation. Rerun the specs.")
            binary = directory / (fingerprint(state, deps) + ".bin")
            os.replace(target, binary)
            if isolated:
                if deps is None:
                    if manifest.exists():
                        manifest.unlink()
                else:
                    pending = Path(temp) / "deps"
                    pending.write_text("\n".join(sorted(deps)), encoding="utf-8")
                    os.replace(pending, manifest)
    os.environ.setdefault("CRYSTAL_SPEC_COMPILER_BIN", shutil.which("crystal"))
    status = subprocess.call([binary])
    try:
        prune(directory)
    except OSError as error:
        print(f"Could not prune spec cache: {error}", file=sys.stderr)
    return status


if __name__ == "__main__":
    isolated = sys.argv[1] == "--isolated"
    files = sys.argv[2:] if isolated else sys.argv[1:]
    try:
        sys.exit(run(files, isolated))
    except OSError as error:
        print(f"Spec cache unavailable: {error}", file=sys.stderr)
        os.execvp("crystal", ["crystal", "spec", *FLAGS, *files])
