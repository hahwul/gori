+++
title = "gori MCP와 AI 에이전트 설정"
description = "MCP로 AI 에이전트를 gori에 연결합니다. 클라이언트에 서버를 설치하고, 프로젝트를 고정하고, 첫 요청을 보냅니다."
weight = 30
+++

gori에는 같은 프로젝트와 엔진을 쓰는 진입점이 세 가지 있습니다. `gori`(사람이 쓰는 TUI), `gori run`([스크립트](/ko/guide/scripting/)용 헤드리스 CLI), `gori mcp`(AI 에이전트용 [MCP 서버](/ko/guide/mcp/))입니다. 이 페이지는 AI 경로를 다룹니다. 에이전트를 gori 프로젝트에 연결하고 첫 요청을 보내기까지 안내합니다.

TUI 안에는 채팅 창이 없습니다. 모델과 클라이언트는 사용자가 준비하고, gori는 프로젝트를 도구로 노출합니다. 에이전트는 트래픽을 읽고 사용자가 쓰는 것과 같은 도구를 다룹니다. 전체 도구 목록과 더 깊은 주제(라이브 인터셉트, 설계 근거)는 [MCP 서버 가이드](/ko/guide/mcp/)를 참고하세요.

> **시작하기 전에.** [gori를 설치](/ko/getting-started/installation/)하고 MCP를 지원하는 클라이언트(Claude Code, Claude Desktop, OpenAI Codex, Antigravity, Grok, Hermes 등)를 준비하세요. Claude Desktop은 그 설치를 건너뛰고 아래 번들을 쓸 수 있습니다.

## 1. 클라이언트에 서버 설치하기 {#1-install-the-server-into-your-client}

`gori mcp`는 stdio에서 JSON-RPC 2.0으로 통신합니다. AI 클라이언트가 이 프로세스를 띄워 STDIN으로 요청을 보내고 STDOUT으로 결과를 읽습니다. STDERR에는 로그가 나옵니다.

### Claude Desktop, 번들로 {#claude-desktop-from-a-bundle}

자기 머신에 맞는 `.mcpb`를 받아 열면 됩니다. Claude가 번들 안의 바이너리를 설치하므로 gori가 `PATH`에 없어도 됩니다.

| 플랫폼 | 번들 |
|--------|------|
| macOS Apple Silicon | [`gori-osx-arm64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-osx-arm64.mcpb) |
| macOS Intel | [`gori-osx-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-osx-x86_64.mcpb) |
| Windows x86_64 | [`gori-windows-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-windows-x86_64.mcpb) |
| Linux x86_64 | [`gori-linux-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-linux-x86_64.mcpb) |
| Linux arm64 | [`gori-linux-arm64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-linux-arm64.mcpb) |

파일을 더블클릭하거나, 설정 → Extensions → Advanced settings → Install Extension에서 골라도 됩니다. 서버는 `@recon` 프로필로 unbound 상태에서 시작합니다. 프로젝트를 나열하거나 만들라고 하면 됩니다. 번들은 TUI를 설치하지 않습니다. 이 설치와 `gori mcp --install-claude`를 같이 켜지 말아야 하는 이유를 포함해, 자세한 내용은 [Claude Desktop 확장](/ko/getting-started/installation/#claude-desktop-extension)에 있습니다.

gori가 이미 설치되어 있으면 클라이언트별 설정을 gori가 작성해 줍니다.

```bash
gori mcp --install-claude-code   # Claude Code
gori mcp --install-claude        # Claude Desktop
gori mcp --install-codex         # OpenAI Codex
gori mcp --install-agy           # Antigravity (CLI, App, IDE)
gori mcp --install-grok          # Grok
gori mcp --install-hermes        # Hermes
gori mcp --install-pi            # Pi
```

| 플래그 | 클라이언트 | 작성되는 설정 |
|------|--------|----------------|
| `--install-claude` | Claude Desktop | 플랫폼별 앱 설정 디렉터리의 `claude_desktop_config.json` (아래 참고) |
| `--install-claude-code` | Claude Code | `~/.claude.json` (`mcpServers.gori`), 또는 `$CLAUDE_CONFIG_DIR` |
| `--install-codex` | OpenAI Codex | `~/.codex/config.toml` (`[mcp_servers.gori]`), 또는 `$CODEX_HOME` |
| `--install-agy` | Antigravity (CLI, App, IDE) | `~/.gemini/config/mcp_config.json` (`mcpServers.gori`) |
| `--install-grok` | Grok | `~/.grok/config.toml` (`[mcp_servers.gori]`) |
| `--install-hermes` | Hermes | `~/.hermes/config.yaml` (`mcp_servers.gori`), 또는 `$HERMES_HOME` |
| `--install-pi` | Pi | `~/.pi/agent/mcp.json` (`mcpServers.gori`), 또는 `$PI_CODING_AGENT_DIR` |

Pi는 [pi-mcp-adapter](https://github.com/nicobailon/pi-mcp-adapter) 같은 MCP 어댑터가 필요합니다. `pi install npm:pi-mcp-adapter`로 어댑터를 설치한 다음 Pi를 다시 시작하세요. `--install-pi`는 MCP 서버 설정을 기록합니다.

각 명령은 작성한 파일과 기록한 실행 명령을 출력합니다. Codex와 Grok은 TOML `[mcp_servers.gori]` 테이블을, Hermes는 YAML `mcp_servers:` 항목을 사용합니다. 나머지 클라이언트는 JSON을 씁니다. 설치 후에는 클라이언트를 재시작하거나 세션을 다시 열어 MCP 서버를 다시 로드하세요.

플랫폼마다 위치가 달라지는 건 Claude Desktop과 Hermes뿐입니다. Hermes는 `$HERMES_HOME`이 설정돼 있으면 그 값을, 없으면 `~/.hermes`(Windows는 `%LOCALAPPDATA%\hermes`)를 읽습니다. Claude Desktop은 Electron의 앱 데이터 디렉터리를 따라 macOS는 `~/Library/Application Support/Claude/`, Windows는 `%APPDATA%\Claude\`, Linux는 `$XDG_CONFIG_HOME/Claude/`(기본값 `~/.config/Claude/`)에 씁니다. gori가 이 변수를 읽으므로 Nix나 home-manager처럼 값을 옮겨 둔 세션도 따라갑니다. Flatpak 빌드는 샌드박스 안쪽의 값을 읽기 때문에 출력된 파일을 `~/.var/app/<app-id>/config/Claude/`로 직접 복사해야 합니다.

직접 연결하려면 MCP 클라이언트가 `gori mcp` 명령을 추가 인자 없이 stdio로 실행하게 하면 됩니다.

**체크포인트.** 클라이언트에 gori 도구(`list_history`, `send_request`, `project_info` 등)가 나타납니다. 나타나지 않으면 클라이언트를 재시작했는지, `gori`가 클라이언트가 사용하는 `PATH`에 있는지 확인하세요.

## 2. 프로젝트 바인딩 (또는 에이전트가 고르게) {#2-bind-a-project-or-let-the-agent-pick-one}

각 gori 프로젝트는 별도의 데이터베이스입니다. 설치 후 `gori mcp`는 어떻게 시작되든 연결됩니다. 시작 방식에 따른 동작은 다음과 같습니다.

| 클라이언트가 MCP를 띄우는 방식 | 동작 |
|-------------------------------|------|
| Git 리포지토리 안 | 그 워크스페이스를 전용 gori 프로젝트에 경로 기준으로 바인딩 |
| Git 밖 (Desktop / 전역 에이전트에서 흔함) | **unbound**로 시작. 핸드셰이크는 성공하며, 에이전트가 트래픽 도구보다 먼저 `list_projects` / `create_project` / `switch_project` 호출 |
| `--project` / `--db`로 설치 | 첫 도구 호출부터 그 프로젝트 제공 |

에이전트가 먼저 `project_info`를 호출하게 하세요. `bound`가 false이면 프로젝트를 나열하거나 생성한 뒤(unbound일 때 create는 자동 바인딩), 필요하면 다른 프로젝트로 전환합니다. bound이면 데이터를 변경하기 전에 이름·데이터베이스 경로·선택 출처를 확인합니다.

설치할 때 프로젝트를 고정하려면(에이전트가 다른 프로젝트로 옮기지 못하게 하려면 `--pin-project`도 더합니다):

```bash
gori mcp --project my-engagement --install-codex     # 이름 붙은 프로젝트의 데이터베이스
gori mcp --db /path/to/project.db --install-claude-code   # 특정 데이터베이스 파일
```

전체 선택 규칙은 [프로젝트 선택](/ko/guide/mcp/#choosing-a-project)에 있습니다.

## 3. 읽기 전용으로 안전하게 넘기기 {#3-hand-off-safely-with-read-only}

기본적으로 서버는 실제 요청을 보내고 이슈를 기록하는 액션 도구도 노출합니다. 에이전트(또는 대상을 전적으로 맡기기는 꺼려지는 동료)에게 읽기 도구만 주려면, 읽기 전용으로 설치하세요.

```bash
gori mcp --read-only --install-claude-code
```

읽기 전용은 `list_history`, `get_flow`, `list_sitemap` 등 검사 도구를 유지하면서 `send_request`, 이슈 쓰기, 인터셉트 변경 도구를 비활성화합니다. `decode`, `jwt_decode` 같은 순수 계산 헬퍼는 네트워크나 데이터를 건드리지 않으므로 계속 사용할 수 있습니다. gori 안에서 정하려면 **Settings → AI → MCP permissions**에서 도구 묶음(트래픽 전송, 인터셉트 제어, 프로젝트 데이터 편집, 스코프, 프로젝트)마다 **on**, **ask**, **off**를 고르면 다음 `gori mcp` 시작부터 적용됩니다. **ask**는 호출마다 승인 카드로 먼저 물어봅니다([Preferences에서 권한 정하기](/ko/guide/mcp/#permissions-from-preferences)).

전체 카탈로그는 컨텍스트를 차지하므로, 설치된 항목은 `--tools`를 주지 않으면 `@recon` 프로필(캡처 읽기와 매핑, 요청 재전송, 이슈·노트 기록)을 제공합니다. 클라이언트는 첫 질문 전에 모든 도구의 스키마를 읽어 세션 내내 들고 있습니다. 워크벤치와 인터셉트 제어까지 모든 도구가 필요하면 `--tools='*'`로, 더 줄이려면 `--tools=@minimal`(History와 플로우 읽기, 운영자와 대화)로 설치하세요. 어느 쪽이든 `--read-only`와 함께 쓸 수 있습니다. 크기 비교는 [노출할 도구 고르기](/ko/guide/mcp/#choosing-which-tools-are-exposed)에 있습니다.

## 4. 첫 요청 보내기 {#4-drive-your-first-request}

도구가 보이면 에이전트에게 평범한 말로 지시하세요. 에이전트가 그 의도를 읽기 도구와 액션 도구로 옮깁니다.

> "`/login`으로 보낸 최근 POST 20개를 나열하고, 가장 최근 것을 다른 비밀번호로 재전송한 뒤, 상태 코드가 바뀌면 이슈를 열어줘."

유능한 에이전트는 이를 짧은 도구 시퀀스로 바꿉니다.

```text
→ list_history   method:POST path~/login   (최신 20개)
→ get_flow       <가장 최근 플로우>
→ send_request   POST /login  (본문 편집)
→ create_issue   "Auth bypass on /login" severity:high
```

에이전트의 행동은 모두 에이전트가 한 것으로 표시되어 gori의 알림 센터에 남고 사용자 본인의 행동과 다르게 렌더링되므로, 다른 탭을 보는 동안 에이전트가 프로젝트에 무엇을 했는지 확인할 수 있습니다.

## 다음 단계 {#next-steps}

- [MCP 서버](/ko/guide/mcp/)에서 전체 도구 목록과 라이브 인터셉트 기능, gori가 MCP를 사용하는 이유를 확인할 수 있습니다.
- [CLI Reference](/ko/reference/cli/): 전체 `gori mcp` 플래그
- [Query Language](/ko/reference/query-language/): 에이전트가 `list_history`에 사용하는 필터 문법
