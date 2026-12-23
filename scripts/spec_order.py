"""Order existing helper groups to compile shared dependencies together."""

from collections import Counter
from functools import lru_cache
from itertools import groupby
import os
from pathlib import Path
import re
import sys

# The shell already separates these helpers. Following the application entry
# point would count the same source tree for every integration spec.
COMMON = {"spec/spec_helper.cr", "spec/support/unit.cr", "spec/support/settings.cr",
          "spec/support/store.cr", "src/gori.cr"}


@lru_cache(maxsize=None)
def imports(path):
    result = []
    for name in re.findall(r'^\s*require "([^"]+)"', Path(path).read_text(encoding="utf-8"), re.MULTILINE):
        if name.startswith("."):
            dep = os.path.normpath(os.path.join(os.path.dirname(path), name))
            if not dep.endswith(".cr"):
                dep += ".cr"
            if dep not in COMMON and os.path.isfile(dep):
                result.append(dep)
        else:
            # Treat a shard as one dependency, including its submodules.
            result.append("lib/" + name.split("/")[0])
    return result


def dependencies(path):
    seen = set()
    pending = [path]
    while pending:
        for dep in imports(pending.pop()):
            if dep not in seen:
                seen.add(dep)
                if not dep.startswith("lib/"):
                    pending.append(dep)
    return seen


@lru_cache(maxsize=None)
def cost(dep):
    # Imported bytes approximate compilation cost. Unknown stdlib imports
    # still break ties, without outweighing measured project dependencies.
    if not dep.startswith("lib/"):
        return os.path.getsize(dep)
    return sum(p.stat().st_size for p in (Path(dep) / "src").rglob("*.cr")) or 1


def batches(files, limit):
    if len(files) <= limit or limit == 1:
        return [files[i:i + limit] for i in range(0, len(files), limit)]
    deps = {path: dependencies(path) for path in files}
    counts = Counter(dep for group in deps.values() for dep in group)

    def priority(path):
        shared = [(-cost(dep), dep) for dep in deps[path] if 1 < counts[dep] < len(files)]
        return sorted(shared) or [(0, "")]

    def weight(batch):
        return sum(cost(dep) for dep in set().union(*(deps[p] for p in batch)))

    def pack(paths):
        groups = [sorted(paths[i:i + limit]) for i in range(0, len(paths), limit)]
        # Start with a small cold compile before adding expensive dependencies.
        return sorted(groups, key=weight)

    # The final batch can be shorter. Try packing shared dependencies from
    # either end and retain the original grouping if neither plan improves it.
    ranked = sorted(files, key=priority)
    return min(pack(files), pack(ranked), pack(ranked[::-1]),
               key=lambda plan: sum(map(weight, plan)))


if __name__ == "__main__":
    rows = (line.rstrip("\n").split(" ", 1) for line in sys.stdin)
    for kind, group in groupby(rows, key=lambda row: row[0]):
        files = [row[1] for row in group]
        for index, batch in enumerate(batches(files, int(sys.argv[1]))):
            for path in batch:
                print(f"{kind}:{index}", path)
