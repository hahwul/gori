#!/usr/bin/env bash
# Share APT's resolved build dependencies between identical hosted runners.
set -euo pipefail
export LC_ALL=C
bundle=${RUNNER_TEMP:?}/gori-debs
packages=(pkg-config xz-utils libbrotli-dev libzstd-dev libsqlite3-dev llvm-19 libjemalloc2 time)
# The hosted image already supplies CMake outside the package manager.
command -v cmake >/dev/null || packages+=(cmake)

# A new image, package recipe or UTC week forces fresh APT resolution.
recipe=$(sha256sum "$0" | cut -d' ' -f1)
prefix="noble-debs-${ImageVersion:-}-$(date -u +%G%V)-$recipe-"

valid_key() {
  [[ -n ${ImageVersion:-} && $1 == "$prefix"* && ${1#"$prefix"} =~ ^([a-f0-9]{64})-([a-f0-9]{64})$ ]]
}

main_key() {
  # Only main can supply the expected checksums. A PR cache with the
  # same name still has to match those checksums on every consumer.
  [[ -n ${GH_TOKEN:-} && -n ${GITHUB_REPOSITORY:-} && -n ${ImageVersion:-} ]] || return 1
  timeout 15s gh api --method GET "repos/$GITHUB_REPOSITORY/actions/caches" \
    -f ref=refs/heads/main -f key="$prefix" -f sort=created_at -f direction=desc -F per_page=1 \
    --jq '.actions_caches[] | select(.ref == "refs/heads/main") | .key'
}

package_digest() {
  [[ -d $bundle ]] || return 0
  (
    cd "$bundle" || exit 1
    shopt -s nullglob
    files=(*.deb)
    (( ${#files[@]} )) || exit 0
    for file in "${files[@]}"; do
      [[ -f $file && ! -L $file ]] || exit 0
    done
    sha256sum -- "${files[@]}" | sha256sum | cut -d' ' -f1
  )
}

refresh() {
  sudo apt-get -o Acquire::Languages=none update
}

case ${1:-} in
  prepare)
    if key=$(main_key) && valid_key "$key"; then
      echo 'Reusing the verified package manifest from main'
      echo "versions=${BASH_REMATCH[1]}" >> "$GITHUB_OUTPUT"
      echo "packages-key=$key" >> "$GITHUB_OUTPUT"
      echo 'reused=true' >> "$GITHUB_OUTPUT"
      exit 0
    fi
    refresh
    archives="$RUNNER_TEMP/gori-apt"
    mkdir -p "$archives/partial" "$bundle"
    sudo apt-get -y --no-install-recommends --no-remove --download-only \
      -o Dir::Cache::archives="$archives" install "${packages[@]}"
    # Keep the APT lock and root-owned partial directory out of the cache.
    for file in "$archives"/*.deb; do
      if [[ -f $file ]]; then cp "$file" "$bundle/"; fi
    done
    versions=$(apt-cache policy llvm-19 libjemalloc2 |
      awk '$1 == "Candidate:" { print $2 }' | sha256sum | cut -d' ' -f1)
    echo "versions=$versions" >> "$GITHUB_OUTPUT"
    digest=$(package_digest)
    if [[ -n ${ImageVersion:-} && -n $digest ]]; then
      echo "packages-key=$prefix$versions-$digest" >> "$GITHUB_OUTPUT"
    fi
    ;;
  install)
    if valid_key "${PACKAGES_KEY:-}" && digest=$(package_digest) && [[ $digest == "${BASH_REMATCH[2]}" ]]; then
      echo "Using verified build packages from the compiler job"
      # APT already resolved the dependencies on this image. Install the
      # complete set together so dpkg can configure it in dependency order.
      sudo dpkg --install "$bundle"/*.deb
    else
      refresh
      sudo apt-get -y --no-install-recommends install "${packages[@]}"
    fi
    ;;
  *) echo "usage: packages.sh prepare|install" >&2; exit 2 ;;
esac
