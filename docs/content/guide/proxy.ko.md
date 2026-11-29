+++
title = "프록시 & History"
description = "트래픽을 캡처하고, 요청을 인터셉트하고, 대상을 스코프로 좁히고, 모든 프로토콜을 살펴봅니다."
weight = 10

[extra]
group = "핵심"
shot = "history"
+++

프록시는 클라이언트와 업스트림 서버 사이에 자리 잡아 오가는 요청과 응답을 *플로우*로 기록하고 현재 프로젝트에 저장합니다. **History**는 그 플로우를 다시 살펴보는 곳입니다.

## 트래픽 캡처 {#capturing-traffic}

gori를 실행하고 클라이언트를 `127.0.0.1:8070`으로 향하게 하세요(자세한 내용은 [Quick Start](/ko/getting-started/quick-start/) 참고). 커맨드라인 도구라면 [`gori run shell`](/ko/reference/cli/#run-shell)(또는 팔레트의 **Open shell**)이 프록시 변수와 CA 번들이 gori를 가리키도록 설정된 셸을 엽니다. `c`로 언제든 캡처를 토글할 수 있습니다. 끄면 리스너가 멈추고 클라이언트가 이미 열어 둔 연결도 끊기므로, 다시 켤 때까지 아무것도 중계하거나 기록하지 않습니다.

클라이언트에 프록시를 설정했다면 `http://gori.proxy/`에서 gori의 안내 페이지와 CA 다운로드를 받을 수 있습니다. gori가 로컬에서 응답하는 예약된 이름이라 네트워크로 나가지 않습니다. 인증서보다 프록시를 먼저 설정하게 되는 휴대폰에서 유용합니다. 프록시를 설정하지 않은 클라이언트는 리슨 주소로 직접 접속하면 같은 페이지를 받습니다.

각 플로우는 요청과 응답 전체, 즉 시작 줄, 헤더, 본문을 기록합니다. 저장되는 본문은 2 MiB로 제한됩니다. 더 큰 본문도 바이트 단위로 똑같이 전달되고 실제 크기가 기록되며, TUI의 플로우 상세 뷰는 캡처된 바이트와 실제 전송 바이트, Settings → Network에서 `capture_max_mib`를 늘리는 방법을 배너로 보여 줍니다. gzip, deflate, Brotli, Zstd로 압축된 본문은 화면에 표시할 때 디코드됩니다.

> **HTTPS와 업스트림 검증.** HTTPS에서는 gori가 오리진 서버 인증서를 시스템 CA 트러스트 스토어로 검증합니다(표준 위치에서 자동으로 찾으며 `SSL_CERT_FILE` / `SSL_CERT_DIR`를 따릅니다). 최소 컨테이너 등에서 스토어를 찾지 못하면 검증이 실패해 해당 플로우는 오류로 기록됩니다. 이때는 `SSL_CERT_FILE=/path/to/ca-bundle.crt`를 지정하거나 `--insecure-upstream`으로 실행하세요(설정 → **Network → Verify upstream TLS**). 이는 *클라이언트*에서 gori 루트 CA를 신뢰하는 것과는 별개입니다. 클라이언트 쪽 신뢰는 gori가 트래픽을 복호화하는 데 필요합니다.

<figure class="tui-shot">
  <img src="/images/tui/response-detail.svg" alt="RESPONSE 서브탭의 gori 플로우 상세 뷰. HTTP/2 200 상태 줄과 구문 강조된 응답 헤더" width="1206" height="520">
  <figcaption><kbd>Enter</kbd>로 플로우를 열면 요청과 응답 전체를 읽을 수 있습니다. 헤더, HTTP/2 프레임, 원시 바이트를 보는 서브탭이 있습니다.</figcaption>
</figure>

### 클라이언트 태그 {#client-tags}

여러 프로그램이 한 캡처를 함께 쓸 때 각 프로그램은 프록시 로그인의 사용자 이름으로 자신을 밝힐 수 있습니다: `HTTPS_PROXY=http://agent-1:x@127.0.0.1:8070`. 그 클라이언트가 보내는 플로는 모두 `agent-1` 태그와 함께 저장됩니다. absolute-form HTTP 요청이든 `CONNECT` 터널 안의 무엇이든(HTTP/1.1, HTTP/2, WebSocket) 같습니다. [`client:agent-1`](/ko/reference/query-language/#client-tag)로 거를 수 있습니다. 태그는 플로 상세 줄, `gori run history`(`[client agent-1]`, `--format json`에서는 `client_tag`), `gori run capture` jsonl, MCP `list_history`와 `get_flow`, HAR 내보내기의 `_goriClientTag`에 나옵니다. History에는 태그 열이 없습니다.

gori는 비밀번호를 요구하지도 확인하지도 않습니다. 로그인의 비밀번호 부분은 읽지도, 저장하지도, 기록하지도 않으며, Basic 로그인을 담은 `Proxy-Authorization` 헤더는 오리진이 아니라 gori에게 보낸 것이므로 요청을 전달하거나 기록하기 전에 지웁니다. 태그는 `A-Z a-z 0-9 . _ -`로 된 1~64자이며 글자나 숫자로 시작합니다. 사용자 이름이 그 밖의 것이어도 로그인은 지우고, 플로는 태그 없이 저장합니다. Basic이 아닌 다른 방식의 `Proxy-Authorization`은 전처럼 요청에 그대로 남고, 로그인을 보내지 않는 클라이언트는 언제나처럼 캡처됩니다.

## 인터셉트 {#intercept}

`i`를 눌러 **Intercept**를 켭니다. 켜져 있으면 매칭되는 요청이 붙잡혀, 계속 진행하기 전에 포워드, 드롭, 편집할 수 있습니다. 응답 방향을 고르면 응답도 붙잡히며, `status:` 조건은 응답에만 매칭됩니다. Intercept 탭 상단의 필터 바에서 붙잡을 방향을 고르고 쿼리 언어 표현식으로 붙잡을 대상을 좁힙니다. `s` 스코프 렌즈가 켜져 있으면 조건과 관계없이 스코프 안의 트래픽만 붙잡습니다. 이 탭에서는 `c`가 붙잡을 방향을 순환하고(요청만(기본값) / 응답만 / 전체) `/`가 조건을 편집합니다. 다른 탭에서는 `c`가 캡처 토글입니다. 대기열에서 `↵`나 `e`는 붙잡힌 메시지를 바로 편집하고, `⇥`는 Repeater 편집기처럼 READ 모드로 엽니다. READ에서는 `i`나 `↵`로 입력을 시작하고, `esc`는 READ로, 한 번 더 누르면 대기열로 돌아갑니다. 인터셉트를 **끄면** 아직 붙잡혀 있던 것이 전부 원래 바이트로 흘러가므로, 포워드하지 않은 편집은 버려집니다.

<figure class="tui-shot">
  <img src="/images/tui/intercept.svg" alt="붙잡을 방향과 쿼리 조건을 위한 필터 바, 그리고 catch가 꺼졌을 때의 forward/drop을 설명하는 카드를 갖춘 gori Intercept 탭" width="1206" height="520" loading="lazy" decoding="async">
  <figcaption><strong>Intercept</strong> 탭: <kbd>i</kbd>로 catch를 토글하고, 방향을 고르고, 매칭되는 트래픽만 붙잡아 흘러가기 전에 포워드, 드롭, 편집합니다.</figcaption>
</figure>

큐에서도 History 목록과 같은 **다중 선택**을 쓸 수 있습니다(아래 [플로우 표시하기](#marking-flows)). `t`는 커서 위의 메시지를 표시하고 한 칸 내려가며, `Shift-↑` / `Shift-↓`는 연속 범위를 확장하고, `Shift-T`는 큐 전체를 표시하며, `Esc`는 모두 해제합니다. 포워드(`f`)와 드롭(`d`)은 표시가 있으면 표시된 전부, 없으면 커서 행을 대상으로 하므로, 한꺼번에 몰려든 홀드를 키 한 번으로 흘려보내거나 드롭할 수 있습니다. `Shift-F`는 표시와 무관하게 큐 전체를 포워드합니다. 홀드된 메시지의 편집기 안에서 누른 포워드(`Ctrl-R`, READ에서는 `f`)와 드롭은 표시가 아니라 편집 중인 그 메시지를 편집 내용과 함께 대상으로 하며, 표시는 큐를 위해 그대로 남습니다. 표시된 행은 왼쪽 여백에 굵은 막대가 붙고 필터 줄에 `3 marked` 카운트가 실시간으로 표시됩니다. 메시지가 큐를 떠나면 표시도 사라집니다.

붙잡힌 메시지를 읽는 데는 표시도 편집기도 필요 없습니다. 미리보기는 줄을 접어 보여주므로 옆으로 벗어나는 내용이 없습니다. 휠로 스크롤하거나, `↵` / `e`로 편집기를 열면 `PgUp` / `PgDn`이 본문을 넘기고 `Ctrl-R`이 편집한 메시지를 포워드합니다(`Esc`는 편집을 유지한 채 편집기를 나갑니다). `PgUp` / `PgDn` / `Home` / `End`는 다른 목록 탭과 마찬가지로 `↑` / `↓`로 오가는 **큐**를 넘깁니다.

각 행에는 메시지가 기다린 시간이 표시됩니다. 붙잡힌 메시지 하나하나가 결정을 기다리며 멈춰 있는 실제 클라이언트입니다. 큐 위의 캐치 바에는 지금 걸려 있는 조건이 보이며, MCP나 `gori run intercept filter`로 에이전트가 설정한 조건도 여기에 나옵니다. 게이트가 붙잡아야 할 메시지를 붙잡지 못하면(예: 버퍼 한도를 넘긴 본문) 잘라내지 않고 흘려보낸 뒤 알림 센터에 그 사실을 남기므로, 나타나지 않을 행을 기다릴 일이 없습니다.

History는 내린 결정을 기록합니다. 포워드하기 전에 **편집한** 메시지는 SRC 열에 `EDIT`로 표시됩니다. 편집한 요청은 상세 화면에 클라이언트가 보낸 원래 요청을 담은 **ORIGINAL** 창이 추가되고, REQUEST 창은 실제로 업스트림에 나간 요청입니다. 편집한 응답은 오리진이 보낸 원래 응답을 담은 **ORIGINAL RESP** 창이 추가되고, RESPONSE 창은 클라이언트가 실제로 받은 응답입니다(`gori run history --format json`과 MCP에서는 `intercept_edited`). **드롭한** 메시지는 업스트림 오류가 아니라 Intercept에서 드롭되었다고 표시됩니다.

붙잡힌 요청은 포워드하기 전까지 History에 없습니다. 놓아주지 않고 Repeater에서 다루려면 `Space` `>` `r`(**Send flow to…** → **Repeater**)을 누르세요. 새 탭에는 지금 상태의 요청이 들어가고(아직 포워드하지 않은 편집 포함), 메시지는 계속 붙잡혀 있습니다. 클라이언트가 보낸 `$` 이름은 캡처에서처럼 그 탭에서도 글자 그대로 남습니다. 이 탭은 다시 열 플로우가 아직 없어서 프로젝트에 저장되지 않습니다. 붙잡힌 응답에서 같은 키를 누르면 그 응답의 요청이 열립니다. 헤드만 붙잡힌 HTTP/2 메시지나 헤드를 그대로 텍스트로 옮길 수 없는 메시지는 거부됩니다. 포워드한 뒤 History에서 그 플로우를 보내세요. 탭이 열려 있는 동안에는 에이전트가 연결된 세션의 자동 포워드(오래 보지 않은 메시지)도 그 메시지를 건드리지 않습니다.

### 무엇이 붙잡히는가 {#what-gets-held}

요청은 HTTP/1.1과 HTTP/2에서 붙잡히며 gRPC도 포함됩니다. 응답도 마찬가지지만, 마지막 바이트를 기다릴 수 없는 응답은 예외입니다. WebSocket 업그레이드(`101`), Server-Sent Events 스트림, close로 구분되는 응답은 도착하는 대로 흘려보냅니다. HTTP/1.1에서 청크로 오는 메시지 스트림(NDJSON, Connect 스트리밍, gRPC-Web)은 5초 안에 끝나면 붙잡고, 그때까지 끝나지 않으면 붙잡지 않고 흘려보낸 뒤 알림을 남깁니다. WebSocket 메시지는 따로 지정했을 때만 붙잡힙니다. 아래 [WebSocket에서의 인터셉트](#intercept-websocket)를 보세요. 소켓을 연 요청은 다른 요청처럼 붙잡힙니다.

### WebSocket에서의 인터셉트 {#intercept-websocket}

**WebSocket 메시지는 catch 조건에 `proto:ws`가 들어 있을 때만 붙잡힙니다.** 빈 조건, `host:acme.test`, 방향 설정만으로는 켜지지 않습니다. HTTP는 반대로 빈 조건이 모든 것을 붙잡습니다. 그렇게 넓은 조건이면 메시지가 많은 소켓이 멈춰 버립니다.

`proto:ws`를 입력하고, 필요하면 좁힙니다.

```
proto:ws body:subscribe          "subscribe"가 들어간 메시지만 붙잡기
proto:ws host:acme.test          이 소켓의 메시지만 붙잡기
```

`body:`는 메시지 페이로드의 부분 문자열입니다. HTTP 홀드 지점에는 아직 바이트가 없으므로 WebSocket 메시지에만 매칭됩니다. `DIR REQ` / `DIR RES` 칩은 평소와 같습니다. `REQ`가 클라이언트 → 서버, `RES`가 서버 → 클라이언트입니다. 기본값은 `REQ`이므로, 서버 → 클라이언트 메시지를 붙잡으려면 `c`로 `RES`나 양쪽(`ALL`)을 고르세요.

붙잡힌 메시지는 붙잡힌 요청과 같은 큐에 `WS↑` 또는 `WS↓` 뱃지, 메시지가 속한 소켓, 페이로드 앞부분과 함께 올라옵니다. forward, drop, 편집, 마크 모두 동일하게 동작합니다. 다른 점은 이렇습니다.

- **소켓이 열리기 전에 catch가 켜져 있어야 합니다.** gori는 `101` 시점에 이 소켓이 홀드 경로를 써야 하는지 한 번 판단합니다. catch를 켜거나 `proto:ws`를 추가하면 *다음* 핸드셰이크부터 적용되고, 이미 열린 연결에는 적용되지 않습니다. 클라이언트를 다시 연결하세요. 조건을 나중에 좁히면 즉시 반영됩니다.
- **붙잡힌 메시지는 그 방향 전체를 막습니다.** 그 피어의 이후 메시지는 뒤에서 대기하고, 어떤 순서로 결정하든 도착 순서대로 나갑니다. 5번을 3번보다 먼저 결정해도 세 번째로 나갑니다. **반대 방향은 계속 돌고**, 양쪽의 `PING`/`PONG`도 계속 흐르므로 읽는 동안 소켓이 죽지 않습니다. WebSocket에는 순서를 바꿀 메시지 식별자가 없으므로, 한 메시지가 다른 메시지를 앞지를 수 없습니다.
- **드롭한 메시지는 양쪽 엔드포인트 모두에게 보이지 않습니다.** 아무것도 전송되지 않고, WebSocket 스트림에는 메시지 식별자가 없어 피어는 메시지가 빠진 것을 알아챌 수 없습니다. HTTP/1.1 요청을 드롭할 때(`502`로 답함)나 HTTP/2 요청을 드롭할 때(스트림 취소)보다 약한 보장입니다. gori도 메시지 로그에 행을 남기지 않습니다. 시도를 기록으로 남겨야 한다면 직접 적어 두세요.
- **바이너리 메시지(opcode 2)는 텍스트 편집기가 아니라 hex 편집기로 열립니다.** `↵` / `e`를 누르면 Repeater의 `Ctrl-X`와 같은 바이트 편집기가 뜹니다. `0`-`9`/`a`-`f`로 커서 아래 니블을 덮어쓰고, `Ins`로 `00` 바이트를 삽입하고, `Del`/`⌫`로 한 바이트를 지우며, 방향키와 `Home`/`End`로 이동합니다. 바이트가 문자열로 바뀌지 않으므로 protobuf·msgpack·CBOR도 편집 후 깨지지 않습니다. 텍스트 편집기는 제공하지 않으며, 바이너리 메시지에서는 `Ctrl-E`(외부 편집기)가 거부됩니다. 텍스트 메시지에서 `EDIT`가 뜨던 자리에 `HEX`가 뜨고, 큐 행에는 미리보기 대신 크기가 표시됩니다.
- **텍스트 메시지를 편집해도 줄 끝은 그대로입니다.** 페이로드는 각 줄의 원래 줄 끝을 유지한 채 나가며, 리피터와 HTTP 인터셉트 편집기도 마찬가지입니다. WebSocket 페이로드에서는 `$BIND.NAME` 바인딩이 확장되지 *않습니다*. 여기서 `$`는 일반 바이트입니다.
- **편집한 메시지는 하나의 프레임으로 다시 만들어지고**, 클라이언트 → 서버 메시지는 새 키로 다시 마스킹됩니다. [Match & Replace 규칙](#match-replace-websocket)과 같습니다. 손대지 않고 전달한 메시지는 보낸 쪽의 프레임과 마스크 키를 유지합니다.
- **피어가 반대 방향을 닫으면 홀드의 수명은 약 5초입니다.** gori는 종료 핸드셰이크가 끝나기를 그만큼 기다린 뒤 소켓을 정리하며, 그때까지 붙잡혀 있던 것은 편집 없이 전달됩니다. 붙잡고 있는 방향으로 `CLOSE`가 도착해도 같습니다. 프로토콜이 `CLOSE` 뒤의 데이터 프레임을 금지하므로, 결정되지 않은 것이 순서대로 전부 나간 뒤 `CLOSE`가 나갑니다.
- **붙잡히는 것은 데이터 메시지뿐입니다.** `PING`, `PONG`, `CLOSE`는 항상 통과합니다. ping을 붙잡으면 keepalive가 깨지고, close를 붙잡으면 터널이 갇힙니다.
- **너무 깊어진 큐는 알아서 풀립니다.** 붙잡힌 메시지 뒤에 약 1 MiB가 쌓이거나 버퍼링할 수 없을 만큼 큰 프레임이 오면 홀드가 풀립니다(fail open). 대기하던 것이 전부 편집 없이 나가고 `gori.log`에 한 줄이 남습니다. WebSocket에는 애플리케이션 수준 흐름 제어가 없어서, 읽는 동안 보내는 쪽을 늦출 방법이 없습니다. 큐가 그 정도로 깊어졌다면 보통 조건이 너무 넓다는 신호입니다.

Match & Replace는 홀드보다 **먼저** 돌기 때문에, 편집기에는 규칙이 재작성한 메시지가 보이고 포워드하면 보이는 대로 나갑니다.

### HTTP/2에서의 인터셉트 {#intercept-on-http-2}

인터셉트는 연결을 강등하지 않고 HTTP/2에 적용되므로 캐치를 켠 채로도 gRPC 클라이언트가 계속 동작합니다. 스트림을 개별적으로 붙잡으므로 요청 하나를 붙잡아도 탭 전체가 멈추지 않습니다. HTTP/1.1과 다른 점이 넷 있습니다.

- **본문은 gori가 버퍼링할 수 있을 때만 붙잡습니다.** `Content-Length`가 1 MiB 이하로 선언된 메시지(본문이 아예 없는 메시지, 즉 대부분의 페이지 로드도 포함)는 본문까지 붙잡힙니다. 헤드와 본문을 *모두* 보고 편집할 수 있고, 포워드하면 HTTP/1.1처럼 입력한 바이트로 `DATA` 프레임을 다시 만들어 입력한 `Content-Length`로 보냅니다. 큐 행은 헤드가 도착한 시점이 아니라 메시지 전체가 도착한 뒤에 나타나며, 이것도 HTTP/1.1과 같습니다.

  그 외에는 **헤드만** 붙잡습니다. 길이가 선언되지 않은 스트리밍 업로드나 응답(SSE, gRPC 스트림), 상한을 넘는 본문, 패딩된 본문이 그렇습니다. 그런 본문은 손대지 않은 채 게이트를 지나가고, 편집기에 입력한 본문은 거부되며, `Content-Length`는 보낸 쪽이 설정한 값으로 유지됩니다. 인터셉트 편집기, `gori run intercept get`, MCP `intercept_get` 도구 모두 편집을 쓰기 전에 어떤 종류의 홀드인지 알려 줍니다. 헤드만 붙잡은 홀드의 본문도 이후 History에서 전부 볼 수 있습니다.
- **드롭은 `502` 페이지 대신 스트림을 취소합니다.** 클라이언트에는 취소된 요청으로 보이고(gRPC는 `CANCELLED`로 보고합니다), 연결과 그 위의 다른 모든 스트림은 살아 있습니다. History 기록은 HTTP/1.1과 같습니다.
- **붙잡힌 요청은 같은 연결의 이후 요청을 지연시킵니다.** HTTP/2에서는 새 스트림이 순서대로 오리진에 도달해야 하므로, 붙잡힌 요청보다 *나중에* 시작된 요청은 결정을 기다립니다. gori가 그 요청의 본문을 아직 버퍼링하는 동안도 마찬가지입니다. 이미 진행 중인 요청은 계속 업로드되고, 응답은 모두 그대로 도착하며, 붙잡힌 *응답*은 아무것도 지연시키지 않습니다.
- ***본문* Match & Replace 규칙은 홀드가 본문까지 붙잡았을 때만 돕니다.** HTTP/1.1과 같이 메시지를 보기 전에 규칙이 돌기 때문에, 큐에는 재작성된 본문과 그에 맞춘 `Content-Length`가 보이고, 손대지 않고 전달하면 재작성된 그대로 나갑니다. 헤드만 붙잡은 홀드는 재작성하지 않습니다. 붙잡힌 응답을 늘리는 재작성, 그리고 붙잡힌 요청을 오리진의 초기 윈도보다 크게 늘리는 재작성도 적용하지 않습니다. 홀드는 받는 쪽이 받아들인다고 확실한 만큼만 보낼 수 있기 때문입니다. History의 플로우에 그 사실이 남습니다.

헤드 규칙이 HTTP/2에서 표현할 수 없는 것(아래 [HTTP/2에서의 헤드 규칙](#head-rules-on-http-2))은 직접 편집한 헤드에도 똑같이 적용됩니다.

## 스코프 {#scope}

스코프를 쓰면 큰 세션에서도 대상에 집중할 수 있습니다. **Project** 탭에서 호스트, 문자열, 정규식으로 include/exclude 규칙을 정의합니다. `s`로 **scope 렌즈**를 토글하면 뷰가 스코프 내 트래픽으로 좁혀집니다. Intercept와 스캐너가 작동할 대상도 스코프로 제한할 수 있습니다.

### 샌드박스 {#sandbox}

**샌드박스**는 테스트가 허용된 범위를 벗어나지 못하게 막는 차단 게이트입니다. **Project** 탭의 **Project settings** 패널에서 토글하거나, 어느 탭에서든 커맨드 팔레트(`Ctrl-P` → **Toggle sandbox**)로 토글합니다(기본값: off). on인 동안 캡처 프록시는 스코프가 *허용*하는 요청만 전달하고, 나머지는 오리진에 닿기 전에 차단합니다. 차단된 시도도 aborted 플로우로 기록되어 History에서 확인할 수 있습니다. HTTP/1.1에서는 클라이언트가 `X-Gori-Sandbox: blocked` 헤더와, URL을 밝히고 프로젝트 스코프 밖이라고 말하는 한 줄짜리 본문이 붙은 `403`을 받으므로 본문을 읽는 스크립트나 에이전트는 재시도하지 않아도 된다는 것을 압니다. HTTP/2에서는 차단된 스트림만 취소되며(`RST_STREAM`, `CANCEL`) 같은 연결의 나머지 스트림은 그대로 동작합니다. 여기서 "허용"이란 스코프를 허용 목록(allowlist)으로 평가한 것으로, include 규칙이 하나 이상 매칭되고 exclude 규칙에는 매칭되지 않아야 합니다.

허용 목록이므로 include 규칙이 하나도 없으면 모든 트래픽이 차단됩니다. 먼저 대상의 include를 추가하세요. 스코프가 빈 상태에서 샌드박스를 켜면 이 점을 확인하도록 물어봅니다. 켜져 있는 동안에는 상단 바에 빨간 `sandbox` 칩이 계속 표시되고, Project settings 행의 토글 옆에 현재 효과가 나옵니다.

샌드박스는 gori가 직접 보내는 요청도 막습니다. Repeater, Fuzzer, Miner, `gori run`, MCP가 허용 목록 밖의 호스트로 보내는 요청은 `--allow-unscoped` / `allow_unscoped:true`로 스코프 검사를 면제받았더라도 거부됩니다. 사전 스코프 검사는 표면마다 다릅니다. MCP는 스코프에 들지 않는 대상을 모두 `SCOPE_BLOCKED`로 거부하며, 프로젝트에 스코프가 아직 없어도 마찬가지입니다. `gori run`은 설정된 스코프 밖의 대상을 거부합니다. TUI의 Repeater와 스윕에는 사전 검사가 없으므로 샌드박스와 exclude 규칙으로만 막을 수 있습니다. HTTPS는 요청 URL을 확인하기 위해 TLS 인터셉트에 의존합니다. 스코프에 들 수 없는 호스트는 `CONNECT` 단계에서 거부되고, 통과한 호스트의 요청은 하나씩 검사합니다. 이 검사는 HTTP/2에서도 스트림 단위로 동작하므로, 샌드박스 때문에 연결이 HTTP/1.1로 내려가지 않고 gRPC 클라이언트도 계속 동작합니다. `CONNECT` 안에 들어오는 평문 HTTP/2(h2c, 드묾)도 다른 HTTP/2 연결처럼 스트림 단위로 검사합니다. 터널은 열리고, 그 위에서 스코프를 벗어난 스트림만 개별적으로 취소됩니다.

샌드박스가 요청마다 규칙을 읽는 방식:

- **포트.** host 규칙은 모든 포트에서 그 호스트를 허용합니다. string·regex include는 포트 없는 URL과 비교하고, 기본 포트가 아니면 포트를 붙인 URL과도 비교하므로 `^https://shop\.acme\.test:8443/`는 8443 포트만 허용합니다. 어떤 규칙도 허용할 수 없는 포트로 향하는 `CONNECT`는 터널이 열리기 전에 거부합니다.
- **스코프 안 요청이 오기 전에는 접속하지 않음.** 오리진이 적히지 않은 경로 규칙(`/api/`)만 허용할 수도 있는 호스트는 `CONNECT`는 통과하지만, 터널 위의 요청이 게이트를 통과하기 전까지 gori는 그 호스트에 접속하지 않습니다(HTTP/2를 쓰는지 알아보려는 접속도 하지 않음). 그런 호스트에서 클라이언트는 HTTP/1.1로 남고, 블라인드 터널(TLS 패스스루, h2c)은 거부합니다. `scheme://host`로 시작하는 string 규칙이나 `^https?://host`로 고정한 regex는 오리진을 적은 것으로 보고 host 규칙처럼 취급합니다.
- **표기.** 각 요청은 오리진이 해석할 법한 형태로도 판단합니다. 점 세그먼트(`/app/../admin`, `%2e%2e`), 빈 세그먼트(`//admin`), `;` 매개변수(`..;`), 역슬래시, userinfo, 명시한 기본 포트, 호스트의 대소문자와 끝 점, punycode로 바꾼 IDN 호스트입니다. 어느 한 표기에라도 맞는 exclude가 있으면 막고, include는 두 표기 모두를 허용해야 합니다. 요청 자체는 쓰인 그대로 나갑니다.

### 요청 예산 {#request-budget}

스코프가 gori가 *어디로* 보낼 수 있는지를 정한다면, **프로젝트 요청 예산**은 *얼마나* 보낼 수 있는지를 정합니다. `gori run project network set outbound_max_rps=10`과 `outbound_max_requests=5000`은 gori가 보내는 요청의 초당 수와 총량을 프로젝트의 모든 실행·표면·프로세스(Repeater, Fuzzer, Miner, Sequencer, Discover, Authorize, retest, 액티브 Probe, 프레임 주입, `gori run`, MCP)에 걸쳐 함께 제한합니다. 병렬 스윕과 에이전트가 동시에 돌아도 engagement에서 합의한 상한을 넘지 않습니다. 송신은 속도 슬롯을 기다립니다. 총량이 소진되면 실행은 `budget_exhausted`로 끝나며 거부된 송신은 재시도 가능한 네트워크 오류가 아니라 `BUDGET_EXHAUSTED`로 표시됩니다. 프록시를 거치는 클라이언트 트래픽은 세지도 지연시키지도 않습니다. [프로젝트별 오버라이드](/ko/reference/config/#per-project-overrides)를 참고하세요.

## Sitemap {#sitemap}

**Sitemap** 탭은 History를 중복 제거된 `host → path` 엔드포인트 트리로 접어, 메서드 칩과 스코프 마커를 함께 보여줍니다. 대상의 공격 표면을 한눈에 파악하기 좋습니다. 루트 하나는 **오리진** 하나로, 기본 포트를 뺀 `scheme://host:port` 형태입니다(`https://acme.test`, `http://127.0.0.1:19021`). 그래서 한 호스트의 서로 다른 서비스나 HTTP와 HTTPS 쪽은 서로 다른 트리로 나뉘고, 행에서 보내기·열기·Params·Discover·내보내기를 하면 그 오리진에서만 동작합니다. 경로 태그는 호스트에 붙으므로 그 호스트의 모든 오리진 아래에 보입니다. 경로 파라미터의 id는 기본으로 접혀 있어 `/user/1`과 `/user/2`가 한 노드를 공유하고, `/user/<uuid>`는 `{uuid}` 하나로 모입니다. `g`를 누르면 실제 id를 보여 줍니다. 쿼리 문자열은 따로 접힙니다. `/search?q=widgets`와 `/search?q=<payload>`는 `/search` 한 줄이 되고(펼치면 원래 변형이 보입니다), `⇧G`로 끌 수 있습니다.

<figure class="tui-shot">
  <img src="/images/tui/sitemap.svg" alt="캡처된 호스트들이 경로 트리로 펼쳐지고 메서드 칩과 호스트별 경로 개수가 표시된 gori Sitemap 탭" width="1206" height="520" loading="lazy" decoding="async">
  <figcaption><strong>Sitemap</strong>은 History를 메서드 칩이 달린 <code>host → path</code> 트리로 접어 보여줍니다.</figcaption>
</figure>

### 경로 표시하기 (다중 선택) {#marking-paths-multi-select}

트리에서도 History 목록과 같은 방식으로 표시(mark)할 수 있습니다(제스처 전체는 [플로우 표시하기](#marking-flows) 참고). `t`를 누르면 커서 위의 경로를 **표시**하고 아래로 한 칸 이동하므로, `t`를 연달아 누르면 연속된 행이 표시됩니다. `Shift-↑` / `Shift-↓`는 시작한 지점부터 연속 범위를 확장하고, `Esc`는 표시를 모두 해제합니다. 표시된 행은 왼쪽 여백에 굵은 막대가 붙고, 필터 줄에 `3 marked` 카운트와 현재 화면 밖에 있는 개수가 실시간으로 표시됩니다. 접힌 하위 트리 아래의 표시도 유지됩니다. `Shift`에서 손을 떼고 그냥 `↑` / `↓`를 누르면 GUI 목록이 강조를 접듯 그 범위가 해제됩니다. `t`로 찍어 둔 표시는 남고, 마우스 휠은 스크롤만 합니다.

표시가 있으면 액션 메뉴의 대상이 바뀝니다. 메뉴의 동작은 같고, 대상은 표시가 있으면 표시된 행, 없으면 커서 행입니다.

| 동작 | 키 | 표시된 경로에 대해 |
|------|-----|------------------|
| 경로 태그 | `Space` `m` | 편집기 하나, 메모 하나를 표시된 모든 경로에 적용(비우면 전체 해제) |
| Repeater로 보내기 | `r` | 표시된 엔드포인트마다 서브탭 하나, 캡처된 플로우 기준으로 중복 제거(최대 20) |
| OpenAPI 내보내기 | `⇧E` | 표시된 모든 경로를 담은 문서 하나 |

예를 들어 `/ status:5xx` → `⇧T`로 필터가 보여주는 경로를 전부 표시(하나씩은 `t`) → `Space` → `m` → `auth`면 전체에 한 번에 태그가 붙고, 이후 `tag:auth`로 다시 찾을 수 있습니다. 메뉴 제목이 `SPACE · 3 MARKED`로 바뀌고 항목 이름도 `Tag 3 paths`, `Send 3 paths to Repeater`처럼 바뀝니다. Discover와 Sequencer는 계속 대상 하나에만 동작합니다(하위 트리 하나를 스캔하고, 엔드포인트 하나의 토큰을 수집하므로). 표시가 있는 동안 메뉴 항목에 `(cursor)`가 붙습니다.

여기서 **`t`는 표시, `⇧T`는 전체 표시, 태그는 `Space` → `m`**입니다. `t` / `⇧T`는 모든 목록 탭에서 표시 / 전체 표시라는 같은 뜻이므로, 이 탭에서 메뉴로 여는 쪽은 태그입니다. `⇧T`는 트리가 지금 보여주는 **캡처된 경로**를 전부 표시하고(집합을 정하는 것은 `/` 필터와 펼쳐진 폴드입니다), 호스트와 폴더 행은 건너뜁니다. 합성 노드인 `{uuid}` / `[1, 2, 3 …]` 폴드는 실제 경로가 아니므로 표시도 태그도 되지 않습니다. 범위 선택은 그 행을 건너뛰고, 그 위에서 `t`를 누르면 표시할 수 없다고 알려줍니다.

### 파라미터 {#params}

Sitemap 행에서 `p`를 누르면 그 호스트나 하위 트리로 좁힌 **Params** 서브탭(`Sitemap · Discover · Diff · Params`)이 열립니다. 캡처된 요청에 들어 있는 입력 이름을 엔드포인트, 위치, 이름마다 한 줄씩 보여줍니다. 위치는 `query`, `form`, `multipart`, `json`, `headers`, `cookies`입니다. 각 줄에는 그 이름이 나온 플로우 수와 샘플 값 몇 개가 표시됩니다. 4바이트 이상인 값이 디코딩된 응답 본문의 앞 256 KiB 안에 그대로 다시 나타나면 `↩`가 붙습니다. `↩`는 XSS나 인젝션을 살펴볼 자리라는 표시일 뿐, 취약점 판정은 아닙니다. JSON 이름은 `user.email`, `items[].id` 같은 경로로 표시됩니다. `[]`는 배열 인덱스를 하나로 묶을 뿐 JsonPath 문법이 아닙니다. 모든 브라우저가 보내는 헤더(`User-Agent`, `Accept*`, `Sec-*` 등)는 `a`를 누르기 전까지 빠집니다.

스캔은 Sitemap이 보여주는 플로우를 읽으므로 `/` 쿼리와 `s` 스코프 렌즈가 적용됩니다. 최신 5,000개를 읽고, 더 오래된 플로우를 읽지 못했으면 헤더에 `TRUNCATED`가 붙습니다. `^R`로 다시 스캔합니다. `Esc`는 노드 필터를 해제하고, 한 번 더 누르면 서브탭으로 돌아갑니다.

| 동작 | 키 | 결과 |
| --- | --- | --- |
| 플로우 열기 | `↵` | 그 이름이 들어 있던 가장 최근 요청을 History 상세로 엽니다 |
| 필터 | `/` | 위치, 이름, 엔드포인트에 그 글자가 들어 있는 줄만 남깁니다. `⇧Y`와 `w`는 보이는 목록을 씁니다 |
| 복사 | `y` / `⇧Y` | 이름 하나, 또는 목록의 모든 이름을 한 줄에 하나씩 |
| 워드리스트 내보내기 | `w` | 목록의 이름(JSON은 마지막 키 이름, 헤더 제외)을 [wordlist 카탈로그](/ko/guide/repeater-and-fuzzer/#wordlist-catalog)(`~/.gori/wordlists/`)의 목록으로, 소유자 전용, `params-HOST-TIMESTAMP.txt`라는 이름으로 저장합니다 |
| 마이닝 | `m` | 이 엔드포인트로 Miner를 열고, 같은 오리진(스킴, 호스트, 포트)의 다른 엔드포인트에서 본 이름을 먼저 시험합니다 |

같은 목록을 CLI에서는 `gori run sitemap params`, MCP에서는 `list_params`로 볼 수 있습니다.

### JavaScript 참조 {#js-refs}

싱글 페이지 앱의 API는 브라우저가 이미 받아 둔 번들 안에 있는데, 트리에는 누군가 직접 눌러 본 경로만 나옵니다. `Space` → `J`(**Scan JavaScript**)는 캡처된 JavaScript 응답과 캡처된 HTML 페이지의 인라인 `<script>`를 읽어 그 안의 엔드포인트 문자열(`fetch("/api/v1/users")`, axios 호출, 라우트 테이블)을 찾고, 아무도 요청하지 않은 경로를 `js` 표시가 붙은 흐린 행으로 트리에 더합니다. **요청은 하나도 보내지 않습니다.** 바이트는 이미 프로젝트 안에 있습니다. 캡처된 트래픽에 이미 있는 경로는 원래 행을 쓰고 행이 하나 더 생기지 않으므로, `N paths` 개수는 트래픽만 셉니다.

스캔은 트리가 보여주는 플로우(`/` 쿼리와 렌즈 적용)를 최신 것부터 한 번에 500개씩, 아직 읽지 않은 응답만 읽습니다. 더 둘러본 뒤 다시 돌리면 새 번들만 읽습니다. 끝나면 토스트로 새로 찾은 엔드포인트 수와 걸린 상한(본문은 2 MiB까지 읽습니다)을 알려줍니다. `Space` `Z` `J`(**Display…** → **Toggle JS references**)는 `js` 행을 숨기거나 보여줍니다.

참조는 브라우저가 해석하는 방식대로 읽습니다.

- 인라인 스크립트는 그 페이지, 또는 페이지의 `<base href>`를 기준으로 해석합니다.
- CDN 번들의 `"/api/cart"`는 페이지의 origin을 향하므로, 외부 스크립트는 캡처된 요청의 `Referer`가 가리키는 페이지를 기준으로 해석합니다. `Referer`가 없으면 스크립트 자신의 origin을 쓰고, 그 참조에는 `guessed`가 붙습니다.
- 템플릿 리터럴은 모양을 유지합니다. `` `/api/users/${id}/orders` ``는 디렉터리 `/api/users/`가 아니라 `/api/users/{expr}/orders`가 됩니다. `{expr}` 하나는 경로 세그먼트 하나에 대응하므로, `/api/users/5/orders`가 캡처되면 이 참조는 요청된 것으로 보고 그 행에 붙습니다.
- 주석 안의 문자열도 남기되 주석이었다고 표시합니다.
- 바이트는 페이지가 쓴 것으로 다룹니다. 공백은 퍼센트 인코딩하고, CR이나 LF가 든 문자열은 버립니다. 이미지, 폰트, `/`만 있는 경로는 건너뜁니다.

gori가 한 번도 캡처하지 않은 호스트(번들이 호출하는 API 서브도메인일 수도, SVG 네임스페이스의 `www.w3.org`일 수도 있습니다)는 스코프 include 규칙이 그 호스트를 가리킬 때만 나타납니다. `s` 렌즈를 켜면 참조도 스코프로 걸러집니다.

| 동작 | 키 | `js` 행에서 |
| --- | --- | --- |
| 플로우 열기 | `o` | 그 경로를 참조한 스크립트(또는 페이지)를 History 상세의 응답 창에서 열고, 줄과 바이트 위치를 알려줍니다 |
| Repeater로 보내기 | `r` | 그 경로의 최소 `GET` 요청을 새 Repeater 탭에 엽니다. `^R`을 누르기 전에는 아무것도 보내지 않고, 페이지의 쿠키나 `Authorization`은 복사하지 않습니다 |
| 여기서 Discover | `Space` `>` `D` | 다른 행과 같이 그 경로 아래를 크롤링합니다 |

저장된 참조는 원본 플로우와 함께 지워지므로 `history clear`를 하면 같이 없어집니다. History, QL, OpenAPI 내보내기에는 나타나지 않습니다. CLI에서는 `gori run sitemap js`(`--scan`과 함께)와 `gori run sitemap --js-refs`, MCP에서는 `scan_js_endpoints` / `list_js_endpoints`(또는 `include_unrequested`를 준 `list_sitemap`)로 같은 데이터를 봅니다.

### OpenAPI 내보내기 {#openapi}

Sitemap 행에서 `⇧E`(또는 `Space` → `E`)를 누르면 OpenAPI 3.0.3 문서를 씁니다. 표시한 경로가 있으면 그 경로들을, 없으면 커서 행을 내보냅니다. 호스트 행은 그 오리진 전체를, 그 밖의 행은 그 아래 엔드포인트를 내보냅니다. 팝업에서 저장할 경로를 정하는데, 파일 이름이 `.yaml`이나 `.yml`로 끝나면 YAML, 그 밖에는 JSON으로 씁니다. 트리가 보여주는 플로우를 읽으므로 `/` 쿼리, `s` 스코프 렌즈, 정적 파일 숨김 렌즈가 모두 적용되며, gori가 직접 보낸 요청(Repeater, Fuzzer, Discover 등)은 빠집니다. 내보내기는 백그라운드에서 돌고, 끝나면 토스트로 쓴 operation 수, 문서를 자른 상한, 건너뛴 플로우 수(WebSocket, gRPC, SSE, 미완료)를 알려줍니다.

경로는 템플릿으로 바꿔 합치고(`/users/123` → `/users/{userId}`), 파라미터는 모든 샘플에 있을 때만 `required`로 두며, 본문과 응답에는 샘플에서 추론한 스키마가 붙습니다. 자격 증명은 보안 스킴이 되고 값은 쓰지 않으며, TUI 내보내기에는 예시 값이 없습니다. 예시 값(가림 처리), 크기 상한 등 모든 옵션이 필요하면 [`gori run sitemap export`](/ko/reference/cli/#run-sitemap)를 쓰세요. MCP에서는 같은 내보내기를 `export_openapi`로 합니다.

## 프로토콜 지원 {#protocol-support}

캡처 / 인터셉트 / 재전송 / 퍼징의 단일 기준표는
[기능 매트릭스](/ko/reference/capabilities/)에 있습니다. 아래 내용은 그 경계를 만든 프록시 쪽
트레이드오프를 설명합니다.

**gori는 HTTP/3을 가로채지 않습니다.** QUIC은 UDP이고 gori의 리스너는 전부 TCP 소켓이므로, `Alt-Svc: h3=":443"`으로 응답하는 원 서버는 클라이언트에게 프록시 밖으로 나가는 길을 제안하는 셈입니다. 기본값에서 gori는 그 제안을 남겨 두고, 무엇이 통과했는지 밝히는 안내를 플로우에 남깁니다. 클라이언트가 QUIC으로 넘어가면 그 사각지대가 안내로 드러납니다. [`network.strip_alt_svc`](/ko/reference/config/#strip-alt-svc)를 켜면 HTTP/1.1과 HTTP/2 모두에서 `h3`를 광고하는 `Alt-Svc` 필드를 클라이언트가 받는 응답에서 제거합니다. DNS `HTTPS` 레코드처럼 다른 경로로 h3를 알아내는 클라이언트는 응답 쪽 제거로 막을 수 없습니다. 제거 대상은 그 필드뿐입니다. `Alt-Svc: clear`는 이미 캐시한 대체 경로를 잊으라는 지시이므로 남겨 둡니다. `h2=":8443"`처럼 h3가 아닌 대체 경로만 담은 필드도 TCP 포트라서 여전히 gori를 지나가므로 남겨 둡니다. 제거는 **필드** 단위입니다. 둘을 한 필드에 함께 담은 경우(`Alt-Svc: h2=":443", h3=":443"`)는 값을 고쳐 쓰지 않고 필드 전체를 지웁니다.

**사전으로 압축된 응답은 읽을 수 없습니다.** Compression Dictionary Transport(RFC 9842) 사전을 가진 브라우저는 `Content-Encoding: dcb`나 `dcz`로 응답받을 수 있는데, 이 본문은 그 사전으로만 풀립니다. gori는 바이트 그대로 캡처하고, 디코드 안내에 원인을 밝힙니다. [`network.strip_available_dictionary`](/ko/reference/config/#strip-available-dictionary)를 켜면 gori가 요청의 `Available-Dictionary`와 `Dictionary-ID`를 제거하므로, 원 서버는 gori가 해독하는 코딩으로 응답합니다.

**기본적으로 gori는 WebSocket 압축을 끕니다.** gori가 중계하는 핸드셰이크에서 `Sec-WebSocket-Extensions`를 제거하므로 `permessage-deflate`는 협상되지 않고, 캡처된 프레임은 실제로 오간 메시지입니다. 제거하지 않으면 양쪽 피어가 gori가 해독하지 않는 압축에 합의하고, History와 상세 뷰, `gori run history show`, MCP 도구, export가 deflate 스트림을 페이로드로 보여 주게 됩니다. 원래라면 압축을 쓸 앱도 gori를 지나는 동안에는 압축을 쓰지 못합니다. 특정 호스트의 소켓을 손대지 않고 중계하려면, 요청에 head Match & Replace 규칙을 걸어 제거된 제안을 되돌려 놓으세요. 제거는 Match & Replace보다 *먼저* 실행되므로, `Sec-WebSocket-Extensions`를 복원하는 규칙을 걸면 오리진이 확장을 제안받습니다. gori는 오리진의 수락 응답을 손대지 않고 중계하고, 두 피어는 프록시가 없을 때처럼 압축을 협상합니다. 이 경우에도 플로우는 캡처되며, 그 프레임이 메시지가 아니라 해당 확장으로 인코딩된 바이트라는 `[gori]` 알림이 함께 남습니다. [TLS passthrough](/ko/reference/config/#tls-passthrough)도 연결에 손대지 않지만 그 호스트는 아무것도 캡처되지 않습니다. 규칙을 먼저 고려하고, 호스트를 gori에서 빼고 싶을 때 passthrough를 쓰세요.

**핸드셰이크와 트랜스크립트는 별개의 패널입니다.** 캡처된 소켓을 열면 상세 뷰의 `REQUEST`·`RESPONSE` 옆에 `MESSAGES` 칩이 붙습니다(플로우에 따라 다른 칩도 붙습니다. RFC 8441 소켓이면 `FRAMES (h2)`, 서브스크립션이면 `GRAPHQL`). `RESPONSE`는 서버가 답한 업그레이드입니다. `101`(또는 RFC 8441의 `200`), 서버가 고른 서브프로토콜, 수락한 확장, 그때 내려준 `Set-Cookie`가 들어 있습니다. `MESSAGES`는 프레임 로그입니다. 위 규칙으로 `Sec-WebSocket-Extensions`를 되돌려 놓았다면, 원 서버가 받아들였는지는 `RESPONSE`에서 확인합니다. `^X`(hex)와 `b`(공백 표시)는 캡처된 다른 헤드와 마찬가지로 `RESPONSE`에서 동작합니다. `MESSAGES`에서는 바이트가 `response_body`가 아니라 메시지 로그에 있으므로 꺼집니다.

**중간 응답도 플로우와 함께 남습니다.** 원 서버는 실제 응답 앞에 `1xx` 헤드를 하나 이상 보낼 수 있습니다. `103 Early Hints`나, `Expect: 100-continue` 업로드에 답하는 `100 Continue`가 그렇습니다. gori는 각 헤드를 바꾸지 않고 클라이언트에 전달하고(읽을 수 없는 HTTP/1.0 클라이언트는 제외), HTTP/1.1과 HTTP/2 모두에서 플로우와 함께 기록합니다. 상세 뷰의 `RESPONSE` 옆에 `INTERIM` 칩이 붙고, `gori run show --format raw`는 클라이언트가 받은 것들을 최종 응답 앞에 와이어 순서대로 출력하며, `--format json`과 MCP `get_flow`는 모두를 `interim`(`{status, relayed, head}`)으로 나열합니다. 클라이언트가 받지 못한 헤드는 `relayed: false`로 표시되고, raw는 출력하지 않고 stderr에 알립니다. `RESPONSE`는 최종 응답만 담습니다. gori는 처음 16개(64 KiB 이내)를 남기고 기록하지 않은 나머지 개수를 알려 줍니다(`interim_omitted`).

**이벤트 스트림은 열려 있는 동안에도 이벤트를 보여 줍니다.** `text/event-stream` 응답은 HTTP/1.1과 HTTP/2 모두에서 흘러가는 동안 기록됩니다. 헤드가 도착하면 플로우에 상태 코드와 콘텐츠 타입이 나타나고, 플로우가 아직 Pending인 동안에도 `EVENTS (sse)` 패널, `gori run show`, MCP `get_flow`가 지금까지 받은 이벤트를 읽습니다. gori는 이벤트를 모아서, 16 KiB가 쌓였을 때 또는 이벤트가 끝났을 때 초당 최대 네 번 씁니다. 본문은 여전히 캡처 상한을 넘지 않습니다. 직전 쓰기 직후에 도착하고 그 뒤로 조용한 이벤트는 스트림의 다음 바이트(보통 하트비트)와 함께 나타납니다. `body:` 필터와 검색은 스트림이 닫힌 뒤에야 본문을 봅니다. 스트림 도중 gori가 멈춰도 플로우에는 그때까지 전달한 이벤트가 남습니다. 스트림이 열려 있는 동안 History 행의 DUR 열에는 `●`과 지금까지 받은 이벤트 수가 나옵니다. `EVENTS (sse)`의 각 이벤트에는 첫 이벤트를 기준으로 한 도착 시각이 붙고(`▸ event #2  +0.412s`), `gori run show`와 MCP `get_flow`는 이를 `t_ms`로 알려 줍니다. 이 시각은 스트림이 닫힌 뒤에도 남습니다. 압축된 스트림과 gori가 시각을 기록하기 전에 캡처한 스트림에는 시각이 없습니다.

### 열린 WebSocket에 프레임 주입하기 {#websocket-inject}

프록시가 아직 중계 중인 소켓에, 앱이 이미 쓰고 있는 연결 위로 어느 방향이든 프레임을 밀어 넣을 수 있습니다. 재전송에서는 사라지는 인증된 세션, 클라이언트가 걸어 둔 구독, 서버가 그 소켓을 위해 쌓은 상태가 모두 남습니다. 서버가 특정 메시지를 보내면 클라이언트가 어떻게 하는지 확인하거나, 대화 도중에 클라이언트 UI가 보내지 않을 메시지를 서버에 보낼 때 씁니다.

```bash
gori run intercept inject 42 --direction in --data '{"role":"admin"}'
gori run intercept inject 42 --opcode binary --file frame.bin
gori run intercept inject 42 --opcode ping
```

MCP의 `ws_inject`도 같은 `flow_id`, `direction`, `opcode`와 페이로드(`payload`, 정확한 바이트는 `payload_base64`)를 받습니다. 소켓을 쥔 것은 그 프로세스뿐이므로 둘 다 프로젝트를 캡처 중인 TUI를 거칩니다. 헤드리스 `gori run capture`는 주입할 수 없으며, 명령이 그렇게 알려 줍니다.

**TUI에서는** History에서 플로우를 엽니다. 프록시가 아직 그 소켓을 쥐고 있으면 FLOWS 행의 `WS` 옆에 `●`이, 상세 화면 아래 줄에 열린 시간과 함께 `● open`이 보이고, `Space` → **Inject frame…**이 양식을 엽니다. 방향(기본값 클라이언트 → 서버), opcode(`text`, `binary`, `ping`, `pong`, `close`), 한 줄 페이로드를 받으며, `binary`와 `close` 프레임의 페이로드는 16진수로 읽습니다(`48656c6c6f`, 옥텟 사이 공백이나 `:` 허용). `close` 페이로드는 상태 코드로 시작하며, 1000은 `03e8`입니다. `↵`로 주입하고 `esc`로 취소합니다. 결과는 상태 줄에 뜨고, 프레임은 MESSAGES 창에 `⇢ … [injected]`(서버 → 클라이언트는 `⇠`)로 표시됩니다. 닫힌 소켓이나 HTTP/2 소켓에는 이 항목이 나오지 않습니다.

- **`out`은 클라이언트 → 서버**(기본값)이며 새 키로 마스킹하고, **`in`은 서버 → 클라이언트**이며 마스킹하지 않습니다. RFC 6455가 요구하는 대로입니다. 프레임은 지정한 종류(`text`, `binary`, `ping`, `pong`, `close`)의 완결된 프레임 하나(FIN 설정)입니다.
- **바이트는 입력한 그대로입니다.** `$ENV`나 `$BIND` 확장도, Match & Replace도 없고, 홀드를 거치지 않으므로 그 방향에서 Intercept가 붙잡고 있는 메시지보다 **먼저** 나갑니다.
- **데이터 프레임은 메시지 경계를 기다립니다.** 그 방향의 피어가 조각난 메시지를 보내는 중이면, 다른 메시지 안에 끼운 데이터 프레임은 스트림을 깨뜨리므로 마지막 조각을 최대 5초 기다립니다. 그래도 끝나지 않으면 거부되고 아무것도 쓰지 않습니다. `ping`, `pong`, `close`는 프로토콜이 조각 사이에도 허용하므로 바로 들어갑니다. 경계를 기다리는 데이터 프레임은 방향마다 하나뿐이고, 두 번째는 바로 거부됩니다. 어느 방향으로든 `close`가 나간 뒤에는(어느 피어가 보냈든, 직접 주입했든) 그 뒤에 아무것도 올 수 없으므로 그 방향의 데이터 프레임은 거부됩니다.
- **피어가 읽기를 멈추면 소켓이 닫힙니다.** 소켓이 5초 동안 프레임을 한 바이트도 받아 가지 않으면 쓰기를 포기합니다. 프레임 일부가 이미 와이어에 나갔을 수 있고 그 뒤의 바이트는 해석되지 않으므로, gori는 소켓을 닫고 닫았다는 사실을 기록합니다. 한도는 멈춘 구간마다 적용되므로, 느리게라도 계속 읽는 피어는 끊기지 않습니다.
- **기록이 남습니다.** 프레임은 주입된 것으로 표시되어 플로우의 메시지에 들어갑니다. History의 MESSAGES 창과 `gori run history show`에서는 `[injected]`, MCP `get_flow`에서는 `origin: "gori"`와 `injected: true`, HAR export에서는 `_origin`입니다.
- **액티브 요청입니다.** CLI와 MCP에서는 스코프가 플로우의 호스트에 적용됩니다(`--allow-unscoped` / `allow_unscoped:true`로 면제). TUI에서는 Repeater 전송과 마찬가지로 스코프를 확인하지 않습니다. sandbox는 모든 표면에서 거부하며, 프레임마다 프로젝트 요청 예산을 씁니다.
- **HTTP/1.1 소켓 전용입니다.** HTTP/2 위의 RFC 8441 소켓은 그 이유를 밝히며 거부되고, 소켓이 이미 닫힌 플로우도 거부됩니다.

### HTTP/2 위의 WebSocket {#websocket-http2}

오리진이 `SETTINGS_ENABLE_CONNECT_PROTOCOL`을 광고하면 요즘 브라우저는 HTTP/1.1 `Upgrade:` 핸드셰이크 대신 RFC 8441의 확장 `CONNECT`로 WebSocket을 엽니다. 기본값에서 gori는 그 광고를 바꾸지 않고 중계하므로 클라이언트는 이 경로를 쓸 수 있고, 쓰면 gori가 그 소켓을 읽습니다. RFC 8441은 핸드셰이크만 대체하므로 프레임은 같은 RFC 6455 프레임이며 같은 코덱이 읽습니다.

**캡처와 재전송은 HTTP/1.1과 같습니다.** 트랜스크립트는 History의 MESSAGES 패널, `gori run history show`, MCP `get_flow` 도구, HAR export에 HTTP/1.1 소켓과 같이 나타나며, Repeater의 `^R`·`gori run repeater send`·MCP `send_websocket`·Fuzzer 스윕 모두 소켓을 다시 열고 프레임을 주고받습니다. 다음 두 가지는 HTTP/1.1 전용입니다.

- **메시지 단위 인터셉트, 메시지 Match & Replace, [프레임 주입](#websocket-inject).** 둘 다 DATA 프레임을 **다른 길이로** 다시 써야 하는데, HTTP/2에서는 상대 피어의 흐름 제어 윈도우와 교착이 생깁니다. gori는 프레임이 이미 와이어에 나간 뒤 사본에서 읽으므로, 여기서는 프레임 크기를 바꾸지도 소켓에 쓰지도 않습니다. 플로우에는 어느 쪽 지원을 받았는지 밝히는 `[gori]` 안내가 남습니다.
- **연결당 상한.** gori는 하나의 HTTP/2 연결에서 확장 `CONNECT` 스트림을 동시에 최대 8개까지 읽습니다. 그 이상은 트랜스크립트 없이 바이트 단위로만 중계되고, 해당 안내에 그 사실이 남습니다. 브라우저는 오리진당 소켓을 몇 개만 열므로 평소 작업에서는 이 상한에 닿지 않습니다.

**이 기능들이 필요하면 소켓을 HTTP/2 밖으로 옮기세요.** [`network.strip_extended_connect`](/ko/reference/config/#strip-extended-connect)를 켜면 gori는 오리진의 `SETTINGS_ENABLE_CONNECT_PROTOCOL`을 클라이언트에 넘기지 않습니다. 확장 `CONNECT`를 제안받은 적 없는 브라우저는 HTTP/1.1 `Upgrade`로 WebSocket을 열고, 거기서는 메시지 단위 인터셉트, Match & Replace, 프레임 주입이 모두 동작합니다. 나머지 트래픽은 계속 HTTP/2입니다. 켠 뒤에 열린 연결부터 적용되며, gori가 제안을 넘기지 않은 오리진으로 가는 HTTP/1.1 업그레이드에는 설정 이름을 밝히는 안내가 남습니다.

**재전송은 캡처와 같은 방식으로 소켓을 다시 엽니다.** RFC 8441 플로우로 Repeater를 시드하면 WebSocket 탭이 열립니다. gori는 HTTP/2로 다이얼하고(ALPN `h2`, 평문 대상이면 h2c prior knowledge), 오리진의 `SETTINGS_ENABLE_CONNECT_PROTOCOL`을 기다린 뒤, `:protocol websocket`과 캡처의 `:path`·`:authority`·헤더를 실은 `:method CONNECT`를 보내고, HTTP/2에는 존재하지 않는 `101`이 아니라 `2xx`를 소켓이 열린 신호로 판정합니다. 그 뒤부터는 HTTP/1.1 경로와 같은 엔진이 같은 메시지 스크립트, 마스킹, 프레임 모양, 상한, 트랜스크립트로 동작합니다. 확장 제안은 기본적으로 제거합니다. 스크립트 송신은 `--ws-deflate` / `ws_deflate:true`로 [메시지별 독립 압축](/guide/repeater-and-fuzzer/)을 선택할 수 있습니다. 요청 패널에 보이는 `X-Gori-Protocol: websocket` 줄이 그 `:protocol` 유사 헤더이고, 다른 헤더처럼 편집할 수 있습니다.

gori는 다섯 가지 경우를 보고합니다. `SETTINGS_ENABLE_CONNECT_PROTOCOL`을 광고하지 않는 오리진은 빈 트랜스크립트가 아니라 그 설정을 지목하는 거부로 끝납니다. RFC 8441 §3이 그 광고 없이 확장 `CONNECT`를 보내는 것을 금지하기 때문입니다. `2xx`가 아닌 응답은 오리진의 헤드를 그대로 실은 거부입니다. 세션 중간의 `RST_STREAM`이나 `GOAWAY`는 이미 주고받은 프레임을 유지하고 피어가 밝힌 에러 코드를 결과 note에 덧붙입니다. 이런 탭의 `--http`/`^V` 전환은 정지점이 셋이 아니라 둘입니다(WebSocket, 또는 그 `CONNECT`를 평범한 HTTP/2 요청으로). 이 바이트에는 HTTP/1.1 형태가 없기 때문입니다. `keep_sec_websocket_key`는 여기서 보존할 대상이 없으며(RFC 8441에는 `Sec-WebSocket-Key`가 없습니다), 결과가 그 사실을 알려 줍니다.

**필터로 찾을 수 있습니다.** PROTO 열은 `WSS`로 표시되고, `proto:ws`는 RFC 8441 소켓을 HTTP/1.1 소켓과 함께 돌려줍니다. gori가 확장 `CONNECT`의 `:protocol` 토큰을 캡처 시점에 플로우에 기록하기 때문입니다. `proto:wss`는 TLS 쪽만 잡습니다. `connect-udp`(RFC 9298)나 `connect-ip`(RFC 9484)를 실은 확장 `CONNECT`는 RFC 6455 프레이밍이 아니므로 잡히지 않습니다. 오리진이 *거절한* 핸드셰이크는 소켓이 열린 적이 없으므로, 거절된 HTTP/1.1 핸드셰이크처럼 평범한 실패 요청입니다. 이전 버전의 gori가 캡처한 플로우는 분류되지 않은 채로 남습니다. 라벨이 필요하면 다시 캡처하세요.

### `.proto` 없는 protobuf {#protobuf}

gori는 gRPC 페이로드를 protobuf 와이어 포맷만으로 디코드합니다. 필드 *이름*과 선언된 타입은 `.proto`에 있는데 이 디코더는 읽지 않으므로, 번호가 붙은 필드와 그 와이어 타입(varint, fixed32/fixed64, length-delimited 페이로드)이 바이트가 중첩된 깊이만큼 중첩되어 나옵니다.

**모호한 필드는 가능한 해석을 모두 보여 줍니다.** 스키마가 없으면 length-delimited 필드는 동시에 여러 가지일 수 있습니다. 항상 원시 바이트이고, 페이로드가 올바른 UTF-8이면 문자열이며, 페이로드가 깨끗하게 파싱되면 중첩 메시지입니다. gori는 성립하는 해석을 전부 보여 주고, 그중 어느 것도 확정이 아니라는 한 줄 안내를 붙입니다.

**압축된 메시지는 먼저 풀립니다.** gRPC 프레임의 `0x01` 플래그가 페이로드가 압축되었음을 알리고, 스트림의 `grpc-encoding`이 코덱 이름을 담습니다. `gzip`, `deflate`, `identity`라면 gori가 메시지를 풀어 다른 메시지와 똑같이 디코딩하고, 메시지 헤더에 그 사실을 적습니다(`(gzip, inflated 120b)`, JSON에서는 `encoding` / `inflated_size`). 푸는 것은 보기용일 뿐입니다. 저장되고 재전송되는 것은 캡처된 바이트입니다. 4 MiB를 넘게 풀리는 메시지는 압축 폭탄으로 거부합니다. 본문 하나가 모든 메시지를 합쳐 풀 수 있는 양은 16 MiB까지이고, 나머지는 바이트로 남습니다.

다음 두 페이로드는 모든 표면에서 hex로 남습니다.

- **gori가 풀 수 없는 압축 메시지.** 알 수 없는 코덱(`snappy`, `zstd` 등), `grpc-encoding`이 아예 없는 경우, 손상되었거나 너무 큰 스트림입니다. 그 프레임은 이유를 밝히는 안내와 함께 바이트로 표시됩니다.
- **grpc-web 트레일러 프레임.** 이 페이로드는 protobuf가 아니라 ASCII 헤더 줄입니다.

트리는 모든 표면에서 제공됩니다. TUI의 History와 Repeater 패널(`p`로 트리와 바이트 미리보기를 전환하고, `^X`는 바이트 단위 덤프를 보여 줍니다), `gori run history show --format json`(`grpc_messages[].protobuf` 필드), MCP `get_flow` 도구(`request_grpc_messages` / `response_grpc_messages` 필드)입니다. 잘렸거나 악의적인 메시지는 파싱되는 데까지 디코드된 뒤 거부되는 대신 `complete: false`로 표시됩니다. 어느 쪽이든 원본 옥텟에는 계속 접근할 수 있습니다.

### `.proto`가 있을 때 {#proto-schema}

스키마가 *있으면* gori가 사용합니다. 프로젝트에 **디스크립터 셋**(`protoc`이 내보내는 바이너리 산출물)을 지정하면, 같은 패널이 번호 대신 이름과 타입이 붙은 필드를 그립니다.

```
protoc --descriptor_set_out=api.desc --include_imports -I. api.proto
```

경로는 **Project → Project settings → Proto schema**에서 지정합니다. `.desc` 파일 하나여도 되고, 그런 파일들이 든 디렉터리(`.desc`, `.pb`, `.protoset`, `.fds`, `.bin`)여도 됩니다. 비워 두면 `~/.gori/protos/`에 있는 디스크립터 셋을 전부 읽으므로, 거기 둔 파일은 경로를 따로 지정하지 않은 모든 프로젝트에 적용됩니다. 그 행은 무엇이 로드됐는지(`2 files · 41 messages · 12 rpcs`), 아무것도 로드되지 않았다면 그 이유를 보여 줍니다. `.proto`는 한 대상의 API를 기술하므로 프로젝트 단위 설정입니다.

디스크립터 셋 자체가 protobuf라서 gori는 자기 디코더로 파싱하며, 런타임에 `protoc`이 필요 없습니다. gori는 `.proto` 소스 파일을 읽지 **않습니다**. 소스를 지정하면 위 명령과 함께 그렇게 안내합니다.

**경로가 곧 바인딩입니다.** gRPC 요청은 `/package.Service/Method`로 가고, 디스크립터 셋은 그 경로를 rpc의 입력·출력 메시지 타입으로 바로 매핑합니다. 요청 패널은 입력 메시지로, 응답 패널은 출력 메시지로 읽히며, 플로우마다 설정할 것이 없습니다. 트리 위 한 줄 안내에 어떤 rpc와 어떤 메시지로 해석됐는지 나옵니다.

**스키마는 바이트 위의 렌즈일 뿐, 바이트를 대체하지 않습니다**(P7). 실제로는 이렇습니다.

- **스키마에 없는 필드 번호도 보여 줍니다.** 스키마가 없을 때처럼 맞는 해석을 전부 `(undeclared)` 아래에 그립니다.
- **선언과 어긋나는 와이어 타입은 불일치로 보고합니다.** 행에 스키마가 선언한 것과 실제로 도착한 것이 함께 적히고, 그 아래에 원본 해석이 그려집니다. 번호를 바꾸지 않고 필드 타입을 바꾼 서버가 원인일 수도, 오래된 `.desc`가 원인일 수도 있습니다.
- **원본 트리는 사라지지 않습니다.** `gori run history show --format json`과 MCP `get_flow`는 원본 `protobuf` 트리를 바꾸지 않고 내보내며 그 옆에 `schema`를 더합니다. `^X`는 바이트 단위 덤프를 줍니다.

이름이 없는 enum 값이나 셋에 없는 메시지 타입 같은 스키마의 빈틈에는 스키마가 불완전하다는 안내가 붙습니다. 바이트와의 충돌로 보고되지는 않습니다. 디스크립터 셋을 로드하지 않았다면 모든 표면은 스키마가 없을 때와 같이 렌더됩니다.

**필드를 편집합니다.** 스키마가 로드되면 Repeater의 gRPC 탭에 같은 페이로드를 보는 두 번째 편집기가 생깁니다. `␣Pf`(요청 카드의 ` FIELDS ` 칩)가 메시지를 이름과 타입이 붙은 행으로 나열하고, 행에서 `↵`를 누르면 값 입력 칸이 열립니다. 값을 입력해 적용하면 gori는 그 필드만 다시 인코딩하고 메시지의 나머지 바이트는 캡처에서 복사합니다. 와이어는 어떤 필드가 varint라는 것만 알려 줍니다. 그 필드가 `int32`(부호 확장)인지 `bool`인지 `enum`인지 zigzag `sint32`인지는 선언이 알려 주며, `-3`은 넷 각각에서 서로 다른 옥텟입니다. `bytes`는 hex로, enum은 값 이름으로, packed 런은 쉼표로 구분한 목록으로 편집합니다. 값을 바꾸지 않고 적용하면 캡처가 바이트 그대로 돌아옵니다. `^X`처럼 유니어리 호출에만 적용됩니다. 메시지가 0개거나 여러 개인 본문에는 편집할 단일 페이로드가 없기 때문입니다. 중첩 메시지는 그 안의 필드 단위로 편집할 수 있고, 메시지 자체의 행은 편집 대상이 아닙니다.

**캡처에 없던 필드를 추가합니다.** proto3는 기본값인 필드를 와이어에 싣지 않으므로 `is_admin: false`나 설정되지 않은 `role`에는 편집할 행이 없습니다. `Ctrl-P` → **Edit gRPC message as JSON**은 메시지 전체를 proto3 JSON으로 `$EDITOR`에 엽니다. 필드 이름은 선언된 그대로이고 `isAdmin` 표기도 읽습니다. 저장하면 gori가 다시 인코딩합니다. 캡처에 없던 키는 그 필드를 추가하고, 지운 키는 그 필드를 없애며, 그대로 둔 필드는 JSON이 보여 줄 수 없는 필드(선언되지 않은 번호, 스키마와 어긋나는 와이어 타입)까지 캡처된 바이트를 유지합니다. 모르는 키나 필드 타입에 맞지 않는 값은 버려지지 않고 이유와 함께 거부되며, 다음에 열면 고칠 수 있게 입력한 텍스트가 돌아옵니다. proto3 JSON처럼 `bytes`는 base64, 64비트 정수는 문자열입니다. `Ctrl-P` → **Add gRPC field**는 `path=value`로 필드 하나를 설정하거나 추가합니다. 선언된 이름(`role=ROLE_ADMIN`, `profile.age=30`)이나 필드 번호를 쓰며, 번호는 스키마가 없어도 됩니다(`7:varint=1`. `:` 뒤의 타입은 `varint`, `i32`, `i64`, `string`, hex로 쓰는 `bytes`, 또는 `sint32` 같은 `.proto` 스칼라입니다). `-path`만 쓰면(`-role`, `-profile.tags`, `-7`) 그 필드를 전부 지우므로 필드를 생략한 경우도 테스트할 수 있습니다. 메시지에 없는 필드는 거부됩니다. 둘 다 압축된 메시지는 다시 압축합니다. 헤드리스에서는 `gori run repeater send`, `gori run repeater <flow-id>`, `gori run send`의 `--grpc-field PATH=VALUE`(반복 가능)와 MCP `send_request{grpc_fields}`가 같은 함수로 같은 스펙을 적용하고, 편집된 메시지에 맞춰 길이 접두사를 다시 계산합니다.

**입력할 수 없는 행에는 그 이유가 표시됩니다.** `(undeclared)` 필드 번호와, 스키마와 어긋나는 와이어 타입은 둘 다 읽기 전용으로 남고 원본 해석을 유지합니다. 어떤 타입*으로* 편집할지 정할 수 없기 때문입니다. 그 옥텟을 바꾸거나 스키마상 불가능한 값을 보내려면 `^X`를 쓰세요. 편집된 메시지 앞의 5바이트 길이 접두사는 hex 편집 때처럼 `␣Pr:FRAME` 토글로 정합니다.

**대상에게 직접 물어볼 수도 있습니다.** gRPC **서버 리플렉션**에 응답하는 서버는 이미 디스크립터를 갖고 있습니다. `gori run grpc reflect https://api.test:443`이 디스크립터를 받아와 프로젝트에 캐시하고, 에이전트는 MCP `grpc_reflect`로 같은 일을 합니다. TUI에서는 캡처된 플로우에서 실행합니다. 팔레트(`Ctrl-P`)의 **gRPC: reflect schema**이며, 그 행의 호스트를 대상으로 합니다. `grpc.reflection.v1`을 먼저, `v1alpha`를 그다음으로 시도합니다(실제 배포된 서버 대부분은 아직 v1alpha입니다). 둘 다 응답하지 않으면 gori가 그렇다고 알려 줍니다. 서비스 목록 → 각 서비스를 선언한 파일 → 그 파일들의 import 순으로, 그래프가 닫힐 때까지 따라갑니다.

결과는 같은 렌즈입니다. `Schema` 하나, 같은 `/package.Service/Method` 바인딩, 같은 렌더러와 필드 편집기를 씁니다. Proto schema 행에는 각각의 출처가 표시됩니다(`1 file · reflection https://api.test:443 · 41 messages · 12 rpcs`). 두 출처가 어긋나는 디스크립터 셋은 `redefined`로 집계되며, 대상 쪽 버전이 우선합니다.

이것은 **아웃바운드 요청**입니다. 요청했을 때만 실행되고 캡처·플로우 열기·프로젝트 열기에서는 실행되지 않습니다(P4). 다른 모든 능동 전송과 같은 스코프 관문을 지나므로, 스코프 밖이거나 스코프가 없는 대상은 연결이 열리기 전에 거절됩니다(`--allow-unscoped` / `allow_unscoped:true`는 사전 검사만 면제하고, Sandbox는 면제하지 않습니다). 스스로 다시 가져오는 일도 없습니다. `gori run grpc schema`로 캐시된 것을 보고, `gori run grpc forget <target>`으로 하나를 지웁니다.

### Connect {#connect}

[Connect](https://connectrpc.com/docs/protocol)는 gRPC의 스키마·상태 모델을 HTTP/1.1이나 HTTP/2 위의 평범한 HTTP로 옮긴 프로토콜이고, gori는 gRPC를 읽는 모든 곳에서 Connect도 읽습니다.

- **스트림**(`application/connect+proto` 또는 `+json`)은 gRPC와 같은 5바이트 봉투를 쓰므로 같은 방식으로 프레임이 풀립니다. `0x01` 플래그가 붙은 메시지는 스트림의 `connect-content-encoding`으로 압축이 풀립니다. `0x02` end-stream 메시지는 JSON으로 보여 줍니다(TUI에서는 `end-stream`, JSON에서는 `end_stream: true`와 `json` 문자열). PROTO 컬럼에는 `GRPC`로 표시되고 `proto:grpc`로 찾을 수 있습니다.
- **유니어리 호출**(`application/proto` 또는 `application/json`, 평범한 본문)은 요청의 `connect-protocol-version` 헤더로만 Connect임을 알 수 있습니다. protobuf 본문은 `content-encoding`을 푼 뒤 봉투 없이 메시지 하나로 디코딩되고, `.proto` 렌즈도 gRPC와 똑같이 적용됩니다. JSON 본문은 이미 읽을 수 있으므로 protobuf 뷰를 만들지 않습니다. 헤더가 없는 평범한 `application/json` 요청은 Connect가 아닙니다. 이 헤더를 기록하는 행 컬럼이 없어서, PROTO 컬럼은 유니어리 호출을 `HTTP`로 표시합니다.

**결과를 보여 줍니다.** Connect 오류는 JSON 본문이 `{code, message, details}`인 200이 아닌 응답(유니어리)이거나, end-stream 메시지의 `error`(스트리밍)입니다. `gori run history show --format json`과 MCP `get_flow`는 둘 다 Connect 플로우에 `connect` 객체를 붙입니다. `streaming`이 들어가고, 스트림이면 `end_stream`도 들어가며(캡처가 end-stream 메시지까지 닿지 못했다면 `false`), 호출이 실패했다면 `code`(`permission_denied`처럼 오리진이 쓴 그대로)와 `message`도 들어갑니다. Probe는 Connect 서비스를 `tech_grpc`로 식별합니다.

Repeater의 gRPC 탭과 필드 편집기, gRPC 필드 퍼징과 리프레이밍은 아직 gRPC 프레이밍이 필요하므로, Connect 플로우는 Repeater에서 평범한 HTTP 요청으로 열립니다. 메시지를 쿼리 문자열에 담아 `GET`으로 보내는 유니어리 호출(`?connect=v1&encoding=…&message=…`)도 아직 인식하지 않습니다.

### MessagePack과 CBOR {#binary-documents}

`Content-Type`이 `application/msgpack` 또는 `application/cbor`(`+msgpack` / `+cbor` 접미사 포함)인 본문은 상세 패널에서 JSON으로 렌더됩니다. 다른 본문을 정렬할 때와 같은 `p` 토글을 씁니다. 이 처리가 없으면 이런 본문은 바이너리 자리표시자와 hex 뷰로 넘어갑니다. 두 형식 모두 정수 `0`을 NUL 바이트로 인코딩하기 때문에, 실제 본문은 거의 전부 바이너리 감지에 먼저 걸립니다.

**여기서 JSON은 투영이지 재인코딩이 아닙니다.** 두 형식에는 JSON으로 표현할 수 없는 값이 있는데, 이런 값은 전부 *이름을 달아* 돌려줍니다. 바이트 문자열은 `{"$bin": "…"}`, MessagePack 확장은 `{"$ext": "…", "$ext_type": n}`, CBOR 태그는 `{"$tag": n, "value": …}`(`$bignum`과 `$time`은 원래 값 옆에 놓입니다), 유효하지 않은 UTF-8 텍스트는 `{"$str_invalid_utf8": "…"}`, JSON 숫자로는 정확하지 않은 정수는 10진 문자열입니다.

한 가지 모호함은 남아 있습니다. 문서의 맵 키가 실제로 `$bin`이나 `$tag`이면 래퍼와 같은 모양으로 렌더됩니다. 문제가 될 때는 `^X`로 바이트를 확인하세요.

투영 결과가 보낼 내용을 덮어쓰는 일은 없습니다. Repeater 에디터에서 msgpack 요청 본문을 정렬하려 하면 거절합니다. 값 도중에 끝난 문서는 읽은 데까지 렌더하고 패널 노트에 그렇다고 밝히며, 캡처 상한에 잘린 본문이 보통 이렇게 됩니다. `^X`로 언제든 바이트를 볼 수 있고, 같은 렌더링이 `gori run show --format json`과 MCP `get_flow`에 `binary_documents[]`로 들어갑니다.

이 두 형식은 content type만으로 디스패치합니다. `application/octet-stream`으로 표시된 본문은 어느 리더에도 넘기지 않습니다. 스키마 없는 리더는 어떤 바이트로도 *무언가*를 만들어 내기 때문입니다. 라벨 없는 본문은 Decoder 탭(`msgpack-decode`, `cbor-decode`)에서 보세요. 바로 아래 네 리더는 마커로 디스패치합니다.

**DNS-over-HTTPS 본문도 같은 방식으로 렌더됩니다.** `application/dns-message`는 헤더 플래그, 질의, 그리고 각 레코드의 타입·TTL·데이터를 보여 줍니다. `A`, `AAAA`, `NS`, `CNAME`, `PTR`, `MX`, `SOA`, `TXT`, `SVCB` / `HTTPS` 레코드를 읽고, 그 밖의 타입은 데이터를 `{"$bin": "…"}`로 둡니다. `HTTPS` 레코드의 `alpn`은 응답 헤더 없이 클라이언트가 HTTP/3 경로를 넘겨받는 자리입니다. 온전한 DNS 메시지 하나가 아닌 본문은 hex 뷰로 넘어갑니다.

### 네이티브 직렬화: Java, ViewState, PHP, pickle {#serialized-objects}

gori는 쿠키 속의 `AC ED 00 05`, 히든 필드 속의 `/wE…`, 파라미터 속의 `O:8:"stdClass":…` 같은 직렬화 객체를 *탐지*합니다(패시브 `serialized_object` 규칙이 역직렬화 공격면을 가리킵니다). 리더 네 개가 MessagePack·CBOR과 같은 이름 붙은 트리 투영으로 안에 든 내용을 보여 줍니다.

| 형식 | 마커 | 투영이 보여주는 것 |
|---|---|---|
| Java serialized | `AC ED 00 05`(base64 `rO0AB…`) | 인스턴스마다 `{"$object": …}`와 선언된 필드, 컬렉션이 원소를 담아 두는 `writeObject` annotation, 가젯 체인의 끝에 오는 동적 프록시 `$Proxy(…)` |
| ASP.NET ViewState | `FF 01`(base64 `/wE…`) | `ObjectStateFormatter` 토큰 트리와 MAC 유무. `"mac": false` 자체가 발견입니다 |
| PHP `serialize()` | `O:<len>:"Class":…` / `a:<n>:{…}` | `{"$class": …}`, private·protected 프로퍼티 이름은 망글링을 풀고 가시성은 `$private` / `$protected`로 옆에 남깁니다 |
| Python pickle | `\x80` `PROTO` | `pickletools` 방식의 opcode 디스어셈블리와, 스트림이 이름을 대는 모든 호출 대상 |

**pickle은 디스어셈블할 뿐, 실행하지 않습니다.** 적대적인 바이트를 unpickle하는 것은 원격 코드 실행입니다(`GLOBAL`이 호출 대상을 지목하고 `REDUCE`가 그것을 호출합니다). 그래서 리더는 opcode 스트림을 따라가며 보고만 합니다. 디스어셈블리 끝의 `globals`가 스트림이 언급한 모든 호출 대상을 모으고 `reduce`가 호출 횟수를 셉니다. 대개 이 둘이 발견 내용입니다.

**역참조는 펼치지 않고 그대로 내보냅니다.** Java의 `TC_REFERENCE`와 PHP의 `r:` / `R:`는 스트림에 이미 있는 값을 가리키며, 각각 `{"$ref": n}`으로 돌아옵니다. 하나를 펼치면 작은 blob이 지수적으로 부풀 수 있습니다. pickle 리더는 트리를 세우지 않고 디스어셈블하므로, memo가 같은 공유를 해도 이 마커는 달지 않습니다. `BINGET`은 memo 키를 인자로 가진 opcode 레코드로 남습니다.

**읽기 전용이며, 형식을 해석할 수 있는 데까지만 보여 줍니다.** 어떤 것도 다시 인코딩하지 않습니다. 편집한 Java·.NET 그래프를 gori가 다시 써 주지 않고, 가젯 체인 *생성*은 `ysoserial` 같은 도구 밖의 단계입니다. ViewState의 `Token_BinarySerialized` 페이로드는 또 다른 형식인 `BinaryFormatter` 그래프라서, 레코드 헤더만 식별해 바이트에 이름을 붙여 돌려줍니다. 암호화가 해법이므로, 암호화된 ViewState(`/wE`로 시작하지 않는 base64)는 패시브 규칙처럼 건드리지 않습니다.

이 네 형식은 고유한 content type이 없으므로 바이트의 마커로 디스패치합니다. Java 스트림은 `application/octet-stream`으로, 직렬화된 PHP 값은 `text/plain`으로 도착합니다. 모든 마커는 키워드가 아니라 구조적인 접두사이고, 그러고도 렌더링이 본문 끝까지 닿아야 패널에 나옵니다. protocol 0 pickle은 헤더가 없고 opcode가 출력 가능한 ASCII라서 일반 텍스트도 그럴듯한 결과로 디스어셈블되므로, 스니핑에서 거절합니다. Decoder 탭의 `pickle-disasm`은 그것도 읽습니다. ViewState도 본문이 아니라 `<input value=…>` 안에 있으므로 대개 Decoder 탭에서 보게 됩니다.

와이어 프로토콜 외에도 gori는 흔히 쓰이는 페이로드를 인라인으로 디코드합니다.

- **JWT**: `Authorization`, 쿠키, URL, 본문에서 헤더와 페이로드를 디코드합니다(서명은 표시되지만 검증하지 않습니다).
- **SAML**: `SAMLRequest` / `SAMLResponse`의 base64(리다이렉트 바인딩이면 DEFLATE도)를 디코드합니다.
- **GraphQL**: 실제 API가 노출하는 모든 형태에서 `query`, `operationName`, `variables`를 파싱합니다. POST JSON 본문, GET `?query=`, `query=…&variables=…` urlencoded 본문, 배치 배열, persisted query(`extensions.persistedQuery`, 문서가 없습니다), multipart 업로드 뮤테이션, `Content-Type: application/graphql` 원문 문서를 다룹니다. GraphQL을 담고 있지만 파싱되지 않는 요청도 패널을 유지하고 *이유*를 보여 줍니다. 구독(subscription)도 디코드합니다. 캡처된 소켓의 `graphql-transport-ws` 또는 구형 `subscriptions-transport-ws` 프레임도 같은 GRAPHQL 패널로 디코드되며, 판정 기준은 서브프로토콜이 프레임 `type`을 뭐라고 부르는지가 아니라 payload가 GraphQL 봉투인지입니다.
- **실시간 프레이밍**: 소켓 *안에* 실려 다니는 봉투(**Socket.IO / Engine.IO** `42["chat",{…}]`, **SignalR** `0x1e`로 구분되는 허브 레코드, **STOMP**, **SockJS**, **Action Cable**)를 프레이밍 이름을 단 패널로 디코드합니다. 프레임마다 한 줄씩, 봉투에서 꺼낸 이벤트 이름, 허브 메서드, destination, 채널을 보여 줍니다. 판정은 payload로 합니다. 다른 것일 수 없는 프레임이 트랜스크립트에 하나라도 있어야 그 프로토콜이 열리므로, `2`를 텍스트 프레임으로 보내는 채팅 앱이 Socket.IO로 보고되지 않습니다. 핸드셰이크의 `Sec-WebSocket-Protocol`은 힌트일 뿐이며, 하트비트뿐인 세션에서 디코더를 켤 수 있습니다. SockJS는 다른 프레이밍을 감싸므로 메시지를 벗겨 다른 디코더에 넘깁니다(`stomp via sockjs`). 원본 프레임은 MESSAGES에서 볼 수 있고, 파싱되지 않는 프레임은 원문으로 표시됩니다.
- **JSON-RPC / MCP**: 요청 본문의 JSON-RPC 2.0 호출이나 배치를, 응답이 JSON 본문 하나든 SSE 스트림(MCP Streamable HTTP 전송)이든 `id`로 응답과 짝짓습니다. RPC 패널(MCP 서버라면 이름이 `MCP`)은 호출마다 메서드, params, result 또는 error를 보여주고, MCP 호출이 가리키는 도구·프롬프트·리소스를 이름으로 꺼내며, 답이 없는 호출을 알려주고, 스트림 속 서버 쪽 알림과 요청은 따로 나열합니다. QL `rpc:tools/call`로 호출을 찾습니다.
- **LLM API 호출**: OpenAI chat completions, OpenAI responses, Anthropic messages 요청을 호스트가 아니라 본문 모양으로 알아보므로 자체 호스팅 게이트웨이도 잡힙니다. LLM 패널은 모델, 요청의 메시지 역할과 선언된 도구, 응답의 텍스트·도구 호출·종료 사유·`usage`를 보여주고, 스트리밍 응답의 델타는 스트리밍하지 않은 응답과 같은 텍스트와 도구 호출로 다시 조립합니다. QL `llm:true`로 호출을 찾고, `llm:claude`처럼 모델 계열로 좁힙니다.
- **Form 파라미터**: `application/x-www-form-urlencoded` 및 `multipart/form-data` 요청 본문과 URL 쿼리 문자열을 PARAMS 패널에서 단순한 key=value 목록으로 디코드합니다(multipart 파일 파트는 요약됩니다).

## 이 플로우는 어디서 왔나 {#flow-source}

History에는 브라우저가 한 일만 담기지 않습니다. gori의 도구도 여기에 씁니다. MCP
`send_request`는 기본으로 기록하고, Discover 크롤은 가져온 것을 저장하며, Repeater 전송은
TUI에서 기록되고(`gori run`에서는 요청 시), 퍼즈 스윕도 기록할 수 있으며, `import`는 다른
도구의 캡처를 읽어 들입니다. History를 증거로 읽을 때는 gori가 만든 요청과 클라이언트가
보낸 요청을 구별해야 합니다.

**SRC** 열로 구별합니다. `PROXY`는 클라이언트가 gori를 거쳐 보낸 트래픽입니다. `RPTR`·
`FUZZ`·`CRAWL` 등은 gori가 만든 요청이고, `IMPRT`는 파일에서 읽어 들인 것입니다. 상세 패널은
본문 아래 정보 띠에 `sent by gori — repeater (tui) #4`처럼 풀어 적어, 어느 표면에서 왔고 어느
세션이 만든 것인지까지 되짚을 수 있게 합니다. 그 띠에는 상태 코드, 프로토콜, 요청·응답 크기,
응답 시간, content type, 캡처 시각도 함께 실리며 어느 패널에서든 같은 자리에 있습니다. 패널
자체는 와이어의 바이트 그대로입니다.

[`src:`](/ko/reference/query-language/#src-provenance)로 필터링합니다.

```text
src:proxy        실제로 일어난 트래픽만 History로 읽기
src:gori         gori가 전송한 것만
-src:repeater    내가 다시 보낸 것을 뺀 전부
```

컬러 룰도 같은 항을 받으므로, `src:gori` + strip 마커를 걸어 두면 스크롤하는 동안 내 트래픽이
시각적으로 계속 분리됩니다. 이 컬럼이 생기기 전에 캡처된 플로우는 출처가 없어 `—`로 표시되며
어느 쪽에도 매칭되지 않습니다.

**Repeater 전송은 기본으로 기록됩니다.** Settings → General → *Record Repeater sends*에서 끌 수
있습니다. 이 설정은 TUI에만 적용됩니다. `gori run repeater send`는 여전히 `--record-history`가
필요하고(기본 off), MCP `send_request`는 여전히 `record_history`를 받습니다(기본 on).
WebSocket 전송, send-group, 레이스, 타이밍
분석은 기록되지 않으며, 상태줄이 한 번 그렇게 알려 줍니다.

## History 필터링 {#filtering-history}

History는 gori의 [쿼리 언어](/ko/reference/query-language/)로 검색할 수 있습니다. 몇 가지 예시입니다.

```text
status:5xx                  오류로 끝난 플로우
host:api.example.com        호스트 하나
method:POST body:password   "password"가 들어간 POST 요청
dur:>500                    500 ms보다 느린 응답
path~/admin/                정규식에 매칭되는 경로
```

History 필터 바에 쿼리를 입력하거나, 헤드리스로 실행하세요.

```bash
gori run history -q 'status:5xx host:api.example.com'
```

## 뷰 (`v`) {#views}

**뷰(view)**는 목록을 좁히는 이름 붙은 쿼리입니다. `v`를 눌러 하나를 고르면, 그 뒤로 다른 필터를 입력하는 동안에도 계속 좁혀 줍니다. 뷰는 필터 바에 입력한 내용 *위에* AND로 얹힙니다. `s` 스코프 렌즈와 같은 방식이라, `/ status:5xx`는 뷰를 지우는 대신 뷰 안에서 다시 좁힙니다. 필터 줄에는 `v:name` 칩이 표시됩니다. 옆의 `⌁follow`·`s scope` 칩과 같이 소문자로 그려지고, 줄에 비해 이름이 긴 뷰는 줄여서 씁니다(`History + Repeater`는 `v:history+repeater`). 이름으로 쓰이는 곳(피커, `gori run views`, `--view`, MCP)에서는 원래 이름을 유지하고, `--view`는 대소문자를 가리지 않아 `--view history`로 `History`를 찾습니다.

모든 프로젝트에 일곱 개가 기본으로 들어 있고, 축은 두 가지입니다. **출처** 뷰는 대상에 대한 증거와 gori가 한 일을 나눕니다. **프로토콜** 뷰는 어떤 종류의 대화를 읽을지 고릅니다.

| 뷰 | 의미 |
|------|-------|
| **All** | 전부 |
| **History** | `src:proxy`. 클라이언트가 gori를 통해 보낸 트래픽만 |
| **History + Repeater** | `src:proxy OR src:repeater`. 거기에 내가 다시 보낸 요청까지. **기본값** |
| **WebSocket** | `proto:ws`. 평문과 TLS 소켓 모두 |
| **gRPC** | `proto:grpc` |
| **SSE** | `proto:sse`. 서버 전송 이벤트 스트림 |
| **Errors** | `status:>=400` |

두 축은 미리 합쳐 두지 않았습니다. 조합하려면 `History + Repeater`를 고르고 `proto:ws`를 입력하세요. 교집합이 나옵니다.

**새 프로젝트는 `All`이 아니라 `History + Repeater`로 열립니다.** gori의 크롤러·퍼저·임포터가 쓴 플로우는 대상에 대한 증거가 아니므로 기본값에서 빠집니다. Repeater 전송은 포함되므로, 재전송한 응답을 캡처된 응답 옆에서 읽을 수 있습니다. 예외가 하나 있습니다. gori가 출처를 기록하기 전에 캡처된 프로젝트는 `All`로 열립니다. `src:`가 그런 행에는 어느 쪽으로도 매칭되지 않아 평소 기본값이면 빈 목록이 되기 때문입니다.

계속 쓰고 싶은 필터를 입력했다면 피커의 **`+ Save current filter as a view…`** 행에서 이름을 붙이면 됩니다. 어디에 둘지 묻습니다.

- **Project**: 이 프로젝트에서만. `host:api.acme.test scope:in` 같은 뷰에 맞습니다.
- **Global**: 모든 프로젝트에서, `settings.json`에 저장됩니다. `src:` 계열 뷰에 맞습니다.

피커 안에서 `^E`는 뷰의 쿼리를 필터 바로 불러와 편집하게 하고(같은 이름으로 저장하면 그 뷰가 갱신됩니다), `^X`는 뷰를 지웁니다. 기본 제공 뷰는 편집도 삭제도 되지 않습니다. *다른* 스코프에 이미 있는 이름으로 저장하면 뷰를 그쪽으로 옮깁니다.

활성 뷰는 스코프 렌즈처럼 프로젝트별로 재시작 후에도 유지됩니다. 켜 둔 뷰를 다른 gori가 지웠다면 History가 **All**로 돌아가고 그 사실을 알려 줍니다.

뷰는 프로젝트에 저장되며, 세 표면 모두가 읽습니다.

```bash
gori run views                                   # 활성 뷰가 표시된 목록
gori run views add 'acme errors' -q 'host:api.acme.test status:5xx'
gori run views add 'proxied' -q 'src:proxy' --scope global
gori run views set 'acme errors' -q 'status:>=500'
gori run views scope 'acme errors' --to global   # 스코프 옮기기
gori run views rm 'acme errors'
gori run history --view 'History' -q 'status:5xx'
```

MCP에도 같은 세트가 있습니다. `list_views`, `create_view`, `update_view`, `delete_view`, `list_history`의 `view` 인자입니다.

**gori가 출처를 기록하기 전에** 캡처된 플로우에는 source가 없고, `src:`는 그런 행에 [어느 쪽으로도](/ko/reference/query-language/#src-provenance) 매칭되지 않습니다. 그래서 오래된 프로젝트에서는 트래픽이 아무리 많아도 `History` 뷰가 비어 있을 수 있습니다. 빈 화면에 그 안내가 나오며, **All**에서는 전부 볼 수 있습니다.

뷰의 쿼리는 실행할 때가 아니라 저장할 때 검사합니다. 모든 항이 버려질 쿼리는 아무것도 좁히지 못하므로 거절합니다.

### 정적 에셋 숨기기 {#hide-static}

앱을 gori로 둘러보면 API 호출마다 `.png`, `.woff2`, `.mp4` 행이 수십 개씩 붙습니다. `v` 피커의 첫 행 **`[ ] Hide static assets`**가 이런 행을 숨깁니다. 그 행에서 `↵`를 누르면 체크가 바뀌고, 쓰던 뷰는 남습니다. `s`처럼 뷰와 필터 바 위에 AND로 겹치는 별도 렌즈입니다. 숨기는 동안에는 필터 줄에 `static:hidden` 칩이 보이고, 칩을 클릭하면 다시 보입니다. 이 설정은 Target → Sitemap 트리와 공유하며, 거기서는 `Space` `Z` `s`로 켜고 끕니다. 프로젝트별로 저장되고 기본값은 꺼짐입니다.

이 렌즈는 QL 조건 `-static:true`([`static:`](/ko/reference/query-language/#fields))와 같으므로 필터나 저장한 뷰에도 쓸 수 있습니다. 이미지, 폰트, 오디오·비디오만 해당하고, 응답 Content-Type으로 판단합니다. Content-Type이 없는 응답(`304`)은 경로의 확장자를 봅니다. SVG, CSS, JavaScript, 소스맵, JSON, 압축 파일, PDF, HLS 재생목록, URL 파라미터로 가져온 이미지(`/_next/image?url=…` 같은 이미지 프록시)는 숨기지 않습니다. 성공한 응답이 아닌 것도 숨기지 않습니다. 에러, 리다이렉트, 응답을 받지 못한 플로우가 그렇습니다. 헤드리스에서는 `gori run history --hide-static`나 `gori run sitemap --hide-static`를, MCP에서는 `list_history`나 `list_sitemap`에 `hide_static`을 넘기면 됩니다. 둘 다 TUI 설정은 읽지 않습니다.

## 컬럼 (`Space` `Z` `c`) {#columns}

쿼리는 *어떤 플로우가 걸리는지*를 고릅니다. **컬럼(column)**은 *각 행에서 X의 값*을 보여 줍니다. `Space` `Z` `c`를 누르면 컬럼을 추가할 수 있습니다(`X-Request-Id`, JWT의 `sub`, rate-limit 헤더, JSON 본문 속 필드). 그러면 그 값이 목록의 모든 플로우 옆에 그려집니다.

컬럼은 **추출 디스크립터**입니다. [세션 바인딩](/ko/guide/proxy/#session-bindings)이 쓰는, 메시지에서 값을 찾는 다섯 가지 방식과 같습니다.

| 종류 | 읽는 곳 |
|------|---------|
| `header` | 이름으로 지정한 헤더 |
| `cookie` | 이름으로 지정한 쿠키. 응답에서는 `Set-Cookie`, 요청에서는 `Cookie` 헤더 |
| `jsonpath` | JSON 본문의 리프 값 (`data.id`, `$.items[0].name`) |
| `regex` | 디코드된 본문에서 캡처 그룹 1, 없으면 매치 전체 |
| `position` | 디코드된 본문의 고정 바이트 범위 |

컬럼은 **어느 쪽**을 읽을지도 함께 정합니다. 응답(기본값)이거나 **요청**입니다. 보고 싶은 id는 내 클라이언트가 보낸 것일 수도, 오리진이 되돌려 준 것일 수도 있고, 양쪽을 나란히 놓은 컬럼 두 개로 프록시가 그 값을 바꿔치기하는지 볼 수 있습니다.

편집기는 목록 카드입니다. `a` 추가, `e` 편집, `d` 삭제, `Shift-←` / `Shift-→`로 컬럼을 왼쪽/오른쪽으로 옮깁니다. 바꾸는 즉시 프로젝트에 저장되고 카드 뒤의 목록이 바로 다시 그려집니다. 디스크립터를 입력하는 동안 폼 하단 띠에 커서 아래 플로우에서 뽑히는 값이 표시됩니다.

컬럼은 오른쪽 클러스터에서 자리를 가져가며 `TYPE` / `SIZE` / `DUR`보다 우선하므로, 좁은 터미널에서는 그 칸부터 먼저 사라집니다. 아무것도 매치하지 않은 디스크립터는 빈 칸으로 그려집니다. 셀렉터나, `SRC`가 "gori도 모른다"는 뜻으로 쓰는 `—`는 표시하지 않습니다. 값은 화면에 있는 행에서만 추출되고 플로우별로 기억되므로, 5,000행짜리 창도 화면에 보이는 행만큼의 비용만 듭니다.

이 집합은 프로젝트에 저장되고, 헤드리스 표면도 같은 값을 읽습니다.

```bash
gori run ls                                     # 이 프로젝트의 컬럼을 함께 출력
gori run ls --no-columns                        # 컬럼 없는 기본 목록
gori run ls --column header:x-request-id        # 즉석 지정: 프로젝트 설정을 대체
gori run ls --column 'RID=req:header:x-request-id' --column jsonpath:data.id
gori run ls --format json --column 'T=regex:tok=(\w+)'
```

`--column` 스펙은 `[LABEL=][req|res:]kind:selector`입니다. 라벨의 기본값은 셀렉터, 쪽의 기본값은 응답입니다. `=`는 첫 `:`보다 **앞에** 올 때만 라벨 구분자이므로, `regex:token=(\w+)`는 `regex:token`이라는 컬럼이 아니라 입력한 패턴입니다. MCP의 `list_history`도 `columns` 인자로 같은 스펙을 받아 각 행에 값을 실어 보냅니다. 값이 페이지의 모든 행에 더해지므로 이쪽은 요청할 때만 동작합니다.

## 플로우 표시하기 (다중 선택) {#marking-flows}

`t`를 누르면 커서 위의 플로우를 **표시(mark)**하고 바로 다음(더 오래된) 플로우로 이동하므로, `t`를 연달아 누르면 정렬 순서와 무관하게 연속된 행이 표시됩니다. `Shift-↑` / `Shift-↓`는 시작한 지점부터 연속 범위를 확장하고, `Shift-T`는 현재 필터에 보이는 전체를 표시하며, `Esc`는 표시를 모두 해제합니다. 표시된 행은 왼쪽 여백에 굵은 막대가 붙고, 필터 줄에 `3 marked` 카운트가 실시간으로 표시됩니다.

`Shift`에서 손을 떼면 범위 선택이 끝납니다. 이어서 누른 `↑` / `↓`(또는 `PgUp` / `PgDn`, 다른 행 클릭)는 GUI 목록이 강조를 접듯 그 범위를 해제하고 커서만 옮깁니다. `t`나 `Shift-T`로 찍어 둔 표시는 남으므로, 그 사이를 `Shift` 없이 이동하며 떨어진 행들을 골라 표시할 수 있습니다. 마우스 휠은 스크롤일 뿐이라 표시를 지우지 않습니다.

표시가 있으면 스페이스 메뉴의 대상이 바뀝니다. 메뉴의 동작은 같습니다.

> 실제 대상 = **표시가 있으면 표시된 행, 없으면 커서 행**

예를 들어 `/ status:5xx` → `Shift-T` → `Space` → `d`면 모든 오류 플로우를 확인 한 번으로 삭제하고, `y`면 그 URL들을 한꺼번에 복사합니다. 메뉴 제목이 `SPACE · 3 MARKED`로 바뀌고 항목 이름도 `Delete 3 flows`, `Mine 3 flows`처럼 바뀝니다.

| 동작 | 키 | 표시된 플로우에 대해 |
|------|-----|--------------------|
| 복사 | `y` | URL 목록(한 줄에 하나) |
| 형식 지정 복사 | `Space` `Y` | urls / host 목록 / cURL / 원본 요청 / 원본 응답 / 요청+응답 쌍 |
| 삭제 | `d` 또는 `Space` `d` | 전체를 확인 한 번으로(`⇧X`는 다른 동작입니다. 프로젝트의 History 전체를 비웁니다) |
| 연결(Link…) | `Space` `L` | 한 카드에 모든 이슈와 노트(`+ New issue…` / `+ New note…` 포함)가 함께 뜹니다. 대상은 한 번만 고르거나 새로 만들고, 전체를 첨부. 이슈에 붙이면 각 교환을 변경 불가 증거로 동결까지 합니다(사본은 최대 20개, 그 이상이면 링크만) |
| 이슈 추가 | `Shift-F` | 표시된 전체를 근거로 삼는 이슈 하나 |
| Repeater / Fuzzer | `Ctrl-R` / `Shift-I` | 플로우마다 서브탭 하나(최대 20) |
| 파라미터 마이닝 | `Space` `>` `m` | 설정 팝업 한 번, 플로우마다 세션 하나(최대 20) |
| 액티브 스캔 실행 | `Space` `A` | 요청 수 추정치를 전체에 대해 합산 |
| 스코프에 호스트 추가 | `Space` `H` | 호스트 중복 제거. 2개 호스트의 12개 플로우면 규칙 2개 |
| Comparer로 보내기 | `Space` `>` `c` | 정확히 2개면 A(이전)/B(이후)에 바로 채움 |

표시는 필터나 정렬을 바꾸거나 다른 탭에 다녀와도 유지됩니다. 카운트 칩이 현재 화면에 없는 개수를 알려줍니다. 트래픽을 보내는 동작은 여전히 먼저 확인을 받고 요청마다 스코프를 검사합니다. 표시로 바뀌는 것은 요청 수뿐입니다. 몇 가지 동작(상세 보기 열기, Sequencer, 브라우저로 응답 열기, 응답 모킹)은 계속 대상 하나에만 동작하며, 표시가 있는 동안 앞의 세 가지는 메뉴 항목에 `(cursor)`가 붙습니다.

## 요청을 코드로 복사하기 {#copy-as-code}

플로우 하나에서(History, 상세 뷰의 REQUEST 패널, Repeater 탭) `Space` `Y`를 누르면 **Copy as…**가 열립니다. 그 요청을 다른 도구가 읽는 형식으로 내줍니다.

| 항목 | 클립보드에 담기는 것 |
|------|----------------------|
| URL / Headers / Body / Cookies | 각 부분만. 요청에 담을 내용이 없는 항목은 아예 나타나지 않습니다 |
| cURL | 캡처한 그대로를 보내는 실행 가능한 `curl` 명령. `..` 세그먼트가 있는 경로에는 `--path-as-is`가, `Content-Type` 없이 캡처된 본문에는 `-H 'Content-Type:'`이 붙어 curl이 어느 쪽도 고쳐 쓰지 않습니다 |
| Python | `requests` 스크립트 |
| fetch | JavaScript `fetch()` 호출 |
| Go | `net/http` 프로그램 |
| httpie | `http` 명령줄 |
| CSRF PoC | 요청을 교차 출처로 재현하는 자동 제출 HTML 폼 |
| wscat | WebSocket Repeater 탭 전용. 핸드셰이크와 out-프레임을 `wscat` 세션으로 |
| Raw request / Raw response / Req + Res pair | 와이어 바이트 그대로 |
| LLM transcript | LLM API 호출에만 나옵니다. 요청 메시지를 역할별로, 이어서 응답과 도구 호출을 보고서용 Markdown으로 복사합니다. LLM 패널에서도 되고, `gori run show --format transcript`도 같습니다 |

언어 항목은 모두 요청을 복사합니다. 응답 패널에는 더 짧은 별도 메뉴(status + headers / body / raw)가 있습니다. 출력은 `gori run show --format curl|python|fetch|go|httpie|csrf`([run show](/ko/reference/cli/#run-show))와 바이트 단위로 같습니다. Repeater 탭에서는 이 메뉴가 `¦chain`의 [`exec:` 훅](/ko/guide/scripting/)도 *실행*하므로, 복사한 명령이 그 전송을 재현합니다. 다른 패널은 요청을 그리기만 합니다.

여러 플로우를 표시하면 메뉴가 집합용 형식으로 바뀝니다. URL 목록, 호스트 목록, (20개까지) cURL, raw request, raw response, req+res 쌍입니다. 언어별 스니펫은 단일 플로우 전용입니다.

## 브라우저로 응답 열기 {#open-in-browser}

`Space` `>` `b`(**Send flow to…** → **Open response in browser**)는 페이지, 이미지, PDF처럼 터미널이 렌더링할 수 없는 응답을 엽니다. gori가 **디코딩된** 본문을 `~/.gori/preview/` 아래 파일로 쓰고, 데스크톱의 오프너(macOS는 `open`, Linux는 `xdg-open`)로 엽니다.

세 곳에서 쓸 수 있습니다.

| 위치 | 키 | 여는 대상 |
|------|-----|----------|
| History 목록 | `Space` `>` `b` | 커서 행의 응답 |
| History 상세 | `Space` `>` `b` | 열려 있는 플로우의 응답 |
| Repeater | `Space` `>` `b` | 활성 서브탭의 마지막 응답 |

**본문은 디코딩되고, 헤더는 들어가지 않습니다.** gori는 와이어 바이트를 저장하므로 저장된 응답 대부분은 gzip/br/zstd 상태입니다. `file://` URL에는 `Content-Encoding`이 없으므로, 미리보기에는 압축을 푼 문서가 들어갑니다. 파일에는 본문만 담깁니다. 헤더는 이 동작을 실행한 패널에 이미 떠 있습니다.

**확장자는 타깃이 아니라 gori가 정합니다.** 응답의 미디어 타입을 키로 하는 고정된 허용 목록에서 나옵니다(`text/html` → `.html`, `image/png` → `.png`, `application/vnd.api+json` → `.json`). 알 수 없는 타입은 전부 `.txt` 또는 `.bin`이 됩니다. 악의적인 `Content-Type`으로는 데스크톱이 무엇으로 열지를 바꿀 수 없습니다. 파일 *이름*은 플로우 id와 타임스탬프로 만들어지므로, 캡처된 바이트는 여기에도 들어가지 않습니다.

**상대 경로 리소스는 로드되지 않습니다.** gori는 `<base href>`를 주입하지 않습니다. 주입하면 페이지가 CSS와 JS를 라이브 오리진에서 가져오게 됩니다. 리소스가 상대 경로인 페이지는 스타일 없이 렌더링됩니다. 이 기능은 *응답*의 내용을 보여줍니다. *사이트*가 어떻게 생겼는지 보려면 [프록시된 브라우저](#clients-without-proxy)로 그 URL을 여세요.

**HTML은 실행됩니다.** 타깃의 페이지를 브라우저로 열면 그 자바스크립트가 실행됩니다. 타깃의 쿠키에는 접근할 수 없는 `file://` 오리진에서 실행되며, Burp의 "Show response in browser"와 같습니다. gori는 스크립트를 제거하지 않습니다. 브라우저가 실행할 문서일 때는 상태 줄이 경고하며, 이 동작에는 단일 글자 키가 없고 메뉴(`Space` `>` `b`)에만 있습니다.

미리보기 디렉터리는 gori가 관리하고, 모드는 `0700`이며, 쓸 때마다 최신 32개만 남기고 정리됩니다. `~/.gori`를 지우면 함께 사라집니다.

## Match & Replace (Rewriter 탭) {#match-replace}

**Rewriter** 탭이 Match & Replace 편집기입니다. 오가는 요청/응답을 그 자리에서 재작성하는 규칙을 관리합니다. 기본적으로 탭 바 밖에 있으니 **`0`**을 누르고 "rewriter"를 입력하거나, 커맨드 팔레트(`Ctrl-P` → **Match & Replace** 또는 **Go to Rewriter**)를 쓰거나, Preferences에서 슬롯을 주세요.

각 규칙에는 동작이 있습니다.

| 동작 | 하는 일 |
|------|---------|
| **Replace** | 헤드나 본문의 텍스트를 리터럴 부분 문자열 또는 정규식으로 찾아 치환 |
| **Add header** | `Name: value` 헤더를 추가 |
| **Set header** | 이름으로 헤더 값을 교체(없으면 추가) |
| **Remove header** | 이름으로 헤더를 제거 |
| **Short circuit**(편집기에서는 `stub`) | 원본에 접속하지 않고 규칙에 적힌 응답으로 답함 |
| **Pipe** | 명령을 (셸 없이) 실행해 매칭된 바이트를 stdin으로 넘기고, 그 stdout으로 바꿔 끼움 |
| **Set JSON field**(`json_set`) | 본문이나 WebSocket 메시지에서 JSON 경로가 가리키는 값을 설정(키가 없으면 추가) |
| **Remove JSON field**(`json_remove`) | JSON 경로가 가리키는 멤버나 배열 원소를 삭제 |

**Replace** 규칙은 요청이나 응답의 **헤드**(요청/상태 줄 + 헤더), **본문**(엔티티), 또는 **ws**(WebSocket 메시지. 아래 [WebSocket에서의 Match & Replace](#match-replace-websocket))를 대상으로 합니다. 리터럴과 정규식 중에서 고르며, 정규식 치환은 `$1`/`$2` 캡처 그룹 삽입을 지원합니다(리터럴 `$`는 `$$`). 헤더 동작은 항상 헤드에 적용되고, 헤더 이름을 대소문자 구분 없이 매칭합니다. 값이 비어 있으면 매칭된 텍스트를 삭제하거나 헤더를 제거합니다. 요청 헤드 규칙은 프록시가 전달하는 origin-form 요청 줄(`GET /path HTTP/1.1`)에 매칭됩니다. History 헤드가 absolute-form(`GET http://host/path HTTP/1.1`)으로 보이는 평문 HTTP 프록시 플로우도 마찬가지입니다.

두 **JSON** 동작은 경로로 JSON 본문이나 WebSocket 텍스트 메시지를 고치므로, 공백·키 순서·다른 깊이의 같은 이름 키 때문에 엉뚱한 필드를 건드리거나 놓치지 않습니다. `path:` 줄에는 `$.user.role`, `$["odd key"]`, `$.items[0]`, `$.items[-1]`(끝에서부터)을 쓰며, 와일드카드·`..`·필터는 거부됩니다. **Set JSON field**의 `JSON value:`는 JSON 텍스트입니다(따옴표까지 쓴 `"admin"`, `true`, `{"a":1}`). 그 밖의 값은 저장할 때 거부되고, 안의 `$ENV.NAME`/`$BIND.NAME`은 해석된 뒤 다시 검사합니다. 바뀌는 것은 그 값의 바이트뿐이고, 다른 곳의 숫자 표기·이스케이프·공백은 들어온 그대로 나갑니다. 마지막 키가 없으면 추가하고, 부모가 없거나 타입이 맞지 않거나 인덱스가 범위를 벗어나거나 본문이 JSON이 아니면(압축 포함) 메시지를 그대로 둡니다. 중복 키는 설정할 때 마지막 것을 고치고, 지울 때는 모두 지웁니다. **body**나 **ws**에만 쓰며 헤드에는 쓸 수 없습니다. `gori run rewriter add --op=json_set --target=response --find='$.isAdmin' --value=true`나 MCP `create_rule`의 `op: json_set`을 쓰세요.

어떤 규칙이든 **호스트**로 범위를 좁혀 매칭되는 트래픽에만 적용할 수 있습니다. 일반 문자열은 그 호스트와 그 서브도메인에 매칭되고(`example.com`은 `example.com`과 `api.example.com`에 매칭되지만 `xexample.com`이나 `example.com.evil.net`에는 매칭되지 않습니다), 더 넓게 잡으려면 와일드카드 `*`를 씁니다(`*.example.com`). 비워 두면 모든 호스트에 적용됩니다. 규칙은 모든 포트에서 그 호스트에 매칭되므로, 포트, 스킴, 경로가 붙은 호스트는 거부됩니다.

목록은 `a` 추가, `e`/`Enter` 편집, `t` 켜기/끄기, `d` 삭제, `Space` → `s` **Global/project**로 전역/프로젝트 전환, `Shift-J`/`Shift-K` 순서 변경(규칙은 위에서 아래로 적용), `space`로 전체 메뉴를 다룹니다. 편집기는 규칙이 최근 몇 개의 플로우에 영향을 줄지 실시간 미리보기로 보여 줍니다. 규칙은 저장 즉시 적용되고 재시작은 필요 없습니다.

더 새로운 gori가 쓴 규칙(이 빌드가 모르는 operation, target, part, match kind, short-circuit source, 또는 읽지 않는 키가 있는 규칙)은 `?` 표시와 함께 목록에 나오고, 그 행에 이 빌드가 알아보지 못한 라벨이 적히며, 발동하지 않습니다. 설정을 저장해도 그 필드는 그대로 남습니다. 이 빌드에서는 끄거나 지울 수만 있고, 켜기·편집·복제·전역/프로젝트 이동·순서 변경은 할 수 없습니다. 시도하면 상태 줄에 그 사실이 표시됩니다.

목록 아래에는 편집 가능한 **샘플** 메시지와, 그 옆에 켜져 있는 규칙을 통과시킨 결과가 나란히 놓입니다. 캡처한 요청을 붙여 넣어 규칙이 무엇을 바꾸는지 확인하세요. 샘플도 규칙과 마찬가지로 프로젝트에 저장됩니다.

History는 여전히 각 구간에 오간 바이트를 보관하고, 규칙이 바꾼 플로우는 따로 표시합니다. 그런 플로우는 SRC 열에 `RULE`로 표시되고, 상세 화면에 발동한 규칙이 나오며, 규칙이 바꾸기 전의 바이트는 **ORIGINAL** 창(클라이언트의 요청)과 **ORIGINAL RESP** 창(원본 서버의 응답)에 있습니다. 매칭됐지만 아무것도 바꾸지 않은 규칙은 기록하지 않습니다. `rewritten:true`로 찾고, 규칙 하나는 `rewritten:project/4` / `rewritten:global/3`로 찾습니다(규칙 id만으로는 두 규칙을 가리킵니다). `gori run history --format json`과 MCP에는 `rewritten`과 `rewritten_by`(가져온 프로젝트의 전역 규칙은 이 설치에서 이름을 댈 수 없어 비어 있음)가, MCP `get_flow`에는 원본이 실리며, `gori run show --original`은 규칙이 돌기 전의 플로우를 출력합니다.

### 프리셋: 능력이 아니라 출발점 {#rewriter-presets}

대부분의 엔게이지먼트에서 반복되는 응답 재작성이 일곱 가지 있습니다. Rewriter에서 `p`(**Add from preset…**)를 눌러 고르세요.

| 프리셋 | 설치하는 것 |
|--------|-------------|
| `unhide-hidden-fields` | `<input type="hidden">`을 `type="text"`로 바꿔 필드를 보이고 편집 가능하게 |
| `enable-disabled-fields` | 폼 컨트롤에서 `disabled` / `readonly` 제거 |
| `remove-length-limits` | `maxlength=` 제거 |
| `strip-validation` | 제출을 막는 `required`, `pattern=`, `on{submit,change,input}=` 핸들러 제거 |
| `remove-csp` | Content-Security-Policy 헤더 제거 |
| `remove-security-headers` | 브라우저 측 보호 헤더 제거 |
| `disable-sri` | `integrity=`를 벗겨 subresource-integrity 검사가 수정된 자산을 막지 않게 |

프리셋은 출발점이고, 일곱 가지 모두 일반 Match & Replace 규칙입니다. 설치하면 `a`와 같은 경로로 일반 규칙이 만들어지므로 목록에 나타나고, 프리셋 이름이 붙으며, 직접 입력한 규칙처럼 편집·순서 변경·비활성화·삭제할 수 있습니다. 같은 프리셋을 두 번 설치하면 중복이 목록에 보입니다.

헤드리스에서는 `gori run rewriter preset list`와 `gori run rewriter preset add <name>`(`--scope=global`, 트래픽에 닿기 전에 검토하려면 `--disabled`)를 씁니다. 에이전트는 `list_rule_presets`로 읽고 `create_rule_from_preset`으로 설치합니다.

### 전역 규칙과 프로젝트 규칙 {#global-and-project-rules}

모든 규칙은 두 곳 중 하나에 저장되며, 목록의 `G`/`P` 열이 어느 쪽인지 보여 줍니다.

- **프로젝트** 규칙은 프로젝트 데이터베이스에 저장됩니다. 이 프로젝트에서만 보입니다.
- **전역** 규칙은 `settings.json`의 `rewriter` 섹션에 저장되어 **모든** 프로젝트에 적용됩니다. "`*.corp.internal`에서 CSP 제거" 같은 상시 정책에 씁니다.

규칙을 만들 때는 편집기의 `scope:` 행에서 고르고, 이미 있는 규칙은 목록에서 `Space` → `s`로 두 곳 사이로 옮깁니다. 필드와 이 프로젝트에서의 켜짐/꺼짐 상태는 유지되고, 규칙이 보이는 범위만 달라집니다.

전역 규칙이 자체 순서대로 먼저 적용되고, 그다음에 프로젝트 규칙이 적용됩니다. `Shift-J`/`Shift-K`는 같은 범위 안에서만 순서를 바꿉니다.

전역 규칙에는 **기본** 켜짐/꺼짐 상태가 있고, 프로젝트는 이를 오버라이드할 수 있습니다.

- `t`는 **이 프로젝트에서** 규칙을 켜고 끕니다. 전역 규칙이라면 오버라이드가 기록되고 행에 `G*` 표시가 붙습니다.
- **Enable/disable everywhere**(`Space` → `T`, 직접 키 없음)는 전역 기본값을 뒤집습니다. 오버라이드하지 않은 모든 프로젝트가 이 값을 따릅니다. `X`와는 다릅니다. `X`는 어느 탭에서든 탭 전체를 비웁니다.
- 다시 기본값과 같아지도록 되돌리면 오버라이드는 **삭제**됩니다. 그래서 그 프로젝트는 이후에 기본값이 바뀌어도 계속 따라갑니다.

전역 규칙을 삭제하면 모든 프로젝트에서 사라집니다. 실행 중인 다른 gori도 재시작 없이 전역 변경을 가져옵니다. TUI는 프로젝트 데이터베이스가 바뀔 때마다(피어의 쓰기나 자기 캡처) 라이브러리를 다시 읽고, `gori run capture`는 2초마다, `gori mcp`는 도구를 호출할 때마다 다시 읽습니다.

헤드리스에서는 모든 하위 명령이 `--scope=global`로 라이브러리를 가리킵니다. `gori run rewriter add --scope=global …`, `gori run rewriter disable 3 --scope=global`(이 프로젝트의 오버라이드), 여기에 `--everywhere`를 더하면 기본값을 바꿉니다. MCP 규칙 도구도 같은 `scope` 인자를 받습니다.

> 예전의 저장된 규칙 **라이브러리**(`s`/`o`)에서 업그레이드했다면, 그 항목은 gori가 파일을 처음 읽을 때 **꺼진 상태**의 전역 규칙으로 옮겨집니다. 프리셋은 불러오기 전까지 아무 일도 하지 않았으므로 스스로 트래픽을 재작성하기 시작하지 않습니다. 필요한 것만 `t`로 켜세요.

**본문** 규칙은 메시지를 버퍼링해 재작성하고 `Content-Length`를 자동으로 다시 맞춥니다(청크 본문은 de-chunk 후 재프레이밍됩니다). 헤드 규칙은 본문을 손대지 않고 계속 스트리밍합니다. 버퍼링하는 것은 규칙이 적용될 수 있는 메시지뿐입니다. 호스트 하나나 방향 하나로 범위를 좁힌 본문 규칙은 다른 호스트의 본문과 반대 방향을 그대로 스트리밍합니다. 압축된 본문은 **재작성되지 않습니다.** gori는 전달 경로에서 압축을 풀지 않는데, 압축된 바이트 위에 패턴을 돌리면 흔한 바이트 하나에 우연히 매칭되어 스트림을 망가뜨릴 수 있고, 오류도 없이 `Content-Length`까지 다시 계산되어 멀쩡해 보입니다. 규칙은 발동하지 않고 응답은 바이트 단위로 똑같이 지나갑니다. 압축이 어느 쪽으로 선언되었든 마찬가지입니다. `Content-Encoding: gzip`/`br`/…도, `Transfer-Encoding`에 실린 압축 계층도 해당합니다. 다만 순수한 `Transfer-Encoding: chunked`는 압축이 아니라 프레이밍이므로 해당하지 않으며, 규칙이 보기 전에 de-chunk되어 엔티티로 전달됩니다. 스트리밍 응답(SSE, 청크로 오는 `multipart/x-mixed-replace` 푸시, close로 구분되는 응답, WebSocket 업그레이드)은 그대로 흘려보냅니다. 청크로 오는 메시지 스트림(NDJSON, Connect 스트리밍, gRPC-Web)은 최대 5초까지 버퍼링합니다. 그 안에 끝나면 다른 본문처럼 재작성하고, 끝나지 않으면 원 서버가 보낸 그대로 클라이언트에 풀어 주며 규칙이 적용되지 않았다는 안내를 플로우에 남깁니다. Connect와 gRPC-Web은 메시지마다 붙는 5바이트 길이 접두사까지 포함한 원시 바이트에 규칙이 적용되므로, 메시지 길이를 바꾸는 규칙은 접두사가 옛 길이를 가리키게 만듭니다.

**HTTP/2에서 본문 규칙은 연결을 h2로 유지합니다.** 그래서 본문 규칙이 켜져 있어도 gRPC 같은 h2 전용 클라이언트가 연결됩니다. gori는 매칭되는 스트림의 `DATA`를 버퍼링해 규칙을 돌리고, 결과를 직접 보내면서 양쪽의 흐름 제어를 맞춥니다. 그래서 본문이 줄든 늘든(64 KiB 초기 윈도를 넘는 경우 포함) 멈추지도, 상대 윈도를 넘치게 하지도 않습니다. 규칙이 적용될 수 없는 스트림은 그 옆에서 손대지 않은 채 계속 흐릅니다. `content-length`를 선언한 헤드는 본문을 기다렸다가 실제로 나가는 길이를 싣고 나갑니다. HTTP/2에서는 새 스트림이 순서대로 원본에 도달해야 하므로, 요청이라면 그 뒤에 열린 스트림도 함께 기다립니다. 요청 본문이 5초 동안 더 도착하지 않거나, 뒤에 열린 요청이 (앞선 다른 홀드가 아니라) 이 요청을 5초 동안 기다렸는데도 아직 도착하는 중이면 그 헤드는 도착한 그대로 나가고 본문은 수정 없이 뒤따릅니다. 붙잡힌 응답은 다른 스트림을 지연시키지 않으므로 느린 응답 본문은 끝까지 기다립니다. 요청 본문은 요청이 `content-length`를 선언하고 `100-continue`를 요구하지 않을 때만 재작성합니다. 길이가 없는 요청은 클라이언트가 응답을 받은 뒤에야 요청을 끝내는 전이중 스트림일 수 있기 때문입니다. 네이티브 gRPC(`application/grpc`)는 양방향 모두 예외입니다. 유니어리 호출은 메시지 하나 단위로 재작성합니다. 규칙은 5바이트 길이 접두사가 아니라 메시지 페이로드를 보고, gori가 결과에 맞춰 접두사를 다시 씁니다. 압축된 메시지, 메시지가 둘 이상인 본문, 스트림이 100 ms 안에 끝나지(END_STREAM 또는 응답 트레일러) 않는 메시지는 스트리밍 호출로 보고 수정 없이 통과시키므로, 양방향 호출은 그 유예 시간만큼 한 번 지연되고 멈추지 않습니다. Intercept에 붙잡힌 gRPC 호출은 `content-length`를 선언하지 않는 한 헤드만 붙잡히므로 거기서는 규칙이 적용되지 않으며, History에 그 사실이 표시됩니다. gRPC-Web, Connect 스트리밍, SSE는 그대로 스트리밍하고, `content-length`가 없는 ndjson과 `multipart/x-mixed-replace` 본문도 마찬가지입니다. 이때 규칙이 적용되지 않았다는 안내를 플로우에 남깁니다. `content-length`를 선언한 ndjson과 `multipart/x-mixed-replace` 본문은 다른 본문처럼 재작성합니다. 패딩된 본문과 HTTP/2 위의 WebSocket도 그대로 스트리밍합니다. 16 MiB 한도도 같으며, 메시지 하나와 연결의 한 방향이 동시에 버퍼링하는 전체 양에 모두 적용됩니다. 그보다 크게 선언한 본문은 버퍼링하지 않고, 한도를 넘은 본문은 수정 없이 지나갑니다. 압축된 본문처럼 History의 플로우에 그 사실이 남습니다. 버퍼링 여부는 연결을 맺을 때 한 번 결정되므로, HTTP/2 연결이 이미 열린 뒤에 켠 본문 규칙은 클라이언트의 다음 연결부터 적용됩니다. `gori.log`에 연결당 한 번 그 사실이 남습니다.

### WebSocket에서의 Match & Replace {#match-replace-websocket}

**part**를 `ws`로 두면 규칙이 HTTP 헤드나 본문 대신 WebSocket 메시지를 재작성합니다. 방향은 target이 정합니다. `request`는 클라이언트 → 서버, `response`는 서버 → 클라이언트입니다. 나머지는 같습니다. 리터럴이나 정규식, 캡처 그룹, `$BIND.NAME` 바인딩, 호스트 글롭이 똑같이 동작하며, 글롭은 소켓을 연 호스트와 매칭됩니다.

```
gori run rewriter add --target=request --part=ws --find='"role":"user"' --value='"role":"admin"'
```

규칙은 조각(fragment)을 다시 합친 메시지 전체에 적용되므로, 조각 경계를 가로지르는 패턴도 매칭됩니다. `body`와는 별도의 part이므로, 기존 본문 규칙이 프레임을 재작성하기 시작하는 일은 없습니다.

- **규칙은 이미 열린 소켓이 아니라 다음 핸드셰이크부터 적용됩니다.** gori는 `101` 시점에 이 소켓이 재작성 경로를 써야 하는지 한 번만 결정합니다. 규칙을 켠 뒤에는 클라이언트를 다시 연결하세요.
- **텍스트 메시지만 재작성됩니다.** 텍스트 찾아 바꾸기는 protobuf나 msgpack을 망가뜨리므로 바이너리 메시지(opcode 2)는 손대지 않고 보냅니다. 유효한 UTF-8이 아닌 텍스트 메시지도 마찬가지입니다.
- **재작성된 메시지는 하나의 프레임으로 다시 만들어지고**, 클라이언트 → 서버 메시지는 새 키로 다시 마스킹됩니다. 길이가 바뀐 이상 보낸 쪽의 조각 구성은 재현할 수 없습니다. 어떤 규칙도 바꾸지 않은 메시지는 마스크 키까지 포함해 피어가 보낸 프레임 그대로 전달됩니다.
- **헤더 동작과 short circuit은 `ws`를 쓸 수 없습니다.** WebSocket 메시지에는 헤더가 없고, 스텁은 메시지가 아니라 요청에 답합니다. gori는 이 조합을 조용히 HTTP 헤드 규칙으로 바꾸지 않고 거부합니다.
- **메시지 로그에는 도착한 바이트가 아니라 gori가 보낸 바이트가 기록됩니다.** 프록시의 다른 부분과 같으며, History는 피어가 본 바이트를 보여 줍니다.
- **16 MiB를 넘는 메시지는 손대지 않고 전달됩니다.** 같은 상한을 넘는 단일 프레임도 마찬가지입니다. 재작성하려면 메시지 전체가 메모리에 있어야 합니다.

규칙은 흐르는 중에 멈추지 않고 재작성합니다. 메시지를 멈춰 세우고 직접 판단하려면 붙잡으세요([WebSocket에서의 인터셉트](#intercept-websocket) 참고). 둘은 함께 동작합니다. 규칙이 먼저 돌고, 편집기는 그 결과를 보여 줍니다.

### Short circuit: 원본 없이 답하기 {#short-circuit}

나머지 동작은 이미 존재하는 메시지를 재작성합니다. **Short circuit**은 매칭된 요청에 직접 작성한 응답으로 답하고, 원본에는 접속하지 않습니다. Replace 규칙으로 안 되는 경우에 씁니다. 엔드포인트가 404·500을 내거나, 원본이 꺼져 있거나 인증 벽 뒤에 있거나, 본문을 기존 응답에서 바꿔 만들 수 없고 새로 지어야 하는 경우입니다.

검사가 클라이언트 말고 다른 곳에서도 강제되는지 확인할 때 씁니다. 인가 확인 요청이 `{"isAdmin": true}`를 반환하게 하거나, 클라이언트가 믿고 따르는 권한 값을 뒤집거나, JSON 필드에 페이로드를 넣어 DOM 싱크에 닿게 하거나, 잘못된 형식의 본문으로 클라이언트 파싱을 시험합니다.

규칙은 **요청 헤드**를 매칭하고(리터럴 또는 정규식, 호스트 글롭도 평소대로), 원하는 응답을 담습니다. 원시 HTTP 응답으로 작성하며, `response:` 행에서 `Enter`를 누르면 편집기가 열립니다.

```
200 OK
Content-Type: application/json

{"isAdmin": true}
```

첫 줄이 상태 줄입니다. `200`, `200 OK`, `HTTP/1.1 200 OK` 모두 됩니다. reason phrase를 생략하면 채워 줍니다. 빈 줄까지가 헤더이고, 그 뒤가 본문이며 바이트 단위로 입력한 대로 나갑니다. 크거나 바이너리인 스텁은 **body file**에 경로를 지정하세요. gori가 그 파일의 바이트를 본문으로 내보내고, 디스크에서 바뀌면 다시 읽습니다. 스텁을 gori 밖에서 편집해도 다음 요청부터 반영됩니다. 상대 경로(또는 `~`로 시작하는 경로)는 규칙을 저장할 때 절대 경로로 바뀌고, NUL 바이트가 든 경로는 거부됩니다.

`Content-Length`는 gori가 보내는 바이트에서 항상 다시 계산합니다. 본문과 어긋난 길이는 keep-alive 커넥션에서 다음 요청을 어긋나게 하므로, 규칙에 적은 `Content-Length`나 `Transfer-Encoding`은 버려집니다. 그 외에는 적은 대로 나가며, gori가 헤더를 덧붙이지 않습니다.

규칙을 따를 수 없으면(응답이 파싱되지 않거나 본문 파일이 없어졌으면) gori가 `X-Gori-Short-Circuit: error`와 함께 `502`로 답하고 이유를 플로우에 기록합니다. 원본으로 넘기지 **않습니다.**

- **단락된 플로우는 History에 표시됩니다.** `PROTO` 열에 `STUB`이 뜨고, 왕복이 없었으므로 소요 시간은 비어 있습니다. `stub:true`로 모아 보고, `stub:false`로 스텁을 뺀 History를 봅니다. 스크린샷을 찍기 전에 쓰면 좋습니다.
- **Probe가 건너뜁니다.** 패시브 규칙은 대상의 바이트가 아니라 직접 써 둔 바이트를 읽고, 액티브 프로브는 고정된 기준선을 살아 있는 원본과 비교하게 되므로 스텁에서는 발견이 나오지 않습니다.

### 모킹: 디렉터리, 캡처한 응답, 장애 주입 {#mocking}

Short circuit 규칙의 `source:` 행에서 답을 어디서 가져올지 고릅니다. `inline`과 `body file`은 위에서 설명한 스텁입니다. 나머지 넷은 로컬 파일을 제공하거나 장애를 주입합니다.

| Source | 답 |
|--------|----|
| **directory** | 요청 경로가 가리키는 파일을 로컬 디렉터리에서 제공(Map Local) |
| **close** | 응답 없음. 연결을 닫습니다(FIN) |
| **reset** | 응답 없음. 연결을 리셋합니다(TCP RST) |
| **hang** | 응답 없음. 클라이언트가 포기하거나 규칙의 상한에 이를 때까지 연결을 붙잡습니다 |

`options:`를 누르면 source별 설정이 열립니다. 모든 source는 **delay**를 받습니다. 답(또는 장애)을 보내기 전에 그만큼 기다리므로, 느린 엔드포인트도 규칙 하나로 만들 수 있습니다.

**Map Local.** `dir:`에 디렉터리를, **strip prefix**에 그 디렉터리가 대신할 URL 접두사를 지정합니다. `/static/`이라면 `/static/js/app.js` 요청에 `<dir>/js/app.js`로 답하고 쿼리 문자열은 무시합니다. `/`로 끝나는 경로는 `index.html`을 제공하며, 디렉터리 목록은 만들지 않습니다. 이때 `response:` 행은 선택 사항인 헤드 템플릿이 되고(기본 `200 OK`), `Content-Type`이 없으면 파일 확장자로 찾아 넣습니다. 클라이언트 측 검사를 없앤 JavaScript나, 매번 로드되는 설정 JSON을 뒤집은 버전을 제공할 때 씁니다.

요청 경로는 클라이언트가 보낸 바이트로 로컬 파일을 고르는 값이므로 범위를 제한합니다. 퍼센트 디코딩은 한 번만 하고, 그 뒤 `.`/`..` 세그먼트, 점 파일, 백슬래시, NUL은 거절합니다. 풀어낸 파일은 디렉터리의 실제 경로 아래에 있어야 하므로 심볼릭 링크로도 밖으로 나갈 수 없습니다. 거절된 경로에는 `X-Gori-Short-Circuit: error`를 단 `404`로 답하고 기록합니다. 파일이 **없으면** 같은 방식의 `502`로 답합니다. 단, 규칙이 **fall through**를 켜 두었다면 요청은 원본으로 넘어갑니다. 규칙이 매칭한 요청이 원본에 닿는 유일한 경우이며, 접속을 시도하기 전에 결정됩니다. 디렉터리 자체가 없으면 언제나 `502`입니다.

**Mock this response.** History의 플로우에서 `Space` `M`(플로우 상세에서도 가능)을 누르면, 캡처된 응답으로 초안을 잡은 short-circuit 규칙이 규칙 폼에 열립니다. 초안에는 플로우의 호스트, 요청 줄에 고정한 정규식(`\AGET /api/me(\?| )`이라 `/api/mes`는 잡지 않습니다), 인라인 스텁으로 넣은 응답이 들어갑니다. 본문은 편집할 수 있게 디코딩하며(gzip, chunked) `Content-Encoding`도 함께 뺍니다. 폼을 저장하기 전에는 아무것도 저장되지 않습니다. 참조가 아니라 복사본이므로 나중에 플로우를 지워도 바뀌는 것이 없습니다. 캡처 본문이 잘린 플로우, 완전한 응답이 없는 플로우, gori가 직접 답한 플로우, 바이너리 본문은 이유와 함께 거절됩니다. 바이너리 본문은 파일로 저장한 뒤 body file로 쓰세요.

**장애 주입.** `close`는 요청 본문을 다 읽은 뒤 한 바이트도 보내지 않고 닫습니다. `reset`은 `SO_LINGER 0`으로 닫아 클라이언트가 TCP 리셋을 보게 합니다(TLS 터널 안에서도 앞에 `close_notify`가 붙지 않습니다). `hang`은 클라이언트가 포기하거나 `hang ms`(기본 30초)가 지날 때까지 연결을 붙잡습니다. 로그인이나 결제 단계에 걸어 두면 백엔드가 죽었을 때 클라이언트가 어떻게 하는지 볼 수 있습니다. 플로우는 장애 종류, 주입한 규칙과 함께 `Aborted`로 기록됩니다. delay와 hang은 120초가 상한이고, 동시에 붙잡는 연결은 최대 256개입니다. 이를 넘으면 hang은 바로 닫고 delay는 건너뛰며, 플로우에 그렇게 남습니다.

**어느 규칙이 답했는지**도 플로우에 기록됩니다. 상세에는 `answered by gori — project rule #4 · dir js/app.js`로 나오고, `gori run history`는 `[stub` 옆에, MCP는 `source_ref`로 돌려줍니다. 규칙을 고치거나 지워도 남습니다.

한계: `text/event-stream` 본문은 한 번 보내고, 여느 스트림이 끝났을 때처럼 클라이언트가 다시 연결합니다. 스텁에는 트레일러가 없으므로 gRPC 호출에는 상태(`grpc-status` 헤더, 본문 없음)로만 답할 수 있습니다. `101` 응답은 거절합니다.

**HTTP/2에서는 스텁이 그 스트림에 직접 답합니다.** 그래서 호스트는 HTTP/2를 유지하고 gRPC 클라이언트도 계속 연결됩니다. 요청은 원본으로 스트림을 열지 않으며, 연결의 나머지는 그대로 이어집니다. 장애는 연결 대신 그 스트림 하나를 리셋합니다(`RST_STREAM`: close와 풀린 hang은 `CANCEL`, reset은 `INTERNAL_ERROR`). 규칙은 HTTP/2 헤드(`GET /path HTTP/2`, 아래 참고)에 매칭되므로 버전이 아니라 경로로 매칭하세요. 스텁의 `Connection`, `Keep-Alive`, `Transfer-Encoding`, `Upgrade` 줄은 HTTP/2가 금지하므로 이때 빠집니다.

### HTTP/2에서의 헤드 규칙 {#head-rules-on-http-2}

헤드 규칙은 연결을 강등하지 않고 HTTP/2에 적용되므로 gRPC가 계속 동작합니다. 규칙은 HTTP/2 플로우의 상세 뷰가 보여 주는 origin-form 헤드(`GET /path HTTP/2`, `:authority`를 대신하는 `Host:` 줄, 소문자 필드 이름)를 대상으로 쓰며, 실제 전송에서도 그 헤드에 적용됩니다. HTTP/2에 자리가 없어서 HTTP/1.1과 다르게 동작하는 것들이 있습니다.

- 시작 줄은 `HTTP/2`이고 응답에는 reason phrase가 없습니다. `HTTP/1.1`이나 `200 OK`를 겨냥한 규칙은 매칭되지 않고, 버전이나 reason phrase를 쓰는 규칙은 버려집니다.
- 필드 이름은 소문자로 나가므로, 이름의 대소문자만 바꾸는 규칙은 아무 일도 하지 않습니다.
- `Cookie`는 클라이언트가 보낸 줄 수 그대로 나뉘어 있어, 쿠키 문자열 전체를 걸치는 패턴은 매칭되지 않을 수 있습니다.
- `:scheme`은 다룰 수 없고, `Content-Length`는 원본 값으로 되돌립니다(본문은 손대지 않고 스트리밍됩니다).
- 트레일러와 서버 푸시 헤드는 재작성하지 않습니다. 따라서 gRPC의 `grpc-status`는 규칙으로 건드릴 수 없습니다.
- 규칙의 호스트는 스트림마다 포트를 뺀 값으로 맞춥니다. 요청은 자기 `:authority`로, 응답은 그 응답이 답하는 요청의 `:authority`로 맞춥니다. 여러 호스트를 싣는 연결에서도 각 스트림에는 자기 호스트의 규칙이 적용됩니다.
- `Connection`, `Keep-Alive`, `Transfer-Encoding`, `Upgrade`를 추가하는 규칙은 쓴 그대로 나갑니다. HTTP/2가 금지하는 헤더라 피어가 스트림을 끊습니다.

헤드 규칙은 저장 이후에 열리는 연결부터 적용됩니다. 이미 열려 있는 장수명 HTTP/2 연결에는 그 연결의 다음 요청 헤드부터 적용됩니다. 본문 규칙과 short-circuit 규칙은 그렇지 않을 수 있습니다. 연결이 이들을 실행하는지는 연결을 맺을 때 한 번 결정됩니다. 그때 그 호스트에 그런 규칙이 없던 연결이라면, 도중에 켠 규칙은 클라이언트가 다시 연결하기 전까지 어떤 요청에도 적용되지 않습니다. `gori.log`에 연결당 한 번 그 사실이 남습니다.

같은 규칙을 헤드리스에서도 다룰 수 있습니다. `gori run rewriter`(list / add / rm / enable / disable / preview)와 MCP의 `create_rule` / `update_rule` / `list_rules` / `preview_rule` 도구입니다. 규칙을 저장하거나 나열하는 도구는 모두 `scope` 인자를 받으므로 TUI를 열지 않고도 전역 규칙을 만들고 켜고 끌 수 있습니다(`preview_rule`은 규칙을 저장하지 않으므로 이 인자가 없습니다).

## 행 색칠하기 (Colormarker 탭) {#colouring-rows-colormarker-tab}

표시(mark)는 지금 다루는 집합을 위한 것입니다. **색상 규칙**은 상시 적용됩니다. "이 엔게이지먼트의 모든 5xx는 빨강"이라고 한 번 정해 두면, 트래픽이 들어올 때마다 매칭되는 행이 빨갛게 칠해집니다. ZAP의 neonmarker와 비슷하지만, 태그가 아니라 조건으로 동작합니다.

이 탭은 기본적으로 탭 바에 없습니다. `0`으로 열 수 있고, `settings:tabs`에서 Rewriter 옆에 슬롯을 줄 수 있습니다.

각 규칙은 조건, 색상, 스타일을 갖습니다.

| 스타일 | 그리는 방식 |
|-------|---------------|
| `full` | History 한 줄 전체의 배경을 칠합니다 |
| `strip` | `TIME` 앞 좁은 컬럼에 색 셀 하나를 칠합니다. 목록 왼쪽 가장자리에 세로 줄이 생기는 모양입니다 |

두 스타일은 함께 쓸 수 있습니다. 건너뛰고 싶은 노이즈에는 `strip`을, 놓치면 안 되는 행에는 `full`을 쓰세요. 색상은 6가지(`red`, `orange`, `yellow`, `green`, `blue`, `purple`)이며 활성 테마 팔레트로 해석되므로 밝은 테마와 어두운 테마 양쪽에서 잘 보입니다. 탭의 사용자 색상 패널에서 이름 붙인 hex 색상을 직접 추가할 수도 있으며, 이 색상은 전역이고 테마를 따르지 않습니다.

색조는 커서/마크 밴드를 대체하지 않고 섞입니다. 그래서 선택된 색칠 행도 선택된 것으로 보이고, 표시된 행은 왼쪽 여백의 굵은 막대를 유지합니다. 스와치 컬럼은 `strip` 규칙이 활성화되어 있을 때만 예약되므로, 색상 규칙이 없는 프로젝트는 이전과 같이 렌더링됩니다.

**첫 번째로 매칭되는 활성 규칙이 이깁니다.** Rewriter 규칙은 모두 순서대로 실행되지만, 색상 규칙은 첫 매칭에서 멈추고 그 규칙이 행을 칠합니다. 그래서 순서가 색을 정합니다. `Shift-J` / `Shift-K`로 재정렬하며, 전역 규칙이 프로젝트 규칙보다 먼저 해석됩니다.

조건은 History 필터 바가 쓰는 것과 같은 쿼리 언어입니다. 필터 바에 있는 모든 필드에 `AND` / `OR` / `NOT`, `-부정`, `(그룹)`을 더한 형태이며, `when:` 행에서 `Tab`을 누르면 캐럿 아래 토큰이 자동완성됩니다. History 검색 바와 다르게 동작하는 세 가지가 있습니다.

- **행이 답할 수 없는 항목은 저장소에서 매칭합니다.** `body:`, `header:`, `scope:`는 그리는 중인 행에 없으므로, 이런 필드를 쓴 규칙은 다시 그릴 때마다 프로젝트 데이터베이스에 묶음 쿼리 한 번으로 해석됩니다. `body:`는 캡처된 바이트를 방향마다 64 KiB씩 읽습니다. History의 `body:` 인덱스가 다루는 범위의 8배입니다. 그 상한을 넘는 매칭은 놓칩니다. `ws:`는 소켓의 처음 64개 메시지를 각각 64 KiB까지 읽습니다.
- **`host:`는 DNS 레이블 글롭이 아니라 부분문자열입니다.** `host:alpha.test`는 `xalpha.test`도 매칭합니다.
- **조건은 저장할 때 검사합니다.** 모르는 필드, 잘못된 정규식, 모든 플로우에 매칭되는 조건, 그 필드가 받지 않는 값은 모두 이유와 함께 거부됩니다. 그렇지 않으면 `hsot:evil.com` 같은 오타가 발동하지 않는 자유 텍스트 검색이 되고, 항목 하나가 빠진 규칙은 적어 둔 것보다 더 많이 칠하게 됩니다.

규칙은 Match & Replace 규칙처럼 이 프로젝트 또는 모든 프로젝트가 읽는 **전역 라이브러리** 중 한쪽에 저장됩니다. `Space` → `s` **Global/project**로 둘 사이를 옮기고, `t`로 여기서 켜고 끄고, `Space` → `T` **Enable/disable everywhere**로 전역 규칙의 기본값을 모든 곳에서 뒤집습니다. 라이브러리와 상태가 다른 프로젝트는 오버라이드만 저장하고, 둘이 다시 같아지면 오버라이드를 지웁니다. 그래서 껐다 켠 규칙은 다시 라이브러리를 따릅니다.

| 동작 | 키 |
|--------|-----|
| 규칙 추가 / 편집 | `a` / `Enter` 또는 `e` |
| 여기서 켜기·끄기 | `t` |
| 전역 규칙의 기본값을 모든 곳에서 뒤집기 | `Space` → `T` **Enable/disable everywhere** |
| 프로젝트 ⇄ 전역 이동 | `Space` → `s` **Global/project** |
| 재정렬 (어떤 규칙이 이길지 바뀜) | `Shift-J` / `Shift-K` |
| 삭제 | `d` |

규칙 폼은 입력하는 동안 미리보기를 보여줍니다. 조건이 최근 플로우 중 몇 개에 매칭되는지와 몇 개를 칠하게 되는지를 함께 알려주며, 앞선 규칙이 이미 그 행을 차지했다면 두 숫자가 달라집니다.

헤드리스에서도 스크립트로 다룰 수 있습니다. `gori run colormarker` (list / add / update / rm / enable / disable / move / preview)와 MCP `create_color_rule` / `list_color_rules` / `move_color_rule` / `preview_color_rule` 도구를 쓰면 됩니다.

## 세션 바인딩 {#session-bindings}

규칙에는 회전하는 토큰(세션 쿠키, CSRF 필드, 베어러)을 미리 적어 둘 수 없습니다. **바인딩**은 gori가 응답에서 본 값을 전송 시점에 채워 넣는 이름입니다. 두 부분이 서로 다른 행으로 저장됩니다.

- **extract 규칙**(Rewriter 탭의 `extract` 서브탭)은 응답에서 값을 읽어 이름에 묶습니다. 인터셉트 필터 문법의 조건(`path:/login AND status:200`), 선택적인 호스트 glob, 디스크립터(쿠키, 응답 헤더, 본문 정규식, JSON 경로, 바이트 범위)를 갖습니다.
- 일반 **Match & Replace 규칙**이 그 값을 내보냅니다. `set header` 규칙의 치환값이나 본문 `replace`에 쓴 `$BIND.SESSION`은 규칙을 저장할 때가 아니라 요청이 나갈 때 해석됩니다.

이름 하나는 extract 규칙 하나만 쓸 수 있습니다. 같은 이름을 쓰려는 두 번째 규칙은 저장할 때 이유와 함께 거부됩니다. 선언되었지만 아직 바인딩되지 않은 이름은 빈 값으로도, 리터럴 `$BIND.SESSION`으로도 나가지 **않습니다**. 규칙이 적용되지 않고 그 이유가 이벤트 피드에 남습니다.

추출은 **프록시를 지나는 트래픽**과 **직접 보낸 요청**(Repeater 탭)에서 동작합니다. 스윕(Fuzzer, Miner, Discover, 액티브 Probe)에서는 동작하지 **않습니다**. 그렇지 않으면 스윕의 페이로드를 되돌려주는 응답이 세션을 페이로드에서 유도된 값으로 다시 묶어, 이후 모든 요청에 그 값이 실려 나갈 수 있습니다.

추출은 **전달된** 바이트에서 동작합니다. Match & Replace와 인터셉트 게이트에서 내린 결정이 적용된 뒤입니다. 편집한 응답은 편집한 값을 묶고, 드롭한 응답은 브라우저가 받지 못했으므로 아무것도 묶지 않습니다.

**값이 사는 곳.** 프로젝트가 열려 있는 동안 메모리에만 있습니다. 규칙은 저장되지만 값은 저장되지 않습니다. `settings.json`에도, 프로젝트 DB에도 없습니다. 프로젝트를 다시 연 뒤 값을 새로 추출하는 비용은 요청 하나입니다. 바인딩된 값은 이벤트 피드·이슈·노트·로그 줄에 나타나지 않습니다. 값이 나온 곳인 캡처된 트래픽에는 **나타납니다**.

**본문 디스크립터의 비용.** 쿠키나 헤더 디스크립터는 어차피 파싱되는 응답 헤드를 읽으므로 비용이 없고 HTTP/2에서도 동작합니다. 정규식·JSON 경로·바이트 범위 디스크립터는 응답 본문이 필요합니다. HTTP/1.1에서는 Match & Replace 본문 규칙처럼 gori가 응답을 스트리밍하지 않고 버퍼링합니다. HTTP/2에서는 나가는 본문을 옆에 복사해 두었다가 응답이 끝날 때 읽으므로 클라이언트는 아무것도 기다리지 않고 호스트는 HTTP/2를 유지합니다. 버퍼링하거나 복사하는 것은 규칙의 glob이 매칭하는 호스트의 응답뿐입니다. 스트리밍 응답(SSE, `multipart/x-mixed-replace`, close-delimited, WebSocket 업그레이드)과 버퍼링 한도를 넘는 본문은 버퍼링되지 않으므로 본문 디스크립터가 읽을 수 없습니다. Match & Replace에서 설명한 5초 대기를 넘긴 청크 메시지 스트림도 마찬가지입니다. 그런 응답이 조건에 걸리면 이벤트 피드에 셀렉터가 못 찾았다는 보고 대신 그 사실이 남습니다.

압축된 본문은 본문 디스크립터가 돌기 전에 **디코드됩니다**. 그래서 gzip된 HTML 페이지 안의 CSRF 토큰에 닿을 수 있습니다. 도착한 그대로의 엔티티를 매칭하는 Match & Replace 본문 패턴과 다른 점입니다. 같은 디스크립터는 프록시가 본 응답에서든 Repeater 전송이 본 응답에서든 똑같이 해석됩니다.

`bindings` 서브탭은 모든 이름과 바인딩 여부, 어떤 규칙이 썼는지, 마스킹된 미리보기를 보여 줍니다. 헤드리스에서는 `gori run rewriter extract` / `gori run rewriter bindings`와 MCP의 `create_extract_rule` / `update_extract_rule` / `list_extract_rules` 도구가 있습니다.


## 임포트 {#import}

모든 것을 실시간으로 캡처할 필요는 없습니다. 커맨드 팔레트(`Ctrl-P`)에서 임포트합니다.

| 동작 | 소스 |
|--------|--------|
| **Import: HAR** | 브라우저 또는 프록시 HAR 익스포트 → 전체 요청/응답 플로우 |
| **Import: URLs** | 한 줄에 URL 하나씩 담긴 텍스트 파일 → 골격 요청 플로우 |
| **Import: OpenAPI** | OpenAPI/Swagger JSON 또는 YAML → 오퍼레이션마다 요청 템플릿 하나 |
| **Import: Postman** | Postman Collection v2 익스포트 → 저장된 요청마다 요청 템플릿 하나 |
| **Import: Insomnia** | Insomnia v4 JSON 익스포트 → 저장된 요청마다 요청 템플릿 하나 |
| **Import: Burp** | Burp Suite 저장 항목(XML) → 전체 요청/응답 플로우, 바이트 단위 그대로 |
| **Import: WSDL** | WSDL 1.1 서비스 설명서(XML) → 오퍼레이션마다 SOAP 요청 템플릿 하나 |
| **Import: GraphQL** | 인트로스펙션 JSON과 입력한 엔드포인트 URL → 쿼리·뮤테이션 필드마다 POST 요청 템플릿 하나 |
| **Import: cURL** | 붙여넣은 curl 명령("Copy all as cURL"처럼 여러 개도 가능) → URL마다 요청 하나 |

형식이 잘못된 항목은 임포트를 중단시키지 않고 건너뛰며, 어떤 항목을 왜 건너뛰었는지는 결과의 notes에 나옵니다. OpenAPI 3.x와 Swagger 2.0 스펙은 로컬 JSON Pointer `$ref`를 해석하고, 원격 참조는 보고만 할 뿐 가져오지 않습니다. 임포트된 플로우는 캡처된 트래픽처럼 History에 들어오므로, 똑같이 필터링하고 Repeater로 재전송하거나 퍼징·스캔할 수 있습니다.

**HAR은 WebSocket 메시지를 양방향으로 실어 나릅니다.** 캡처된 소켓은 실제 `101` 핸드셰이크로 익스포트되고, 메시지 로그는 Chrome DevTools의 `_webSocketMessages` 필드에 나란히 담깁니다. 그 HAR을 임포트하면 메시지가 플로우에 복원되므로, WebSocket 창, `gori run show`, 재익스포트에서 바뀌지 않고 보입니다. 각 메시지는 방향, opcode(코드와 사유가 담긴 `CLOSE`, `PING`, `PONG` 같은 제어 프레임 포함), 바이트(유효한 UTF-8이 아니면 base64로 담기므로 바이너리 프레임이나 잘못된 UTF-8 프레임도 정확히 왕복합니다), 밀리초 단위 타임스탬프를 유지합니다. gori가 남긴 `[gori] …` 알림 행도 스트림 속 제자리에서 함께 이동합니다. HAR이 담지 못하는 것은 두 가지입니다. 프레임별 형태(`FIN`/`RSV`/마스크 키/프래그먼트 수)가 필요하면 `--format json` 또는 `raw`를 쓰세요. 전송 기록이 *비어 있는* 소켓은 여전히 건너뛰고 개수를 셉니다.

**gori가 쓴 HAR은 헤드를 바이트 그대로 보존합니다.** gori가 익스포트한 모든 항목은 캡처한 요청·응답 헤드를 base64로 `_goriRawRequestHead` / `_goriRawResponseHead`에 함께 담고, 임포트는 `headers[]`보다 이 값을 우선합니다. 그래서 공백, bare-LF 줄, 난독화된 프레이밍 헤더(`Transfer-Encoding : chunked`)가 캡처한 대로 돌아옵니다. gori가 쓴 HAR의 `headers[]`를 고쳐도 다시 임포트하면 무시되므로 raw 필드를 고치거나 지워야 하고, `headers[]`만 지우는 HAR 정리 도구는 raw 필드의 `Authorization`과 `Cookie`를 남깁니다. 파일을 다른 사람에게 넘길 때는 마스킹 프로필로 익스포트하세요. 각 항목은 `_goriFlowId`에 자기 플로우 id도 담으므로, 스크립트가 HAR에서 찾은 플로우를 gori에서 열 수 있습니다. 임포트는 이 값을 읽지 않고, 새 프로젝트에서 새 id를 받습니다.

**Postman과 Insomnia**는 컬렉션 자체의 variable 목록(Insomnia는 익스포트된 환경)에서 `{{변수}}`를 치환합니다. 치환되지 않은 변수가 URL에 남은 요청은 `{{baseUrl}}`을 호스트로 그대로 저장하지 않고 건너뜁니다. 모든 요청이 그렇게 건너뛰어지면, 어떤 변수를 채워야 하는지 에러 메시지가 이름을 알려 줍니다. 폴더 중첩은 끝까지 따라가고, 인증은 `bearer`·`basic`·헤더 API 키를 채워 줍니다. 토큰 교환이 필요한 방식(OAuth, AWS SigV4, NTLM 등)은 직접 채워야 합니다.

**Burp** 항목은 저장된 wire 바이트를 유지합니다. 이상한 공백, 중복 헤더, 일부러 틀린 `Content-Length`, 요청 타깃 안의 CRLF까지 남습니다. 직접 조작한 요청도 Repeater에서 바이트 단위로 똑같이 재전송됩니다.

**GraphQL**은 `data.__schema`(표준 인트로스펙션 응답) 또는 최상위 `__schema`(결과 값만 저장한 문서)가 있는 JSON을 읽습니다. **Import: GraphQL**에서 파일 경로 다음에 엔드포인트 URL을 입력합니다. 인수는 타입을 선언한 변수와 플레이스홀더 값으로 채우고, 선택 집합은 너비 8·깊이 3까지 만듭니다. 재귀와 깊이 제한에서는 `__typename`으로 멈추고, 필수 인수가 있거나 인수가 64개를 넘는 중첩 필드는 생략합니다. 구독은 생략한 개수를 `notes`에 적습니다. 문서는 8 MiB, 타입은 4,096개, 쿼리·뮤테이션 합계는 1,000개까지 읽습니다. 인수를 64개 넘게 선언하거나, 필드가 64개 넘는 입력 객체를 채우거나, 변수와 선택 집합에 생성 노드가 256개 넘게 필요한 연산은 건너뛰고 `notes`에 그 이름을 적습니다. 찾을 수 없는 구독 루트 타입은 `notes`에 적고 무시합니다. SDL 파싱이나 인트로스펙션 요청은 하지 않으며, 생성한 플로우는 전송하기 전까지 `Pending`입니다. 사용자 정의 스칼라는 문자열 플레이스홀더이므로 API에 맞게 값을 편집해야 할 수 있습니다.

History에 인트로스펙션 응답이 있다면 `123`을 해당 플로우 ID로 바꾸고, `run show`의 디코딩된 JSON 본문을 `jq`로 추출합니다. 내보내기 마스킹 없이 캡처된 본문을 읽어 같은 데이터베이스에 템플릿을 임포트합니다.

```bash
gori run show 123 --response-only --format json --no-redact --db ./assessment.db | jq -er '.response.body.text' | gori run import --graphql - --endpoint https://api.example.com/graphql --db ./assessment.db
```

**WSDL**은 서비스가 게시한 SOAP 포트마다 오퍼레이션당 SOAP 요청 템플릿 하나를 만듭니다. SOAP 1.1(`SOAPAction`, `text/xml`)과 SOAP 1.2(`action` 미디어 타입 파라미터, `application/soap+xml`)를 모두 다루므로, 두 버전을 함께 게시하는 엔드포인트는 요청 두 개로 들어옵니다. 본문은 `<wsdl:types>` 안의 XSD에서 뽑아낸 스켈레톤이며, 내장 타입마다 유효한 플레이스홀더를 채워 스키마를 검증하는 게이트웨이도 시드 요청을 통과시킵니다. 재귀 타입은 첫 반복에서 멈추고 직접 중첩하라는 주석을 남깁니다. WSDL 1.1만 읽고, `http:binding`(GET/POST) 포트와 HTTP가 아닌 트랜스포트는 이유와 함께 건너뛸 뿐 손상으로 세지 않으며, 외부 `xsd:import` 파일은 가져오지 않고, `<!DOCTYPE>`는 거부합니다.

**cURL**은 경로 입력 대신 붙여넣기 상자를 엽니다. 각 명령은 [Repeater의 Paste cURL](/ko/guide/repeater-and-fuzzer/#repeater)과 같은 방식으로 읽히고, 요청은 만들어진 대로 저장되므로 더 긴 `-d` 옆의 `-H 'Content-Length: 1'`은 입력한 desync 그대로 남습니다.

같은 소스를 헤드리스에서도 다룰 수 있습니다. `gori run import --postman PATH`(또는 `--har` / `--urls` / `--oas` / `--insomnia` / `--burp` / `--wsdl` / `--graphql` / `--curl`, `--curl -`는 stdin을 읽음)와 MCP의 `import_flows` 도구입니다. GraphQL은 CLI에서 `--endpoint URL`, MCP에서 `kind:"graphql", endpoint:"https://api.example.com/graphql"`을 함께 지정합니다.

## 프로젝트 아카이브 {#project-archives}

엔게이지먼트를 동료에게 넘기거나 위험한 변경 전에 복사본을 남길 수 있습니다. 프로젝트 선택기에서 `Space` → **Export (cursor)**를 선택하거나 CLI를 사용하세요.

```bash
gori run project export "Acme API" -o acme-api.gori
gori run project import acme-api.gori
```

아카이브는 manifest와 일관된 데이터베이스 스냅샷을 담은 압축 `.gori` 파일 하나입니다. 내보내기는 SQLite의 WAL 안전 스냅샷을 사용하므로 프로젝트가 열린 상태에서도 커밋된 트래픽을 포함합니다. 가져오면 새 id의 별도 프로젝트가 생기며 워크스페이스 바인딩과 런타임 잠금은 원본 머신에 남습니다. 선택기에서는 `Space` → **Import archive**가 파일 선택기를 열며, 빈 Search 행에서도 열 수 있습니다. 에이전트는 MCP [`export_project` / `import_project`](/ko/guide/mcp/)로 같은 작업을 하며, 가져오기는 `confirm:true`를 넘기기 전까지 미리보기에서 멈춥니다.

프로젝트에는 요청/응답 자격증명, 세션 슬롯, env 값, 프록시 인증 정보, OAST 세션과 제공자 토큰, Authorize identity가 있을 수 있습니다. 아카이브는 전체 데이터베이스를 마스킹하지 않고 포함합니다. 프로젝트만큼 주의해서 보관하세요. 내보내기와 가져오기를 실행하기 전에 개수와 프록시 자격증명 설정 여부를 표시합니다. 가져오기 전에는 비활성화할 pipe Rewriter 규칙, exec Probe 규칙, 파일 기반 스텁의 개수와 초기화할 프로젝트 네트워크 설정, 호스트 오버라이드, 전역 규칙 오버라이드 수, 자동 갱신을 끌 세션 슬롯 수, 그리고 passive로 되돌릴 활성 Probe 모드도 표시합니다. `exec:` 체인 단계를 담은 Repeater 탭, Fuzzer 템플릿(gRPC 필드 명세 포함), Decoder 탭, env 값의 개수도 알려 주며, 이들은 그대로 남아 그 요청을 전송하거나 그 Decoder 입력을 편집할 때만 로컬 명령을 실행합니다. 가져온 프로젝트에는 OAST 세션, Authorize identity, 스코프 규칙(능동 전송을 허가하는 것은 스코프입니다)이 유지되지만, 머신별 라우팅 설정, 실행 또는 로컬 파일 읽기 규칙, 스스로 요청을 보내는 설정은 유지되지 않습니다. 압축 해제 후 전체 크기가 2 GiB를 넘는 아카이브는 거부합니다. CLI 내보내기는 기본적으로 기존 파일을 거부하며, 교체하려면 `--force`가 필요합니다. 실행 중인 gori가 열고 있는 데이터베이스는 어떤 경우에도 덮어쓰지 않습니다. 충돌과 스키마 동작은 [CLI 레퍼런스](/ko/reference/cli/#project-export)를 참고하세요.

## 호스트 오버라이드 {#host-overrides}

호스트 오버라이드는 `/etc/hosts` 스타일 맵입니다. DNS를 바꾸지 않고 호스트명을 특정 IP(또는 `IP:PORT`)로 접속시킵니다. 레이어는 두 개입니다.

| 레이어 | 위치 | 우선순위 |
|-------|-------|------------|
| **Project** | **Project** 탭 → Host overrides 패널 (`a` / `e` / `d`) | 충돌 시 우선 |
| **Global** | Preferences(`Ctrl-,`) → **Network & Tabs** → **Network** → **Host overrides**, `Ctrl-P` → **Settings: Host overrides**, 또는 `settings.json`의 `hostname_overrides` | 폴백 |

스테이징 호스트, IP 기반 가상 호스트, 또는 `Host` 헤더를 그대로 유지하면서 프로덕션 호스트명을 랩 박스로 향하게 할 때 유용합니다.

바뀌는 것은 TCP 접속 대상뿐이며, SNI, 인증서 호스트명, `Host` 헤더는 원래 이름을 유지합니다. 값은 `IP`, `IP:PORT`, `[v6]:PORT` 중 하나입니다. 포트 없는 IP는 요청의 포트를 그대로 쓰고, 대괄호 없는 IPv6 값은 그 자체가 주소입니다(`::1:18190`은 거부되므로 `[::1]:18190`으로 씁니다). 저장된 값을 해석할 수 없으면 호스트의 실제 주소로 폴백하지 않고 접속을 거부합니다. [`hostname_overrides`](/ko/reference/config/#hostname-overrides)를 참고하세요.

## 업스트림 프록시 {#upstream-proxy}

gori는 직접 접속하는 대신 다른 프록시를 거쳐 나갈 수 있습니다. 회사 이그레스, SOCKS 터널, 뒤에 이어 붙인 다른 도구 같은 경우입니다. Preferences(`Ctrl-,`) → **Network & Tabs** → **Network**에서 설정합니다. **Upstream proxy**(`None`, `HTTP`, `HTTP+TLS`, 이름을 로컬에서 해석하는 `SOCKS5`, 프록시에서 해석하는 `SOCKS5H`), **Proxy host**와 **Proxy port**, 그리고 `HTTP+TLS` 홉에 쓰는 **Proxy TLS CA**와 **Verify proxy TLS**입니다. 프로젝트는 `gori run project network set upstream_proxy=socks5h://127.0.0.1:1080`(옆에 `upstream_destination_host`, `upstream_auth`)으로 자기 값을 고정할 수 있고, 그 값은 해당 프로젝트에서만 전역 값보다 우선합니다. `upstream_rules`는 호스트별로 경로를 따로 정합니다. 프로토콜이 `None`이고 다른 설정이 호스트를 가져가지 않으면 gori는 환경의 `HTTPS_PROXY` / `HTTP_PROXY` / `ALL_PROXY`를 따르며(`NO_PROXY`를 존중하고 localhost는 직접 접속), 지금 무엇이 적용되는지는 **Environment proxy** 행이 보여 줍니다. 업스트림 프록시가 응답하지 않으면 TUI가 그 프록시를 고른 설정을 밝혀 상태 줄과 Notifications에 한 번 알리고, 계속 응답하지 않는 동안은 조용합니다. 응답했다가 다시 끊기는 프록시는 5분에 한 번까지만 알립니다. 키는 [설정 레퍼런스](/ko/reference/config/#network)에 있습니다.

## 프록시를 설정할 수 없는 클라이언트 {#clients-without-proxy}

프록시 설정을 무시하는 클라이언트가 있습니다. 임베디드 장비, 정적 링크된 바이너리, `HTTP_PROXY`를 읽지 않는 프로그램이 그렇습니다. 이런 경우 **투명 리스너**를 띄우고 방화벽으로 트래픽을 밀어 넣으세요. 클라이언트 쪽 설정은 필요 없습니다.

gori는 가능한 곳에서는 커널에서 목적지를 복구합니다(Linux는 `SO_ORIGINAL_DST`, macOS는 root가 필요한 `pf` 조회). 연결할 머신은 이 값으로 정해집니다. 인증서에 쓰이고, 스코프가 매칭하고, History에 보이는 이름은 여전히 클라이언트의 `Host` 헤더나 TLS SNI에서 옵니다. 커널이 답하지 못하는 곳에서는 그 이름이 목적지 역할까지 합니다. 어느 출처가 정했는지는 로그에 남습니다.

`settings.json`의 `listeners`에 추가하고 `iptables` / `pf`를 그쪽으로 향하게 하면 됩니다. 설정 키와 리다이렉트 규칙은 [`listeners` 레퍼런스](/ko/reference/config/#listeners)를 참고하세요. 리다이렉트는 TCP만 잡으므로 UDP 443도 함께 막아야 합니다. 그러지 않으면 HTTP/3 클라이언트가 gori를 비켜 갑니다. 캡처되는 플로우, 스코프, 샌드박스, passthrough 목록 모두 일반 프록시 경로와 같이 동작합니다.

인증서는 여전히 클라이언트에서 신뢰해야 합니다. 투명 모드가 없애 주는 것은 프록시 *설정*이지 gori CA의 필요성이 아닙니다.

대상에 **reverse 리스너**도 쓸 수 있다면 그쪽이 낫습니다. 목적지를 직접 선언하므로 방화벽 규칙이 필요 없고, 목적지의 어느 부분도 클라이언트가 보낸 것에서 가져오지 않습니다.

프록시를 지정할 수는 있는데 HTTP 프록시는 지정할 수 없는 클라이언트라면(`ALL_PROXY=socks5://127.0.0.1:1080`, 프록시 설정이 SOCKS뿐인 런타임) **socks5 리스너**를 쓰세요. 클라이언트가 SOCKS 핸드셰이크에서 목적지를 알려 주므로 방화벽 규칙도, SNI나 `Host` 헤더에서 복구할 것도 없습니다. 핸드셰이크 이후는 투명 경로와 같이 가로챕니다. 인증 없이 `CONNECT`만 처리합니다. 거부(샌드박스가 배제한 목적지, `UDP ASSOCIATE`를 요청한 클라이언트)는 RFC 1928이 정한 응답 코드로 답하고 History에 플로우로 기록합니다. [SOCKS5 모드](/ko/reference/config/#socks5-mode)를 참고하세요.

## 피닝된 앱이 방해할 때 {#when-a-pinned-app-is-in-the-way}

gori는 모든 HTTPS 연결을 가로채므로, 인증서를 피닝하는 클라이언트(모바일 앱, 자동 업데이터, 백그라운드 에이전트)는 깨집니다. 휴대폰이나 공용 머신에서는 그런 트래픽도 함께 들어오고, 다른 것을 테스트하는 동안 실패합니다.

그 호스트들을 **TLS passthrough**에 등록하세요(Preferences → **Network & Tabs** → **Network**, 쉼표로 구분. 또는 `settings.json`의 `network.tls_passthrough`). 등록된 호스트는 불투명한 터널로 중계되어, 클라이언트가 원 서버의 실제 인증서를 보고 정상 동작합니다. 이 호스트의 트래픽은 캡처되지 않습니다.

스코프로는 안 됩니다. 스코프는 무엇을 기록하고 개입할지를 결정하며, 스코프 밖 호스트도 복호화됩니다. TLS에 손대지 않는 설정은 passthrough뿐입니다. 패턴 문법은 [`tls_passthrough` 레퍼런스](/ko/reference/config/#tls-passthrough)를 참고하세요.

프로젝트에는 **우회 호스트**도 지정할 수 있습니다([`gori run project scope sync`](/ko/reference/cli/#project-scope)의 `bypass_hosts`). AI 에이전트의 모델 API처럼, 호스트 앱의 도구가 캡처를 거치면서도 계속 동작해야 하는 경우를 위한 것입니다. TLS 패스스루와 달리 목록은 프로젝트마다 있고, 정확한 호스트와 `*.domain`만 받으며, 샌드박스보다 먼저 중계되므로 스코프 밖이어도 연결됩니다. 아무것도 기록하지 않습니다. [호스트 앱에서 실행하기](/ko/guide/mcp/#running-from-a-host-app) 참고.

우회된 호스트는 어디에도 플로우를 남기지 않으므로, 처음 중계되는 순간 상단 바에 노란 `bypass:N` 칩이 생깁니다. 칩을 클릭하거나 커맨드 팔레트에서 **TLS passthrough hosts**를 실행하면 목록이 열립니다. 호스트마다 매칭된 규칙, 처음 본 시각, 그동안의 연결 수가 함께 나옵니다. 설정이 전역이므로 이 목록도 프로젝트별이 아니라 세션 전체 기준입니다.

## origin이 프록시를 막을 때 {#tls-fingerprint}

프록시가 차단될 때는 피닝된 클라이언트와 실패하는 모습이 다릅니다. 요청은 나가는데 origin이 gori를 사이에 끼우기 전에는 보낸 적 없는 챌린지 페이지나 `403`을 돌려줍니다. 헤더와 쿠키는 브라우저의 것이므로 HTTP 쪽에는 단서가 없습니다.

원인은 한 층 아래에 있습니다. origin이 보는 ClientHello는 브라우저가 아니라 gori의 OpenSSL 핸드셰이크이고, 안티봇 스택(Cloudflare, Akamai, DataDome, PerimeterX)은 이 핸드셰이크를 JA3/JA4로 지문화합니다. 순정 OpenSSL의 hello는 Chrome처럼 보이지 않으므로, 헤더를 읽기 전에 판정이 끝납니다.

`outbound_tls`는 그 핸드셰이크의 모양을 목적지별로 바꿀 수 있습니다. 가장 빠른 형태는 프리셋입니다:

```json
{
  "outbound_tls": [
    { "host": "shop.example.com", "preset": "chrome" }
  ]
}
```

이름은 `chrome`, `firefox`, `safari`, `curl` 네 가지입니다. 각각 암호군 목록과 순서, TLS 1.3 스위트, 지원 그룹, 서명 알고리즘, 브라우저가 제안하는 `h2, http/1.1` ALPN 쌍(gori의 기본값은 프로토콜 하나만 제안하는데, 이것만으로도 눈에 띕니다), `session_ticket`·`status_request` 확장이 나타나는지 여부를 채웁니다. 규칙에 적은 값은 프리셋보다 우선하고, 각 필드는 프리셋 없이도 쓸 수 있습니다. [`outbound_tls`](/ko/reference/config/#outbound-tls) 참고.

그다음 와이어에 무엇이 나가는지 확인하세요.

```bash
gori settings tls-fingerprint shop.example.com
```

실제 dial이 만드는 것과 같은 TLS 컨텍스트에서, gori가 그 목적지로 보내는 hello의 JA3/JA4와 각 다이제스트 뒤의 원본 목록을 출력합니다.

**프리셋은 근사치로 읽으세요.** 분류기가 읽는 값 수준 필드는 전부 맞추지만, 확장 순서와 GREASE 배치는 OpenSSL이 정하고 설정할 수 없으므로 브라우저의 JA3를 바이트 단위로 재현하지는 못합니다. 그래도 순정 OpenSSL 클라이언트로 보이는 것은 대개 면할 수 있습니다. 비교는 다이제스트가 아니라 `JA4_r` 목록으로 하세요. 다이제스트는 다르게 나옵니다.

**`chrome`은 Chrome의 클라이언트 힌트도 보냅니다.** gori가 직접 보내는 `https` 요청(Repeater, Fuzzer, Discover, Authorize, Miner, `gori run`, MCP)에 `chrome` 프리셋이 걸려 있으면, Chrome이 보내는 `sec-ch-ua`·`sec-ch-ua-mobile`·`sec-ch-ua-platform` 헤더를 `User-Agent` 바로 앞에 넣습니다. 값은 그 요청의 User-Agent에서 Chrome의 브랜드 알고리즘으로 계산하므로, `$GEN.USER_AGENT`와 브랜드 목록은 언제나 같은 버전을 가리킵니다. User-Agent가 Chrome 자신이 보내는 형태가 아닐 때(Edge, Opera, 스캐너 문자열), 요청에 이미 `sec-ch-ua` 계열 헤더가 하나라도 있을 때(직접 쓴 값이 우선합니다), `--verbatim` / `verbatim: true` 전송, WebSocket 핸드셰이크, 프록시를 지나가는 트래픽에는 아무것도 넣지 않습니다. Firefox와 Safari는 클라이언트 힌트를 보내지 않으므로 그 프리셋은 아무것도 넣지 않습니다.

### 질문을 반대로 던지기 {#asking-the-question-the-other-way-round}

목적지 규칙은 gori가 어떤 origin에 항상 Chrome처럼 보이게 합니다. 규칙을 쓰기 전에는 보통 이 엔드포인트가 `chrome`일 때와 `curl`일 때 다르게 답하는지부터 알고 싶습니다. *같은 호스트*를 두고 하는 A/B 테스트입니다. 전송 사이에 규칙을 고쳐서는 알 수 없습니다. 어느 전송이 어느 설정이었는지 기록이 없고, 그 호스트로 가는 다른 모든 탭과 백그라운드 캡처의 핸드셰이크까지 함께 바뀝니다.

대신 **전송 하나 또는 실행 하나**가 자기 지문을 지정할 수 있습니다. 이 지문은 dial 시점에 해석되고 목적지 테이블은 바뀌지 않습니다. Repeater에서 플로우를 열고 TARGET 밴드가 ` TLS chrome `이 될 때까지 `␣Pt`를 눌러 전송하세요. 그다음 탭을 복제해 `curl`로 돌린 뒤 다시 전송합니다. 두 응답이 화면에 나란히 남습니다. 헤드리스로는 `gori run repeater 42 --tls-preset chrome`이고, 스윕 전체는 `gori run fuzz --tls-preset chrome`으로 지정합니다.

오버라이드는 ClientHello 모양만 바꿉니다. 목적지의 클라이언트 인증서·프로토콜 범위·`permissive`는 그대로 두므로, 비교가 "인증됨 vs 익명" 비교로 바뀌지 않습니다. 필드별 표 전체는 [전송 단위 TLS 지문](/ko/reference/cli/#per-send-tls-fingerprints)에 있고, `gori settings tls-fingerprint HOST --preset curl`은 오버라이드가 무엇을 보낼지 보내기 전에 출력해 줍니다.

## Wireshark로 와이어 복호화하기 {#tls-key-log}

History가 보여 주는 건 gori가 *파싱한* 결과입니다. 파싱이 의심스러울 때(클라이언트가 보낸 것과 다르게 중계된 h2 프레임, 쪼개진 TLS 레코드, 예상 밖의 ALPN) 유일한 근거는 와이어인데, gori의 두 구간은 모두 암호화돼 있습니다. 클라이언트 ⇄ gori는 gori의 leaf로, gori ⇄ origin은 origin의 인증서로 암호화됩니다.

`GORI_SSLKEYLOGFILE`(또는 curl·Firefox·Chromium이 이미 읽는 `SSLKEYLOGFILE`)에 파일 경로를 지정해 gori를 시작하면, 두 구간의 모든 핸드셰이크가 `http+tls://` 업스트림 프록시로 가는 TLS 구간까지 포함해 NSS 키 로그 형식으로 비밀값을 덧붙입니다.

```bash
GORI_SSLKEYLOGFILE=~/gori-keys.log gori
```

Wireshark에서 Preferences → Protocols → TLS → **(Pre)-Master-Secret log filename**을 그 파일로 지정하면 어느 구간의 캡처든 복호화됩니다. 둘 다 설정돼 있으면 `GORI_SSLKEYLOGFILE`이 우선하므로, 브라우저는 자기 파일을 계속 쓸 수 있습니다. 빈 값(`GORI_SSLKEYLOGFILE=`)이면 브라우저용 `SSLKEYLOGFILE`이 있어도 gori는 기록하지 않습니다.

**이 파일은 담긴 모든 세션을 복호화합니다.** gori는 파일을 본인만 읽을 수 있게(POSIX에서 `0600`, 브라우저가 먼저 만든 파일도 좁힘) 유지하고, 덮어쓰지 않고 이어 쓰며, 모든 표면에서 시작 시 알립니다(TUI는 경고, `gori run`과 `gori mcp`는 stderr의 `⚠` 줄). 디렉터리·FIFO·장치 경로는 거부하고, 첫 쓰기 오류가 나면 연결은 건드리지 않은 채 기록만 끕니다. 환경 변수로만 켭니다. 설정 항목은 없고, MCP 도구로도 켤 수 없습니다.

## Project 탭 {#project-tab}

**Project** 탭의 개요 아래에는 서브탭 스트립이 있습니다. `←`/`→`로 카드를 바꾸고, `↓`/`Enter`로 열려 있는 카드 안으로 들어가며, `Esc`(또는 맨 위에서 `↑`)로 다시 스트립으로 올라옵니다.

개요 밴드는 프로젝트 정보를 담습니다. 이름, 디렉터리, 레지스트리 short id와 바인딩된
워크스페이스, 캡처 여부가 함께 표시되는 프록시 주소, 플로우/바이트 수, 확인된 이슈(미검토 Probe
발견 수 병기), DB 크기, 생성 시각과 마지막 활동, Probe가 식별한 기술 스택입니다. 넓은
터미널에서는 2열로 배치되고, 좁으면 그룹별 요약 한 줄로 접힙니다. 창이 좁아지면 세부 표현만
줄고 정보는 남습니다.


<figure class="tui-shot">
  <img src="/images/tui/project.svg" alt="개요, 한눈에 보는 상태 바, 스코프, 호스트 오버라이드, 환경 변수, 설명, 네트워크, 활동 패널을 갖춘 gori Project 탭" width="1206" height="520" loading="lazy" decoding="async">
  <figcaption><strong>Project</strong> 홈: 개요와 한눈에 보는 상태, 그리고 스코프, 호스트 오버라이드, 환경 변수, 프로젝트별 네트워크 설정, 활동 피드 패널.</figcaption>
</figure>

| 서브탭 | 용도 |
|------|---------|
| **Description** | 자유 형식 프로젝트 노트 |
| **Scope** | include/exclude 규칙 (호스트, 문자열, 정규식) |
| **Host overrides** | 프로젝트별 접속 맵 |
| **Env** | 아웃바운드 요청을 위한 프로젝트별 `$ENV.KEY` 변수. [Repeater & Fuzzer](/ko/guide/repeater-and-fuzzer/#environment-variables) 참고 |
| **Project settings** | scope 렌즈 + **샌드박스** 토글, 전역 Settings 기본값을 재정의하는 프로젝트별 네트워크 고정(bind, 업스트림 프록시, 타임아웃, 캡처 한도), 그리고 gRPC [`.proto` 스키마](#proto-schema) 경로 |
| **Activity** | 이 프로젝트에 누가 무엇을 바꿨는지. 추가 전용 이벤트 피드를 최신순으로. 설정 변경(스코프 규칙, 샌드박스, host override, `$ENV.KEY` 변수, rewrite 규칙, 네트워크 고정)은 어디서 바꾸든 기록되고, 각 행에 변경한 **주체**(`tui` · `cli` · `agent`)가 나옵니다. 백그라운드 작업 결과와 에이전트 도구 호출도 함께 들어오고, 붙어 있는 에이전트에게 보낸 오퍼레이터 메시지도 마찬가지입니다(source `operator`, 전달마다 한 행, 어느 경로로 나갔는지 또는 왜 못 나갔는지 밝힘). 스크립트의 [`gori run notify`](/ko/reference/cli/#run-notify) 한 줄은 source `script`로 들어옵니다. `s` source, `l` level, `a` actor, `/` 텍스트로 필터하고 `↵`로 이벤트가 가리키는 플로우·세션을 열며, `⇧X`로 피드를 비웁니다(에이전트 감사 기록도 함께 사라지므로 먼저 확인을 묻습니다). `⇧X`는 History·Probe 이슈·Issues 목록·Authorize 큐를 비우는 키와 같으며, 각각 자기 탭 안에서만 동작합니다. 소문자 `c`는 다른 곳처럼 캡처 토글로 남습니다. 알림을 띄우지 *않고* 실패한 훅이나 세션 바인딩이 보이는 곳입니다 |

스코프 규칙과 호스트 오버라이드는 스크립트로도 다룰 수 있습니다. `gori run project scope add --kind=include --type=host --pattern=api.example.com`, `gori run project host-override add --host=api.example.com --ip=10.0.0.1`을 씁니다. 전체 플래그는 [CLI Reference](/ko/reference/cli/#run-project)에 있습니다.

## 다음 단계 {#next-steps}

- [Repeater & Fuzzer](/ko/guide/repeater-and-fuzzer/): 캡처한 플로우를 다룹니다
- [Decoder](/ko/guide/decoder/): TUI를 벗어나지 않고 인코드, 디코드, 해시
- [Scanning & Issues](/ko/guide/scanning/): 자동 및 수동 분석
- [Query Language](/ko/reference/query-language/): 전체 필터 문법
