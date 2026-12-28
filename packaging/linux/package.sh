#!/usr/bin/env bash
# Run from the checkout root after the Linux binary smoke test.
# Usage: packaging/linux/package.sh ARCH BINARY [RELEASE_TAG]
set -euo pipefail

case "$1" in
  x86_64) goarch=amd64 ;;
  arm64)  goarch=arm64 ;;
  *) echo "Unsupported Linux architecture: $1" >&2; exit 1 ;;
esac
bin=$(realpath "$2")
tag=${3:-}
# Branch builds have no tag. Never label a package with a different version
# from the executable it contains.
banner=$("$bin" --version)
if [[ ! $banner =~ ^gori\ ([0-9]+\.[0-9]+\.[0-9]+([-+][a-zA-Z0-9.+-]+)?)$ ]]; then
  echo "Unexpected gori version: $banner" >&2
  exit 1
fi
version=${BASH_REMATCH[1]}
if [[ -n $tag && ${tag#v} != "$version" ]]; then
  echo "Tag $tag does not match gori $version" >&2
  exit 1
fi

# Only the two complete packages belong in the release glob. Keep the
# original binary and MCP bundle outside the container's writable mount.
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
for format in deb rpm; do
  docker run --rm --network none --user "$(id -u):$(id -g)" \
    -e "GOARCH=$goarch" -e "GORI_VERSION=$version" \
    -v "$bin:/pkg/gori:ro" -v "$PWD/LICENSE:/pkg/LICENSE:ro" \
    -v "$PWD/packaging/linux/nfpm.yaml:/pkg/nfpm.yaml:ro" \
    -v "$out:/out" -w /pkg \
    goreleaser/nfpm:v2.49.2@sha256:e99e1949b642d2062086ad5d26e83259ff063ee5e05d7dfec2d031af6d3e9c61 \
    package --packager "$format" --target /out/
done
mv "$out"/gori_*.deb "$out"/gori-*.rpm build/
