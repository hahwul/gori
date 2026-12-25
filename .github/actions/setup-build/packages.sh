#!/usr/bin/env bash
# Share APT's resolved build dependencies between identical hosted runners.
set -euo pipefail
export LC_ALL=C
bundle=${RUNNER_TEMP:?}/gori-debs
packages=(pkg-config xz-utils libbrotli-dev libzstd-dev libsqlite3-dev llvm-19 libjemalloc2 time)
# The hosted image already supplies CMake outside the package manager.
command -v cmake >/dev/null || packages+=(cmake)

package_key() {
  [[ -n ${ImageVersion:-} && -d $bundle ]] || return 0
  (
    cd "$bundle"
    shopt -s nullglob
    files=(*.deb)
    (( ${#files[@]} )) || exit 0
    digest=$(sha256sum -- "${files[@]}" | sha256sum | cut -d' ' -f1)
    printf 'noble-debs-%s-%s\n' "$ImageVersion" "$digest"
  )
}

refresh() {
  sudo apt-get -o Acquire::Languages=none update
}

case ${1:-} in
  prepare)
    refresh
    archives="$RUNNER_TEMP/gori-apt"
    mkdir -p "$archives/partial" "$bundle"
    sudo apt-get -y --no-install-recommends --download-only \
      -o Dir::Cache::archives="$archives" install "${packages[@]}"
    # Keep the APT lock and root-owned partial directory out of the cache.
    for file in "$archives"/*.deb; do
      if [[ -f $file ]]; then cp "$file" "$bundle/"; fi
    done
    key=$(package_key)
    echo "packages-key=$key" >> "$GITHUB_OUTPUT"
    ;;
  install)
    # The producer authenticated the packages with APT. Check the complete
    # file list and content against this run's output before using sudo.
    key=$(package_key)
    if [[ -n $key && $key == "${PACKAGES_KEY:-}" ]]; then
      echo "Using verified build packages from the compiler job"
      # APT may prefer the image's mirror entry for a matching version,
      # even with --no-download. Resolve only installed and local packages.
      lists=$(mktemp -d "$RUNNER_TEMP/gori-lists.XXXXXX")
      sudo apt-get -y --no-install-recommends --no-remove \
        -o Dir::State::lists="$lists" install "$bundle"/*.deb
    else
      refresh
      sudo apt-get -y --no-install-recommends install "${packages[@]}"
    fi
    ;;
  *) echo "usage: packages.sh prepare|install" >&2; exit 2 ;;
esac
