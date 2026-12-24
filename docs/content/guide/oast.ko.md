+++
title = "Blind 취약점 검증을 위한 OAST"
description = "out-of-band 콜백(interactsh 등)을 잡아 blind SSRF, XXE, injection, 원격 파일 포함을 확인하세요."
weight = 70

[extra]
group = "워크벤치"
shot = "oast"
+++

응답에는 드러나지 않는 버그가 있습니다. blind SSRF, blind XXE, out-of-band SQL injection, 백오피스 브라우저에서만 발동하는 stored payload는 요청한 쪽에 답하는 대신 *다른 서버*로 연결을 시도합니다. **OAST**(Out-of-band Application Security Testing)는 그 서버를 제공합니다. gori가 interaction 리스너에 payload URL을 등록하고, 그 payload를 요청에 심어 두면, 대상이 그 서버로 보내는 DNS, HTTP, SMTP 콜백이 hit로 나타납니다.

**OAST** 탭은 기본적으로 탭 바 밖에 있습니다. <strong>`0`</strong>을 누르고 "oast"를 입력하거나, 명령 팔레트(`Ctrl-P` → **Go to OAST**)를 쓰거나, **Settings → Appearance → Tabs**에서 슬롯을 하나 주세요. 서브탭은 **Callbacks**(hit 목록, 기본)와 **Providers**(설정한 리스너) 두 개입니다.

<figure class="tui-shot">
  <img src="/images/tui/oast.svg" alt="interactsh payload로 들어온 복호화된 콜백 4건(DNS A 조회 2건, HTTP GET 2건)이 각각 source IP와 목적지 payload와 함께 나열된 gori OAST 탭의 Callbacks 테이블" width="1206" height="520">
  <figcaption><strong>OAST</strong> 탭은 payload를 등록하고, 대상이 그 payload로 보내는 모든 DNS, HTTP, SMTP 콜백을 복호화해 타임스탬프와 함께 나열합니다.</figcaption>
</figure>

## 동작 흐름 {#the-loop}

1. **OAST** 탭에서 `Ctrl-R`을 눌러 리스닝을 시작합니다. gori가 선택한 provider에 등록하고 폴링을 시작합니다. 새 프로젝트에는 provider가 없으므로 먼저 **Providers** 서브탭에서 하나를 추가하세요(`a`, public interactsh가 미리 채워져 있습니다).
2. `g`(get payload)를 누르면 **payload**(고유한 호스트명/URL)를 발급해 복사합니다. 리스너가 실행 중이 아니면 `g`가 리스너도 시작하고, `y`는 현재 payload를 다시 복사합니다. 또는 **Repeater** / **Fuzzer**에서 요청에 바로 삽입합니다(`Space` → **Insert OAST payload**가 커서 위치에 넣습니다). **History**에서는 `Space` → **Copy OAST payload**입니다.
3. 대상이 URL을 요청하거나 호스트명을 resolve할 만한 곳이라면 어디든 심습니다. URL 파라미터, `Host`/`X-Forwarded-For` 헤더, XML 엔티티, webhook 필드 등입니다.
4. 대상의 인프라가 이름을 resolve하거나 다시 연결해 오면, 콜백이 프로토콜(`dns` / `http` / `smtp`), 소스 IP, 타임스탬프, 어떤 payload가 발동했는지 알 수 있는 전체 sub-identifier와 함께 **Callbacks**에 나타납니다.

콜백은 대상이 접근해서는 안 될 서버에 접근했다는 증거입니다. 콜백이 없다고 안전하다는 증거는 아닙니다(egress가 필터링됐을 수 있습니다). 이 경로에서 콜백이 없었다는 뜻일 뿐입니다.

## Providers {#providers}

리스너는 각각 **provider**입니다. **Providers** 서브탭에서 추가하세요(`a` 추가, `e` 편집, `t` 활성/비활성, `d` 삭제). public preset은 타입을 고를 때 서버 호스트를 자동으로 채워줍니다.

콜백 테이블 위의 바에서 `g`와 `Ctrl-R`이 사용할 provider를 고릅니다. `←` / `→`로 순환하며(바에는 `‹ 이름 ›`으로 표시됩니다), **All**은 모든 provider의 콜백을 한 번에 보여줍니다. payload를 받거나 리스닝을 시작하려면 provider가 하나로 정해져야 하므로, **All** 상태에서 활성화된 provider가 둘 이상이면 `g`와 `Ctrl-R`이 선택 카드를 엽니다. `↵`로 고르면 바도 따라갑니다. 활성화된 provider가 하나뿐이면 묻지 않고 바로 실행됩니다.

| Provider | 설명 |
|----------|-----------|
| `interactsh` | 자체 호스팅 또는 public [interactsh](https://github.com/projectdiscovery/interactsh) 서버. 암호화된 **DNS, HTTP, SMTP** 콜백을 잡습니다. Public preset: `oast.pro`, `oast.live`, `oast.site`, `oast.fun`, `oast.me`. 새 provider와 `gori run oast listen` / `oast_start`의 기본 타입입니다. |
| `custom-http` | 직접 운영하면서 hit를 폴링하는 일반 HTTP 엔드포인트. |
| `webhook.site` | public [webhook.site](https://webhook.site) 서비스(HTTP 전용). |
| `BOAST` | [BOAST](https://github.com/marcohextor/BOAST) 서버(public preset `odiss.eu`). |
| `postbin` | PostBin 인스턴스(`postb.in`). |

interactsh를 쓰면 gori가 로컬에서 RSA 키 쌍을 생성해 공개 키를 등록하고 각 콜백을 복호화합니다(비밀 키는 프로젝트 데이터베이스에 `0600`으로 저장되며 로그에 남지 않습니다). payload id는 correlation id에서 로컬로 만들어지므로, 등록 한 번으로 추가 왕복 없이 payload를 여러 개 발급할 수 있습니다.

## 리스너 재개 {#resuming-a-listener}

콜백은 늦게 오는 경우가 많습니다. 누군가 백오피스 페이지를 열어야 발동하는 stored payload, 야간 배치가 재시도하는 webhook, 큐 뒤에 있는 injection이 그렇습니다. 리스너는 자신을 시작한 세션보다 오래 유지됩니다.

`Ctrl-X`는 폴링을 멈추지만 등록은 유지합니다. gori를 종료하거나 프로젝트를 떠날 때도 마찬가지입니다. 이미 심어둔 payload는 계속 resolve됩니다. `Shift-R`을 눌러 **RESUME LISTENER**를 열고 저장된 세션을 고르면 gori가 다시 폴링을 시작합니다. 자리를 비운 사이 provider가 버퍼링해 둔 콜백은 다음 폴링에서 들어오고, 그 세션에 이미 쌓인 콜백도 아래에 남아 있습니다.

| 키 | 피커에서 |
|-----|---------------|
| `↵` | 이 세션의 폴링 재개 |
| `x` | 릴리스: 끝난 engagement의 서버 측 상태를 해제합니다. 콜백은 남습니다. |

interactsh 서버는 재시작 등으로 등록 정보를 잃을 수 있습니다. 이때 폴링 오류가 서버에 세션이 더 이상 없다고 알려줍니다. `Ctrl-X`로 멈추고 `Shift-R`로 재개하면 같은 세션이 다시 등록되고, 심어둔 payload도 다시 resolve됩니다. 그 사이에 온 콜백은 유실됩니다.

콜백은 프로젝트별로 보존되는 이력입니다. gori는 시작할 때 리스너를 재개하지 않으므로, 프로젝트를 다시 열어도 확인 없이 서드파티 provider에 다시 연결하지 않습니다.

세 표면 모두 같은 세션을 재개합니다. `gori run oast list` / `resume` / `release`와 MCP `list_oast_sessions` / `oast_resume` / `oast_release`는 이 피커가 보여주는 것과 동일한 행을 다루고, 헤드리스로 재개한 리스너도 콜백을 프로젝트에 기록하므로 탭에서도 보입니다. `gori run oast listen`과 MCP `oast_start`는 기본적으로 임시입니다. 프로젝트 없이 등록하므로 그 등록은 프로세스와 함께 끝납니다. 다만 `--save` / `persist: true`를 주면 같은 행을 쓰기 때문에, 헤드리스나 에이전트가 띄운 리스너도 이 피커에 올라옵니다.

재개한 세션은 시작할 때 쓴 저장 프로바이더로 폴링합니다. 저장 프로바이더 여러 개가 같은 서버를 다른 토큰으로 가리켜도 마찬가지입니다. 이전 버전 gori가 저장한 세션은 프로바이더를 기록하지 않았으므로, 등록할 때 쓴 토큰으로 프로바이더를 찾습니다. 그래도 후보가 둘 이상 남으면 탭은 재개하지 않으며(`gori run oast resume ID`를 안내합니다), `gori run oast resume`과 `oast_resume`은 세션에 저장된 토큰으로 폴링하고 그 사실을 알립니다.

어느 표면도 알아서 재개하지 않습니다. 프로젝트를 열거나 MCP 서버를 바인딩하거나 `gori run`을 시작해도 리스너가 되살아나지 않습니다.

## 키 {#keys}

| 키 | 동작 |
|-----|--------|
| `Ctrl-R` | 리스닝 시작(provider에 등록하고 폴링 시작) |
| `Ctrl-X` | 폴링 중지(세션은 유지되며 `Shift-R`로 재개) |
| `Shift-R` | 저장된 리스너 재개 |
| `g` | 현재 payload 가져오기 / 복사(**All**이면 provider를 고르는 카드) |
| `←` / `→` | 바가 사용할 provider 순환 |
| `y` | 목록에서는 현재 payload 복사, 콜백의 `↵` 상세 안에서는 그 콜백 복사 |
| `Shift-F` | 선택한 콜백을 Issue로 등록 |
| `/` | 콜백 목록 필터링 |
| `a` / `e` / `t` / `d` | Providers 서브탭: 추가 / 편집 / 활성·비활성 / 삭제 |

## 콜백을 Issue로 {#filing-a-callback}

콜백은 대상의 인프라가 접근할 이유가 없는 서버에 접속했다는 뜻입니다. `Shift-F`(또는 `Space` → **Add issue**)는 선택한 콜백을 **Issue**로 등록합니다. 프로토콜과 소스가 미리 채워지고, raw interaction이 notes로 함께 들어갑니다. **HIGH**로 열리며, 확정 전에 Tab으로 severity 행으로 옮겨 `←` / `→`로 등급을 바꿀 수 있습니다.

## 헤드리스 {#headless}

`gori run oast listen`은 기본적으로 임시이며 저장소를 쓰지 않는 리스너입니다. payload를 등록하고 stdout에 출력한 다음, 멈출 때까지 콜백을 스트리밍합니다. `--save`를 붙이면 프로젝트 세션이 되어 콜백이 프로젝트에 기록되고, 종료해도 등록이 유지되며, 아웃오브밴드 프로브 룰이 페이로드를 만들 세션이 생깁니다.

```bash
gori run oast presets                          # list the built-in public providers
gori run oast presets --check                  # …각 프리셋의 도달 가능성까지 확인
gori run oast listen                           # interactsh, poll until Ctrl-C
gori run oast listen --provider webhook.site   # a different provider
gori run oast listen --once --json             # poll once, emit JSON lines
gori run oast listen --save                    # …프로젝트 세션으로 저장
```

### 등록이 실패할 때 {#when-registration-fails}

등록은 서드파티 서버와 HTTPS로 통신하므로, 밖에서 보면 똑같아 보이는 네 가지 이유로 실패할 수 있습니다. 이름이 해석되지 않거나, 포트가 차단됐거나, 이 머신의 트러스트 스토어가 인증서를 거부했거나, 프로바이더가 다운된 경우입니다. gori는 실패한 단계(stage)를 알려 주며, 단계마다 해결 방법이 다릅니다.

| 단계 | 의미 | 할 일 |
|------|------|-------|
| `dns` | 이름이 해석되지 않아 아무것도 다이얼하지 않음 | 제한된/split-horizon 리졸버. 다른 프리셋은 해석되는지 확인 |
| `connect` | TCP 연결이 거부·차단·타임아웃 | 이그레스 필터링이거나 그 호스트가 다운됨. `--server=URL`로 다른 프리셋 시도 |
| `proxy` | 업스트림 프록시가 프로바이더에 닿기 전에 거부 | settings.json의 `network.upstream_proxy*`. 다른 프로바이더도 같은 구간을 탐 |
| `tls-verify` | 인증서 체인이 거부됨 | 이 머신의 트러스트 스토어(아래 참고)이거나 그 호스트 인증서 만료. `--check`로 둘을 구분 |
| `tls` | 인증서를 판정하기도 전에 핸드셰이크가 깨짐 | 신뢰 문제가 아니므로 CA 번들로는 해결 불가 |
| `timeout` | 포트가 연결을 받은 뒤 응답이 없음 | 조용한 드롭(인라인 IPS, 블랙홀 이그레스) |
| `exchange` | 연결 후 전송이 깨졌거나 프로바이더가 거부 | 리셋이나 무응답. 프로바이더가 답했다면 그 판정을 보고 `--token` 확인 |
| `dial` | 프로바이더 URL 자체가 잘못됨 | `--server` 수정 |

`gori run oast presets --check`는 내장 프로바이더 전부를 한 번에 프로브해 프리셋별 단계를 출력합니다. 한 호스트만 실패하고 나머지 넷은 응답하면 그 호스트의 장애입니다. 전부 `tls-verify`로 실패하면 이 머신의 CA 스토어 문제입니다.

```bash
gori run oast presets --check
[ ok ] interactsh    Public Interactsh (oast.pro)   https://oast.pro    ok         HTTP 200
[fail] interactsh    Public Interactsh (oast.fun)   https://oast.fun    dns        DNS lookup for oast.fun failed — …
```

어떤 프로바이더도 응답하지 않았을 때만 비정상 종료 코드를 반환하므로, 스크립트에서 이 머신이 OAST를 할 수 있는지 확인하는 데 쓸 수 있습니다. `--project NAME`(또는 `--db PATH`)을 주면 그 프로젝트가 다이얼하는 방식, 즉 고정된 업스트림 프록시와 타임아웃으로 프로브하므로 결과가 그 프로젝트의 실행과 일치합니다.

### 커스텀 CA 번들 {#custom-ca-bundles}

TLS를 검사하는 프록시 뒤에 있거나, 사설 CA로 서명한 자체 호스팅 interactsh를 쓴다면 `tls-verify`가 나옵니다. `SSL_CERT_FILE`을 그 CA가 든 PEM 번들로(또는 `SSL_CERT_DIR`을 인증서 디렉터리로) 지정하세요.

```bash
SSL_CERT_FILE=/path/to/corp-ca-bundle.crt gori run oast listen
```

gori 자신의 서비스 트래픽(OAST 프로바이더와 업데이터)에서는 번들이 시스템 트러스트 스토어에 더해집니다. 사내 루트만 든 번들을 지정해도 공개 프리셋은 계속 동작합니다. 타깃 트래픽은 스토어를 대체하는 기존 방식을 유지합니다([verify_upstream](/ko/reference/config/) 참고). `--ca-file` 플래그는 없습니다. 환경 변수 하나가 모든 프로바이더와 표면, gori와 함께 쓰는 다른 도구에 적용됩니다. `--insecure-upstream`(또는 `-k`)은 OAST 서버에 적용되지 않습니다. 그 옵션은 인증서가 깨진 대상을 위한 것이고, gori는 자신의 서비스 트래픽을 항상 검증합니다.

위 피커가 재개하는 프로젝트의 저장된 세션도 헤드리스로 다룰 수 있습니다.

```bash
gori run oast list                             # id, provider, payload host, hits, last poll
gori run oast resume 7                         # re-arm session #7 and stream its callbacks
gori run oast resume 7 --once --json           # one poll, JSON lines, then exit
gori run oast release 7                        # deregister it; its callbacks stay
```

`resume`은 종료해도 등록을 유지하고(Ctrl-C는 폴링만 멈춥니다) 받은 콜백을 프로젝트에 저장하므로 OAST 탭에서 같은 hit를 봅니다. `listen --save`도 첫 폴링부터 똑같이 동작합니다. 정리는 둘 다 `release`로 합니다.

블라인드 액티브 체크도 저장된 세션이 있어야 동작합니다. `ssrf_oast`, `xxe_oast`, `cmd_injection_oast`, `rfi_oast`, `log4shell_oast`, `java_deserialization_oast`는 페이로드를 심어두고 대상이 연락해오기를 기다리므로 저장된 세션을 대상으로 페이로드를 만듭니다. 세션이 없으면 계획도 전송도 하지 않습니다. 빈 결과가 "블라인드 취약점 없음"으로 읽히지 않도록 `gori run probe --active`(그리고 MCP `probe_scan`의 `out_of_band` 필드)가 그 사실을 알려줍니다.

저장된 provider(**Providers** 서브탭의 행들)도 `gori run oast providers add|update|enable|disable|delete|list`로 헤드리스에서 관리할 수 있고, `listen`과 `resume`은 폴링 주기를 정하는 `--interval SEC`(기본 5)를 받습니다.

모든 플래그는 [CLI Reference](/ko/reference/cli/#run-oast)를 참고하세요. MCP에서는 에이전트가 `oast_presets` / `oast_payload` / `oast_poll` / `list_oast_sessions`(읽기, 단 `oast_payload`와 `oast_poll`은 `--read-only`에서 제외됩니다)와 `oast_start` / `oast_stop` / `oast_resume` / `oast_release`(동작)로 같은 엔진을 구동합니다. `oast_start`는 `listen`에 대응하는 임시 도구이고, `persist: true`를 주면 `--save`처럼 동작합니다. `oast_resume`은 `oast_poll`과 `oast_payload`가 받는 `session_id`를 돌려주고 그 폴링 결과는 CLI와 마찬가지로 저장됩니다. 저장했거나 재개한 세션에 `oast_stop`을 호출하면 `Ctrl-X`처럼 폴링만 멈추고 세션은 다시 재개할 수 있게 남습니다.

> 콜백은 대상이 서드파티 interaction 서버에 접속했다는 뜻이며, public interactsh/webhook 서버는 그 콜백의 메타데이터를 봅니다. 테스트 권한이 있는 시스템에만 OAST를 실행하고, 민감한 engagement에서는 자체 호스팅 서버를 우선하세요.

## 다음 단계 {#next-steps}

- [Repeater & Fuzzer](/ko/guide/repeater-and-fuzzer/): payload를 심고 여러 위치에서 fuzz합니다
- [Scanning & Issues](/ko/guide/scanning/): 확인된 콜백을 Issue로 승격합니다
- [MCP Server](/ko/guide/mcp/): 에이전트가 payload를 등록하고 hit를 폴링하게 합니다
