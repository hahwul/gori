+++
title = "기능 매트릭스"
description = "프로토콜과 진입점별 캡처, 인터셉트, 재전송, 퍼징 범위."
weight = 5
+++

TUI와 커맨드라인(`gori run`), MCP 서버는 같은 프로젝트 데이터와 엔진을 사용합니다. 공통으로 지원하는 기능에는 같은 요청 정책과 분석 방식이 적용됩니다. 탭 이동처럼 TUI에서만 쓸 수 있는 기능도 있습니다.

## 프로토콜과 동작 {#protocols-and-operations}

지원 범위가 제한되면 셀에 그 경계를 적었습니다. 재전송과 퍼징은 gori가 만드는
요청이며, 어느 표면에서 실행하든 같은 아웃바운드 게이트를 거칩니다. Sandbox는 둘 다 막습니다.
명시적 exclude 규칙은 프록시 경로와 마찬가지로 퍼징 스윕은 막지만 손으로 보낸 재전송은 막지 않습니다.
표면마다 다른 것은 사전 스코프 검사뿐입니다. MCP는 스코프 밖 대상을 거부하고, `gori run`은
프로젝트에 스코프가 있을 때 거부하며, TUI는 묻지 않습니다.

[HTTP/3 지원 여부](/ko/getting-started/installation/)는 빌드에 따라 다릅니다. 게시된 v0.11.1 패키지에는 포함되지 않으며, 새 Windows·Snap 빌드에는 포함됩니다.

| 프로토콜 | 캡처 | 인터셉트 | 재전송 | 퍼징 |
|----------|------|------------|--------|------|
| **HTTP/1.1** | 전체 요청·응답 플로우 | 요청과 끝이 있는 응답. 업그레이드, SSE, close-delimited 응답은 그대로 스트리밍 | 지원 | 지원 |
| **HTTP/2** | 스트림별 플로우와 원시 프레임 로그 | 스트림별 처리. 선언된 본문이 1 MiB 이하면 편집 가능하고, 그 밖에는 head만 홀드 | 실제 h2 연결로 지원 | 지원 |
| **HTTP/3** | `http3`를 켠 transparent·reverse 리스너에서 요청·응답 플로우와 프레임 로그. 포워드·SOCKS5 프록시로는 불가 | HTTP/2와 같이 요청과 응답. 홀드 한도를 넘는 본문은 head만 홀드 | QUIC으로 지원 | 지원 |
| **HTTP/1.1 WebSocket** | 핸드셰이크와 메시지 트랜스크립트 | 필터에 `proto:ws`를 명시한 경우 메시지 홀드. 프록시가 중계 중인 소켓에 프레임 주입 가능 | 메시지 스크립트, 또는 열어 둔 라이브 세션 지원 | 핸드셰이크·메시지 위치 지원 |
| **HTTP/2 WebSocket (RFC 8441)** | 핸드셰이크, h2 프레임, 메시지 트랜스크립트 | 핸드셰이크만 가능. 메시지는 홀드·주입하지 않음 | 메시지 스크립트 지원(라이브 세션 없음). 캡처된 확장 `CONNECT`로 소켓을 다시 엽니다 | 핸드셰이크·메시지 위치 지원 |
| **HTTP/2 gRPC** | 프레이밍된 메시지, 트레일러, protobuf 투영 | 단항/작고 길이가 선언된 본문은 편집 가능. 스트리밍 본문은 head만 홀드 | 지원. 단항 호출은 스키마 기반 편집 가능 | 스키마가 아는 단항 필드 또는 원시 요청 위치 지원 |
| **Server-Sent Events** | 응답을 캡처하고 이벤트로 투영, 스트림이 열려 있는 동안에도 실시간으로 | 요청은 홀드할 수 있으나 스트리밍 응답은 불가 | HTTP 요청으로 지원 | HTTP 요청으로 지원 |

버퍼링, WebSocket, gRPC, HTTP/3의 세부 동작은 [Proxy & History 가이드](/ko/guide/proxy/)를
참고하세요. "전체" 캡처도 설정한 본문 저장 상한은 따릅니다. 상한 뒤의 트래픽은 바이트
그대로 계속 전달되고, 플로우에는 캡처 크기와 실제 와이어 크기가 함께 기록됩니다.

## 진입점 {#entry-points}

| 기능 | TUI (`gori`) | 헤드리스 (`gori run`) | MCP (`gori mcp`) |
|------|--------------|------------------------|-------------------|
| 캡처 프록시 시작 | 지원 | `gori run capture` | 미지원 |
| 라이브 인터셉트 큐 소유 | 지원 | 미지원. 헤드리스 capture는 메시지를 홀드하지 않음 | 미지원 |
| 라이브 인터셉트 항목 조회·결정 | 직접 수행 | 캡처 중인 TUI가 큐를 게시할 때 `gori run intercept` | 캡처 중인 TUI가 큐를 게시할 때 intercept 도구 |
| 중계 중인 WebSocket에 프레임 주입 | History의 **Inject frame…** | 캡처 중인 TUI가 소켓을 쥐고 있을 때 `gori run intercept inject` | 캡처 중인 TUI가 소켓을 쥐고 있을 때 `ws_inject` |
| WebSocket 세션을 열어 두고 주고받기 | Repeater의 **Live session (keep open)** | `gori run repeater ws` | `ws_session_open` / `ws_session_send` |
| History, Sitemap, Probe 발견, Issues, Notes 읽기 | 지원 | 지원 | 지원 |
| 요청 재전송과 액티브 send | 지원 | 지원 | 지원 |
| Fuzzer, Miner, Discover, Sequencer, Authorize 엔진 실행 | 지원 | 지원 | 지원 |
| 여러 요청으로 된 흐름에서 한 단계를 빼거나 반복하거나 옮기거나 다른 사용자로 보내기 | Steps 탭 | `gori run steps` | `create_steps`, `update_steps`, `run_steps` |
| DOM 싱크 쓰기와 `message` 리스너 기록 | DOM 탭 | `gori run capture --dom-hooks`, `gori run dom` | `list_dom_events`, 읽기만 |
| 이슈 보고서 내보내기 | Markdown / SARIF | `issues --format markdown\|sarif` | `list_issues{format:"markdown"\|"sarif"}` (페이지 및 크기 제한) |
| 이슈를 Nuclei 템플릿으로 내보내기 | Export → Nuclei (이슈 하나) | `issues show <id> --format nuclei` | `get_issue{format:"nuclei"}` |
| 요청 코드 및 CSRF PoC 내보내기 | Copy as 메뉴 | `show --format curl\|python\|fetch\|go\|httpie\|csrf` | `get_flow{format:…}` (크기 제한, 소켓은 핸드셰이크만) |
| UI 탐색, 패널 포커스, 테마, 단축키 편집 | 지원 | 해당 없음 | 해당 없음 |

명령·도구 목록은 [CLI 레퍼런스](/ko/reference/cli/)와
[MCP 가이드](/ko/guide/mcp/)에 있습니다. MCP는 리스너 없이 시작해 보통 기존 프로젝트에
연결됩니다. `--read-only`는 변경 및 라이브 요청 도구를 제거합니다.

## 현재 경계 {#current-boundaries}

- **body·short-circuit 규칙은 HTTP/2 연결 단위로 결정됩니다.** 이제 어떤 규칙도 호스트의
  HTTP/2를 포기하게 만들지 않지만, 연결이 body·스텁 규칙을 실행하는지는 연결이 열릴 때
  결정됩니다. 그런 규칙이 없던 호스트에 새로 켠 규칙은 클라이언트의 다음 연결부터 적용됩니다.
  body 규칙은 유니어리 gRPC 호출을 재작성하고 스트리밍 gRPC와 SSE는 그대로 흘려보냅니다.
- **RFC 8441 메시지는 실시간 인터셉트·재작성이 불가합니다.** HTTP/2 WebSocket을 캡처하고
  Repeater/Fuzzer에서 다시 열지만, 메시지 단위 Intercept와 메시지 Match & Replace는
  HTTP/1.1 전용입니다. 둘 다 DATA 페이로드를 다른 길이로 다시 프레이밍해야 하는데, 그러면
  상대 피어의 흐름 제어 윈도우와 교착이 생깁니다. 재전송은 h2로 다이얼해 오리진의
  `SETTINGS_ENABLE_CONNECT_PROTOCOL`을 기다린 뒤 `101`이 아니라 `2xx`를 소켓이 열린 신호로
  판정합니다. 그 설정을 광고하지 않는 오리진이면 빈 트랜스크립트 대신 설정 이름을 담은
  거부를 돌려줍니다. 브라우저의 소켓을 HTTP/1.1 경로로 옮기려면
  [`network.strip_extended_connect`](/ko/reference/config/#strip-extended-connect)를 켜세요.
- **사전으로 압축된 본문은 해독하지 않습니다.** `Content-Encoding: dcb`나 `dcz`(RFC 9842) 응답은
  클라이언트가 캐시한 사전이 있어야 풀리므로, gori는 그대로 두고 디코드 안내에 원인을 밝힙니다.
  [`network.strip_available_dictionary`](/ko/reference/config/#strip-available-dictionary)를 켜면
  프록시를 거치는 클라이언트가 그런 응답을 요청하지 않습니다.
- **HTTP/3은 프록시가 아니라 리스너에서 가로챕니다.** 포워드 프록시나 SOCKS5 연결은 TCP를
  나르므로, QUIC은 [`http3`](/ko/reference/config/#http3-listener)를 켠 transparent·reverse
  리스너에서만 캡처됩니다. `network.strip_alt_svc`로 프록시를 거치는 클라이언트에게 h3를
  광고하는 응답 필드를 제거할 수는 있지만, DNS로 알아낸 경로까지는 막지 못합니다. Chromium
  계열 브라우저는 사용자가 설치한 CA를 QUIC에서 받아들이지 않아 TCP로 되돌아갑니다. 서버
  푸시, HTTP/3 위의 WebSocket, WebTransport, 0-RTT, Retry는 나르지 않습니다.
- **upstream `https://` 표기는 레거시이며 프록시까지 TLS를 뜻하지 않습니다.** 현재
  `network.upstream_proxy`와 프로젝트 고정값에서 `host:port`, `http://…`, `https://…`는 모두
  평문 HTTP CONNECT 프록시를 뜻합니다(`HTTPS_PROXY` 같은 환경변수에서만 `https://`가 프록시까지
  TLS를 뜻합니다). 원 서버 HTTPS는 그 터널 안에서 동작합니다. 프록시까지의 홉을 TLS로 감싸는 표기는 `http+tls://…`입니다.
  `socks5://`와 `socks5h://`는 SOCKS를 선택합니다.
- **TLS fingerprint 프리셋은 근사치입니다.** OpenSSL이 노출하는 값 수준 ClientHello 필드를
  제어하지만 확장 순서와 GREASE 위치는 제어하지 못하므로, 브라우저의 JA3/JA4와 바이트 단위로
  같다고 약속하지 않습니다.

이 한계는 액티브 트래픽 게이트를 우회해도 된다는 뜻이 아닙니다. 권한을 받은 테스트 범위
안에서만 대상을 지정하세요.
