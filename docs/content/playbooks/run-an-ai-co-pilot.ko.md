+++
title = "AI 코파일럿 세션 실행"
description = "MCP로 같은 프로젝트에 에이전트를 붙이고 중요한 동작을 드러낸 채 사용합니다. 인텔리전스는 설계상 도구 바깥에 있습니다."
weight = 120

[extra]
group = "마무리"
+++

gori에는 채팅 창이 없습니다. 모델은 gori 바깥에서 돌고 MCP로 연결합니다. 모델과 클라이언트는 직접 골라 가져오고 gori는 프로젝트를 도구로 노출하므로, 무엇을 돌릴지 정할 수 있고 트래픽이 의도하지 않은 곳으로 나가지 않습니다. 전송과 중요한 상태 변경은 에이전트 활동으로 태그되어 지금 보고 있는 TUI에 나타나며, 읽기 전용 조회는 변경으로 표시되지 않습니다. 이 플레이북에서는 이미 캡처한 프로젝트에 에이전트를 연결해 작업을 시킵니다. 10분 정도 걸리며, 대부분은 한 번만 하면 되는 설치 시간입니다.

> **시작하기 전에.** 캡처된 트래픽이 담긴 기존 프로젝트(앞선 플레이북에서 쓴 프로젝트면 가장 좋습니다)와 MCP를 지원하는 클라이언트(Claude Code, Claude Desktop, OpenAI Codex, Antigravity, Grok, Hermes 등)가 필요합니다. 에이전트는 실제 요청을 보낼 수 있으니, 테스트 권한이 있는 대상으로 프로젝트 스코프를 잡아 두세요.

## 1. MCP 서버 설치 {#1-install-the-mcp-server}

`gori mcp`는 클라이언트가 stdio로 띄우는 JSON-RPC 서버입니다. 클라이언트는 STDIN으로 요청을 보내고 STDOUT으로 결과를 읽습니다. 클라이언트별 설정은 gori가 작성해 줍니다:

```bash
gori mcp --install-claude-code   # Claude Code
```

다른 호스트에는 `--install-claude`(Claude Desktop), `--install-codex`(OpenAI Codex), `--install-agy`(Antigravity), `--install-grok`(Grok), `--install-hermes`(Hermes), `--install-pi`(Pi, MCP 어댑터 패키지를 통해 서버를 읽습니다)를 같은 방식으로 씁니다. 각 명령은 작성한 파일과 기록한 실행 명령을 출력합니다. Codex와 Grok은 TOML `[mcp_servers.gori]` 테이블을, Hermes는 YAML `mcp_servers:` 항목을 씁니다. 나머지 클라이언트는 JSON을 씁니다. 설치 후에는 클라이언트를 재시작하거나 세션을 다시 열어 MCP 서버를 다시 읽게 하세요.

기록되는 명령에는 세 가지 선택이 함께 들어갑니다. **읽기 전용 대 전체 접근**: 기본적으로 에이전트는 액션 도구(`send_request`, 이슈·노트 쓰기)도 받습니다. `--read-only`를 더하면 읽기 도구만 노출됩니다. **도구를 얼마나**: 전체 카탈로그는 세션 내내 모델 컨텍스트를 차지하므로, `--tools`를 주지 않으면 설치 명령은 작은 묶음인 `--tools=@recon`을 기록합니다. 모든 도구(워크벤치, 규칙, 인터셉트 뮤테이터)가 필요하면 `--tools='*'`로, 더 줄이려면 `--tools=@minimal`로 설치하세요. 묶음별 차이는 [노출할 도구 고르기](/ko/guide/mcp/#choosing-which-tools-are-exposed)에서 비교합니다. **어느 프로젝트**: 엔게이지먼트의 Git 저장소 안에서 설치를 실행하면 gori가 그 워크스페이스를 자체 프로젝트에 경로-바인딩합니다. 그 밖에서는 서버가 언바운드로 시작하고 에이전트가 도구로 프로젝트를 고릅니다. `--project`(입력한 이름 그대로 기록)나 `--db`(절대 경로로 기록)로 프로젝트를 지정할 수 있고, 에이전트가 다른 프로젝트로 옮기지 못하게 하려면 `--pin-project`를 더합니다:

```bash
gori mcp --project my-engagement --install-codex
```

**체크포인트.** 클라이언트에 `list_history`, `get_flow`, `send_request`, `project_info` 등 gori의 도구가 나옵니다. 보이지 않으면 클라이언트가 재시작됐는지, 클라이언트가 쓰는 `PATH`에 `gori`가 있는지 확인하세요.

## 2. 에이전트에게 작업 주기 {#2-give-the-agent-a-task}

도구가 연결되면 에이전트에게 자연어로 지시하세요. 에이전트는 그 의도를 내가 직접 쓰는 것과 같은 도구 호출로 옮기며, 사본이 아니라 같은 프로젝트 데이터베이스를 대상으로 합니다:

> "`/login`으로 간 최근 POST 20개를 나열하고, 가장 최근 것을 다른 비밀번호로 재전송한 뒤, 상태 코드가 바뀌면 이슈를 열어."

유능한 에이전트라면 이 지시를 짧은 도구 호출 순서로 옮깁니다:

```text
→ list_history   method:POST path~/login   (newest 20)
→ get_flow       <the newest flow>
→ send_request   POST /login  (edited body)
→ create_issue   "Auth bypass on /login" severity:high
```

도구는 도착 순서대로 한 번에 하나씩 실행되므로, 느린 `send_request`가 다음 호출과 겹치지 않습니다.

**체크포인트.** 에이전트의 `send_request`에서 나온 새 플로우가 **History**에 나타나고, 에이전트가 등록한 이슈가 있다면 **Issues** 탭에 보입니다.

## 3. 무엇을 하는지 지켜보기 {#3-watch-what-it-does}

코파일럿이 연결되면 상단 바에 `mcp:claude-code` 칩이 뜨고, 클릭하면 프로젝트에 붙어 있는 모든 에이전트가 나열됩니다. 중요한 동작은 gori의 **알림 센터**에 에이전트에서 온 것으로 태그되어 내 동작과 다르게 렌더링됩니다. 그래서 다른 탭을 읽는 동안에도 코파일럿이 무엇을 바꿨는지(보낸 요청, 등록한 이슈, 작성한 규칙) 확인할 수 있습니다.

인터셉트 도구와 함께 설치한 에이전트(`--tools='*'`)라면 인터셉트 루프 안에서도 마찬가지입니다. 에이전트도 나와 함께 큐를 지켜볼 수 있고, 에이전트가 하는 `intercept_forward_edit`는 하나하나 에이전트의 것으로 표시됩니다. 에이전트가 인터셉트 큐에 붙으면, gori는 아무도 지켜보지 않는 보류 항목에 30초 자동 포워드를 겁니다. 그래서 보류 중에 죽은 클라이언트가 연결을 무한정 막을 수 없습니다.

**체크포인트.** 커맨드 팔레트(`Ctrl-P` → notifications)에서 알림 센터를 열면 에이전트의 동작이 내 것과 눈에 띄게 구분되도록 태그되어 있습니다.

## 4. 안전하게 넘기기 {#4-hand-off-safely}

대상을 맡기기에 완전히 믿을 수는 없는 에이전트(또는 동료)에게 프로젝트를 넘기려면, 읽기 전용으로 설치하세요:

```bash
gori mcp --read-only --install-claude-code
```

읽기 전용은 검사 도구(`list_history`, `get_flow`, `list_sitemap`, `compare_flows`)와 순수 계산 헬퍼(`decode`, `jwt_decode`)를 유지하면서 `send_request`, 이슈 쓰기, 인터셉트 뮤테이터를 비활성화합니다. 에이전트는 엔게이지먼트 전체를 읽고 추론할 수 있지만, 대상을 건드리거나 기록을 바꿀 수는 없습니다. gori 안에서 정하려면 **Settings → AI → MCP permissions**에서 도구 묶음(트래픽 전송, 인터셉트 제어, 프로젝트 데이터 편집, 스코프, 프로젝트)마다 **on**, **ask**, **off**를 고르면 다음 `gori mcp` 시작부터 적용됩니다. **ask**는 호출마다 승인 카드로 먼저 물어봅니다([Preferences에서 권한 정하기](/ko/guide/mcp/#permissions-from-preferences)).

스코프는 두 번째 가드레일이며, 액션 도구가 켜져 있어도 유지됩니다. 프로젝트 스코프 밖의 호스트를 대상으로 하거나 스코프가 아예 없는 상태에서 실행한 액티브 도구는 샌드박스가 켜져 있든 아니든 `SCOPE_BLOCKED` 오류로 거부됩니다. 호출에 명시적 예외 선언인 `allow_unscoped:true`를 준 경우만 예외입니다. 기본 설정에서 이 예외는 gori의 승인 카드에서 그 호스트를 승인할 때까지 기다립니다(**Settings → AI → MCP permissions → Change scope & sandbox**가 `ask`). 그때도 샌드박스는 그대로 적용되고, 명시적 제외 규칙은 스윕에 계속 적용됩니다. 그래서 전체 접근 에이전트조차 스코프를 잡지 않은 호스트로 빗나간 요청을 조용히 보낼 수 없습니다. 이만큼 엄격한 사전 검사는 MCP에만 있습니다. `gori run`은 스코프가 설정된 뒤에야 스코프 밖 대상을 거부하고, TUI의 Repeater·Fuzzer에는 사전 검사가 없어 샌드박스와 명시적 제외 규칙만 적용됩니다.

**체크포인트.** 읽기 전용 에이전트는 history를 나열하고 플로우를 분석할 수 있지만, `send_request`를 호출하면 비활성화되었다는 응답이 옵니다. 액션 도구가 켜진 상태에서도 스코프 밖 호스트로 보내는 요청은 `SCOPE_BLOCKED`를 반환합니다.

## 다음 단계 {#next-steps}

- [플레이북](/ko/playbooks/): 전체 워크플로우 목록으로 돌아가기
- [MCP Server](/ko/guide/mcp/): 전체 도구 카탈로그, 라이브 인터셉트, gori가 MCP 심을 쓰는 이유
- [AI Setup](/ko/getting-started/ai-setup/): 단계별 연결·구동 워크스루
