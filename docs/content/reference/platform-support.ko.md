+++
title = "플랫폼 지원"
description = "gori가 지원하는 운영체제와 아키텍처, 지원 등급별 보장 내용, Windows에서 알려진 한계."
weight = 7
+++

gori는 macOS, Linux, Windows용 단일 바이너리로 배포됩니다. 릴리스 대상마다 그 바이너리를 담은 Claude Desktop 번들(`.mcpb`)도 올라갑니다. [Claude Desktop 확장](/ko/getting-started/installation/#claude-desktop-extension)을 참고하세요. 플랫폼은 보장 수준이 다른 두 등급(tier)으로 나뉩니다. 플랫폼 이름은 릴리스 자산 이름(`linux-arm64`, `osx-x86_64`)처럼 OS와 CPU 아키텍처로 부릅니다. gori는 Crystal로 빌드되므로 각 플랫폼은 컴파일러의 [플랫폼 지원](https://crystal-lang.org/reference/1.21/syntax_and_semantics/platform_support.html) 수준에도 영향을 받습니다.

## Tier 1 {#tier-1}

Tier 1은 "gori 전부가 동작하는" 플랫폼입니다. 각 플랫폼은 다음을 만족합니다.

- 모든 [GitHub Release](https://github.com/hahwul/gori/releases/latest)에 사전 빌드 바이너리가 올라가고, [curl 설치 스크립트](/ko/getting-started/installation/#quick-install-curl)와 [Homebrew](/ko/getting-started/installation/#homebrew)로 설치할 수 있습니다.
- CI나 릴리스 과정에서 소스로 빌드되고, 릴리스 바이너리는 게시 전에 실행해 봅니다.
- 매일 쓰입니다. gori는 macOS에서 개발되고, 스펙 스위트는 CI의 Linux x86_64에서 돕니다(PR마다 변경에 대응하는 스펙, `main` 푸시마다 전체 스위트).
- 플랫폼 고유의 알려진 한계가 없습니다.

| 대상 | 릴리스 자산 | 그 밖의 채널 | 검증 방식 |
|------|-------------|--------------|-----------|
| macOS arm64 (Apple Silicon) | `gori-v*-osx-arm64.tar.gz` | Nix | 일상 개발 환경. 릴리스 빌드가 패키징한 tarball에서 `--version` 실행 |
| macOS x86_64 (Intel) | `gori-v*-osx-x86_64.tar.gz` | — | 릴리스 빌드가 패키징한 tarball에서 `--version` 실행 |
| Linux x86_64 | `gori-v*-linux-x86_64` (정적, musl) | AUR, Snap, Nix, Docker | PR마다 변경에 대응하는 스펙, `main` 푸시마다 전체 스펙 스위트. 릴리스 바이너리는 정적 링크 여부 확인 후 실행 |
| Linux arm64 | `gori-v*-linux-arm64` (정적, musl) | Nix, Docker | `main` 푸시마다 Docker 이미지를 네이티브로 빌드. 릴리스 바이너리는 정적 링크 여부 확인 후 실행 |

macOS와 Linux용 릴리스 빌드에는 v0.11.1 이후 `main`에 추가된 [HTTP/3](/ko/getting-started/installation/)이 포함됩니다. 새 Linux [Snap 빌드](/ko/getting-started/installation/#snap)는 core26의 OpenSSL 3.5를 사용해 HTTP/3을 포함합니다. 이미 게시된 v0.11.1 스냅에는 HTTP/3이 없습니다.

macOS와 Linux arm64에서는 CI가 스펙 스위트를 돌리지 않으므로, 이 대상에서만 나타나는 회귀는 CI가 잡지 못합니다.

## Tier 2 {#tier-2}

Tier 2는 "동작하지만 알려진 한계가 있는" 플랫폼입니다. 자체 CI에서 빌드되고 통과하며 릴리스 바이너리도 나오지만, 아래와 같은 알려진 한계가 있을 수 있습니다.

| 대상 | 릴리스 자산 | 그 밖의 채널 | 검증 방식 |
|------|-------------|--------------|-----------|
| Windows x86_64 | `gori-v*-windows-x86_64.exe` (정적) | Chocolatey | Crystal 코드를 건드리는 모든 PR마다: 네이티브 빌드, HTTP·HTTPS 요청 하나씩을 프록시한 뒤 프로젝트에서 다시 읽는 스모크 테스트, 실제 Windows 의사 콘솔(ConPTY)에서 TUI 구동, 파일 단위로 나눈 스펙 스위트 |

Windows 릴리스 바이너리는 v0.8.0부터 제공됩니다.

### Windows에서 알려진 한계 {#windows-gaps}

| 영역 | Windows에서는 |
|------|---------------|
| HTTP/3 | Windows 릴리스는 [HTTP/3 없이 빌드](/ko/getting-started/installation/#building-without-http-3)됩니다. Chocolatey와 Windows용 Claude Desktop 번들도 같은 바이너리를 사용합니다. |
| 콘솔 | TUI는 VT 시퀀스(Windows 10 1809 이상)가 필요합니다. 기본 Windows 콘솔에서는 ASCII 테두리와 기호를 쓰고, 콘솔이 RGB 색상을 16색 팔레트로 표시합니다. 캡처하거나 편집 중인 본문은 들어온 기호를 그대로 둡니다. 콘솔 글꼴이 Consolas 같은 라틴 글꼴이면, 세션 동안 한글이 두 칸을 채우도록 전각 글꼴(설치되어 있으면 Malgun Gothic)로 바꾸고 종료할 때 원래 글꼴로 되돌립니다. 어느 터미널에서든 같은 기호를 쓰려면 `GORI_ASCII=1`, 유니코드 테두리와 기호를 쓰려면 `GORI_ASCII=0`을 설정하세요. Windows Terminal에서 굵은 글자를 쓰려면 프로필의 [강조 텍스트 스타일](https://learn.microsoft.com/windows/terminal/customize-settings/profile-appearance#intense-text-formatting)을 Bold 또는 All로 설정하세요. |
| Windows Terminal 단축키 | gori Preferences에는 `Alt+,`를, Repeater나 Fuzzer의 프로토콜 전환에는 `Alt+V`를 사용하세요. Windows Terminal은 Ctrl 조합을 자체 설정과 붙여넣기에 사용합니다. |
| 시그널 | POSIX 시그널이 없습니다. Ctrl-C와 Ctrl-Break는 `INT`로, 콘솔 창 닫기·로그오프·종료는 `TERM`으로 처리합니다. 다만 후자는 Windows가 곧바로 프로세스를 끝내므로 정리 작업에 쓸 시간이 거의 없습니다. |
| [`gori run shell`](/ko/reference/cli/#run-shell) | 이 명령이 만드는 CA 번들은 시스템 루트 인증서에서 출발하는데, gori는 그 위치를 Unix 경로에서만 찾습니다. 그래서 Windows에서는 `SSL_CERT_FILE`이 이미 번들을 가리키고 있지 않으면 gori 루트만 담기고, 그 셸의 도구는 gori가 가로채지 않는 호스트(패스스루 호스트, `NO_PROXY` 대상)에서 TLS 검증에 실패합니다. 전체 번들을 `SSL_CERT_FILE`로 먼저 export해 두면 피할 수 있습니다. 이곳의 기본 `--print` 문법은 PowerShell입니다. |
| 파일 권한 | 루트 CA 키의 `0600` 같은 POSIX 모드가 적용되지 않습니다. `GORI_HOME`(`%USERPROFILE%\.gori`) 아래 파일의 접근 권한은 그 폴더 설정을 따릅니다. |
| `gori update` | Windows는 실행 중인 `.exe`를 덮어쓰지 못하므로, 기존 파일을 옆으로 옮긴 뒤 새 파일을 그 자리에 둡니다. 기존 파일이 아직 실행 중이면 남은 `.gori-update.old.*` 파일은 다음 `gori update`가 지웁니다. Chocolatey로 설치했다면 직접 교체하지 않고 `choco upgrade gori -y`만 출력합니다. gori를 닫고 관리자 셸에서 실행하세요. |
| 설치 스크립트 | curl 설치 스크립트는 macOS와 Linux 전용입니다. [Chocolatey](/ko/getting-started/installation/#chocolatey-windows)나 [직접 다운로드](/ko/getting-started/installation/#windows)를 쓰세요. |
| [gori가 보내는 메시지](/ko/guide/mcp/#messages-from-gori) | Claude Code의 인박스 소켓은 Unix 소켓이라 Windows에서는 찾지 못합니다. 운영자 메시지는 대신 다음 도구 결과나 `operator_messages`로 Claude Code에 전달됩니다. |
| 클립보드 | Windows 로컬 콘솔에서는 Windows 클립보드로 복사합니다. 원격 세션에서는 OSC 52를 사용합니다. |
| Statusline 명령 | `statusline.command`는 `cmd.exe /d /s /c`로 실행됩니다. Windows 셸 문법을 쓰거나 `sh`를 명시적으로 호출하세요. 타임아웃 시 명령의 자식 프로세스도 종료됩니다. |
| 프로그램 실행 | 외부 편집기와 `gori run shell --`은 VS Code의 `code`나 `npm` 같은 `.cmd` 및 `.bat` 런처를 실행할 수 있습니다. 배치 파일 경로와 인수에는 큰따옴표, `%`, `!`, 제어 문자를 사용할 수 없습니다. 훅 명령은 `.exe` 파일을 직접 실행합니다. |
| 메모장 | 저장한 뒤 gori로 돌아와 Enter를 누르세요. 메모장이 기존 창에서 파일을 열 수 있으므로 gori는 확인을 기다린 뒤 편집한 파일을 읽습니다. |
| 훅 명령 | Windows에서는 `C:\tools\x.exe`처럼 따옴표 없는 경로의 백슬래시를 그대로 사용합니다. 공백이 포함된 경로는 따옴표로 감싸세요. |
| 리스너 | Windows에서 `-l ::`는 IPv4와 IPv6 클라이언트를 모두 받습니다. IPv4만 받으려면 `0.0.0.0`을 사용하세요. |
| 테스트 범위 | 레거시 스키마 마이그레이션 스펙 파일 두 개(`spec/store/*_autoincrement_migration_spec.cr`)는 Windows에서 한 프로세스로 연달아 돌리면 멈추기 때문에 건너뜁니다. 그 마이그레이션 이전에 만든 프로젝트 데이터베이스의 업그레이드는 POSIX에서만 검증됩니다. |

## 지원하지 않는 플랫폼 {#not-supported}

이 플랫폼에는 릴리스 바이너리, 패키지, CI가 없습니다. 일부는 [소스에서 빌드](/ko/getting-started/installation/#build-from-source)할 수 있을지 모르지만 빌드되는지 확인하는 절차는 없습니다.

| 플랫폼 | 비고 |
|--------|------|
| Windows arm64 | gori 빌드 없음 |
| 32비트 x86·ARM Linux | gori 빌드 없음 |
| 32비트 Windows | gori 빌드 없음 |
| FreeBSD, OpenBSD | 소스 빌드 미검증 |
| 그 밖의 BSD, Android, Solaris | 소스 빌드 미검증. Android 기기나 에뮬레이터의 트래픽을 gori로 *보내는* 것은 지원합니다. [`gori run android`](/ko/reference/cli/#run-android)를 참고하세요 |
