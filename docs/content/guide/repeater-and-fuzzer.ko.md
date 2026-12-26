+++
title = "Repeater & Fuzzer"
description = "요청 워크벤치와 Intruder 스타일 Fuzzer를, TUI와 헤드리스에서 다룹니다."
weight = 20

[extra]
group = "핵심"
shot = "repeater"
+++

흥미로운 플로우를 캡처했다면 **Repeater**와 **Fuzzer**에서 테스트합니다.

## Repeater {#repeater}

Repeater는 요청 워크벤치입니다. 플로우를 보내고, 요청의 어느 부분이든 편집한 뒤, 다시 보냅니다. 응답, 소요 시간, 이전 응답과의 diff가 나란히 표시됩니다. 세션은 프로젝트와 함께 유지되므로 나중에 다시 돌아올 수 있습니다.

Space → **Past sends…**(`H`)는 현재 탭에서 보낸 요청을 최신순으로 시각, 상태, 크기, 요청 줄, 그리고 바로 앞 전송과 달라진 부분(`Cookie, body changed`)과 함께 보여줍니다. `Enter`를 누르면 탭이 고른 시점으로 돌아갑니다. 요청은 보낸 그대로(`$ENV` 토큰은 펼치지 않은 채) 편집기에, 응답은 응답 패널에 들어가고, 세션에도 저장됩니다. 요청 패널에서 실행 취소하면 덮어쓴 요청 텍스트가 돌아오고, target과 플래그는 복원된 상태로 남습니다. 거기서 다시 보내면 새 항목이 추가되고 이후 기록도 남습니다. 탭마다 최근 50개를, 요청과 응답을 합쳐 64MB까지, 이번 세션 동안만 기억하며 프로젝트에는 저장하지 않습니다. WebSocket, gRPC, 디코드 탭은 기록하지 않습니다.

**리다이렉트를 한 홉씩 따라갈** 수 있습니다. 응답이 `Location`이 있는 `301`, `302`, `303`, `307`, `308`이면 탭의 어느 패널에서든 Space → **Follow redirect**(`F`)가 같은 요청의 대상을 `Location`으로 바꿔 탭에 넣고 `Ctrl-R`처럼 보냅니다. 그래서 다른 전송과 똑같이 **Past sends…**, History, diff에 남습니다. `303`, 그리고 `301`/`302`의 `POST`는 본문과 `Content-Length`/`Content-Type`/`Transfer-Encoding`/`Content-Encoding` 없이 `GET`이 되고, `307`/`308`은 메서드와 본문을 그대로 둡니다. 나머지 헤더는 쓴 그대로 남고, `Host`는 authority가 바뀔 때만 바뀝니다. 다른 오리진으로 가는 홉은 target도 옮기며, `Cookie`, `Authorization`, `Proxy-Authorization`, `X-Amz-Security-Token`과 활성 세션 슬롯 없이 나갑니다. `http` → `https` 업그레이드는 `Location`이 target이 접속하는 호스트를 가리킬 때만 이를 유지하고, 빠진 것은 상태줄에 표시됩니다. 한 홉이 세션 슬롯 없이 나간 뒤에는 target을 바꾸거나 다른 요청을 불러올 때까지 그 target에서 누르는 다음 홉도 슬롯 없이 나갑니다. 일반 `Ctrl-R`은 여전히 슬롯과 함께 보냅니다. 응답 이후 target이나 전송 방식이 바뀌었다면 다시 보낼 때까지 거부합니다. 요청 줄에 공백이나 제어 바이트를 넣거나 gori가 토큰으로 펼칠 텍스트(`$ENV.X`, `$BIND.X`, `§`)를 담은 `Location`은 이유와 함께 거부하고 탭은 그대로 둡니다. 한 번 누르면 한 홉이고, 요청 패널의 `Ctrl-Z`로 덮어쓴 요청을 되돌립니다. 홉이 target을 옮겼다면 target도 함께 돌아옵니다. [다시 실행](/ko/guide/hotkeys/#undo)하면 다시 그 홉으로 갑니다.

**curl 명령을 붙여넣어** 시작할 수도 있습니다. Space → **Paste cURL**(`U`)이나 팔레트에서 붙여넣기 상자를 열고 붙여넣은 뒤 `Enter`를 누르면 요청마다 새 서브탭이 열립니다. 모든 플래그를 curl과 같은 의미로 읽고(`-b`는 쿠키, `-d`는 본문, `-u`는 basic 인증, `-G`는 데이터를 쿼리로 옮김), `-H` 줄은 입력한 그대로 순서도 유지하며, curl이 기본으로 붙이는 `User-Agent`/`Accept`는 넣지 않습니다. 그래서 **Copy as → cURL**로 내보낸 요청이 바이트 그대로 돌아옵니다. 셸처럼 `\`로 끝나거나 따옴표가 열린 명령에서는 `Enter`가 다음 줄로 이어집니다. 전송 플래그(`-k`, `-x`, `-L`, `--resolve`, 타임아웃)는 gori가 자체 네트워크 설정으로 보내므로 무시하고 상태줄에 표시하며, 로컬 파일을 읽는 플래그(`-d @body.json`, `-F f=@a.png`, `-T`)는 이유와 함께 거부합니다. gori는 명령을 해석할 뿐 실행하지 않습니다. 요청 안에 `§…¦exec:…§` 마커가 있어 보낼 때 프로그램을 실행하게 된다면, 상자가 그 프로그램을 보여 주고 `Enter`를 한 번 더 눌러야 탭을 엽니다.

**GraphQL 엔드포인트에 스키마를 물어보는** 쿼리도 직접 칠 필요가 없습니다. 그 엔드포인트로 가는 요청이 담긴 탭에서 `Ctrl-P` → **GraphQL: insert introspection query**를 고르면, 요청이 같은 경로로 표준 introspection 쿼리(GraphiQL이 보내는 쿼리)를 `POST`하는 요청으로 바뀝니다. 대상, 활성 세션 슬롯, 그 밖의 모든 헤더는 각자의 줄 끝까지 그대로 남으므로, 쿼리는 지금 테스트 중인 세션으로 나갑니다. 바뀌는 것은 `Content-Type`과 `Content-Length`뿐이고(새 바디는 일반 JSON으로 나가므로 `Transfer-Encoding`이나 `Content-Encoding`은 빠집니다), GET 바인딩의 `query`/`variables`/`operationName`/`extensions` 파라미터는 요청 줄에서 빠집니다. **GraphQL: insert legacy introspection query**는 모르는 필드 하나 때문에 쿼리 전체를 실패시키는 구형 서버를 위해 `subscriptionType`과 directives 블록을 뺍니다. 어느 쪽이든 되돌릴 수 있는 편집 한 번(`Ctrl-Z`)이고, `Ctrl-R`을 누르기 전에는 아무것도 보내지 않습니다. hex·WebSocket·gRPC·SAML 탭이나 아직 `%%%`로 나눈 요청 여러 개를 담은 탭에서는 이유와 함께 거부합니다.

**GraphQL의 요청당 rate limit을 시험하려면** `Ctrl-P` → <strong>GraphQL: multiply operation (batched array)</strong>로 탭의 operation 100개를 배치 JSON 배열 하나에 담고, <strong>GraphQL: multiply operation (aliased)</strong>로 최상위 필드를 한 문서 안에서 `aN:` 별칭 100개로 반복합니다. operation만 다시 쓰므로 변수, `operationName`, 헤더는 그대로입니다(자동 길이가 켜져 있으면 Content-Length는 본문을 따릅니다). 복사본 수는 `Ctrl-R` 전에 편집기에서 줄이면 됩니다. 어느 쪽이든 되돌릴 수 있는 한 번의 편집이며 TUI 전용입니다. 이미 배치인 본문, form이나 GET 요청은 이유와 함께 거부되고, aliased 형식은 fragment나 operation이 여러 개인 본문도 거부합니다.

**요청 일부를 그 자리에서 인코딩할 수 있습니다.** REQUEST 패널이나 Fuzzer의 TEMPLATE에서 글자를 선택하고 `Ctrl-P` → <strong>Encode selection…</strong>을 열면 URL, URL(모든 바이트), Base64, HTML, URL 디코드 결과가 나란히 나옵니다. `Enter`를 누르면 고른 결과가 선택 영역을 대신하고, `Ctrl-Z` 한 번으로 되돌립니다.

**diff는 한 줄짜리 JSON을 펼쳐서 비교합니다.** 응답과 원본이 모두 JSON이고 하나라도 한 줄이면 `Shift-D`가 먼저 필드마다 줄을 나눕니다. 그래서 필드 하나가 바뀌면 그 줄만 바뀐 것으로 나옵니다. 펼쳤다는 사실은 첫 줄에 표시됩니다. 원래 줄을 그대로 쓰는 경우는 [`run compare`](/ko/reference/cli/#run-compare)에 있습니다.

CSRF, content-type 혼동, XXE, WAF 테스트를 위해 **메서드나 본문 인코딩을 바꿀 때** 요청을 다시 칠 필요가 없습니다. `Ctrl-P` → <strong>Change request method (GET ↔ POST)</strong>는 `GET`이나 `HEAD`를 쿼리를 폼 본문으로 담은 `POST`로, 그 밖의 메서드는 폼 본문을 쿼리로 옮긴 `GET`으로 바꿉니다. 옮겨 가는 바이트는 쓴 그대로이며, 잘못된 `%zz`도 마찬가지입니다. **Convert body to JSON**, **…to form-urlencoded**, **…to multipart**, **…to XML**은 `Content-Type`이 가리키는 본문을 다시 인코딩합니다. JSON으로 갈 때 폼 값은 퍼센트 디코딩되고, 반복된 이름은 배열이 되며, 중첩된 JSON은 대괄호 이름(`user[name]=x`, `ids[]=1`)이 되고, 숫자는 자릿수를 그대로 유지하며, XML은 이름마다 요소 하나를 둔 `<root>`가 됩니다. XML을 읽을 때 루트 요소의 이름은 버려지고(내보낼 때는 필드를 `<root>`로 감쌉니다), 공백만 든 잎 요소는 빈 값으로 읽힙니다. `Content-Type`은 제자리에서 바뀝니다. 자동 Content-Length가 켜져 있으면 `Content-Length`가 새 본문을 따르고, 꺼져 있으면 두 동작 모두 `Content-Length`를 둔 그대로 두며 상태줄에 그렇다고 알립니다. 나머지 헤더는 그대로입니다. `$ENV`/`$BIND`/`$GEN` 토큰과 `§…§` 마커는 텍스트로 남아 `Ctrl-R`에서 그대로 펼쳐지고, 마커는 `&`, `=`, `%`를 담아도 필드 하나로 남습니다. `§`를 마커로 선언하지 않은 캡처 탭에서는(REQUEST 테두리에 표시됩니다) 와이어에서처럼 여기서도 `§`가 평범한 바이트입니다. 각각 되돌릴 수 있는 편집 한 번이고, `Ctrl-R`을 누르기 전에는 아무것도 보내지 않습니다. 본문을 충실하게 변환할 수 없으면 상태줄에 이유가 나오고 탭은 그대로 남습니다. chunked나 압축된 본문, 선언한 형식으로 파싱되지 않는 본문, 최상위가 객체가 아닌 JSON, `Content-Disposition`이 `form-data`와 평범한 `name` 하나를 넘는 multipart 파트(파일, `filename*`, 백슬래시 이스케이프, 그 밖의 파라미터), multipart preamble·epilogue가 그렇습니다. 속성·네임스페이스·혼합 콘텐츠가 있는 XML, JSON이나 XML이 담을 수 없는 값, multipart 파트 이름 안의 토큰이나 마커도 마찬가지입니다. 디코딩하면 토큰이 되는 이스케이프(`%24ENV.X`, `\u0024ENV.X`, `&#36;ENV.X`)도 거부합니다. 원본은 그 `$`를 데이터라고 했으니 직접 변환하세요. 날것의 `#`가 든 본문을 쿼리로 옮기는 것도 나머지가 프래그먼트가 되므로 거부합니다. GraphQL 탭에서는 decoded 패널이 새 본문을 따라가고, 본문이 더는 GraphQL로 읽히지 않으면(XML·multipart) 닫혀서 decoded 편집이 변환된 본문을 덮어쓰지 못합니다. hex·WebSocket·gRPC·SAML 탭이나 아직 `%%%`로 나눈 요청 여러 개를 담은 탭도 거부합니다. `gori run send --change-method --body-as=ENC`와 MCP `send_request{change_method, body_as}`도 전송 전에 같은 방식으로 다시 씁니다.

요청 텍스트로 쓸 수 없는 request smuggling이나 헤더 인젝션을 시험할 때는 **HTTP/2·HTTP/3 필드 목록을 그대로 보낼 수 있습니다**. REQUEST 패널에 포커스를 두고 `Ctrl-P` → **Edit request as an HTTP/2 field list**를 고르면 요청이 새 서브탭에 JSON으로 열립니다. 한 줄에 `[name, value]` 쌍 하나이고 `body`가 뒤따릅니다(바이너리면 `body_base64`). 각 쌍은 적힌 순서와 내용 그대로 필드 하나로 나갑니다. 중복되거나 늦게 오거나 알 수 없는 의사 헤더, 대상과 다른 `:scheme`, 대문자 이름, 틀린 `content-length`, 이름이나 값 안의 CR·LF·NUL(`\r`, `\n`, `\u0000`으로 입력)까지 모두 보낼 수 있습니다. `["foo", "bar\r\nTransfer-Encoding: chunked"]`는 필드 하나로 남지만, 같은 텍스트를 일반 HTTP/2 탭에 쓰면 헤더 두 개가 됩니다. 요청 안의 `$ENV` 토큰과 `§…§` 체인은 목록을 열 때 풀리고, 그 뒤로는 아무것도 해석하지 않습니다. `$BIND`와 `$GEN` 토큰은 글자 그대로 목록에 남으므로 직접 값으로 바꿔야 하고, 마커, 세션 슬롯, 자동 Content-Length는 이 탭에 적용되지 않습니다. `Ctrl-V`는 HTTP/2와 HTTP/3을 오갑니다. 필드 목록이 아닌 문서는 이유와 함께 거부하고 아무것도 보내지 않습니다. 이 탭은 프로젝트에 저장되지 않으며, 열어 둔 채 gori를 끄거나 프로젝트를 나가려 하면 먼저 묻습니다. 목록을 남기려면 파일로 복사하세요. [`gori run repeater h2 --fields`](/ko/reference/cli/)는 HTTP/2로 보내고, HTTP/3으로 보내려면 MCP `send_request`에 `fields`를 `h2_fields`로 넘기고 `http3: true`를 주면 됩니다. History에는 HTTP/1.1 텍스트로 기록되므로 그 기록으로는 같은 요청을 재현할 수 없습니다. race, minimize, Fuzzer처럼 요청을 텍스트로 읽는 도구는 이 탭을 거부합니다. hex·WebSocket·gRPC 탭과 아직 `%%%`로 나눈 요청 여러 개를 담은 탭은 이 방식으로 열 수 없습니다.

세션이 수십 개 쌓이면 칩 스트립이 스크롤되고, `←`/`→`로 하나씩 넘겨 찾기는 느립니다. 스트립 위 어느 칩에서든 <strong>`f`</strong>를 누르면 전체 세션 목록이 뜹니다. 타이핑하면 이름·메서드·경로·대상 호스트·`#태그`로 걸러지고, 번호를 치면 그 번호의 탭이 선택됩니다. `Enter`로 고른 세션으로 점프합니다. 같은 목록을 스트립 왼쪽 끝의 <strong>`⌕`</strong>로도 엽니다. 클릭하거나, 첫 칩에서 `←`로 이동하면 됩니다. 모든 워크벤치 스트립(Fuzzer, Notes, Decoder, JWT, Cookie, Comparer, Miner, Sequencer)에 둘 다 있습니다.

서브탭은 일괄 처리를 위해 **마크**할 수도 있습니다. 스트립에서 `t`는 커서가 있는 칩을 마크하고 오른쪽으로 한 칸 이동하며, `Shift-T`는 `/` 필터가 보여주는 칩을 전부 마크하고, `Esc`는 스트립을 떠나기 전에 먼저 마크를 지웁니다. 마크된 칩에는 `▌` 막대가 붙습니다. 마크는 서브탭 동작이 무엇에 작용하는지를 바꾸고, 동작의 종류는 그대로 둡니다. History 목록도 같은 규칙을 따릅니다.

> 대상은 **마크가 있으면 마크 전부, 없으면 활성 칩**

`Shift-T` → `Ctrl-W`는 열린 세션 전부를 confirm 한 번으로 닫고, `Ctrl-R`은 마크된 세션을 카드에서 고른 방식으로 보내며(아래 참고), `Space` → `d`는 전부 복제하고, `Space` → `g`는 입력한 태그를 전부에 붙입니다(스트립의 `t`도, 메뉴의 `t`도 마크이므로 태그는 별도의 글자를 씁니다). 본문 패널에서는 같은 행이 `Space` → `T`(**Sub-tabs…**) 한 단계 아래에 있습니다. 스트립에서 연 space 메뉴는 제목이 `SPACE · 3 MARKED`가 되고 항목 이름도 바뀝니다(`Close 3 sub-tabs`, `Send 3 sub-tabs`). 단일 대상으로 남는 동작에는 `(cursor)`가 붙습니다. 필터가 가리고 있는 마크는 confirm과 전송 카드에 따로 표시됩니다. 모든 워크벤치 스트립(Fuzzer, Notes, Decoder, JWT, Cookie, Comparer, Miner, Sequencer)이 같은 방식으로 마크·닫기를 하고, Sequencer를 뺀 나머지는 복제도 합니다. 전송은 Repeater에서만 합니다.

**요청 여러 개를 함께 보내기.** 서브탭을 두 개 이상(최대 20개) 마크하고 `Ctrl-R`을 누르면 어떻게 보낼지 묻는 카드가 뜹니다. `Enter`는 첫 번째 방식입니다.

| 선택 | 하는 일 |
|---|---|
| `s` **Separately** | 요청마다 자기 연결로 보냅니다. |
| `o` **One connection** | keep-alive 연결 하나로 스트립 순서대로 차례차례 보냅니다. 연결 재사용을 시험할 때 씁니다. HTTP/1.1에서만 됩니다. |
| `a` **At once** | 동기화된 레이스입니다. HTTP/1.1에서는 요청마다 자기 연결을 쓰고 마지막 바이트를 함께 풉니다. HTTP/2나 HTTP/3에서는 single-packet 전송 한 번입니다. |
| `t` **Timing A vs B** | 서브탭 정확히 두 개 중 어느 쪽의 응답이 더 느린지 비교합니다(아래 참고). |

응답은 각자 보낸 탭에 열리고, 탭이 마크되어 있는 동안 스트립의 이름 옆에 상태 코드가 붙습니다(`▌1:login 200  ▌2:cart 401`). 마크한 탭으로 쓸 수 없는 방식은 이유와 함께 흐리게 표시됩니다. **Separately**를 뺀 나머지는 오리진, 전송, SNI, TLS 프리셋이 모두 같아야 하고, `$` 토큰이 든 캡처 원본과 직접 쓰거나 고친 탭을 섞을 수 없으며, `§…§` 마커가 없어야 합니다. 마크가 바뀌기 전까지 카드는 마지막으로 고른 방식에서 열립니다. 마크가 없거나 하나뿐이면 `Ctrl-R`은 카드 없이 그 요청을 보냅니다. 헤드리스에서 레이스는 `gori run repeater race <id> <id>…`([CLI Reference](/ko/reference/cli/#run-repeater)), MCP에서는 `race_requests`입니다.

예전에 패널 하나에 요청 여러 개를 단독 `%%%` 줄로 나눠 저장한 세션에서 `Ctrl-R`을 누르면, 요청마다 서브탭으로 열지 묻습니다. 원래 세션은 그대로 남습니다.

**Timing A vs B**는 마크한 서브탭 두 개를 비교하는 **차등 타이밍** 테스트입니다. 스트립에서 앞쪽 칩이 A, 뒤쪽 칩이 B입니다. 보낼 쌍의 개수를 묻고(기본 30, 최대 500), 워밍업 쌍 3개를 버린 뒤, 매번 레이스처럼 A와 B를 함께 풀어 보냅니다(HTTP/2와 HTTP/3은 연결 하나로 single-packet, HTTP/1.1은 연결 둘로 last-byte sync). 그래서 네트워크와 서버 부하의 흔들림이 양쪽에 똑같이 걸립니다. 판정은 지연 시간이 아니라 **응답 순서**로 내립니다. A가 B보다 늦게 도착한 쌍이 몇 개인지를 세고, 양측 부호 검정이 p < 0.01을 넘어야 느린 쪽을 지목합니다. 카드는 `A consistently slower`, `B consistently slower`, `no measurable difference`, 또는 양쪽 응답이 모두 온 쌍이 20개 미만이면 `inconclusive`를 보여 주고, 그 옆에 변형별 최솟값·사분위수·최댓값과 분포를 함께 보여 줍니다. 어느 한쪽이 오류를 낸 쌍은 버립니다. 레이스와 마찬가지로 두 탭은 같은 오리진과 전송을 써야 하고, 실행 중에는 `Esc`로 취소합니다. 헤드리스에서는 `gori run repeater timing <idA> <idB>`(`--count`, `--warmup`, 레이스 대신 A와 B를 번갈아 순서를 바꿔 가며 차례로 보내는 `--interleaved`, `--format json`), MCP에서는 `timing_requests`입니다.

<figure class="tui-shot">
  <img src="/images/tui/repeater.svg" alt="Repeater 왼쪽에 X-Gori-Test 헤더를 추가한 example.com HTTP/2 요청이 있고 오른쪽에 200 응답과 HTML 본문이 보입니다." width="1206" height="520">
  <figcaption><strong>Repeater</strong> 왼쪽에서 요청을 편집하고 <kbd>Ctrl-R</kbd>로 전송하세요. 오른쪽에 응답과 소요 시간이 표시됩니다.</figcaption>
</figure>

Repeater는 HTTP/1 외의 프로토콜도 다룹니다.

- **HTTP/2** 요청은 실제 h2 연결로 재전송됩니다.
- **HTTP/3** 요청은 QUIC으로 나갑니다. HTTP/3으로 캡처한 플로우에서 연 탭은 처음부터 HTTP/3이고, 다른 탭은 `Space` `P` `3`(**Protocol…** → **Toggle HTTP/3**)으로 HTTP/3으로 바꾸거나 HTTP/1.1로 되돌립니다. 그러면 TARGET 띠의 전송 칩이 `HTTP/3`으로 바뀌고, 이 선택은 세션과 함께 저장됩니다. HTTP/3을 켜면 HTTP/2는 꺼집니다. `Ctrl-V`는 그대로 HTTP/1.1 ↔ HTTP/2를 바꾸며, HTTP/3 탭에서 누르면 HTTP/1.1로 돌아갑니다. QUIC은 항상 암호화되므로 `http://` 대상은 HTTP/3으로 보낼 수 없습니다. 켤 때 상태 줄이 그렇게 알려 주고, 대상이 `https://`가 될 때까지 전송은 거부됩니다. WebSocket 탭은 HTTP/3을 거부하며(gori에는 WebSocket-over-HTTP/3 클라이언트가 없습니다, RFC 9220), 전송이 고정된 gRPC 탭도 마찬가지입니다. send group은 여전히 HTTP/1.1 전용입니다.
- **WebSocket** 리피터는 세션이 담고 있는 핸드셰이크(HTTP/1.1 위의 RFC 6455 `Upgrade:` 요청이든, HTTP/2 위의 RFC 8441 확장 `CONNECT`든)로 소켓을 연 뒤 메시지를 **한 번에 하나씩** 재생합니다. 하나를 보내고, 서버의 응답이 잠잠해질 때까지 받아낸 뒤 다음 메시지를 보냅니다.
- **gRPC** 리피터는 프레이밍된 메시지에 HTTP/2 엔진을 재사용합니다. 단항(unary) 호출(정확히 하나의 프레이밍된 메시지)은 `^X`로 페이로드를 헥스 편집할 수 있고, 디스크립터 셋이 그 rpc를 선언하고 있다면 `␣Pf`로 **필드 단위** 편집도 됩니다. 스키마가 아는 필드를 골라 값을 입력하면 그 필드만 다시 인코딩되고 나머지 바이트는 캡처에서 그대로 복사됩니다([`.proto`를 렌즈로](/ko/guide/proxy/#proto-schema)). 압축된 메시지(`grpc-encoding: gzip` 또는 `deflate`)는 폼에 표시할 때 풀리고, 편집을 적용하면 같은 코덱으로 다시 압축되며 플래그도 유지됩니다. 옥텟이 캡처된 deflate 스트림과 더 이상 같지 않으므로 폼의 상태 줄과 트랜스크립트(`re-compressed gzip`)에 표시됩니다. `^X`는 여전히 캡처된 압축 바이트를 편집합니다. 디스크립터 셋이 있으면 `Ctrl-P` → **Edit gRPC message as JSON**으로 메시지 전체를 `$EDITOR`에서 proto3 JSON으로 편집하고 캡처에 없던 필드도 추가할 수 있습니다. **Add gRPC field**는 `path=value`로 필드 하나를 설정하거나 추가하고 `-path`로 지우며, 스키마가 없으면 필드 번호로 지정합니다. `gori run repeater send --grpc-field` / MCP `grpc_fields`도 같은 스펙을 받습니다([필드 추가](/ko/guide/proxy/#proto-schema)). 메시지가 0개이거나 여러 개인 본문은 그대로 재전송됩니다. 메시지 앞의 5바이트 길이 접두사는 요청 카드의 `␣Pr:FRAME` 토글이 결정합니다. 이 탭에서는 기본값이 **켜짐**이라, 편집한 단항 메시지가 올바른 형식으로 나가고 원본 서버가 호출을 받아들입니다. **끄면** 편집한 페이로드 앞에 캡처된 접두사가 붙습니다. 페이로드와 어긋나는 접두사는 표준적인 gRPC 파서 테스트입니다. 헤드리스에서는 기본값이 반대입니다. `gori run repeater send`(MCP `send_request`)는 `--reframe-grpc` / `reframe_grpc: true`를 주지 않는 한 접두사를 캡처된 그대로 보냅니다.
- **decode** 모드는 편집된 SAML / GraphQL 페이로드를 전송 시 다시 인코드합니다. (JWT를 디코드하거나 편집하려면 [JWT](/ko/guide/jwt/) 탭으로 보내세요. Decoder의 `jwt-decode`는 읽기만 합니다.) SAML 창의 편집을 되돌리면 캡처한 파라미터가 바이트 그대로 나갑니다.
- **SAML** 탭에서 `Ctrl-P` → **SAML: signature-bypass variants**를 실행하면 [`gori run saml`의 변형](/ko/reference/cli/#run-saml)이 목록으로 나오고, 고른 변형이 DECODED에 들어갑니다. 먼저 **NameID**에 위조할 사용자를 입력하세요. 비워 두면 위조한 사본에도 원래 사용자가 들어가므로 로그인에 성공해도 확인되는 것이 없습니다. 응답에 맞지 않는 변형은 흐리게 표시되고 이유가 나옵니다. `Ctrl-R`을 누르기 전에는 아무것도 전송되지 않고, `Ctrl-Z`를 누르면 고르기 전으로 돌아갑니다. 다음 변형은 다시 원본에서 만들며 직전 변형에서 고친 내용은 교체됩니다. 사용자를 속성에서 읽는 서버를 시험한다면 변형을 고른 뒤 그때마다 고치세요.

WebSocket에서는 이 "하나씩" 순서가 중요합니다. 세 번째 메시지가 두 번째의 응답에 의존하는 스크립트는 gori가 그 사이에 기다려야 제대로 재생되고, 트랜스크립트도 와이어 순서대로 읽힙니다. 그 결과는 세 가지입니다.

- **메시지마다 정적 구간이 최소 한 번 듭니다**(기본값은 서버 침묵 3초). 아무것도 응답하지 않는 서버를 상대로 한 긴 스크립트가 가장 느린 경우입니다.
- **상대가 멈추면 gori도 멈춥니다.** 서버가 `CLOSE`를 보내거나 연결이 끊기면, 남은 스크립트는 보내지 않습니다. RFC 6455는 `CLOSE` 이후의 데이터 프레임을 금지합니다. 결과에는 몇 개가 나갔는지가 적힙니다.
- **직접 쓴 `CLOSE`에서는 멈추지 않습니다.** 자신의 `CLOSE` 뒤에 데이터를 보내는 것은 프로토콜 테스트이고, Repeater는 마스킹하지 않은 프레임, 홀로 있는 continuation, 페이로드와 어긋나는 길이 헤더처럼 이것도 보내게 해 줍니다.

스크립트 송신에서는 `permessage-deflate`를 선택할 수 있습니다. TUI Repeater의 <strong>Protocol…</strong>에서 **Toggle WebSocket compression**을 켜거나(현재 탭에만 적용), CLI에서 `gori run repeater send ID --ws-deflate` / `gori run fuzz … --ws-deflate`를 사용하세요. MCP에서는 `send_websocket` 또는 `fuzz_start`에 `ws_deflate:true`를 전달합니다. 서버가 `server_no_context_takeover`에 동의해야 하며, 메시지마다 독립적으로 압축합니다. 서버가 압축을 거절하면 평문으로 보냅니다. 지속 연결인 Live session에는 적용되지 않습니다. TUI Fuzzer에는 현재 WebSocket 메시지 스크립트 편집 UI가 없습니다.

일반 TEXT/BINARY 메시지만 자동 압축합니다. RSV 비트(`rsv=0` 포함), FIN, 선언 길이 등 프레임 모양을 직접 지정한 메시지와 제어 프레임은 그대로 보냅니다. 수신 메시지는 조각을 합친 뒤 압축을 해제해 transcript와 Fuzzer 매칭에 사용합니다. 와이어의 RSV1은 유지하고, 압축을 해제한 JSON transcript 행에는 `compressed:true`를 표시합니다. 협상 결과는 핸드셰이크 note에 나옵니다. 압축 해제는 기존 WebSocket 수신 예산인 8 MiB를 공유하고, 메시지당 DEFLATE 스트림도 64개로 제한합니다.

캡처 프록시는 여전히 기본적으로 압축을 끕니다. Match & Replace head 규칙으로 확장 제안을 복원할 수 있지만, 그 경우 캡처에는 확장으로 인코딩된 바이트가 저장됩니다. 해당 프레임은 자동으로 다시 압축하지 않고 기록된 모양 그대로 재생합니다.

#### 라이브 세션 {#websocket-live-session}

위의 스크립트 재생은 메시지마다 다시 다이얼합니다. Burp의 WebSocket Repeater처럼 소켓 하나를 열어 둔 채 그 위에서 대화하려면 <strong>Live session (keep open)</strong>을 켜세요. `Space` → `P` **Protocol…**, 그다음 **Live session**(`o`)에 있습니다. 핸드셰이크에 붙는 sticky 토글입니다. 켜면 `^R`이 스크립트를 돌리는 대신 한 번 연결해 소켓을 열어 둡니다. 왼쪽 MESSAGES 목록이 작성 칸이 됩니다. `↵`는 커서 줄을, `^R`은 모든 줄을 순서대로 보내고, 보낸 줄마다 오른쪽 끝에 `✓ ss.mmm`이 표시됩니다. 오른쪽 TRANSCRIPT는 프레임이 도착하는 대로 양방향을 흘려보내며, 보낸 것은 `ss.mmm → …`, 서버가 보낸 것은 `← …`로, gori가 대신 답한 하트비트에는 `↺`가 붙습니다. 소켓이 열려 있는 동안 MESSAGES 제목은 `● LIVE`, TRANSCRIPT 제목은 `● open <기간>`을 보여 주고, 상태 바에는 URL과 `↑보냄 ↓받음`, 기간이 실립니다. `Ctrl-P` → <strong>Send WS message as binary (hex)</strong>는 커서 줄을 헥스로 읽어 바이너리 프레임으로 보냅니다.

**Live session**을 끄면 연결이 끊어지고(gori가 `CLOSE`를 보낸 뒤 끊습니다), 서브탭을 닫거나 프로젝트를 떠나거나 종료할 때도 소켓이 닫힙니다. **Engine.IO heartbeat**(`Space` → `P`, 그다음 `b`)는 세션이 열려 있는 동안 서버의 Engine.IO 핑(`2`)에 퐁(`3`)으로 대신 답해, 앱 수준 하트비트를 놓쳐 긴 소켓이 끊기지 않게 합니다. 기본값은 꺼짐이고 다음 연결부터 적용됩니다. 트랜스크립트는 메모리에만 두고 상한이 있습니다. 긴 세션은 가장 오래된 줄부터 버리며 몇 개를 버렸는지 알려 줍니다. 모든 Repeater WebSocket 전송과 마찬가지로 History에는 아무것도 기록되지 않습니다.

명령줄에서 Repeater를 실행하거나, `repeater ws`로 WebSocket 세션을 열어 둘 수 있습니다.

```bash
gori run repeater <flow-id> --target https://staging.example.com --diff
gori run repeater ws <repeater-id> --engine-io --for 30s
```

## 환경 변수 {#environment-variables}

아웃바운드 요청에 쓰는 토큰은 네임스페이스로 구분되는 세 종류입니다.

| 토큰 | 해석 대상 | 시점 |
|------|-----------|------|
| `$ENV.KEY` | 전역 또는 프로젝트 환경 변수 | 빌드 시점, 요청을 구성하기 전 |
| `$BIND.NAME` | extract 규칙이 채운 [세션 바인딩](/ko/guide/proxy/#session-bindings) | 전송 시점, 활성 아이덴티티의 테이블에서 |
| `$GEN.NAME` | 내장 값 생성기 | 전송 시점, 아웃바운드 요청마다 한 번 |

토큰은 에디터에서 리터럴 텍스트로 남아 있다가 나가는 길에서만 확장됩니다. Repeater, Fuzzer, Miner, Intercept 포워드, `gori run`, MCP `send_request`가 그 지점입니다. 캡처에서 연 Repeater 요청이나 Intercept에 잡힌 메시지에서는 캡처된 바이트에 원래 있던 토큰은 그대로 나가고, 직접 입력한 토큰만 확장됩니다. 그 요청을 Fuzzer, Miner, Sequencer로 넘기거나 Evidence, Fuzzer·Miner 결과, Sitemap의 JavaScript 엔드포인트에서 열 때도 같습니다.

`GEN`은 Decoder 체인 없이 보안 테스트에서 자주 쓰는 값을 만듭니다.

| 토큰 | 출력 |
|------|------|
| `$GEN.UUID` | UUID v4 |
| `$GEN.RANDOM` | 암호학적으로 안전한 unsigned 64비트 정수의 10진수 표현 |
| `$GEN.RANDOM_HEX` | 암호학적으로 안전한 128비트 난수의 소문자 16진수 표현(32자) |
| `$GEN.TIMESTAMP` | Unix 초 |
| `$GEN.TIMESTAMP_MS` | Unix 밀리초 |
| `$GEN.ISO8601` | 밀리초를 포함한 현재 UTC 시각의 RFC 3339 표현 |
| `$GEN.USER_AGENT` | gori에 내장된 목록에서 무작위로 고른 실제 데스크톱 브라우저 User-Agent(Chrome, Edge, Firefox, Safari)입니다. 연속한 두 요청이 같은 값을 받을 수 있습니다. `https`/`wss` 요청의 TLS 프리셋(송신 자체의 것, 또는 목적지의 `outbound_tls` 규칙)이 `chrome`, `firefox`, `safari`면 그 브라우저의 값만 골라 헤더가 핸드셰이크와 어긋나지 않게 합니다. 공백이 들어 있으므로 요청 줄이 아니라 헤더에 넣어야 합니다 |
| `$GEN.USER_AGENT_CHROME` | 위와 같되 Chrome·Edge로 좁힌 값으로, `chrome` TLS 프리셋과 짝을 이룹니다 |
| `$GEN.USER_AGENT_FIREFOX` | 위와 같되 Firefox로 좁힌 값으로, `firefox` TLS 프리셋과 짝을 이룹니다 |
| `$GEN.USER_AGENT_SAFARI` | 위와 같되 Safari로 좁힌 값으로, `safari` TLS 프리셋과 짝을 이룹니다 |
| `$GEN.TOTP` | 환경 변수 `TOTP_SECRET`의 시크릿으로 만든 현재 RFC 6238 일회용 코드 |

직접 만든 목록에서 고르게 하려면 **Settings → Variables → User-Agents**(또는 `Ctrl-P` → **Settings: User-Agents**)를 열어 한 줄에 하나씩 User-Agent를 입력하거나, `gori settings user-agents --set FILE`을 실행합니다(`-`는 stdin에서 읽고, `--reset`은 내장 목록으로 되돌립니다). 직접 만든 목록은 내장 목록을 대체합니다. 해당 계열의 줄이 목록에 없는 패밀리 이름(예: Safari 줄이 없을 때의 `$GEN.USER_AGENT_SAFARI`)은 내장 패밀리를 그대로 씁니다. 브라우저 TLS 프리셋을 쓸 때 일반 `$GEN.USER_AGENT`는 목록에서 그 브라우저의 줄을 쓰고, 그런 줄이 없으면 목록 전체를 씁니다. `gori settings user-agents`는 현재 쓰는 목록을 출력하고, MCP `list_env`는 직접 만든 목록인지 알려 줍니다.

`$GEN.TOTP`를 쓰면 2단계 인증을 요구하는 로그인도 다시 보낼 수 있고, [세션 슬롯의 갱신 단계](/ko/guide/authorize/#refreshing-a-slot)에서도 마찬가지입니다. `TOTP_SECRET`에 테스트 계정의 시크릿을 두 형식 중 하나로 넣습니다. 인증 앱이 보여 주는 base32 시크릿(대소문자와 공백은 상관없고 패딩은 생략해도 됨)이면 SHA1, 6자리, 30초로 계산합니다. 등록 QR 코드에 담긴 `otpauth://totp/…` URI를 넣으면 그 안의 `digits`, `period`, `algorithm`(SHA1, SHA256, SHA512)을 따릅니다. 프로젝트 내보내기에는 프로젝트 환경 변수가 함께 담기므로 전역 레이어에 두는 편이 좋습니다. 변수가 없거나 해석되지 않으면, HTTP 요청에 토큰을 담은 Repeater 전송, `gori run send`/`repeater`, MCP `send_request`, 갱신 단계는 연결하기 전에 거부되고, 메시지에는 변수 이름만 나오고 값은 나오지 않습니다. MCP `list_env`도 같은 이유를 생성기의 `unavailable`로 알려 줍니다. 그 밖의 경우(다른 도구, WebSocket 메시지, 세션 슬롯 헤더)에는 토큰이 텍스트 그대로 나갑니다. 코드는 한 주기 동안 같으므로, 재사용된 코드를 거부하는 서버라면 한 주기 안의 두 번째 로그인은 실패합니다. 코드는 이 컴퓨터의 시계를 따릅니다. 시크릿이 틀리거나 시계가 어긋나면 모든 갱신이 실패합니다. 자동 갱신은 세 번 연속 실패하면 멈추지만 그보다 먼저 계정을 잠그는 대상도 있으니, **refresh before**를 켜기 전에 갱신을 한 번 직접 실행해 확인하세요. `TOTP_SECRET` 자체는 `$ENV.TOTP_SECRET`으로 확장되지 않고(`$GEN.TOTP`만 읽습니다), MCP `list_env`는 `include_sensitive`를 줘도 그 값을 돌려주지 않습니다.

한 요청 안에서 같은 생성기 이름을 여러 번 쓰면 같은 값이 들어갑니다. 다음 요청에서는 다시 생성합니다. 생성기는 최종 전송 지점에서 운영자가 작성한 요청 텍스트에만 적용됩니다. 캡처 증거와 Fuzzer 페이로드 바이트는 리터럴로 유지됩니다.

환경 변수는 두 곳에서 정의합니다(키 충돌 시 프로젝트가 우선).

| 레이어 | 위치 |
|-------|-------|
| **Global** | Settings(`Ctrl-,`) → **Variables** → **Env**, `Ctrl-P` → **Settings: Env**, 또는 `settings.json`의 `env` 섹션 |
| **Project** | **Project** 탭 → **ENV** 패널 (`a` 추가, `e` 편집, `d` 삭제) |

네임스페이스는 대문자이며 대소문자를 구분합니다. 점 뒤의 이름은 `A-Z a-z _`로 시작해 `A-Z a-z 0-9 _`가 이어집니다. 시길은 기본값이 `$`입니다(모든 프로젝트에 적용되는 **Settings → Variables → Prefix** 또는 설정의 `env.prefix`로 변경 가능). 네임스페이스 표기는 바꿀 수 없습니다.

시길로 시작하는 그 밖의 모든 것은 바이트입니다. GraphQL 변수(`$id`), MongoDB 연산자(`$ne`), OData 옵션(`$filter`), JSON Schema 키워드(`$ref`)는 참조가 아니므로 이스케이프가 필요하지 않습니다. 그런 바디는 붙여넣은 그대로 보내면 됩니다. 토큰의 텍스트를 보내려면 시길을 두 번 씁니다. `$$ENV.KEY`는 `$ENV.KEY`를, `$$BIND.NAME`은 `$BIND.NAME`을 보내고, `$$`만 있으면 리터럴 두 바이트입니다. 각 패스는 자기 이스케이프만 소비하므로 `$$BIND.NAME`은 환경 변수 확장을, `$$ENV.KEY`는 바인딩 패스를 그대로 통과합니다.

bare `$NAME`이 바이트라는 규칙은 요청 텍스트(바디, 헤더, 붙여넣은 페이로드)에 적용됩니다. [Match & Replace](/ko/guide/proxy/#match-replace)의 치환 텍스트에서는 그렇지 않습니다. 그 칼럼은 값을 주입하는 것만이 목적이므로, 알려진 환경 변수·extract 규칙·세션 슬롯이 소유한 바인딩 이름을 bare `$NAME`으로 적어 두었다면 이전 문법으로 쓴 규칙입니다. gori는 **그 규칙을 적용하지 않고** 다시 적어야 할 철자를 알려주는 이벤트를 남깁니다. `$ENV.NAME` / `$BIND.NAME`으로 고치거나, 리터럴 텍스트를 의도했다면 `$$NAME`으로 적으세요.

알 수 없는 토큰은 요청이 *표시*되는 곳에서는 리터럴 텍스트로 그대로 남습니다. 에디터는 입력한 그대로를 유지하고, 하이라이터가 미등록 토큰을 등록된 토큰과 다르게 칠합니다. 다만 직접 작성한 요청 속 `$ENV.KEY`가 아무 값으로도 해석되지 않으면 전송되지 않습니다. Repeater, Fuzzer, Miner, Sequencer, `gori run send`, `gori run repeater`, MCP `send_request`가 연결 전에 그 토큰을 대며 거부합니다. `gori run send`와 `send_request{url}`의 URL, 재전송에 덧붙인 `-H`/`-d`/`--path`도 마찬가지입니다. 변수를 설정하거나 토큰을 지우세요. Discover 사용자 헤더, WebSocket 메시지, minimize는 아직 검사하지 않습니다. 캡처를 그대로 재전송하면 토큰도 캡처된 그대로 나갑니다. 시드된 바이트를 편집하지 않은 Repeater 세션도, 그것을 재전송하는 모든 곳(send, race, timing, minimize, Fuzzer, retest, 매크로, refresh 단계)에서 같습니다. 그런 전송에 덧붙인 헤더, 쿠키, 경로의 토큰은 캡처에 같은 이름이 없는 한 그대로 해석됩니다. 세션을 편집하면 초안이 됩니다. race나 timing 그룹은 모든 요청을 한 방식으로 보내므로, 초안 옆에 있는 캡처 원본의 바이트가 바뀌게 되면 거부합니다. 타깃과 SNI는 해석되지 않는 토큰이 하나라도 있으면 거부되고, 세션 슬롯의 헤더는 `$ENV`를 확장하지 않습니다([Authorize](/ko/guide/authorize/) 참고).

Repeater 세션의 **타깃**에도 토큰을 쓸 수 있고 `Host:` 헤더도 마찬가지입니다. 실행할 때마다 호스트나 포트가 바뀌는 백엔드라면 탭마다 고칠 필요 없이 환경 변수 하나로 끝납니다. `BASE`를 `127.0.0.1:41873`으로 두고, 각 세션의 타깃을 `http://$ENV.BASE`, 헤더를 `Host: $ENV.BASE`로 적은 다음, 서버가 옮겨 가면 `BASE`만 바꾸세요. 타깃은 전송할 때마다 해석되며, TUI의 TARGET 카드, `gori run repeater`, MCP `send_request` 모두 같습니다. 그런 타깃을 저장할 때(`gori run repeater create`/`update --target`, MCP `create_repeater`/`update_repeater`)는 리터럴로 적힌 스킴과 호스트만 검사하므로 `ftp://$ENV.BASE`는 그 자리에서 거부되지만, 변수는 전송 전까지 비어 있거나 임시 값을 담고 있어도 됩니다. 값이 호스트가 아니면 전송 시 거부됩니다. 셸에서는 셸이 먼저 확장하지 않도록 작은따옴표로 감싸세요(`--target 'http://$ENV.BASE'`).

```http
GET /api/me HTTP/1.1
Host: api.example.com
Authorization: Bearer $BIND.SESSION
X-Api-Key: $ENV.API_KEY
```

캡처된 트래픽에 나타나는 값은 복사하거나 표시할 때 다시 토큰으로 마스킹할 수 있어, 비밀 값이 토큰으로 유지됩니다.

### bare 문법과 자동 업그레이드 {#bare-syntax-and-the-automatic-upgrade}

문법은 namespaced입니다. 네임스페이스가 생기기 전에 쓰인 프로젝트는 처음 열릴 때 자동으로 다시 적힙니다. TUI든 `gori run …`이든 `gori mcp` 서버든, 먼저 연 쪽이 합니다.

- Repeater 초안과 그 WebSocket 프레임, Fuzzer 템플릿, Miner·Sequencer 요청, 재작성 규칙의 치환 텍스트, 세션 슬롯 헤더, 마스킹이 이슈 제목·노트에 넣어 둔 토큰.
- **캡처된 증거는 그대로 둡니다.** 캡처는 아무것도 확장하지 않으므로 그 안의 `$id`는 원본이 보낸 바이트입니다.
- 먼저 데이터베이스 백업을 옆에 씁니다(`gori.db.pre-namespaced-<타임스탬프>`). 작업을 한 실행은 프로젝트마다 토큰 몇 개가 옮겨졌고 백업이 어디 있는지 한 줄로 알려 줍니다. 전역 재작성 규칙은 `settings.json`에 있고 같은 시작에서 다시 적히며, `settings.json.pre-namespaced-<타임스탬프>` 복사본이 남습니다. *프로젝트* 변수나 extract 규칙 이름을 쓴 전역 규칙은 모든 프로젝트에 적용되어 한 프로젝트 안에서 다시 적을 수 없으므로, 직접 고치도록 이름만 알려 줍니다.

```bash
gori settings env-syntax        # 지금 적용된 문법과 그 출처를 출력
gori settings env-syntax bare   # 옵트아웃
```

전환은 이 명령뿐입니다. TUI에는 문법을 바꾸는 키가 없습니다.
이미 실행 중인 TUI 세션이나
`gori mcp` 서버는 이 전환을 스스로 따라갑니다. 새 문법을 받아들이고, 열어 둔 프로젝트를
다시 적고, 무엇을 했는지 알려줍니다(TUI는 알림과 ACTIVITY 행, MCP는 로그 한 줄).

`env.syntax = bare`가 옵트아웃입니다. 환경 변수는 bare `$KEY`, 바인딩은 bare `$NAME`, 리터럴 `$`는 `$$`입니다. 각 프로젝트는 다음에 열릴 때 되돌려 다시 적히고, 그대로 두면 해석되기 시작할 리터럴 `$NAME`은 이스케이프됩니다. bare는 모호합니다. 바디의 GraphQL `$id`가 `id`라는 환경 변수와 충돌하며, 이때는 이스케이프나 `--verbatim`을 쓰세요. 생성기는 bare 표기가 없으므로 bare 문법에서 `$GEN.UUID`는 리터럴로 남습니다. 이 문서의 나머지 부분은 토큰을 namespaced 문법으로 적습니다. bare 설치에서는 ENV와 BIND 토큰만 네임스페이스를 뺀 형태(`$KEY`, `$NAME`)로 읽으세요.

## Fuzzer {#fuzzer}

Fuzzer는 Intruder 스타일 엔진입니다. 요청에서 위치를 표시하고, 페이로드 세트를 붙이고, 응답을 매칭하면서 요청 행렬을 전송합니다.

<figure class="tui-shot">
  <img src="/images/tui/fuzzer.svg" alt="강조된 마커 위치를 보여주는 요청 템플릿, 페이로드 세트 설정 패널, 전송된 요청 결과 테이블, 분포 사이드바를 갖춘 gori Fuzzer 탭" width="1206" height="664" loading="lazy" decoding="async">
  <figcaption><strong>Fuzzer</strong>: 템플릿의 <code>§…§</code> 마커, CONFIG의 페이로드 세트와 모드, 실시간 결과 테이블, 상태 / 크기 분포 사이드바.</figcaption>
</figure>

### 공격 모드 {#attack-modes}

| 모드 | 동작 |
|------|----------|
| `sniper` | 한 번에 한 위치씩, 단일 페이로드 세트를 순환 (기본값) |
| `batteringram` | 표시된 모든 위치에 같은 페이로드 |
| `pitchfork` | 병렬 세트: 각 세트의 *n* 번째 페이로드를 함께 |
| `clusterbomb` | 모든 세트에 걸친 모든 조합 |

앞의 둘은 페이로드 세트를 하나만 씁니다. 뒤의 둘은 표시된 위치마다 하나씩, CONFIG의 첫 번째 세트를 첫 번째 위치에 넣는 식으로 씁니다. 세트에서 `⇧K`나 `⇧J`를 누르면 세트가 위아래로 옮겨지고, 들어가는 위치도 함께 바뀝니다. 모드가 쓰는 것보다 많은 세트를 넘기면 실행 전에 쓰이지 않을 세트가 몇 개인지와 그것을 쓰는 방법을 알려 줍니다. 기본값 `sniper`에 워드리스트를 둘 주면 첫 번째 것만 모든 위치에 들어갑니다.

### 위치와 페이로드 {#positions-and-payloads}

요청에서 `§…§` 마커로 위치를 표시하거나, gori가 자동으로 배치하게 하세요. 그 밖의 값은 선택한 뒤 `Space` → **Insert marker**를 누르면 감싸집니다. `id=5001`이 `id=§5001§`이 됩니다. 선택한 글자가 없으면 커서 자리에 `§` 하나를 넣고, 한 번 더 넣으면 구간이 닫힙니다. 페이로드 세트는 내장 프리셋(`sqli`, `xss`, `traversal`, `format-string`, `bad-strings`, `command-injection`, `cache-delimiters`. 파일 없이 바로 시작), 워드리스트(파일, 또는 [카탈로그](#wordlist-catalog)에 있는 목록의 이름), 명시적 목록, 숫자 범위, N개의 빈(null) 페이로드, 또는 무차별 대입 문자 세트가 될 수 있습니다. 세트가 null 페이로드뿐인 실행은 위치가 필요 없습니다. 요청을 있는 그대로 N번 보내며, 응답이 매번 달라지는 대상에서 [비율을 읽는](#matching) 방법입니다. 프리셋은 추가 파일을 병합(내장 우선, 중복 제거)할 수 있고 다른 세트와 조합됩니다. 프로세서로 나가는 페이로드를 변환할 수 있습니다. prefix/suffix, URL/base64/hex 인코딩, 대소문자 변환, 해싱, 정규식 치환을 지원합니다.

gRPC 메시지 안에서는 마커가 쓸모없습니다. 위치가 스키마가 아는 필드인 [gRPC 필드 스윕](#sweeping-a-grpc-field)을 보세요.

마커 하나에 자체 Decoder 체인을 붙일 수도 있습니다. 커서를 마커 안에 두고 `Ctrl-Q`를 누르면 체인 편집기가 열리고, 보내기 전에 마커의 값이 각 단계를 거치는 모습을 미리 보여 줍니다(`exec:` 단계는 미리보기에서 빠지고 전송할 때만 실행됩니다). [Decoder 라이브러리에 저장해 둔 체인](/ko/guide/decoder/#building-a-chain)은 여기서 이름으로 부를 수 있어서, 저장한 체인은 마커 안에서 단어 하나로 씁니다(`§admin¦myenc > url-encode§`). Repeater 마커도 TUI 탭에서는 동일하게 동작합니다. 전송할 때 마커를 렌더링하는 것은 탭뿐입니다. `gori run repeater send`, MCP `send_request`, 재테스트 단계는 탭이라면 렌더링했을 `§…§`가 든 세션을 **거부**합니다. 거기서 보내려면 마커를 지우거나, 마크된 요청을 Fuzzer 템플릿으로 스윕하거나(`gori run fuzz --request=FILE`, `fuzz_start{template}`), `--verbatim` / `verbatim:true`로 저장된 바이트가 메시지임을 지정하세요. 캡처에 들어 있던 `§`는 건드리지 않습니다. 탭은 이를 렌더링하지 않고, 모든 표면이 바이트 그대로 재생합니다. 그 탭에서 값을 마크하면 캡처의 `§`도 마커로 동작합니다. 그중 명령을 실행하는 것(`§x¦exec:…§`)이 있으면, 그 마커의 체인을 `Ctrl-Q`로 열어 `Enter`를 누를 때까지 명령을 보여 주며 전송을 거부합니다.

### Wordlist 카탈로그 {#wordlist-catalog}

다시 쓰는 목록은 `GORI_HOME` 아래 `wordlists/`(기본값 `~/.gori/wordlists`) 한 곳에 둡니다. 그곳의 파일은 하나하나가 **이름 붙은 목록**이고, 이름은 wordlist 경로를 받는 어디에서나 어느 작업 디렉터리에서든 쓸 수 있습니다. `gori run fuzz -w common.txt`, `gori run mine --wordlist common.txt`, `discover --wordlist`, `cookie --crack --wordlist`, Fuzzer의 Wordlist 페이로드 세트, MCP `fuzz_start`, `mine_start`, `discover_start`, `cookie_crack`의 `wordlist` 인자가 모두 해당합니다.

- **해석 규칙.** 값에 `/`가 있으면 경로이고 주어진 그대로 엽니다. 이름만 있으면 현재 디렉터리를 먼저, 그다음 카탈로그를 찾으므로 로컬 파일이 같은 이름의 저장 목록보다 우선합니다. 어느 쪽에도 없는 이름은 찾을 수 없다는 오류로 거부됩니다. `fuzz -w`와 Cookie 크래킹은 찾아본 두 곳도 함께 알려 줍니다.
- **이름.** 어느 문자든 글자와 숫자, `_`, `.`, `+`, `-`, 안쪽 공백. 최대 200바이트이고 `.`이나 `-`로 시작할 수 없습니다. 이름은 파일 이름입니다. 디렉터리를 벗어날 수 있는 값은 받지 않고, 그 안에 둔 심볼릭 링크를 통과하거나 덮어쓰지도 않습니다.
- **바이트는 절대 정규화하지 않습니다.** 목록은 원본 파일입니다. 빈 줄과 `#`로 시작하는 줄은 Fuzzer에서는 페이로드이고, Miner와 Discover는 경로를 줄 때와 마찬가지로 그 두 형태를 서식으로 읽습니다. 저장할 때 모든 줄을 그대로 유지합니다.
- **목록 관리.** `gori run wordlist`로 나열·보기·저장·이름 변경·삭제를 합니다([CLI 레퍼런스](/ko/reference/cli/#run-wordlist)). TUI에서는 List 페이로드 편집기의 `Ctrl-S`가 값을 목록으로 저장하고, Wordlist 타입의 빈 필드 드롭다운이 즐겨찾기·최근 항목·카탈로그를 이름으로 보여 주며, Target → Params 서브탭의 `w`가 나열된 파라미터 이름을 카탈로그에 저장합니다. 에이전트는 `list_wordlists`, `get_wordlist`, `save_wordlist`, `rename_wordlist`, `delete_wordlist`를 씁니다([MCP 가이드](/ko/guide/mcp/)에 나열).
- **기본값이 안전합니다.** 목록 조회와 `show`는 값을 절대 출력하지 않습니다(목록은 자격 증명 목록일 수 있습니다). `gori run wordlist show NAME --head N`과 MCP `get_wordlist{include_values:true}`는 값을 출력하며 둘 다 상한이 있습니다. 저장한 목록은 소유자 전용(`0700` 디렉터리 안의 `0600`)이며 원자적으로 쓰고, 명시하지 않으면 기존 목록을 덮어쓰지 않습니다(`--overwrite`, `overwrite:true`, TUI에서는 `Enter` 한 번 더). 수 GB 목록을 나열하는 비용은 `stat` 한 번입니다. 줄 수 세기는 최대 32 MiB만 읽습니다.
- **프로젝트 기능이 아닙니다.** 카탈로그는 전역이며, 프로젝트가 목록을 물려받지 않습니다. 목록은 이름을 지정할 때만 쓰입니다. 내용은 줄바꿈으로 구분한 텍스트이고 설명이나 태그는 없습니다.

```bash
# 한 번 저장한 목록을 어디서든 사용
gori run sitemap params --host api.example.com --format names | gori run wordlist save api-params.txt
gori run mine 42 --wordlist api-params.txt
```

### 프로젝트에서 가져오는 페이로드 {#payloads-from-the-project}

프로젝트에는 이미 대상이 쓰는 어휘가 들어 있습니다. 엔드포인트가 받는 파라미터 이름, 클라이언트가 보내는 값, 서비스하는 경로, JavaScript가 가리키는 엔드포인트, extract 규칙이 뽑아내는 토큰입니다. **프로젝트 페이로드 소스**는 그 일부를 wordlist 파일을 먼저 만들지 않고도 세트로 바꿔 줍니다. 두 부분으로 되어 있습니다. flow를 고르는 [QL 쿼리](/ko/reference/query-language/)와, 그 flow를 값으로 바꾸는 **프로젝션**입니다.

```bash
gori run fuzz 42 --auto --payload-from 'host:api.example.com param-values'
gori run mine 42 --payload-from 'host:api.example.com param-names'
```

| 프로젝션 | 값 |
| -------- | -- |
| `param-names` | 선택한 요청의 파라미터 이름(JSON 멤버는 마지막 키 이름) |
| `response-names` | 선택한 플로우의 JSON 응답에 나온 필드 이름(마지막 키 이름만, ID처럼 보이는 키는 제외) |
| `param-values` | 한 번 디코딩한 파라미터 값(`hello%20world`는 `hello world`)이라 query·form 위치가 정확히 한 번만 인코딩합니다 |
| `path-segments` | 캡처된 그대로의 요청 경로 세그먼트(percent-encoded, 경로 위치는 이를 raw로 받습니다) |
| `js-endpoints` | 선택한 flow의 JavaScript에서 찾은 엔드포인트 경로. `gori run sitemap js --scan`이 저장해 둔 것을 읽을 뿐 스캔하지 않습니다 |
| `extracted` | 저장된 [extract 규칙](/ko/guide/proxy/#session-bindings)이 선택한 flow의 저장된 응답에서 뽑아내는 값(`extracted:NAME`은 규칙 하나). 규칙의 호스트 glob과 조건은 라이브와 똑같이 적용됩니다. 민감 값 opt-in이 필요합니다 |

디스크립터는 `<QL> <projection>`입니다. 마지막 단어가 프로젝션이고 그 앞은 전부 쿼리입니다(공백이 든 값은 QL 규칙대로 따옴표로 묶으세요). 프로젝션만 있으면 모든 flow를 읽습니다. 프로젝트를 읽기만 하고 아무것도 보내지 않습니다. 소스는 아무것도 해석하지 않은 채 만들어지고, plan builder가 모든 표면에서 똑같이 프로젝트를 한 번 읽으므로 preflight와 확인창의 요청 수는 해석된 크기입니다.

- **선택은 엄격합니다.** QL에 없는 필드(`methd:GET`), QL이 조용히 버릴 항(`status:>=oops`. 그대로면 호스트 전체가 선택됩니다), 컴파일되지 않는 정규식은 해당 항을 밝히며 거부합니다.
- **한도가 있고 재현됩니다.** 최근 flow 2000개를 읽고, 서로 다른 값을 최대 10,000개, 8 MiB 예산 안에서 보관하며, 4096바이트가 넘는 값은 건너뛰고 셉니다. 순서는 최신 flow가 먼저이고 처음 본 값이 우선하므로, 같은 프로젝트와 옵션이면 같은 목록이 나옵니다. 읽기가 일찍 끝난 원인은 리포트에 나옵니다. `--payload-from-max-flows`와 `--payload-from-max-values`로 앞의 두 한도를 올립니다. `js-endpoints`는 저장된 참조를 한 번에 읽으므로 `--payload-from-max-flows`가 적용되지 않고, 값 한도는 50,000개 바로 아래까지만 올라갑니다(리포트에 적용한 한도가 나옵니다).
- **비밀은 기본적으로 빠집니다.** 요청 자체의 입력(query, form, multipart, JSON)만 읽습니다. 쿠키와 헤더는 `--payload-from-locations`가 필요합니다. 프로젝트의 redaction 정책이 가릴 값(자격 증명 이름의 필드, JWT나 키 형태, 경로에 토큰이 들어 있는 JavaScript 엔드포인트)은 제외하고 셉니다. 파라미터 이름은 제외하지 않습니다. `--payload-from-sensitive`(MCP `include_sensitive`)가 opt-in입니다. 실행에 보고되며, `extracted`는 이것 없이는 실행을 거부합니다. 라이브 세션 바인딩 테이블은 읽지 않습니다. `extracted`는 저장된 규칙을 저장된 응답에 다시 적용할 뿐 아무것도 저장하지 않습니다.
- **값은 캡처된 그대로 유지됩니다.** 다듬거나 거르지 않습니다. CR, LF, NUL이 든 값은 남겨 두고 보고서(`framing_values`)에 세며, 그 값을 어떻게 다룰지는 위치마다 규칙이 다릅니다. query·form 위치는 percent-encode하고 경로 위치는 raw로 받습니다.
- **빈 소스는 거부합니다.** 이유(맞는 flow가 없음, 그 종류의 값이 없음, 전부 민감하다고 제외됨)를 알려 줍니다.
- **쓸 수 있는 곳.** `gori run fuzz`와 `mine`은 반복 가능한 `--payload-from`을 받고, `--payload-from-sensitive`, `--payload-from-locations`, 두 한도는 모든 소스에 적용됩니다. `--flow`/`--project`/`--db`가 없는 실행은 읽을 프로젝트가 없다고 알립니다. MCP `fuzz_start`는 `payloads` 안의 `{"payload_from": "<QL> <projection>"}`과 그 옆의 `include_sensitive`, `locations`, `max_flows`, `max_values`를 받고, `mine_start`는 `payload_from`과 `payload_from_*`를 받습니다. Fuzzer의 **Project** 페이로드 타입은 쿼리, 프로젝션, opt-in(꺼짐)을 묻고 실행이 시작될 때 프로젝트를 읽습니다. 실행은 각 소스가 무엇을 읽었는지 알려 주되 값은 돌려주지 않습니다. MCP 응답의 `payload_sources`, stderr의 `payload-from:` 한 줄, TUI의 실행 시작 줄에 나옵니다.
- **Miner에서는** 소스가 `param-names`나 `response-names`여야 하고, 이름은 정해진 순서로 시험합니다. 명시한 `--name`, 프로젝트의 이름, 내장 목록, `--wordlist` 순이며 각 이름은 처음 나온 자리에서 한 번만 시험합니다. TUI Miner 팝업에는 텍스트 필드가 없고, 이름을 자동으로 시드합니다. 이 엔드포인트의 JSON 응답에는 있지만 요청에는 없는 필드가 먼저이고, 같은 오리진의 다른 엔드포인트 이름이 그다음입니다. 헤드리스에서는 `--payload-from`으로 그 조각을 직접 고릅니다.
- **mass assignment를 찾으려면** 조회 응답에 나온 필드로 쓰기 요청을 마이닝하세요: `gori run mine 42 --payload-from 'path:/api/me response-names'`. 서버가 `role` 같은 필드를 받아들이면 그 값이 실제로 바뀌므로 테스트 계정을 쓰세요.
- **나중을 위해 보관.** `gori run wordlist save NAME --payload-from '<QL> <projection>' --project NAME`(MCP `save_wordlist{payload_from}`)은 결과를 [카탈로그](#wordlist-catalog)의 목록으로 저장합니다. 줄바꿈이 든 값(파일은 한 줄에 값 하나)은 빼고 셉니다.

이 첫 버전은 출처를 값 단위가 아니라 소스 단위(어떤 쿼리와 프로젝션, flow와 값이 몇 개)로 보고합니다.

### 매칭 {#matching}

ffuf 스타일 matcher와 filter로 status, size, words, 왕복 시간(`--mt`/`--ft`, ms 단위, 시간 기반 블라인드 페이로드용), 본문 정규식을 기준으로 결과를 필터링합니다(헤드리스에서는 `--ml`/`--fl`로 줄 수, `--mh`/`--fh`로 응답 헤드 부분 문자열, `--mg`/`--fg`로 gRPC status도). 여기에 시끄러운 기준선을 걸러내는 자동 보정까지 더해집니다. 자동 보정은 스윕 전에 대상을 여러 번 샘플링한 뒤, 각 응답을 모든 샘플 형태와 비교하되 그 샘플들이 보여 준 흔들림만큼 폭을 넓혀서 비교합니다. 요청마다 달라지는 id나 타임스탬프를 품은 페이지는 이렇게 걸러지고, 샘플이 전부 동일했던 대상은 여전히 정확히 비교됩니다. 매칭된 응답은 강조됩니다. TUI에서 실행이 끝난 뒤 고친 규칙은 다음 실행부터 적용됩니다. 그때까지는 화면의 hit가 이전 규칙의 결과이므로 RESULTS 테두리에 `rule changed`가 표시됩니다.

크기가 샘플과 같아도 내용이 다른 응답은 남깁니다. 모든 샘플에 있던 단어가 빠지면 다른 응답으로 보므로 `Invalid password`와 `Invalid username`이 구분됩니다. 새 쿠키를 설정하거나, 헤더가 늘거나 빠지거나, `Content-Type`이 바뀌거나, 다른 곳으로 리다이렉트하거나, gRPC 호출이 다른 상태로 끝난 응답도 남깁니다. 샘플끼리 이미 달랐던 부분은 비교하지 않습니다. 로드 밸런서가 무작위로 붙이는 헤더도 있으므로, 헤더 하나 때문에 남는 행은 최대 5개입니다. 그 헤더가 있는 행을 모두 보려면 `--mh`를 쓰세요.

자동 보정은 페이지가 페이로드를 그대로 되돌려 준 것만으로는 다른 응답으로 보지 않습니다. 예외가 하나 있습니다. 페이로드에 `<`나 `"`가 있고 HTML, XML, SVG 응답이 그것을 이스케이프하지 않고 돌려주면, 그 반사가 곧 찾던 결과이므로 행을 남깁니다. 이스케이프된 반사, JSON이나 일반 텍스트 안의 반사, 페이지에 원래 있던 문자열과 같은 페이로드는 그대로 걸러집니다. 헤드리스 실행 요약은 자동 보정이 거른 행 수와 이 이유로 남긴 행 수를 알려 줍니다(MCP에서는 `calibrated_out`과 `raw_echoes_kept`).

**유독 느린 응답 하나를 짚어 줍니다.** 가장 느린 행이 실행의 중앙값보다 1초 이상 느리고 5배 이상 걸렸다면, 헤드리스 요약에 `slowest: #12 25.0s (median 40.0ms), payload 1 AND SLEEP(25)` 같은 줄이 붙습니다. TUI는 종료 알림에서 전송 수 바로 뒤에 같은 행을 표시합니다. 시간 초과된 전송도 포함하며, 응답이 다섯 개보다 적은 실행에는 나오지 않습니다. 시간에 관한 사실일 뿐이므로 믿기 전에 그 행을 다시 보내 보세요. MCP `fuzz_status`와 `fuzz_results`는 같은 행을 `slowest`로 돌려줍니다.

**오래 걸리는 실행은 시간을 보여줍니다.** 몇 초가 지나면 RESULTS 머리글에 지금까지 걸린 시간과, 지금까지의 평균 속도로 계산한 남은 시간이 붙습니다. 예: `running 1200/5000 · 3 hits · 12s, ~38s left`.

**스트리밍 LLM 응답은 다시 조립한 텍스트로 매칭합니다.** `text/event-stream`으로 스트리밍되는 completion은 SSE 델타로 오기 때문에, 단어 하나가 두 이벤트에 나뉘어 본문에는 한 번도 나타나지 않을 수 있습니다. 그래서 본문 정규식(match, filter, stop-on)은 다시 조립한 응답에도 적용됩니다. 텍스트가 먼저, 이어서 도구 호출의 이름과 인자이며, 모두 모델이 쓴 그대로입니다. 본문은 앵커를 포함해 도착한 그대로 계속 매칭됩니다. 추출기는 본문만 읽습니다.

**응답이 매번 달라지는 대상은 비율로 판정합니다.** 모델은 같은 요청에도 매번 다르게 답할 수 있어서 한 번의 전송으로는 알 수 있는 게 적습니다. 빈 페이로드 N개(`--null=20`, MCP `{"null": 20}`, TUI의 **Null** 세트)로 같은 요청을 반복하고, matcher를 설정한 뒤 전송 수 대비 히트 수를 읽으세요. TUI RESULTS 헤더의 `7 hit`, `gori run fuzz`에서 `matched`로 표시된 행, MCP `fuzz_status`의 `sent` 옆 `matched`가 그 값입니다. **Group by shape**는 서로 다른 응답이 몇 가지였는지 보여 줍니다.

모든 응답에서 값을 뽑아 보려면 **추출기**를 추가하세요(RESULTS 패널의 **Display… › Extractors…**). 추출기 하나는 [History 컬럼](/ko/guide/proxy/#columns) 디스크립터 `[LABEL=]kind:selector`(응답의 헤더, 쿠키, JSON 경로, 정규식 캡처, 바이트 범위)이고, `time` 뒤에 결과 컬럼이 하나씩 추가됩니다. 전체 값은 응답 상세 맨 위에 나옵니다. 저장된 실행은 추출기를 함께 보관하므로 다시 열어도 같은 컬럼이 보입니다. 헤드리스에서는 `--extractor=SPEC`(반복 가능), MCP에서는 `extractors`이며 최대 8개입니다. 기존의 단일 캡처 정규식(`--extract`, MCP `extract`)은 `extracted`라는 이름의 0번 추출기입니다. fuzz 행의 요청은 템플릿에 페이로드를 넣은 것이므로 요청 쪽(`req:`)은 거부합니다. MCP는 쿠키나 자격 증명 헤더 추출기를 `include_sensitive:true`가 없으면 `[REDACTED]`로 보여 줍니다.

ADVANCED 카드에는 실행을 다듬는 행도 있습니다. **Stop after N hits**와 <strong>Stop on (DIM:SPEC)</strong>은 matcher가 N번 히트했거나 응답이 조건 하나를 만족하면 스윕을 일찍 끝내며, 이렇게 멈춘 실행은 `stopped`가 아니라 `condition_met`으로 끝납니다. **Keep interesting only**는 저장한 실행에 매칭된 행과, 문제가 있었던 행(전송 오류, 실패한 마커 체인, 재전송, 잘린 응답), 그리고 실행을 멈춘 행만 남깁니다. **Max requests**는 실제 와이어 요청 수에 상한을 둡니다. 헤드리스에서는 `--stop-after-matches`, `--stop-on`, `--keep`, `--max-requests`입니다. [CLI Reference](/ko/reference/cli/#run-fuzz)를 참고하세요. 프로젝트에 [요청 예산](/ko/reference/config/#per-project-overrides)이 설정되어 있으면 모든 송신이 그 예산에서 차감되고, 예산을 다 쓴 실행은 `budget_exhausted`로 끝납니다(TUI 요약에는 `request budget exhausted — partial run`이 표시됩니다).

### 응답 모양으로 결과 묶기 {#grouping-results-by-response-shape}

1만 행짜리 스윕도 대개는 서로 다른 응답 몇 가지로 이루어져 있습니다. **Group by shape**(`Space` → `Z` **Display…**, 그다음 **Group by shape**)는 RESULTS 목록을 응답마다 한 행으로 바꿉니다. 묶음 크기(`▸×1204`)와 대표 결과(인덱스가 가장 작은 것)를 상태와 지표와 함께 보여 줍니다. 어떤 페이로드가 만들었든 같은 응답이면 같은 모양입니다. 반사된 페이로드(보낸 그대로, 흔한 따옴표 표기를 모두 포함한 HTML 이스케이프, 퍼센트 인코딩, JSON 이스케이프), 숫자, id, 해시, 타임스탬프, 공백은 정규화해 무시하고, 응답마다 바뀌는 헤더(`Date`, `ETag`, 요청 id, `Content-Length`)도 무시합니다. `admin`처럼 페이지에 늘 있는 단어가 페이로드여도 똑같은 응답은 한 묶음에 남습니다. 상태, gRPC 상태, WebSocket 종료 코드, 잘리거나 시간 초과된 캡처, 설정된 쿠키, 리다이렉트 대상, 본문의 단어는 무시하지 않으므로 길이가 같아도 본문이 다른 두 `200`은 따로 남고, 시간 초과가 짧은 `200`과 묶이는 일도 없습니다. 실패한 전송은 종류(거부, 시간 초과, TLS, 리셋, 스코프 차단)별로 묶입니다. `→`는 묶음을 펼쳐 구성원을 보여 주고, `←`는 (구성원 위에서도) 접으며, **Cycle sort**(`Space` → `o`)는 묶음을 드문 것부터, 큰 것부터, 처음 나온 순서로 정렬합니다. 매치 전용 렌즈를 켜면 히트가 있는 묶음만 남습니다. 서로 다른 모양이 4,096개를 넘으면 새 모양은 묶이지 않고, RESULTS 테두리에 그 수(와 그중 히트 수)가 표시됩니다. 개수는 표시 창 밖의 행과 다시 연 실행의 저장된 모든 행을 포함한 실행 전체 기준입니다. 묶기는 행이나 그 인덱스, 매치 판정을 절대 바꾸지 않습니다.

헤드리스 쪽에서도 같은 묶음을 씁니다. 저장된 실행은 `gori run fuzz show RUN_ID --clusters`(묶음 하나의 결과는 `--cluster ID`), MCP는 `fuzz_results{clusters: true}` / `get_fuzz_run{clusters: true}`입니다. 묶음 id는 그 실행에 속합니다. 다른 실행에서도 같은 응답은 대개 같은 id를 받지만, 페이로드가 페이지에 있는 단어이기도 하거나 다른 버전의 gori로 실행했으면 달라질 수 있습니다.

### 결과를 이슈로 남기기 {#filing-a-result-as-an-issue}

RESULTS에서 행을 고르거나 그 상세를 연 상태에서 **Link…**(`Space` `L`)를 선택하세요. 카드 제목이 `LINK RESULT #17 TO`로 바뀝니다. `+ New issue…`는 요청 줄을 제목으로, 호스트와 페이로드를 채운 이슈 폼을 엽니다. 기존 이슈를 고르면 그 결과가 증거로 추가되고, 노트에도 링크할 수 있습니다.

Fuzzer 결과는 History 플로우가 아닙니다. 이슈를 저장하거나 이슈·노트를 고르는 순간에 gori가 그 요청과 응답을 History(`src:fuzzer`)에 기록하고, 이슈에는 사본을 동결합니다. 카드나 폼을 그냥 닫으면 아무것도 쓰지 않으며, 실행이 열려 있는 동안 같은 행을 다시 링크하면 같은 플로우를 씁니다. Fuzzer 세션도 함께 링크됩니다.

남길 교환이 없는 행도 있습니다. gori가 보내지 않은 요청(스코프, 예산, 매크로 실패), WebSocket 세션, 요청을 보관하지 않은 실행, 너무 크거나 오래되어 화면 창에 없는 행이 그렇습니다. 이때 **Link…**는 세션만 연결하고 이유를 알려 줍니다. 다른 패널, 서브탭 줄, 탭 바에서는 언제나 세션을 가리킵니다.

**Follow redirects**를 켠 실행의 행은 페이로드의 요청과 마지막 리다이렉트의 응답을 담습니다. 이슈 메모와 History 플로우에 그 사실이 적힙니다.

### 실행 저장과 다시 열기 {#saving-and-reopening-runs}

TUI 실행 중 gori는 모든 결과를 비공개 임시 SQLite 스풀에 기록하고, 화면 창은 최대 5,000행 / 동적 결과 데이터 64 MiB로 제한합니다. 최신 행은 계속 조작할 수 있습니다. 행 하나가 지나치게 크면 지표만 표시됩니다. 페이로드/오류 텍스트마저 이 창을 넘으면 해당 필드를 잘라 표시하고 그렇게 표시했음을 알린 뒤, Repeater/Comparer로 보내기를 비활성화합니다. 스풀에는 여전히 완전한 행이 남아 있습니다. 스풀은 소유자 전용이고, 실행을 버리면 작은 백그라운드 트랜잭션으로 정리되며, 프로젝트를 닫으면 제거됩니다. 스풀 실패는 나가는 트래픽을 멈추지 않습니다. 그 실행을 영구 저장할 수 없게 될 뿐입니다.

비어 있지 않은 실행이 끝나고 스풀이 완전하면, <strong>READ 모드에서 `Shift-E`</strong>를 눌러 스풀된 모든 행을 프로젝트에 영구 저장합니다. 편집 중에는 대문자 `E`가 평소대로 입력됩니다. 저장은 행 수와 바이트 수가 제한된 백그라운드 배치로 이뤄지고, 상태 줄과 Jobs 패널이 성공 또는 실패를 알립니다. 단축키를 다시 눌러도 사본이 생기지 않습니다. 프로젝트 복사가 실패하면 재시도를 위해 임시 스풀이 남습니다. 매칭이 있는 실행을 저장하지 않은 채 종료하거나 프로젝트를 나가면 먼저 묻습니다.

프로젝트를 다시 열면 처음 선택된 Fuzzer 세션의 마지막 성공 저장 실행이 복원됩니다. 다른 Fuzzer 세션은 처음 선택할 때 지연 복원됩니다. 복원은 가장 최근 5,000행 / 64 MiB만 창에 읽어 들이고 `showing N`으로 표시합니다. 아카이브 전체는 페이지 단위 CLI/MCP 리더로 계속 읽을 수 있습니다. 진행 중이거나, 일부 실패했거나, 현재 형식 이전의 불완전한 스냅숏은 자동 복원되지 않습니다. `Ctrl-P`에서 **Run history**를 열면 더 오래된 현재 형식 실행을 고를 수 있고, `Enter`로 불러오고 `d`로 지웁니다. 이 목록에는 에이전트나 `gori run fuzz save`가 저장한 실행도 대상과 함께 나옵니다. 그런 실행은 처음 보낸 요청과 함께 새 탭으로 열립니다. 서브탭 닫기 동작(`Ctrl-W`)은 **Delete session + runs**로 표시됩니다. 확인하면 세션, 임시 스풀, 저장된 모든 실행 기록을 영구 삭제합니다. 세션과 저장 기록을 유지하려면 취소하세요.

헤드리스와 에이전트 표면도 같은 영구 저장소를 씁니다:

```bash
gori run fuzz save 42 --auto --preset sqli
gori run fuzz list
gori run fuzz show RUN_ID
gori run fuzz show RUN_ID RESULT_INDEX --format json
gori run fuzz delete RUN_ID --yes
```

일반 `gori run fuzz …`는 계속 일회성입니다. MCP에서는 `fuzz_start`에 `save_results: true`를 넘긴 뒤 `list_fuzz_runs`, `get_fuzz_run`, `delete_fuzz_run`을 쓰세요. 영구 실행은 History 플로우와 별개입니다. 개별 전송이 History에도 나타날지는 `--record-history` / `record_history`가 계속 결정합니다.

### `verbatim`이 끄는 것 {#what-verbatim-turns-off}

`--verbatim`(MCP `verbatim: true`)은 Repeater와 Fuzzer에서 같은 뜻입니다. 쓴 바이트가 소켓에 그대로 나갑니다. `--no-update-content-length`(MCP `update_content_length: false`)는 그중 Content-Length 부분만 끄며, `$ENV`/`$BIND`/`$GEN`을 그대로 쓰는 CL / CL-TE 디싱크 페이로드를 위한 스위치입니다. 둘을 가르는 축은 `$VAR` 행 하나입니다.

| gori가 평소에 하는 처리 | `--verbatim` | `--no-update-content-length` |
| --- | --- | --- |
| `Content-Length` 재계산 / 삽입 | 끔 | 끔 |
| `$ENV` / `$BIND` / `$GEN` 확장(미해결 시 거부) | 끔(리터럴로 둠) | 켬 |
| 단독 LF 헤더 줄을 CRLF로 승격 | 끔 | 켬 |
| HTTP/2, HTTP/3 필드명 소문자화 | 끔 | 켬 |
| `chrome` 클라이언트 힌트 추가 | 끔 | 켬 |

세션 슬롯의 헤더 오버레이는 둘 다에서 계속 적용되고, `send_request{url}`의 URL도 여전히 확장됩니다. 둘은 요청의 바이트가 아니라 목적지입니다. `spec/verbatim_semantics_spec.cr`가 이 표를 고정합니다.

### 스윕의 프레이밍 {#framing-a-sweep}

`Content-Length`는 페이로드가 삽입될 때마다 다시 계산되고, 템플릿에 본문은 있는데 길이 선언이 없으면 추가되므로, 일반적인 스윕은 일관된 상태를 유지합니다. `--no-update-content-length`(MCP `update_content_length: false`, 또는 Fuzzer ADVANCED 카드의 **Auto Content-Length** 끄기)는 본문과 길이가 어긋나야 하는 CL / CL-TE 디싱크 테스트를 위해 이 두 가지를 모두 끕니다. `--verbatim`(MCP `verbatim: true`)은 Repeater에서처럼 한발 더 나아가 템플릿을 쓰인 그대로 보냅니다. 토큰을 확장하지 않고(`$ENV.KEY`, `$BIND.NAME`, `$GEN.*`는 리터럴로 남고 `$$`도 소비되지 않음), 단독 LF를 승격하지 않으며, 클라이언트 힌트를 붙이지 않고, HTTP/2나 HTTP/3에서 필드 이름을 소문자화하지도 않으므로 페이로드가 바꾸는 것은 `§…§` 삽입뿐입니다. TUI Fuzzer에는 아직 이 토글이 없습니다.

길이를 추가하는 동작이 중요합니다. HTTP/1.1 요청 본문에는 연결 종료로 경계를 잡는 형태가 없어서, `Content-Length`도 청크 `Transfer-Encoding`도 없는 본문은 오리진이 **길이 0인 본문**으로 읽습니다. 페이로드는 읽히지 않은 채 나가는데 모든 행은 여전히 상태 코드를 보고합니다. `--verbatim`이 템플릿을 그 형태로 남기는 경우, gori는 첫 전송 전에 경고합니다.

gRPC 템플릿에는 두 번째 길이 선언(각 메시지 앞의 5바이트 접두사)이 있으며, 기본값은 반대입니다. gori는 페이로드가 남긴 그대로 두고, 실행이 끝날 때 한 번 알려줍니다(`2 of 3 requests left it stale`, MCP `fuzz_status`의 `grpc_stale_prefix`). 잘못된 접두사를 테스트할 때는 이 동작이 맞습니다. 일반 단항 호출에서는 모든 요청이 프레이밍 계층에서 거부될 수 있습니다. `--reframe-grpc`(MCP `reframe_grpc: true`, 또는 Fuzzer ADVANCED 카드의 **gRPC reframe (unary)** 토글)는 요청마다 접두사를 다시 계산합니다. 세 표면 모두 기본값은 꺼짐이며, 단일 메시지에만 적용됩니다. 클라이언트 스트리밍 본문, `grpc-web-text` 본문, 그리고 이미 프레이밍이 깨진 시드는 그대로 두고 여전히 보고합니다.

### gRPC 필드 스윕 {#sweeping-a-grpc-field}

protobuf 메시지 안의 바이트에 마커를 씌우면 필드가 아니라 와이어 포맷을 테스트하게 됩니다. `int32`
필드의 값은 varint의 옥텟이므로, gRPC 필드 위치는 마킹 대신 이름으로 지정합니다. `--field role`, MCP의
`fields` 인자, 또는 Fuzzer ADVANCED 카드의 **gRPC field(s)** 행:

```
gori run fuzz --flow 42 --field role --payloads ROLE_ADMIN,ROLE_USER,99
```

`SPEC`은 필드 이름, 중첩 메시지 경로(`profile.age`), 필드 번호, 또는 반복 필드의 특정
occurrence(`tags[1]`)입니다. 해당 rpc를 해석할 descriptor set(`protoc --descriptor_set_out` 파일이나
`gori run grpc reflect`로 받아온 것)이 필요합니다. 필드 이름은
같은 플로우에서 Repeater의 ` FIELDS ` 폼과 History의 protobuf 트리가 이미 보여 주는 그 이름입니다.

필드는 캡처된 메시지에 있어야 합니다(gori는 occurrence를 교체할 뿐 추가하지 않습니다).
기본값으로 남아 와이어에 없는 proto3 필드는 위치가 될 수 없고, 거부 메시지가 그 메시지에 있는
필드들을 나열합니다. `bytes` 필드의 페이로드는 hex로 읽습니다(`de ad be ef`).

페이로드는 스키마에 선언된 필드 타입으로 인코딩됩니다. `-3`은
`int32`에서 부호 확장된 10바이트, `sint32`에서 지그재그 1바이트, `bool`이나 enum에서는 또 다른
옥텟입니다. 퍼징 대상이 아닌 바이트는 재직렬화가 아니라 캡처에서 그대로 복사됩니다(선언되지
않은 필드 번호, group, 최소가 아닌 varint, 잘린 캡처의 파싱되지 않은 꼬리까지). 5바이트
길이 접두사는 나가는 메시지에 맞춰 다시 계산됩니다. 압축된 시드(`grpc-encoding: gzip` 또는
`deflate`)는 필드를 찾기 위해 풀리고, 메시지를 바꾸는 요청마다 같은 코덱과 같은 플래그로 다시
압축됩니다. 실행은 그 사실을 알립니다(TUI 요약 줄의 `gRPC re-compressed gzip`, `gori run fuzz` 안내,
MCP `fuzz_start`의 `grpc.encoding`).

필드 위치의 `¦chain`과 `--encode`/`--prefix`/`--hash` 등 프로세서 파이프라인은 선언된 타입이
인코딩하기 전의 텍스트를 변환합니다. `--field name¦base64-encode`는 페이로드의 base64를
*그 string 필드로* 보내고, 같은 체인을 `int32` 필드에 걸면 base64 텍스트는 정수가 아니므로 미리
거부됩니다. (TUI 행에서는 체인 안 단계 구분에 `|`나 `>`를 쓰세요. 거기서 쉼표는 필드 구분입니다.)

세 가지는 첫 요청 전에 거부됩니다. 스키마가 선언하지 않은 필드, 선언과 와이어
타입이 충돌하는 필드(Repeater 폼은 둘 다 read-only로 보여 주고, 그 옥텟은
여전히 `^X`로 바꿉니다), 선언된 타입이 담을 수 없는 페이로드입니다.

한 가지 조합은 보고만 하고 실행합니다. `--verbatim`은 `Content-Length`를 캡처 값 그대로
두는데, 재인코딩된 메시지는 크기가 다르므로 모든 요청이 잘못된 본문 길이를 선언하고 gRPC 계층에
닿기도 전에 HTTP 프레이밍 계층에서 거부됩니다.
CL 디싱크는 실제 테스트이므로 실행은 그 사실을 알리고
진행합니다.

### 묶음으로 동시에 보내기 {#sending-in-groups}

"코드를 다섯 번 틀리면 계정을 잠근다" 같은 제한은 요청이 하나씩 올 때는 지켜지지만, 한꺼번에 도착하면 뚫리는 경우가 많습니다. CONFIG 카드의 **Together**를 설정하면 페이로드를 N개씩 묶어 보냅니다. `→`는 자주 쓰는 크기를 차례로 고르고, `↵`는 2에서 100까지 원하는 수를 입력받습니다. 카드 맨 아래 줄이 실제로 나갈 양을 `200 requests · 10 groups of 20 · one packet`처럼 알려 줍니다.

- 한 묶음의 요청은 서버에 같은 순간 도착합니다. HTTP/1.1에서는 요청마다 연결을 하나씩 열고 마지막 바이트를 함께 풀어 놓습니다. HTTP/2와 HTTP/3에서는 묶음이 연결 하나를 함께 쓰고 패킷 하나로 완성되며, 둘 중 이쪽이 더 정밀합니다.
- 다음 묶음은 앞 묶음의 응답이 모두 돌아온 뒤에 나갑니다. RESULTS의 `group` 열이 어떤 요청들이 함께 나갔는지 보여 주므로, 한 묶음 안의 응답끼리 비교할 수 있습니다.
- **Stop on**과 **Stop after N hits**는 묶음이 끝날 때 판정합니다. 지연은 묶음 사이의 간격이고, 속도 제한은 요청 하나하나를 셉니다.
- 리다이렉트는 따라가지 않고, 실패했거나 제한에 걸린 요청도 다시 보내지 않습니다. 다시 보내면 더 이상 그 묶음의 일부가 아니기 때문입니다.
- 표시한 위치가 없거나 페이로드 세트가 없으면 요청 복사본 N개를 한 묶음으로 보냅니다. 한 번만 처리되어야 하는 쿠폰이나 송금을 시험하는 일반적인 방법입니다.

묶음이 둘 이상이면 보내기 전에 확인을 받습니다. 헤드리스에서는 `--race=N`이고 MCP에서는 `race_count`이며, 행마다 `group`이 붙습니다. *서로 다른 엔드포인트*를 같은 순간에 보내려면 Repeater에서 서브탭을 마크하고 `^R`을 누르세요.

### WebSocket 퍼징 {#fuzzing-a-websocket}

WebSocket 세션도 다른 대상과 똑같이 스윕하지만, 차이가 하나 있습니다. **페이로드 하나가 세션 하나**입니다. gori는 연결을 열고 템플릿이 담고 있는 핸드셰이크(HTTP/1.1 위의 RFC 6455 `Upgrade:` 요청이든, HTTP/2 위의 RFC 8441 확장 `CONNECT`든)를 수행한 뒤 페이로드를 끼워 넣은 프레임 스크립트를 보내고, 오리진의 응답을 모두 읽어낸 다음 소켓을 닫습니다. 다음 페이로드에서 이 과정을 반복합니다. 이렇게 해서 각 응답을 그 응답을 일으킨 페이로드와 짝짓습니다. 동시성 N은 동시에 열린 소켓 N개를 뜻합니다.

`§…§` 위치는 WebSocket 애플리케이션의 파라미터가 있는 프레임 안에 표시합니다.

```bash
gori run fuzz --repeater 7 \
  --message '{"op":"login","user":"§admin§"}' \
  --preset sqli
```

WebSocket 세션에 `--repeater N`을 쓰면 핸드셰이크와 세션에 저장된 프레임을 함께 시드하므로, 캡처된 교환을 기록된 그대로 스윕합니다. `--flow N`은 캡처된 소켓에서 같은 일을 합니다. 직접 프레임을 작성하려면 `--message` / `--message-frame`으로 대체하면 됩니다. `--message-frame`은 `gori run repeater send`와 동일한 `opcode=…,fin=…,rsv=…,mask=…,len=…,hex=|b64=|text=` 문법을 쓰므로 PING, 코드를 지정한 CLOSE, 마스킹하지 않은 클라이언트 프레임, 페이로드와 어긋나는 길이 필드를 보낼 수 있습니다. `--idle-ms`는 세션별 침묵 대기 시간을, `--ws-keep-key`는 템플릿 자체의 `Sec-WebSocket-Key`를 보내도록 해서 키가 없거나 잘못된 경우 자체를 시험할 수 있게 합니다(RFC 8441 핸드셰이크에는 그런 키가 없으며, 실행이 그 사실을 알려 줍니다).

핸드셰이크에도 위치를 둘 수 있습니다. 업그레이드 요청의 헤더나 쿼리 값에 마커를 달면 프레임과 같은 실행에서 함께 스윕됩니다. 반대 방향은 `--ws-http-only`입니다. 핸드셰이크를 일반 요청으로 보내고 101을 응답으로 읽으므로, 업그레이드에 200으로 답하는 오리진을 시험할 때 씁니다.

수신 프레임이 응답 본문이므로 결과는 다른 스윕과 똑같이 읽습니다. `--mr`, `--mh`, `--extract`, 크기·단어 매칭이 모두 그대로 동작합니다. 업그레이드가 성공하면 페이로드와 무관하게 모든 행이 `101`이므로, 결과를 담는 필드 두 개가 따로 붙습니다.

```
#1     bob                       101   30B   1w   1.4ms  ws 1 frame · close 1000
#2     admin'--                  101   31B   5w   1.5ms  ws 1 frame · close 1008
```

`ws_close_code`와 `ws_frames_in`은 `--format json`과 MCP `fuzz_results`에도 같은 방식으로, WebSocket 행에만 나타납니다.

적용되지 않는 옵션이 여섯 있습니다. 셋은 거부되고 셋은 무의미합니다. `--race`는 HTTP 요청 N개의 마지막 바이트를 함께 풀어 놓는 방식이고 프레임 교환에는 그런 형태가 없으므로 거부됩니다. `--http2`는 `Upgrade: websocket` 템플릿에서만 거부됩니다. HTTP/2에는 업그레이드 메커니즘이 없으므로(RFC 9113 §8.1) h2 위의 WebSocket은 RFC 8441 확장 `CONNECT`로 열리며, 시드 자체가 그 형태라면 플래그 없이도 HTTP/2로 스윕합니다. 프레임 교환은 요청/응답 플로우가 아니므로 `--record-history`도 거부됩니다. `--follow-redirects`, `--timeout`, `--ac`는 여기서 무의미하며, 실행 시작 시 한 번 그렇게 알려 줍니다. 각 거부 메시지는 원하는 동작을 얻는 방법이 `--ws-http-only`일 때 그 사실을 함께 알려 줍니다. 그 플래그를 쓰면 일반 HTTP 스윕이므로 셋 다 동작하며 History 기록도 됩니다. 송신 프레임이 없는 WebSocket 시드 역시 일반 HTTP로 스윕합니다.

### 매크로로 회전하는 토큰 다루기 {#rotating-tokens-with-a-macro}

어떤 애플리케이션은 페이지를 열 때마다, 혹은 API를 호출할 때마다 새 폼 토큰이나 nonce를 내줍니다. 그러면 후보가 전부 실행 전에 잡아 둔 값을 들고 나가므로, 스윕은 첫 후보에서 `200`을 받고 그다음부터는 모두 `403`을 받습니다. **매크로**는 후보 앞에 저장된 Repeater 세션 몇 개를 실행해서, 그 추출 규칙이 [세션 바인딩](/ko/guide/proxy/#session-bindings)에 남기는 값이 후보가 `$BIND.NAME`을 풀 때 새 값이 되게 합니다. Fuzzer와 Param Miner 모두 매크로를 지원합니다.

단계는 Repeater의 전송 경로를 타므로 토큰용으로 작성해 둔 [추출 규칙](/ko/guide/proxy/#session-bindings)이 그대로 동작하고, 후보는 템플릿이나 [활성 세션 슬롯](/ko/guide/authorize/#session-slots-one-list-two-readers)의 헤더에 `$BIND.NAME`으로 값이 들어갈 자리를 적습니다. 매크로가 정하는 것은 단계가 언제 실행되느냐뿐입니다.

| 주기 | 동작 |
| --- | --- |
| `request` (기본) | 후보마다 그 앞에서 단계를 실행합니다. 일회용 값은 절대 공유되지 않으므로 스윕은 **후보를 한 번에 하나씩** 보냅니다. 계획이 첫 요청 전에 그렇게 알려 줍니다 |
| `N` | 첫 후보 앞에서 실행하고, 이후 N개마다 다시 실행합니다. 그 N개는 값을 공유하며 동시에 나갈 수 있습니다. 다음 값은 N개가 모두 끝난 뒤에 받으므로, 어떤 후보도 다음 값을 집어 갈 수 없습니다 |
| `off` | 단계는 설정된 채로 두고 아무것도 실행하지 않습니다 |

후보는 매크로에 도착한 순서로 셉니다. 워커 하나면 생성 순서이고, 여럿이면 실제로는 디스패치 순서입니다. 보정 샘플도 같은 템플릿을 싣고 나가므로 후보 하나로 셉니다. `--race` 그룹은 한 덩어리입니다. 그룹을 다이얼하기 전에 단계를 실행하고, 모든 멤버가 그 값 하나를 들고 나갑니다. "일회용 토큰 하나를 N개 연결에서 동시에 사용해 보기"가 이 실험입니다. 주기는 그룹 크기 이상이어야 하며, 더 짧으면 거부합니다. 그룹마다 단계를 새로 실행하려면 주기를 그룹 크기와 같게 두세요.

매크로가 실패해도 낡은 값이나 빈 값을 보내는 일은 없습니다. 단계 중 하나가 오류이거나 `4xx`/`5xx`로 답하거나 스코프에서 거부되면 실패이고, 모두 답했는데 어떤 추출 규칙도 아무것도 다시 바인딩하지 못했을 때(`--macro-expect NAME`을 쓰면 지정한 바인딩이 그렇지 못했을 때)도 실패입니다. 그러면 후보는 **전송되지 않습니다**. 그 행은 `macro:`로 시작하는 오류 행이고, 실행의 오류 수에 잡히며, 재시도하지 않습니다. `--macro-on-failure skip`(기본)은 연속 세 번 실패하면 실행을 끝내므로 망가진 로그인이 페이로드마다 호출되지 않습니다. `stop`은 첫 실패에서 끝냅니다. 이전 값으로 후보를 보내는 옵션은 없습니다. 매크로가 끝낸 실행은 모든 표면에서 오류로 마칩니다.

단계가 보내는 모든 것은 기록에 남고, 실행의 나머지와 같은 한도 안에 있습니다.

- 각 단계는 History에 source `macro`(`src:macro`, SRC `MACRO`, `source_ref` `macro step N`)로 남고 실패마다 이벤트가 하나 기록됩니다(한 실행에서 처음 20건까지). 실행 상태는 실행 횟수, 요청 수, 실패 수를 알려 줄 뿐 값은 알려 주지 않습니다.
- 단계는 활성 세션 슬롯으로, 오버레이 포함해서 전송됩니다. 세션 쿠키가 필요한 페이지는 그 쿠키를 받습니다.
- 실행을 만들 때, 그리고 단계를 실행할 때마다 표면의 스코프 검사를 통과해야 하며, Sandbox와 명시적 exclude는 후보에게와 똑같이 단계에도 적용됩니다.
- `--max-requests`에 합산되고 `--rate` 제한을 받습니다. 중지는 두 단계 사이에서 받습니다.

단계가 아직 `§…§` 마커를 가진 세션이거나 WebSocket 핸드셰이크일 때, 프로젝트에 단계가 다시 바인딩할 추출 규칙이 없을 때, 값을 실을 후보가 없을 때는 아무것도 보내기 전에 거부합니다. 캡처된 플로우의 템플릿은 캡처된 그대로 전송되고 아무것도 치환하지 않으므로, Repeater 세션이나 초안으로 실행을 시작하거나 토큰을 활성 슬롯의 헤더에 두세요.

| 표면 | 방법 |
| --- | --- |
| TUI, Fuzzer | **ADVANCED**: *Macro steps*(세션 id 또는 탭 이름, 쉼표 구분), *Macro cadence*, *Macro must rebind*, *Macro on failure* |
| TUI, Miner | **MINE PARAMETERS** 팝업에서 저장된 세션 하나(*macro step*)와 주기, 실패 정책을 고릅니다 |
| `gori run` | `fuzz` / `mine`의 `--macro=STEPS [--macro-every=request\|N\|off] [--macro-expect=NAME] [--macro-on-failure=skip\|stop]`. 이름을 지정한 프로젝트(`--project`, `--db`, `--flow`, `--repeater`)가 필요합니다 |
| MCP | `fuzz_start` / `mine_start`의 `macro_steps`, `macro_every`, `macro_expect`, `macro_on_failure`. 응답의 `request_macro`가 계획을 설명하고 `fuzz_status` / `mine_status`가 실행 결과를 알려 줍니다 |

Miner의 매크로는 보정 기준선을 포함해 보내는 모든 요청 앞에서 실행됩니다. 새 토큰이 없으면 보정 프로브도 후보와 똑같이 `403`을 받고, `403`뿐인 기준선에서는 모든 정상 응답이 발견으로 보입니다. TUI 팝업은 세션 하나만 받고, 여러 단계와 `--macro-expect`는 CLI와 MCP에서 씁니다.

### 이벤트 스트림 {#event-streams}

`text/event-stream`(SSE) 응답은 열린 채로 유지되므로, 끝까지 읽으면 페이로드마다 유휴 타임아웃만큼 기다리게 됩니다. Fuzzer와 Miner는 스트리밍이 이벤트 50개나 5초 중 먼저 닿는 쪽에서 읽기를 멈춥니다. `gori run repeater`, `gori run send`, MCP `send_request`는 이벤트 100개나 10초에서 멈춥니다. 그때까지 읽은 이벤트가 응답 본문이 됩니다. 전송은 여전히 성공(`ok: true`)이고, `bounded`(`events` 또는 `time`)가 어느 한도에서 멈췄는지 알려 줍니다. 한도는 CLI의 `--sse-events=N` / `--sse-time=SEC`, MCP `send_request`, `fuzz_start`, `mine_start`의 `sse_max_events` / `sse_max_ms`로 정하고, `0`은 그 한도를 끕니다. 압축된 스트림은 시간 한도로만 멈춥니다. 다른 응답에는 영향이 없습니다.

TUI Repeater에는 한도가 없습니다. 스트림이 열려 있는 동안 응답을 보여 주며 초당 최대 네 번 다시 그리고, PRETTY(`p`)를 켜면 History의 EVENTS 패널처럼 이벤트마다 `event`, `id`, `data`를 첫 이벤트 기준 도착 시각(`+0.412s`)과 함께 나열합니다. `Space` → `s`(**Stop send**)는 스트림을 끝내고 그때까지 받은 이벤트를 모두 남깁니다. 전송은 `(stopped)` 표시가 붙은 성공으로 끝나고, 탭은 그 응답을 보관합니다. 다른 응답을 기다리는 전송도 Stop으로 끝낼 수 있으며, 이때는 연결이 끊긴 것처럼 실패합니다.

TUI Fuzzer와 Miner도 같은 이벤트 50개 / 5초 한도를 적용하며, 아직 이를 바꾸는 컨트롤은 없습니다. 스트림을 끝까지 읽으려면 `gori run`이나 MCP로 스윕을 실행하고 `0`을 넘기세요. 한도에서 멈춘 SSE 행은 각각 약 5초가 걸리므로, 시간 한도 이하의 타이밍 매처(예: `--mt '>=4000'`)는 그런 행 모두에 매치됩니다. 이벤트 스트림을 대상으로 시간 기반 테스트를 할 때는 `--sse-time`을 임계값보다 넉넉히 크게 잡으세요.

### 연결 재사용 {#connection-reuse}

스윕은 하나의 연결을 여러 요청에 재사용합니다. 요청마다가 아니라 워커마다 TCP 핸드셰이크를(`https`라면 TLS 핸드셰이크까지) 한 번만 치릅니다. 원격 오리진을 대상으로 할 때 대개 이것이 실행 시간의 가장 큰 비용입니다.

**HTTP/3.** HTTP/3으로 캡처한 플로우로 시드한 세션은 HTTP/3으로 스윕하고, `Space` `P` `3`(**Protocol…** → **Toggle HTTP/3**)으로 어떤 세션이든 HTTP/3으로 바꾸거나 HTTP/1.1로 되돌립니다. 그러면 템플릿 카드 제목이 `TEMPLATE (h3)`이 되고, 저장한 실행은 `H3`으로 표시됩니다. Repeater와 마찬가지로 HTTP/2를 끄고, `https://` 대상이 필요하며, WebSocket 프레임 스크립트와는 함께 쓸 수 없습니다.

**HTTP/2도 마찬가지입니다.** h2 스윕은 한 연결을 순차적으로 재사용합니다(스트림 1, 그다음 3, 그다음 5). 캡처된 h2 플로우로 시드한 스윕(History에서 `⇧I`, `gori run fuzz <flow-id>`)은 h2를 스스로 선택하며, 요즘 대상에서 캡처되는 트래픽은 대부분 그렇습니다. 왕복 시간이 0에 가까워 이득이 작게 나오는 루프백 측정에서, h2+TLS 요청 2000건이 1.56초에서 0.08초로, 핸드셰이크 2000회가 50회로 줄었습니다.

프레이밍이 명확하다고 증명할 수 없는 요청은 설정과 무관하게 소켓을 공유하지 않습니다. 실제 본문 길이와 어긋나는 `Content-Length`, `CL`+`TE`, 난독화된 프레이밍 헤더, `Connection: close`, `Upgrade`는 각각 자기 연결을 받습니다. 따라서 스머글링 페이로드가 다음 페이로드 결과의 프레이밍을 깨뜨릴 수 없습니다. 대상의 동작이 연결 단위일 때(연결 범위 rate limit, 연결로 고정하는 로드 밸런서) 또는 keep-alive 처리 자체를 시험할 때는 `--no-keep-alive`(CLI), `keep_alive: false`(MCP), Fuzzer ADVANCED 오버레이의 **Keep-alive** 토글로 재사용을 끕니다.

`gori run fuzz`는 실행이 쓴 연결 수를 출력합니다: `connections · 50 dialed · 2950 reused`.

### 타깃이 밀어낼 때 {#when-the-target-pushes-back}

`429`, 또는 `Retry-After`를 밝힌 `503`은 origin이 페이로드가 아니라 클라이언트에게 하는 응답입니다. 실행은 origin이 요청한 시간만큼(최대 30초. 값이 없으면 처음에는 0.5초 이하, 계속 막히면 점점 길게) 모든 워커를 멈춘 뒤 그 페이로드를 다시 보내고, origin이 통과시키는 속도에 맞춰 갑니다. 일부라도 통과하는 동안은 계속하므로, 제한이 빡빡한 대상에서는 몇 분이 걸릴 수 있습니다. 다섯 번 연속으로, 그리고 1분 동안 기다려도 응답이 없으면 포기합니다. 다른 요청은 통과하는데 한 페이로드만 거듭 거절되면 그 내용 때문에 거절된 것이므로, 그 페이로드만 포기하고 나머지 실행은 늦추지 않습니다. 연결이 하나뿐이면 그동안 응답받는 다른 요청이 없어서, 둘을 구분하는 데 최대 1분이 걸릴 수 있습니다. 포기한 페이로드는 `429`를 행으로 남기고, 실행이 끝날 때 테스트되지 않은 행으로 집계됩니다. 요청마다 실행하는 매크로 단계가 `429`를 받아도 똑같이 기다립니다. 기다림을 피하려면 `--rate`를 낮추세요.

리미터 자체를 테스트하려면 대기를 끄세요: `--no-backoff`, MCP `backoff: false`, 또는 Advanced의 **Wait out 429 and re-send**. 그러면 제한 응답 하나하나가 행이 됩니다. 레이스(`--race`)는 기다리지 않습니다.

타깃이 응답을 멈추면 실행이 끝납니다. 시작 시점에는 연결 실패나 타임아웃이 `max(concurrency, 10)`번 연속되면 끝나고, 한 번이라도 응답이 온 뒤에는 그 세 배가 연속되어야 끝나므로, 한 차례 끊김으로 긴 스윕이 끝나지는 않습니다. HTTP 상태 코드는 무엇이든 응답으로 치고, 직접 건 `--mt` 규칙에 매치된 타임아웃도 응답으로 칩니다.

### 헤드리스 실행 {#running-headless}

```bash
gori run fuzz <flow-id> \
  --auto \
  --wordlist params.txt \
  --mode sniper \
  --mc 200,302 \
  --fs 0
```

소스는 캡처된 플로우(`--flow`), 저장된 리피터 세션(`--repeater`, HTTP 또는 WebSocket), 원시 요청 파일(`--request`), 또는 stdin이 될 수 있습니다. 출력은 `text`, `json`, `jsonl`입니다. 이 형태는 일회성이며 이전과 호환됩니다. 같은 인자를 `gori run fuzz save` 뒤에 붙이면 모든 행이 영구 저장됩니다. 저장된 실행은 `fuzz list`, `fuzz show`, `fuzz delete`로 관리합니다.

**TUI의 Repeater 전송은 History에 기록됩니다.** 상태줄이 방금 쓴 id를 알려 줍니다(`sent → 200 in 391ms · History #84`). Settings → General → *Record Repeater sends*에서 끌 수 있습니다. WebSocket 전송(소켓의 증거는 프레임 트랜스크립트이고 세션이 이미 갖고 있습니다), 마크한 서브탭을 연결 하나로 또는 동시에 보낸 것, 타이밍 분석은 기록되지 않으며 상태줄이 한 번 그렇게 알려 줍니다.

나머지는 그대로 opt-in이고, 헤드리스 표면은 각자의 호출별 인자를 유지하며, 이 설정은 그 인자를 바꾸지 않습니다. `gori run repeater send --record-history`는 전송을 플로우로 기록하고 그 id를 출력합니다(기본 off). `gori run fuzz --record-history=none|matched|all`은 전송한 각 요청+응답을 기록합니다(`matched`는 매칭된 행만, `all`은 매 전송, 5000개 상한). MCP `send_request`는 `record_history:false`를 넘기지 않는 한 기록합니다.

기록된 플로우에는 모두 출처가 표시됩니다(History의 **SRC** 열, 쿼리의 `src:repeater` /
`src:fuzzer` / `src:gori`). 그래서 재전송이 대상 클라이언트가 만든 트래픽으로 잘못 읽히지
않습니다. [이 플로우는 어디서 왔나](/ko/guide/proxy/#flow-source)를 보세요.

두 도구 모두, 기록된 플로우는 와이어에 나간 요청입니다. 활성 세션 슬롯의 헤더 오버레이와 전송 시점에 치환된 `$BIND.NAME` 값이 그 안에 들어 있으므로, 그 플로우를 재전송·비교·스캔하면 실제 전송을 재현합니다. Fuzzer의 결과 행은 여전히 렌더된 템플릿을 보여 주며, "Repeater로 보내기"는 그 바이트로 탭을 시드하고 슬롯은 전송할 때마다 적용됩니다.

## 다음 단계 {#next-steps}

- [Decoder](/ko/guide/decoder/): 로컬 인코드/디코드/해시 체인
- [여러 단계로 된 흐름 테스트](/ko/guide/steps/): 저장한 요청을 순서대로, 한 단계를 바꿔 보내기
- [Scanning & Issues](/ko/guide/scanning/): Probe와 Param Miner
- [CLI Reference](/ko/reference/cli/): 모든 `run` 플래그
- [MCP Server](/ko/guide/mcp/): 에이전트로 퍼징 구동
