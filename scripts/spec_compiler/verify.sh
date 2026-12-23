#!/usr/bin/env bash
# Exercise the installed compiler on a self-contained batch before caching it.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ -x $(scripts/spec_compiler/build.sh --path) ]]
unset CRYSTAL_OPTS GORI_SPEC_BATCH_FILES GORI_SPEC_COMPILER
tmp=$(mktemp -d bin/spec-check.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
export CRYSTAL_CACHE_DIR="$PWD/$tmp/cache"

# A silent fallback to stock Crystal would also pass the example assertions.
# Count actual LLVM workers on the first build to catch that regression.
real_llc=$(command -v llc-19)
export real_llc
cat > "$tmp/llc-19" <<'EOF'
#!/usr/bin/env bash
set -eu
echo worker >> "$0.log"
exec "$real_llc" "$@"
EOF
chmod +x "$tmp/llc-19"
export PATH="$PWD/$tmp:$PATH"

# ECR runs a nested Crystal compiler. A successful build must finish both
# the macro executable and the enclosing test binary.
printf '%s' '<%= @value %>' > "$tmp/value.ecr"
cat > "$tmp/widget.cr" <<EOF
require "spec"
require "ecr"

struct Widget(T)
  def initialize(@value : T)
  end

  def render
    ECR.render "$tmp/value.ecr"
  end
end
EOF
for n in {1..21}; do
  cat > "$tmp/${n}_spec.cr" <<EOF
require "./widget"
it("renders $n") { Widget.new($n).render.should eq("$n") }
EOF
done
scripts/run_specs.sh ci "$tmp"
if [[ ! -s $tmp/llc-19.log ]] || (( $(wc -l < "$tmp/llc-19.log") > 4 )); then
  echo "Expected one to four LLVM workers from the spec compiler" >&2
  exit 1
fi
echo 'Widget.new(0).undefined_method' >> "$tmp/1_spec.cr"
if scripts/run_specs.sh ci "$tmp" 2>"$tmp/error"; then
  echo 'The compiler accepted an invalid method call' >&2
  exit 1
fi
grep -q 'undefined_method' "$tmp/error" || { cat "$tmp/error" >&2; exit 1; }
