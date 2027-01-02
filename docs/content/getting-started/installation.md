+++
title = "Installation"
description = "Install gori via curl, DEB, RPM, Chocolatey, Homebrew, the AUR, Snap, Nix, Docker, a pre-built binary (Linux, macOS, Windows), or from source."
weight = 10

[extra]
card_description = "Install with a package manager, download a binary, or build from source."
+++

gori is written in [Crystal](https://crystal-lang.org/). Pick a pre-built channel below, or [build from source](#build-from-source) if none fits your platform. Once `gori` is on your `PATH`, jump to [Verify the Installation](#verify-the-installation).

**HTTP/3** landed on `main` after v0.11.1. New macOS, Linux and Windows release builds and new [Snap](#snap) builds include it. Published v0.11.1 packages predate HTTP/3.

## Quick install (curl)

A one-liner for macOS and Linux. It detects the OS and architecture, downloads the matching [GitHub Release](https://github.com/hahwul/gori/releases/latest) asset, and puts `gori` on your `PATH`:

```bash
curl -fsSL https://gori.hahwul.com/install.sh | bash
```

It installs under `/usr/local` when writable, otherwise `~/.local`. Override with `GORI_INSTALL_PREFIX`. After install, `gori update` self-updates the binary (or guides you through Chocolatey / Homebrew / Snap / AUR when those channels own the install).

### If you hit a GitHub rate limit

The installer asks the GitHub API which release is latest, and that API allows only **60 unauthenticated requests per hour per IP**, so behind shared CI or NAT egress it can answer `403`. Both the installer and `gori update` fall back to the rate-limit-free release redirect automatically, so they keep working. You should see a line like `resolved v0.12.0 via ... (no API call)`.

To use the authenticated 5000/hour limit, export a token first. Prefixing it onto `curl` does not work, because the script runs in the piped `bash`, which does not inherit a `curl`-scoped variable:

```bash
export GITHUB_TOKEN=<personal access token>
curl -fsSL https://gori.hahwul.com/install.sh | bash
```

`GORI_GITHUB_TOKEN` and `GH_TOKEN` work too, and `gori update` reads the same variables. Only a public-repo read scope is needed.

### Direct download (Dockerfiles, CI)

Every release also carries a version-less copy of each standalone binary or archive, so you can pull the latest build from a stable URL with no version lookup and no API call. These start at v0.2.0, and earlier releases carry only the versioned names:

```bash
# Linux x86_64 / arm64: a static binary
curl -fsSL -o gori https://github.com/hahwul/gori/releases/latest/download/gori-linux-x86_64 && chmod +x gori

# macOS arm64 / x86_64: a tarball holding gori plus its lib/
curl -fsSL -o gori.tar.gz https://github.com/hahwul/gori/releases/latest/download/gori-osx-arm64.tar.gz

# Windows x86_64: a self-contained .exe
curl -fsSL -o gori.exe https://github.com/hahwul/gori/releases/latest/download/gori-windows-x86_64.exe
```

The versioned names (`gori-v0.12.0-linux-x86_64`) stay published alongside them. Use those when you want to pin a build.

Each release also publishes a `SHA256SUMS` listing the versioned assets and any version-less copies. The installer and `gori update` check against it automatically. The installer prints `sha256 verified` when the check passed, and refuses to install when it cannot check: no `SHA256SUMS` (a release can be visible for a few minutes before its files finish uploading), no line for the asset, or no `sha256sum`/`shasum` on the machine. Set `GORI_INSTALL_ALLOW_UNVERIFIED=1` to install anyway, with a warning. A checksum that does not match is always refused. To verify a direct download yourself:

```bash
curl -fsSL -O https://github.com/hahwul/gori/releases/latest/download/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS       # Linux
shasum -a 256 -c --ignore-missing SHA256SUMS   # macOS
```

## Linux packages

Download `SHA256SUMS` and one package from the same [GitHub Release](https://github.com/hahwul/gori/releases/latest).
For x86_64, choose `amd64.deb` or `x86_64.rpm`. For ARM64, choose `arm64.deb` or `aarch64.rpm`.

In a directory containing only those two files, verify that the package reports `OK`, then run the install command for your distribution.

```bash
sha256sum -c --ignore-missing SHA256SUMS
sudo apt install ./gori_*.deb    # Debian or Ubuntu
sudo dnf install ./gori-*.rpm    # Fedora or RHEL
```

The package manager owns `/usr/bin/gori`. Installing a release file does not add a package repository.
To upgrade, repeat these steps with the new release. `gori update` prints instructions and leaves the installed file in place.

## Homebrew

Works on **macOS** (Apple Silicon & Intel) and **Linux** (x86_64 & arm64):

```bash
brew install hahwul/gori/gori
```

The command above trusts only the gori formula. To trust the entire tap, use these commands.

```bash
brew tap hahwul/gori
brew trust hahwul/gori
brew install gori
```

The macOS bottle is a self-contained tarball with every linked dylib bundled next to the binary, and the Linux bottle is a static build. Neither pulls extra Homebrew dependencies.

## Chocolatey (Windows)

Install gori from the [Chocolatey community repository](https://community.chocolatey.org/packages/gori):

```powershell
choco install gori
```

The package ships the Windows x86_64 binary, available from v0.8.0. `gori update` recognizes a Chocolatey install and prints `choco upgrade gori -y`. Run that from an elevated shell with gori closed, since Windows will not replace a running `gori.exe`.

## Arch Linux (AUR)

A binary package is published to the [AUR](https://aur.archlinux.org/packages/gori) for **x86_64**. Install it with your favorite AUR helper:

```bash
yay -S gori
# or
paru -S gori
```

## Snap

A strictly confined snap is published to the Snap Store with every release, for **Linux x86_64**:

```bash
sudo snap install gori
```

Strict confinement keeps the snap out of hidden directories in your home, so its `GORI_HOME` (settings, root CA, project databases) is `~/snap/gori/common` rather than `~/.gori`. `gori update` recognises a snap install and prints `snap refresh gori` (`gori update --exec` runs it when a `snap` command is on `PATH`).

New snap builds use core26's OpenSSL 3.5 and include HTTP/3. The pinned ngtcp2 and nghttp3 libraries are linked into gori at build time. The published v0.11.1 snap predates HTTP/3.

## Nix

The repository is a [flake](https://wiki.nixos.org/wiki/Flakes), so you can run gori without installing it:

```bash
nix run github:hahwul/gori
```

Install it into your profile instead:

```bash
nix profile install github:hahwul/gori
```

Or pin it as an input to a NixOS / home-manager configuration:

```nix
{
  inputs.gori.url = "github:hahwul/gori";

  # then, in your package list:
  #   inputs.gori.packages.${pkgs.system}.default

  # or add the overlay once, and `pkgs.gori` works everywhere, no ${system} at
  # each use site, and gori is built against the same nixpkgs as the rest of the
  # configuration:
  #   nixpkgs.overlays = [ inputs.gori.overlays.default ];
}
```

Unlike the other channels this one builds from source. nixpkgs is still a Crystal release behind what gori needs, so the flake pins its own compiler and a cold build compiles that too. That takes several minutes and is cached from then on. Brotli and Zstd decoding are included, and nothing else is needed on the host. HTTP/3 comes from that nixpkgs' ngtcp2 and nghttp3, built against its OpenSSL (3.6 in the current lock), which is newer than the 3.5 the adapter needs.

The flake covers Linux (x86_64 and arm64) and Apple Silicon macOS. nixpkgs has dropped Intel macOS, so on those machines use [Homebrew](#homebrew) or a [pre-built binary](#pre-built-binary).

`nix develop` gives you a shell with Crystal, shards, `ruto` and the linked libraries, which is all you need to [hack on gori](https://github.com/hahwul/gori/blob/main/.github/CONTRIBUTING.md).

## Docker

Multi-arch images (x86_64 & arm64) are published to the GitHub Container Registry as [`ghcr.io/hahwul/gori`](https://github.com/hahwul/gori/pkgs/container/gori).

The TUI needs a terminal, so run it interactively. Mount a volume at `/data` (that's `GORI_HOME` inside the container) so your settings and root CA survive restarts, and bind to `0.0.0.0` so the proxy is reachable from your host:

```bash
docker run --rm -it \
  -v gori:/data \
  -p 8070:8070 \
  ghcr.io/hahwul/gori --listen 0.0.0.0
```

> Without a mounted `/data` volume the root CA is regenerated on every run, and must be re-trusted each time. The default bind host is `127.0.0.1`, which is not reachable from outside the container, hence `--listen 0.0.0.0`.

Headless subcommands don't need a TTY:

```bash
docker run --rm    -v gori:/data ghcr.io/hahwul/gori run history
docker run --rm -i -v gori:/data ghcr.io/hahwul/gori mcp
```

Times render in UTC by default. Pass a zone name to get local ones:

```bash
docker run --rm -it -v gori:/data -p 8070:8070 -e TZ=Asia/Seoul \
  ghcr.io/hahwul/gori --listen 0.0.0.0
```

### Apple container

Apple's [`container`](https://github.com/apple/container) (macOS 26+, Apple Silicon) runs the same image with the same flags. `-v gori:/data` creates the named volume for you, `-it` gives the TUI its terminal, and `-i` is all `gori mcp` needs:

```bash
container run --rm -it \
  -v gori:/data \
  -p 8070:8070 \
  ghcr.io/hahwul/gori --listen 0.0.0.0
```

Every container also gets its own IP on the host's `vmnet` network, so publishing a port is optional. `container ls` prints the address, and you can point your client's proxy at `<ip>:8070`.

`container build -f packaging/docker/Dockerfile -t gori:dev .` builds the image from source, and reads `packaging/docker/Dockerfile.dockerignore`. It only looks for an ignore list next to the Dockerfile, so unlike BuildKit it never falls back to a `.dockerignore` at the context root. The builder runs in its own VM, which does not inherit the host's `HTTP_PROXY` and defaults to 2 CPUs and 2 GB (`container builder status`). A `--release` build of gori runs well over an hour at that size, so give it more first:

```bash
container builder stop
container builder start --cpus 8 --memory 8g
```

## Pre-built Binary

Standalone binaries for macOS and Linux are attached to every [GitHub Release](https://github.com/hahwul/gori/releases/latest), and for Windows (x86_64) from v0.8.0. [Platform Support](/reference/platform-support/) lists what each platform's tier promises and the known gaps on Windows.

| Platform | Asset |
|----------|-------|
| Linux x86_64 | `gori-v*-linux-x86_64` |
| Linux arm64 | `gori-v*-linux-arm64` |
| macOS Apple Silicon | `gori-v*-osx-arm64.tar.gz` |
| macOS Intel | `gori-v*-osx-x86_64.tar.gz` |
| Windows x86_64 | `gori-v*-windows-x86_64.exe` |

### Linux

The Linux binaries are statically linked (musl) and self-contained. Download one, make it executable, and move it onto your `PATH`:

```bash
chmod +x gori-v*-linux-x86_64
sudo mv gori-v*-linux-x86_64 /usr/local/bin/gori
```

### macOS

The macOS archive is self-contained. It bundles every dependent dylib in a `lib/` folder next to the binary, which resolves them relative to itself. **Keep `gori` and `lib/` together.** Extract it into a stable location and link the binary onto your `PATH`:

```bash
tar xzf gori-v*-osx-arm64.tar.gz          # extracts `gori` + `lib/`
sudo mkdir -p /usr/local/opt/gori
sudo cp -R gori lib /usr/local/opt/gori/
sudo ln -sf /usr/local/opt/gori/gori /usr/local/bin/gori
```

> The binaries are ad-hoc signed. If Gatekeeper blocks the download, clear the quarantine flag: `xattr -dr com.apple.quarantine /usr/local/opt/gori`. Installing via [Homebrew](#homebrew) avoids this.

### Windows

The Windows binary is statically linked, so there is nothing else to install and no DLL beside it. Rename it to `gori.exe` and put it in a folder on your `PATH`:

```powershell
New-Item -ItemType Directory -Force "$env:LOCALAPPDATA\Programs\gori" | Out-Null
Move-Item gori-v*-windows-x86_64.exe "$env:LOCALAPPDATA\Programs\gori\gori.exe"
# then add that folder to your user PATH (Settings → Environment Variables)
```

Run the TUI in Windows Terminal. The classic console window, which opens when you double-click the `.exe` or run it from `cmd.exe`, can drop border lines and overlap a few symbols, depending on its font. `gori update` replaces the `.exe` in place. `GORI_HOME` defaults to `%USERPROFILE%\.gori`.

## Claude Desktop extension {#claude-desktop-extension}

Claude Desktop installs an MCP server from an [MCP Bundle](https://github.com/modelcontextprotocol/mcpb) (a `.mcpb` file) in one step: double-click it, drop it onto the Claude window, or choose Settings → Extensions → Advanced settings → Install Extension. Each [release](https://github.com/hahwul/gori/releases/latest) attaches one bundle per platform. The bundle contains that platform's gori binary, so gori does not have to be on `PATH` first.

| Platform | Bundle |
|----------|--------|
| macOS Apple Silicon | [`gori-osx-arm64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-osx-arm64.mcpb) |
| macOS Intel | [`gori-osx-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-osx-x86_64.mcpb) |
| Windows x86_64 | [`gori-windows-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-windows-x86_64.mcpb) |
| Linux x86_64 | [`gori-linux-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-linux-x86_64.mcpb) |
| Linux arm64 | [`gori-linux-arm64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-linux-arm64.mcpb) |

Official Claude Desktop runs on macOS and Windows. The Linux bundles are for unofficial Linux builds of the app.

The installed server runs `gori mcp --no-project --tools=@recon`. Claude's working directory is not an engagement, so the server starts unbound and the agent lists or creates a project before it reads traffic. `@recon` is the tool profile `gori mcp --install-*` writes: read and map a capture, replay a request, record issues and notes. This install does not put `gori` on your `PATH` and does not install the TUI. Those still come from a channel above.

The macOS bundle carries the same `lib/` directory as the tarball, and the binary is ad-hoc signed the same way. If the extension fails to start, clear the quarantine flag on the copy Claude extracted, as in the [macOS](#macos) note above.

A bundle and a `claude_desktop_config.json` entry from `gori mcp --install-claude` are two servers. Enable one of them. Use `--install-claude` when you want to pin a project, a database, or a different tool profile; the bundle always starts unbound on `@recon`.

The links above are the version-less names, the same idea as the other release aliases. The versioned file (`gori-v*-osx-arm64.mcpb`, and the same shape for the other rows) is published beside it, and `SHA256SUMS` lists both.

## Build from Source

### Prerequisites

- **Crystal** `>= 1.21.0`
- **pkg-config**
- **SQLite** (including development headers)
- **Git**, to clone the repository
- **CMake**, curl, and tar with xz support, to build the pinned HTTP/3 libraries

#### System libraries (Brotli / Zstd)

By default gori links against native decoders so it can display HTTP bodies sent with `Content-Encoding: br` (Brotli) and `zstd`. Install them before building:

| Platform | Command |
|----------|---------|
| macOS (Homebrew) | `brew install brotli zstd sqlite` |
| Debian / Ubuntu | `sudo apt install libbrotli-dev libzstd-dev libsqlite3-dev` |

#### HTTP/3 libraries (ngtcp2 / nghttp3) {#http3-libraries-ngtcp2-nghttp3}

HTTP/3 links two more native libraries: **ngtcp2**, with its OpenSSL adapter `libngtcp2_crypto_ossl`, and **nghttp3**. They need **OpenSSL 3.5 or newer**.

`scripts/build-quic-deps.sh` builds ngtcp2 1.26.0 and nghttp3 1.19.0 as static libraries in `.quic-deps` against the OpenSSL found by `pkg-config`. `ruto quic-deps` runs that script. `ruto build` runs it when `pkg-config` cannot find all three HTTP/3 libraries. The build needs CMake, curl, and tar with xz support.

| Platform | Command |
|----------|---------|
| macOS (Homebrew) | `brew install cmake` |
| Debian / Ubuntu | `sudo apt install cmake curl xz-utils` |

macOS already includes curl and a tar that reads xz.

Skip the script and the `export` if your system already provides both libraries and the OpenSSL adapter. On macOS, `brew install libngtcp2 libnghttp3` also works if they link against the same OpenSSL as Crystal. With older OpenSSL, [build without HTTP/3](#building-without-http-3). Windows builds use one vcpkg OpenSSL for both Crystal and ngtcp2. New snap builds use core26 and build the libraries against its OpenSSL.

### Build

```bash
git clone https://github.com/hahwul/gori
cd gori
scripts/build-quic-deps.sh
export PKG_CONFIG_PATH="$PWD/.quic-deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
shards build --release
```

Neither `shards build` nor `crystal build` searches `.quic-deps` automatically. Repeat the `export` from the repository root in each new shell. For a custom install directory, use the line printed by `scripts/build-quic-deps.sh [PREFIX]`.

If linking fails with an error such as `ld: library 'nghttp3' not found`, run `pkg-config --modversion libnghttp3 libngtcp2 libngtcp2_crypto_ossl` in the same shell. It should print all three versions.

The release binary is written to `bin/gori`. Move it somewhere on your `PATH`:

```bash
cp bin/gori /usr/local/bin/
```

For a debug build, run `ruto build` after cloning. If `pkg-config` cannot find all three HTTP/3 libraries, the recipe downloads the pinned sources, checks their SHA256 hashes and builds them in `.quic-deps`. Install CMake first. The [HTTP/3 libraries](#http3-libraries-ngtcp2-nghttp3) section lists the packages. Both `ruto build` and `ruto test` reuse that directory without a manual `export`. To prepare the libraries alone, run `ruto quic-deps`.

### Optional UTF-8 validation for note exports {#simdutf}

By default, gori uses Crystal to validate UTF-8 in note bodies when exporting JSON. For large exports, `shards build -Dwith_simdutf` enables [simdutf](https://github.com/simdutf/simdutf)'s experimental C API. Install the full shared library so the linker and runtime loader can find `simdutf_validate_utf8` (tested with simdutf 9.6.0). Both builds use Crystal to replace invalid bytes.

### Building without Brotli / Zstd

If those libraries are unavailable, build without them. Gzip and deflate decoding (from the Crystal standard library) keep working. Brotli and Zstd bodies show a "decoder not built in" note:

```bash
shards build --release -Dwithout_native_codecs
```

> If linking fails with undefined `BrotliDecoder*` symbols, `libbrotlidec` is missing or `pkg-config` cannot find it. Install `brotli` (see above) or use `-Dwithout_native_codecs`.

### Building without HTTP/3 {#building-without-http-3}

Without ngtcp2, nghttp3 or OpenSSL 3.5, build without both libraries:

```bash
shards build --release -Dwithout_http3
# or: crystal build src/main.cr -Dwithout_http3
```

Every HTTP/3 entry point then says it is not built in (`--http3`, MCP `http3:true`, the `http3` listener flag), and everything else is unchanged.

### Building on Windows

The Windows build uses [vcpkg](https://vcpkg.io/) to install SQLite (with FTS5), Brotli, Zstd, ngtcp2, nghttp3 and one OpenSSL 3.5 for both Crystal and ngtcp2. On a Windows Git Bash shell with Crystal and vcpkg installed, run the same build script as CI:

```bash
scripts/build-windows.sh src/main.cr bin/gori.exe --release --no-debug
```

The script checks out the pinned vcpkg baseline, selects vcpkg's OpenSSL for Crystal and the QUIC adapter, then links a static `.exe` with HTTP/3.

## Verify the Installation

```bash
gori --version
```

You should see `gori 0.12.0`.

## Run Without Installing

During development you can run directly from a checkout:

```bash
shards run gori
```

## Next Steps

Capture your first traffic in the [Quick Start](/getting-started/quick-start/).
