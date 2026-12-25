#!/usr/bin/env bash
# Usage: scripts/windows_specs.sh RUNNER.exe SPEC_FILE...
set -euo pipefail
runner=${1:?usage: windows_specs.sh RUNNER.exe SPEC_FILE...}
shift
(( $# )) || { echo "No spec files supplied" >&2; exit 1; }

# Keep the shard off the Windows command line and out of every child's
# environment. GitHub's Windows image provides Python as "python".
unset FILES
python=python3
if [[ $OSTYPE == msys* ]]; then python=python; fi
printf '%s\n' "$@" | "$python" -X utf8 "$(dirname "$0")/windows_specs.py" "$runner"
