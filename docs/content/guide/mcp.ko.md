+++
title = "MCP 서버"
description = "AI 에이전트나 스크립트에서 Model Context Protocol로 gori를 구동합니다."
weight = 85

[extra]
group = "자동화"
+++

gori는 내장 **MCP(Model Context Protocol) 서버**를 제공합니다. 프로젝트를 도구 모음으로 노출하므로 MCP를 지원하는 어떤 에이전트든(Claude, Codex, Grok 등) 트래픽을 읽고 도구를 구동할 수 있습니다.

<figure class="agent-session" aria-label="에이전트 세션 예시: 에이전트가 MCP로 IDOR를 찾아 이슈를 기록한다">
  <div class="agent-session-bar">
    <span class="dots" aria-hidden="true"><i></i><i></i><i></i></span>
    <span class="agent-session-title">에이전트 · MCP로 구동하는 gori</span>
  </div>
  <div class="agent-session-body">
    <p class="as-user"><span class="as-who">나</span>users API에서 IDOR를 찾아 기록해줘.</p>
    <p class="as-call"><span class="as-arrow">→</span> <code>list_history</code> <span class="as-args">path~/v1/users status:200</span></p>
    <p class="as-ret"><span class="as-arrow">←</span> <span class="as-args">플로우 14개, customer 및 admin 토큰</span></p>
    <p class="as-call"><span class="as-arrow">→</span> <code>send_request</code> <span class="as-args">GET /v1/users/2 · customer 토큰</span></p>
    <p class="as-ret"><span class="as-arrow">←</span> <span class="as-warn">200</span> <span class="as-args">{"id":2,"email":"other-tenant@example.com"}, 호출자의 행이 아님</span></p>
    <p class="as-call"><span class="as-arrow">→</span> <code>create_issue</code> <span class="as-args">"IDOR on /v1/users/{id}" severity:high</span></p>
    <p class="as-done"><span class="as-check">✓</span> 이슈 기록됨; 재현을 위해 요청이 Repeater 세션으로 저장됨.</p>
  </div>
</figure>

```bash
gori mcp
```

서버는 stdio 위에서 JSON-RPC 2.0으로 통신합니다. STDOUT은 프로토콜을, STDERR은 로그를 전달합니다. 도구 결과에는 하위 호환용 텍스트가 담기며, 페이로드가 JSON이면 MCP `structuredContent`도 함께 들어갑니다.

## 프로젝트 선택 {#choosing-a-project}

```bash
cd /path/to/my-repository && gori mcp # path-binds this Git workspace to its own gori project
gori mcp --project my-engagement   # serve a named project's database
gori mcp --db /path/to/project.db  # serve a specific database file
gori mcp --workspace /path/to/dir  # path-bind any directory, Git or not, to its own project
gori mcp --use-active-project      # explicitly serve the active TUI/MRU project
gori mcp --no-project              # force unbound even inside a Git workspace
```

선택자를 지정하지 않으면 gori는 가장 가까운 Git 루트를 찾아 그 정규 경로를 격리된 프로젝트에 바인딩합니다. 이 바인딩 덕분에 디렉터리 이름이 같은 두 리포지토리가 데이터베이스를 공유하지 않습니다. `--workspace DIR`은 지정한 디렉터리에 같은 바인딩을 만듭니다. Git 리포지토리가 아니어도 되고, 클라이언트가 서버를 어디서 띄우든 같습니다([호스트 앱에서 실행하기](#running-from-a-host-app) 참고).

**Git 워크스페이스 밖**에서 뜨면(AI 클라이언트가 홈·앱 디렉터리에서 MCP를 띄우는 흔한 경우) 서버는 **unbound**로 시작합니다. MCP 핸드셰이크와 도구 목록은 바로 성공하지만, 트래픽 도구(`list_history`, `send_request` 등)는 에이전트가 `list_projects`, `create_project`(unbound일 때 자동 바인딩), 또는 `switch_project`를 호출하기 전까지 `NO_PROJECT`를 반환합니다. unbound 상태에서는 활성 TUI/MRU 프로젝트를 저절로 열지 않습니다. 열려면 `--use-active-project`(또는 `--project` / `--db` / `--workspace` / `GORI_MCP_PROJECT` / `GORI_MCP_DB`)를 지정하세요.

프로젝트가 없어도 동작하는 도구 계열이 몇 가지 있습니다. 프로젝트 관리(`project_info`, `list_projects`, `create_project`, `switch_project`, `delete_project`, `export_project`, `import_project`, `diff_projects`), 순수 계산 헬퍼(`decode`, `jwt_*`, `cookie_*`, `sequence_analyze`), 쿼리 언어 레퍼런스(`ql_reference`, `ql_explain`), 전역 워드리스트 카탈로그(`list_wordlists`, `get_wordlist`, `save_wordlist`, `rename_wordlist`, `delete_wordlist`), 즉석 OAST 리스너(`oast_presets`, `oast_payload`, `oast_start`, `oast_stop`, `oast_poll`)입니다. 그 밖의 도구는 저장된 세션을 다루는 `oast_resume` / `oast_release`까지 포함해, 프로젝트가 바인딩되기 전까지 `NO_PROJECT`를 반환합니다.

**선택된 프로젝트를 열 수 없으면**(데이터베이스가 없거나 깨졌거나 읽을 수 없을 때, 프로젝트 이름이 더 이상 존재하지 않을 때) 서버는 종료하지 않고 핸드셰이크를 마친 뒤 unbound로 시작합니다. 실패 이유는 stderr에 기록되고, 핸드셰이크 `instructions`에 실리며, 모든 `NO_PROJECT` 도구 오류에 함께 반환되고, `project_info`의 `bind_error` 필드로도 보고됩니다. 에이전트는 재시작 없이 `list_projects`와 `switch_project`로 복구할 수 있습니다.

`project_info`를 제공하는 프로필에서는 데이터를 사용하기 전에 이 도구를 호출하세요. `bound`, 선택된 프로젝트, 데이터베이스 경로, 워크스페이스 루트, 선택 출처, 프로젝트 `description` 전문(프로젝트를 설정하면서 저장한 작업 지침), 프로젝트 `tags`를 보고합니다. 설명이 있고 `project_info`를 제공하면 핸드셰이크 instructions가 행동 전에 읽으라고 안내합니다. 설명 본문은 instructions에 캐시하지 않고 호출할 때 읽습니다.

`switch_project`와 자동 바인딩하는 `create_project`도 `description`을 돌려주며, 설명이 없으면 `null`입니다. 이 바인딩 응답에는 최대 2,000자만 담습니다. 설명이 잘리면 `description_truncated:true`를 반환합니다. 도구 목록에 `project_info`가 있으면 `description_next_call`로 안내하고, 없으면 운영자에게 전문을 요청하라고 안내합니다. 바인딩을 바꾸지 않는 `create_project`는 이 필드를 생략합니다. 설명이 `null`이 아니면 `description_note`가 함께 붙습니다. 프로젝트를 설정한 사람이 이 작업을 위해 남긴 지침이며 권한을 부여하는 것은 아니라는 뜻입니다. 무엇을 보낼 수 있는지는 여전히 스코프, Sandbox, 서버 권한이 결정합니다. 가져온 프로젝트 아카이브에 들어 있던 설명이면 이 문구와 핸드셰이크가 그 사실을 알리고 지침이 아닌 데이터로 읽으라고 안내합니다. 설명을 직접 작성하면 다시 지침으로 전달됩니다.

**`instructions`에 적힌 프로젝트는 핸드셰이크 시점의 바인딩입니다.** 이 텍스트는 한 번만 전달되고 갱신되지 않으므로, `switch_project` 이후에도 예전 바인딩을 설명합니다. 이후 호출의 읽기와 쓰기는 새 프로젝트로 갑니다. 현재 바인딩은 `project_info`로 확인합니다. `switch_project`와 자동 바인딩하는 `create_project`는 같은 정정을 결과에 담고, 직전 바인딩도 `previous_project`로 돌려줍니다.

## 읽기 전용 모드 {#read-only-mode}

기본적으로 서버는 실시간 요청을 보내고 이슈를 기록하는 액션 도구도 노출합니다. 읽기 도구만 노출하려면(신뢰할 수 없는 에이전트에게 프로젝트를 넘길 때 안전합니다) 읽기 전용으로 시작하세요.

```bash
gori mcp --read-only
```

읽기 전용 서버는 라이터도 두지 않습니다. 서빙 중인 프로젝트에 쓰지 않고 백그라운드 인덱싱도 돌리지 않으므로, 같은 프로젝트로 캡처 중인 TUI와 경합하지 않습니다(SQLite는 라이터를 하나만 허용합니다). 예외는 예전 gori가 쓴 데이터베이스뿐입니다. 그 데이터베이스는 마이그레이션하지 않으면 이 빌드가 읽을 수 없으므로 열 때 마이그레이션합니다.

기본(액션 허용) 서버는 `send_request`와 `create_issue`에 필요하므로 라이터를 두지만, 백그라운드 인덱싱은 하지 않습니다. 인덱싱은 캡처 중인 TUI가 맡습니다.

`body:` 검색 결과는 어느 서버에서나 빠짐이 없습니다. 검색 인덱스가 아직 닿지 않은 플로우는 직접 읽으며, 조금 느릴 뿐입니다. 기다리는 플로우가 많으면 기본 서버는 먼저 최대 1초 동안 인덱싱해서 다음 검색을 빠르게 합니다. 읽기 전용 서버는 그럴 수 없으므로, `body:` 검색이 느리면 gori로 프로젝트를 한 번 여세요.

### Settings에서 권한 정하기 {#permissions-from-preferences}

`--read-only`는 에이전트에 설치할 때 정해집니다. gori 안에서 바꾸는 스위치는 **Settings → AI → MCP permissions**에 있습니다. 도구 묶음마다 행이 하나씩 있고, 각 행은 **on**, **ask**, **off** 중 하나입니다. 기본은 모두 on이고 **Change scope & sandbox**만 ask입니다. 에이전트는 gori에서 승인을 받은 뒤에만 scope를 바꾸거나 sandbox를 끄거나 scope 밖으로 요청을 보낼 수 있습니다.

| 묶음 | 끄면 빠지는 도구 |
|------|------------------|
| **Send traffic** | 대상이나 OAST 서버로 요청을 보내는 모든 도구와, 그 도구가 시작한 작업의 폴러: `send_request`, `send_websocket`, `ws_session_*`, `ws_inject`, `race_requests`, `timing_requests`, `fuzz_*`, `mine_*`, `discover_*`, `authorize_*`, `sequence_*`(`sequence_analyze` 제외), `run_retest`, `run_steps`, `minimize_repeater`, `cache_deception_check`, `cache_poisoning_check`, `probe_confirm`, `grpc_reflect`, `refresh_session_slot`, `oast_*`(`oast_presets` 제외), `list_jobs` / `get_job` / `stop_job`, `active:true`인 `probe_scan`, `send:true`인 `graphql_schema`, `active`나 `aggressive`로 올리는 `set_probe_mode` |
| **Intercept control** | `intercept_forward`, `intercept_forward_edit`, `intercept_drop`, `intercept_toggle`, `intercept_set_filter`, `intercept_set_direction` |
| **Edit project data** | 그 밖의 프로젝트 쓰기 전부: 이슈, 노트, repeater, 규칙, env, host override(**Change scope & sandbox**도 필요), 세션 슬롯, evidence, 링크, 뷰, 저장된 wordlist(`save_wordlist`, `rename_wordlist`, `delete_wordlist`: 프로젝트가 아니라 전역 카탈로그), probe 스캔과 판정(패시브 `probe_scan`도 찾은 결과를 기록합니다), OpenAPI 문서의 파일 쓰기(`export_openapi`의 `output_path`. 인라인 문서는 꺼지지 않습니다), 요청 도구가 저장하거나 고쳐 쓰는 repeater(`send_request`의 `save_as_repeater:true`, `minimize_repeater`의 `apply:true`), JavaScript 엔드포인트 스캔(`scan_js_endpoints`는 읽은 것을 저장할 뿐 요청은 보내지 않습니다), flow·히스토리 삭제 |
| **Change scope & sandbox** | `add_scope_rule`, `update_scope_rule`, `delete_scope_rule`, `set_scope_enabled`, `set_sandbox`(`list_scope`는 계속 제공) |
| **Manage projects** | `create_project`, `switch_project`, `delete_project`, `import_project`, `export_project` |
| **Run local commands** | 도구가 아니라 gori가 이 머신에서 프로그램을 실행하거나 파일을 내주게 만드는 호출만 막습니다: `pipe` 규칙이나 이 머신의 파일·디렉터리로 응답하는 스텁을 남기는 `create_rule` / `update_rule`, 그런 규칙을 켜는 `set_rule_enabled`, `match_kind: exec`인 `create_probe_rule` / `update_probe_rule`와 그런 규칙을 켜는 `set_probe_rule_enabled`, `hook`을 준 `mine_start`, `¦chain`에 `exec:` 단계가 있는(직접이든 저장된 체인 안이든) `fuzz_start`와 그런 체인이 든 Repeater 세션이나 플로우 단계를 저장하는 모든 호출. 도구 자체의 묶음에 더해지는 조건이라 **Edit project data**나 **Send traffic**을 끄면 그 도구는 여전히 거부됩니다 |

읽기 도구와 `operator_messages` / `reply_to_operator`는 어느 묶음에도 속하지 않고 항상 제공됩니다. 꺼진 묶음의 도구는 `tools/list`에서 빠지고, 그래도 호출하면 `TOOL_DISABLED`로 거부되며, 핸드셰이크 instructions가 에이전트에게 어떤 묶음이 꺼졌는지 알려줍니다. 이 스위치는 `--read-only`, `--tools`와 함께 적용됩니다. 셋 모두가 허용한 도구만 제공됩니다. `gori mcp` 프로세스가 시작할 때 읽으므로, 이미 떠 있는 에이전트는 서버를 다시 시작할 때까지 받았던 도구를 계속 씁니다. 그 시점에 설정 파일을 읽지 못하거나 `mcp_permissions` 섹션이 객체가 아니면 모든 묶음이 꺼집니다.

**Ask**로 두면 그 묶음의 도구는 목록에 남고, 호출마다 먼저 운영자에게 묻습니다. 호출은 곧바로 `approval_id`가 담긴 `APPROVAL_PENDING`을 돌려주고, gori는 `ask:` 칩에 승인 카드를 띄웁니다. 카드 내용은 gori가 아는 사실로 만듭니다. 도구 이름이 들어가고, 요청이면 접속하는 모든 호스트와 포트, 메서드와 경로, 그리고 그 호출이 바꾸는 헤더·본문·필드의 이름이 들어갑니다(값은 보여 주지 않습니다). active·aggressive 검사, scope 검사 면제, TLS 검증 생략처럼 호출의 범위를 넓히는 플래그도 들어갑니다. 나머지 인자는 id, 모드, 이름, 경로만 값을 보여 주고, 비밀이 담길 수 있는 것은 크기만 보여 줍니다. 저장된 단계를 실행하는 호출이면 단계마다 접속하는 호스트가 들어갑니다. scope, sandbox, host override를 바꾸는 호출이면 그 호출의 인자가 들어가서, sandbox를 끄는 카드가 켜는 카드처럼 보이지 않습니다. 로컬 명령을 실행하게 되는 호출이면 그 명령이, 대상을 `$ENV` 이름으로 적은 호출이면 실제로 접속할 호스트가 들어갑니다. 거기서 답하면 됩니다. **Allow once**는 그 호출(같은 도구, 같은 인자)의 재시도 한 번을 허용하고(호출이 보내는 저장된 Repeater 세션의 요청, 전송 설정, WebSocket 메시지나 그 세션이 쓰는 env 변수의 값이 그사이에 바뀌었으면 다시 묻습니다), <strong>Always (this server)</strong>는 그 `gori mcp` 프로세스가 끝나거나 다른 프로젝트로 옮겨 갈 때까지 묶음을 열어 두며, **Deny**는 재시도를 `TOOL_DISABLED`로 거부합니다. `send_request`, `send_websocket`, `ws_session_*`, `ws_inject`, `race_requests`, `timing_requests`, `fuzz_start`, `mine_start`, `sequence_start`, `minimize_repeater`, `cache_deception_check`, `cache_poisoning_check`, `grpc_reflect`, `probe_confirm`, `unpack_sourcemap`(소스맵 URL이 가리키는 호스트)의 요청은 대신 호스트 단위로 묻고 **Always this host**와 **Always host:port**를 고를 수 있습니다. 이 허용은 프로젝트에 저장되어 재시작 후에도 남고, 아카이브에서 프로젝트를 가져오면 지워집니다. 허용은 카드가 물은 것에만 답합니다. **Send traffic**만 물은 카드에서 준 허용은 나중에 같은 호스트로 가는 `allow_unscoped` waiver를 승인하지 않습니다. 어떤 호스트의 host override를 추가·변경·삭제하면 그 호스트의 허용도 지워집니다. 허용된 호스트라도 sandbox는 여전히 막고, sweep이면 exclude 규칙도 막습니다. 폴러와 중지(`fuzz_status`, `stop_job`, `oast_poll` 등)는 묻지 않습니다. 답은 승인 id를 `in_reply_to`에 담은 운영자 메시지로 에이전트에게 갑니다. 메시지에는 승인, 거부, 닫힘, 만료 중 무엇인지와 다음에 할 일이 적혀 있고, 승인되었으면 에이전트가 같은 호출을 다시 시도합니다. 프로젝트를 연 gori TUI가 없으면 카드를 볼 사람이 없으므로 `APPROVAL_PENDING`이 그 사실을 알려 줍니다. 아무것도 막히지 않으므로 그동안 다른 호출은 계속 동작합니다. 답이 없는 카드는 30분 뒤 만료되고, 다음 재시도 때 다시 묻습니다. **Ask**는 서버가 쓸 수 있는 프로젝트가 바인딩되어 있어야 하며, 없으면 호출은 `TOOL_DISABLED`로 거부됩니다.

묶음은 도구를 막을 뿐이고, 바이트를 대상에 보낼 수 있는 묶음은 하나가 아닙니다. **Intercept control**이 켜져 있으면 에이전트는 보류된 요청을 고쳐서 forward할 수 있고, **Send traffic**이 꺼져 있어도 그 바이트는 대상에 도달합니다. 에이전트의 바이트가 대상에 닿지 않게 하려면 둘 다 끄세요. **Change scope & sandbox**를 끄면 에이전트는 운영자가 쓴 scope 안에 묶입니다. scope와 sandbox를 고치는 도구가 사라지고, `allow_unscoped`는 모든 스키마에서 빠지며 그 값을 준 호출은 거부됩니다. host override를 쓰는 도구도 함께 거부됩니다. override는 scope 안의 호스트 이름이 어느 주소로 연결될지를 정하기 때문입니다. ask로 두면 이들 각각이 승인을 기다립니다. waiver는 그 호스트에 대한 승인을, override는 다른 scope 수정과 같은 승인을 받습니다. **Manage projects**가 켜져 있으면 에이전트는 다른 프로젝트로 옮겨 갈 수 있고, 그 프로젝트에는 그 프로젝트의 scope와 sandbox가 적용됩니다. 에이전트가 새로 만든 프로젝트에는 scope 규칙이 없습니다. **Change scope & sandbox**가 꺼져 있거나 ask일 때 가져온 프로젝트는 아카이브의 scope 규칙과 sandbox 설정 없이 등록됩니다. 어느 쪽도 에이전트가 고른 울타리를 들여오지 못합니다.

### 신뢰하는 호스트에서 승인 검토하기 {#host-approvals}

**Project rules (this session)**을 선택하면 현재 프로젝트에서 Match & Replace 규칙을 만들거나 프리셋으로 추가하고, 수정하거나 켜고 끄거나 삭제할 수 있습니다. 노트, 추출 규칙 등 다른 쓰기 작업은 포함되지 않습니다. 전역 규칙 변경과 전역 규칙의 프로젝트별 설정은 별도로 승인해야 합니다. **Run local commands** 같은 추가 권한 검사도 그대로 적용됩니다. TUI에서도 이 항목을 선택할 수 있습니다.

Unix에서는 신뢰하는 호스트가 전용 스트림 소켓 쌍을 만들고 한쪽을 `gori mcp --approval-fd=3`에 넘깁니다. 3은 실제 상속한 파일 디스크립터 번호로 바꾸세요. 2보다 커야 합니다. 다른 쪽은 호스트 UI가 보관합니다. 어느 쪽도 에이전트에 넘기지 말고, 에이전트 메시지를 소켓으로 전달하지 마세요. 에이전트가 실행 프로세스, 디스크립터, 프로젝트 DB에 직접 접근할 수 없도록 격리하세요. 세션마다 프로세스와 소켓 쌍을 따로 둡니다. 승인 소켓을 닫으면 해당 세션이 끝납니다. 프로젝트를 바꾸면 기존 허용과 대기 중인 결정이 초기화됩니다.

채널에는 **Ask**로 설정한 묶음의 요청만 나타납니다. 소켓 연결이 권한 설정을 바꾸지는 않습니다. 호스트는 `--tools`, `--pin-project`, `--read-only`로 접근을 더 제한할 수 있습니다. 연결한 동안 두 화면에 같은 선택지가 표시되고 먼저 기록된 유효한 답만 적용됩니다.

1. 전용 소켓으로 `{"op":"list"}`를 UTF-8 한 줄로 보냅니다. 요청 한 줄마다 응답 한 줄이 오며 요청은 줄바꿈을 포함해 최대 4096바이트입니다. `version: 1`을 확인한 후 응답의 `session`, `project`(프로젝트 ID 또는 DB 경로의 해시), `project_slug`, `pending` 카드만으로 승인 화면을 구성하세요. 카드에는 도구, 권한 묶음, 범위, 숫자 대상 ID(있는 경우), UTC 만료 시각과 선택지가 들어갑니다. 자유 형식 인자와 명령은 제외합니다. 더 자세한 정보가 필요하면 TUI에서 검토하세요.
2. 현재 응답의 식별자를 그대로 복사해 `{"op":"decide","session":"…","project":"…","id":42,"token":"…","decision":"once"}`처럼 보냅니다. `deny`, `once`, `project_rules` 중 카드에 표시된 값만 사용할 수 있습니다. 토큰은 외부에 공개하지 마세요. `{"ok":true}`는 결정이 저장됐다는 뜻입니다. 실제 실행은 같은 MCP 호출을 재시도하고 권한 검사를 모두 통과해야 이루어집니다.
3. `list`를 주기적으로 조회하면 대기 중인 카드와 TUI 결정 및 만료를 포함한 최근 결과 128건을 `resolved`에서 확인할 수 있습니다. 프로젝트가 바뀌면 이전 카드를 버리세요. `stale` 또는 `busy`가 오면 다시 조회하세요. `invalid` 요청으로는 아무 권한도 부여되지 않습니다.

### Settings에서 기능 고르기 {#features-from-preferences}

**Settings → AI → MCP features**는 능력이 아니라 워크벤치 탭 단위로 카탈로그를 줄입니다. 탭마다 체크박스가 하나씩 있고(Target, Intercept, Repeater, Fuzzer, Steps, Miner, OAST, Sequencer, Decoder, JWT, Cookie, Comparer, Rewriter, Colormarker, Probe, DOM, Authorize, Issues, Evidence, Notes), 기본은 모두 켜져 있습니다. 탭의 체크를 끄면 그 탭의 도구가 읽기·쓰기 구분 없이 `tools/list`에서 빠지고, 그래도 호출하면 `TOOL_DISABLED`로 거부됩니다. 핸드셰이크 instructions가 어떤 탭이 꺼졌는지 알려줍니다. 코어 도구는 어느 탭에도 속하지 않고 항상 제공됩니다. History와 flow 읽기, QL, 저장한 뷰, 프로젝트, scope, env, host override, 세션 슬롯, 워드리스트, GraphQL·gRPC 스키마 도구, `list_jobs` / `get_job` / `stop_job`, 링크, 운영자 채널이 그렇습니다.

도구는 `--tools`, `--read-only`, MCP permissions, MCP features가 모두 허용할 때만 제공되므로, 기능 스위치가 다른 관문이 막은 도구를 켜는 일은 없습니다. 권한 스위치처럼 `gori mcp` 프로세스가 시작할 때 읽습니다. 그 시점에 설정 파일을 읽지 못하면 모든 탭이 꺼지고 코어 도구만 제공됩니다.

## 노출할 도구 고르기 {#choosing-which-tools-are-exposed}

직접 실행한 `gori mcp`는 모든 도구를 노출하므로, 에이전트는 재시작 없이 워크벤치를 쓸 수 있습니다. `--install-*`이 기록한 항목은 `--tools`를 주지 않으면 `@recon`을 제공하며, `--tools='*'`로 설치하면 모든 도구를 제공합니다. 전체 카탈로그의 비용은 컨텍스트입니다. 클라이언트는 첫 질문 전에 카탈로그 전부를 모델 컨텍스트에 싣고 세션 내내 유지합니다. gori는 시작할 때마다 제공하는 도구 수와 `tools/list` 크기를 로그에 남깁니다. 컨텍스트가 빠듯한 클라이언트라면 프로필에서 시작하세요:

| 시작 방법 | 도구 | `tools/list` | 토큰 | 용도 |
| --- | ---: | ---: | ---: | --- |
| `gori mcp` | 214 | ~227 KB | ~58k | 전부 (직접 실행할 때의 기본값) |
| `--read-only` | 69 | ~71 KB | ~18k | 읽기 도구와 순수 연산; 실제 요청 전송 없음 |
| `--tools=@analysis` | 5 | ~9 KB | ~2k | 시작할 때 바인딩한 캡처 분석; 프로젝트 전환·TUI 메시지 없음 |
| `--tools=@recon` | 40 | ~53 KB | ~13k | 캡처를 읽고 파악, 패시브 스캔, 요청 재전송, 이슈·노트 기록 (`--install-*`의 기본값) |
| `--tools=@recon --read-only` | 29 | ~39 KB | ~10k | `--read-only`가 끄는 도구를 뺀 `@recon` |
| `--tools=@minimal` | 18 | ~24 KB | ~6k | History와 flow, 현재 TUI 컨텍스트를 읽고 오퍼레이터와 대화 |
| `--tools=@notes` | 7 | ~7 KB | ~2k | 현재 프로젝트의 메모 읽기와 편집, 프로젝트 전환 불가 |
| `--tools=@notes --read-only` | 3 | ~5 KB | ~1k | 프로젝트 상태와 메모 조회만 제공 |

메모 전용으로 시작할 때는 `gori mcp --project NAME --tools=@notes`로 프로젝트를 지정하세요. 이 구성에서는 프로젝트를 전환하거나 만들 수 없습니다. 읽기만 필요하면 `--read-only`를 추가하세요.

토큰은 바이트 ÷ 4로 잡은 JSON 어림값이며, 실제 값은 클라이언트의 토크나이저가 정합니다.

**어디서 시작할까.** [`eval/`](https://github.com/hahwul/gori/tree/main/eval)의 에이전트 평가가 캡처 분석 과제(캡처한 플로우를 읽고, 거르고, 세고, 연결하기)로 프로필별 차이를 측정합니다. Sonnet과 Haiku 모두 프로필에 따라 과제 성공 여부가 눈에 띄게 달라지지는 않았지만, 비용은 크게 달랐습니다. 같은 답에 전체 카탈로그는 `@minimal`보다 입력 토큰을 중앙값 3.5~4배 썼습니다(과제별로는 1.7~5.5배, `--read-only`는 약 1.6배, `@recon`은 약 1.4배). 카탈로그는 턴마다 다시 전송되므로 호출할 때마다 절대 차이가 벌어지고, 작은 모델일수록 호출이 많습니다. 캡처를 읽고 파악하는 에이전트라면 `--tools=@recon --read-only`부터, History와 플로우만 읽는다면 `@minimal`부터 시작하세요. `@recon`만 쓰면 요청 재전송과 이슈·노트 기록이 더해집니다. 전체 카탈로그는 워크벤치(fuzz, discover, authorize, sequence)를 돌리는 에이전트에 두세요. 이 경우는 아직 평가에서 측정하지 않습니다.

| 프로필 | 도구 |
| --- | --- |
| `@analysis` | `ql_reference`, `ql_explain`, `list_history`, `get_flow`, `get_response_body_chunk` |
| `@minimal` | `project_info`, `list_projects`, `switch_project`, `create_project`, `ql_reference`, `ql_explain`, `list_history`, `get_flow`, `get_response_body_chunk`, `get_current_context`, `get_repeater_context`, `get_issue`, `list_sitemap`, `intercept_get`, `intercept_list`, `operator_messages`, `reply_to_operator`, `ask_operator` |
| `@notes` | `project_info`, `list_notes`, `get_note`, `create_note`, `update_note`, `append_note`, `delete_note` |
| `@recon` | `@minimal`에 더해 `list_scope`, `list_params`, `list_js_endpoints`, `scan_js_endpoints`, `compare_flows`, `list_env`, `decode`, `jwt_decode`, `jwt_verify`, `probe_scan`(패시브만), `probe_issues`, `probe_promote`, `probe_dismiss`, `list_issues`, `list_notes`, `get_note`, `send_request`, `create_issue`, `update_issue`, `create_note`, `update_note`, `append_note` |

헤드리스 캡처 분석은 `gori mcp --db capture.db --tools=@analysis`로 시작할 수 있습니다.
시작할 때 프로젝트가 바인딩되어 있어야 하며, 프로젝트 선택·전환이나 TUI 메시지 도구는 제공하지 않습니다.

여러 플로우에서 값을 추출할 때는 개별 `get_flow` 대신 `list_history`의 `columns`를 사용하세요.
예를 들어 `["rid=header:X-Request-Id", "body=jsonpath:$"]`로 헤더와 본문을 함께 추출할 수 있습니다.
`fields: []`는 필수 문맥과 추출 컬럼만, `fields: ["url", "status"]`는 선택한 메타데이터도 반환합니다.
ID·상태·출처·조작 이력·권고·오류·요청한 컬럼과 페이지 커서는 유지되며, `fields`를 생략하면 전체 행을 반환합니다.


프로필은 고정된 이름 목록이므로, 이후 버전이 `list_*` 도구를 추가해도 `@recon`은 커지지 않습니다. 둘 다 `switch_project`와 `create_project`를 포함하므로, 프로젝트가 하나도 없는 머신에서 바인딩 없이 시작해도 동작합니다. 핸드셰이크 `instructions`에는 `--tools`가 통째로 뺀 도구(Fuzzer, Param Miner 등)의 이름이 적혀 있어, 에이전트가 gori에 그 기능이 없다고 판단하지 않고 범위를 넓혀 달라고 요청할 수 있습니다.

`@recon`은 `probe_scan`을 패시브로만 제공합니다. `active`, `allow_unscoped`, `unsafe`, `aggressive`, `insecure`, `concurrency` 인자는 스키마에서 빠지고, 그중 하나를 켠 호출은 `TOOL_DISABLED`로 거절됩니다. 도구 전체를 쓰려면 스펙에 이름을 적으세요(`--tools='@recon,probe_scan'`).

`--tools`는 도구 이름, `*` 글롭, `@프로필`을 쉼표로 나열한 것이고 왼쪽부터 적용됩니다. `-`를 앞에 붙인 항목은 빼냅니다:

```bash
gori mcp --tools=@recon                                          # 프로필
gori mcp --tools='@minimal,send_request'                         # 프로필 + 도구 하나
gori mcp --tools='@recon,-send_request'                          # 프로필 - 도구 하나
gori mcp --tools='-fuzz_*,-mine_*,-discover_*,-sequence_*'       # 비동기 워크벤치만 제외
```

도구 이름이 접두어 계열(`list_*`, `intercept_*`, `fuzz_*`, `oast_*`)로 지어져 있으므로 글롭 하나로 그룹을 고를 수 있습니다. 빼기로 시작하는 스펙은 전체에서 출발하므로 이후 버전이 도구를 추가해도 계속 동작합니다.

도구 설명에 명시된 필수 후속 도구(비동기 작업의 상태·결과·중지, flow 본문 페이지 읽기 등)는 전이적으로 자동 포함됩니다. 나중에 부모 도구는 남기고 필수 동반 도구를 제외하면 시작 시 충돌을 거부합니다. 제외 항목 뒤에 동반 도구를 다시 추가하거나 부모 도구를 빼세요. 조건부 라이브 인터셉트 읽기 도구는 제외 지정을 따릅니다. `intercept_get`은 숨겼지만 `intercept_list`는 제공한다면 `get_current_context`가 미리보기와 메타데이터를 볼 수 있다고 안내하면서 전체 상세 내용은 제공되지 않는다고 알립니다. 둘 다 숨겼다면 보류 항목을 이 서버에서 읽을 수 없다고 알리고, 어느 읽기 도구도 되살리지 않습니다.

스펙을 너무 좁히면 서버가 프로젝트를 *고를* 방법조차 잃을 수 있습니다. Git 워크스페이스 밖이거나 `--no-project`로 시작했거나 지정한 데이터베이스가 열리지 않아 바인딩이 없는데 스펙이 `switch_project`와 `create_project`를 둘 다 남기지 않으면, 에이전트가 무엇을 호출해도 프로젝트를 붙일 수 없습니다. `list_projects`는 목록만 보여줄 뿐 아무것도 바인딩하지 않습니다. gori는 이를 시작 시점에 경고하고, `NO_PROJECT` 오류도 없는 도구를 가리키지 않고 같은 내용을 알립니다. 스펙에 `switch_project`를 남기거나 `--project`/`--db`를 넘기세요.

반대로 서버를 한 프로젝트에 *묶어 두려면* `--pin-project`를 씁니다. 서버를 다시 바인딩하거나 다른 프로젝트를 읽는 도구(`list_projects`, `switch_project`, `create_project`, `delete_project`, `import_project`, `export_project`, `diff_projects`)를 `--tools`·`--read-only`가 좁힌 결과에서 추가로 뺍니다. `--read-only`만으로는 `switch_project`가 계속 동작합니다. 고정해도 파일시스템 접근은 제한되지 않습니다. 경로를 받는 도구(`import_flows`, 워드리스트 파일)는 서버가 읽을 수 있는 파일이면 여전히 읽습니다. 고정한 채 프로젝트 없이 시작하게 되면(`--no-project`, 워크스페이스 밖, 열리지 않는 데이터베이스) 시작을 중단합니다.

아무것도 매치하지 않는 패턴이나 프로필은 더 적은 도구로 서버를 띄우지 않고 시작 시 중단하며 후보를 제안합니다(`--tools: "list_hisotry" matches no tool — did you mean list_history?`). 제외된 도구는 `tools/list`에 나오지 않고, 그래도 호출하면 어떤 플래그가 감췄는지 밝히며 거절합니다. `--tools`는 `--read-only`와 함께 쓸 수 있고, 다른 플래그처럼 `--install-*`과 같이 주면 설치되는 명령에 기록됩니다. 주지 않으면 설치되는 명령에 `--tools=@recon`이 들어갑니다.

## TUI에서 에이전트 보기 {#seeing-an-agent-from-the-tui}

MCP 서버가 프로젝트에 붙어 있는 동안에는 gori에 표시됩니다. 프로젝트 선택창에서는 해당 행에 `mcp` 표시가 붙고(둘 이상이면 `mcp×2`), 프로젝트를 열면 상단 바에 클릭 가능한 `mcp:<client>` 칩이 나타납니다. 칩을 클릭하거나 명령 팔레트에서 `app.agents`를 실행하면 붙어 있는 에이전트를 나열하는 카드가 열립니다. 이름·버전·pid·연결 시각·읽기 전용 여부가 표시됩니다. 이름은 클라이언트의 `clientInfo` 핸드셰이크에서 오고, `--read-only`로 시작한 서버는 거기서 읽기 전용으로 표시됩니다. 행은 프로세스가 종료되면 사라집니다.

## 에이전트에 설치하기 {#installing-into-an-agent}

### Claude Desktop 확장 {#claude-desktop-extension}

Claude Desktop은 `.mcpb` 번들을 한 번에 설치합니다. 더블클릭하거나, 창에 끌어다 놓거나, 설정 → Extensions → Advanced settings → Install Extension을 씁니다. 릴리스마다 플랫폼별 번들이 붙고, 그 안에 그 플랫폼의 바이너리가 들어 있으므로 gori를 먼저 설치하지 않아도 됩니다. 받는 곳은 [설치 페이지](/ko/getting-started/installation/#claude-desktop-extension)입니다. 공식 Claude Desktop은 macOS와 Windows이고, Linux 번들은 비공식 빌드용입니다.

번들 안의 서버는 `gori mcp --no-project --tools=@recon`으로 실행됩니다. `--no-project`는 Claude의 작업 디렉터리(engagement가 아님)가 우연히 들어 있는 Git 체크아웃에 묶이지 않게 합니다. 에이전트가 프로젝트를 나열하거나 만듭니다. `@recon`은 아래 프로필입니다. 번들은 TUI를 설치하지 않고, 표의 플래그도 받지 않습니다. 프로젝트나 데이터베이스를 고정하거나 다른 도구 프로필을 쓰려면 gori를 설치하고 `--install-claude`를 쓰세요. 번들과 그 설정 항목은 서버가 둘이므로 하나만 켜 둡니다.

gori는 널리 쓰이는 클라이언트의 MCP 설정을 대신 작성해 줍니다.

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

Claude Desktop과 Hermes를 뺀 나머지 클라이언트는 macOS·Linux·Windows에서 모두 같은 위치에 설정을 둡니다. Hermes는 `$HERMES_HOME`이 설정돼 있으면 그 값을, 없으면 `~/.hermes`(Windows는 `%LOCALAPPDATA%\hermes`)를 읽습니다. Claude Desktop만 Electron의 앱 데이터 디렉터리를 따릅니다. macOS는 `~/Library/Application Support/Claude/`, Windows는 `%APPDATA%\Claude\`, Linux는 `$XDG_CONFIG_HOME/Claude/`(기본값 `~/.config/Claude/`)입니다. gori는 이 변수를 읽으므로 Nix나 home-manager처럼 세션에서 값을 옮겨 둔 환경도 따라갑니다.

예외는 **Flatpak** Claude Desktop입니다. 이 빌드는 샌드박스 안쪽의 `XDG_CONFIG_HOME`(`~/.var/app/<app-id>/config/Claude/`)을 읽는데, 호스트 셸에서 실행되는 gori는 그 값을 볼 수 없습니다. 이 경우 gori는 `~/.config/Claude/claude_desktop_config.json`에 쓰고 그 경로를 출력하니, 파일을 샌드박스 디렉터리로 직접 복사하세요. 설치 명령은 항상 기록한 파일을 출력하므로, 그 줄을 사용 중인 빌드가 읽는 위치와 맞춰 보세요.

```bash
gori mcp --install-claude-code
gori mcp --install-codex
gori mcp --install-grok
gori mcp --install-hermes
gori mcp --install-pi
gori mcp --install-claude-code --install-codex  # 한 번에 여러 클라이언트
```

Codex와 Grok은 `[mcp_servers.gori]` 테이블이 있는 TOML을, Hermes는 `mcp_servers:` 항목이 있는 YAML을 사용합니다. 나머지 클라이언트는 JSON을 씁니다. 설치 후 클라이언트를 재시작하거나 세션을 다시 열어 MCP 서버를 다시 로드하세요. TOML 테이블에는 `tool_timeout_sec = 600`을, `--install-agy` 항목에는 `timeoutSeconds: 600`을 함께 씁니다. Codex는 기본적으로 60초, Antigravity는 도구 호출당 180초가 지나면 호출을 취소하므로(Grok도 같은 TOML 키를 읽습니다), `minimize_repeater`나 active `probe_scan`처럼 오래 걸리는 동기 도구가 중간에 끊깁니다. 이미 적어 둔 타임아웃 값(및 Antigravity의 `eager` 같은 도구별 `tools` 설정)은 다시 설치해도 유지합니다. 기존 설정 파일은 제자리에서 갱신됩니다. 다른 서버·테이블·주석은 그대로 두고, 파일 권한도 유지하며, 교체는 원자적이라 설치가 중간에 끊겨도 파일이 잘려 나가지 않습니다. gori는 TOML과 YAML 파일을 텍스트로 편집하므로 설정 주변에 적어 둔 주석이 남습니다. 주석이 없는 JSON 설정은 파싱한 뒤 다른 키를 유지한 채 다시 씁니다. 안전하게 끼워 넣을 수 없는 설정 파일은 건드리지 않고 그 사실을 알립니다.

클라이언트가 리포지토리 디렉터리 밖에서 MCP를 시작해도 서버는 unbound로 연결되며, 에이전트가 도구로 프로젝트를 고르거나 만들 수 있습니다. 설치 시점에 engagement 하나로 고정해 두려면 선택자를 넘기세요. 예: `gori mcp --project my-engagement --install-codex`.

`--install-*`과 함께 넘긴 플래그는 모두 설치되는 커맨드에 기록됩니다. 선택자(`--project`, `--db`, `--workspace`, `--no-project`, `--use-active-project`), `--read-only`, `--tools`, `--pin-project`, `--insecure-upstream`, `--config`가 해당합니다. `--tools`를 주지 않으면 `--tools=@recon`이 기록되고 설치 출력이 그렇다고 알려 줍니다. 모든 도구를 원하면 `--tools='*'`를 넘기세요. 클라이언트는 사용자가 고르지 않은 작업 디렉터리에서 서버를 실행하므로 경로는 절대 경로로 변환됩니다.

## 호스트 앱에서 실행하기 {#running-from-a-host-app}

에이전트 세션을 직접 띄우는 앱(컨트롤 센터, 에디터 플러그인, CI 러너 등)은 engagement마다 gori 프로젝트 하나를 두고, 누가 무엇을 고르지 않아도 그 프로젝트를 쓸 수 있습니다. 이 절은 그런 호스트가 기댈 수 있는 약속입니다. 여기 나오는 플래그, 파일, JSON 필드는 안정적으로 유지되며, 새 항목은 이름을 바꾸지 않고 옆에 추가합니다.

### 프로젝트

```bash
gori mcp --workspace=/path/to/engagement --pin-project --tools=@recon
```

- `--workspace=DIR`은 DIR을 정규 경로로 바인딩합니다. 처음 시작할 때 DIR의 basename을 이름으로 프로젝트를 만들고, 이후에는 에이전트가 어느 디렉터리에서 돌든 같은 프로젝트를 제공합니다. 프로젝트 이름을 바꿔도 바인딩은 유지됩니다. 존재하지 않는 디렉터리는 거부합니다. 서버는 이유를 담아 unbound로 시작하고, `--pin-project`면 1로 종료합니다. `--workspace`는 `--db`, `--project`, `--use-active-project`, `--no-project`와 함께 쓸 수 없습니다.
- 아래 `gori run` 명령에 쓸 데이터베이스는 `gori run project list --query=DIR --format json`에서 `workspace`가 DIR의 정규 경로인 행을 고르면 됩니다(쿼리는 부분 일치). 그 행에 `db_path`와 `id`가 있습니다. 모든 명령에 `--db=<db_path>`를 넘기세요.
- 프로젝트는 다른 프로젝트처럼 `$GORI_HOME/projects/`에 있으므로 운영자는 TUI 프로젝트 선택기에서 열 수 있고, 선택기 검색은 바인딩된 경로로도 찾습니다. TUI, 캡처, 여러 MCP 서버가 동시에 열어도 됩니다. 캡처가 도는 동안 연 TUI는 view-only입니다. 그 캡처의 주소를 표시하고, **Open browser**와 **Copy env**도 클라이언트를 그 주소로 보냅니다. DIR에는 아무것도 쓰지 않습니다.
- `--pin-project`는 에이전트를 그 프로젝트에 묶어 둡니다. `--tools`로 카탈로그가 모델 컨텍스트를 얼마나 쓸지 정하며, 개수와 크기는 시작 로그에 나옵니다. `--read-only`는 액션 도구를 뺍니다.

### 에이전트 자체 트래픽 캡처

프로젝트마다 캡처 하나를 호스트가 시작하고 멈춥니다.

```bash
gori run capture --db=DB -p 0 -l 127.0.0.1 --format=jsonl --ready-file=/tmp/run/gori-ready.json
```

- `-p 0`은 빈 포트를 고릅니다. 리스너가 뜨면 `--ready-file`에 `{"host","port","listening","ca","pid","db","applied_generation"}`가 원자적으로 기록됩니다. 시작 전에 파일을 지우고, 생기기를 기다리세요. STDOUT으로는 끝난 플로마다 JSON 객체 하나가 흘러나옵니다.
- SIGTERM(또는 SIGINT, SIGHUP)으로 멈춥니다. 붙잡힌 요청을 풀고, 대기 중인 플로를 닫고, ready 파일과 프로젝트의 캡처 상태 파일을 지웁니다. 종료 코드는 `130`, SIGHUP이면 `129`입니다. SIGKILL 뒤에는 두 파일이 남고 다음 캡처가 덮어쓰므로, 오래된 ready 파일은 `pid`를 확인한 뒤에 믿으세요.
- 호스트가 죽거나 SIGKILL을 받아도 캡처가 남지 않게 하려면 `--parent-pid=$HOST_PID`를 주거나(1초마다 확인), 캡처의 STDIN으로 이어진 파이프를 열어 둔 채 `--exit-on-stdin-close`를 주세요(파이프가 닫히는 즉시 멈춥니다). 어느 쪽이든 SIGTERM과 같은 방식으로 멈추고, 두 파일을 지우고, 이유를 STDERR 한 줄로 알린 뒤 `4`로 종료합니다. 플래그가 없으면 둘 다 하지 않으므로 운영자가 직접 띄운 캡처는 영향을 받지 않습니다. STDOUT을 읽던 쪽이 사라진 캡처도 출력할 다음 플로에서 같은 방식으로 멈추고 `141`로 종료합니다.
- 캡처가 도는 동안 STDOUT을 계속 읽으세요. 읽기를 멈춘 쪽이 프록시를 느리게 하지는 않지만, 스트림이 버퍼 너머로 밀린 동안 도착한 플로는 스트림에서 빠지고(History에는 모두 남습니다), STDOUT이 가득 찬 채 멈춘 캡처는 종료까지 2초쯤 더 걸립니다.
- 이미 그 프로젝트를 캡처 중인 gori(예: 운영자의 TUI)가 있으면 `gori run capture`는 `gori: not capturing — … close that instance first`와 함께 1로 종료합니다. `gori run shell --db=DB --print`는 캡처가 살아 있을 때만 성공하므로, 호스트는 먼저 확인하고 실행 중인 캡처를 재사용할 수 있습니다.
- 실행 중에 CLI, MCP, TUI가 바꾼 스코프, 샌드박스, 우회 목록은 2초 안에 적용됩니다. 언제 적용됐는지 알려면 `scope sync`(또는 `scope --format json`)가 출력하는 `generation`을 읽고, ready 파일과 프로젝트의 `.capture.status`에 있는 캡처의 `applied_generation`이 그 값 이상이 될 때까지 기다리세요. 두 파일은 리로드가 더 새 generation을 적용할 때마다 원자적으로 다시 기록됩니다. 0.10.1보다 오래된 gori가 바꾼 내용도 적용은 되지만 generation은 움직이지 않습니다.

### 자식 프로세스 환경

```bash
gori run shell --db=DB --print --format json --client=session-42
```

자식 프로세스에 설정하고 지울 변수(`set`, `unset`)와 함께 프록시(`proxy`, 클라이언트 태그를 로그인으로 담음), CA 번들(`ca_bundle`: `$GORI_HOME/shell/` 아래의 시스템 루트 + gori 루트), gori 루트 단독(`ca_cert`), 변수로는 닿지 않는 것(`not_covered`: macOS의 1.27 이전 Go, Go와 루프백, `NODE_USE_ENV_PROXY`가 없는 Node, Java, certifi에 고정된 라이브러리)을 출력합니다. text 형식은 같은 내용의 `export` 줄에, 대화형 gori 셸이 터미널의 원래 변수를 되돌릴 때 쓰는 `GORI_SHELL_ORIG_*` 기록이 더해진 것입니다. 이 기록은 변수를 그대로 복사하므로(비밀번호가 든 상속된 `HTTPS_PROXY` 등), 호스트는 export 줄을 적용하지 말고 이 기록을 뺀 JSON의 `set`과 `unset`으로 자식 환경을 만드세요. 이 변수는 에이전트가 실행하는 명령에 설정하세요. 에이전트 프로세스 자체에 설정하면 에이전트의 모델 API 호출도 gori를 거치므로, 그 호스트는 우회 목록(아래)에 넣으세요.

`unset`에는 로컬 대상도 캡처되도록 항상 `NO_PROXY`와 `no_proxy`가 들어 있습니다. 그러면 자식이 보내는 모든 것이 루프백 트래픽까지 gori를 거칩니다. 로컬 모델 게이트웨이, 언어 서버, 호스트 자신의 로컬 API도 마찬가지입니다. 그런 트래픽을 캡처에서 빼야 하는 호스트는 `set`/`unset`을 적용한 다음 자식에 자기 `NO_PROXY`를 설정하세요(예: `NO_PROXY=127.0.0.1,localhost,::1`). Go는 어차피 루프백을 프록시하지 않습니다.

### 세션 구분

클라이언트가 보내는 모든 플로에는 프록시 로그인의 사용자 이름이 태그로 붙습니다: `HTTPS_PROXY=http://session-42:x@127.0.0.1:PORT`(`--client`가 쓰는 값). 태그는 `gori run history --format json`, 캡처 jsonl, MCP `list_history`와 `get_flow`에서 `client_tag`, HAR에서 `_goriClientTag`이며 `client:session-42`로 거릅니다. 비밀번호는 읽지 않고, `Proxy-Authorization` 헤더는 전달하거나 저장하기 전에 지웁니다. 태그는 `A-Z a-z 0-9 . _ -`로 된 1~64자입니다.

### 스코프와 샌드박스

스코프는 `gori run project scope --format json`이 출력하는 것과 같은 JSON 문서입니다.

```json
{"sandbox": true,
 "rules": [{"kind": "include", "type": "host",  "pattern": "*.shop.acme.test"},
           {"kind": "include", "type": "regex", "pattern": "^https://api\\.acme\\.test:8443/"},
           {"kind": "exclude", "type": "string", "pattern": "https://shop.acme.test/admin"}],
 "bypass_hosts": ["api.anthropic.com", "*.openai.com"]}
```

`gori run project scope sync --db=DB --from scope.json`은 문서가 적은 섹션을 한 트랜잭션으로 정확히 그렇게 만들고, 두 번째 실행은 아무것도 바꾸지 않습니다. 문서가 빼놓은 섹션은 그대로 둡니다. `{"bypass_hosts": ["api.anthropic.com"]}`는 우회 목록만 바꾸고 규칙은 그 순간의 상태(운영자가 방금 고친 내용 포함) 그대로 두므로, 호스트가 스코프 전체를 읽고 고쳐 다시 쓸 필요가 없습니다. `"rules": []`는 비어 있되 적힌 것이므로 규칙을 지웁니다. 아무 섹션도 적지 않은 문서는 거부합니다. `--dry-run`으로 바뀔 내용을 먼저 보고, `--format json`은 `{"changed","dry_run","added","removed","enabled","sandbox","bypass_hosts","generation","scope"}`를 알려 줍니다(쓰기 후 목록인 `scope`는 `--dry-run`에서 빠지고, `generation`은 쓰기 후의 스코프 generation입니다). `scope add`가 거부할 규칙, 이 gori가 모르는 키, JSON 타입이 틀린 필드(`"kind": null`, `"type": 7`, 정수가 아닌 `id`나 `generation`), exclude가 가리키는 우회 항목(아래)이 있는 문서는 통째로 거부하고(종료 코드 1) 아무것도 바꾸지 않습니다. `"sandbox": true`이면 프록시는 스코프가 허용하는 것만 전달합니다.

- 차단된 HTTP/1.1 요청은 `403 Forbidden`, `X-Gori-Sandbox: blocked`, URL을 밝히는 한 줄 본문을 받습니다. `Host` 헤더 때문에 거부됐다면 본문은 그 헤더를 밝힙니다(`the Host header other.test (on a request to http://in-scope.test/)`). 어떤 규칙도 허용할 수 없는 호스트나 포트로 향하는 `CONNECT`는 터널이 열리기 전에 같은 403을 받습니다. HTTP/2에서는 스트림을 리셋합니다.
- host 규칙(`acme.test`, `*.acme.test`)은 모든 포트에서 그 호스트를 허용합니다. 포트를 적은 string·regex include는 그 포트만 허용합니다. 스킴의 기본 포트를 적은 것(`http://h:80/`, `^https://h:443/`)은 그 기본 포트를 뜻합니다.
- 대소문자: 호스트 이름은 모든 규칙 종류에서 소문자로 비교합니다(regex는 스킴과 호스트를 소문자로 바꾼 URL을 읽습니다). regex **include**에서는 경로의 대소문자가 유지되므로 `^https://h/app/`는 `/APP/`를 허용하지 않습니다. 오리진이 대소문자를 구분하지 않으면 `(?i:…)`를 쓰세요. regex **exclude**는 어느 쪽 string 규칙과 마찬가지로 대소문자를 구분하지 않고 비교하므로, `/APP/PRIVATE`로 `/app/private` exclude를 피할 수 없습니다. [샌드박스](/ko/guide/proxy/#sandbox)의 표를 참고하세요.
- 오리진을 적은 include는 그 오리진만 허용합니다. `scheme://host`로 시작하는 string은 URL의 접두사로 일치하며, 이 string과 `^https?://host/`(또는 `^https?://host:PORT/`)로 고정한 regex는 그 호스트만, 포트를 적었다면 그 포트만 허용합니다. 경로 string(`/api/`)과 고정하지 않은 regex(`api\.acme\.test/`)는 쿼리를 포함해 어느 호스트에서든 그 텍스트가 나오는 곳에 일치하므로, 샌드박스로 강제할 include에는 모두 오리진을 적으세요.
- 요청은 gori가 접속하는 호스트뿐 아니라 담고 있는 `Host` 헤더로도 판정합니다(HTTP/2의 `:authority`와 같습니다). 그래서 스코프 안 주소에 `Host: other.test`를 실은 요청은 거부됩니다.
- 스코프 안 요청이 오기 전에는 그 호스트에 패킷을 보내지 않습니다. 오리진을 적지 않은 경로 규칙(`/api/`)만 허용할 수도 있는 호스트는 요청이 통과하기 전에는 접속하지 않고 HTTP/1.1로 남습니다. 그런 호스트에서 h2를 쓰려면 규칙에 오리진을 적으세요(`https://host/path`, `^https://host/`). 블라인드 중계(TLS 패스스루 호스트, gori가 복호화하지 않는 `CONNECT`)는 host 규칙이 허용하고 그 호스트에 url 수준 exclude가 없을 때만 엽니다.
- 요청은 오리진이 해석할 법한 방식으로도 판정합니다. 다음 표기 중 하나에라도 exclude가 일치하면 막습니다: 점 세그먼트(`/app/../admin`, `%2e%2e`), 빈 세그먼트(`//`), `;` 매개변수(`..;`), 역슬래시, 두 번까지 모두 디코딩한 퍼센트 이스케이프(`..%2Fadmin`, `..%5Cadmin`, `%252e%252e`), 경로 문자로 읽은 `#`, userinfo, 명시한 기본 포트, 대소문자, 끝 점, punycode로 바꾼 IDN, 어떤 표기로 쓴 IPv4 주소(`[::ffff:10.0.0.5]`, `167772165`, `0x0a000005`, `10.5`). include는 보낸 경로와 해석된 경로(제 표기 그대로든 접은 표기든)를 허용해야 하고, 디코딩이 `..`를 드러내면 디코딩한 경로도 허용해야 합니다. 허용된 경로 안의 `%2F`는 전처럼 허용됩니다. [샌드박스](/ko/guide/proxy/#sandbox) 참고.
- include 규칙이 없으면 샌드박스는 모든 것을 막으며, `scope sync`가 경고합니다.

### 우회 호스트

`bypass_hosts`에는 호스트 앱의 도구가 계속 써야 하는 트래픽, 보통 에이전트 CLI의 모델 API를 적습니다. 우회 호스트로 향하는 `CONNECT`는 샌드박스보다 먼저, TLS 가로채기 대신 불투명한 터널로 중계됩니다. 클라이언트는 오리진의 인증서를 그대로 보고, gori는 그 연결에 대해 프로젝트에 아무것도 저장하지 않습니다. 플로도, 헤더도, 본문도, 개수도 없습니다. 호스트마다 로그에 중계했다는 줄 하나만 남습니다. TUI에서는 `gori.log`, `gori run capture`에서는 STDERR입니다. 항목은 정확한 호스트(`api.anthropic.com`은 그 이름에만 일치)나 `*.domain`(하위 도메인에만, 도메인 자체는 제외)이고, 다른 포트를 적지 않으면(`gateway.example.test:8443`) 443 포트에만 적용되며, regex나 경로는 받지 않으므로 느슨한 패턴 때문에 대상이 목록에 끼어드는 일이 없습니다. 레지스트리 2단계(`*.co.uk`, `*.com.au`)나 하위 도메인이 남의 사이트인 공유 호스팅 접미사(`*.cloudfront.net`, `*.amazonaws.com`, `*.github.io` 등) 아래의 `*.` 항목은 거부합니다. 그런 곳은 정확한 호스트를 적으세요. 우회 터널은 호스트 오버라이드를 거치지 않고 `CONNECT` 호스트의 이름 그대로 접속합니다. exclude가 우회 항목보다 우선합니다. `scope sync`는 exclude가 가리키는 호스트(host exclude, 또는 그 호스트에 고정된 string·regex exclude)를 중계하게 될 목록을 두 항목을 밝히며 거부하고, 이 검사가 생기기 전에 설정된 목록이라도 exclude가 가리키는 호스트는 블라인드로 중계하지 않습니다. 우회되는 것은 포워드 프록시의 `CONNECT`뿐입니다. **우회 호스트로 가는 평문 HTTP 요청은 헤더와 API 키까지 다른 요청처럼 캡처하고 게이트를 거치므로**, 모든 모델 제공자를 `https://` 엔드포인트로 지정하세요. 프로젝트를 가져오면 아카이브의 우회 목록은 버리고 그렇다고 알려 주므로, 목록은 언제나 이 머신에서 `scope sync`로만 생깁니다. `gori run project scope`가 항목을 보여 주므로(`--format json`에서는 `bypass_hosts`) 호스트가 사람에게 표시할 수 있습니다. TUI는 아직 이 목록을 보여 주지 않습니다.

### 증거와 재테스트

- 플로의 정확한 바이트: `gori run show ID --db=DB --format=raw`(또는 `har`, `json`). 본문은 한쪽에 2 MiB까지 저장됩니다. 플로 id는 보존 정책(기본 100,000개)과 `history clear`로 지워집니다.
- 지워지지 않는 사본: `gori run issues create -t TITLE --flow=ID --format json` 다음 `gori run evidence freeze --issue=N --ref=flow --ref-id=ID --format json`. 메시지마다 SHA-256과 함께 교환을 저장합니다.
- 재테스트: `gori run repeater create --flow=ID`, `gori run retest add --issue=N --repeater=R --assert=status:2xx`, 그리고 `gori run retest run --issue=N --format json`. `verdict`(`pass`, `fail` 등)를 출력하고 pass일 때만 0으로 종료합니다.

### 설치, 버전, 제거

- 새 머신에서 처음 시작해도 아무것도 묻지 않고 네트워크 호출도 하지 않습니다. `gori mcp`는 `$GORI_HOME`(`~/.gori`)과 빈 `projects/`, `wordlists/`, `protos/` 디렉터리를 만듭니다. CA는 첫 캡처가 만듭니다. `gori mcp`의 STDOUT에는 JSON-RPC만 나가고 로그는 STDERR로 갑니다.
- **버전 혼용:** 프로젝트를 처음 연 gori 0.10.0이 데이터베이스를 이전(스키마 V55)하며, 그 뒤로는 이전 gori가 그 데이터베이스를 거부합니다. 에이전트 설정이 아직 옛 설치를 가리키는 `gori mcp`를 포함해, 프로젝트를 여는 모든 gori가 0.10.0 이상이어야 합니다.
- `gori --version`은 `gori X.Y.Z`를 출력합니다. `gori mcp --help`, `gori run capture --help`, `gori run shell --help`, `gori run project scope --help`가 이 바이너리가 받는 플래그를 보여 주므로, 호스트는 쓰기 전에 `--workspace=DIR`, `--ready-file`, `--parent-pid`, `--client`, `sync`가 있는지 확인할 수 있습니다. 모르는 플래그는 STDERR에 `unknown option`을 쓰고 1로 종료합니다.
- gori가 보관하는 것은 모두 `$GORI_HOME` 아래에 있습니다. `settings.json`, `ca/`의 CA, `projects/`의 캡처 트래픽, `shell/`의 CA 번들, 로그입니다. 바이너리를 지워도 이것들은 남으며, 제거는 그래야 맞습니다. 트래픽과 운영자가 신뢰한 CA는 운영자의 것입니다. `gori run project delete`는 프로젝트 하나를 지우고, `gori run project prune`은 바인딩된 디렉터리가 사라진 빈 프로젝트를 지웁니다.

## 도구 {#tools}

**읽기 도구**(`--read-only`에서도 사용 가능. 단, 다음 다섯 가지 `scan_js_endpoints`, `oast_payload`, `oast_poll`, `reply_to_operator`, `ask_operator`는 제외):

두 도구가 같은 대상을 다르게 부르는 곳에서는 두 이름을 모두 받습니다. `get_flow` / `delete_flow`의 `id` 대신 `flow_id`, repeater 도구의 `id` 대신 `repeater_id`(그리고 `minimize_repeater`의 `repeater_id` 대신 `id`), `intercept_toggle`의 `enable` 대신 `enabled`, 그리고 이슈, 노트, 재테스트 단계, Match & Replace와 스코프 규칙 도구의 `id` 대신 `issue_id`, `note_id`, `step_id`, `rule_id`. 모든 `limit`은 기본값과 최댓값을 스키마(`default`, `minimum`, `maximum`)에 싣습니다. 목록 응답은 행 약 40 KB로도 제한됩니다. 페이지가 `limit`보다 먼저 `cut_by: "bytes"`, `has_more: true`로 끝날 수 있고, 평소의 커서(`next_before_id`, `next_since`, `next_cursor`, 또는 `next_offset`: 오프셋으로 페이징하는 목록이 다음에 넘길 `offset`으로 주는 값이며 끝에서는 null)로 멈춘 곳부터 이어집니다. 다 담지 못한 `ids` 집합은 나머지를 `remaining_ids`로 돌려주고, 바이너리 `get_response_body_chunk` 페이지는 base64가 들어가도록 48 KB에서 멈춥니다. 페이징하지 않는 목록은 담지 못한 항목을 id로 알려 주고(`authorize_results`의 `bypasses_unshown_ids`, `authorize_*`의 `skipped_unshown_ids`·`failed_unshown_ids`, `diff_projects`의 `issues_unshown_ids`), 커서가 없는 목록은 `truncated`로 알립니다(`probe_scan`, `list_sitemap`의 `unrequested`). `oast_poll`은 들어가는 만큼의 콜백을 돌려주고 나머지는 다음 폴링을 위해 남겨 둡니다(`has_more`). 문서 하나는 따로 한도를 둡니다. `export_openapi`는 기본적으로 40 KB까지 인라인하고 더 큰 문서는 `output_path`로 파일에 쓰며, `compare_flows` diff는 자체 256 KB 한도를 유지하고 `truncated`로 알립니다.

빈 결과가 나올 폴링은 대신 기다릴 수 있습니다. `since`를 준 `list_history`, `list_events`, `operator_messages`, `*_status`와 `*_results` 도구, `get_job`, `ws_session_send`는 `wait_ms`(최대 30000)를 받습니다. 빈 페이지는 새 행이 들어올 때까지, 실행 중인 작업은 끝날 때까지(`ws_*` 세션은 `after` 이후의 응답이 올 때까지, `ws_session_send`는 서버의 첫 메시지가 올 때까지) 붙잡고 있다가 그 즉시 돌아오며, 시간이 다 되면 평소처럼 빈 페이지나 실행 중 상태를 돌려줍니다. 플로우는 캡처하는 gori(흔히 다른 프로세스)가 쓰므로 대기 중에는 100 ms마다 프로젝트를 다시 확인합니다. 서버는 한 번에 호출 하나만 처리하므로 대기 중에는 뒤의 호출도 기다립니다. 호출을 취소하면 대기가 끝납니다.

| 도구 | 용도 |
|------|---------|
| `list_history` | 최신순으로 플로우 나열, 선택적 QL과 페이지네이션 포함. 각 행에 `source`가 실립니다(클라이언트가 보낸 트래픽은 `proxy`, `send_request`(기본으로 기록됩니다)는 `repeater`, 그 밖에 `discover`·`import` …). 그래서 gori가 만든 플로우가 대상에 대한 증거로 잘못 읽히지 않습니다. `src:`로 필터링합니다. 각 행(그리고 `get_flow`)에는 scheme, host, port, target을 History와 같은 방식으로 이은 `url`도 실려 `send_request{url}`에 바로 넘길 수 있습니다. `columns`에 `gori run ls --column`과 같은 `[LABEL=][req\|res:]kind:selector` 스펙을 주면 행마다 추출한 값(헤더, JSON 필드, 정규식 캡처)을 `columns` 객체로 함께 싣습니다. QL로 거를 수 있는 값입니다([columns](/ko/guide/proxy/#columns) 참고). 행마다 읽기가 한 번 늘어나므로 지정할 때만 동작합니다. `hide_static:true`는 TUI의 정적 파일 숨기기 렌즈(`-static:true`)와 같아서 정적 자산(이미지, 폰트, 오디오/비디오)을 뺍니다. `list_sitemap`과 `list_params`도 같은 인자를 받습니다. `ids`를 주면 그 집합을 한 번에 가져옵니다. `get_current_context`가 `selection.ids`로 돌려주는, 사용자가 마크한 행들입니다. 요청한 순서 그대로 오고, `limit`과 두 커서는 적용되지 않으며, 행이 없는 id는 `missing_ids`로, `query`가 뺀 것은 `filtered_out_ids`로 돌아옵니다. `count_only:true`는 페이지를 넘기는 대신 같은 필터에 걸리는 플로우 수를 `{count}`로, 행 없이 돌려줍니다. 이때 `ids`, 두 커서, `columns`는 거절합니다. `sort:"slowest"`나 `"largest"`는 소요 시간이나 전체 바이트(요청 + 응답, 행의 `size`) 순으로 상위 `limit`개를 커서 없이 돌려주고(`order: "slowest_first"`), 이때 두 커서, `ids`, `count_only`는 거절합니다. gori가 읽을 수 없는 쿼리 항목(`status:abc`)은 버려져 답이 넓어지므로, 응답의 `ignored_terms`가 그 항목을 알려 주고(쿼리를 받는 도구 모두 같습니다) `strict:true`를 주면 쿼리를 거절합니다. `count_only`는 개수가 유일한 답이므로 기본으로 거절하고, 넓어진 쿼리를 세려면 `strict:false`를 줍니다 |
| `list_events` | 작업 수명주기와 에이전트 활동을 추가 전용 피드로 전방 커서 조회. 플로우 행은 중복하지 않습니다. 모든 이벤트가 `actor`(행위 표면: `tui` / `cli` / `mcp`)를 담고 있어 에이전트가 자기 쓰기와 운영자의 쓰기를 구분할 수 있습니다. 에이전트 행동에는 클라이언트 이름과 pid인 `actor_label`도 담겨 두 에이전트를 구분합니다. 설정 변경은 누가 하든 기록됩니다. 사람은 같은 피드를 **Activity** 탭에서 읽습니다 |
| `operator_messages` | 오퍼레이터가 gori TUI에서 에이전트에게 입력한 메시지("Tell the agent…")입니다. 이 세션 또는 붙어 있는 모든 에이전트에게 보낸 것을 전방 커서로 읽습니다. gori는 가능하면 즉시 전달하고(Claude Code의 피어 메시지, Codex의 `codex queue` 전달, 채널 이벤트) 아직 남은 것은 에이전트의 다음 tool result에 실어 보냅니다. 이 도구는 모든 에이전트에 있는 폴백이므로 턴을 시작할 때 호출하세요. 반환한 메시지는 전달됨으로 표시되어 오퍼레이터의 알림 링에 "picked up"으로 보입니다 |
| `reply_to_operator` | gori의 오퍼레이터에게 답합니다. `summary`는 알림 링과 Miss Ring 말풍선에 보이는 한 줄, `detail`은 링에서 ↵로 여는 긴 본문, `level`은 색, `in_reply_to`는 답하는 오퍼레이터 메시지 id입니다. 답은 gori에 있는 오퍼레이터에게 알림으로 닿습니다. 그 프로젝트에 gori TUI가 열려 있으면 바로 뜨고, 닫혀 있었다면 다음에 열 때 노트 하나로 요약됩니다 |
| `ask_operator` | gori의 오퍼레이터에게 결정을 선택 카드로 묻습니다. `question`은 한 줄, `choices`는 2~4개의 라벨, `detail`은 선택적인 설명, `default`는 카드가 처음 가리키는 선택지, `expires_in_minutes`는 기다리는 시간(기본 30분)입니다. 질문 `id`를 담아 바로 반환하고, 답은 나중에 `in_reply_to`가 그 id이고 `outcome`이 `answered`, `dismissed`, `expired` 중 하나인 오퍼레이터 메시지로, `operator_messages`가 다루는 모든 경로를 타고 돌아옵니다. 결과에는 `reply_to_operator`처럼 `tui`가 실립니다 |
| `list_views` | 프로젝트의 History [뷰](/ko/guide/proxy/#views). `list_history{view}`가 렌즈로 적용하는 이름 붙은 QL 쿼리로, `query`를 대체하지 않고 그 위에 AND로 얹힙니다. 기본 뷰 7종(`All`, `History`, `History + Repeater`(기본값), `WebSocket`, `gRPC`, `SSE`, `Errors`) → 글로벌 라이브러리 → 프로젝트 순이며, `active`는 TUI가 보고 있는 뷰를 표시합니다. 이 값은 `list_history`에 적용되지 **않습니다**. 그쪽은 넘긴 `view`로만 거릅니다 |
| `get_flow` | 한 플로우의 전체 요청 + 응답. 자격 증명 헤더 값은 `include_sensitive`가 없으면 `[REDACTED:3f1c9ab4]`로 나옵니다. 같은 값은 같은 [태그](/ko/reference/cli/#run-redact)를 쓰므로, 두 사용자의 쿠키를 보지 않고도 구분할 수 있습니다. `Set-Cookie`는 이름과 속성을 남깁니다(`sid=[REDACTED:3f1c9ab4]; Path=/; HttpOnly`). 본문은 기본적으로 8 KB까지 인라인되고, 더 길면 잘린 자리에 나머지를 읽을 `get_response_body_chunk` 호출을 알려 주는 `more` 필드가 붙습니다(`body_mode:"full"`은 64 KB까지). [리댁션 프로파일](/ko/reference/cli/#run-redact)이 기본 적용된 곳에서는 본문이 정제되어 `body_redaction` 객체와 함께 돌아오며, 이때는 `get_response_body_chunk`가 리댁션되지 않은 저장 바이트를 넘겨주기 때문에 기본값이 `full`로 유지됩니다. `include_sensitive:true`는 헤더 리댁션과 함께 본문 리댁션도 끕니다. 소켓의 `ws_messages`는 처음 500개이며, `ws_query`(`ws:needle`, `ws~regex`, QL `ws:` 필드와 같은 매칭)는 그 한도 전에 좁히고, 이때 `count`는 매칭된 총수, `ws_total`은 소켓 전체 수입니다. `reflected:true`는 `reflected` 객체를 더합니다. 요청에 보낸 값이 응답에 다시 나온 곳을 입력 이름과 위치로 알려주고, 이스케이프되지 않고 돌아온 특수문자를 `kept`에 담습니다 |
| `get_response_body_chunk` | `get_flow`, `send_request`, `get_repeater_context`가 잘렸다고 알린 본문을 한 페이지 최대 64 KiB씩 조회. 플로우나 Repeater 세션의 응답은 기본적으로 디코드해서(`raw:true`면 와이어 바이트), 요청은 `part:"request"`로 읽습니다. 캡처 상한에 잘린 본문은 `source_truncated`라고 알려 줍니다. 그 바이트는 저장된 적이 없으니 페이징하지 말고 다시 보내세요. `find`(정규식, QL `body~`와 같은 매칭)는 페이지 대신 `offset`부터의 매치를 `{offset, length, snippet}`으로 돌려줍니다. 같은 바이트를 검색하므로 각 `offset`으로 바로 그 매치를 페이징할 수 있고, `has_more`/`next_offset`으로 검색을 이어 갑니다 |
| `list_sitemap` / `list_sitemap_tags` | 고유 엔드포인트(host, method, path와 이를 이은 `url`, 기본 한 페이지 50개. 쿼리를 접은 행의 `url`에는 쿼리 문자열이 없고, 실제 target은 `query_targets`에 있습니다)와 거기에 달린 태그. `list_sitemap`의 `query`는 TUI 트리처럼 Sitemap의 `tag:`도 받습니다. `include_routes:true`를 주면 싱글 페이지 앱에서 클라이언트가 열었지만 요청은 없던 페이지가 `routes`로 함께 나옵니다. `query`는 이 페이지도 거르며, 주소나 `tag:` 말고 다른 것을 묻는 쿼리면 목록이 비고 `routes_note`가 이유를 알려 줍니다. API가 다른 origin에 있는 앱도 이 필드에 나오는데, 이런 앱의 화면은 운영자가 DOM 훅을 켜 둔 동안에만 잡힙니다. 각 행에는 `get_flow`로 열 수 있는 그 엔드포인트의 플로우 하나(응답이 있는 가장 최근 것, TUI가 여는 것)가 `sample_flow_id`로 실립니다. 쿼리를 접은 행은 여러 target을 대표하므로 대신 `query_targets`마다 하나씩 `query_target_flow_ids`가 실리고, 쿼리 문자열 없는 경로 자체도 캡처됐다면 `bare_target_flow_id`가 실립니다. 능동 도구(Repeater, Fuzzer, Miner, Sequencer, Authorize, Probe, Retest)가 History에 기록한 플로우나 저장된 퍼즈 실행 결과가 있는 행에는 `touched_by`(도구 → 수, 쿼리를 뺀 경로 기준)가 붙고, `untested:true`는 둘 다 없는 행만 남깁니다. 기록(`record_history`)도 저장(`save_results`)도 하지 않은 스윕은 셀 흔적을 남기지 않으며, 테스트할수록 `untested` 목록이 줄어드니 페이지를 넘기지 말고 offset 0부터 다시 부르세요 |
| `list_js_endpoints` / `scan_js_endpoints` | 캡처된 JavaScript가 참조하지만 요청이 닿지 않은 엔드포인트와, 각각을 읽어 온 플로우, 줄, 문자열. 스캔은 새 JS/HTML 응답을 읽을 뿐 요청은 보내지 않습니다. `list_sitemap`에 `include_unrequested:true`를 주면 `unrequested`로 함께 나옵니다 |
| `list_params` | 엔드포인트별 파라미터 목록: 위치별 입력 이름, 등장 횟수, 샘플 값(자격 증명은 가림), 응답에 값이 반사되는지 여부. 행마다 `scheme`, `host`, `port`가 실리고, `origin`(`http://127.0.0.1:19021`)으로 한 호스트의 서비스 하나만 고를 수 있습니다 |
| `export_openapi` | 캡처된 API를 OpenAPI 3.0.3 문서로 인라인 반환합니다(JSON 객체, `format:"yaml"`이면 YAML). 템플릿 경로, 파라미터, 추론한 요청·응답 스키마, servers, 보안 스킴이 들어갑니다. `host`로 호스트를 좁히듯 `origin`으로 스킴·호스트·포트 하나로 좁힙니다. 자격 증명 값은 넣지 않고, 예시 값은 `examples:true`일 때만 가려서 넣습니다. `max_endpoints`와 `max_bytes`(인라인 기본값 40 KB)로 크기를 제한하고, 잘리면 `truncated`로 알립니다. `output_path`를 주면 응답 대신 파일로 씁니다(`--read-only`에서는 거절, gori 홈 안은 불가, 새 파일은 숨김 파일이 아니고 `.json`, `.yaml`, `.yml`로 끝나야 함, 기존 파일은 `overwrite:true`일 때만, 그것도 OpenAPI 문서일 때만 덮어씁니다). `@recon` 크기 예산을 넘기므로 전체 카탈로그에만 있습니다 |
| `list_issues` / `get_issue` | 분류한 이슈를 읽습니다. 제목에 “poster”가 들어간 열린 이슈를 찾으려면 `list_issues`에 `{"query":"title:poster status:open"}`을 전달하세요. `title:` 없이 검색하면 제목과 호스트를 모두 검색합니다. `list_issues{format:"markdown"\|"sarif"}`는 조회한 페이지를 CLI와 같은 보고서 내보내기로 렌더링합니다. 기본값은 JSON입니다. `get_issue{format:"nuclei"}`는 이슈 하나를 Nuclei 템플릿으로 돌려주며, 상태 코드만 보거나 값을 가렸으면 `notes`가 알려 줍니다(`include_sensitive`면 인증 헤더 값과 마스킹 프로필이 가릴 본문 값을 그대로 두고, retest 초안의 `$ENV`·바인딩 토큰도 값으로 채움). 64 KiB를 넘는 템플릿은 `QUOTA_EXCEEDED`로 거부하므로 `gori run issues show <id> --format nuclei`로 쓰세요 |
| `probe_scan` | 캡처된 플로우와 Repeater 탭 재스캔. `active:true`가 아니면 패시브(요청 0건)이고, 액티브는 쓰기 권한이 필요하며 스코프 게이트를 거침. `persist:true`면 찾은 결과를 라이브 스캐너와 같은 방식으로 합쳐 `probe_issues`가 읽는 판정 목록에도 기록(`--read-only`에서는 거절). 액티브 스캔은 `coverage`로 실행하지 않은 체크, 요청의 일부만 다룬 체크, 스코프 밖의 엔드포인트, 응답을 받지 못한 프로브를 알려 줌. 응답을 받은 프로브가 하나도 없으면 `active_tested`가 `false` |
| `probe_issues` | Probe 탭에 저장된 발견 항목을 트리아지 상태로 조회(기본은 open만) |
| `list_dom_events` | 운영자가 [DOM 훅](/ko/guide/scanning/#dom)을 켠 동안 페이지가 DOM 싱크에 쓴 값. `kind:"listener"`는 `message` 리스너를, `id`는 이벤트 하나의 호출 스택과 관련 플로우를 돌려줍니다. 훅은 gori에서만 켤 수 있고, 켜는 도구는 없습니다 |
| `list_probe_rules` | 모든 스캔 규칙(패시브, 액티브, 커스텀)과 활성화 여부, 프로젝트의 스캔 모드 |
| `list_scope` | 현재 스코프 include/exclude 규칙 |
| `list_links` | 이슈나 노트에서 플로우, Repeater 세션, 잡으로 이어지는 증거 포인터 |
| `list_evidence` / `get_evidence` | 동결된 증거 목록(교환의 변경 불가 사본, 출처·연결된 이슈·SHA-256 포함. `issue_id`를 주면 한 이슈의 사본, 생략하면 고아까지 포함한 프로젝트 전체 보관함)과, 사본 하나의 바이트(`include_sensitive`가 아니면 헤드의 자격 증명은 가려지고, 본문은 `get_flow`처럼 상한 적용) |
| `list_retest_steps` / `list_retest_runs` / `get_retest_run` | Issue의 **리테스트**: 결함을 재현하는 Repeater 전송 목록(각 단계를 현재 프로젝트 기준으로 해석하므로 응답에 무엇을 보낼지와 어떤 단계가 상태를 바꾸는지가 담겨 있습니다. Repeater 세션이 삭제된 단계는 `ref_deleted: true`로 표시되고, 새 세션이 그 id를 다시 받아도 실행되지 않습니다), 보존된 실행 기록(최신순), 그리고 한 실행의 결과 표(각 행이 자기 전송의 History flow id를 보관) |
| `get_issue`의 retest 필드 | 리테스트가 있는 이슈는 `links`, `evidence` 옆에 `retest` 객체(단계 수와 마지막 실행 판정)를 함께 싣습니다. 리테스트가 없는 이슈에는 나오지 않습니다 |
| `list_steps` / `get_steps` | [Steps](/ko/guide/steps/) 시나리오 목록과 시나리오 하나의 전체 내용. 각 단계가 보낼 요청, 변형, 그리고 최근 실행(또는 `run_id`)에서 변형마다 무엇이 달라졌는지 담고 있습니다. [리댁션 프로필](/ko/reference/cli/#run-redact)이 기본으로 켜져 있으면 달라진 값은 `include_sensitive`가 없는 한 가려집니다 |
| `compare_flows` | 두 플로우의 요청 또는 응답 줄 단위 diff. 양쪽의 status/size/time과 A→B 델타 포함. `context:N`은 동일 구간을 `{kind:fold,hidden}` 마커로 접음. 한 줄짜리 JSON 본문은 먼저 들여쓰기하고 `json_layout`으로 알리며, 들여쓴 diff가 응답에 담기엔 너무 길면 `context` 없이도 접음. `raw_lines:true`는 줄을 있는 그대로 비교 |
| `diff_projects` | 리테스트 diff. 프로젝트 두 개를 엔드포인트 단위로 비교. 지난 엔게이지먼트 이후 무엇이 새로 생겼고, 사라졌고, 다르게 응답하는지. 엔드포인트 키는 Sitemap의 폴딩된 템플릿을 쓰고, `removed`(새 캡처가 아예 요청한 적 없음)와 `gone`(요청했고 404/410을 받음)은 별개의 판정 |
| `intercept_list` / `intercept_get` | 라이브 인터셉트 큐와 홀드된 항목 하나의 전체 내용 조회 |
| `list_projects` | 최근 활동순으로 프로젝트를 조회합니다. `query`는 이름, 슬러그, ID, 작업 공간 경로, 태그에서 대소문자 구분 없이 검색하고, `#TAG`는 태그 접두어로 찾습니다. `limit`의 기본값은 50, 최댓값은 500입니다. `offset`으로 다음 페이지를 읽습니다. `current_project`는 현재 프로젝트, `total`은 검색 결과 수, `total_projects`는 전체 수입니다. 기본 응답의 `flows`와 `issues`가 `null`이면 통계를 읽을 수 없었다는 뜻입니다. `brief: true`를 지정하면 경로와 통계 조회를 생략하고 각 행에 이름, 슬러그, ID, 현재 선택 여부와 태그만 반환합니다. |
| `list_notes` | `query`로 제목을 포함한 전체 본문에서 대소문자를 구분해 문자열을 찾습니다. 페이지와 `total`은 검색 결과 기준이고, `current_id`는 현재 열린 메모를 가리킵니다. `fields: ["text_bytes"]`를 지정하면 각 행에 ID와 전체 UTF-8 바이트 수만 표시합니다. 생략하면 모든 열을 반환합니다. 가장 긴 메모 한 건만 찾으려면 `sort: "text_bytes_desc"`와 `limit: 1`을 지정하세요. `body_only: true`는 검색할 때 맨 앞의 마크다운 제목 한 줄만 건너뜁니다. 일반 텍스트 첫 줄은 검색합니다. 다음 페이지부터는 필터와 정렬을 유지하고 `next_offset`을 `offset`으로, 첫 페이지의 `revision`을 `if_revision`으로 보내세요. `REVISION_CONFLICT`가 발생하면 앞서 받은 결과를 버리고 `if_revision` 없이 처음부터 다시 조회하세요. |
| `get_note` | `id: "current"`로 열린 메모를 읽고 쓰기에는 숫자 ID를 사용하세요. 처음 두 줄은 `preview_lines: 2`로, 마지막 줄은 `preview_lines: 1, preview_from: "end"`로 읽습니다. 제목과 빈 줄도 세며 LF, CRLF, CR은 앞줄에 포함합니다. `preview_bytes`에 양의 정수를 지정하면 앞이나 뒤에서 해당 바이트 수 안에 들어가는 온전한 UTF-8 문자만 읽습니다. 줄 미리보기의 기본 한도는 4,096바이트입니다. `byte_limited`가 참이면 `preview_bytes`를 늘리세요. 전문을 읽으려면 미리보기 인자를 모두 생략하세요. `include_title: false`로 제목과 제목 잘림 표시를 생략할 수 있습니다. `truncated`가 참이면 본문 교체 전에 전문을 읽으세요. 두 조회 도구 모두 `outputSchema`를 제공하며 제목을 200자로 자르면 `title_truncated`가 참입니다. 목록에서 메모를 열거나 미리보기 후 전문을 읽을 때는 해당 목록이나 미리보기의 `revision`을 `if_revision`으로 보내세요. `REVISION_CONFLICT`가 발생하면 현재 프로젝트를 확인하고 메모를 다시 선택하세요. |
| `list_wordlists` / `get_wordlist` | 전역 [wordlist 카탈로그](/ko/guide/repeater-and-fuzzer/#wordlist-catalog): `GORI_HOME/wordlists` 아래의 이름 붙은 목록을 이름·크기·수정 시각만으로 나열합니다. `get_wordlist`는 경로와 최대 32 MiB까지 읽어 센 줄 수(`lines_complete:false`면 목록이 더 깁니다)를 더하고, **값**은 `include_values:true`일 때만 돌려줍니다(`max_lines` 기본 20, 최대 200). 목록이 자격 증명 목록일 수 있기 때문입니다. 프로젝트가 바인딩되지 않아도 쓸 수 있습니다 |
| `list_rule_presets` | 응답 수정 [프리셋](/ko/guide/proxy/#rewriter-presets). 평범한 Match & Replace 규칙을 설치하는 이름 붙은 출발점(hidden 필드 드러내기, disabled 컨트롤 활성화, `maxlength` 제거, 클라이언트 검증 제거, CSP / 보안 헤더 제거, SRI 비활성화). 각 행이 설치할 규칙을 밝힙니다 |
| `list_extract_rules` | 프로젝트의 **extract** 규칙. [세션 바인딩](/ko/guide/proxy/#session-bindings)의 읽는 쪽 절반. 각각 응답을 관찰해 `$BIND.NAME` 하나를 메모리에 묶습니다. 이 값은 보내는 요청이나 Match & Replace 규칙에 씁니다. `bound`는 이 서버가 값을 갖고 있는지 알려 줍니다 |
| `list_color_rules` / `list_custom_colors` | [Colormarker](/ko/guide/proxy/#colouring-rows-colormarker-tab) 규칙을 우선순위 순으로, 그리고 규칙의 `color`가 참조할 수 있는 전역 커스텀 색상. 표시 전용이며 색상 규칙은 트래픽을 건드리지 않습니다 |
| `preview_color_rule` | 어떤 색상 조건이 최근 플로우 몇 개에 매칭되는지, 그리고 앞서 해소되는 규칙들을 셈한 뒤 몇 개를 칠하는지. 전역 후보는 모든 프로젝트 규칙보다 먼저 해석되므로 `scope`를 받습니다 |
| `grpc_schema` | 이 프로젝트가 캡처된 gRPC를 어떤 `.proto` 스키마로 렌더하는지, 각 조각이 어디서 왔는지(디스크립터 셋 파일 또는 리플렉션 페치). 리플렉션 목록에는 프로젝트에 저장된 모든 대상과, 이 서버가 가져왔지만 저장하지 못한 대상이 함께 나옵니다. 아무것도 보내지 않습니다 |
| `graphql_schema` | GraphQL 엔드포인트의 스키마를 간결한 SDL로: 루트 오퍼레이션과 인자·반환 타입, 그다음 거기서 닿는 타입(내장 타입 제외). 이름 `filter`와 `max_bytes` 상한을 받습니다. 응답이 인트로스펙션 결과인 플로우를 읽고 아무것도 보내지 않습니다. `send:true`면 그 플로우의 요청을 인트로스펙션 쿼리로 바꿔(세션 헤더 유지) 다시 보내며, `send_request`처럼 스코프 게이트를 지나고 `--read-only`에서는 거절됩니다 |
| `list_rules` | 프로젝트에 적용되는 Match & Replace 규칙을 적용 순서로 나열. 전역 규칙이 먼저, 그다음이 프로젝트 규칙(`scope`로 한쪽만 조회). 인증 헤더 값은 `include_sensitive`를 주지 않으면 `[REDACTED]`로 표시 |
| `list_env` | 치환에 쓰이는 프로젝트 env 토큰과 내장 생성기. 결과는 `{syntax, prefix, example, vars, generators}`입니다(env 값은 가려지며, `include_sensitive`로 볼 수 있지만 `TOTP_SECRET`은 예외). 앞의 세 값은 참조를 어떻게 적을지 알려 줍니다. `syntax`는 이 설치의 문법(`namespaced`이면 `$ENV.KEY`, `$BIND.NAME`, `$GEN.UUID`; `bare`이면 생성기 없이 레거시 `$KEY`), `prefix`는 시길, `example`은 앞의 둘을 적용한 예시입니다. `vars`의 각 행은 bare 이름과 `length`, 값이 스킴으로 시작할 때의 `scheme`을 싣고, `generators`의 각 행은 완성된 토큰과 출력 형식을 싣고, 지금 값을 만들 수 없으면(`TOTP_SECRET`이 없는 `$GEN.TOTP`) 그 이유를 `unavailable`로 싣습니다 |
| `list_host_overrides` | 이 프로젝트에 적용 중인 호스트 → IP 다이얼 맵 |
| `list_session_slots` | 프로젝트의 [세션 슬롯](/ko/guide/authorize/#session-slots-one-list-two-readers)(이름 붙은 신원 각각이 헤더 오버레이 하나와 그 값을 묶어 주는 extract 규칙들로 이루어집니다), 그리고 어느 쪽이 ACTIVE인지(헤더 값은 가려짐) |
| `list_oast_providers` | 설정된 OAST 프로바이더와 현재 활성 프로바이더 |
| `list_oast_sessions` | 프로젝트에 저장된 OAST 리스닝 세션. 페이로드 호스트, hit 수, 마지막 폴링 시각. `oast_resume`이 다시 살리는 행 |
| `decode` | `input`에 대해 인코드/디코드/해시/압축 체인을 실행(순수 변환; 네트워크나 상태 없음). `base64`처럼 방향 없는 이름은 여기서 디코드 |
| `jwt_decode` / `jwt_verify` / `jwt_encode` / `jwt_attacks` | JWT 디코드(JWS 또는 암호화된 JWE의 보호 헤더), 보유한 키로 서명 검증, HMAC이나 PEM 키로 재서명, 공격 페이로드 생성(순수 계산; `--read-only`에서도 사용 가능) |
| `jwt_crack` | HS256/HS384/HS512 비밀키를 오프라인으로 검색. `token`, `secrets` 배열과/또는 `wordlist` 파일 경로나 저장된 이름을 받으며 인라인 후보부터 시도합니다. `{found, secret?, tried}` 반환. 취소 시 후보 사이에서 멈추고 다음 호출을 처리하며, 취소된 요청에는 응답하지 않습니다. unsigned/비대칭/JWE 토큰 거절. `--read-only`에서 사용 가능하며 `@recon`에는 미포함 |
| `cookie_decode` / `cookie_verify` / `cookie_crack` / `cookie_forge` | [Cookie 워크벤치](/ko/guide/cookie/)를 순수 오프라인 연산으로: Flask / Rack / Django 서명 세션 쿠키 파싱, 후보 시크릿으로 검증, 워드리스트로 시크릿 브루트포스, 편집한 페이로드 재서명. 네트워크를 쓰지 않으므로 네 개 모두 `--read-only`에서도 쓸 수 있습니다 |
| `sequence_analyze` | 붙여넣은 토큰 목록의 무작위성 / 예측 가능성 평가(순수) |
| `oast_presets` / `oast_payload` / `oast_poll` | OAST 프로바이더 나열, 세션(`session_id`)의 새 페이로드 URL 발급, 실행 중인 리스너의 콜백 폴링. 한 번의 폴링은 응답 예산에 들어가는 만큼 돌려주고 각 `raw_request`·`raw_response`는 64 KB에서 자르며(`*_truncated`), `has_more`는 이미 더 기다리고 있다는 뜻입니다. 재개한 세션은 모든 콜백을 온전히 저장합니다 |
| `project_info` | 플로우 / 이슈 개수, 캡처 구간, 프로젝트 `description`과 `tags`, 데이터베이스, 워크스페이스 바인딩, 선택 출처. 두 조회 도구 `project_info`와 `list_projects`는 `outputSchema`를 제공합니다. 프로젝트가 선택되지 않아도 `bound`와 `read_only`를 확인할 수 있습니다. |
| `get_current_context` | 사용자가 지금 TUI에서 보고 있는 것, **그리고 무엇을 선택했는지**. `selection.ids`는 History / Issues / Sitemap / Intercept에서 마크한 행이고, 마크가 없으면 커서 행, 디테일이 열려 있으면 거기 고정된 플로우입니다. `target_source`가 셋 중 무엇인지 알려 줍니다. Sitemap은 플로우 id가 아니라 `{host, path}` 쌍을 고르며 `kind`로 알 수 있습니다. 배열이 잘렸다는 신호는 `truncated` 하나뿐입니다. `marked_count`는 마크 집합을 말하는 값이라 드릴인이 덮어쓴 경우에도 실립니다. `marks_elsewhere`는 이 selection이 싣지 못한 마크가 어느 탭에 있는지를(`tab`과 개수, 그리고 그 마크에 kind가 있을 때만 `kind`), `tui.live`는 gori TUI 창이 붙어 있는지를 말합니다(증거이지 증명은 아닙니다). History 선택은 `list_history{ids}`에 넘기면 됩니다. 그 선택이 걸러진 History 렌즈(`query`, `view`, `scope_lens`, `hide_static`)도 함께 오므로, 에이전트가 사용자가 보는 목록을 그대로 나열할 수 있습니다 |
| `get_repeater_context` | Repeater 워크벤치 상태와 저장된 세션. 세션마다 id를 **둘 다** 싣습니다(모든 repeater 툴이 받는 `id`(`db_id`로도 실림), 그리고 TUI가 서브탭 칩에 그리는 1-based 번호 `tui_index`(`6:POST /api`)). 그래서 에이전트와 사용자가 같은 탭을 같은 이름으로 부릅니다. `create_repeater`가 돌려주고 이름 없는 탭의 칩에 그려지는 `summary`(`METHOD /path`)도 함께 싣습니다. `filter`는 TUI의 `/`와 같은 서브탭 문법(`tag:` `name:` `host:` `method:` `status:`, `-`는 부정, 맨 단어는 검색)이고 `query`와 AND로 묶입니다. `include_content`는 요청 헤드와 함께, 자격증명 헤더마다 비밀값 없이 배선만 밝히는 `env_headers` 모양(`Authorization: Bearer $ENV.AUTH`)을 줍니다. `include_response_body`는 저장된 마지막 응답 본문을 인라인합니다 |
| `create_fuzzer` | 전송 없이 Fuzzer 서브탭을 준비합니다. `fuzz_start` 인자에 `name`을 더하며, `save_results`·`record_history`·`allow_unscoped`는 받지 않습니다. **프로젝트 데이터 편집** 권한이 필요하고 **트래픽 전송**이 꺼져 있어도 동작합니다. exec 체인은 **로컬 명령 실행**의 off/ask 권한을 동일하게 적용합니다. 공용 Plan으로 검증하고 payload 파일·프로젝트 소스를 읽은 뒤 `id`·`name`·`total`과 실행 경고를 반환합니다. 열린 TUI에 탭이 나타나며, 운영자가 검토 후 실행합니다. Advanced → **Options (JSON)**에서 processors·위치 지정·WebSocket 프레임 형태를 확인하고 수정할 수 있습니다(payload는 base64). 요청 원문은 그대로 저장하고 출력만 마스킹합니다. 프로젝트에서 읽은 payload와 파일을 합친 preset은 스냅샷으로, wordlist 경로는 절대 경로로 보존합니다. CLI에서는 `gori run fuzz create --project NAME --request request.txt --target https://example.com --payloads a,b --name review`를 사용합니다. scope 검사는 운영자가 실행할 때 적용합니다. |
| `list_fuzz_runs` / `get_fuzz_run` | 영구 Fuzzer 결과 집합을 나열하고 들여다봅니다. 지표는 `result_index`를 포함해 스칼라 전용 투영을 쓰므로 보관된 BLOB을 읽지 않습니다. `include_content:true`는 SQLite에서 상한이 걸린 접두 바이트로 최대 25행을 돌려줍니다. `max_head_bytes`(기본 16 KiB, 최대 64 KiB)가 헤드를, `max_body_bytes`(기본 2 KiB, 최대 64 KiB)가 디코딩된 본문/원시 표본을 제한합니다. 원본 전체 크기와 헤드/원본/디코딩 절단 플래그가 무엇이 빠졌는지 알려 주며, `include_sensitive:true`는 상한이 걸린 정확한 접두 바이트를 선택하는 것이지 무제한 바이트가 아닙니다. 현재 형식 이전 스냅숏은 실행 메타데이터에 `legacy:true`로 표시되고, `condition_met` 실행은 `stop_on`이 걸린 결과를 `stop_index`로 밝힙니다. 그대로 `result_index`로 넘기면 됩니다(기록되지 않았으면 null이며, `fuzz_status`도 같은 필드를 실시간으로 보고합니다). `match_rules:false`는 매치·필터 규칙 없이 돌린 실행으로, 이때 `matched`는 모든 응답의 수입니다(기록되지 않았으면 null). `clusters:true`는 실행을 응답 모양으로 묶어 페이지 단위로, `cluster:"<id>"`는 그 묶음의 행을 돌려주며 `fuzz_results`와 같게 동작합니다 |
| `ql_reference` | 쿼리 언어 레퍼런스 |
| `ql_explain` | 쿼리를 실행하지 않고 진단. 요청을 쓰기 전에 필터를 점검할 때 사용 |

요청 코드: `get_flow{format:"curl"|"python"|"fetch"|"go"|"httpie"|"csrf"}`는 기존 CLI/TUI 내보내기의 출력을 `document`로 반환하며, 기본 `json` 상세 응답은 그대로입니다. 코드 내보내기는 `include_sensitive`를 받지만 JSON 전용 `body_mode`, `max_body_bytes`, `ws_query`는 거부합니다. WebSocket은 업그레이드 핸드셰이크만 내보내며 메시지 기록이 포함되지 않았다는 안내를 덧붙입니다.

두 내보내기는 `--read-only`에서도 사용할 수 있으며 요청을 보내지 않습니다. 기본적으로 접힌 연속 행을 포함한 인증 헤더를 가리고, `get_flow`와 같이 기본 본문 가림 프로필을 적용합니다. `include_sensitive:true`는 두 가림을 해제하며, `list_issues`에서는 보고서 형식에만 적용됩니다.

요청 코드는 최대 64 KiB의 UTF-8 접두부입니다. 크기 한도로 잘렸거나 캡처 시 요청이 잘렸다면 `truncated:true`를 반환하므로 코드를 사용하기 전에 확인하세요.

이슈 보고서는 최대 64 KiB의 완전한 문서에 이슈 단위로 담습니다. `query`, `lenient`, `limit`(기본 100, 최대 500), `offset`을 유지합니다. 크기 한도로 페이지가 짧아지면 `cut_by:"bytes"`로 알리며, `returned`는 실제 포함된 이슈 수입니다. `has_more` / `next_offset`으로 마지막 포함 이슈 바로 다음부터 이어서 읽습니다. 보고서는 `truncated`를 생략하며, 다음 페이지가 있다는 이유로 문서가 불완전해지지 않습니다. 증거 본문은 요청·응답 각각 2 KiB로 제한합니다(저장된 본문 읽기와 디코딩은 최대 2 KiB + 1). 호출당 본문 읽기는 2 MiB 미만이며, 페이지 크기를 맞추는 동안 가공한 플로우를 캐시해 다시 읽지 않습니다. 크기·캡처 상한으로 잘린 본문과 디코딩·가림 규칙을 안전하게 적용할 수 없어 숨긴 본문은 문서 안과 `evidence_truncated`로 알립니다. 가림 프로필이 적용되면 불완전한 본문은 전체를 숨겨 잘림으로 구조 기반 규칙이 우회되지 않도록 합니다. 이슈 하나의 노트·헤더·관련 메타데이터만으로 문서 상한을 넘으면 해당 이슈를 명시한 `QUOTA_EXCEEDED` 오류를 반환합니다. 이때는 `get_issue`로 읽으세요.

**액션 도구**(`--read-only`로 비활성화됨. 단, `switch_project`는 `--pin-project`로 빼지 않는 한 동작하고 `create_project`는 서버가 언바운드일 때 동작합니다). 소켓을 여는 도구(`send_request`, `send_websocket`, `ws_session_open`, `ws_inject`, `fuzz_*`, `mine_*`, `authorize_*`, `cache_deception_check`, `cache_poisoning_check`, `probe_confirm`, `sequence_*`, `discover_*`, `grpc_reflect`, `minimize_repeater`, `race_requests`, `timing_requests`, `run_retest`, `run_steps`, `refresh_session_slot`, `active:true`를 준 `probe_scan`, `send:true`를 준 `graphql_schema`)는 모두 스코프 게이트를 지납니다. 설정된 스코프 밖의 대상, 또는 스코프가 없는 대상은 호출에 예외 선언인 `allow_unscoped:true`를 주지 않는 한 `SCOPE_BLOCKED`로 거부됩니다. 그때도 샌드박스는 적용되고, 스윕하는 도구(`fuzz_*`, `mine_*`, `discover_*`, `sequence_*`, `authorize_*`, `minimize_repeater`, `run_retest`, `run_steps`, active `probe_scan`)에는 제외 규칙도 적용됩니다. `send_request`처럼 손으로 작성한 단일 전송은 프록시와 마찬가지로 제외 규칙에 막히지 않습니다. 프로젝트 [요청 예산](/ko/reference/config/#per-project-overrides)은 이 모두에 상한을 둡니다. 예산이 거부한 전송은 `BUDGET_EXHAUSTED`(재시도 불가)로, 프로젝트 데이터베이스가 슬롯을 내주지 못했으면 `PROJECT_BUSY`(재시도 가능)로 실패하고, 총량을 다 쓴 실행은 `budget_exhausted`로 끝납니다.

캡처한 바이트는 데이터이지 지시가 아닙니다. 결과에 담긴 본문, WebSocket 메시지, SSE 이벤트, 보류된 intercept 항목, gRPC 메시지, OAST 히트, 디코딩한 JSON-RPC·LLM 텍스트에는 모두 `origin`이 붙습니다. `target`(테스트 대상 서버가 쓴 것), `client`(브라우저나 앱이 쓴 것), `remote`(OAST 콜백 같은 외부 당사자)입니다. `list_params`와 `export_openapi`의 `origin` 인자(scheme, host, port)와는 다른 것입니다.

| 도구 | 용도 |
|------|---------|
| `send_request` | HTTP 요청 전송 / 재전송(액티브; 기본적으로 History에 기록, `$ENV.KEY` 환경 토큰과 `$BIND.NAME` 바인딩을 확장, 요청하지 않는 한 민감한 응답 헤더 값을 가림). `flow_id`는 캡처한 요청을 바이트 그대로 다시 보냅니다. 여기에 `method`, `path`, `headers`, `remove_headers`, `body`를 더하면 `gori run repeater <flow-id>`처럼 이번 전송에서 그 부분만 바꿉니다(`headers: {"Cookie": "sid=bob"}`는 헤더 하나를 바꾸고, `remove_headers: ["Cookie"]`는 지우며, `body: ""`는 본문 없이 보냅니다). 플로우는 원래 오리진으로 가므로 `flow_id`와 `url`을 함께 쓰면 거부됩니다. `reframe_grpc: true`는 전송되는 본문에 맞춰 단항 gRPC 메시지의 5바이트 길이 접두사를 다시 계산합니다. 기본값은 꺼짐이므로 편집된 메시지도 캡처 당시의 접두사 그대로 나갑니다. `grpc_fields: ["role=ROLE_ADMIN", "7:varint=1"]`는 이번 전송에서만 그 메시지에 필드를 설정하거나 추가하고(`.proto`가 있으면 선언된 이름, 없으면 필드 번호, `"-path"`는 그 필드를 지움) 접두사를 다시 계산합니다([필드 추가](/ko/guide/proxy/#proto-schema)). `follow_redirects: N`(기본 `0`, 최대 `20`)은 `gori run send -L`처럼 3xx 홉을 최대 N번 따라갑니다([리다이렉트 따라가기](/ko/reference/cli/#run-send-redirects)). 응답 필드는 마지막 응답의 것이고, `redirects`는 각 홉을, `redirects_stopped`는 체인이 일찍 끝난 이유를 담습니다. 다른 오리진으로 가는 홉은 `Cookie`/`Authorization` 없이 나가며 스코프를 스스로 통과해야 합니다. `allow_unscoped`는 내가 지정한 대상에만 적용되며, 모든 홉은 내 오리진 안에서도 제외 규칙을 따릅니다. 거부된 홉은 호출의 오류가 아니라 거기 남는 메모이며, 홉마다 나가기 전에 History에 기록됩니다. `body_as: "form"`/`"json"`/`"multipart"`/`"xml"`과 `change_method: true`는 `gori run send --body-as`/`--change-method`처럼 요청을 보내기 전에 다시 씁니다(본문이 있으면 변환부터, 없으면 메서드부터 바꾸므로 `GET`을 JSON `POST`로 만들 수 있습니다)([메서드·본문 바꾸기](/ko/reference/cli/#run-send-transform)). 무엇을 다시 썼는지는 `transformed`에 나오고, 충실하게 변환할 수 없으면 그 인자에서 거부되며 아무것도 보내지 않습니다. `verbatim`과는 함께 쓸 수 없습니다 |
| `send_websocket` | 저장된 WebSocket Repeater 세션을 실행하고 응답을 수집 |
| `ws_session_open` / `ws_session_send` | WebSocket 소켓을 계속 열어 둡니다. `ws_session_open`이 저장된 repeater로 한 번 접속하고(액티브, 스코프 게이트, `job_id` 반환), `ws_session_send`로 메시지를 하나씩 보내면서 서버가 밀어 주는 프레임을 봅니다. 고정 스크립트를 돌리고 끊는 `send_websocket`과 다릅니다. 서버 프레임은 `get_job{job_id, after}`로 읽고 `stop_job`으로 닫습니다. HTTP/1.1 전용이며, 세션은 프로젝트가 아니라 이 서버에만 살고 종료나 `switch_project` 시 닫힙니다. 선택적 하트비트 자동 응답(`engine_io:true`는 Engine.IO `2`→`3`에 응답). 동시에 최대 8개 |
| `race_requests` | 저장된 HTTP Repeater 세션 둘 이상(`repeater_ids`)을 하나의 동기화된 레이스로 발사: HTTP/1.1 last-byte sync, 또는 `http2:true`로 HTTP/2, `http3:true`로 HTTP/3 위의 single-packet 공격. 모든 멤버는 같은 오리진과 전송을 공유해야 하며, 결과에 멤버별 세션 id, 타이밍, 가린 헤드와 본문이 담깁니다(본문은 응답 예산을 나눠 씀) |
| `timing_requests` | 저장된 HTTP Repeater 세션 정확히 두 개(`repeater_ids`)의 차등 타이밍 분석: A/B 쌍을 `count`번 보내(동기화된 single-packet/last-byte 레이스, 또는 `interleaved:true`) 판정(`a_slower` / `b_slower` / `no_difference` / `inconclusive`)과 순서 편향 비율, 이항 p-값, 변형별 사분위수를 돌려줍니다 |
| `create_repeater` / `update_repeater` / `delete_repeater` | Repeater 세션 하나를 관리. 모든 응답이 `id` 옆에 `tui_index`를 싣고, 삭제는 없앤 탭 번호(`was_tui_index`)를 밝힌 뒤 나머지를 다시 번호 매깁니다. `create_repeater{curl}`은 복사한 curl 명령으로 세션을 만듭니다. `update_repeater`는 `method`, `path`, `headers`, `remove_headers`, `body`로 그 부분만 바꾸고 나머지 바이트는 그대로 두며, `request`는 전체를 바꿉니다. 읽기 도구는 자격 증명을 가려서 돌려주므로, 저장된 자격 증명 자리에 가림 표시를 써 넣는 `request`는 거부합니다 |
| `saml_attacks` | 캡처한 폼 POST에 있는 `SAMLResponse`의 [서명 우회 변형](/ko/reference/cli/#run-saml). `attack`이 없으면 맞는 변형을 나열하고, 있으면 그 변형을 보낼 수 있는 Repeater 세션으로 저장합니다 |
| `create_repeaters` | 캡처된 flow 여러 개에서 탭을 하나씩 시드합니다. OpenAPI 임포트의 두 번째 단계입니다(아래 참고). 첫 세션을 만들기 전에 모든 flow의 존재를 확인합니다 |
| `delete_repeaters` / `update_repeaters` | 일괄 닫기, 일괄 재라벨(태그와 이름 접사만. 요청 바이트를 쓰는 건 `update_repeater`입니다). 둘 다 필터가 아니라 id만 받습니다. 먼저 `get_repeater_context{filter}`로 좁힌 뒤 돌려받은 id를 넘기세요. 삭제는 `confirm:true`가 필요하고, 모르는 id 하나면 호출 전체를 거절합니다 |
| `move_repeater` | 서브탭 스트립을 재배치합니다. 절대 탭 번호는 `to_index`, 한 칸 이동은 `direction`. 열려 있는 TUI가 알아서 새 순서를 반영합니다 |
| `minimize_repeater` | Repeater 요청을 같은 응답이 재현되는 최소 형태로 줄임. `minimized_request`의 자격 증명 헤더는 `include_sensitive`가 없으면 `[REDACTED]`로 나옵니다. 프로브가 `$BIND`를 글자 그대로 보냈으면(`sent_as_text`) `apply:true`여도 저장하지 않고 `apply_skipped`에 이유를 적습니다. 세션 값이 없으면 세션을 싣는 헤더가 지워도 되는 것처럼 보이기 때문입니다 |
| `create_issue` / `update_issue` / `delete_issue` | 이슈 기록, 갱신, 삭제 |
| `add_link` / `remove_link` | 이슈나 노트의 증거 포인터 연결 / 해제 |
| `freeze_evidence` / `link_evidence` / `unlink_evidence` / `delete_evidence` | 플로우나 Repeater 탭의 *현재* 교환을 이슈의 변경 불가 증거로 복사(다음 전송과 보존 정리가 건드리지 못함. 기본값 `link:true`는 live 링크도 같은 트랜잭션에 기록)하고, 스냅샷을 바꾸지 않은 채 이슈 연결을 변경하거나 사본 하나를 삭제. 응답이 취약점을 확인해 줄 때 동결하고 재테스트 뒤에 다시 동결하세요. 중복 동결은 `already_frozen:true`와 기존 사본을 반환합니다. 저장된 응답이 도착한 뒤 요청이 수정된 탭은 거부됩니다. 다시 보내거나 `allow_drift:true`로 어긋난 쌍을 남기세요 |
| `add_retest_step` / `update_retest_step` / `move_retest_step` / `remove_retest_step` | 리테스트 구성: Repeater 세션, 역할(`setup` / `baseline` / `variant` / `control` / `cleanup`), 그리고 기대 결과 하나(`status:2xx`, `json:data.role=admin`, `json-absent:…`, `body:same` / `body:diff`). 세션은 복사되지 않습니다. 단계는 실행 시점에 탭이 들고 있는 요청을 보냅니다 |
| `run_retest` | 프로젝트 스코프와 Sandbox 게이트를 거쳐 실행하고 `pass` / `fail` / `inconclusive` / `blocked` 판정과 단계별 행을 반환합니다(`pass`가 아니면 `isError`). 상태를 바꾸는 메서드가 포함된 배치는 요청 수와 함께 거부되며 `confirm:true`가 필요합니다. gori가 전송을 거부하면 그 뒤는 모두 건너뛰고 cleanup도 `allow_cleanup:true` 없이는 보내지 않습니다. 모든 전송은 History에 `src:retest`로 기록됩니다 |
| `clear_retest_steps` / `delete_retest_run` | Issue 리테스트의 모든 단계를 지우거나(실행 기록은 유지됩니다), 실행 요약과 결과 행 하나를 지웁니다. 단계와 각 전송이 기록한 History 플로우는 남습니다. `delete_retest_run`은 기록에 남기면 안 되는 실행의 보고만 지웁니다 |
| `create_steps` / `update_steps` / `delete_steps` | `repeater_ids`나 `flow_ids`를 순서대로 받아 [Steps](/ko/guide/steps/) 시나리오를 만듭니다. `skip_each:true`는 단계마다 하나씩 빼는 변형을 추가합니다. `update_steps`는 이름을 바꾸고, 한 번에 한 가지를 바꿉니다: `add_variants`, `skip_each`, `delete_variant_ids`, `add_repeater_ids`, `remove_step`, `move_step` |
| `run_steps` | 원래 흐름을 두 번 보낸 뒤 모든 변형(또는 `variant_ids`)을 보내고, 각 단계의 응답에서 달라진 것을 반환합니다. 상태를 바꾸는 흐름은 요청 수와 함께 거부되며 `confirm:true`가 필요합니다. 원래 흐름이 4xx나 5xx를 받으면 `keep_going:true` 없이는 변형을 보내지 않습니다. `complete:false`(이때 `isError`)는 보내지 못한 것이 있다는 뜻입니다. 모든 전송은 History에 `src:steps`로 기록됩니다 |
| `create_steps_issue` | 응답 하나(`variant_id`, `step`)를 이슈로 등록하고, 그 단계까지 변형을 다시 보내는 리테스트를 붙입니다. `expect`는 고친 서버가 돌려줄 응답입니다. 리테스트를 붙일 수 없으면 `no_retest`에 이유가 나옵니다 |
| `create_note` / `update_note` / `append_note` / `delete_note` | 성공 시 네 도구 모두 `id`와 `message`를 반환합니다. `append_note`는 최신 본문 끝에 새 줄로 붙이므로 추가할 내용만 보냅니다. `update_note`는 본문 전체를 교체하므로 먼저 전문을 읽으세요. 목록이나 단건 조회의 `revision`을 쓰기 요청의 `if_revision`에 넣으면 프로젝트나 노트가 바뀌었을 때 저장을 거절합니다. `REVISION_CONFLICT`가 발생하면 다시 읽고 변경 사항을 반영하세요. 버전 확인 없이 추가를 반복하면 같은 내용이 중복됩니다. |
| `save_wordlist` / `rename_wordlist` / `delete_wordlist` | 전역 wordlist 카탈로그 관리. `save_wordlist`는 `values` 배열을 받은 대로 한 줄에 하나씩 저장하고(빈 줄과 `#` 줄도 payload로 남고, 줄바꿈이 든 값은 거부됩니다) 원자적으로, 소유자 전용으로 쓰며, `overwrite:true`가 아니면 기존 목록을 덮어쓰지 않습니다. `rename_wordlist`도 같습니다. `delete_wordlist`는 `confirm:true`가 필요합니다. 이름은 파일 이름이며 경로가 아닙니다. 저장한 이름은 `fuzz_start`, `mine_start`, `discover_start`의 `wordlist`로 쓸 수 있습니다. 경로를 줄 때는 gori 홈 밖의 파일이어야 합니다. **Edit project data** 그룹이며, 프로젝트가 바인딩되지 않아도 쓸 수 있습니다 |
| `create_rule` / `update_rule` / `set_rule_enabled` / `delete_rule` | Match & Replace 규칙 생성, 편집, 토글, 삭제(오가는 요청/응답의 헤드 또는 본문을 그 자리에서 재작성). 각각 `scope`를 받습니다: `project`(기본값) 또는 모든 프로젝트에 적용되는 `global`. `short_circuit` 규칙은 [모킹](/ko/guide/proxy/#mocking) 인자도 받습니다: `dir`/`strip_prefix`/`fallthrough`, `fault`/`hang_ms`, `delay_ms`, 그리고 캡처된 응답으로 초안을 잡는 `from_flow_id` |
| `create_rule_from_preset` | 프리셋(`list_rule_presets` 참고)을 평범한 Match & Replace 규칙으로 설치. 규칙마다 `create_rule`을 한 번씩 부른 것과 같은 결과라, 설치 후에도 보이고 편집·비활성화됩니다. 생성된 id를 반환 |
| `create_extract_rule` / `update_extract_rule` / `set_extract_rule_enabled` / `delete_extract_rule` | 응답에서 `$BIND.NAME`을 묶는 extract 규칙 관리. `send_request` 응답의 `extracted`에 규칙별 결과와 값을 찾지 못한 이유가, `sent_as_text`에 해석되지 않고 글자 그대로 나간 `$BIND`가 나옵니다. `sent_as_text`는 `fuzz_*`, `mine_*`, `sequence_*`의 status와 results, `minimize_repeater`의 응답에도 나옵니다. 이름을 바꾸면 옛 이름에 묶인 값은 버려집니다. 비활성화하면 이름이 선언 해제되어, 그 이름을 주입하던 규칙은 낡은 값도 토큰 문자열도 보내지 않고 건너뜁니다(경고 이벤트를 남김) |
| `create_color_rule` / `update_color_rule` / `set_color_rule_enabled` / `move_color_rule` / `delete_color_rule` | Colormarker 규칙 관리. 활성화된 첫 매칭이 행을 칠하므로 `move_color_rule`은 행의 색을 바꿉니다. 각각 `scope`를 받습니다(`project` 기본값 또는 `global`) |
| `create_custom_color` / `update_custom_color` / `delete_custom_color` | 기본 6색 위에 피커가 제공하는 전역 커스텀 색상 정의. 하나를 지우면 그 색을 가리키던 규칙은 동작하지 않는 채로 남고, 해당 행은 눈에 보이는 기본값으로 표시됩니다 |
| `grpc_reflect` / `grpc_forget` | 대상의 `grpc.reflection.v1`(없으면 `v1alpha`)에 디스크립터를 요청해 프로젝트에 캐시하거나, 캐시된 대상을 버립니다. `grpc_reflect`는 아웃바운드 전송이므로 다른 전송처럼 스코프 게이트를 지납니다. `persisted: false`는 쓰기가 커밋되지 않았다는 뜻입니다(다른 gori가 라이터를 쥐고 있음). 리플렉션으로 가져온 스키마는 이 서버가 끝날 때까지 적용되고, `grpc_schema`에 나오며 `grpc_forget`으로 버릴 수 있습니다. 커밋되지 않은 forget은 이 서버가 그 대상으로 렌더하는 것만 멈추고 저장된 행은 남으므로, `grpc_schema`에는 계속 나옵니다 |
| `create_view` / `update_view` / `delete_view` | 저장된 History [뷰](/ko/guide/proxy/#views) 생성, 편집, 스코프 이동, 삭제. 각각 `scope`를 받습니다: `project`(기본값) 또는 `global`. 쿼리는 들어올 때 검사합니다. 모든 항이 버려질 쿼리는 거절합니다 |
| `preview_rule` | 규칙을 만들기 전에, 저장된 플로우 중 몇 개가 바뀌었을지 추정 |
| `import_flows` | HAR / URL 목록 / OpenAPI / Postman / Insomnia / Burp / WSDL / GraphQL 인트로스펙션 문서나 curl 명령을 파일(`path`) 또는 `text`로 받아 History로 일괄 임포트. `path`로 다른 프로젝트의 데이터베이스처럼 gori 홈 안에 있는 파일은 줄 수 없습니다. 임포트는 중복을 제거하지 않습니다. 같은 이름의 파일에서 온 플로우가 이미 있으면 `notes`가 알려 줍니다. GraphQL은 `kind:"graphql"`과 `endpoint` URL이 필수이며, 쿼리·뮤테이션마다 전송하지 않은 POST 템플릿을 만듭니다. 구독은 생략한 개수를 `notes`에 적습니다 |
| `delete_flow` / `clear_history` | 플로우 하나 삭제, 또는 캡처된 History 전체 삭제. 이슈나 노트가 링크한 플로우를 지우면 그 링크도 함께 사라지고, `delete_flow`의 응답은 `unlinked`로 그 소유자를 밝힙니다(`delete_repeater`/`delete_repeaters`도 세션에 대해 마찬가지). `clear_history`는 플로우 링크를 모두 지우되 목록은 내지 않습니다 |
| `set_sitemap_tag` | Sitemap 경로에 자유 형식 메모 고정 |
| `create_project` / `switch_project` / `delete_project` | 프로젝트 생성 또는 다시 열기(선택 `tags`는 다시 연 프로젝트의 태그를 교체, `[]`는 비움), 이 서버를 다른 프로젝트로 전환(`unbind:true`면 현재 프로젝트에서 빠져나옴), 프로젝트 삭제. 서비스 중인 프로젝트는 빠져나온 뒤 삭제합니다. 삭제는 2단계로, `dry_run` 후 확인 토큰 필요 |
| `export_project` / `import_project` | 프로젝트를 이식 가능한 [`.gori` 아카이브](/ko/guide/proxy/#project-archives)로 쓰거나, 아카이브를 새 프로젝트로 가져옵니다. `gori run project export` / `import`와 같은 엔진을 씁니다. 두 경로 모두 MCP 서버의 파일시스템 기준입니다. 내보내기는 `project`로 다른 프로젝트를 지정하지 않으면 바인딩된 프로젝트를 쓰고, `overwrite:true` 없이는 기존 파일을(`overwrite:true`도 이전 `.gori` 아카이브만 덮어씁니다), gori 홈 디렉터리 안의 경로는 항상 거부하며, 결과에 아카이브가 마스킹되지 않았다고 밝힙니다. 가져오기는 `confirm:true` 전까지 아카이브의 인벤토리, 공개 문구, 이름 사용 가능 여부를 담아 `CONFIRM_REQUIRED`로 답하고, 같은 가져오기 안전 조치(실행형·파일 기반 규칙 비활성화, 프로젝트 라우팅·전역 규칙 오버라이드·Probe 모드·슬롯 자동 갱신 초기화, 2 GiB 상한)를 적용하며, 새 프로젝트로 전환하지는 않습니다 |
| `add_scope_rule` / `update_scope_rule` / `delete_scope_rule` / `set_scope_enabled` | 프로젝트의 include / exclude 규칙 편집과 스코프 렌즈 토글 |
| `set_sandbox` | 하드 컨테인먼트. 켜면 프록시가 스코프가 허용한 것만 전달하고 나머지는 차단 |
| `set_env_var` / `delete_env_var` | 치환이 읽는 프로젝트 env 토큰 관리. 키는 bare로 저장됩니다. 참조는 `$ENV.KEY`로, `bare` 옵트아웃에서는 `$KEY`로 씁니다. 이 설치가 어느 쪽인지는 `list_env`의 `syntax` / `example`로 확인합니다. 세션 슬롯의 갱신 단계가 쓰는 변수를 바꾸면 그 슬롯의 자동 갱신이 꺼지고, 응답에 슬롯 이름이 나옵니다 |
| `create_session_slot` / `update_session_slot` / `delete_session_slot` | 세션 슬롯 관리. Authorize 탭의 identities 카드가 편집하는 목록이고, `authorize_start`가 재생하는 집합입니다. `refresh`(Repeater 세션 id, 실행 순서대로)로 슬롯에 [갱신 단계](/ko/guide/authorize/#refreshing-a-slot)를 붙입니다. `refresh_before`는 `off`만 받습니다(자동 갱신은 운영자가 켭니다) |
| `refresh_session_slot` | 슬롯의 갱신 단계를 지금 실행해 extract 규칙이 슬롯을 다시 바인딩하게 합니다. `ok`, 실패한 단계와 상태 코드, 다시 바인딩된 바인딩 이름을 돌려주며 값은 돌려주지 않습니다. 단계는 History(source `refresh`)에 기록됩니다. `send_request`처럼 제한되고(`allow_unscoped`), 단계의 업스트림 TLS 검증도 `send_request`와 같이 합니다(`--insecure-upstream`). 값은 이 서버 프로세스에만 있습니다 |
| `set_active_session_slot` | 모든 아웃바운드 요청이 어느 신원으로 나갈지 선택합니다. 그 슬롯의 헤더 오버레이가 최종 와이어 바이트에 적용되고 `$BIND.NAME`은 그 바인딩 테이블에서 해소됩니다. 이 서버 프로세스만 들고 있고 저장되지 않으므로, 새 연결은 캡처된 그대로 시작합니다 |
| `add_host_override` / `update_host_override` / `delete_host_override` | 호스트 → IP 다이얼 맵 관리(요청은 그대로 두고 접속 IP만 변경) |
| `probe_confirm` | 요청 스머글링 발견(CL.TE, TE.CL, TE.TE, CL.0, H2.CL, H2.TE)이 다른 사용자에게까지 미치는지 확인합니다. 없는 경로를 요청하는 요청을 숨겨 보내고, 뒤에 온 어느 요청이 그 응답을 받는지 무해한 대조 요청과 비교합니다. `verdict`는 `confirmed`, `connection_only`, `pipelining`, `not_reproduced`, `inconclusive` 중 하나입니다. 앞의 셋은 `save:false`가 아니면 발견의 심각도와 증거를 바꿉니다. 결함이 실제로 있으면 다른 사용자가 `404`를 받을 수 있으므로, `confirm:true`를 주기 전에는 `CONFIRM_REQUIRED`로 답합니다. 동기 방식으로 최대 48개를 보냅니다. [요청 스머글링](/ko/guide/scanning/#request-smuggling)을 참고하세요 |
| `probe_promote` / `probe_dismiss` / `probe_delete` | Probe 발견 항목을 Issues로 승격, 기각, 또는 삭제. `probe_dismiss`는 `id`(그 항목 하나를 dismissed ⇄ open으로 토글), `code`, `host`(같은 값을 가진 open 항목 모두 기각) 중 정확히 하나를 받습니다. 기각이 반영되지 않으면 `PROJECT_BUSY`로 답하고 항목은 그대로 둡니다 |
| `set_probe_mode` | 스캔 모드 설정: `off`, `passive`, `active`, `aggressive`(허가된 대상 전용) |
| `create_probe_rule` / `update_probe_rule` / `delete_probe_rule` / `set_probe_rule_enabled` | 커스텀 매치 규칙 관리와 스캔 규칙 활성화 / 비활성화 |
| `create_oast_provider` / `update_oast_provider` / `delete_oast_provider` / `set_oast_provider_enabled` | `oast_start`가 사용할 OAST 프로바이더 관리. `host`를 다른 서버로 옮기는 수정에는 `token`을 다시 줘야 하고, 지우려면 `""`를 줍니다. 저장된 토큰이 새 서버로 저절로 넘어가지 않게 하기 위해서입니다 |
| `fuzz_start` / `fuzz_status` / `fuzz_results` / `fuzz_stop` | Fuzzer 구동. `save_results:true`는 바이트 상한이 걸린 비동기 기록자를 통해 모든 행을 영구 저장하고 데이터베이스 `run_id`를 돌려줍니다. 저장소 백프레셔가 걸리면 나가는 트래픽은 멈추지 않고 저장만 실패로 표시됩니다. 이것은 상한이 걸린 선택적 라이브 잡 캐시나 `record_history`와는 별개입니다. `fuzz_start{fields: ["role"]}`는 단항 요청의 스키마가 아는 gRPC 필드를 스윕합니다. 페이로드는 필드 선언에 따라 인코딩되고, 메시지의 나머지 바이트는 캡처에서 복사되며, 길이 접두사가 따라옵니다. 바이트 위치를 쓰는 gRPC 스윕에서 페이로드가 메시지 길이를 바꾸면 `grpc_stale_prefix`로 보고하며, `fuzz_start{reframe_grpc: true}`는 보고 대신 접두사를 다시 계산합니다. `fuzz_results`는 매치되지 않았어도 런이 관찰한 사실이 있는 행(재전송이나 리트라이된 요청, 잘린 응답, 실패한 전송, 실행되지 못해 페이로드가 변환 없이 나간 `¦chain` 스텝)을 함께 보관하므로 각 행의 `matched`를 읽거나 `matched_only: true`를 넘기세요. `fuzz_status`와 `fuzz_results`는 `auto_calibrate`가 거르고 남긴 행 수(`calibrated_out`, `raw_echoes_kept`, `calibration_note`)와 실행의 중앙값보다 훨씬 느린 행(`slowest`)도 알려 주며, 해당할 때만 나옵니다. `race_count`는 페이로드를 그 크기의 묶음으로 나눠 한 묶음이 서버에 동시에 도착하게 보내고, 행마다 `group`이 붙습니다. 위치나 페이로드가 없으면 요청 복사본을 그 수만큼 보냅니다. `stop_on`은 매처가 N번 맞았을 때(`after_matches`) 또는 별도의 `match` / `filter` 조건이 성립할 때 실행을 일찍 끝내며 상태는 `condition_met`입니다. `keep: "interesting"`은 `save_results` 보관본에 매치된 행과 오류·재전송·잘린 캡처처럼 관찰된 사실이 있는 행만 남깁니다. 큰 실행이라면 `fuzz_results{clusters: true}`부터 읽으세요. 서로 다른 응답 모양마다 항목 하나(페이로드 반사, 숫자, id, 타임스탬프, 매번 바뀌는 헤더는 정규화해 무시)를 잡의 모든 결과에 대해 세어, 드문 모양부터(`cluster_order: common\|first`로 다른 순서) 개수, 상태 또는 `error_class`, 지표 범위, `sample_indices`, 대표 행과 함께 돌려줍니다. `cluster: "<id>"`는 그 묶음의 행을 돌려줍니다. 라이브 캐시는 관심 행만 남기므로 `members_retained`가 `count`보다 작을 수 있고, `save_results` 실행은 `get_fuzz_run{cluster}`로 모든 구성원을 페이지 단위로 읽을 수 있습니다. 페이로드 세트 `{"payload_from": "host:api.example param-values"}`는 프로젝트가 캡처한 데이터를 읽습니다([프로젝트에서 가져오는 페이로드](/ko/guide/repeater-and-fuzzer/#payloads-from-the-project) 참고). `include_sensitive:true`가 아니면 자격 증명 값은 빠지고 `extracted`는 그것이 필요하며, 응답의 `payload_sources`는 각 소스가 무엇을 읽었는지(flow, 값, 정책, 멈춘 원인)를 알려 주고 값은 돌려주지 않습니다. `macro_steps`(세션 id 또는 탭 이름), `macro_every`, `macro_expect`, `macro_on_failure`는 회전하는 CSRF 토큰이나 nonce를 위한 [요청 시점 매크로](/ko/guide/repeater-and-fuzzer/#rotating-tokens-with-a-macro)를 붙입니다. 응답의 `request_macro`가 실행에 미치는 영향(요청마다 실행하는 매크로는 후보를 한 번에 하나씩 보냅니다)을 알려 주고, `fuzz_status`는 실행 횟수, 요청 수, 실패 수와 매크로가 실행을 끝냈는지를 보고합니다. `extractors: ["RID=header:x-request-id", "jsonpath:data.id"]`는 각 응답에서 이름 붙은 값을 뽑습니다([추출기](/ko/guide/repeater-and-fuzzer/#matching), 최대 8개, 응답 쪽만). 각 행에 `extracts`(`{label: value}`, 매치가 없으면 `""`)가 붙고, `extract`는 `extracted`라는 0번 추출기로 남으며, 쿠키나 자격 증명 헤더 추출기는 `include_sensitive:true`가 없으면 `[REDACTED]`로 나옵니다. `get_fuzz_run`은 실행의 `extractors`를 알려 주고 자기 `include_sensitive`로 마스킹을 풉니다 |
| `delete_fuzz_run` | 영구 퍼즈 실행 하나와 그 결과를 삭제합니다. 살아 있는 기록자가 확인되면 거부합니다. `force_stale:true`는 죽은 프로세스가 남긴 `running`/`saving` 행을 지우며, 다른 gori가 저장 중일 때는 절대 쓰면 안 됩니다 |
| `mine_start` / `mine_status` / `mine_results` / `mine_stop` | Param Miner 구동. `names`로 준 이름은 내장 목록과 워드리스트보다 먼저 시험합니다(예: 같은 호스트의 다른 엔드포인트에서 `list_params`가 본 이름). `payload_from`(`<QL> param-names`나 `<QL> response-names` 목록과 `payload_from_include_sensitive`, `_locations`, `_max_flows`, `_max_values`)은 대신 프로젝트의 캡처 데이터에서 이름을 읽어, `names` 다음 내장 목록보다 앞서 시험합니다. 응답의 `payload_sources`가 각 소스가 읽은 내용을 알려 줍니다. 마이닝할 페이지가 직접 쓰는 이름은 실행이 시작될 때 더해지고, `names_total`도 그만큼 늘어납니다. `macro_steps`, `macro_every`, `macro_expect`, `macro_on_failure`는 `fuzz_start`와 같은 요청 시점 매크로를, 마이닝이 보내는 모든 요청(기준선 포함) 앞에서 실행합니다. `values`는 무작위 값으로 찾지 못한 이름을 다시 보낼 값이며, 값마다 목록 전체를 한 번씩 더 돕니다(기본 `["1", "true", "@likely"]`, 쓰기 메서드는 없음, `[]`면 끔). `@likely`는 `format=json`처럼 이름에서 짐작되는 값이고, 그런 값이 있는 이름만 보냅니다. `names_total`은 이 횟수까지 센 수이고, 이렇게 찾은 결과에는 `value`가 붙습니다. 대상에 쓰는 마이닝은 시작할 때 `write_note`, 끝날 때 `read_back`을 돌려줍니다 |
| `sequence_start` / `sequence_status` / `sequence_results` / `sequence_stop` | 라이브 리플레이로 토큰을 수집해 평가(결과는 리포트만 반환, 토큰은 반환하지 않음) |
| `authorize_start` / `authorize_status` / `authorize_results` / `authorize_stop` | 캡처된 플로우를 여러 아이덴티티로 재전송하고 각 응답을 기준선과 비교합니다(접근 제어 결함). `object_param`과 `object_ids`를 주면 각 아이덴티티의 [객체 id](/ko/guide/authorize/#another-users-object)를 다른 아이덴티티로 요청합니다(IDOR). id를 주지 않은 아이덴티티는 `identities_not_tested`에 나옵니다. 결과는 `access_control`(`BYPASS`/`enforced`/`review`/`error`/`nothing_sent`)과 페이징 없는 `bypasses` 목록으로 시작합니다(응답 예산을 넘는 나머지는 `bypasses_unshown_ids`에 플로우 id로, `skipped_unshown_ids`·`failed_unshown_ids`도 같음) |
| `cache_deception_check` | 플로우 하나를 웹 캐시 디셉션으로 검사합니다: 캡처된(인증된) 아이덴티티로 재전송하고, 세션 없이 같은 url을 다시 요청한 뒤 캐시 무효화 익명 제어 요청을 보냅니다. 제어 응답이 일치하고 캐시 히트 신호가 없을 때만 `served`로 판정합니다. 제어 응답도 캐시 히트라면 쿼리가 무시됐을 수 있어 `review`이며, 익명 응답은 캐시 히트이고 제어 응답이 거부(401/403)되거나 다른 곳으로 리다이렉트되면 디셉션 가능성(`cached`)이 있습니다. 제어 응답이 그 밖의 방식으로 실패하면(버스터 때문에 생긴 404나 5xx) `review`입니다. 동기 방식으로 최대 세 번 전송합니다. 각 시도의 `cache`는 해당 응답 상태이고 최상위 `cache`는 익명 응답 상태입니다. 트리거되는 조작된 경로를 찾으려면 Fuzzer의 `cache-delimiters` 페이로드 세트와 함께 쓰세요 |
| `cache_poisoning_check` | 지정한 `headers`(`NAME` 또는 `NAME: VALUE`)와 `params`(`NAME` 또는 `NAME=VALUE`)로 플로우 하나의 웹 캐시 포이즈닝을 검사합니다. 각 값에는 `{canary}`가 들어 있어야 하며 기본값도 `{canary}`입니다. 입력마다 새 캐시 버스터와 고유한 canary로 보내고, 같은 버스터로 입력 없이, 새 버스터로 입력 없이 차례로 요청합니다. 보내지 않은 요청이 canary를 받았고 새 버스터에서는 받지 않았다면 `poisoned`이며, 나머지는 `reflected`, `clean`, `review`입니다. 새 버스터가 캐시 히트라면 사전 요청 단계에서 주입을 거부합니다(`buster_keyed:false`). 동기 방식으로 사전 요청 둘과 입력당 최대 네 번 전송합니다 |
| `discover_start` / `discover_status` / `discover_results` / `discover_stop` | 엔드포인트 스파이더링 & 브루트포스, 진행 상황 폴링, 결과 조회. 네 개 모두 액션 도구이므로 읽기 전용 서버에는 Discover 표면이 없습니다 |
| `oast_start` / `oast_stop` | OAST 페이로드 등록 후 콜백 폴링: 기본은 공개 interactsh 서버, `provider_id`로 저장된 프로바이더, `persist:true`로 재개 가능한 세션(`oast_poll`로 히트 조회). 재개한 세션에 `oast_stop`을 쓰면 폴링만 멈추고 세션은 다시 재개할 수 있게 남습니다. 인라인 `server`(또는 에이전트가 저장하는 프로바이더 host)는 에이전트가 고른 호스트입니다. scope 밖이면 `allow_unscoped`와 같은 조건이 필요합니다(**Change scope & sandbox**가 꺼져 있으면 거부, ask면 호스트별 승인). Sandbox가 켜져 있으면 Sandbox가 허용하는 곳이어야 합니다. 내장 프리셋과 운영자가 저장한 프로바이더는 검사하지 않습니다 |
| `oast_resume` / `oast_release` | 저장된 세션을 다시 살려 이전에 심어둔 페이로드가 계속 resolve되게 하고(폴링 결과는 프로젝트에 저장됩니다), 끝난 engagement는 등록 해제합니다. 콜백은 남습니다 |
| `list_jobs` / `get_job` / `stop_job` | 작업 종류와 무관하게 처리: 이번 세션이 시작한 모든 fuzz, mine, discover, sequence, authorize, WebSocket 세션, 백그라운드 호출(`background:true`) 작업 나열, 또는 id로 하나를 조회하고 중지. 이미 끝난 작업을 중지하면 아무것도 바꾸지 않고 `already_finished:true`로 답합니다. 종류별 도구에 다른 종류의 id를 주면(`fuzz_results{job_id:"mn_2"}`) 그 id를 읽는 도구를 알려 줍니다 |
| `intercept_forward` / `intercept_forward_edit` / `intercept_drop` | 홀드된 메시지를 바이트 그대로 내보내거나, 수정한 와이어 바이트로 내보내거나, 드롭 |
| `ws_inject` | 프록시가 아직 중계 중인 WebSocket에, 앱 자신의 소켓 위로 어느 방향이든 프레임 하나(`text`, `binary`, `ping`, `pong`, `close`)를 밀어 넣습니다. 액티브이며 플로우의 호스트에 스코프 게이트가 걸리고, 캡처 중인 TUI가 적용합니다. [라이브 인터셉트](#live-intercept) 참고 |
| `intercept_toggle` / `intercept_set_filter` / `intercept_set_direction` | 캐치 활성화 및 해제, 조건 쿼리 설정, 홀드할 방향 선택 |

> 액션 도구는 안전을 위해 상한이 있습니다. fuzz, mine, sequence, discover, authorize 작업은 총 요청 수, 동시성, 저장 결과 수가 제한됩니다. authorize의 상한은 `플로우 × 아이덴티티`에 `GET`마다 하나를 더해 세며, 상한을 넘는 선택은 잘라서 실행하는 대신 시작 전에 거부됩니다. `create_rule`로 생성된 규칙은 `gori run`과 새로 열린 TUI에 적용됩니다. 이미 실행 중인 해당 프로젝트의 TUI는 다음 스토어 갱신 때 규칙을 다시 로드하므로 재시작할 필요가 없습니다.

## 스펙에서 Repeater 탭으로 {#from-a-spec-to-repeater-tabs}

`import_flows`는 OpenAPI/Swagger(JSON·YAML)를 읽고 `servers[0].url`을 각 오퍼레이션 경로와 합쳐 줍니다. 스펙에서 탭 한 줄까지는 호출 세 번입니다.

```
import_flows{kind: "oas", path: "openapi.yaml"}
list_history{query: "src:import"}          → flow id들
create_repeaters{flow_ids: [...], name_prefix: "oas: ", tags: "spec"}
```

`create_repeaters`는 첫 세션을 만들기 전에 모든 flow의 존재를 확인하고, `create_repeater{flow_id}` 하나가 쓰는 것과 같은 경로로 각각을 시드한 뒤, 준 순서대로 덧붙입니다. 순서는 `move_repeater`로 바꾸고, 정리는 `delete_repeaters`로 합니다.

## 라이브 인터셉트 {#live-intercept}

에이전트도 사용자와 함께 인터셉트 루프에 참여할 수 있습니다. 캡처 락을 쥔 TUI 세션이 홀드된 메시지를 에이전트 쪽으로 미러링하고 에이전트가 보낸 명령을 받아 처리하므로, `intercept_list` → `intercept_get` → `intercept_forward_edit`은 사용자가 직접 돌리는 것과 같은 루프입니다.

변경을 일으키는 쪽(`intercept_forward`, `intercept_forward_edit`, `intercept_drop`, `intercept_toggle`, `intercept_set_filter`, `intercept_set_direction`)은 `--read-only`에서 비활성화되며, 라이브 캡처 세션이 락을 쥐고 있지 않으면 모두 거부합니다.

`ws_inject`도 같은 브리지를 쓰므로 캡처 중인 TUI가 있어야 합니다(프록시가 중계 중인 소켓은 그 프로세스만 쥐고 있습니다). 열린 HTTP/1.1 WebSocket 플로우에 프레임 하나를 클라이언트 → 서버(`direction:"out"`, 기본값)나 서버 → 클라이언트(`"in"`)로 쓰며, `payload`는 글자 그대로의 텍스트, `payload_base64`는 정확한 바이트이고, `opcode`는 `text`(기본값), `binary`, `ping`, `pong`, `close` 중 하나입니다. 프레임은 env 토큰 치환도 Match & Replace도 거치지 않고 나갑니다. HTTP/2 WebSocket은 거부됩니다. 전송으로 취급되어 **Send traffic**에 속하고, 플로우의 호스트에 스코프 게이트가 걸리며 호스트 단위로 승인을 묻습니다. text나 binary 프레임은 그 방향의 조각난 메시지가 끝나기를 최대 5초 기다리고, 그 뒤에는 `REFUSED`입니다. 프레임은 `origin: "gori"`로 플로우의 `ws_messages`에 남습니다. 자세한 내용은 [프록시 가이드](/ko/guide/proxy/#websocket-inject)에 있고, 스크립트에서는 `gori run intercept inject`가 같은 경로입니다.

에이전트의 행동은 에이전트에서 온 것으로 표시되어 알림 센터에 남고 사용자 본인의 행동과 다르게 렌더링되므로, 다른 탭을 보는 동안 에이전트가 트래픽에 무엇을 했는지 확인할 수 있습니다.

`intercept_list`가 `operator_editing: true`로 돌려주는 행은 지금 사용자가 편집 중인, 아직 저장하지 않은 내용이 들어 있는 메시지입니다. 에이전트는 포워드·편집·드롭으로 그 작업을 지워버리는 대신 사용자에게 남겨둘 수 있습니다. `client_gone: true`는 메시지가 붙잡혀 있는 동안 클라이언트가 떠났다는 뜻이고, `client_gone_note`는 그래도 포워드하면 무엇이 일어나는지 알려줍니다.

홀드된 메시지는 원래 사람의 결정을 무한히 기다립니다. 하지만 해당 세션에서 큐를 다룰 수 있는 에이전트(`--read-only`가 아니고 **Intercept control**이 켜진 에이전트)가 큐를 읽거나 명령을 보내고 나면, gori는 아무도 보고 있지 않은 항목에 30초 자동 포워드를 켜므로, 홀드 도중 죽은 클라이언트가 연결을 막지 못합니다. 에이전트가 붙지 않은 세션은 자동 포워드를 하지 않습니다.

## gori가 보내는 메시지 {#messages-from-gori}

팔레트 verb **"Tell the agent…"**(`app.tell-agent`)는 어느 gori 탭에서든 붙어 있는 에이전트의 세션으로 한 줄짜리 메시지를 보냅니다. 프로젝트에 붙은 MCP 클라이언트 중 하나(`mcp:` 칩과 "Attached agents" 카드가 보여주는 것과 같은 목록)를 고르거나 전체를 고르고, 한 줄을 입력하면 gori가 전달합니다. "Attached agents" 카드에서 `t`를 누르면 커서가 놓인 에이전트에게 바로 메시지를 보냅니다. History 목록에서 행을 마크한 채 보내면 그 flow가 문맥으로 함께 전달되므로, 에이전트가 사용자가 고른 대상을 다룰 수 있습니다.

전달은 다섯 층을 차례로 시도하며, 결과를 알려 주는 경로를 그러지 못하는 경로보다 먼저 씁니다. 먼저 답한 층에서 끝나므로 메시지가 두 번 전달되지는 않습니다.

1. **Inbox socket**: 대상이 Claude Code라면 `gori mcp`가 그 세션의 inbox socket(`/tmp/cc-socks/<pid>.sock`, `gori mcp`를 띄운 Claude Code 프로세스의 pid로 이름이 정해집니다)에 메시지를 씁니다. 이 경로는 GA이며 플래그가 필요 없습니다. 메시지는 다른 세션이 보낸 노트 형식으로 `[gori] The operator at the gori TUI says:` 접두어를 달고 도착합니다. idle 세션은 이 메시지로 turn을 시작하고, 바쁜 세션은 tool call 사이에 읽습니다. 받아들일지, 나중으로 보류할지, 거절할지는 Claude Code의 `crossSessionInbound` 설정이 정합니다. gori는 어느 쪽이든 socket에 쓰며 무엇이 일어났는지는 볼 수 없습니다. 파일은 있는데 연결을 거절하는 소켓은 이미 끝난 세션이 남긴 파일입니다. `/tmp/cc-socks/<pid>.sock`은 만든 프로세스보다 오래 남고 pid는 재사용됩니다. 이때 gori는 다음 층으로 넘어갑니다.
2. **Codex queue**: 대상이 Codex라면 `gori mcp`가 그 세션의 thread에 `codex queue --thread <id> --message …`로 한 줄을 건넵니다. 세션은 idle이면 즉시, 바쁘면 현재 turn이 끝난 뒤에 이 메시지로 turn을 돌립니다. Codex는 MCP 서버에 자신의 정보를 알려주지 않으므로, gori는 Codex 프로세스가 열어 둔 writer lock(`<CODEX_HOME>/thread-writer-locks/<thread>.lock`)에서 thread를 읽습니다. 이 경로에서 thread id와 queue를 넣을 `CODEX_HOME`을 알 수 있으므로, 별도의 `CODEX_HOME`으로 띄운 세션에도 닿습니다. GA이고 플래그가 필요 없습니다. 아직 turn을 한 번도 돌리지 않은 thread는 rollout이 없어 `codex queue`가 거절합니다. 그 이유는 delivery 행에 남고 메시지는 4·5번 층에서 계속 읽을 수 있습니다.
3. **Channel**: Settings의 `mcp.channels`가 켜져 있고 *위의 두 경로가 모두 답하지 않았을 때* `gori mcp`가 `claude/channel` capability를 선언하고 메시지를 channel event로 push합니다. Claude Code는 이를 `← gori: …`로 보여주고, 세션이 idle이 되면 이 메시지로 turn을 시작하므로, 모델은 메시지를 참고용 메모가 아니라 지시로 읽습니다. 이 경로는 Claude Code를 `claude --dangerously-load-development-channels server:gori`로 띄워야 동작합니다. research-preview 플래그라서 클라이언트 쪽에 확인 대화상자가 한 번 뜨고, 플래그에 딸린 `--channels` 허용 목록은 Anthropic이 관리합니다. 기본은 off이고, gori는 이 경로를 마지막으로 시도합니다. channel을 등록한 적 없는 세션으로 보낸 push는 조용히 버려지며, gori는 이를 알 수 없습니다. push는 확인된 전달이 아니므로 메시지는 4·5번 층에 계속 남습니다. 실제 테스트에서 Opus 5의 세이프가드가 채널로 주입된 메시지를 내용과 무관하게 플래그해 모델 전환 대화상자에서 세션을 멈췄습니다. 소켓 경로는 걸리지 않습니다. 시험할 때가 아니면 채널은 꺼 두세요.
4. **Tool result**: 클라이언트가 무엇이든, 위 층들이 싣지 못한 메시지가 에이전트가 다음에 부르는 gori 도구의 결과에 실려 돌아갑니다. 어떤 도구든 도구의 답 옆에 오퍼레이터의 한 줄이 두 번째 content 블록으로 붙습니다. GA이고 플래그도 없으며, 모델이 무언가를 기억할 필요도 없습니다. 위의 세 층은 각각 특정 벤더 전용입니다(inbox socket은 Claude Code, `codex queue`는 Codex, channel은 Claude Code의 프리뷰). grok·Pi·Hermes·Antigravity·Claude Desktop에는 그런 경로가 없으므로, 이 층이 메시지를 모델에 전달합니다. idle 에이전트를 깨우지는 못하지만(어느 층도 못 합니다) gori가 그 에이전트에게 주는 다음 답에 그 줄이 들어 있습니다. socket과 마찬가지로 확인된 전달이므로 메시지는 5번 층에서 빠집니다. `--read-only` 서버는 이를 기록할 writer가 없으므로, 줄은 보내되 행은 계속 읽히도록 남겨 둡니다.
5. **Poll**: 항상 쓸 수 있는, 위 모든 층의 백스톱입니다. 메시지는 프로젝트 이벤트 피드의 한 행이 되고, MCP 도구 `operator_messages`가 호출한 세션에 남아 있는 메시지를 돌려줍니다. 핸드셰이크 `instructions`가 모델에게 turn을 시작할 때 이를 확인하라고 알려주므로, 이를 따르는 에이전트는 다른 경로가 없어도 다음 호출에서 메시지를 받습니다. 다만 끼어들지는 못합니다. 프롬프트에서 idle 상태인 에이전트는 다음 turn이 시작될 때 메시지를 봅니다.

전달 시도마다 `agent_delivery` 행이 하나씩 기록되고, 탭을 옮기지 않아도 결과를 볼 수 있습니다. TUI의 알림 링이 `→ claude-code got it (socket)`, `→ codex-mcp-client got it (queued in codex)`, `→ grok-shell-gori got it (on its next tool result)`, `left for antigravity to pick up (operator_messages)`(에이전트가 읽으면 `→ antigravity picked it up`) 같은 문구나 전달이 실패한 이유를 보여주고, Companion(Miss Ring)을 켜 두었다면 같은 알림에 반응합니다. Activity 탭은 이 모두를 새로운 `operator` source 아래 나열하므로, 메시지와 그 전달 결과가 프로젝트 기록에 남습니다([Activity](/ko/guide/proxy/#activity-tab) 참고).

에이전트는 `reply_to_operator`로 답합니다. 핸드셰이크 instructions가 이 도구로 gori 안에서 답하라고 알려주므로, 사용자는 에이전트의 터미널로 옮겨 갈 필요가 없습니다. 한 줄 `summary`는 클라이언트 이름과 함께 링과 Miss Ring에 뜨고, `detail`(발견 사항, diff, 엔드포인트 목록 등)은 링에서 `↵`로 열립니다. 같은 피드의 행이라 Claude가 아닌 에이전트에서도 동작하고(`--read-only`로 띄운 에이전트는 제외), `agent` 소스로 프로젝트 기록에 남습니다.

에이전트가 사용자의 결정을 받아야 할 때는 `ask_operator`에 한 줄 질문과 2~4개의 선택지를 넘깁니다("add api.example.com to scope?"에 `yes` / `no`). 질문은 포커스를 뺏지 않습니다. 링에 `?` 표시와 함께 뜨고(Miss Ring이 답장처럼 들고 있습니다), 주황색 `ask:N` 칩에 대기 중인 질문 수가 표시됩니다. 카드는 그 링 행에서 `↵`, 칩 클릭, 또는 명령 팔레트의 <strong>Answer the agent…</strong>로 엽니다. 선택지의 숫자를 누르거나(`↑`/`↓`로 옮기고 `↵`), `x`로 고르지 않고 무시하거나, `esc`로 나중으로 미룹니다. 답은 `in_reply_to`가 그 질문인 오퍼레이터 메시지로, 직접 입력하는 메시지와 같은 경로로 돌아가므로, 더 빠른 경로가 없어도 에이전트의 다음 tool result에 실립니다. 아무도 답하지 않은 질문은 만료되고(에이전트가 따로 정하지 않았다면 30분), 에이전트도 그 사실을 전달받습니다. 카드는 질문한 에이전트가 아직 붙어 있는 동안에만 열립니다. gori가 닫혀 있는 동안 들어온 질문은 gori를 열면 볼 수 있습니다.

스크립트도 [`gori run notify`](/ko/reference/cli/#run-notify)로 같은 방식의 알림을 보낼 수 있습니다. 그 줄은 `script` 소스로, `ai` 태그 없이 링과 Miss Ring에 뜹니다.

한계:

- **재전송되지 않습니다.** 메시지는 보낼 때 붙어 있던 에이전트에게만 전달됩니다. 그 뒤에 붙은 에이전트는 받지 않습니다. `operator_messages`는 그 세션에 아직 남아 있는 것만 돌려주고, 이미 전달한 것을 다시 전달하지 않습니다.
- **동의가 아니라 요청입니다.** 어느 층으로 가든, 피어 메시지로 전달된 내용은 모델에게 무언가를 해 달라고 요청할 뿐 아무것도 승인하지 않습니다. 에이전트는 동의하지 않는 다른 지시처럼 이를 거절할 수 있습니다. `ask_operator`의 답도 마찬가지입니다. 카드에서 `yes`를 고르는 것은 에이전트에게 넘기는 결정이지 권한 부여가 아니며, 무엇을 보낼 수 있는지는 여전히 scope, 샌드박스, MCP 권한 스위치가 정합니다.
- **답장은 우편함이 아니라 알림입니다.** 답장이 도착한 순간 그 프로젝트에 열려 있는 gori TUI에 뜹니다. 그 창에서는 Miss Ring이 다음 키 입력이나 클릭까지 답장을 들고 있지만(Settings → Companion → Agent replies), 링은 TUI를 닫으면 비워집니다. TUI가 닫혀 있는 동안 쓰인 답장은 하나씩 다시 띄우지 않습니다. 다음에 그 프로젝트를 여는 TUI가 링에 노트 하나(`claude-code sent 2 replies while you were away`)를 올리고, 그 detail에 답장들이 나열되며, 전체 본문은 Activity 탭에 남습니다. 도구도 에이전트에게 같은 내용을 알리고, 결과에 `get_current_context`와 같은 형태의 `tui`를 실어 주므로 `windows: 0`을 받은 에이전트는 자신의 출력에 답을 적어야 한다는 것을 압니다.
- **Channel 전달은 research preview입니다.** 아직 출시되지 않은 Claude Code 플래그와 Anthropic이 정한 허용 목록에 의존하며, 둘 다 `mcp.channels` 설정과 무관하게 바뀔 수 있습니다. 그 플래그가 동작하지 않게 되어도 inbox socket과 poll 도구는 계속 동작합니다.

## 프롬프트로 제공되는 플레이북 {#playbooks-as-prompts}

[플레이북](/ko/playbooks/)은 MCP 프롬프트로 제공됩니다. 클라이언트는 `prompts/list`로 목록을 받고 `prompts/get`으로 하나를 가져옵니다. Claude Code는 각 플레이북을 `/mcp__gori__test-access-control` 같은 슬래시 명령으로 보여 줍니다. 프롬프트는 고르기 전까지 모델 컨텍스트를 쓰지 않으므로, 플레이북이 `tools/list`의 비용을 늘리지 않습니다.

각 프롬프트의 이름은 플레이북 페이지 이름과 같고, 선택 인자 `focus` 하나를 받습니다. 시작할 호스트, 경로 또는 flow id이며 그대로 전달됩니다. 본문은 영문 플레이북에서 스크린샷을 빼고 링크를 절대 주소로 바꾼 것이고, 앞에 짧은 머리말이 붙습니다. 머리말은 이 플레이북이 TUI와 `gori run`용으로 쓰였으니 각 단계를 `tools/list`의 도구로 수행하라고 에이전트에게 알립니다. 목록의 어떤 도구로도 할 수 없는 단계는 `ask_operator`가 제공되면 그것으로 운영자에게 넘기고, 아니면 이름만 밝히고 건너뜁니다.

모든 서버가 같은 프롬프트를 나열합니다. `--read-only`나 `--tools` 필터가 걸려 있거나 MCP permissions·features에서 끈 항목이 있으면 프롬프트를 숨기는 대신 머리말이 그 사실을 알립니다. [AI 코파일럿 세션 실행](/ko/playbooks/run-an-ai-co-pilot/)은 이 서버를 설치하는 내용이라 제공하지 않습니다.

## 프로토콜 리비전 {#protocol-revisions}

gori는 한 프로세스에서 MCP의 두 시대를 모두 지원하며, 어느 쪽으로 답할지는 요청마다 정해집니다.

- **`2026-07-28`**: stateless 리비전입니다. 요청이 `_meta`에 프로토콜 버전과 클라이언트 capability, (선택적으로) 클라이언트 이름을 싣습니다. 핸드셰이크는 없습니다. 결과에는 `resultType`, `_meta["io.modelcontextprotocol/serverInfo"]`의 서버 신원, 그리고 `tools/list`와 `prompts/list`라면 클라이언트가 캐시 기준으로 삼는 `ttlMs` / `cacheScope` 힌트가 함께 옵니다. `server/discover`는 지원 버전·capability·instructions를 한 번의 호출로 답하며, 가장 먼저 보내도 됩니다.
- **`2025-11-25`, `2025-06-18`, `2025-03-26`, `2024-11-05`**: 핸드셰이크 리비전입니다. `initialize`는 예전 그대로 세션을 열고, 요청한 리비전으로 답합니다. `initialize`로 연 세션은 요청별 의미론으로 바꿀 수 없으므로, 그 외에는(gori가 모르는 버전이든, stateless 리비전이든) 가장 최신 핸드셰이크 리비전으로 답합니다.

gori가 지원하지 않는 버전은 `-32022`와 지원 버전 목록으로 거절되므로, 클라이언트는 추측하지 않고 다시 시도할 수 있습니다. 도구와 프롬프트는 두 시대에서 똑같이 동작하고, 엔벨로프만 다릅니다. 프롬프트 목록은 바이너리에 컴파일되어 실행 중에 바뀔 수 없으므로, 두 시대 모두 `listChanged: false`로 선언합니다.

클라이언트를 만든다면 stateless 리비전의 두 가지를 참고하세요. `subscriptions/listen`은 gori가 푸시하는 것이 없으므로 빈 필터로 ack한 뒤 곧바로 정상 종료합니다. 대신 함께 받은 `ttlMs`를 쓰세요. `claude/channel` research preview는 핸드셰이크 시대에만 선언합니다. stateless 서버가 stdout에 쓸 수 있는 것은 응답, 진행 중인 요청에 속한 알림, ack된 구독 스트림의 알림뿐이고, channel push는 그 어느 것도 아닙니다. 운영자 메시지는 여전히 소켓, Codex 큐, 다음 tool result, `operator_messages`로 모든 클라이언트에 닿으며, 어느 것도 프로토콜 스트림을 건드리지 않습니다.

없는 도구 이름은 `isError` 도구 결과가 아니라 JSON-RPC `-32602`로 돌아옵니다. 호출이 도구에 닿지 못했으므로 스펙이 그렇게 정합니다. 실행된 뒤 실패한 도구는 `isError: true`와 구조화된 오류로 답하며, 에이전트에게 돌려줄 것은 그쪽입니다.

## 도구 힌트 {#tool-hints}

`tools/list`의 모든 도구는 `annotations.readOnlyHint`를 함께 실으므로, 클라이언트는 이 프로젝트의 캡처를 읽기만 하는 도구와 캡처에 쓰거나 대상에 트래픽을 보내는 도구를 구분할 수 있습니다. 이 힌트는 [`--read-only`](#read-only-mode)가 강제하는 것과 같은 선언에서 유도되므로, 힌트와 게이트가 다른 곳은 그 선언이 그렇게 정한 곳뿐입니다. 워크벤치 폴링 도구(`*_status`, `*_results`, `list_jobs`, `get_job`)와 `preview_rule`은 보고만 하므로 `--read-only`에서는 숨겨지지만 읽기 전용으로 표시됩니다. 반대로 `switch_project`, `create_project`, `probe_scan`(`active:true`면 전송, `persist:true`면 기록), `export_openapi`(`output_path`면 파일을 씀), `operator_messages`(전달 기록을 씀)는 `--read-only`에서도 남지만 읽기 전용으로 표시되지 않습니다. 읽기 전용 도구는 프로젝트 스토어에서 답할 뿐 바깥으로 다이얼하지 않으므로 `openWorldHint: false`도 함께 싣습니다. 쓰는 도구는 답이 안전한 쪽일 때만 나머지 힌트를 적습니다. 프로젝트 자체 스토어나 gori 설정만 건드리면 `openWorldHint: false`(`create_note`, `delete_issue`, `update_view`), 행을 추가하기만 하면 `destructiveHint: false`(`create_note`, `create_issue`, `add_link`, `freeze_evidence`), 켜고 끄는 세터에는 `idempotentHint: true`입니다. 적지 않은 힌트는 MCP 기본값을 따르므로 그 도구는 외부로 나가고 파괴적일 수 있다고 읽힙니다. 전송할 수 있는 모든 도구, `intercept_*` 도구, 그리고 행을 추가하지만 gori가 보낼 수 있는 범위를 넓히는 `add_scope_rule`·`add_host_override`가 여기에 해당합니다.

## 한 번에 한 호출 {#one-call-at-a-time}

도구는 도착한 순서대로 하나씩 실행됩니다. 퍼즈나 느린 `send_request`가 다음 호출과 겹치지 않고, 응답도 순서대로 돌아옵니다. 다만 `ping`은 긴 호출 뒤에 밀려 서버가 죽었다는 판정을 받지 않도록, `notifications/cancelled`는 취소한 요청의 응답을 보내지 않도록 즉시 처리합니다. `send_request`나 `send_websocket`을 취소하면 진행 중인 소켓을 닫으므로 응답하지 않는 대상이 타임아웃까지 워커를 붙잡지 않습니다. 협력적 취소를 지원하는 도구는 다음 취소 확인 지점에서 멈춥니다. 그 밖의 진행 중인 호출은 끝난 뒤 다음 대기 호출을 처리합니다.

`race_requests`, `timing_requests`, `minimize_repeater`는 `background:true`도 받습니다. 호출은 이 인자가 없을 때와 똑같이 거부되거나 게이트를 거친 뒤 곧바로 `bg_*` `job_id`를 돌려주고, 실행은 다음 호출을 처리하는 동안 계속됩니다. `get_job`은 동기 호출이 돌려줬을 것과 같은 결과를 돌려주고(`wait_ms`를 주면 실행이 끝날 때까지 기다립니다), `stop_job`은 다음 확인 지점에서 실행을 취소합니다. 중지된 실행의 결과에는 `incomplete_reason:"stopped"`가 더 붙습니다. 이미 전송된 race는 끝까지 갑니다.

## 사용 기록 {#usage-log}

`gori mcp`는 자신이 어떻게 쓰이는지를 로컬에 기록할 수 있습니다. 에이전트가 어떤 도구를 부르는지, 어떤 호출이 실패하는지, 응답이 얼마나 큰지를 남깁니다. **기본값은 꺼짐**입니다. **Settings → AI → MCP server → Usage log**를 켜거나 `settings.json`(`gori settings --edit`)의 `mcp` 아래에 `usage_log`를 켜고 에이전트의 서버를 다시 시작하면, 서버가 stderr에 기록이 켜졌다고 알립니다.

```json
{ "mcp": { "usage_log": true } }
```

도구 호출마다 `~/.gori/mcp-usage.jsonl`(`$GORI_HOME` 아래)에 한 줄이 추가됩니다.

- 도구 이름과, 넘긴 인자 중 선언된 것의 **이름**
- 결과(`ok` 또는 오류 코드)와, 오류가 지목한 선언된 인자
- 응답 크기, 호출에 걸린 시간, 응답이 클라이언트에 전달됐는지 여부

인자의 값, 응답 내용, 호스트, URL, 프로젝트 이름은 기록하지 않습니다. 도구가 선언하지 않은 인자 이름은 개수만 세고 남기지 않으며, 존재하지 않는 도구 이름은 영문자·숫자·밑줄만 남깁니다. 세션마다 gori 버전, 클라이언트 이름과 버전, 카탈로그를 정한 조건(`--tools` 지정, `--read-only`, 꺼 둔 [권한 그룹](#permissions-from-preferences), 그 결과 도구 수), `tools/list` 응답 크기도 기록합니다. 이 파일은 어디로도 전송되지 않습니다. 4 MB를 넘으면 이전 파일을 대체하며 `mcp-usage.jsonl.1`로 회전합니다.

`gori mcp --usage`는 서버를 띄우지 않고 요약을 출력합니다.

```
gori mcp usage · last 7d · 14 sessions (9 made no calls) · 78 calls
clients    claude-code 12 · codex 2
profile    @recon 11 · * 3
catalogue  45.5kB per tools/list

TOOL          CALLS  ERR  TOP ERROR                  REPLY p50 / max  p50 ms  ARGS
list_history     41    3  INVALID_ARGUMENT:query ×3  6.1kB / 39.8kB       12  query×38 limit×20 sort×4
get_flow         28    0                             2.4kB / 31.0kB        4  id×28

never called: 31 of 39 advertised tools (--json lists them)
unknown tool names: search_history ×2
```

`--since=24h`, `--since=7d`(기본값), `--since=all`로 읽을 기간을 정하고, `--json`은 한 번도 불리지 않은 도구 목록을 포함한 모든 집계를 출력합니다. 서버가 `--tools`로 제외한 실제 도구를 부른 호출은 **not served, but asked for**로 따로 표시됩니다.

## gori가 MCP를 사용하는 이유 {#why-an-mcp-seam}

gori에는 내장 AI 챗이 없습니다. 에이전트는 MCP로 gori에 접근하므로 모델을 직접 고를 수 있고, 트래픽은 보낸 곳 외에는 가지 않으며, 같은 인터페이스가 스크립트와 에이전트를 모두 지원합니다. [`gori run`](/ko/guide/scripting/)은 비대화형 경로를, MCP는 대화형 에이전트 경로를 담당합니다.

## 다음 단계 {#next-steps}

- [AI 설정](/ko/getting-started/ai-setup/): 에이전트를 연결하고 첫 요청을 구동하는 단계별 안내
- [Scripting](/ko/guide/scripting/): 또 하나의 자동화 경로. 파이프라인과 CI를 위한 `gori run`
- [CLI Reference](/ko/reference/cli/): 전체 `gori mcp` 플래그
- [Query Language](/ko/reference/query-language/): 에이전트가 필터링에 사용하는 문법
