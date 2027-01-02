+++
title = "설치"
description = "curl, DEB, RPM, Chocolatey, Homebrew, AUR, Snap, Nix, Docker, 사전 빌드 바이너리(Linux, macOS, Windows), 또는 소스에서 gori를 설치합니다."
weight = 10

[extra]
card_description = "패키지 관리자나 바이너리로 설치하거나 소스에서 직접 빌드합니다."
+++

gori는 [Crystal](https://crystal-lang.org/)로 작성되었습니다. 아래에서 사전 빌드된 채널을 고르거나, 플랫폼에 맞는 것이 없으면 [소스에서 빌드](#build-from-source)하세요. `gori`가 `PATH`에 올라가면 [설치 확인](#verify-the-installation)으로 넘어가세요.

**HTTP/3**은 v0.11.1 이후 `main`에 추가됐습니다. 새 macOS·Linux·Windows 릴리스 빌드와 새 [Snap](#snap) 빌드에는 HTTP/3이 포함됩니다. 이미 게시된 v0.11.1 패키지에는 HTTP/3이 없습니다.

## 빠른 설치 (curl) {#quick-install-curl}

macOS와 Linux용 한 줄 명령입니다. OS/아키텍처를 감지해 알맞은 [GitHub Release](https://github.com/hahwul/gori/releases/latest) 자산을 내려받고 `gori`를 `PATH`에 올립니다:

```bash
curl -fsSL https://gori.hahwul.com/install.sh | bash
```

`/usr/local`에 쓸 수 있으면 그 아래에, 아니면 `~/.local`에 설치합니다. `GORI_INSTALL_PREFIX`로 재정의할 수 있습니다. 설치 후에는 `gori update`가 바이너리를 스스로 업데이트합니다(Chocolatey / Homebrew / Snap / AUR로 설치했다면 그쪽으로 안내합니다).

### GitHub rate limit에 걸린 경우 {#if-you-hit-a-github-rate-limit}

설치 스크립트는 최신 릴리스가 무엇인지 GitHub API에 묻는데, 이 API는 **비인증 요청을 IP당 시간당 60회**만 허용합니다. 공용 CI나 NAT 뒤에서는 `403`이 돌아올 수 있습니다. 설치 스크립트와 `gori update` 모두 rate limit이 없는 릴리스 리다이렉트로 자동 폴백하므로 계속 동작하며, `resolved v0.12.0 via ... (no API call)` 같은 줄이 보입니다.

인증 시 한도인 5000회/시간을 쓰려면 토큰을 먼저 export하세요. `curl` 앞에 붙이면 동작하지 않습니다. 스크립트는 파이프로 연결된 `bash`에서 실행되므로 `curl`에만 걸린 변수는 상속되지 않습니다:

```bash
export GITHUB_TOKEN=<personal access token>
curl -fsSL https://gori.hahwul.com/install.sh | bash
```

`GORI_GITHUB_TOKEN`과 `GH_TOKEN`도 동일하게 동작하며, `gori update`도 같은 변수를 읽습니다. 공개 저장소 읽기 권한만 있으면 됩니다.

### 직접 다운로드 (Dockerfile, CI) {#direct-download-dockerfiles-ci}

독립 실행 바이너리와 압축 파일은 버전이 없는 사본도 함께 올라갑니다. 버전 조회도 API 호출도 없이 고정된 URL로 최신 빌드를 받을 수 있습니다. v0.2.0부터 제공되며, 그 이전 릴리스에는 버전이 붙은 이름만 있습니다:

```bash
# Linux x86_64 / arm64: 정적 바이너리
curl -fsSL -o gori https://github.com/hahwul/gori/releases/latest/download/gori-linux-x86_64 && chmod +x gori

# macOS arm64 / x86_64: gori와 lib/이 담긴 tarball
curl -fsSL -o gori.tar.gz https://github.com/hahwul/gori/releases/latest/download/gori-osx-arm64.tar.gz

# Windows x86_64: 단독 실행 .exe
curl -fsSL -o gori.exe https://github.com/hahwul/gori/releases/latest/download/gori-windows-x86_64.exe
```

버전이 붙은 이름(`gori-v0.12.0-linux-x86_64`)도 계속 게시되니, 특정 빌드에 고정하려면 그쪽을 쓰세요.

각 릴리스에는 버전이 붙은 파일과 버전이 없는 사본의 체크섬을 담은 `SHA256SUMS`도 함께 올라갑니다. 설치 스크립트와 `gori update`는 이 파일로 자동 검증합니다. 설치 스크립트는 검증에 성공하면 `sha256 verified`를 출력하고, 검증할 수 없으면 설치하지 않습니다. `SHA256SUMS`가 없거나(릴리스는 파일 업로드가 끝나기 전 몇 분 동안 먼저 보일 수 있습니다), 그 에셋에 해당하는 줄이 없거나, 머신에 `sha256sum`/`shasum`이 없는 경우입니다. 그래도 설치하려면 `GORI_INSTALL_ALLOW_UNVERIFIED=1`을 설정하세요. 경고와 함께 설치합니다. 체크섬이 맞지 않으면 언제나 거부합니다. 직접 받은 파일을 확인하려면:

```bash
curl -fsSL -O https://github.com/hahwul/gori/releases/latest/download/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS       # Linux
shasum -a 256 -c --ignore-missing SHA256SUMS   # macOS
```

## Linux 패키지 {#linux-packages}

[GitHub Releases](https://github.com/hahwul/gori/releases/latest)에서 같은 릴리스의 `SHA256SUMS`와 패키지 하나를 받으세요.
x86_64는 `amd64.deb` 또는 `x86_64.rpm`으로, ARM64는 `arm64.deb` 또는 `aarch64.rpm`으로 끝나는 파일을 선택하세요.

두 파일만 있는 디렉터리에서 체크섬을 검증하세요. 패키지 이름 옆에 `OK`가 표시되면 배포판에 맞는 설치 명령 하나를 실행하세요.

```bash
sha256sum -c --ignore-missing SHA256SUMS
sudo apt install ./gori_*.deb    # Debian 또는 Ubuntu
sudo dnf install ./gori-*.rpm    # Fedora 또는 RHEL
```

패키지 관리자가 `/usr/bin/gori`를 관리합니다. 릴리스 파일을 설치해도 패키지 저장소는 추가되지 않습니다.
업그레이드할 때는 새 릴리스 파일로 같은 절차를 반복하세요. `gori update`는 설치된 파일을 그대로 두고 업그레이드 방법을 안내합니다.

## Homebrew {#homebrew}

**macOS**(Apple Silicon 및 Intel)와 **Linux**(x86_64 및 arm64)에서 동작합니다:

```bash
brew install hahwul/gori/gori
```

위 명령은 gori 포뮬러만 신뢰합니다. tap 전체를 신뢰하려면 다음 명령을 실행하세요.

```bash
brew tap hahwul/gori
brew trust hahwul/gori
brew install gori
```

macOS 보틀은 링크된 모든 dylib를 바이너리 옆에 함께 번들한 자립형 tarball이고, Linux 보틀은 정적 빌드입니다. 어느 쪽도 추가 Homebrew 의존성을 끌어오지 않습니다.

## Chocolatey (Windows) {#chocolatey-windows}

[Chocolatey 커뮤니티 저장소](https://community.chocolatey.org/packages/gori)에서 설치합니다:

```powershell
choco install gori
```

패키지는 v0.8.0부터 제공되는 Windows x86_64 바이너리를 설치합니다. `gori update`는 Chocolatey 설치를 인식해 `choco upgrade gori -y`를 안내합니다. Windows는 실행 중인 `gori.exe`를 교체하지 않으므로, gori를 닫고 관리자 셸에서 실행하세요.

## Arch Linux (AUR) {#arch-linux-aur}

**x86_64**용 바이너리 패키지가 [AUR](https://aur.archlinux.org/packages/gori)에 게시되어 있습니다. 원하는 AUR 헬퍼로 설치하세요:

```bash
yay -S gori
# or
paru -S gori
```

## Snap {#snap}

릴리스마다 strict confinement 스냅이 Snap Store에 게시됩니다. **Linux x86_64**용입니다:

```bash
sudo snap install gori
```

strict confinement에서는 홈의 숨김 디렉터리에 접근할 수 없으므로, 스냅의 `GORI_HOME`(설정, 루트 CA, 프로젝트 데이터베이스)은 `~/.gori`가 아니라 `~/snap/gori/common`입니다. `gori update`는 스냅 설치를 인식해 `snap refresh gori`를 출력합니다(`PATH`에 `snap` 명령이 있으면 `gori update --exec`가 바로 실행합니다).

새 스냅 빌드는 core26의 OpenSSL 3.5를 사용하며 HTTP/3을 포함합니다. 고정 버전의 ngtcp2와 nghttp3를 빌드 시 gori에 링크합니다. 이미 게시된 v0.11.1 스냅에는 HTTP/3이 없습니다.

## Nix {#nix}

이 저장소는 [플레이크(flake)](https://wiki.nixos.org/wiki/Flakes)이므로, 설치하지 않고 바로 실행할 수 있습니다:

```bash
nix run github:hahwul/gori
```

프로필에 설치하려면:

```bash
nix profile install github:hahwul/gori
```

NixOS / home-manager 설정에 입력(input)으로 고정할 수도 있습니다:

```nix
{
  inputs.gori.url = "github:hahwul/gori";

  # 이후 패키지 목록에서:
  #   inputs.gori.packages.${pkgs.system}.default

  # 또는 오버레이를 한 번 얹으면 어디서든 `pkgs.gori`로 쓸 수 있습니다. 사용할 때마다
  # ${system}을 적을 필요가 없고, gori도 설정의 나머지와 같은 nixpkgs로 빌드됩니다:
  #   nixpkgs.overlays = [ inputs.gori.overlays.default ];
}
```

다른 채널과 달리 이 채널은 소스에서 빌드합니다. nixpkgs의 Crystal이 gori가 요구하는 버전보다 한 단계 낮아, 플레이크가 컴파일러를 직접 고정하며 첫 빌드에서는 컴파일러도 함께 컴파일합니다. 몇 분이 걸리고 이후로는 캐시됩니다. Brotli와 Zstd 디코딩이 포함되며 호스트에 따로 준비할 것은 없습니다. HTTP/3는 그 nixpkgs의 ngtcp2와 nghttp3으로 링크되며, 어댑터가 요구하는 3.5보다 새로운 그 배포판의 OpenSSL(현재 락은 3.6)을 상대로 빌드됩니다.

Linux(x86_64 및 arm64)와 Apple Silicon macOS를 지원합니다. nixpkgs가 Intel macOS 지원을 중단했으므로, 그쪽에서는 [Homebrew](#homebrew)나 [사전 빌드 바이너리](#pre-built-binary)를 사용하세요.

`nix develop`을 실행하면 Crystal, shards, `ruto`와 링크되는 라이브러리가 갖춰진 셸로 들어갑니다. [gori를 개발](https://github.com/hahwul/gori/blob/main/.github/CONTRIBUTING.md)하는 데 필요한 것이 모두 들어 있습니다.

## Docker {#docker}

멀티 아키텍처 이미지(x86_64 및 arm64)가 GitHub Container Registry에 [`ghcr.io/hahwul/gori`](https://github.com/hahwul/gori/pkgs/container/gori)로 게시되어 있습니다.

TUI는 터미널이 필요하므로 대화식으로 실행하세요. 설정과 루트 CA가 재시작 후에도 유지되도록 `/data`(컨테이너 내부의 `GORI_HOME`)에 볼륨을 마운트하고, 호스트에서 프록시에 접근할 수 있도록 `0.0.0.0`에 바인딩하세요:

```bash
docker run --rm -it \
  -v gori:/data \
  -p 8070:8070 \
  ghcr.io/hahwul/gori --listen 0.0.0.0
```

> `/data` 볼륨을 마운트하지 않으면 루트 CA가 매 실행마다 재생성되며, 매번 다시 신뢰해야 합니다. 기본 바인드 호스트는 `127.0.0.1`이라 컨테이너 외부에서 접근할 수 없으므로 `--listen 0.0.0.0`이 필요합니다.

헤드리스 하위 명령은 TTY가 필요 없습니다:

```bash
docker run --rm    -v gori:/data ghcr.io/hahwul/gori run history
docker run --rm -i -v gori:/data ghcr.io/hahwul/gori mcp
```

시간은 기본적으로 UTC로 표시됩니다. 존 이름을 넘기면 로컬 시간으로 나옵니다:

```bash
docker run --rm -it -v gori:/data -p 8070:8070 -e TZ=Asia/Seoul \
  ghcr.io/hahwul/gori --listen 0.0.0.0
```

### Apple container {#apple-container}

Apple의 [`container`](https://github.com/apple/container)(macOS 26 이상, Apple Silicon)는 같은 이미지를 같은 플래그로 실행합니다. `-v gori:/data`는 네임드 볼륨을 알아서 만들고, `-it`는 TUI에 터미널을 주며, `gori mcp`에는 `-i`만 있으면 됩니다:

```bash
container run --rm -it \
  -v gori:/data \
  -p 8070:8070 \
  ghcr.io/hahwul/gori --listen 0.0.0.0
```

컨테이너마다 호스트의 `vmnet` 네트워크에서 자기 IP를 받으므로 포트 게시는 선택입니다. `container ls`가 주소를 출력하며, 클라이언트 프록시를 `<ip>:8070`으로 지정할 수 있습니다.

`container build -f packaging/docker/Dockerfile -t gori:dev .`로 소스에서 이미지를 빌드할 수 있으며, `packaging/docker/Dockerfile.dockerignore`를 읽습니다. Dockerfile 옆의 무시 목록만 찾으므로 BuildKit과 달리 컨텍스트 루트의 `.dockerignore`로 되돌아가지 않습니다. 빌더는 자체 VM에서 동작하므로 호스트의 `HTTP_PROXY`를 상속하지 않으며, 기본값이 CPU 2개에 2 GB입니다(`container builder status`). 그 크기에서는 gori의 `--release` 빌드가 한 시간을 훌쩍 넘기므로, 먼저 늘려 두는 편이 좋습니다:

```bash
container builder stop
container builder start --cpus 8 --memory 8g
```

## 사전 빌드 바이너리 {#pre-built-binary}

macOS와 Linux용 독립 실행 바이너리가 모든 [GitHub Release](https://github.com/hahwul/gori/releases/latest)에 첨부되며, Windows(x86_64)용은 v0.8.0부터 제공됩니다. 플랫폼별 지원 등급과 Windows에서 알려진 한계는 [플랫폼 지원](/ko/reference/platform-support/)에 정리되어 있습니다.

| 플랫폼 | 자산 |
|----------|-------|
| Linux x86_64 | `gori-v*-linux-x86_64` |
| Linux arm64 | `gori-v*-linux-arm64` |
| macOS Apple Silicon | `gori-v*-osx-arm64.tar.gz` |
| macOS Intel | `gori-v*-osx-x86_64.tar.gz` |
| Windows x86_64 | `gori-v*-windows-x86_64.exe` |

### Linux {#linux}

Linux 바이너리는 정적으로 링크(musl)된 자립형입니다. 하나를 내려받아 실행 권한을 주고 `PATH`로 옮기세요:

```bash
chmod +x gori-v*-linux-x86_64
sudo mv gori-v*-linux-x86_64 /usr/local/bin/gori
```

### macOS {#macos}

macOS 아카이브는 자립형입니다. 의존 dylib를 모두 바이너리 옆의 `lib/` 폴더에 번들하고, 바이너리를 기준으로 상대 경로를 해석합니다. **`gori`와 `lib/`를 함께 두세요.** 안정적인 위치에 압축을 풀고 바이너리를 `PATH`에 링크하세요:

```bash
tar xzf gori-v*-osx-arm64.tar.gz          # extracts `gori` + `lib/`
sudo mkdir -p /usr/local/opt/gori
sudo cp -R gori lib /usr/local/opt/gori/
sudo ln -sf /usr/local/opt/gori/gori /usr/local/bin/gori
```

> 바이너리는 ad-hoc 서명되어 있습니다. Gatekeeper가 다운로드를 차단하면 `xattr -dr com.apple.quarantine /usr/local/opt/gori`로 격리 플래그를 지우세요. [Homebrew](#homebrew)로 설치하면 이 문제를 피할 수 있습니다.

### Windows {#windows}

Windows 바이너리는 정적 링크되어 있어 따로 설치할 것도, 옆에 둘 DLL도 없습니다. `gori.exe`로 이름을 바꿔 `PATH`에 있는 폴더에 두세요:

```powershell
New-Item -ItemType Directory -Force "$env:LOCALAPPDATA\Programs\gori" | Out-Null
Move-Item gori-v*-windows-x86_64.exe "$env:LOCALAPPDATA\Programs\gori\gori.exe"
# 그다음 그 폴더를 사용자 PATH에 추가합니다 (설정 → 환경 변수)
```

TUI는 Windows Terminal에서 실행하세요. `.exe`를 더블클릭하거나 `cmd.exe`에서 실행할 때 열리는 기본 콘솔 창에서는 글꼴에 따라 테두리 선이 빠지거나 일부 기호가 겹쳐 보일 수 있습니다. `gori update`는 `.exe`를 제자리에서 교체합니다. `GORI_HOME`의 기본값은 `%USERPROFILE%\.gori`입니다.

## Claude Desktop 확장 {#claude-desktop-extension}

Claude Desktop은 [MCP Bundle](https://github.com/modelcontextprotocol/mcpb)(`.mcpb` 파일)로 MCP 서버를 한 번에 설치합니다. 파일을 더블클릭하거나, Claude 창에 끌어다 놓거나, 설정 → Extensions → Advanced settings → Install Extension에서 고르면 됩니다. 각 [릴리스](https://github.com/hahwul/gori/releases/latest)에는 플랫폼마다 번들 하나가 붙습니다. 번들 안에 그 플랫폼의 gori 바이너리가 들어 있으므로, 미리 `PATH`에 gori가 없어도 됩니다.

| 플랫폼 | 번들 |
|--------|------|
| macOS Apple Silicon | [`gori-osx-arm64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-osx-arm64.mcpb) |
| macOS Intel | [`gori-osx-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-osx-x86_64.mcpb) |
| Windows x86_64 | [`gori-windows-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-windows-x86_64.mcpb) |
| Linux x86_64 | [`gori-linux-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-linux-x86_64.mcpb) |
| Linux arm64 | [`gori-linux-arm64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-linux-arm64.mcpb) |

공식 Claude Desktop은 macOS와 Windows에서 동작합니다. Linux 번들은 비공식 Linux 빌드용입니다.

설치되면 `gori mcp --no-project --tools=@recon`으로 서버가 뜹니다. Claude의 작업 디렉터리는 engagement가 아니므로 서버는 unbound로 시작하고, 에이전트가 트래픽을 읽기 전에 프로젝트를 나열하거나 만듭니다. `@recon`은 `gori mcp --install-*`가 기록하는 도구 프로필입니다. 캡처를 읽고 맵하고, 요청을 다시 보내고, 이슈와 노트를 남깁니다. 이 설치는 `gori`를 `PATH`에 올리지 않고 TUI도 설치하지 않습니다. 그 둘은 위의 채널로 설치합니다.

macOS 번들에는 tarball과 같은 `lib/` 디렉터리가 들어 있고, 바이너리도 같은 방식으로 ad-hoc 서명되어 있습니다. 확장이 시작되지 않으면 Claude가 풀어 둔 복사본의 격리 플래그를 [macOS](#macos) 절과 같이 지우세요.

번들과 `gori mcp --install-claude`가 쓰는 `claude_desktop_config.json` 항목은 서버가 둘입니다. 하나만 켜 두세요. 프로젝트나 데이터베이스를 고정하거나 다른 도구 프로필을 쓰려면 `--install-claude`를 쓰고, 번들은 항상 unbound와 `@recon`으로 시작합니다.

위 링크는 버전이 빠진 이름입니다. 다른 릴리스 별칭과 같습니다. 버전이 붙은 파일(`gori-v*-osx-arm64.mcpb`, 다른 행도 같은 꼴)이 그 옆에 올라가고, `SHA256SUMS`에는 둘 다 적힙니다.

## 소스에서 빌드 {#build-from-source}

### 사전 요구 사항 {#prerequisites}

- **Crystal** `>= 1.21.0`
- **pkg-config**
- **SQLite** (개발용 헤더 포함)
- 리포지터리를 클론할 **Git**
- HTTP/3 고정 라이브러리를 빌드할 **CMake**, curl, xz를 푸는 tar

#### 시스템 라이브러리 (Brotli / Zstd) {#system-libraries-brotli-zstd}

기본적으로 gori는 네이티브 디코더에 링크하여 `Content-Encoding: br`(Brotli)와 `zstd`로 전송된 HTTP 본문을 표시할 수 있습니다. 빌드 전에 설치하세요:

| 플랫폼 | 명령 |
|----------|---------|
| macOS (Homebrew) | `brew install brotli zstd sqlite` |
| Debian / Ubuntu | `sudo apt install libbrotli-dev libzstd-dev libsqlite3-dev` |

#### HTTP/3 라이브러리 (ngtcp2 / nghttp3) {#http3-libraries-ngtcp2-nghttp3}

HTTP/3을 위해 네이티브 라이브러리 둘을 더 링크합니다. OpenSSL 어댑터 `libngtcp2_crypto_ossl`을 포함한 **ngtcp2**와 **nghttp3**입니다. 이 둘은 **OpenSSL 3.5 이상**이 필요합니다.

`scripts/build-quic-deps.sh`는 `pkg-config`가 찾은 OpenSSL로 ngtcp2 1.26.0과 nghttp3 1.19.0을 빌드해 `.quic-deps`에 정적 라이브러리로 설치합니다. `ruto quic-deps`가 이 스크립트를 실행합니다. `ruto build`는 `pkg-config`가 HTTP/3 라이브러리 세 개를 찾지 못할 때 같은 스크립트를 실행합니다. 이 빌드에는 CMake, curl, xz를 푸는 tar가 필요합니다.

| 플랫폼 | 명령 |
|--------|------|
| macOS (Homebrew) | `brew install cmake` |
| Debian / Ubuntu | `sudo apt install cmake curl xz-utils` |

macOS에는 curl과 xz를 푸는 tar가 이미 있습니다.

시스템에 두 라이브러리와 OpenSSL 어댑터가 이미 있다면 스크립트 실행과 `export`를 건너뛰세요. macOS에서는 Crystal과 같은 OpenSSL에 링크되는 경우 `brew install libngtcp2 libnghttp3`로 설치할 수도 있습니다. OpenSSL 버전이 낮으면 [HTTP/3 없이 빌드](#building-without-http-3)하세요. Windows 빌드는 Crystal과 ngtcp2에 같은 vcpkg OpenSSL을 사용합니다. 새 스냅 빌드는 core26의 OpenSSL에 맞춰 두 라이브러리를 빌드합니다.

### 빌드 {#build}

```bash
git clone https://github.com/hahwul/gori
cd gori
scripts/build-quic-deps.sh
export PKG_CONFIG_PATH="$PWD/.quic-deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
shards build --release
```

`shards build`와 `crystal build`는 `.quic-deps`를 자동으로 찾지 않습니다. 새 셸을 열면 저장소 루트에서 위 `export`를 다시 실행하세요. 다른 디렉터리에 설치했다면 `scripts/build-quic-deps.sh [PREFIX]`가 출력한 `export`를 사용하세요.

`ld: library 'nghttp3' not found` 등 링크 오류가 나면 같은 셸에서 `pkg-config --modversion libnghttp3 libngtcp2 libngtcp2_crypto_ossl`을 실행하세요. 버전이 세 줄 모두 나와야 합니다.

릴리스 바이너리는 `bin/gori`에 생성됩니다. `PATH`에 있는 위치로 옮기세요:

```bash
cp bin/gori /usr/local/bin/
```

디버그 빌드는 클론한 뒤 `ruto build`를 실행하면 됩니다. `pkg-config`가 HTTP/3 라이브러리 세 개 중 하나라도 찾지 못하면 고정 버전의 소스를 내려받아 SHA256 해시를 검증하고 `.quic-deps`에 빌드합니다. 그 단계 전에 CMake를 설치하세요. 패키지 이름은 [HTTP/3 라이브러리](#http3-libraries-ngtcp2-nghttp3) 절에 있습니다. 이후 `ruto build`와 `ruto test`는 별도 `export` 없이 이 디렉터리를 사용합니다. 라이브러리만 미리 준비하려면 `ruto quic-deps`를 실행하세요.

### 노트 내보내기용 UTF-8 검증 옵션 {#simdutf}

노트를 JSON으로 내보낼 때 gori는 기본적으로 Crystal로 노트 본문의 UTF-8을 검증합니다. 대량으로 내보낼 때는 `shards build -Dwith_simdutf`로 [simdutf](https://github.com/simdutf/simdutf)의 실험적 C API를 사용할 수 있습니다. 링커와 런타임 로더가 `simdutf_validate_utf8`을 찾을 수 있도록 전체 공유 라이브러리를 설치하세요(simdutf 9.6.0에서 테스트). 두 빌드 모두 잘못된 바이트는 Crystal로 대체합니다.

### Brotli / Zstd 없이 빌드 {#building-without-brotli-zstd}

해당 라이브러리를 사용할 수 없다면 이를 빼고 빌드하세요. Gzip과 deflate 디코딩(Crystal 표준 라이브러리 제공)은 계속 동작합니다. Brotli와 Zstd 본문에는 "decoder not built in" 안내가 표시됩니다:

```bash
shards build --release -Dwithout_native_codecs
```

> 정의되지 않은 `BrotliDecoder*` 심볼 때문에 링크가 실패하면, `libbrotlidec`이 없거나 `pkg-config`가 찾지 못하는 것입니다. `brotli`를 설치하거나(위 참조) `-Dwithout_native_codecs`를 사용하세요.

### HTTP/3 없이 빌드 {#building-without-http-3}

ngtcp2, nghttp3, OpenSSL 3.5 중 하나라도 없다면 두 라이브러리를 빼고 빌드하세요:

```bash
shards build --release -Dwithout_http3
# 또는: crystal build src/main.cr -Dwithout_http3
```

그러면 HTTP/3의 모든 진입점(`--http3`, MCP `http3:true`, `http3` 리스너 플래그)이 HTTP/3이 빌드에 들어 있지 않다고 알리고, 나머지는 그대로입니다.

### Windows에서 빌드 {#building-on-windows}

Windows 빌드는 [vcpkg](https://vcpkg.io/)로 SQLite(FTS5 포함), Brotli, Zstd, ngtcp2, nghttp3와 Crystal·ngtcp2가 함께 사용할 OpenSSL 3.5를 설치합니다. Windows Git Bash에서 Crystal과 vcpkg를 설치한 뒤 CI와 같은 빌드 스크립트를 실행하세요:

```bash
scripts/build-windows.sh src/main.cr bin/gori.exe --release --no-debug
```

스크립트는 고정된 vcpkg 기준 버전을 체크아웃하고 Crystal과 QUIC 어댑터가 같은 vcpkg OpenSSL을 사용하도록 설정한 뒤 HTTP/3을 포함한 정적 `.exe`를 링크합니다.

## 설치 확인 {#verify-the-installation}

```bash
gori --version
```

`gori 0.12.0`이 표시되어야 합니다.

## 설치 없이 실행 {#run-without-installing}

개발 중에는 체크아웃한 위치에서 바로 실행할 수 있습니다:

```bash
shards run gori
```

## 다음 단계 {#next-steps}

[빠른 시작](/ko/getting-started/quick-start/)에서 첫 트래픽을 캡처하세요.
