+++
title = "접근 제어 테스트"
description = "캡처한 요청을 여러 아이덴티티로 재전송하고 판정을 비교해 접근 제어 결함을 찾습니다."
weight = 75

[extra]
group = "워크벤치"
+++

접근 제어 결함은 대부분 세션 하나만 봐서는 드러나지 않습니다. 관리자로 로그인한 상태에서 `/admin/users`가 목록을 돌려주면 정상으로 보이지만, 익명 클라이언트나 읽기 전용 사용자, 다른 테넌트가 무엇을 받는지는 알 수 없습니다. **Authorize**는 이미 캡처해 둔 요청을 여러 아이덴티티로 재전송하고, 각 응답을 기준선(baseline)과 비교합니다. 기준선과 같은 응답을 받는 아이덴티티가 있다면 인가 우회일 가능성이 높습니다. Burp의 Autorize / Auth Analyzer, AuthMatrix에 해당하는 gori의 도구입니다.

**Authorize** 탭은 기본적으로 바 밖에 있습니다. <strong>`0`</strong>을 누르고 "auth"를 입력하거나, 커맨드 팔레트(`Ctrl-P` → **Go to Authorize**)를 쓰거나, Settings(`Ctrl-,`) → **Appearance** → **Tabs**에서 아홉 슬롯 중 하나를 내주세요.

## 아이덴티티란 {#what-an-identity-is}

아이덴티티는 **세션 슬롯**입니다. 이름, 재전송 직전에 캡처된 요청에 덧씌우는 정적 헤더 오버레이, 바인딩 값이 그 슬롯에 속하는 extract 규칙으로 이루어집니다. gori 어디서나 같은 슬롯을 씁니다. Authorize 탭은 모든 슬롯으로 재전송하고, Repeater나 Fuzzer 전송은 활성 슬롯 하나로 나갑니다(아래 [세션 슬롯](#session-slots-one-list-two-readers) 참고).

| 필드 | 동작 |
|-------|--------|
| **set** | 헤더를 upsert합니다. 같은 이름의 헤더(대소문자 무시, 원래 표기 유지) 값을 모두 교체하고, 없으면 추가합니다 |
| **remove** | 같은 이름의 헤더를 모두 제거합니다 |

"anonymous" 아이덴티티는 `Cookie`와 `Authorization`을 제거합니다. "admin"이나 "low-priv" 아이덴티티는 그 자리에 다른 세션의 값을 넣습니다. API라면 `X-Api-Key`를 설정하면 됩니다. 오버레이는 헤더 줄만 건드립니다. 요청 라인, 바디, `Content-Length`는 바뀌지 않으므로, 같은 요청을 자격증명만 바꿔 비교합니다.

탭에서 `i`를 누르면 아이덴티티 카드가 열립니다. 새 프로젝트는 두 개로 시작합니다. **as-captured**(오버레이 없음)와 **anonymous**(`Cookie`, `Authorization` 제거)입니다.

| 키 | 아이덴티티 카드에서 |
|-----|------------------------|
| `↑` / `↓` | 아이덴티티 선택 |
| `a` | 추가 |
| `e` / `↵` | 편집 |
| `d` | 삭제 |
| `b` | 이 아이덴티티를 기준선으로 지정 |
| `esc` | 닫기 |

추가·편집 폼에는 필드가 네 개 있습니다. **이름**(고유해야 하고 대소문자를 구분하지 않고 비교하며, 세 surface 모두 중복을 거부합니다), **remove**할 헤더(`drop headers:`, 값 없이 이름만 쉼표로 구분), **set**할 헤더(한 줄에 `Name: value` 하나씩), **refresh before**(`off`, `jwt-exp`, `ttl=10m`. [슬롯 갱신](#refreshing-a-slot) 참고)입니다. 슬롯의 갱신 단계는 그 바로 윗줄에 읽기 전용으로 표시됩니다. `⇥`로 필드를 옮기고 `↵`로 저장합니다(set 헤더 편집기 안에서는 줄바꿈을 넣습니다). 이름이 유효한 토큰이 아니거나 값에 CR/LF가 들어간 줄은 거부되며, 오류 메시지에 해당 줄이 표시됩니다.

아이덴티티는 프로젝트에 저장되므로 `gori run authorize`와 MCP 도구도 여기서 설정한 집합을 기본으로 씁니다. 목록에는 헤더 이름만 표시되므로 세션 쿠키가 화면에 보이지 않습니다. 폼에는 값이 보입니다.

화면에 이미 있는 결과는 이전 집합에서 나온 판정이므로, 아이덴티티 집합을 바꾸면 모두 다시 대기 상태가 됩니다.

## 세션 슬롯: 하나의 목록, 두 명의 독자 {#session-slots-one-list-two-readers}

이 탭은 요청 하나를 모든 슬롯으로 보내 답을 비교합니다. 다른 전송 경로는 모두 슬롯 하나를 씁니다. 슬롯을 고르면 이후 요청이 모두 그 슬롯으로 나갑니다.

활성 슬롯 고르기와 목록 편집은 별개의 동작입니다.

| 표면 | 활성 슬롯 고르기 | 목록 편집 |
|------|------------------|-----------|
| TUI | `Ctrl-P` → **Session slot**, 또는 `session:NAME` 칩 클릭 | 이 탭에서 `i` |
| `gori run` | 보내는 명령에 `--slot NAME` | `gori run session list \| show \| add \| from-flow \| from-request \| edit \| rm \| baseline \| refresh` |
| MCP | `set_active_session_slot` | `list_session_slots`, `create_session_slot`, `update_session_slot`, `delete_session_slot` |

활성 슬롯이 `send_request`, Repeater/Fuzzer 전송, 인터셉트 forward에서 바꾸는 것은 두 가지입니다.

- 그 슬롯의 **헤더 오버레이**가 `$BIND.NAME` 치환 이후 최종 와이어 바이트의 헤더 줄에만 적용됩니다. 그래서 `Content-Length`는 바뀌지 않고 본문은 바이트 그대로입니다.
- `$BIND.NAME`이 그 슬롯의 바인딩 테이블에서 해소됩니다. 슬롯에 속한 extract 규칙은 그 슬롯의 테이블에 쓰고, 어느 슬롯에도 속하지 않은 규칙은 전역 테이블에 씁니다. 그래서 저장된 문자열 `Authorization: Bearer $BIND.SESSION` 하나가 `admin` 슬롯에서는 admin의 토큰, `low-priv`에서는 저권한 사용자의 토큰이 됩니다.

슬롯 헤더는 `$BIND.NAME`과 `$GEN.NAME`만 해소합니다. 헤더 속 `$ENV.KEY`는 적힌 그대로 나가며, `gori run session add`/`edit`와 MCP의 슬롯 쓰기는 헤더에 그런 토큰이 있으면 경고합니다. 값을 직접 적으세요.

활성 슬롯이 하지 않는 일은 세 가지입니다.

- **Authorize 실행에는 적용되지 않습니다.** 이 탭은 전송마다 아이덴티티를 직접 지정하므로, 실행은 활성 슬롯을 무시합니다. 적용된다면 활성 슬롯의 `Cookie`가 쿠키를 없애는 아이덴티티까지 포함해 모든 아이덴티티를 덮어쓰고, 대기 중인 행이 모두 있지도 않은 우회를 보고합니다. 위의 두 번째 항목은 여전히 적용됩니다. 각 아이덴티티의 오버레이가 씌워질 때 `$BIND.NAME`은 그 아이덴티티의 바인딩 테이블에서 해소되므로, `admin`과 `low-priv` 양쪽의 `Cookie: session=$BIND.SESSION`은 서로 다른 두 세션으로 나갑니다.
- **저장되지 않습니다.** 프로젝트를 다시 열거나 `gori mcp`가 새로 연결되면 캡처된 그대로 시작합니다. 슬롯의 값은 메모리 전용이라, "admin이 활성"을 복원하면 `$BIND.SESSION`이 리터럴인 오버레이가 나가 원인을 알 수 없는 `401`을 받습니다.
- **`as-captured`는 두 가지 의미 모두에서 기준선입니다.** 활성 슬롯이 없으면 어떤 바이트도 바뀌지 않으므로, 슬롯이 생기기 전에 쓰인 프로젝트와 플레이북은 이전처럼 동작합니다.

여기에는 cookie jar가 없습니다. 슬롯에는 직접 쓴 헤더와 gori가 관찰한 값이 들어 있습니다. `--bind-from`은 지정한 플로우 하나를 재생해 그 값을 채우고, 슬롯의 갱신 단계는 목록에 넣어 둔 Repeater 세션을 재생합니다.

## 슬롯 갱신 {#refreshing-a-slot}

슬롯은 스냅샷이라서 긴 실행 도중에 토큰이 만료될 수 있습니다. 슬롯에 **갱신 단계**, 즉 로그인하는 Repeater 세션을 순서대로(예: `csrf-fetch → login`) 붙이면 슬롯이 스스로 다시 인증합니다. 각 단계의 응답은 슬롯의 extract 규칙을 거치고, 그 규칙이 슬롯을 다시 바인딩합니다. 단계는 슬롯 자신의 `$BIND.NAME` 값을 해소하고 슬롯 헤더 오버레이는 싣지 않으므로, 교체 대상인 만료된 자격 증명이 로그인 요청에 실리지 않습니다. 일회용 코드를 요구하는 로그인에는 [`$GEN.TOTP`](/ko/guide/repeater-and-fuzzer/#environment-variables)를 넣으면 갱신할 때마다 새 코드를 만듭니다.

| 표면 | 단계 추가 | 지금 갱신 | 정책 |
|------|-----------|-----------|------|
| TUI | Repeater의 로그인 서브탭에서 `Ctrl-P` → **Use as refresh for slot…** | 세션 슬롯 피커의 행에서 `Ctrl-R` | 아이덴티티 폼(이 탭의 `i`)의 **refresh before** 필드 |
| `gori run` | `session edit NAME --refresh 12,14` | `session refresh NAME` | `--refresh-before` |
| MCP | `update_session_slot{refresh}` | `refresh_session_slot` | 없음: `off`만 |

**refresh before** 정책은 슬롯으로 나가는 전송 직전에 갱신을 자동으로 실행합니다. `jwt-exp`는 슬롯에 바인딩된 JWT의 `exp`가 30초 이내로 남았을 때, `ttl=10m`은 마지막으로 성공한 갱신(없으면 슬롯에서 가장 오래된 바인딩) 이후 그 시간이 지났을 때입니다. 갱신 후에도 JWT가 곧 만료되는 상태면 실패로 칩니다. 활성 슬롯뿐 아니라 Authorize 실행이 보내는 모든 아이덴티티에 적용됩니다. 정책은 전송 전에 동작하고 응답을 읽지 않습니다. 이 탭에서 `401`은 판정일 뿐, 다시 로그인해 재시도하는 계기가 되지 않습니다.

정책은 운영자만 켭니다. TUI의 자동 갱신은 슬롯의 현재 자격 증명을 실어, 사전 scope 검사 없이 단계를 보냅니다. 그래서 `gori mcp`로 붙은 에이전트는 `refresh_before`를 `off`로만 정할 수 있고, 켜진 슬롯의 단계(`refresh` 목록, 또는 그 Repeater 세션의 요청이나 대상)를 바꾸면 정책이 꺼지며 응답에 그 사실이 표시됩니다. `refresh_session_slot`으로 단계를 수동 실행할 수는 있으며, 이때도 다른 에이전트 전송처럼 게이트를 거칩니다.

각 갱신 단계는 source `refresh`(`src:refresh`, SRC `RFRSH`)로 History에 남고, 갱신마다 이벤트가 하나 기록되며, `session:NAME` 칩은 갱신 중에 `⟳`, 실패 후에 `!`를 표시합니다. 실패하면 알림도 뜨고, 전송은 기존 값으로 나갑니다. 자동 갱신이 실패하면 30초 동안 다시 시도하지 않고, 3번 연속 실패하면 수동 갱신이 성공할 때까지 꺼집니다. Repeater 세션이 삭제된 단계는 `(deleted)`로 목록에 남고 실행되지 않습니다. 값은 프로세스마다 따로 있습니다. TUI에서 갱신해도 실행 중인 `gori mcp`의 값은 바뀌지 않습니다.

## 기준선 {#the-baseline}

실행마다 아이덴티티 하나만 **기준선**이 됩니다. 나머지 아이덴티티는 모두 이 응답을 기준으로 판정됩니다. 기준선으로 지정한 아이덴티티가 없으면(카드에서 `b`, JSON에서 `"baseline":true`) 캡처된 요청이 기준선이 됩니다. 이 요청은 원래 세션으로 나갑니다. 슬롯을 저장한다고 기준선이 되지는 않습니다. `admin`으로 캡처했고 `admin` 슬롯도 저장했다면 그 슬롯을 기준선으로 지정하세요. 지정하지 않으면 응답이 캡처와 같아서 우회로 표시됩니다.

실행에는 기준선 외에 아이덴티티가 하나 이상 필요하며, 세 surface 모두 그렇지 않은 실행을 거부합니다. 아이덴티티가 하나뿐이면 기준선을 기준선과 비교할 뿐입니다.

## 작업 흐름 {#the-loop}

1. **History**에서 시험할 플로우를 선택하고 `Space` `>` `a`(**Send flow to…** → **Send to Authorize**)를 실행합니다. **Sitemap**에서도 같은 동작으로 선택한 엔드포인트의 캡처 플로우를 큐에 넣습니다.
2. **Authorize** 탭에서 `i`를 눌러 비교할 아이덴티티를 구성합니다.
3. `Ctrl-R`은 아직 결과가 없는 요청을 모두 재전송하고, `⇧R`은 전부 다시 실행하며, `t`는 커서에 있는 요청을 실행합니다.
4. 테이블을 읽습니다. 위쪽 패널은 요청당 한 행으로 종합 판정을 보여주고, `⇥`로 선택한 요청의 아이덴티티별 상세를 아래 패널에서 확인합니다.
5. `Enter`를 누르면 [선택한 결과가 열려](#reading-one-result) 응답 전체를 읽을 수 있습니다.

한 번에 요청 네 개까지 동시에 재전송합니다. 한 요청 안에서는 기준선부터 아이덴티티를 하나씩 차례로 보내고, 결과는 큐에 넣은 순서대로 나옵니다. 안전하지 않은 메서드는 앞의 요청이 모두 끝난 뒤 혼자 실행합니다. 아이덴티티 중에 스스로 갱신하는 세션 슬롯이 있으면 요청을 한 번에 하나씩 보냅니다.

커넥션은 요청 사이에서 재사용하지만 아이덴티티끼리는 절대 공유하지 않습니다. 커넥션 지향 인증(내부 진단에서 흔한 NTLM, Negotiate)은 메시지가 아니라 커넥션을 인증하므로, 소켓을 함께 쓰면 `Cookie`를 제거한 아이덴티티에게도 기준선의 콘텐츠가 나가 존재하지도 않는 우회를 보고합니다. 이런 방식으로 인증하는 요청은 항상 새 커넥션으로 보냅니다.

서버가 천천히 보내라고 하면(`429`, 또는 `Retry-After`가 있는 `503`) 그 호스트로 가는 모든 요청이 요구한 만큼, 최대 30초까지 기다리고, 거절된 요청은 두 번까지 다시 보냅니다. 안전하지 않은 메서드는 다시 보내지 않습니다. 세 번 연달아 기다려도 소용이 없으면 더 기다리지 않습니다. 한 아이덴티티나 한 페이지만 계속 거절되면 여섯 번까지 기다립니다. 서로 다른 페이지 다섯 개가 잇달아 아무 응답도 받지 못하면 호스트가 죽은 것으로 보고, 그 뒤 1분 동안 그 호스트의 요청은 보내지 않고 `error`로 표시합니다. 이 요청들은 탭에서 `Ctrl-R`로 다시 실행할 수 있습니다.

`Ctrl-X`로 중지합니다. 중지 플래그는 요청 사이와 아이덴티티 사이에서 확인되므로 다음 전송에서 멈춥니다. 아이덴티티 도중에 잘린 요청은 판정을 내지 않으므로, 일부만 수행된 시도가 "enforced"로 읽히지 않습니다. [passive replay](#passive-replay)가 켜져 있을 때 중지하면 passive도 함께 멈춥니다. 다음에 `Ctrl-R`을 누르거나, `p`로 passive를 껐다 켤 때까지 멈춘 채로 있습니다.

큐와 결과는 프로젝트에 저장되지 않습니다. 실행이 의심스러운 요청을 찾은 상태에서 종료하거나 프로젝트를 나가면 먼저 묻습니다. 결과에서 이슈를 만들면 그 이슈가 다루는 요청과 응답 두 쌍은 저장됩니다.

## 결과 하나 읽기 {#reading-one-result}

`Enter`를 누르면 선택한 아이덴티티의 결과가 탭 전체에 열립니다. 아이덴티티 목록은 위에 남고, 아래에는 실제로 보내거나 받은 메시지가 그대로 나옵니다.

- `←` / `→`로 **REQUEST**와 **RESPONSE**를 전환합니다.
- `⇥`는 다음 아이덴티티로 넘어가면서 보던 패널과 줄을 유지합니다. 그래서 각 응답의 같은 필드를 바로 견줘 볼 수 있습니다.
- `Ctrl-F`로 텍스트를 찾습니다. `⇧`와 방향키로 선택하고, `y`로 선택한 부분을 복사합니다. 선택한 것이 없으면 메시지 전체를 복사합니다.
- `Esc`를 누르면 목록으로 돌아갑니다.

다음 동작은 선택한 아이덴티티를 대상으로 하며, 목록과 열린 결과에서 모두 쓸 수 있습니다.

| 동작 | 설명 |
|------|------|
| `Space` `>` `r` **Send to Repeater** | 그 아이덴티티가 보낸 요청을 새 Repeater 탭에서 엽니다 |
| `Space` `>` `f` **Send to Fuzzer** | 같은 요청을 Fuzzer에서 엽니다 |
| `Space` `>` `c` **Send to Comparer** | 기준선의 응답을 A, 이 아이덴티티의 응답을 B로 놓고 비교합니다 |
| `⇧F` **Add issue** | 제목, 호스트, 노트를 채운 이슈 양식을 엽니다 |

이슈를 저장하면 기준선과 이 아이덴티티의 요청·응답을 History에 기록하고 둘 다 이슈에 연결합니다. **SRC** 컬럼에는 `AUTHZ`로 표시됩니다. History의 기본 [뷰](/ko/guide/proxy/#views)에는 나오지 않으므로, `v`를 눌러 **All**을 고른 다음 `src:authorize`로 찾으세요. 양식을 취소하면 아무것도 기록하지 않습니다. 요청이 전송되지 않은 아이덴티티는 이슈로 남길 내용이 없습니다.

요청에는 그 아이덴티티의 헤더가 들어 있습니다. [세션 슬롯](#session-slots-one-list-two-readers)이 활성 상태이면 Repeater나 Fuzzer에서 보낼 때 그 슬롯의 헤더가 위에 덮입니다. 그럴 때는 보내기를 실행하는 순간 상태 줄에 알려 줍니다.

## 판정 읽기 {#reading-a-verdict}

각 아이덴티티의 상태 코드와 바디를 기준선과 비교합니다. 바디는 먼저 디코딩합니다(gzip / deflate / br / chunked).

| 판정 | 의미 |
|---------|-------|
| `baseline` | 이 행이 기준선입니다 |
| `different` | 상태 코드 **클래스**가 다르고(2xx vs 4xx vs 3xx) 이 아이덴티티가 2xx를 새로 얻지도 않았습니다. 접근 제어가 작동했다는 가장 분명한 신호입니다. 또는 두 리다이렉트가 서로 다른 목적지를 가리키거나, `200`이지만 [아이덴티티를 돌려보냅니다](#refused-at-200) |
| `same` | 상태 클래스가 같고, 디코딩한 바디가 바이트까지 똑같거나 요청할 때마다 바뀌는 값만 다릅니다. 또는 두 리다이렉트가 같은 곳을 가리킵니다 |
| `review` | 상태 클래스는 같은데 바디가 다릅니다. 두 바디가 비슷하면 값이 몇 개 다른지 함께 표시합니다. 또는 이 아이덴티티가 기준선이 받지 못한 2xx를 받았거나(`403 → 200`, `304 → 200`), 응답이 [아무것도 말해 주지 않거나](#answers-that-decide-nothing), 기준선이 페이지를 받지 못해 기준으로 삼을 것이 없었습니다 |
| `error` | 이 아이덴티티의 전송이 실패했습니다(TLS, DNS, 타임아웃, 거부). 비교된 것이 없습니다 |

리다이렉트끼리는 바디를 보기 전에 `Location`으로 판정합니다. 리다이렉트의 바디는 비어 있어서, 상태 코드와 바디만으로는 인증된 `302 → /dashboard`와 익명의 `302 → /login`이 모두 `same`으로 나옵니다. 두 응답 모두 `Location`이 있을 때, 완전히 같으면 `same`, 스킴·호스트·포트·경로가 같고 쿼리나 프래그먼트만 다르면 `review`(두 아이덴티티 모두 그 자원에 닿았습니다), 경로가 id 부분만 다를 때도 `review`, 그 밖에는 `different`입니다. 경로는 쓰인 대로 비교하므로 `/login`과 `/login/`은 다른 것으로 봅니다.

요청 단위 행은 이를 종합합니다. 기준선이 아닌 아이덴티티 중 하나라도 `same`이면 **BYPASS**(TUI 행에는 `⚠ N same`으로 표시), 전부 명확히 다르면 **enforced**, 전송이 *전부 실패*했으면 **error**, 그 밖에는 **review**입니다.

아무 응답도 받지 못한 요청에는 `same`도 `different`도 없으므로, 그 둘만으로 집계하면 enforced가 됩니다. 그래서 모든 surface가 이를 `error`로 구분해 보고합니다. 탭은 행을 `error`로 칠하고, `gori run authorize`는 그 행에 `[x] error`를 출력하며, MCP 판정은 `unanswered_count`와 함께 `error`입니다. 실행 전체가 아무것도 비교하지 못했다면(모든 요청이 게이트에 막혔거나 응답을 못 받았다면) CLI는 요약 줄에 그렇게 적고 0이 아닌 코드로 종료합니다. 그래서 종료 코드로 판정하는 스크립트가 죽은 호스트를 막아낸 엔드포인트로 오해하지 않습니다.

비슷하지만 똑같지 않은 바디는 새 CSRF 토큰이나 타임스탬프만 바뀐 채 유출된 페이지일 수도 있고, 다른 사용자가 받은 자기 페이지일 수도 있습니다. 둘을 가리려고 gori는 다른 아이덴티티를 모두 보낸 뒤 기준선을 한 번 더 보냅니다. `GET`에서만 그렇게 합니다. 기준선에서도 바뀐 값은 세지 않습니다. 그 밖에 다른 것이 없으면 행은 `same`이고 `the baseline's own page: only 1 value differs, and it changes on every request` 같은 설명이 붙습니다. 다른 것이 남으면 `review`이고 남은 개수를 셉니다(`similar, not identical: 18 values differ from the baseline's`). 두 사용자가 각자 받은 주문 목록이 이렇게 보입니다. 캡처한 응답만으로 이미 판가름이 나면 이 추가 요청은 보내지 않습니다.

두 바디의 모양이 다르면 설명에 기준선 페이지의 값을 얼마나 담고 있는지가 나옵니다(`another page or record: it holds 12% of the values in the baseline's`). 비율이 높은 행부터 열어 보세요.

세션이 만료된 아이덴티티는 모든 행이 `different`라서 잘 막힌 것처럼 보입니다. 자기 인증 정보를 싣는 아이덴티티가 요청 세 개 이상에서 로그인 요구만 받았다면 요약이 알려 줍니다(`low-priv was asked to sign in on all 12 requests: its session may have expired`). [슬롯을 갱신](#refreshing-a-slot)하고 다시 실행하세요.

모든 요약은 `review` 응답을 우회 건수 옆에 `N to review`로 셉니다. 헤더를 바꿔도 이 요청이 달라지지 않는 아이덴티티는 보내지 않으며, 행에 `enforced · 1 not tested`처럼 표시합니다. 비슷하다는 기준은 SimHash 거리 3 이내이면서 크기 차이 10% 이내입니다.

일치한 아이덴티티가 기준선의 인증 정보를 여전히 보냈다면 설명에 그 헤더가 나옵니다(`this identity still sent the baseline's X-Api-Key`). 그 헤더 덕분에 통과했을 수 있으니, 아이덴티티의 **remove**에 추가하고 다시 실행하세요.

### 200으로 거부한 응답 {#refused-at-200}

`200`으로 거부하는 사이트가 많습니다. 다음은 `different`이고, 어떤 경우인지 설명이 붙습니다.

- 오류가 담긴 짧은 JSON 바디, 또는 `OK`가 아닌 gRPC 상태
- 기준선은 데이터를 받았는데 바디가 비었거나 JSON에 데이터가 없는 응답(`[]`, `{"items":[],"total":0}`)
- 열리자마자 브라우저를 다른 곳으로 보내기만 하는 페이지: `location`을 바꾸거나 뒤로 가거나 창을 닫는 스크립트, meta refresh, 인증 서버로 스스로 제출되는 폼
- 로그인 폼, 앱 셸, 접근을 거부했다고 말하는 페이지(영어, 한국어, 일본어, 중국어와 몇몇 다른 언어)
- 기준선의 페이지가 그대로임을 캡처가 보여 주는데, 값도 태그도 기준선과 거의 겹치지 않는 페이지

사이트의 공통 틀을 넘어서는 내용이 함께 오면 거부로 치지 않습니다. 로그인 폼 옆에 기준선의 행이 일부 보이거나, 필드 몇 개만 가린 레코드이거나, 데이터가 스크립트나 폼 필드에 남아 있는 경우입니다. 값 하나로도 충분합니다. JSON 응답이라면 이름 하나, 페이지라면 전화번호나 메일 주소 하나입니다. 이때는 `review`이고, 기준선의 데이터가 얼마나 함께 왔는지 설명에 나옵니다. 다만 페이지에 이름만 남고 기준선의 다른 값이 없으면 알아채지 못합니다.

`POST`처럼 안전하지 않은 메서드에서는 동작이 실제로 수행됐거나, 기준선이 방금 수행해서 실패했을 수 있습니다. 그래서 다음도 `review`입니다. 빈 응답, 접근을 언급하지 않는 오류, 다른 곳으로 보내는 스크립트(`저장되었습니다` 후 목록으로 이동), 그리고 기준선은 정상 응답을 받았는데 이 아이덴티티는 접근을 거부했다는 말 없이 `400`, `404`, `409`, `410`, `412`, `422`를 받은 경우입니다.

### 기준선이 페이지를 받지 못했을 때 {#a-baseline-that-was-not-served}

기준선이 페이지를 받지 못하면 비교할 대상이 없으므로, 그 요청의 모든 아이덴티티가 `review`입니다. 이유는 기준선 행에 나오고, 요약에서는 `had a denied baseline`으로 셉니다. `4xx`와 `5xx` 외에 다음도 여기에 해당합니다.

- 로그인 페이지로 가는 리다이렉트
- 캡처한 응답은 페이지였는데 이번에는 리다이렉트, 로그인 폼, 브라우저를 다른 곳으로 보내는 스크립트, 접근을 거부했다고 말하는 페이지가 온 경우
- `200`이지만 짧은 JSON 바디에 `{"code":401,"msg":"…"}`처럼 데이터 없이 오류만 있거나, gRPC 상태가 `OK`가 아닌 경우
- 봇 검사, 또는 CSRF 토큰 때문에 거부된 응답

대개 세션이 만료된 것입니다. [슬롯을 갱신](#refreshing-a-slot)하거나 요청을 다시 캡처하세요.

기준선의 요청이 아예 응답을 받지 못하면 다른 아이덴티티는 보내지 않고, 그 요청은 `error`로 나옵니다.

### 아무것도 말해 주지 않는 응답 {#answers-that-decide-nothing}

다음 응답은 `same`도 `different`도 맞지 않아서 설명과 함께 `review`로 나옵니다.

| 응답 | 이유 |
|--------|-----|
| 이 아이덴티티가 받은 `429`, `503`, `502`, `504`, `408`, `425`, `520`~`530`, 또는 같은 뜻의 바디나 gRPC 상태 | 서버가 바빴을 뿐 거부한 것이 아닙니다 |
| 봇 검사(Cloudflare, AWS WAF, Akamai, DataDome, 캡차) | 아이덴티티가 아니라 클라이언트를 판단한 것입니다 |
| CSRF 토큰 때문에 거부된 응답 | 요청에 기준선의 토큰이 실려 있습니다. 엔드포인트 자체는 열려 있을 수 있습니다 |
| 바디에 기준선의 페이지가 전부 또는 상당 부분 들어 있는 `3xx`나 `4xx` | 페이지를 쓴 뒤에 권한을 검사해 페이지가 유출됐습니다 |
| 중간에 끊긴 응답 | 받지 못한 부분에 페이지가 있었을 수 있습니다 |
| 기준선의 응답에 데이터가 없는 `GET`: 빈 바디, `[]`, 추적 픽셀 | 거부할 것이 없었습니다 |
| 캡처에 있던 내용을 받지 못한 기준선 | 세션이 만료됐거나 데이터가 바뀌었을 수 있습니다 |
| (안전한 메서드에서) 브라우저를 다른 곳으로 보내기만 하거나, 그 자체가 거부인 페이지 | 이어지는 페이지를 테스트하세요 |
| 같은 URL로 돌아오는 리다이렉트 | 쿠키, 언어, HTTPS 때문에 한 번 되돌린 것입니다 |
| 둘 다 같은 URL의 다른 표기로만 리다이렉트 | `http`에서 `https`, `www.`, 끝 슬래시입니다. 도착하는 URL을 테스트하세요 |
| 앱 셸 | 싱글 페이지 앱은 모든 경로에 똑같은 빈 페이지로 답합니다. 앱이 보내는 API 요청을 테스트하세요 |
| `OPTIONS`, WebSocket 핸드셰이크, 로그인 페이지 자체 | 누구에게나 같은 응답입니다 |
| `ETag`도 `Content-Length`도 없는 `HEAD`·`304` 쌍 | 비교할 것이 없습니다 |

판정은 휴리스틱이고 판정 이름은 중립적입니다. 보안상 의미는 그 아이덴티티가 가져야 할 권한에 달려 있고, 그 권한은 운영자만 알기 때문입니다. 저권한 아이덴티티의 `same`은 우회일 가능성이 높습니다. 두 번째 관리자 세션의 `same`은 정상입니다. 사용자별로 원래 다른 페이지와, gori가 알아보지 못한 거부 페이지는 `review`로 나옵니다.

## 다른 사용자의 객체 {#another-users-object}

일반 실행은 요청하는 사람만 바꾸고 URL은 그대로 둡니다. 그래서 `/orders/1042`가 로그인한 사람이면 누구에게나 답하는 버그는 놓칩니다. 이 버그를 찾으려면 각 사용자가 *상대방의* 주문을 요청해야 합니다. 객체 id 테스트가 그 일을 합니다. URL의 어느 부분이 id인지, 각 아이덴티티가 가진 id가 무엇인지 알려 주면 gori가 모든 id를 그 아이덴티티 각각으로 요청합니다.

이 탭에서 `GET` 요청을 고르고 `Space` → `o`(**Test object ids…**)를 누르세요.

| 행 | 넣는 값 |
|----|---------|
| **id in** | id가 들어 있는 경로 조각이나 쿼리 파라미터(`←` / `→`). 가장 그럴듯한 위치가 먼저 선택됩니다 |
| 아이덴티티마다 한 줄 | 그 아이덴티티가 가진 id. 기준선에는 캡처된 id가 채워져 있습니다. 비워 두면 테스트에서 빠집니다 |
| **Send N GET requests** | `↵`로 보냅니다. 보내기 전에 정확한 요청 수를 보여 줍니다 |

최소 두 아이덴티티에 id가 있어야 하고, id는 서로 달라야 합니다. 결과는 `/orders/{2 ids}` 같은 새 행으로 추가되고 원래 요청의 행은 그대로 남습니다. 그 행에서 같은 키를 누르면 id를 고칠 수 있습니다. `Ctrl-R`과 `⇧R`은 이 행도 함께 실행하지만 패시브 재전송은 실행하지 않습니다.

판정은 id마다 따로 합니다. 소유자가 받은 응답이 기준선이고, 나머지 아이덴티티가 같은 id를 요청합니다. 자격 증명 없는 요청도 하나 더 보냅니다. 이 요청은 판정에 세지 않고, 객체가 공개된 것인지 확인하는 데만 씁니다.

| 판정 | 여기서의 의미 |
|------|---------------|
| `same` | 남의 id를 요청했는데 그 객체를 받았습니다. 관리자처럼 모두의 객체를 볼 수 있는 아이덴티티가 아니라면 IDOR일 가능성이 높습니다 |
| `different` | 거부되었습니다 |
| `review` | 누구의 객체가 돌아왔는지 gori가 판단하지 못했습니다. 이유를 알면 응답 위에 한 줄로 알려 줍니다. 객체가 공개된 것으로 보이거나, 두 객체의 응답이 비슷한 경우(예: 둘 다 빈 목록)입니다 |

이름이나 이메일처럼 알아볼 수 있는 값이 서로 다른 레코드의 id를 고르세요. `same`이 되려면 소유자의 응답에는 있고 요청한 아이덴티티 자신의 응답에는 없는 값이 돌아와야 합니다.

`GET`만 보내며, URL에 있는 id만 테스트합니다. id가 본문이나 헤더에 있으면 세션 슬롯을 지정하고 그 파라미터에 [Fuzzer](/ko/guide/repeater-and-fuzzer/)를 돌리세요.

## 무엇이, 왜 건너뛰어지는가 {#what-gets-skipped-and-why}

선택 범위에는 의미 있게 재전송할 수 없는 플로우가 섞일 수 있습니다. gori는 건너뛴 플로우를 빠짐없이 알려 줍니다.

| 이유 | 왜 | 우회 방법 |
|--------|-----|----------|
| **no identity changes them** | 어떤 아이덴티티도 이 요청의 바이트를 바꾸지 않습니다. 모든 시도가 같은 것을 보내니 응답도 구조상 일치하고, 행은 `same`으로 읽힙니다 | 이 엔드포인트가 인증에 쓰는 헤더를 set하거나 remove하는 아이덴티티를 추가하세요 |
| **not a safe method to repeat** | 기본적으로 `GET` / `HEAD` / `OPTIONS`만 재전송합니다. `POST` / `PUT` / `PATCH` / `DELETE`를 재전송하면 부수 효과가 아이덴티티 수만큼 다시 실행됩니다 | `--unsafe-methods`(CLI), `unsafe_methods:true`(MCP). 사람이 요청을 직접 고르는 TUI의 수동 큐는 어떤 메서드든 받습니다 |
| **signs the session out** | `/logout`을 재전송하면 기준선부터 차례로 모든 아이덴티티의 세션이 끝나고, 이후 요청은 모두 세션 없이 판정됩니다 | 안전하지 않은 메서드와 같습니다 |
| **a static file or preflight, the same for everybody** | 패시브 재전송과 `--query`에만 해당합니다. CORS preflight, `/favicon.ico` 같은 파일, 응답 헤더가 공유된다고 밝힌 스타일시트·스크립트·폰트·이미지입니다. 누구나 받으므로 행이 `same`으로 읽힙니다 | 플로우 id를 직접 지정하거나 탭으로 보내세요 |
| **never completed** | 비교할 응답이 캡처에 없습니다 | — |
| **answered by gori** | gori가 이 요청을 직접 처리했습니다. 뒤에 오리진이 없습니다 | — |
| **an identity it names no longer exists** | 객체 id 행이 가리키는 아이덴티티가 삭제되었거나 이름이 바뀌었습니다 | `Space` → `o`로 그 행을 열어 id를 다시 지정 |
| **outside project scope** | 아웃바운드 게이트가 소켓을 열기 전에 대상을 거부했습니다 | `--allow-unscoped`(CLI), `allow_unscoped:true`(MCP), 또는 스코프 include 규칙 추가 |
| **already queued** | 같은 플로우를 두 번 지정했습니다 | — |
| **the same request as another one here** | `--query`에만 해당합니다. 열 번 연 페이지나 폴링은 한 번만 재전송합니다. 바이트, 세션, 상태 코드가 같은 캡처 가운데 가장 최근 것을 씁니다. `Referer`만 다르면 같은 요청으로 봅니다 | 플로우를 id로 지정 |
| **no flow with that id** | 지정한 플로우 id가 없습니다(오타이거나 정리된 플로우) | — |
| **sent by gori, not the browser** | 패시브 재전송에만 해당합니다. 브라우징한 것이 아니라 gori 자신의 트래픽(Repeater 전송, 퍼즈 행, 에이전트의 요청)입니다 | — |

첫 번째 행은 요청에 `Cookie`가 있는지가 아니라, 어떤 아이덴티티든 요청의 바이트를 바꾸는지를 봅니다. `Cookie` 검사로는 `X-Api-Key` 같은 헤더로 인증하는 API를 놓칩니다.

## 패시브 재전송 {#passive-replay}

`p`는 무인 재전송을 켭니다. 프록시로 브라우징하는 동안, 완료되었고 스코프 안이며 안전한 메서드이고 최소 한 아이덴티티가 바꾸는 플로우가 자동으로 큐에 들어가 재전송됩니다. 기본은 꺼짐이고 다른 동작으로는 켜지지 않습니다. 이 탭에서 키 입력 없이 대상에 요청을 보내는 기능은 이것뿐입니다.

수동 큐와 달리 패시브에는 **스코프 include 규칙**이 필요합니다. 하나도 없으면 아무것도 재전송되지 않으며, `p`를 누를 때 gori가 그 사실을 알려 줍니다. 브라우저 세션은 진단 범위 밖의 호스트에도 많이 닿고, 패시브는 브라우저를 따라갑니다.

패시브는 플로우 id가 아니라 엔드포인트(`METHOD` + URL)로 중복을 제거합니다. `/orders`를 열 번 방문해도 다시 큐에 들어가지 않지만, `/orders?id=2`는 별도 행이 됩니다. 큐는 200개로 제한되며, 제한에 도달하면 알려 줍니다.

탭에는 패시브의 처리 현황이 계속 표시됩니다(`N seen · M queued · K skipped (이유)`).

## 키 {#keys}

| 키 | 동작 |
|-----|--------|
| `Ctrl-R` | Run pending: 아직 결과가 없는(실행한 적 없거나 전송이 실패한) 요청을 모두 재전송 |
| `⇧R` | Run all: 이미 결과가 있는 요청까지 포함해 전부 재전송 |
| `t` | 선택한 요청 하나만 실행 |
| `Ctrl-X` | 실행 중지 |
| `i` | Identities: 재전송에 사용할 아이덴티티 집합 편집 |
| `Space` → `o` | [객체 id 테스트](#another-users-object): 각 아이덴티티의 객체를 다른 모든 아이덴티티로 요청 |
| `p` | 패시브 재전송 토글 |
| `d` | 선택한 요청을 큐에서 제거 |
| `/` | 큐를 메서드 / 호스트 / 경로 / 판정으로 필터링 |
| `y` | 선택한 요청을 `METHOD host/path` 형태로 복사. 열린 결과에서는 선택한 부분이나 메시지 전체를 복사 |
| `Enter` | [선택한 결과 열기](#reading-one-result) |
| `⇧F` | 선택한 결과로 이슈를 만들고 두 요청·응답을 증거로 연결 |
| `↑` / `↓` | 요청 간 이동 |
| `⇥` | 선택한 요청의 아이덴티티 간 이동 |
| `PgUp` / `PgDn` | 상세 패널 스크롤 |
| `⇧X` | Clear: 큐와 모든 아이덴티티의 결과를 비움(먼저 확인을 묻습니다). `Space` → `X`도 같은 동작이며, `⇧X`는 History·Probe·Issues·Activity 피드에서도 같은 clear-all 키입니다 |

**History**나 **Sitemap**에서 `Space` `>` `a`(**Send flow to…** → **Send to Authorize**)로 요청을 이 탭에 넣습니다.

## 헤드리스 {#headless}

```bash
# 프로젝트에 저장된 아이덴티티로 캡처 플로우 두 개를 시험
gori run authorize 12 13

# 아이덴티티를 직접 지정하고, id 대신 QL 쿼리로 선택
gori run authorize --query 'host:acme.test method:GET status:200' \
  --identities identities.json --limit 20
```

`identities.json`은 탭이 저장하고 MCP 도구가 받는 것과 같은 형식입니다.

```json
[{"name": "anonymous", "remove": ["Cookie", "Authorization"]},
 {"name": "low-priv",  "set": [{"name": "Cookie", "value": "session=…"}]}]
```

텍스트 출력은 요청당 한 블록입니다. 왼쪽 끝을 훑으며 `[!] BYPASS`를 찾을 수 있는 헤드라인 뒤에 아이덴티티별 행이 이어집니다.

```
authorizing 2 requests × 2 identities (as-captured, anonymous) = 4 requests
[!] BYPASS    #1     GET    http://127.0.0.1:8399/admin/users  · 1 of 1 identity matched the baseline
      as-captured         baseline  200  118B     —
      anonymous           same      200  118B     Δ status 200 · size same · time -434 µs

[ ] enforced  #2     GET    http://127.0.0.1:8399/orders
      as-captured         baseline  200  118B     —
      anonymous           different 403  9B       Δ status 200 → 403 · size -109 B · time +272 µs
done · 2 requests replayed · 4 sends · 1 possible bypass
```

건너뛴 플로우는 아무것도 보내기 전에, 플로우 단위로 먼저 보고됩니다.

```
skipped 1 flow · 1 no identity changes them
  #1     GET    http://acme.test/pricing  — no identity changes them
```

[객체 id 테스트](#another-users-object)는 플로우 하나와 id 위치, 각 아이덴티티가 가진 id를 받습니다. 따로 지정하지 않으면 캡처된 id는 기준선의 것입니다.

```bash
gori run authorize 12 --param path:2 --owns low-priv=2077
```

```
testing 2 object ids in path 2 (as-captured 1042, low-priv 2077) — 6 sends, one per id without credentials
[!] BYPASS    #12    GET    https://api.example.com/orders/1042  · object ids in path 2  · 1 of 2 requests for another identity's object got it
      as-captured         1042  baseline  200  1.2KB    —
      low-priv            1042  same      200  1.2KB    Δ status 200 · size same · …
      anonymous           1042  different 401  0B       Δ status 200 → 401 · …
      low-priv            2077  baseline  200  1.1KB    —
      as-captured         2077  different 403  9B       Δ status 200 → 403 · …
      anonymous           2077  different 401  0B       Δ status 200 → 401 · …
```

TUI를 열지 않고도 슬롯 목록(`i` 카드가 편집하는 행들)을 관리할 수 있습니다.

```bash
gori run session list                       # 이름, 오버레이(값은 [REDACTED]), 소유한 규칙
gori run session add --name low-priv --set 'Cookie: session=…' --rule SESSION
gori run session edit low-priv --clear-set --set 'Cookie: session=new'
gori run session baseline as-captured
gori run session rm low-priv
```

`gori run` 프로세스는 보내고 끝나므로 `gori run session activate`는 없습니다. 대신 전송 명령에서 아이덴티티를 지정하세요. `--slot NAME`은 `send`, `repeater`, `repeater send`, `repeater race`, `repeater timing`, `repeater minimize`, `fuzz`, `mine`, `sequence`, `discover`, `retest run`에서 동작하며, `--bind-from`이 시드를 재생하기 전에 적용되므로 실행은 시드가 채운 슬롯으로 전송합니다.

`--format jsonl`은 요청이 끝나는 대로 한 줄에 하나씩 흘려보냅니다. `--format json`은 버퍼링했다가 마지막에 배열 하나를 냅니다. 둘 다 와이어 크기와 함께 판정이 비교한 디코딩 후 크기를 담습니다. gzip 응답이라면 두 숫자의 자릿수가 달라질 수 있습니다. 전체 플래그는 [CLI 레퍼런스](/ko/reference/cli/#run-authorize)에 있습니다.

## 에이전트에서 {#from-an-agent}

MCP 도구 네 개가 같은 엔진을 백그라운드 잡으로 실행합니다. `authorize_start`(`job_id`, 예정된 전송 수, 아이덴티티 이름, 스코프 게이트, 건너뛴 목록을 반환), `authorize_status`, `authorize_results`, `authorize_stop`입니다.

`authorize_results`는 답을 맨 앞에 놓습니다. `access_control`이 결과를 한 단어로 말하고(`BYPASS`, `enforced`, `review`, `error`, `nothing_sent`. 뒤의 둘은 비교된 것이 없다는 뜻), `summary`가 한 문장으로 풀어 주며, `bypasses`는 기준선이 아닌 아이덴티티가 기준선의 응답을 받은 요청을 페이징 없이 전부 나열합니다. 40 KB 응답 예산을 넘는 나머지는 `bypasses_unshown_ids`에 플로우 id로 남고, 자세한 내용은 `bypass: true`로 표시된 `results` 행에 있습니다.

[객체 id 테스트](#another-users-object)를 하려면 `authorize_start`에 플로우 하나와 `object_param`(`path:2` 또는 쿼리 파라미터 이름), `object_ids`(`{"low-priv": "2077"}`)를 주세요. 그러면 `bypasses`의 각 항목에 누가, 어떤 id를 요청했고, 누구의 것인지가 `objects`로 들어갑니다.

슬롯을 관리하는 도구가 여섯 개 더 있습니다. `list_session_slots`(활성 슬롯을 이름으로 표시하며, 요청하지 않는 한 헤더 값은 `[REDACTED]`), `create_session_slot`, `update_session_slot`, `delete_session_slot`, `set_active_session_slot`, `refresh_session_slot`입니다. `set_active_session_slot`은 그 서버 프로세스가 살아 있는 동안 다른 모든 도구의 전송이 어떤 아이덴티티로 나갈지 고르고, `refresh_session_slot`은 슬롯의 갱신 단계를 지금 실행합니다.

실행 한 번은 전송 2,000건으로 제한되며, 상한은 `플로우 × 아이덴티티`에 `GET`마다 하나를 더해 셉니다. 500행 쿼리에 아이덴티티 다섯(전송 최대 3,000건)이면 잘라서 실행하지 않고 두 요인을 밝히며 시작 전에 거부합니다. 여기서는 Layer 1 스코프가 엄격합니다. 스코프 밖 대상에는 `allow_unscoped:true`가 필요합니다.

## 아무것도 보내지 않은 실행은 증거가 아닙니다 {#a-run-that-sent-nothing-is-not-evidence}

모든 표면이 이 규칙을 지킵니다.

샌드박스나 exclude 규칙이 소켓을 열기도 전에 모든 전송을 거부했거나, 선택한 플로우가 전부 건너뛰어졌다면, gori는 "기준선과 일치한 아이덴티티 없음"이라고 **보고하지 않습니다.** 아무것도 보내지 않았다고 알립니다. 도중에 중지한 실행은 중지됐다고 알리고, 끝난 요청만 셉니다.

실제 `enforced`는 재전송한 요청에서 시험한 아이덴티티에 대해 접근 제어가 지켜졌다는 뜻입니다. 다른 엔드포인트, 다른 권한 경계, 모델링하지 않은 아이덴티티는 안전한 것이 아니라 시험되지 않은 것입니다.

## 다음 단계 {#next-steps}

- [Proxy & History](/ko/guide/proxy/): 이 탭이 재전송할 트래픽을 캡처하고 스코프를 설정합니다
- [Scanning & Issues](/ko/guide/scanning/): 확인된 우회를 Issue로 기록합니다
- [Scripting](/ko/guide/scripting/): 같은 비교를 CI에서 헤드리스로 실행합니다
- [MCP Server](/ko/guide/mcp/): 이 흐름을 에이전트에 맡깁니다
