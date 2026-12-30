+++
title = "웹 보안 스캐닝과 Issues"
description = "Probe 스캐너, Param Miner, 그리고 결과를 Issues로 트리아지하기."
weight = 30

[extra]
group = "핵심"
shot = "probe"
+++

gori에는 수동 테스트와 나란히 돌아가는 자동 분석 기능이 있습니다. **Probe**는 트래픽에서 이슈를 찾고, **DOM**은 페이지가 브라우저 안에서 입력을 다루는 방식을 기록하고, **Param Miner**는 숨은 입력을 발견하며, **Issues**는 결과를 트리아지하는 곳입니다.

## Probe: 스캐너 {#probe-the-scanner}

**Probe**는 보안 이슈를 유형과 심각도로 묶습니다. 패시브 체크는 브라우징하는 동안 추가 요청 없이 실행되며 **History** 플로우와 **Repeater** 전송 결과를 검사합니다.

**액티브** 체크는 light-touch입니다. 이미 캡처한 트래픽에 안전하고 양이 적은 프로브 몇 개만 보냅니다. 기본적으로 안전한 메서드(`GET` / `HEAD`)만 프로브하고([룰 네 개](/ko/reference/probe-rules/#active)는 다른 메서드로 고정된 무해한 요청을 보냅니다), 고유한 표면마다 한 번씩만 테스트하며, 액티브 모드를 활성화하기 전에는 자동 파이프라인이 아무것도 보내지 않습니다. 활성화하려면 Probe 탭에서 `m`(**Set mode**)을 누르거나 `gori run probe mode active`를 실행하세요. 새 프로젝트는 `passive`로 시작합니다. 플로우별 *Run active scan*은 일회성 실행이라 어느 모드에서든 동작하고, 이미 본 표면도 다시 테스트합니다. 흔적을 적게 남기면서 짐작(파라미터가 반사되는지, origin이 허용되는지)을 빠르게 확인할 때 쓰세요.

안전하지 않은 메서드(`POST` / `PUT` / `PATCH` / `DELETE`)를 다시 보내면 서버 상태가 변경될 수 있으므로 항상 직접 켜야 합니다. 한 번만 재전송하려면 플로우별 *Run active scan* 팝업에서 **unsafe methods**를 체크하세요. Probe를 **AGGRESSIVE** 모드로 전환하면 안전하지 않은 메서드도 자동으로 프로브하고 룰별 상한이 높아집니다(더 넓은 파라미터 집합, 더 넓은 forbidden-bypass 헤더 집합, SQL 인젝션 룰에서는 숫자 문맥의 참/거짓 쌍과 MySQL 외에 PostgreSQL·MSSQL 지연 페이로드). AGGRESSIVE는 프로젝트 스코프 안에서만 동작하므로 자동 파이프라인이 스코프를 벗어난 호스트를 건드리는 일은 없습니다. 플로우별 팝업은 직접 고른 플로우에 실행되며 스코프에 포함된 호스트로 제한되지 않지만, 샌드박스와 제외 규칙에는 막힙니다.

<figure class="tui-shot">
  <img src="/images/tui/probe.svg" alt="심각도와 범주로 묶인 패시브 이슈를 나열하는 gori Probe 스캐너: 허용적 CORS, 누락된 CSP와 HSTS, 쿠키 플래그 문제, 캐시 가능한 응답, 각각 영향받는 호스트 표시" width="1206" height="520">
  <figcaption><strong>Probe</strong>는 브라우징하는 동안 패시브 이슈(CORS, 쿠키 위생, 누락된 보안 헤더, 정보 노출)를 심각도와 범주로 묶어 보여 줍니다.</figcaption>
</figure>

| 범주 | 다루는 내용 |
|----------|----------------|
| `headers` | 보안 헤더(HSTS, CSP·report-only-only, XFO, Permissions-Policy 등), 평문 Basic 인증, http://로 제출된 비밀번호 또는 http://로 제공된 로그인 폼, 혼합 콘텐츠, 캐시 가능한 API 응답, 공유 캐시가 저장할 수 있는 Set-Cookie, MIME 타입 혼동(`nosniff` 없이 스니핑 가능한 타입으로 나가는 HTML 본문, `text/html`로 제공되는 JSON), JWT 취약점(`alg:none`, 비표준 alg, `exp` 없음, 키 주입용 `jku`/`x5u`/`jwk` 헤더), 잘 알려진 기본 시크릿으로 서명된 JWT나 Flask·Django·Rack 세션 쿠키, `integrity` 없는 크로스 오리진 서브리소스, 줄 끝이 bare LF인 응답 헤드(디싱크 전제 조건), 취약한 OAuth/OIDC 인가 요청(implicit grant, PKCE `plain` 또는 PKCE 없음, `state`/`nonce` 없음) |
| `cookies` | `Secure` / `HttpOnly` / `SameSite` 및 관련 쿠키 위생 |
| `tech` | 기술 및 프로토콜 핑거프린트(Project 탭에도 표시) |
| `infoleak` | 본문 노출, URL / WS 프레임의 비밀 값, GraphQL introspection, 프로덕션 스크립트에 딸려 나간 소스맵(액티브 `sourcemap_active`가 소스맵을 직접 요청해 실제로 제공되는지 확인), 디렉터리 리스팅, JWT 페이로드의 민감한 클레임, 클라이언트에 노출된 설정·진단 파일(`.env`, `.git/config`, `phpinfo()`, `.htpasswd`, `wp-config` 자격증명, Spring actuator env. 액티브 `exposed_files_active`가 무작위 경로 control과 함께 오리진마다 한 번 직접 요청하기도 함), 출력 형식으로 알아보는 운영·진단 엔드포인트(Prometheus 메트릭, Go pprof와 expvar, nginx stub_status, PHP-FPM 상태, Apache server-status, Spring Boot Actuator 인덱스, JVM 힙 덤프. 액티브 `ops_endpoints_active`가 `/metrics`, `/actuator`, `/debug/pprof/`를 오리진마다 한 번 요청하기도 함), 실행되지 않고 그대로 제공된 PHP·JSP·ASP.NET 소스, 프로덕션에서 닿는 프레임워크 디버그 모드와 대화형 디버거(Symfony, Werkzeug/Flask, Django, Laravel, Rails, ASP.NET), 액티브 `verbose_error`가 파라미터를 배열로 보내 끌어낸 스택 트레이스나 디버그 페이지, 의심되는 서브도메인 테이크오버, 응답 헤더에 적힌 내부 호스트명 또는 RFC 1918 주소, 그리고 쿠키·파라미터·hidden 필드에 실린 네이티브 직렬화 블롭(Java, .NET `BinaryFormatter`/ViewState, PHP), 즉 안전하지 않은 역직렬화 표면과 MAC 없이 내려온 ASP.NET ViewState, 노출된 API 문서·스키마와 대화형 GraphQL IDE(Swagger UI, OpenAPI/Swagger 스펙, GraphiQL, GraphQL Playground, ReDoc. 액티브 `api_docs_active`가 스펙 경로를 오리진마다 한 번 직접 요청하기도 함), 요청 URL에 실린 알려진 프레임워크 세션 식별자, 익명으로 객체 목록을 내주는 클라우드 스토리지 버킷(S3, GCS, Azure Blob), JSON 응답에 담긴 비밀번호 해시, 그리고 스키마 이름을 제안하는("Did you mean …") GraphQL 오류 |
| `cors` | 와일드카드 / null origin / 자격 증명 관련 오설정; `Vary: Origin` 없이 캐시된 반사 origin; 액티브 origin 프로브(외부 origin, 그것이 거절되었을 때만 유사 origin, 호스트마다 한 번 null origin); 모든 오리진을 허용하는 Flash/Silverlight 크로스 도메인 정책(`domain="*"`); 쿠키가 실린 요청에 응답하는 JSONP 엔드포인트. 콜백 파라미터를 붙여야만 JSONP로 바뀌는 JSON도 확인(`jsonp_active`) |
| `client` | 페이지·번들 스크립트의 클라이언트 사이드 의심 지점: DOM 기반 XSS(소스가 싱크로 흐름), DOM 클로버링, 프로토타입 오염, postMessage 취약점, 클라이언트 사이드 경로 탐색(URL이 제어하는 값이 인코딩 없이 `fetch`/XHR/axios URL에 들어감), 그리고 LLM 에이전트를 조종하려는 응답 본문(`llm_prompt_injection`, 탐지만 함). 휴리스틱이므로 확인이 필요한 단서로 다루세요 |
| `active` | light-touch 프로브로 확인됨: 반사되는 파라미터, backslash-powered 주입 지점, 오픈 리다이렉트, 등록되지 않은 `redirect_uri`로 리다이렉트하는 OAuth 인가 엔드포인트, CRLF/응답 헤더·호스트 헤더 인젝션, 접근 제어 우회(위조된 클라이언트 IP / 경로 정규화 / URL-rewrite 헤더), NGINX alias·파라미터·URL 경로 조각의 경로 탐색, 서버 사이드 템플릿 인젝션(SSTI)과 클라이언트 사이드 템플릿 인젝션(AngularJS, Vue), OS 커맨드 인젝션(셸 산술 폴리글롯의 서로 다른 두 곱이 각각 파라미터의 카나리 사이에 나타나야 함), Next.js 미들웨어 우회(CVE-2025-29927: 미들웨어가 거절한 GET을 미들웨어 이름을 담은 `x-middleware-subrequest`와 함께 다시 보내고, 무작위 값 control과 비교), 에러 기반 SQL 인젝션(파라미터마다 구문을 깨는 페이로드를 붙이고, 깨끗한 baseline에는 없는 데이터베이스 오류 서명이 프로브 응답에만 나타나면 보고. 같은 응답에 XPath 엔진 오류가 나타나면 XPath 인젝션으로 보고), 불리언 기반 블라인드 SQL 인젝션(파라미터마다 항상 참인 브레이크아웃과 항상 거짓인 브레이크아웃을 보내, 참 쪽은 baseline과 같고 거짓 쪽은 다르면 보고), 시간 기반 블라인드 SQL 인젝션(기본 비활성, 아래 참고), 그리고 **대역 외**로 확인하는 블라인드 SSRF. URL 파라미터를 [OAST](/ko/guide/oast/) 페이로드로 향하게 하고 서버가 콜백을 걸면 발견으로 올립니다. 블라인드 OS 커맨드 인젝션도 같은 방식으로 확인합니다. 명령/진단 파라미터(`cmd`, `ping`, `host` 등)에 셸 브레이크아웃 페이로드를 덧붙이고, 서버의 셸이 OAST 리스너에 콜백을 걸면 발견으로 올립니다. 원격 파일 포함(RFI)도 같은 방식입니다. 포함형 file, page, template, locale 파라미터에 언어 표식이 담긴 OAST 리소스를 넣고 콜백으로 확인합니다. XML 외부 엔티티(`xxe_oast`)도 콜백으로 확인합니다(아래 참고). **Log4Shell** 점검(`log4shell_oast`)은 난독화한 JNDI lookup(`${jndi:ldap://…}`)을 요청 헤더에 넣고, 서버가 OAST 호스트를 조회하면 확인합니다. **Java 역직렬화** 점검(`java_deserialization_oast`)은 Java 직렬화 스트림이 실린 파라미터나 쿠키를 같은 인코딩의 URLDNS 객체 그래프로 바꾸고, 서버가 이를 읽으며 OAST 호스트를 조회하면 확인합니다. GraphQL introspection과 배열 배칭(`graphql_batching`, 요청 하나에 여러 연산)도 액티브로 확인됩니다(`infoleak`에 기록). **GraphQL CSRF**(`graphql_csrf`)는 아무것도 바꾸지 않는 뮤테이션을 다른 사이트의 페이지가 보낼 수 있는 방식으로 보내, 서버가 실행하면 표시합니다. unsafe 옵트인에서는 **CSRF 토큰 검사**(`csrf_token_unchecked`)가 `POST`를 토큰 없이 다른 출처에서 다시 보내, 서버가 전과 똑같이 답하면 표시합니다. 토큰이 없는 `POST`(`csrf_unprotected`)와 링크로도 통하는 `POST`(`csrf_as_get`)를 확인하는 룰도 있습니다. 접근 제어 우회는 HTTP 메서드 트릭도 다룹니다. 기본은 메서드 대소문자 변형(`gET`), unsafe 옵트인에서 메서드 오버라이드 헤더(`X-HTTP-Method-Override`)와 대체 verb. **레이트리밋 우회**는 `429` 요청을 위조된 클라이언트 IP 헤더와 함께 재전송해, 깨끗한 control은 여전히 제한되는데 해당 요청은 처리되면 보고합니다. **안전하지 않은 HTTP 메서드**는 `OPTIONS`와 `TRACE`를 보내 Cross-Site Tracing(요청을 되비추는 TRACE)과 `Allow`에 광고된 위험 메서드를 표시합니다. **JWT 서명 확인**은 JWT로 인증한 요청을 서명을 훼손한 토큰과 `alg: none` 토큰으로 재전송해, 변조한 토큰이 원래 토큰처럼 처리되고 토큰을 뺀 같은 요청은 거부되면 보고합니다. **JWT 키 혼동**(`jwt_key_confusion`)은 서버의 공개 키를 HS256 비밀 값으로 쓰는 것처럼 누구나 알 수 있는 키로 토큰을 서명해, 그 토큰은 처리되고 무작위 키로 서명한 같은 토큰은 거부되면 보고합니다. **백엔드 요청 주입**(`backend_request_injection`)은 인코딩한 `&`, `#`, `?`, `/.`이 URL의 일부로 동작하는지 보고, 내부 서비스로 보내는 요청에 인코딩 없이 끼워 넣는 값을 찾습니다. **문맥별 반사**(`reflected_context`)는 이스케이프로 막히지 않는 XSS를 찾습니다. `javascript:` 링크, 스크립트 문자열에서 백슬래시 뒤의 따옴표, 따옴표 없는 속성, 이스케이프한 뒤에 디코드되는 값입니다. **신원 헤더**(`identity_header_bypass`), **옛 API 버전**(`api_version_bypass`), **서명을 바꾼 서명 URL**(`signed_url_unchecked`)은 한곳에서만 검사하는 접근 제어를 시험합니다. 응답에 실린 DNS 조회 실패로 **OAST 리스너 없이 SSRF**(`ssrf_error`)를 찾습니다. **NoSQL 연산자 인젝션**은 파라미터를 `name[$eq]=value`와 `name[$ne]=value`로 바꿔 보내, 앞쪽은 baseline과 같고 뒤쪽은 다르면 보고합니다 |

내장 룰 전체는 범주와 요청 비용과 함께 [Probe 룰 레퍼런스](/ko/reference/probe-rules/)에 id별로 나와 있습니다. `gori run probe rules enable`/`disable`이 받는 것이 이 id입니다.

일부 액티브 룰은 나머지와 다르게 동작하며, Rules 서브탭의 해당 행에 표시됩니다.

- **HTTP 요청 스머글링**(CL.TE / TE.CL / TE.TE, 0.CL-by-Expect, CL.0, H2.CL / H2.TE 다운그레이드 디싱크)은 기본값이 **비활성**입니다. POST 본문과 함께 불완전한 프레이밍 프로브(또는 완전한 `Expect: 100-continue` POST)를 보내고 프런트엔드/백엔드 디싱크를 응답 지연(hang)으로 표시하는데, 여기 있는 어떤 룰보다 대상에 부담이 큽니다. 행에는 `opt-in` 배지가 붙습니다. `gori run probe rules enable request_smuggling`으로 켜고, 차분 확인은 `--aggressive --unsafe` 단계로 읽으세요. 프로브가 모두 POST이므로, 활성화해도 unsafe 메서드(팝업의 옵트인, `--unsafe`, AGGRESSIVE) 없이는 프로브를 만들지 않습니다. 발견이 다른 사용자에게까지 미치는지는 [확인 검사](#request-smuggling)로 알아보세요.
- **시간 기반 블라인드 SQL 인젝션**(`sqli_time_based`)도 확인 단계마다 몇 초씩 기다리므로 기본값이 **비활성**입니다. Rules 서브탭이나 `gori run probe rules enable sqli_time_based`로 켜세요. 깨끗한 baseline 두 번에 이어 2초와 4초 지연을 주입하고(기본은 MySQL `SLEEP`, AGGRESSIVE에서는 `pg_sleep`과 `WAITFOR DELAY`도), 응답 시간이 요청한 지연에 비례해 늘어날 때만 보고하므로 그저 느린 엔드포인트에는 걸리지 않습니다. 통한 지연은 보고하기 전에 한 번 더 보내 확인합니다. 두 baseline부터 신호만큼 벌어지는 엔드포인트는 건너뜁니다.
- **시간 기반 블라인드 OS 커맨드 인젝션**(`cmd_injection_time_based`)도 같은 이유로 기본값이 **비활성**이며 같은 시간 판정을 씁니다. 따옴표 없는 인자, 큰따옴표 인자, 작은따옴표 인자 어디서든 한 번만 실행되는 셸 `sleep`을 파라미터 최대 두 개에 덧붙이고, 같은 2초·4초 지연으로 확인합니다.
- **대역 외 룰**(블라인드 SSRF, 블라인드 OS 커맨드 인젝션, XML 외부 엔티티, 원격 파일 포함, Log4Shell JNDI lookup)은 기본값이 **활성이지만 작동하지 않는** 상태입니다. 프로젝트에 등록된 OAST 리스너가 있어야 페이로드를 만들어 보냅니다. 그전까지는 행에 `needs OAST` 배지가 붙고 그 요청 비용이 추정치에서 빠집니다.

블라인드 SSRF는 쿼리, 폼 필드, JSON 문자열(최상위 다음에 중첩된 값) 중 URL 형태의 첫 번째 값만 요청 1개로 검사합니다. RFI도 첫 번째 경로·URL·파일명 형태 값 또는 관습적인 포함 파라미터 하나만 검사하며, OAST URL에 PHP/JSP/ASP 표식을 담습니다. POST 등 안전하지 않은 메서드는 허용이 필요합니다. `xxe_oast`도 unsafe 허용이 필요하며, XML 외부 파라미터 엔티티 참조를 담은 요청 1개를 보냅니다. OAST 콜백이 도착해야 탐지합니다. 원래 문서를 유지하며, 기존 DTD가 있거나 압축·청크 전송을 사용하는 요청, 잘린 본문, 64 KiB를 넘는 본문, 지원하지 않는 인코딩은 건너뜁니다. 페이로드 목록을 순회하거나 확인용 재요청을 보내지 않습니다.

**파라미터 경로 순회**(`lfi_param_traversal`)는 파일 파라미터를 제자리로 되돌아오는 경로(`docs/../docs/a.pdf`)로 바꿔 보내므로, 값 안에 실제로 있는 디렉터리가 필요합니다. `a.pdf`처럼 파일 이름만 있으면 그런 디렉터리가 없어, 경로를 그대로 여는 서버에서는 이 방법으로 확인할 수 없습니다. AGGRESSIVE는 `/etc/passwd`를 여러 방식으로도 요청하며, 읽히면 critical로 보고합니다.

액티브 스캔은 여러 호스트를 동시에 검사합니다. 기본은 네 개이며, 한 호스트에는 요청을 하나씩만 보냅니다. 포트가 달라도 같은 호스트로 보고, 호스트 오버라이드로 같은 주소를 가리키는 이름도 한 호스트로 셉니다. 개수는 **Settings › Network**의 **Probe hosts at once**에서 바꾸고, 스캔 한 번에만 적용하려면 `gori run probe --active --concurrency=N`이나 MCP `concurrency`를 씁니다. 1부터 16까지 됩니다. 같은 CDN이나 WAF 뒤에 있는 호스트로 가는 요청은 그 앞단에서 합쳐지므로, 앞단이 요청을 제한하기 시작하면 개수를 줄이세요. 요청 스머글링 체크는 남긴 흔적이 다른 호스트의 응답을 바꿀 수 있어 혼자 실행됩니다.

응답을 멈춘 호스트 하나가 나머지 검사를 막지는 않습니다. 체크 세 개가 연달아 응답을 받지 못하면 Probe는 캡처한 요청이 `GET`이나 `HEAD`일 때 그대로 보내 봅니다. 여기에도 응답이 없으면 그 엔드포인트를 그만두고, 그런 엔드포인트가 세 개 이어지면 그 호스트를 건너뜁니다. 액티브 모드는 1분 뒤에 다시 시도하고, 계속 응답이 없으면 간격을 최대 10분까지 늘립니다. `gori run probe --active`와 MCP `probe_scan`은 스캔 끝에 한 번 다시 확인합니다.

페이로드가 담긴 요청을 거부하지 않고 버리는 필터도 있습니다. 이때 호스트는 다른 요청에는 모두 응답합니다. 이렇게 버려진 요청이 세 개가 되면, Probe는 그 호스트에서 가장 오래 걸린 응답 시간의 네 배까지만 기다립니다(최소 3초). 응답 시간을 읽는 체크는 제한 시간을 그대로 씁니다.

아무것도 찾지 못한 스캔은 검사하지 않은 것도 알려 줍니다. `gori run probe --active`는 STDERR에 출력하고, MCP `probe_scan`은 `coverage`로 돌려주며, TUI에서는 수동 스캔이 끝날 때 상태 줄(팝업의 **notify**가 `off`가 아니면)과 Activity에 나옵니다. 기본으로 꺼져 있거나 직접 끈 체크, 안전하지 않은 메서드 허용이 필요한 체크, 요청의 일부만 다룬 체크(앞쪽 파라미터 몇 개만, 숫자를 문자열로만 시험), 프로젝트 스코프 밖의 엔드포인트, 판정할 응답을 받지 못한 프로브, 호스트가 응답을 멈춰 건너뛴 엔드포인트가 나옵니다. 응답을 받은 프로브가 하나도 없으면 `gori run probe --active`는 `1`로 종료하고 `probe_scan`은 `active_tested: false`를 돌려줍니다.

액티브 체크로 저장된 결과는 **증거**를 함께 보관합니다. 결과를 일으킨 요청과 그 응답이 History에 `src:probe`로 남습니다. 상세 화면과 `o`, Repeater로 보내기는 이 증거를 엽니다. Issue로 승격하면 증거가 이슈의 플로우가 되고 캡처된 플로우는 그 옆에 링크됩니다. 다시 스캔해도 사본이 늘지 않으며, Probe는 증거 플로우를 스캔하지 않습니다.

**2차 반사**(`second_order_reflection`)는 액티브 체크가 보낸 마커를 추적합니다. gori는 `reflected_param`, `ssti`, `crlf_injection`, `cmd_injection`, `insecure_http_methods`가 요청에 넣은 카나리를, 파라미터와 그 요청의 바탕이 된 플로우와 함께 기록합니다. 나중에 캡처된 응답에 그 카나리가 들어 있는데 해당 요청에는 실려 있지 않았다면, 애플리케이션이 값을 저장했다가 다른 요청에서 렌더링한 것입니다. 이때 Probe는 렌더링한 플로우에 `active` 범주의 발견을 올립니다. 마커와 함께 보낸 `"'<>`를 HTML 페이지가 이스케이프 없이 출력하면 Medium, 아니면 Low입니다. 증거에는 파라미터, 체크 이름, 마커를 심은 플로우가 적히고, 발견을 이슈로 승격하면 두 플로우가 모두 이슈에 연결됩니다. 이 룰은 패시브라 아무것도 보내지 않습니다. 응답 헤드와 디코딩한 본문의 앞 64 KiB(HTML과 JavaScript는 256 KiB)를 읽습니다. 프로젝트는 최근 마커 20,000개를 30일 동안 보관합니다. 마커를 심은 프로브가 아직 진행 중일 때 그 마커를 렌더링한 페이지는 다시 캡처될 때까지 보고되지 않습니다.

**커스텀 룰**은 `custom` 카테고리 아래에 직접 만든 검사를 더합니다. 캡처된 모든 플로우의 한 영역(요청 또는 응답의 전체, 헤더, 본문)에 문자열, 정규식, 명령 중 하나를 적용해 걸리면 발견을 올립니다. Rules 서브탭에서 `a`로 추가, `e`나 `↵`로 편집, `d`로 삭제, `t`로 어떤 룰이든 켜고 끄며, `/`로 목록을 거릅니다. 헤드리스로는 `gori run probe rules add`, `delete`, `enable`, `disable`입니다.

심각도는 `info`, `low`, `medium`, `high`, `critical` 순입니다. 헤드리스 `gori run probe`는 기본적으로 패시브 체크를 실행합니다. `--active`를 주면 액티브 체크도 함께 수행합니다.

탐지 결과는 체크와 호스트로 묶이므로 한 행이 수십 건의 히트를 대표할 수 있습니다. 여러 호스트에서 나온 체크는 한 번 더 접혀 호스트 수(`10 hosts`)를 단 한 행이 되고, `Enter`나 `→`로 호스트마다 들여 쓴 행으로 펼치며 `←`로 다시 접습니다. 그 행에서 `c`는 행에 보이는 호스트를 무시 처리하고(모두 무시된 상태면 다시 엽니다), 탐지 하나가 필요한 동작은 먼저 펼쳐서 호스트를 고르라고 알려 줍니다. **Display…** → **Group by**(`Space` `Z` `C`)로 묶는 기준을 **check**, **site**, 끄기 순으로 바꾸며, 끄면 한 건씩 나열됩니다. site로 묶으면 호스트마다 심각도별 개수(`H:1 M:4  5 findings`)를 단 한 행이 되고, 가장 심각한 사이트부터 나오며 펼치면 그 사이트의 탐지가 보입니다. 그 행에서 `c`는 보이는 탐지를 무시 처리하고, 상세 화면은 한 사이트의 탐지를 모두 지난 뒤 다음 사이트로 넘어갑니다. 사이트는 호스트 이름 그대로라서 `api.example.com`과 `www.example.com`은 따로 묶입니다. 호스트 행을 열면 **AFFECTED URLS** 목록에서 근거를 볼 수 있습니다. `↑`/`↓`로 목록을 이동하고 `Enter`를 누르면 해당 URL이 캡처된 플로우가 History와 같은 상세 화면으로 열립니다. `s`는 출처(그 탐지의 샘플 플로우가 있는 History)로 가고, `r`은 Repeater로 보내며, `y`는 선택한 URL(선택이 없으면 전체)을 복사합니다.

분석은 헤드리스로도 실행할 수 있습니다. 기본으로는 이미 캡처된 것(History + Repeater 응답)만 읽고 아무것도 보내지 않으며, `--active`를 주면 프로브 요청을 보냅니다.

```bash
gori run probe                       # passive issues
gori run probe --active              # include active checks (sends probe requests)
gori run probe --active --unsafe     # also re-send unsafe methods (may mutate server data)
gori run probe --active --aggressive # wider caps + unsafe methods (authorized targets only)
gori run probe --severity high       # high and critical (a floor)
gori run probe --category cors       # a single category
gori run probe -q 'host:example.com' # filter History with QL (Repeater still scanned)
gori run probe --persist             # also write the findings into the triage list
```

### 요청 스머글링: 누가 피해를 입는가 {#request-smuggling}

스머글링 발견은 두 서버가 요청이 끝나는 위치를 다르게 읽는다는 뜻입니다. 다른 사람이 피해를 입는지는 두 서버가 모든 클라이언트의 요청을 한 연결로 주고받는지에 달려 있습니다. **Confirm smuggling…**이 이것을 확인합니다. Probe 탭에서 발견을 선택하고 스페이스 메뉴에서 고르거나, `gori run probe confirm <id>`(MCP `probe_confirm`)를 실행하세요.

정상 요청 안에 없는 페이지를 요청하는 요청을 숨겨 보내고, 그 페이지의 `404`를 뒤에 온 어느 요청이 받는지 봅니다. 공격 전과 맞은 뒤에 숨긴 요청 없이 같은 요청을 보내 비교하므로, 응답이 저절로 바뀌는 사이트를 결함으로 보지 않습니다. 응답에 숨긴 페이지의 이름이 나오면 바로 확정합니다.

| 판정 | 뜻 | 발견의 심각도 |
| --- | --- | --- |
| `CONFIRMED` | 다른 연결의 요청이 그 응답을 받았습니다. 다른 사용자가 피해를 입을 수 있습니다 | Critical |
| `YOUR CONNECTION ONLY` | 보낸 사람의 연결에만 영향이 있습니다 | Medium |
| `PIPELINING` | 서버가 그 바이트를 내가 보낸 두 번째 요청으로 읽었습니다. 결함이 아닙니다 | Info |
| `NOT REPRODUCED` | 잘못된 응답을 받은 요청이 없습니다. 안전하다는 증거는 아닙니다 | 그대로 |
| `INCONCLUSIVE` | 사이트의 응답이 일정하지 않아 비교할 수 없거나, gori가 전송을 거부했습니다(요청 예산, 샌드박스, 제외 규칙). 이유가 결과에 나옵니다 | 그대로 |

결함이 실제로 있으면 방문자가 검사용 `404`를 대신 받을 수 있으므로, 보내기 전에 매번 묻습니다. 요청은 최대 48개이고 두 번째로 맞으면 멈춥니다. 카드에 비교 결과가 나옵니다. `Enter`는 판정을 발견에 저장하면서 공격 요청과 잘못 전달된 응답을 증거로 남기고, `r`은 두 요청을 Repeater에서 엽니다. CLI와 MCP는 `--no-save`나 `save:false`를 주지 않으면 판정을 저장합니다. 저장한 판정은 같은 오리진을 다시 스캔해도 바뀌지 않습니다.

CL.TE, TE.CL, TE.TE, CL.0, H2.CL, H2.TE를 확인합니다. `Expect` 프로브가 찾은 0.CL 발견은 확인할 수 없습니다. CLI와 MCP는 `--path`와 `path`로 `/`가 아닌 경로를 검사할 수 있습니다. 특정 경로만 취약한 서버로 갈 때 쓰세요.

### 웹 캐시 디셉션 {#web-cache-deception}

`gori run cache-deception <flow-id>…`(MCP `cache_deception_check`)는 비공개 응답이 캐시를 통해 다른 사람에게 제공될 수 있는지 확인합니다. 플로우마다 캡처된 로그인 신원 그대로 요청을 재생해 캐시를 채우고, `Cookie`와 `Authorization`을 뺀 채 같은 URL을 다시 요청하고, 그 익명 응답이 내용도 같고 캐시 히트였을 때만 캐시 버스팅 쿼리를 붙인 익명 대조 요청을 보냅니다. 익명 요청이 캐시 히트로 인증된 내용을 받았고 대조 요청은 거부(401/403)되거나 리다이렉트됐다면 `cached`입니다. 디셉션 가능성이 높으니 본문이 비공개였는지 확인하세요. 캐시 히트 없이 내용만 같았거나 대조 요청도 캐시 히트 없이 같았다면 `served`(공개 내용으로 보임)입니다. 응답이 비슷하기만 하거나, 대조 요청도 캐시 히트였거나(버스터가 무시됐을 수 있음), 대조 요청이 그 밖의 방식으로 실패했다면(버스터 때문에 생긴 404나 5xx) `review`입니다. 익명 요청이 인증된 응답을 받지 못했다면 `protected`입니다. `blocked`와 `errored`는 아무것도 측정하지 못했다는 뜻입니다. `--unsafe-methods`를 주지 않으면 `GET`/`HEAD`/`OPTIONS`만 확인합니다. 확인해 볼 만한 경로는 Fuzzer의 `cache-delimiters` 프리셋으로 경로를 스윕해 찾고, History는 [`cache:` QL 필드](/ko/reference/query-language/#fields)로 거르세요.

TUI에서는 History에서 플로우를 선택하고 `Ctrl-P`를 눌러 **Check cache for a session leak**을 실행합니다. 검사는 백그라운드에서 돌고, 판정은 알림으로 옵니다. 알림을 열면 요청별 결과가 나옵니다. `cached` 판정은 Probe 결함으로도 기록되므로 이슈로 승격할 수 있습니다. TUI는 안전한 메서드만 확인합니다. `--unsafe-methods`는 CLI를 쓰세요.

### 웹 캐시 포이즈닝 {#web-cache-poisoning}

`gori run cache-poisoning <flow-id>… --header NAME --param NAME`(MCP `cache_poisoning_check`)은 캐시 키에 들어가지 않는 입력이 응답을 바꾸고, 캐시가 그 응답을 다른 사람에게 내주는지 확인합니다. 후보는 보통 [Param Miner](#param-miner)에서 찾은 것을 지정합니다. 값의 기본은 `{canary}`이고, `NAME:VALUE`나 `NAME=VALUE`로 직접 쓴 값에는 `{canary}`가 들어 있어야 합니다. 입력마다 새 캐시 버스팅 쿼리를 붙여 고유한 canary와 함께 플로우를 보내고, 같은 버스터로 입력 없이 다시 요청한 뒤, 새 버스터로 입력 없이 한 번 더 요청합니다. 두 번째 응답에 canary가 있고 세 번째에는 없으면 `poisoned`입니다. 첫 응답에만 있으면 `reflected`(입력이 키에 들어가거나 캐시되지 않음), 어느 응답에도 없으면 `clean`, 세 번째 응답에도 있으면 `review`입니다. 먼저 입력 없이 새 버스터로 사전 요청을 두 번 보냅니다. 둘 중 하나라도 캐시 히트라면 버스터가 캐시 키에 들어가지 않는 것이므로 아무것도 주입하지 않고 모든 입력을 `review`로 보고합니다. 이후의 새 버스터에서 캐시 히트가 나와도 같은 방식으로 남은 입력을 보내지 않습니다. 어떤 응답에도 캐시 신호가 없으면 버스터가 무시될 가능성을 배제할 수 없으므로 `buster_keyed`는 알 수 없음으로 보고합니다. 모든 전송에서 요청의 `Cache-Control`과 `Pragma`를 뺍니다. 캡처에 `Cookie`나 `Authorization`이 있으면 오염된 버스터를 그 헤더 없이 다시 요청하고, 캡처한 세션만 받는 항목은 `review`로 보고합니다. `--unsafe-methods`를 주지 않으면 `GET`/`HEAD`/`OPTIONS`만 확인합니다.

TUI에서는 History 플로우에서 시작한 Miner 세션에서 헤더나 쿼리 결과를 선택하고 `Ctrl-P`를 눌러 **Check cache poisoning**을 실행합니다. 결과의 이름이 입력이 되고, 검사는 마이닝한 플로우를 대상으로 백그라운드에서 돕니다. 판정은 알림으로 오고, `poisoned` 판정은 Probe 결함으로도 기록되어 이슈로 승격할 수 있습니다. TUI는 안전한 메서드만 확인합니다. `--unsafe-methods`는 CLI를 쓰세요.

## DOM: 페이지가 입력을 다루는 방식 {#dom}

응답만 봐서는 보이지 않는 버그가 있습니다. 페이지가 브라우저 안에서 URL이나 메시지를 읽어 자기 HTML에 써 넣는 경우입니다. **DOM** 탭은 브라우징하는 동안 이런 쓰기를 기록합니다. 페이지가 등록한 `message` 리스너와, 각 리스너가 보낸 쪽을 어떻게 확인하는지도 보여 줍니다.

1. **Project → Scope**에 앱의 include 규칙을 추가합니다. scope 안의 페이지만 바꿉니다.
2. `0`을 누르고 `dom`을 입력해 탭을 엽니다. `m`을 누르면 훅이 켜지고, 켜져 있는 동안 상단 바에 `dom:hooks`가 보입니다.
3. gori를 거쳐 앱을 브라우징합니다. 이미 열려 있던 페이지는 새로고침하세요.

훅은 프로젝트를 열 때마다 꺼진 상태로 시작합니다. 헤드리스 캡처에서는 `gori run capture --dom-hooks`로 켭니다.

**Events**는 싱크, 페이지, 값이 온 곳, 스크립트 위치가 같은 쓰기를 한 행으로 묶습니다. `SEEN`은 실행된 횟수입니다.

| 열 | 뜻 |
|----|----|
| **SINK** | `innerHTML`, `outerHTML`, `insertAdjacentHTML`, `setHTMLUnsafe`, `createContextualFragment`, `document.write`, `document.writeln`, `iframe.srcdoc`, `script.src`, `script.text`, 또는 문자열을 받은 `setTimeout` / `setInterval` |
| **FROM** | 값이 온 곳: `query:name`, `hash:name`, `message`, `window.name`, `referrer` |
| **VALUE** · **AT** · **PAGE** | 쓴 값, 스크립트 위치, 페이지 |

목록에는 페이지가 받은 데이터에서 값이 발견된 쓰기만 나옵니다. `u`를 누르면 나머지도 나옵니다.

**Listeners**는 핸들러마다 한 행입니다. `ORIGIN CHECK`는 핸들러 소스에서 읽은 것으로 `none seen`, `origin !==`, `origin.indexOf()` 등이 있습니다. 이벤트를 다른 함수로 넘기는 핸들러는 그 함수가 확인하더라도 `none seen`으로 나오므로, 보고하기 전에 코드를 읽어 보세요.

두 목록 모두 `p`는 페이지의 플로우를, `s`는 스크립트의 플로우를 열고, `⇧F`는 이슈로 등록합니다. 행은 값이 싱크에 닿았다는 뜻일 뿐, 그 값이 실행된다는 뜻은 아닙니다. 페이지가 거짓 행을 보낼 수도 있으니 브라우저에서 확인하세요.

```bash
gori run capture --dom-hooks --project acme   # record while the capture runs
gori run dom --project acme                   # writes whose value came from outside
gori run dom listeners --project acme --format json
gori run dom show 12 --project acme           # the value, the call stack and the flows
```

MCP는 같은 행을 `list_dom_events`로 읽습니다. 훅을 켜는 MCP 도구는 없습니다.

훅이 켜져 있는 동안에는 싱글 페이지 앱에서 서버에 아무것도 요청하지 않은 화면도 Sitemap에 [`route` 행](/ko/guide/proxy/#page-routes)으로 나옵니다.

### 훅이 바꾸는 것 {#dom-hooks}

훅은 브라우저가 받는 페이지를 바꿉니다. 캐시나 Content-Security-Policy 자체를 테스트할 때는 끄세요.

- HTML 페이지에 인라인 스크립트 하나를 넣고, 페이지의 Content-Security-Policy에서 그 스크립트와 보고를 허용합니다.
- 페이지를 압축 없이, `If-None-Match`와 `If-Modified-Since` 없이 요청하고, 브라우저에는 캐시하지 말라고 알립니다.
- 스크립트는 페이지 안에서 일어나는 이동을 듣습니다. history 함수를 바꿔치기하지 않으며, 경로와 해시 라우트만 보고하고 쿼리는 보고하지 않습니다. Chrome 102, Firefox 147, Safari 26.2보다 오래된 브라우저는 `pushState`를 알려 주지 않아 그 화면은 놓칩니다.
- 스크립트는 같은 오리진의 `/__gori_dom/` 아래 경로로 보고합니다. gori가 직접 응답하며, 서버로 보내거나 History에 남기지 않습니다.
- History에는 서버가 보낸 응답이 그대로 남습니다. 브라우저가 훅이 들어간 페이지를 받았는지, 아니라면 이유가 무엇인지 플로우의 노트에 나옵니다.

훅이 들어가지 않는 경우: XHTML과 UTF-16 페이지, 그래도 서버가 압축해서 보낸 페이지, 16 MiB가 넘는 응답, 길이를 밝히지 않고 5초 안에 끝나지 않은 응답, 브라우저 캐시나 서비스 워커에서 온 페이지, `srcdoc` 프레임. HTTP/2에서는 Intercept에서 붙잡은 응답에도 들어가지 않습니다. 어느 버전이든 Intercept에서 직접 고친 페이지는 쓴 그대로 보냅니다. `eval`과 `location` 대입은 기록하지 않습니다.

## Param Miner {#param-miner}

**Miner**는 서버가 받아들이지만 드러내지 않는 파라미터를 발견합니다. 플로우를 지정하면 쿼리 문자열, 폼 본문, multipart/form-data, JSON(중첩 객체와 배열 루트 포함), 헤더, 쿠키 등 여러 위치에서 후보 이름을 프로브하고, 후보를 버킷으로 묶어 시험하고 응답을 바꾸는 이름을 보고합니다. multipart도 대상이지만, 캡처된 파일 파트가 요청마다 다시 전송되므로 기본은 꺼져 있습니다. `--locations multipart` 또는 해당 체크박스로 켜세요. `--wordlist`(MCP `wordlist`)는 파일이거나 [wordlist 카탈로그](/ko/guide/repeater-and-fuzzer/#wordlist-catalog)에 있는 목록의 이름입니다. 이미 아는 이름은 먼저 시험합니다. `--name`(반복 가능, MCP `mine_start`의 `names`)은 워드리스트보다 앞서 그 이름을 시험하고, Target → Params 서브탭의 `m`(**Mine parameters**)은 같은 오리진의 다른 엔드포인트에서 본 이름부터 시험하며 선택한 엔드포인트를 마이닝합니다.

애플리케이션만의 이름은 어떤 목록에도 없으므로, Miner는 마이닝할 페이지에서도 이름을 읽습니다. 페이지가 빠졌다고 알려 주는 파라미터(`Missing required parameter: reportKind`), 폼 필드(숨은 필드와 주석 처리된 필드 포함), 링크의 쿼리, 인라인 스크립트나 JSON의 키가 대상입니다. 직접 준 이름 바로 다음에 최대 200개까지 시험하고, 몇 개를 더했는지 실행 중에 알려 줍니다. `delete`, `remove`, `logout`, `cancel`처럼 무언가를 없앤다는 이름은 페이지에서 가져오지 않습니다. 필요하면 `--name`으로 직접 시험하세요. 페이지가 불러오는 스크립트 파일은 따로 받아 오지 않습니다.

요청이 `user[name]=bob`이나 `Input.Email=x`처럼 필드를 다른 필드 안에 담고 있으면 모든 이름을 그 안에서도 시험하고, 결과에는 `user[role]`처럼 전체 이름을 보여 줍니다. 쿼리 문자열과 폼 본문에서 필드가 가장 많은 두 곳까지 시험하며, 한 곳마다 바깥에서 이름을 시험할 때와 비슷한 수의 요청이 더 듭니다. 모르는 이름을 거절하면서 어떤 이름인지 적어 주지 않는 곳이라면 이름마다 요청이 하나씩 들며(아래 참고), 그곳을 시험하기 시작할 때 이를 알립니다. JSON에서는 원래 모든 객체 안에 이름을 넣습니다. 캐시된 사본을 확인하는 `GET`(`If-None-Match`, `If-Modified-Since`)은 그 헤더를 빼고 마이닝합니다. 본문 없는 `304`는 어떤 차이도 보여 주지 않기 때문이며, 실행 중에 이를 알립니다.

이름의 대소문자를 가리지 않는 대상은 `id`를 요청에 이미 있는 `Id`로 받아들입니다. gori는 또 다른 표기(`ID`)도 똑같이 동작하는 것을 보고 이를 알아차려 보고하지 않습니다.

```bash
gori run mine <flow-id> \
  --locations query,headers \
  --wordlist params.txt \
  --bucket 50
```

결과마다 근거가 붙습니다. `reflection`은 보낸 값이 모르는 이름을 보냈을 때보다 더 많이 돌아온 경우이며, 페이지가 대소문자를 바꿔 돌려줘도 찾습니다. `status`, `length`, `words`, `lines`는 흔히 쓰는 수치입니다. `response_headers`는 헤더나 쿠키가 나타나거나 사라지거나 값이 바뀐 경우입니다. `content`는 긴 페이지 속의 `Invalid sort key`처럼 크기는 같은데 내용이 달라졌거나, 목록의 순서가 바뀌었거나, 무시한 이름의 목록에 한 이름만 빠져 있는 경우입니다. gori는 크기, 헤더, 내용의 차이를 믿기 전에 지어낸 이름을 보내 보고, 그 응답에서 페이지가 스스로 바꾸는 부분을 배웁니다. 나왔다 사라졌다 하는 오류 상태는 다시 물어본 뒤에 셉니다.

이름은 먼저 무작위 값과 함께 나가는데, `debug=1` 같은 스위치는 이런 값을 무시합니다. 그래서 찾지 못한 이름을 `1`과 함께, 그다음 `true`와 함께 다시 보내고, 이렇게 찾은 결과에는 그때 보낸 값을 함께 보여 줍니다(`debug=1`). 마지막으로, 어떤 값을 받을지 이름에서 짐작되는 것은 그 값과 함께 보냅니다. `format=json`, `role=admin`, `lang=fr`, `page=2`, `cache=false` 같은 식이며, 내장 이름의 4분의 1쯤이 해당합니다. `tab`처럼 페이지가 무엇을 보여 줄지 정하는 이름에는 페이지의 링크에 있는 값(`?tab=reviews`)을 보냅니다. 여러 개면 가장 드물게 나오는 값을 고르는데, 자주 나오는 값은 대개 지금 보이는 화면을 가리키기 때문입니다. `sort`에는 페이지의 JSON 목록이 정렬되어 있지 않은 필드를 보냅니다. 언어처럼 받은 값을 기억하는 사이트라면 그 세션에 값이 남을 수 있습니다. JSON 본문에서 숫자와 불리언은 그대로 나갑니다. 모두 합치면 숨은 파라미터가 없는 실행에서 요청이 두 배 반쯤 됩니다. 쓰기 요청(`POST`, `PUT`, `PATCH`, `DELETE`)에서는 받아들인 필드가 실제로 켜질 수 있으므로, 직접 켜지 않으면 다시 보내지 않습니다. 마이닝 팝업의 **values** 행에서 고릅니다. `random`은 추가로 보내지 않고, `+1, true`는 이름에서 짐작한 값(`+likely`)만 빼고, `+0, false`는 무언가를 끄는 스위치까지 찾습니다. `--values`(MCP `values`)에는 `--values beta,superuser`처럼 어떤 값이든 줄 수 있고, `none`으로 끕니다. 여기서 `@likely`는 이름마다 짐작되는 값을 뜻하므로, 기본값은 `1,true,@likely`입니다. 모르는 이름을 거절하면서 어떤 이름인지 모두 적어 주지 않는 대상에서는 이름마다 요청이 하나씩 듭니다(아래 참고). 그런 곳에서는 값을 직접 골랐을 때만 다시 보내고, 보내지 않았으면 실행 중에 알립니다. 팝업의 행에 `(auto)`가 붙어 있으면 아직 고르지 않은 것이므로, 다른 값으로 옮겼다가 되돌리면 됩니다.

엄격한 스키마를 쓰는 API가 `400`을 돌려주는 것처럼, 모르는 이름이면 무조건 거절하는 엔드포인트도 있습니다. 그런 곳에서는 거절당하지 않는 이름을 찾으며, 실행을 시작할 때 이를 알립니다. 거절 응답이 모르는 이름을 모두 적어 주면 버킷을 그대로 씁니다. 하나만 적거나 적지 않으면 이름을 하나씩 물어보므로 이름마다 요청이 한 번쯤 듭니다(내장 목록이면 1,000번 이상). `--max-requests`로 제한할 수 있습니다.

실행 중에 대상이 달라지면(세션 만료, WAF 차단 시작, 서버의 오류 응답이나 무응답) 그 응답은 이름에 대해 아무것도 말해 주지 않습니다. gori는 손대지 않은 요청의 응답도 달라진 것을 보고 이를 알아차립니다. 그러면 기다렸다가 영향을 받은 이름을 다시 시험합니다. 대상이 돌아오지 않으면 실행을 멈추고 이유를 알리며, 나머지 이름은 시험하지 않은 것으로 남깁니다. 같은 상태 코드로 다른 페이지가 오기 시작하면 기준선을 다시 잡습니다. `logout`처럼 보낼 때마다 대상의 상태를 바꾸는 이름은 제외하고, 실행 결과에 그 이름을 알립니다.

마이닝 속도는 지연 시간이 좌우합니다. 버킷을 보내고 기다리고, 이분 탐색하고 또 기다리므로 비용의 대부분이 왕복 횟수입니다. 이를 줄이는 장치가 두 가지입니다. 프로브 사이에 연결을 재사용합니다(프로브마다가 아니라 워커마다 TCP, https라면 TLS 핸드셰이크를 한 번씩만 치릅니다). 대상이 연결 단위로 동작한다면 **reuse connections** 체크박스나 `--no-keep-alive`, `keep_alive: false`로 끕니다. 모든 location을 하나의 워커 풀에서 함께 처리하므로 location이 세 개여도 비용이 세 배가 되지 않고, 이분 탐색의 끝자락이 혼자 돌지도 않습니다.

요청마다 CSRF 토큰이나 nonce를 회전시키는 대상은 낡은 값을 들고 온 프로브를 모두 거부하고, 기준선이 가장 먼저 거부되므로 마이닝 결과는 아무것도 없거나 전부가 됩니다. 실행에 [요청 시점 매크로](/ko/guide/repeater-and-fuzzer/#rotating-tokens-with-a-macro)(`--macro`, MCP `macro_steps`, 또는 마이닝 팝업의 **macro step** 행)를 주세요. 매크로는 요청마다 먼저 실행되어 세션 바인딩에 새 값을 남기는 저장된 Repeater 세션입니다.

`POST`, `PUT`, `PATCH`, `DELETE`를 마이닝하면 프로브마다 대상에 쓰기가 일어나며, gori는 실행을 시작할 때 이를 알립니다. 실행이 끝나면 같은 URL에 `GET`을 보내 자신이 보낸 값을 찾습니다. 값이 있으면 지어낸 필드를 한 번 쓰고 다시 읽어, 무엇이든 저장하는 엔드포인트인지 가려냅니다. mass assignment처럼 응답에 드러나지 않고 저장된 필드는 `stored` 근거로 보고하고, 아직 gori의 값이 남은 필드 이름을 알려 주어 되돌릴 수 있게 합니다. 쓸 때마다 객체 전체를 바꾸는 엔드포인트에는 마지막 프로브의 필드만 남으므로 앞선 필드는 놓칠 수 있습니다.

> Miner 탭은 기본적으로 탭 바에 없습니다. `0`으로 열거나, `settings:tabs`에서 슬롯을 주세요.

## Discover: 스파이더 & 브루트포스 {#discover-spider-brute-force}

Miner가 숨은 입력값을 찾는다면, **Discover**는 숨은 엔드포인트를 찾습니다. 직접 눌러 보지 않은 링크까지 따라가며 사이트를 스파이더링하고, 링크되지 않은 디렉터리와 경로(`/admin`, `.git/config`, `/api/v2`)를 브루트포스합니다. **Target** 탭 아래 Sitemap 옆의 서브탭이며, 찾아낸 엔드포인트는 모두 그 Sitemap에 들어갑니다.

지금 있는 자리에서 실행을 시작하세요. **Sitemap** 노드나 **History** 플로우에서 `Space` `>` `D`(**Send flow to…** → Sitemap에서는 **Discover here**, History에서는 **Discover from flow**)를 누르면 됩니다. 작은 팝업에서 탐색 방식(spider, bruteforce, 또는 기본값인 둘 다), 최대 깊이, 크롤 스코프, 동시성을 선택합니다. 아직 캡처하지 않은 대상이라면 Discover 서브탭에서 `n`을 누르고 URL을 입력하세요. 실행은 백그라운드에서 진행됩니다. 하단 바에서 상태를 확인하고, Discover 서브탭에서 일시중지하거나 멈추며(`^X` 중지, `p` 일시중지), 완료 알림에서 결과로 바로 이동할 수 있습니다.

각 발견 항목은 Discover가 보낸 요청과 서버가 돌려준 응답까지 함께 저장되므로, FINDINGS 표에서 `Enter`(또는 `o`)를 누르면 History와 같은 상세 화면에서 그 교환이 열립니다. 헤더, 본문, JSON 정렬 보기가 같고, 거기서 `^R`로 Repeater에 보낼 수 있습니다. 헤드리스 실행과 MCP 실행도 같은 바이트를 저장하므로 `gori run show`나 `get_flow`로도 열립니다.

Discover는 실제 사이트에서 오탐과 미탐이 적게 나오도록 조정되어 있습니다.

- **대상이 스스로 밝힌 정보를 읽습니다.** spider를 켠 실행마다 origin의 알려진 문서를 가져옵니다. `robots.txt`, `sitemap.xml`, `sitemap_index.xml`에 더해 `.well-known/` 레지스트리(`openid-configuration`, `oauth-authorization-server`, `oauth-protected-resource`, `security.txt`, `apple-app-site-association`, `assetlinks.json`, `host-meta`, `change-password`), API 명세 문서(`openapi.json`, `swagger/v1/swagger.json`, `v3/api-docs`, `v2/api-docs`)까지 읽고, 거기에 선언된 엔드포인트를 크롤합니다. OIDC 디스커버리 문서 하나만으로도 authorize, token, userinfo, JWKS, revocation, registration 엔드포인트가 나옵니다. OpenAPI 문서 하나면 인증 뒤에 있는 것까지 포함해 서비스가 노출하는 라우트가 전부 나옵니다. 모두 고정 경로를 추측한 요청이므로, 워드리스트 히트와 똑같이 soft-404 기준선을 통과해야 인정됩니다.
- **JavaScript를 읽습니다.** 스파이더는 `<script src>`도 다른 링크처럼 따라가고, 받아온 번들을 파싱합니다. 따옴표로 감싼 루트 상대 경로와 절대 URL이 크롤 대상이 됩니다. SPA에서는 API 라우트에 JS로만 닿을 수 있으므로 링크 크롤과 브루트포스만으로는 놓칩니다. 같은 패스가 인라인 `<script>` 블록, JSON 응답, 소스맵에도 적용됩니다.
- **브루트포서가 찾아낸 것도 읽습니다.** 워드리스트 히트의 바디에서도 엔드포인트를 뽑아냅니다. `swagger.json`이나 자동 인덱스 페이지를 찾으면 거기서 크롤이 시작됩니다. 읽는 것은 히트뿐이라, 스윕이 보내는 soft-404는 비용이 들지 않습니다.
- **응답 헤더도 읽습니다.** `Link`(페이지네이션 API가 다음 페이지를 알리는 자리), `Content-Location`, `Refresh`, `Set-Cookie`의 범위를 정하는 `Path`(애플리케이션이 마운트된 하위 트리)를 읽습니다.
- **`405`도 엔드포인트로 셉니다.** 폼 액션, `POST`만 받는 JSON API, WebDAV 컬렉션은 `GET`에 `405`를 돌려주고, `4xx`를 "없음"으로 읽는 크롤러는 이를 버립니다. Discover는 남겨 둡니다.
- **Soft-404 캘리브레이션.** 디렉터리를 브루트포스하기 전에, 존재하지 않는 경로 몇 개를 보내 그 서버가 "없음"에 어떻게 응답하는지 학습합니다. 진짜 `404`에 커스텀 에러 페이지를 주는 서버, 모든 경로에 `200`을 주는 서버, 요청한 경로를 에러 페이지에 그대로 되비추는 서버, 모든 미지의 경로를 `/login`으로 리다이렉트하는 서버를 모두 다루므로, 워드리스트 히트는 그 기준선과 달라질 때만 인정됩니다. 어느 유형이었는지는 실행 결과에 나옵니다(`wildcard-200 (echoes path)` 등).
- **대상의 응답이 달라지면 기준선을 다시 잽니다.** 기준선은 디렉터리당 한 번만 측정하는데, 스윕 도중에 rate limiter가 걸리거나 WAF 차단 페이지가 나오거나 서버가 `5xx`로 주저앉으면 남은 프로브가 전부 "발견"처럼 보입니다. Discover는 기준선을 통과하면서 *서로 똑같기까지 한* 응답이 연달아 나오는지 지켜보다가, 그 결과를 보류하고 해당 디렉터리를 다시 측정합니다. 버린 개수는 실행 요약에 `drift`로 보고하므로, 측정되지 못한 디렉터리가 빈 디렉터리로 보이지 않습니다.
- **폭주하지 않는 크롤.** 독립된 가드 두 개가 크롤 폭주를 막습니다. URL 형태 접기가 `/user/1`, `/user/2`, `/user/3`…을 하나의 템플릿으로 모으고, 콘텐츠 지문이 거의 동일한 목록 페이지를 하나의 클러스터로 모읍니다. 나머지는 깊이 제한, 페이지 제한, 하드 요청 예산으로 제한합니다.
- **기본은 Scope 연동.** 실행은 Scope include 규칙을 설정하지 않은 한 시드 origin에 머물고, 설정했다면 그 규칙을 따릅니다. Scope exclude와 sandbox는 항상 적용됩니다. 호스트가 아닌 경로에서 실행하면 그 하위로 범위를 좁힙니다.
- **그림은 내려받지 않습니다.** 페이지 하나에 이미지·폰트·트랙·아카이브가 수십 개씩 걸려 있는데, 어떤 추출기도 읽을 수 없는 바이트인데도 하나마다 요청 한 번과 바디 전체 다운로드가 듭니다. Discover는 그 *디렉터리*만 기록하고(`/uploads/photo.jpg`가 링크됐으니 `/uploads/`는 그대로 스윕합니다) 다운로드는 건너뛰며, 건너뛴 개수를 헤드리스 실행 요약에 `assets`로(MCP에서는 `assets_skipped`로) 보고합니다. `--assets`, `crawl_assets: true`, **fetch images/fonts/media** 체크박스로 다시 켭니다.
- **연결 재사용.** 브루트포스는 디렉터리마다 워드리스트 항목 수만큼 요청을 보냅니다. Discover는 origin별로 keep-alive 연결을 유지하므로 TCP 핸드셰이크(https라면 TLS까지)를 요청마다가 아니라 워커마다 한 번만 치릅니다. 대상이 연결 단위로 동작한다면(연결 범위 rate limit, 연결로 고정하는 로드 밸런서) **reuse connections** 체크박스, `--no-keep-alive`, `keep_alive: false`로 끕니다.

실행마다 FP/FN 수치가 나옵니다. 캘리브레이터가 억제한 프로브 수, 트랩 가드가 잘라낸 탐색량, 남긴 결과의 신뢰도 분포입니다.

헤드리스로는 `gori run discover`이며, MCP로 에이전트에도 노출됩니다(`discover_start` / `discover_status` / `discover_results` / `discover_stop`):

```bash
gori run discover --target https://target.example \
  --max-depth 3 \
  --extensions php,json,bak \
  --format jsonl
```

Discover는 대상에 실제 요청을 보냅니다. 테스트 권한이 있는 시스템에만 실행하세요.

> Sitemap에서 `Space`는 **Send to Repeater**도 제공합니다. 선택한 엔드포인트의 캡처된 요청을 Repeater 워크벤치에서 엽니다.

## Issues {#issues}

**Issues**는 트리아지 목록입니다. Probe, Fuzzer, Miner, 직접 검사한 결과 중 추적할 만한 것은 심각도와 상태를 붙여 이슈로 승격하고, 증거 플로우로 바로 돌아갈 수 있습니다. 이슈는 리포트용으로 익스포트할 수 있습니다.

```bash
gori run issues --format markdown --export report.md
gori run issues --format sarif --export issues.sarif   # GitHub code scanning / CI 대시보드용
gori run issues -status:fp --format markdown --export report.md   # 오탐은 빼고
```

헤드리스 `gori run issues`는 탭의 `/` 바와 같은 쿼리(`status:open sev:>=high`, `-status:fp`, `host:api`)를 위치 인자나 `-q`로 받고, 모든 형식과 `--export`에 적용됩니다. `--count`는 개수만 출력합니다. 바가 모르는 필드나 값은 거부됩니다. `gori run issues show <id>`는 이슈 하나를 전부 보여 주고, `update`와 `delete`는 id를 여러 개 받습니다(`gori run issues update 3 7 --status confirmed`). MCP `list_issues`도 같은 `query`를 받습니다.

TUI에서는 `⇧E`를 누르면 형식, 저장 경로 순으로 묻습니다. SARIF result가 무엇을 담는지는 [리포트 내보내기](/ko/playbooks/triage-and-report/#5-export-the-report)를 참고하세요.

`⇧X`(또는 `Space` → `X`)는 탭을 비웁니다. 프로젝트의 모든 이슈를 노트·CVSS 점수·관련 링크까지 함께 지웁니다(동결된 복사본은 Evidence 보관소에 남습니다). 먼저 확인을 받으며 프로젝트 전체의 총 개수를 보여 줍니다. 필터와 표시(mark)를 모두 무시하는 유일한 이슈 키입니다. `⇧X`는 History·Probe·Authorize·ACTIVITY 피드에서도 각 탭을 비우는 같은 clear-all 키입니다.

### 이슈 표시하기 (다중 선택) {#marking-issues-multi-select}

History와 같은 방식으로 표시합니다. `t`를 누르면 커서의 이슈를 <strong>표시(mark)</strong>하고 아래로 한 칸 이동하므로, `t`를 연달아 누르면 연속된 행이 표시됩니다. `Shift-↑` / `Shift-↓`는 시작점에서 연속 범위를 확장하고, `Shift-T`는 현재 필터가 보여주는 전부를 표시하며, `Esc`는 표시를 모두 해제합니다. 표시된 행은 거터 막대가 굵어지고, 목록 위쪽 테두리에 `3 marked` 카운트가 실시간으로 표시됩니다.

`Shift`에서 손을 떼면 범위 선택이 끝납니다. 그냥 `↑` / `↓`(또는 `PgUp` / `PgDn`, 다른 행 클릭)를 누르면 범위가 풀리고 커서가 이동합니다. `t`나 `Shift-T`로 찍은 표시는 남으므로, 떨어져 있는 항목도 골라 담을 수 있습니다. 마우스 휠은 스크롤만 하므로 표시를 지우지 않습니다.

표시는 space 메뉴가 무엇에 작용하는지를 바꿀 뿐, 동작 목록은 바꾸지 않습니다.

> 실제 대상은 **표시가 있으면 표시된 항목 전부, 없으면 커서 행**입니다.

`/ status:open severity:low` → `Shift-T` → `Space` → `C` → `false-positive`로 한 번에 재분류할 수 있습니다. 메뉴 제목은 `SPACE · 3 MARKED`로 바뀌고 항목 이름도 함께 바뀝니다(`Delete 3 issues`).

| 동작 | 키 | 표시된 항목에 대해 |
|--------|-----|-----------|
| 심각도 설정 | `Space` `s` | 한 번 고르면 표시된 모든 이슈에 기록 |
| 상태 설정 | `Space` `C` | 한 번 고르면 끝. `false-positive` / `resolved` 일괄 처리 |
| 삭제 | `Space` `d` | 전체 집합에 확인 창 하나 |

표시는 필터 변경, 재정렬(직접 바꾼 심각도로 인한 재정렬 포함), 탭을 떠났다 돌아오는 동안에도 유지됩니다. 카운트 칩이 지금 화면 밖에 몇 개가 있는지 알려줍니다. 표시는 목록에서만 적용되므로, 이슈를 열면 동작은 그 이슈 하나에 고정됩니다. 익스포트는 항상 전체 리포트를 쓰므로, 표시가 있을 때 메뉴 항목에 `(all)`이 붙습니다.

## Notes & Comparer {#notes-comparer}

분석을 거드는 도구가 두 가지 더 있습니다.

- **Notes**: 자유 형식의 프로젝트별 마크다운 문서(프로젝트당 여러 노트). Notes 탭에서 노트를 만들고, 편집하고, 닫습니다. 헤드리스에서는 `gori run notes` / `gori run notes --all`로 목록을 보거나 덤프하고, `gori run notes create` / `update` / `append` / `delete`로 작성합니다. 에이전트는 MCP(`list_notes`, `get_note`, `create_note`, …)로 노트를 관리합니다.
- **Comparer**: 두 메시지를 슬롯 A와 B에 불러와 나란히 diff합니다. 요청 간 응답이 어떻게 바뀌었는지 파악하는 데 유용합니다. 한 줄짜리 JSON 본문은 필드마다 줄을 나눈 뒤 비교하고, 그 사실을 아래쪽에 표시합니다. 이 탭은 기본적으로 탭 바 밖에 있으니 <strong>`0`</strong>을 누르고 "comparer"를 입력하거나, 플로우를 보내 여세요.

  슬롯은 요청과 응답이 있는 곳이면 어디서든 채울 수 있습니다. History, Sitemap, Repeater 탭(마지막 전송), Fuzzer 결과 행에서 `Space` `>` `c`(**Send flow to…** → **Send to Comparer**), 또는 Comparer 탭에서 `a` / `b`로 캡처된 플로우를 직접 고르면 됩니다. 이 피커는 History·Sitemap과 마찬가지로 활성 Scope 렌즈를 따르므로, 스코프 밖 플로우를 고르려면 렌즈를 꺼야 합니다. Repeater 전송과 퍼즈 결과는 캡처를 남기지 않으므로, 그 둘이 diff로 들어올 수 있는 경로는 이것뿐입니다.

  각 열 헤더에 그쪽의 `status · size · time`이 붙고, 가운데 구분선에 A→B 델타가 표시됩니다.

  diff 안에서 쓰는 키:

  | 키 | 동작 |
  |-----|--------|
  | `←` / `→` | 요청끼리 / 응답끼리 비교 전환 |
  | `⇧N` / `⇧P` | 다음 / 이전 **변경** 행으로 점프 (순환하며, 푸터에 `3/8` 표시) |
  | `Space` `Z` `z` | 동일 구간을 `⋯ N unchanged lines ⋯`로 접기 (변경 지점 주변 3줄은 유지, **Display…** → **Fold unchanged**) |
  | `↑` / `↓`, `⇧↑` / `⇧↓` | 행 커서 이동 · 행 단위 선택 확장 |
  | `y` | 선택 영역(없으면 diff 전체)을 unified 텍스트로 복사 |
  | `⇧←` / `⇧→` | 두 열을 함께 가로 스크롤 |
  | `w` | A ⇄ B 교환 |

  변경된 행에서는 다른 부분만 빨강/초록으로 강조되고 양쪽이 공유하는 부분은 흐리게 표시됩니다. 재서명된 토큰이나 JSON 값 하나가 바뀐 경우를 줄 전체를 읽지 않고도 찾을 수 있습니다.

## Diff: 지난번 대비 뭐가 바뀌었나 {#diff-what-changed-since-last-time}

Comparer는 메시지 두 개를 비교합니다. **Target** 아래 **Diff** 서브탭은 프로젝트 두 개를 비교하며(*지난 엔게이지먼트 이후 무엇이 바뀌었나*), Sitemap의 폴딩을 키로 씁니다.

슬롯에는 플로우가 아니라 프로젝트가 들어갑니다. `a`로 기준(이전 엔게이지먼트)을 고르고, `b`는 지금 열어 둔 프로젝트가 기본값이며, `w`로 교환하고 `Ctrl-R`로 다시 읽습니다. 아무것도 보내지 않습니다. 양쪽 모두 캡처된 트래픽입니다. 행은 엔드포인트이고, `↵`(또는 `→`)를 누르면 선택한 엔드포인트의 양쪽 캡처가 Comparer로 넘어가 바이트 단위로 비교됩니다.

엔게이지먼트 두 번이 같은 식별자를 캡처하는 일은 없으므로, 리터럴 경로로 키를 잡으면 모든 행이 removed 한 번 added 한 번으로 두 번 보고됩니다. 그래서 Sitemap이 그리는 폴딩 템플릿(`/users/{uuid}`, `/items/{n}`, 쿼리 변형이 접힌 `/search`)을 키로 씁니다. 폴딩은 양쪽의 합집합에 한 번만 돌기 때문에, 한쪽에서만 임계치를 넘긴 라우트도 반대쪽과 매칭됩니다.

판정은 다섯 가지입니다.

| 판정 | 의미 |
|------|------|
| `added` | B에는 캡처됐고 A에는 없음 |
| `gone` | 양쪽 모두 캡처됨. 그런데 A는 도달 가능했던 반면 B가 받은 응답은 전부 `404`/`410` |
| `changed` | 양쪽 모두 캡처됨. 상태 클래스, 인증, content type, 크기 중 하나가 허용 범위를 넘어 움직임 |
| `same` | 양쪽 모두 캡처됐고 동등함 |
| `not seen` | A에는 있는데 B는 그 엔드포인트로 요청을 안 함. 커버리지 공백이지 삭제의 근거가 아님 |

리테스트가 얕으면 방문한 엔드포인트도 적어지므로, `not seen`과 `gone`은 서로 다른 판정이고 그 단서는 헤더에 붙어 있습니다. 양쪽의 플로우·엔드포인트·호스트 수가 숫자 옆에 함께 나옵니다.

`changed` 판정은 바이트 동일성이 아니라 허용 밴드로 내립니다. Repeater의 minimize와 Miner가 쓰는 캘리브레이션과 같으며, 캡처 사이에 길이가 흔들리는 페이지는 변화 없음으로 읽힙니다. 상태 코드는 클래스로 비교하므로 `200` → `201`은 발견이 아니고 `200` → `403`은 발견이며, 후자는 상태 변화보다 앞서 `auth` 축이 짚어 줍니다.

`v`는 판정 렌즈를 순환시킵니다. 개수는 렌즈와 상관없이 다섯 판정을 모두 셉니다. 헤드리스로는 [`gori run diff`](/ko/reference/cli/#run-diff)이고(`--format md`면 산출물에 붙여 넣을 섹션이 나옵니다), MCP로는 `diff_projects`입니다.

`⇧F`는 선택한 엔드포인트를 **Issue**로 기록하고 `n`은 **Note**로 기록합니다. 텍스트는 같고, 한쪽은 폼을 거치지 않으며, 둘 다 목록에서 커서를 옮기지 않습니다. 둘 다 어느 두 프로젝트를 비교했고 그 DB가 어디인지, 양쪽이 무엇으로 답했는지, 어느 축이 움직였는지를 싣습니다. 열려 있는 프로젝트 쪽 캡처는 복사가 아니라 증거로 링크됩니다. `entity_links`는 프로젝트 경계를 넘지 못하므로 반대쪽 플로우는 DB 경로와 함께 이름으로 남습니다. `not seen` 행은 `info`로 기록되고, 삭제됐다고 단정하지 않은 채 새 캡처가 그 엔드포인트에 요청을 보낸 적이 없다고 적습니다. 같은 문장이 `--format json`의 모든 행에도 실립니다.

이슈, 노트, 리피터, 퍼즈/마이너 세션은 서로 링크할 수 있어, 이슈에서 증거 플로우나 그것을 만든 세션으로 바로 점프할 수 있습니다. 이슈는 선택적으로 CVSS 벡터나 점수를 기록할 수 있고, Severity는 거기서 따라옵니다. 목록에도, `cvss:>=7` 필터에도, 모든 리포트에도 반영됩니다. 이슈에서 `Space` → **Set CVSS**(또는 이슈 폼의 `cvss` 행에서 `↵`)를 누르면 계산기가 열립니다. `vector:` 행에 벡터를 직접 입력하거나 붙여넣어도 되고 `8.8` 같은 점수만 적어도 되며, 아래 기본 메트릭을 `←/→`로 골라 만들어도 됩니다. 양쪽은 서로 맞춰 갱신됩니다. `version:` 행에서 **3.1**과 **4.0**을 고를 수 있고, 두 버전은 각자의 선택을 따로 기억합니다. v4.0은 Attack Requirements가 추가되고 영향이 Vulnerable/Subsequent 시스템으로 갈리는, 서로 변환되지 않는 다른 평가이기 때문입니다. 붙여넣은 벡터는 자기 버전으로 열리며, 파서가 아는 버전이면(v2 포함) 빌더가 3.1·4.0만 쓰더라도 입력한 그대로 저장·채점됩니다. History, Repeater, Fuzzer, Miner 어디서든 `Space` → <strong>Link…</strong>를 누르면 프로젝트의 모든 이슈와 노트가 한 카드에 뜨고, 그 위에 `+ New issue…` / `+ New note…`가 고정되어 있습니다. 연결된 새 이슈를 만드는 일도 기존 이슈에 붙이는 것과 같은 키 수로 끝납니다. 제목·호스트·상태는 물론 `issue` / `note`라는 단어로도 필터할 수 있고, 필터에 입력한 문자열은 생성 행을 고르면 새 이슈의 제목이 됩니다.

링크는 포인터이고, 가리키는 대상은 바뀔 수 있습니다. Repeater 탭은 다음 전송이 응답을 덮어쓰고, History 플로우는 보존 정리로 `(gone)`이 될 수 있습니다. <strong>Link…</strong>는 바이트까지 남깁니다. 이슈 행에서 `↵`를 누르면 링크와 함께 지금의 교환을 요청·응답·상태·소요 시간·프로토콜·오류·잘림 여부까지 한 트랜잭션으로 <strong>동결(freeze)</strong>하고, `+ New issue…`는 이슈 생성과 동결을 한 번에 끝냅니다. 무엇이 일어날지는 누르기 전에 카드의 힌트가 알려 줍니다(`↵ link & freeze` / `↵ link`).

`↵`의 동작은 무엇을 어디에 붙이느냐에 따라 달라집니다.

| 대상 | → Issue | → Note |
|------|---------|--------|
| 응답이 있는 플로우 / Repeater 탭 | 링크 + 동결 | 링크만 |
| 대기 중 플로우 / 보낸 적 없는 Repeater 탭 | 링크만. 토스트가 `not frozen: …`으로 이유를 밝힘 | 링크만 |
| Fuzzer에서 선택한 결과 | History에 기록한 뒤 링크 + 동결. 세션도 함께 링크 | History에 기록한 뒤 그 플로우와 세션을 링크 |
| Fuzz / Miner 세션 | 링크만(단일 교환이 없음) | 링크만 |

노트는 증거를 소유하지 않으므로 언제나 포인터만 받습니다. 교환이 없어도 링크는 걸리며, 사본을 남기지 못하면 토스트가 그 이유를 적습니다(`linked to issue #3 · not frozen: repeater #2 has never been sent…`). 드리프트 확인과 바이트 비용 확인은 여전히 먼저 뜨고, 둘 중 무엇에 "아니오"라고 답해도 링크는 기록됩니다. History의 `⇧F`(**Add issue**)도 같은 방식으로 동결합니다. 표시된 플로우는 폼이 열릴 때 복사됩니다.

이미 링크된 이슈에서는 RELATED 카드의 live 행에서 `f`(또는 `Space` → **Manage links** 안에서 `f`)로 그 링크를 동결합니다. 예전에 만든 링크, 출처에 교환이 없던 시점에 걸린 링크, 헤드리스로 추가한 링크가 그 대상입니다. RELATED는 **LIVE** 행과 **FROZEN** 행을 구분해 보여 줍니다. 동결된 행에는 출처(`hist #12`, `repeater #3`)·복사한 시각·상태·크기가 표시됩니다.

**RELATED**는 그 이슈를 뒷받침하는 모든 것을 담고, 첫 행은 이슈를 제기한 플로우입니다. 카드 위에 별도의 evidence/flow 줄은 없습니다. 이슈가 트래픽과 맺는 관계는 네 가지(제기된 플로우, 나머지 링크, 동결된 사본, 재검증 단계)이고 그중 앞의 셋은 그 순서대로 하나의 목록입니다. 첫 행도 다른 포인터와 똑같이 LIVE로 표시되므로 `s`는 History에서 열고, `↵`는 바이트를 보여 주며, `f`는 그 바이트를 동결합니다. `o`는 더 이상 같은 이동을 하는 두 번째 키가 아닙니다. `r`은 커서 아래의 행을 Repeater로 보냅니다. LIVE 플로우면 캡처한 요청을, FROZEN 행이면 동결된 요청을 열며 둘 다 전송하지는 않습니다. 커서가 세션 행에 있으면 첫 플로우 행으로 돌아갑니다. 프로젝트에 더 이상 없는 플로우에서 제기된 이슈는 그 행을 `(gone)`으로 표시하고, 플로우 자체를 삭제하면 이슈의 포인터도 함께 지워집니다.

RELATED에서 `↵`는 선택한 행의 교환을 상세 화면 위의 읽기 전용 뷰어로 엽니다. FROZEN 행이면 동결된 바이트를, LIVE 행이면 출처의 *현재 상태*를 보여 줍니다(`↹`로 요청/응답 전환, `y`로 보이는 쪽 복사, `esc`로 누른 그 행으로 복귀). 보존 정책이나 다음 전송이 내용을 바꿀 수 있으므로, LIVE 뷰어는 제목(`LIVE hist #12`)과 출처 줄(`as it is now · not frozen`)에 LIVE임을 표시합니다. 뷰어 안에서 `f`를 누르면 화면에 있는 내용이 동결되고, 카드는 닫히지 않은 채 `FROZEN EVIDENCE #N`으로 바뀝니다. `s`는 행의 출처를 해당 탭에서 엽니다. 플로우는 History, 세션은 Repeater/Fuzzer/Miner 탭이며, FROZEN 행이라면 복사해 온 원본이 여전히 같은 객체일 때 그 원본을 엽니다. 세션은 템플릿과 실행의 조합이라 보여 줄 단일 교환이 없으므로, fuzz/miner 행에서는 `↵`가 세션을 열고 힌트도 `↵ open session`으로 알려 줍니다. 출처가 사라진 행이나 한 번도 전송되지 않은 Repeater 탭은 그 사실을 대신 알려 줍니다.

첫 스냅숏을 만든 뒤에는 탭 설정에서 선택형 **Evidence** 탭을 켤 수 있습니다. 이 탭은 프로젝트 전체 보관함이며 `issue:`, `host:`, `method:`, `status:`, `confirmation:`, `source:`, `date:`로 필터링합니다. 연결된 Issue나 아직 남아 있는 History/Repeater 원본을 열거나, 스냅숏 두 개에서 `c`를 눌러 수정 전·후 쌍을 Comparer로 보냅니다. 복사와 JSON 내보내기는 프로젝트의 본문 마스킹 정책을 따릅니다. `r`은 동결된 요청을 새 Repeater 탭으로 복제하지만 전송하지 않습니다. Issue 링크는 다대다이며 바이트와 별개로 바꿀 수 있습니다. 마지막 링크를 끊거나 Issue를 삭제해도 스냅숏은 고아 상태로 보관함에 남습니다. 스냅숏 자체를 지울 때는 영향을 받는 모든 Issue 링크를 확인 창에 표시합니다. 헤드리스에서는 Issue를 지정하지 않은 `gori run evidence`와 MCP `list_evidence`가 같은 보관함을 고아까지 포함해 보여 줍니다.

각 스냅숏에는 저장된 요청과 응답의 SHA-256이 있습니다. 보존 정리나 재전송으로 바뀌지 않으며, 스냅숏을 직접 삭제해야만 사라집니다. 한 번도 보내지 않은 Repeater 탭과 응답이 아직 도착하지 않은 플로우는 동결할 수 없습니다. 1 MB를 넘는 복사본은 먼저 바이트 비용을 보여 주고, 프로젝트의 증거 총량은 256 MB로 제한됩니다. Repeater 복사본은 탭에 *저장된* 요청(바인딩을 펼치지 않은 상태)과 저장소의 마지막 성공 응답을 짝지으므로 둘이 일치하는 전송 직후에 동결하세요. WebSocket 복사본에는 핸드셰이크만 들어가며 프레임 기록은 포함되지 않습니다. History 상세의 통계 줄과 Repeater의 RESPONSE 테두리에 표시되는 `frozen ×N`은 복사본 개수일 뿐입니다. 원본은 계속 편집할 수 있고, 다음 전송이 그 응답을 바꿀 수도 있습니다.

### Retest: 결함이 들고 다니는 검사 {#retest-the-check-a-finding-carries}

동결된 증거는 결함을 증명한 내용을 보관하고, **리테스트**는 그 검증을 다시 실행합니다. Issue에 붙는 짧은 순서 목록이며, 각 단계는 Repeater 전송 하나에 역할 하나와 기대 결과 최대 하나를 둡니다. 예를 들면 "먼저 #4로 로그인하고, #5가 403을 주어야 하고, #6이 대조군"입니다.

Issue 상세에서 `⇧R`(**Retest…**)을 누릅니다. `a`로 아무 Repeater 세션이나 고르고(이슈에 링크돼 있지 않아도 됩니다) **역할**(`setup`은 전제를 만들고, `baseline`은 본문 비교의 기준, `variant`는 검사 대상, `control`은 대조군, `cleanup`은 되돌리기)과 기대 결과 하나를 정합니다. 기대 결과는 상태(`status:403`, `status:2xx`, `status:200-299`), JSON 필드(`json:data.role=admin`, `json-absent:data.token`), 기준과의 비교(`body:same`, `body:diff`) 중 하나입니다. JSON 경로는 `--jsonpath`와 세션 바인딩이 읽는 방식대로 읽으며(`data.role`, `$.items[0].id`, `items.0`, `["a.b"]`), gori가 읽을 수 없는 경로(`..`, `*`, 필터, 닫히지 않은 괄호)는 단계를 추가할 때 거부하므로, 읽지 못한 경로에서 `json-absent:`가 통과하는 일은 없습니다. 비워 두면 결과만 기록하고 아무것도 단언하지 않습니다. 로그인 단계나 cleanup에 맞는 설정입니다. `⇧J` / `⇧K`로 순서를 바꾸고, `e`로 수정, `d`로 삭제, `r`로 실행합니다. `⇧R`은 전송이 거부된 뒤에도 cleanup 단계를 보내도록 허용하며 실행합니다.

`↹`는 카드를 계획과 마지막 실행 결과 표 사이에서 전환합니다. 표에는 역할, 세션, 기대 결과, 실제 결과, 단계별 통과/실패가 있습니다. 결과 행에서 `↵`를 누르면 그 단계의 전송이 기록한 History 플로우가 열리고, 그 행이 보고한 응답이 들어 있습니다. Repeater 탭이 바뀐 뒤에도 계속 열 수 있으며, 리테스트는 탭에 저장된 응답을 덮어쓰지 않습니다. Issue 상세에는 리테스트가 있을 때만 한 줄 요약(`retest 3 steps · last FAIL …`)이 표시되고, 없으면 표시되지 않습니다.

각 단계는 실행 시점에 Repeater 탭이 들고 있는 요청을 보냅니다. 동결된 증거는 당시 요청을 보관하고, 리테스트는 현재 요청을 보냅니다.

모든 전송은 프로젝트 스코프와 Sandbox 게이트를 거치며 History에 `src:retest`로, 이슈와 단계 번호를 달고 기록됩니다. 상태를 바꾸는 메서드가 들어 있는 배치는 대상에서 부작용을 다시 일으키므로, 실행 전에 요청 수를 보여 주고 확인을 받습니다. gori가 전송을 **거부**하면 그 뒤는 cleanup까지 모두 건너뜁니다. 운영자가 허용한 경우(여기서는 `⇧R`, 헤드리스에서는 `--allow-cleanup` / `allow_cleanup`)에만 cleanup이 나갑니다. 건너뛴 행에는 이유가 적히므로 부분 실행이 통과처럼 읽히지 않습니다. `setup` 단계가 실패하면 측정 단계는 멈추지만 cleanup은 실행됩니다. `body:` 비교는 기준이 없거나 직전 `baseline` 단계가 자기 기대 결과를 못 맞췄으면 `inconclusive`입니다. 모든 단계가 실행되고 모든 단언이 결정되어야만 판정이 `pass`가 됩니다. Issue당 최근 20개 실행이 보존됩니다.

헤드리스에서는 [`gori run retest`](/ko/reference/cli/#run-retest)이며(`run`은 `pass`에서만 `0`으로 끝나므로 수정 사항의 CI 잡이 게이트로 쓸 수 있습니다), MCP에서는 `list_retest_steps` / `add_retest_step` / `run_retest` / `list_retest_runs` / `get_retest_run`입니다.

## 다음 단계 {#next-steps}

- [MCP Server](/ko/guide/mcp/): 에이전트가 스캔을 실행하고 이슈를 읽게 합니다
- [CLI Reference](/ko/reference/cli/): `probe`, `mine`, `issues`, `notes` 플래그
- [Probe 룰](/ko/reference/probe-rules/): 내장 스캔 룰 전체를 id별로
- [Query Language](/ko/reference/query-language/): 스캔 범위를 좁힙니다
