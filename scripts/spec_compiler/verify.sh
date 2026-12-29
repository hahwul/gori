#!/usr/bin/env bash
# Exercise the installed compiler on a self-contained batch before caching it.
set -euo pipefail
cd "$(dirname "$0")/../.."
driver=$(scripts/spec_compiler/build.sh --path)
[[ -x $driver ]]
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
printf '%s' '<%= value %>' > "$tmp/value.ecr"
cat > "$tmp/widget.cr" <<EOF
require "spec"
require "ecr"

struct Widget(T)
  private getter value : T

  def initialize(@value : T)
  end

  def render
    ECR.render "$tmp/value.ecr"
  end
end
EOF
# Cross the threshold for a separate code generation GC budget.
for n in {1..33}; do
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

expect_error() {
  printf '%s\n' 'require "./widget"' "$1" > "$tmp/1_spec.cr"
  if scripts/run_specs.sh ci "$tmp" 2>"$tmp/error"; then
    echo "The compiler accepted $1" >&2
    exit 1
  fi
  grep -Fq "$2" "$tmp/error" || { cat "$tmp/error" >&2; exit 1; }
}
expect_error 'Widget.new(0).undefined_method' 'undefined_method'
expect_error 'Widget.new(0).value' "private method 'value'"

# The app compiles from a file. Exercise relative imports, an external C
# variable and a captured nilable across the cleanup and codegen passes.
cat > "$tmp/helper.cr" <<'EOF'
lib FixtureLib
  $optind : Int32
end

def last_even(items)
  value = nil
  items.each { |item| value = item if item.even? }
  ->{ value }
end

# Revisit nested calls and their observers as a captured variable gains
# more types. Single-target calls must still dispatch to the right overload.
def label(value : Int32)
  value.to_s
end

def label(value : String)
  value.upcase
end

def label(value : Bool)
  value ? "yes" : "no"
end

# Track more reads than fit in the two inline slots before the first
# reassignment. Each closure must see the later type changes.
def labels
  # The first read selects the integer overload.
  value = 1
  read = ->{ value }
  second = ->{ value }
  third = ->{ value }
  result = [label(read.call)]
  value = "two"
  result << label(second.call)
  value = true
  result << label(third.call)
  result << label(read.call)
  result
end

# Exercise named arguments, method overrides and a block cloned for
# two argument types. Both calls must retain the full source range.
def decorated(*, prefix : String)
  prefix + "!"
end

def decorated(*, prefix : String)
  previous_def(prefix: prefix).upcase
end

def source_lines(value, first = __LINE__, last = __END_LINE__)
  {yield(value), first, last}
end

def describe_value(value)
  start = __LINE__ + 1
  result = source_lines(
    value
  ) { |item| decorated(prefix: item.to_s) }
  {result[0], result[1] - start, result[2] - start}
end
EOF
cat > "$tmp/main.cr" <<'EOF'
require "./helper"
abort unless pointerof(FixtureLib.optind).value == FixtureLib.optind
abort unless last_even([1, 3]).call.nil?
abort unless labels == ["1", "TWO", "yes", "yes"]
abort unless describe_value("foo") == {"FOO!", 0, 2}
abort unless describe_value(23) == {"23!", 0, 2}
puts last_even([2, 4, 5]).call
EOF
export CRYSTAL_PATH="$(crystal env CRYSTAL_PATH)"
export CRYSTAL_LIBRARY_PATH="$(crystal env CRYSTAL_LIBRARY_PATH)"
"$driver" "$tmp/app" "$tmp/main.cr" </dev/null
[[ $("$tmp/app") == 4 ]]
