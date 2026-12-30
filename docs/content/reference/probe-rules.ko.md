+++
title = "Probe 스캔 룰"
description = "Probe 내장 스캔 룰 전체를 id별로 정리했습니다. 검사 내용, 범주, 액티브 룰의 플로우당 요청 비용을 담았습니다."
weight = 35
+++

[Probe 스캐너](/ko/guide/scanning/#probe-the-scanner)에 내장된 룰을 룰 명령이 받는 id 기준으로 모두 나열합니다. 범주의 뜻과 패시브·액티브 스캔의 차이는 [스캐닝 가이드](/ko/guide/scanning/#probe-the-scanner)에서 설명합니다. 룰을 켜거나 끄기 전에 이 페이지에서 찾아보세요.

여기 있는 목록은 새 프로젝트에서 `gori run probe rules`가 보여 주는 것과 같습니다. 이 명령, Probe 탭의 **Rules** 서브탭, MCP `list_probe_rules` 도구는 모두 같은 카탈로그를 읽습니다. 지금 실행 중인 빌드에서는 이쪽이 기준이고, 커스텀 룰과 이 프로젝트에서 꺼 둔 룰도 함께 보여 줍니다.

## 룰 켜고 끄기 {#managing}

스위치는 프로젝트 단위입니다. 내장 룰을 끄면 새로운 탐지가 멈춥니다. 이미 만든 발견은 Probe 목록에 남습니다.

| 어디서 | 방법 |
|---------|-----|
| TUI | Probe 탭 → **Rules** 서브탭: `t`로 커서 아래 룰을 토글하고, `/`로 목록을 필터링합니다 |
| CLI | `gori run probe rules enable <id>` / `disable <id>`. `gori run probe rules --kind active`는 한 종류만 나열합니다 |
| MCP | `set_probe_rule_enabled`, 상태를 읽을 때는 `list_probe_rules` |

```bash
gori run probe rules --kind active          # 액티브 룰과 켜진 룰
gori run probe rules enable sqli_time_based # 꺼진 채 출하되는 룰 켜기
gori run probe rules disable sri            # 시끄러운 패시브 체크 하나 끄기
```

룰 하나가 여러 종류의 발견을 올릴 수 있으므로 룰 id는 발견 코드와 다릅니다. `security_headers`는 `missing_hsts`, `missing_csp` 등을 올립니다. `gori run probe issues`가 발견마다 코드를 출력하고, `gori run probe dismiss --code`는 룰 id가 아니라 그 코드를 받습니다.

## 패시브 룰 {#passive}

패시브 룰은 이미 캡처한 트래픽(History 플로우와 Repeater 전송 결과)을 읽기만 하고 아무것도 보내지 않습니다. 모두 켜진 채 출하됩니다.

| ID | 이름 | 범주 | 검사 내용 |
|----|------|----------|----------------|
| `tech` | Technology fingerprints | `tech` | 헤더와 본문에서 서버 소프트웨어, 프레임워크, 프로토콜(WebSocket, gRPC, GraphQL, SSE, HTTP/2, HTTP/3)을 식별합니다. |
| `secret_in_url` | Secrets in URL | `infoleak` | 요청 URL에 실린 자격 증명, 토큰, JWT를 표시합니다. URL에 있으면 로그, 방문 기록, Referer로 새어 나갑니다. 페이지의 스크립트가 보내는 API 키는 Medium이고, 스크립트 주소에 있는 키는 Low입니다. |
| `security_headers` | Security headers | `headers` | HSTS, CSP(report-only만 있는 경우와 base-uri 누락 포함), X-Frame-Options, X-Content-Type-Options, Referrer-Policy, Permissions-Policy, Cross-Origin-Opener-Policy가 없거나 약한지 확인합니다. |
| `mime_confusion` | MIME type confusion | `headers` | 본문 유형이 Content-Type과 어긋나 MIME 스니핑 XSS가 가능한 응답을 표시합니다(nosniff 없이 스니핑 가능한 타입으로 나가는 HTML 본문, text/html로 제공되는 JSON). |
| `cacheable_api` | Cacheable API responses | `headers` | 브라우저나 공유 캐시가 저장할 수 있는 JSON/API 응답을 표시합니다. 토큰이나 개인정보가 남을 수 있습니다. 로그인한 요청의 응답을 공유 캐시가 저장할 수 있으면 Medium이고, 그 밖에는 Low입니다. |
| `cookies` | Cookie flags | `cookies` | Set-Cookie 플래그, SameSite 값, Partitioned, 보안 접두사(`__Http-` 포함), 상위 Domain 범위를 확인합니다. `Secure`가 없으면 Medium이고, CDN·봇 차단·로드밸런서가 넣는 쿠키(`AWSALB`, `__cf_bm`)면 Low입니다. |
| `cors` | CORS misconfiguration | `cors` | 와일드카드, null origin, 반사된 origin을 돌려주는 CORS 응답을 표시합니다. 자격 증명과 함께 반사된 origin은 High이고, 그 다른 사이트의 페이지가 실제로 요청했으면 Medium, 브라우저가 `same-site`로 표시한 요청(`app.example.com`에서 `api.example.com` 호출)이거나 양쪽이 한 도메인 아래의 평문 http이면 Low입니다. 폰트와 스타일시트, 그리고 공유 캐시가 하루 이상 저장할 수 있는 스크립트와 이미지에서는 Info입니다. |
| `body_leaks` | Response body leaks | `infoleak` | 응답 본문에서 사설 IP, 스택 트레이스, 비밀 값, 혼합 콘텐츠, 안전하지 않은 폼 action을 찾습니다. 스택 트레이스는 4xx/5xx 응답이면 Medium, 그 밖의 응답이면 페이지가 인용한 것일 수 있어 Low입니다. 트레이스 없이 런타임 예외 메시지만 있으면(`Cannot read properties of undefined`) 4xx/5xx 응답의 스크립트 바깥에서만 표시합니다. 이름만으로 비밀 값임을 알 수 있는 무작위 값(`TOP_SECRET_KEY:"…"`)이 스크립트, 페이지의 스크립트, 누구에게나 응답하는 JSON에 있으면 `named_secret_in_body`(Medium)로 표시합니다. |
| `auth` | Insecure authentication | `headers` | 평문 http://로 보내는 Basic 인증과 Bearer 토큰을 표시합니다. |
| `graphql_introspection` | GraphQL introspection | `infoleak` | 켜져 있는 GraphQL introspection을 탐지합니다. API 스키마 전체가 드러납니다. |
| `jwt` | JWT weaknesses | `headers` | Authorization, Cookie, Set-Cookie 또는 토큰 헤더(`x-access-token`)에 실린 JWT를 디코드해 alg:none, 비표준 알고리즘, 키 주입 헤더 파라미터(jku/x5u/jwk), 만료 누락(Keycloak의 `KC_RESTART` 쿠키 제외), 민감한 클레임 이름을 표시합니다. |
| `sourcemap` | Source map exposure | `infoleak` | 소스맵을 가리키는 프로덕션 JavaScript를 표시합니다. 소스맵이 있으면 원본 소스를 복원할 수 있습니다. 잘 알려진 공개 라이브러리의 소스맵과 내용이 없는 인라인 소스맵은 제외합니다. |
| `sri` | Missing Subresource Integrity | `headers` | 지원되는 integrity 메타데이터 없이 불러오는 크로스 오리진 스크립트와 스타일시트를 표시합니다(공급망 노출). Google Fonts 스타일시트는 브라우저마다 CSS가 달라 하나의 해시로 고정할 수 없으므로 표시하지 않습니다. |
| `directory_listing` | Directory listing | `infoleak` | 웹 서버(Apache, nginx, IIS, Tomcat, Jetty, Python, `serve`, `serve-index`)가 자동 생성한 디렉터리 인덱스를 탐지합니다. 누구에게나 파일 목록을 보여 줍니다. |
| `exposed_config` | Exposed configuration files | `infoleak` | 클라이언트에 제공되는 서버 파일을 탐지합니다. .env, `.git/config`, `.git/HEAD`, `.git/index`, phpinfo(), .htpasswd, wp-config 자격 증명, Spring actuator env, SQL 덤프와 SQLite 데이터베이스, Terraform state, kubeconfig, AWS·npm·Docker·`.netrc` 자격 증명, PHP·Laravel·Symfony·Rails·웹 서버 로그가 대상입니다. 공개 코드 호스트에 있거나 다운로드로 보내는 데이터베이스, 자격 증명 파일, 로그는 표시하지 않습니다. |
| `serialized_object` | Serialized object exposure | `infoleak` | 쿠키, 파라미터, hidden 필드에 실린 네이티브 직렬화 블롭(Java, .NET BinaryFormatter/ViewState, PHP)을 탐지합니다. 안전하지 않은 역직렬화의 공격 표면입니다. ASP.NET ViewState는 MAC이 있으면 Low이고, 끝까지 파싱되는데 뒤에 MAC이 없으면 High입니다(`viewstate_mac_disabled`). |
| `debug_mode_exposed` | Debug mode exposed | `infoleak` | 프로덕션에서 접근할 수 있는 프레임워크 디버그 모드, 대화형 디버거, 프로파일러(Symfony, Werkzeug/Flask, Django, Starlette, Laravel, Rails, ASP.NET, IIS)와 Vite, Next.js 개발 서버를 탐지합니다. |
| `subdomain_takeover` | Subdomain takeover (suspected) | `infoleak` | 호스팅 제공자가 백엔드 리소스의 주인이 없다고 알리는 오류 페이지를 표시합니다(S3/GCS 버킷, GitHub Pages, Heroku, Pantheon, Shopify, Surge, Fastly, Azure, Zendesk, Vercel, Netlify, Tumblr, Ghost, Help Scout, Canny, Short.io, Clever Cloud, Pingdom, Uberflip, LaunchRock, Cargo, Softr, Flexbe). 공격자가 가져갈 수 있는 dangling DNS 형태입니다. Google Cloud Storage 버킷은 Medium입니다. 도메인 이름을 딴 버킷은 소유권을 확인한 사람에게만 만들어 주기 때문입니다. |
| `cleartext_credentials` | Cleartext credential submission | `headers` | http://로 요청 본문에 실려 제출된 비밀번호와, http://로 제공된 비밀번호 입력 필드를 표시합니다. |
| `shared_cache` | Shared-cache exposure | `headers` | 공개적으로 캐시 가능한 응답의 Set-Cookie와, Vary: Origin 없이 캐시된 반사 CORS origin을 표시합니다. 공유 캐시에서 나온 응답(`X-Cache: HIT`와 `Age`)에 세션 쿠키가 있으면 캐시 헤더와 관계없이 High입니다. Cloudflare, Vercel, Netlify, Akamai, Fastly는 캐시 뒤의 엣지 코드가 쿠키를 붙이므로 제외합니다. |
| `internal_host_leak` | Internal host disclosed in a response header | `infoleak` | 응답 헤더에서 RFC 1918 주소와 내부 전용 호스트명(.local, .internal, .corp 등과 EC2의 `ip-10-0-12-34`)을 찾습니다. |
| `ws_payloads` | WebSocket payload secrets | `infoleak` | WebSocket 텍스트·바이너리 프레임에서 노출된 비밀 값을 찾습니다. |
| `dom_xss` | DOM-based XSS (suspected) | `client` | 페이지/번들 스크립트의 같은 문장 안에서 DOM taint 소스(location.hash, document.URL, postMessage 데이터 등)가 실행 싱크(innerHTML, document.write, eval 등)로 흘러가는 경우를 표시합니다. 값이 실제로 도달해야 하므로, 비교하거나 길이만 재거나 정화한 소스는 세지 않습니다. 이동 싱크는 소스가 스킴이나 호스트를 정할 수 있을 때만 세며, `document.referrer`를 통째로 쓰는 경우는 해당하지 않습니다. HTML 싱크에서 `encodeURIComponent()`로 감싼 소스는 Low입니다. |
| `dom_clobbering` | DOM clobbering (suspected) | `client` | 클로버링될 수 있는 전역을 신뢰하는 클라이언트 코드를 표시합니다. 이름으로 접근하는 HTMLCollection(document.forms[…], document.all[…])이나 window.X = window.X \|\| … 폴백 관용구가 해당합니다. |
| `prototype_pollution` | Prototype pollution (suspected) | `client` | `__proto__`/`constructor.prototype`에 쓰거나 오염에 취약한 deep-merge API를 쓰는 클라이언트 코드와 `__proto__`/`constructor[prototype]` 파라미터를 실은 요청을 표시합니다. Babel과 TypeScript의 클래스 상속 헬퍼와 경로가 고정된 `_.set`은 표시하지 않습니다. |
| `post_message` | Cross-origin messaging (postMessage) | `client` | origin도 source도 검사하지 않는 window message 핸들러, 와일드카드 대상 origin으로 보내는 postMessage(...), document.domain 완화를 표시합니다. 이벤트를 넘기기만 하는 핸들러(`e => this.onMessage(e)`)는 넘겨받는 함수를 보고 판정합니다. 고정된 내용만 보내는 호출과 동의(consent) 프레임워크의 프로토콜은 제외합니다. |
| `cspt` | Client-side path traversal (suspected) | `client` | 페이지/번들 스크립트에서 URL로 조작 가능한 값(location.hash, 라우터 파라미터 등)이 인코딩 없이 요청 호출(fetch, XMLHttpRequest, axios, jQuery.ajax, jQuery.load)의 URL 인자에 들어가는 경우를 표시합니다. |
| `api_docs_exposed` | API documentation exposed | `infoleak` | 프로덕션에서 접근할 수 있는 Swagger UI, OpenAPI/Swagger 스펙(JSON 또는 YAML), 대화형 GraphQL IDE(GraphiQL, Playground, ReDoc)를 탐지합니다. |
| `session_id_in_url` | Session identifier in URL | `infoleak` | 요청 URL에 실린 알려진 프레임워크 세션 식별자(PHPSESSID, JSESSIONID, ASP.NET_SessionId 등)를 표시합니다. 로그, 방문 기록, Referer로 새어 나갑니다. |
| `open_cross_domain_policy` | Permissive cross-domain policy | `cors` | 모든 origin에 접근을 허용하는(`domain="*"`) Flash/Silverlight 크로스 도메인 정책을 표시합니다. |
| `bare_lf_response` | Bare-LF response head | `headers` | 응답 헤드의 줄 끝이 CRLF가 아닌 단독 LF인 경우를 표시합니다. 파서마다 메시지 프레이밍을 다르게 읽을 수 있습니다(응답 desync / splitting의 전제 조건). |
| `oauth` | Weak OAuth/OIDC authorization request | `headers` | RFC 9700 기준으로 implicit grant, PKCE plain 메서드, PKCE 누락, CSRF 보호 없음(PKCE·state·nonce 모두 없음)인 OAuth 2.0 / OIDC 인가 요청을 표시합니다. |
| `llm_prompt_injection` | Prompt injection aimed at an LLM agent | `client` | LLM을 겨냥한 지시문(ignore previous instructions, NOTE TO SYSTEM 같은 덮어쓰기 문구, gori 액션 도구를 호출하라는 명령, 사용자에게 숨기라고 지시하는 MCP 도구 설명)을 담은 응답 본문을 표시합니다. 탐지만 합니다. 본문은 바꾸지 않습니다. |
| `jsonp` | JSONP data exposure | `cors` | 쿠키가 실린 요청에 대한 JSONP 응답을 표시합니다. 어떤 사이트든 이 응답을 스크립트로 불러와 데이터를 읽을 수 있습니다. JSON 타입으로 나가는 응답도 `nosniff`가 없으면 표시합니다. |
| `cloud_bucket_listing` | Public cloud bucket listing | `infoleak` | 익명 요청에 객체 목록을 내주는 S3, GCS, Azure Blob 버킷을 표시합니다. |
| `password_hash_exposed` | Password hash in response | `infoleak` | JSON 값으로 반환된 bcrypt, argon2, crypt(3), PBKDF2, scrypt, phpass, WordPress, Drupal, MySQL, ASP.NET Identity 비밀번호 해시를 표시합니다. |
| `graphql_suggestions` | GraphQL field suggestions | `infoleak` | 유효한 필드·인자·타입 이름을 제안하는("Did you mean …") GraphQL 오류를 표시합니다. introspection을 꺼도 이 제안으로 스키마를 복원할 수 있습니다. |
| `vulnerable_js_library` | Outdated JavaScript library | `client` | 스크립트 URL, 배너, 번들 안에 든 라이브러리 코드에서 버전을 읽어, 공개된 보안 권고가 있는 jQuery, jQuery UI, AngularJS, Bootstrap, lodash, PDF.js, DOMPurify, Swagger UI 버전을 불러오는 페이지를 표시합니다. 패키지 CDN의 버전 범위(`bootstrap@4.3`)는 그 범위의 최신 버전으로 봅니다. |
| `ntlm_info_leak` | NTLM challenge discloses internal names | `infoleak` | WWW-Authenticate에 실린 NTLM type-2 챌린지를 디코딩해, 그 안에 드러난 Windows 도메인·컴퓨터·포리스트 이름을 보고합니다. |
| `https_downgrade_redirect` | HTTPS to HTTP redirect | `headers` | https 응답이 브라우저를 평문 http:// URL로 리다이렉트하는 경우를 표시합니다. |
| `sql_in_param` | SQL statement in request parameter | `infoleak` | 클라이언트가 작성해 서버에 실행을 맡기는 완전한 SQL 문이 값으로 들어 있는 쿼리·폼·JSON 파라미터를 표시합니다. |
| `ops_endpoint_exposed` | Operations endpoint exposed | `infoleak` | 클라이언트에 제공되는 운영·진단 출력을 그 기계 형식으로 탐지합니다(Prometheus 메트릭, Go pprof와 expvar, nginx stub_status, PHP-FPM 상태, Apache server-status와 server-info, HAProxy 통계, Spring Boot Actuator 엔드포인트(인덱스, 요청 기록, mappings, beans, conditions, 스레드 덤프, loggers), JVM 힙 덤프). `Cookie`나 `Authorization` 헤더가 남아 있는 요청 기록은 High입니다. 공개 코드 호스트와 붙여넣기 사이트는 건너뛰고, 직접 운영하는 포지는 그대로 보고합니다. |
| `source_code_disclosed` | Server-side source code disclosed | `infoleak` | 실행되지 않고 그대로 제공된 PHP, JSP, ASP.NET 소스를 탐지합니다. 본문이 해당 언어의 여는 태그나 페이지 지시문으로 시작하거나, HTML 페이지에 PHP 태그가 그대로 남은 경우입니다. 공개 코드 호스트와 붙여넣기 사이트는 건너뛰고, 직접 운영하는 포지는 그대로 보고합니다. |
| `weak_signing_secret` | Weak token signing secret | `headers` | HMAC으로 서명된 JWT와 Flask·Django·Rack 세션 쿠키를 잘 알려진 기본 시크릿 목록으로 검증합니다. JWT는 흔한 기본값을 Base64로 디코드한 값으로도 확인합니다. 많은 Java 라이브러리가 키를 그렇게 읽습니다. |
| `second_order_reflection` | Second-order reflection | `active` | 액티브 체크가 앞서 보낸 마커가, 그 마커를 싣지 않은 요청의 응답에 나타나는 경우를 표시합니다(저장형 XSS, 2차 인젝션). 함께 보낸 `"'<>`를 HTML 페이지가 이스케이프 없이 출력하면 Medium, 아니면 Low입니다. |
| `auth_secret_in_response` | Authentication secret in response | `infoleak` | JSON 응답으로 돌아온 일회용 코드, 비밀번호 재설정 토큰·링크, TOTP 시드, 평문 비밀번호를 표시합니다. 요청에 이미 있던 값, 코드를 확인한 대가로 주는 재설정 토큰, 등록할 때 보여 주는 TOTP 시드는 표시하지 않습니다. 비밀번호는 사용자 이름이나 이메일 주소와 함께 있을 때만 세고, 약한 비밀번호나 기본 비밀번호는 저장된 사용자 행에 있을 때만 셉니다. |
| `redirect_body_leak` | Page content in a redirect | `infoleak` | 본문에 전체 페이지가 남아 있는 리다이렉트를 표시합니다(execution after redirect). 로그인이나 접근 거부 페이지로 보내면 Medium, 아니면 Low입니다. JSON 레코드는 로그인이나 접근 거부 페이지로 보낼 때만 셉니다. |
| `baas_anonymous_read` | Firebase or Supabase data readable without sign-in | `infoleak` | 사용자 신원이 없는 요청에 데이터를 돌려주는 Firebase Realtime Database, Firestore, Supabase 응답을 표시합니다. 행에 자격 증명이나 신분 번호가 있으면 High, 연락처가 있거나 데이터베이스 전체면 Medium, 아니면 Low입니다. 일부러 공개한 테이블일 수 있기 때문입니다. |
| `session_cookie_in_body` | Session cookie echoed in a response body | `infoleak` | 응답 본문에 찍힌 세션 쿠키 값을 표시합니다. `HttpOnly`여도 스크립트가 본문에서 읽을 수 있습니다. |
| `azure_sas_overbroad` | Over-permissive Azure SAS token | `infoleak` | URL이나 본문에 있는 Azure Storage SAS 토큰이 컨테이너, 공유, 디렉터리, 계정 전체에 쓰기, 삭제, 목록 조회를 허용하면 표시합니다. blob 하나만 여는 토큰, 읽기 전용 토큰, 만료된 토큰은 표시하지 않습니다. |
| `upload_policy_open` | Over-permissive upload policy | `infoleak` | 브라우저가 Amazon S3, Google Cloud Storage, Alibaba OSS에 바로 올리도록 서버가 내주는 서명된 정책을 읽습니다. 어떤 객체 키든 받는 정책이면 버킷의 모든 파일을 덮어쓸 수 있으므로 High이고, 공개 객체를 HTML로 올릴 수 있으면 Low입니다. 만료된 정책과 여럿이 함께 쓰는 접두사(`uploads/`)는 표시하지 않습니다. |
| `predictable_token` | Predictable account token | `infoleak` | 추측할 수 있는 비밀번호 재설정·초대·확인 토큰을 표시합니다. 시간으로 만든 UUID(버전 1)이거나, 같은 요청에 있는 이메일 주소, 사용자 이름, ID의 MD5, SHA-1, SHA-256, Base64인 경우입니다. 필드 이름이나 경로에서 그런 토큰임이 드러나야 하므로 레코드 ID와 방문자 ID는 표시하지 않습니다. |
| `oauth_client_secret` | OAuth client secret exposed to the browser | `infoleak` | 페이지, 스크립트, 공개 설정 파일에 있는 OAuth `client_secret`과, 브라우저가 토큰 요청에 실어 보내고 서버가 받아들인 시크릿을 표시합니다. 시크릿만으로 토큰을 받는 `client_credentials` grant면 High입니다. |
| `ai_endpoints` | LLM and MCP endpoint exposure | `infoleak` | 브라우저가 LLM 시스템 프롬프트를 실어 보내는 요청(`llm_client_prompt`)과, 자격 증명 없이 도구 목록을 내주는 MCP 서버(`mcp_open_tools`)를 표시합니다. 무언가를 바꾸거나 코드를 실행하는 도구가 있으면 Medium입니다. |
| `orm_filter_param` | ORM filter operator in request parameter | `infoleak` | 서버가 받아들인 요청의 쿼리, 폼, JSON 파라미터 이름에 `username__startswith`, `q[email_cont]`, `filters[email][$contains]`, `resetToken[not]` 같은 데이터베이스 필터 연산자가 있으면 표시합니다. 이런 필터는 API가 돌려주지 않는 컬럼도 받을 수 있습니다. 비밀번호, 재설정 토큰, API 키처럼 컬럼 자체가 비밀이면 Medium이고, 나머지는 값의 일부를 비교하는 연산자만 Low로 표시합니다. OData `$filter`와 GraphQL 변수는 제외합니다. |
| `saml_weak_assertion` | SAML response weaknesses | `headers` | 응답과 assertion 모두 서명되지 않은 SAML 응답을 애플리케이션이 받아들이면 표시합니다(`saml_unsigned_assertion`, 세션 쿠키를 발급하면 High, 다음 페이지로 보내기만 하거나 첫 화면으로 보내면 Medium). SHA-1로 서명했거나 audience 또는 만료 시각이 없는 assertion도 표시합니다(`saml_weak_assertion`, Low). 암호화된 assertion은 판정하지 않습니다. |
| `client_state_unsigned` | Unsigned user state in a cookie | `cookies` | 역할, 권한, 사용자 ID를 서명 없이 일반 JSON이나 Base64 JSON으로 담은 쿠키를 표시합니다. 역할이나 권한이 있으면 Medium, 사용자 ID만 있으면 Low입니다. 서명된 쿠키, JWT, 분석·동의 스크립트의 쿠키는 제외합니다. |
| `session_not_rotated` | Session id kept across sign-in | `cookies` | 비밀번호 로그인이 성공했는데 응답이 새 세션 ID를 발급하지 않으면 표시합니다(세션 고정). `PHPSESSID`, `JSESSIONID`, `connect.sid` 같은 쿠키를 보며, 응답이 다른 로그인 쿠키를 설정하거나 토큰을 돌려주면 표시하지 않습니다. |
| `credential_to_third_party` | Credential sent to a third party | `infoleak` | 페이지가 다른 사이트로 보낸 요청에 자격 증명이 들어 있으면 표시합니다. 분석·오류 리포트 본문에 든 토큰 포함 페이지 주소, 사이트가 발급한 JWT(알려진 분석, 오류 추적, 광고, CDN 호스트로 보낸 경우만), 헤더에 든 외부 서비스의 시크릿 키가 대상입니다. 이슈는 값을 받은 호스트에 남습니다. |
| `password_value_in_form` | Password printed in a form field | `infoleak` | `<input type="password">`의 `value`에 실제 비밀번호가 있어 페이지 소스에서 읽을 수 있으면 표시합니다. 요청이 방금 보낸 값과 같으면 Low입니다. 마스킹, 템플릿 자리표시자, 안내 문구는 제외합니다. |
| `error_lists_fields` | Validation error lists fields or values | `infoleak` | 프레임워크의 검증 오류가 모델 필드나 enum 값을 나열하면 표시합니다(Jackson, Django, class-validator, yup, Zod, Joi, Pydantic, Symfony, ajv). mass assignment를 시험할 때 쓸 이름들입니다. 필드 목록이거나 역할·권한이 들어 있으면 Low, 나머지는 Info입니다. |
| `jwt_expired_accepted` | Expired JWT accepted | `headers` | 유일한 자격 증명이 10분 넘게 전에 만료된 JWT인데 2xx 응답이 그 토큰의 사용자를 돌려주면 표시합니다. 오래된 캡처를 Repeater에서 다시 보낼 때 주로 드러납니다. 토큰 갱신 엔드포인트와 캐시된 응답은 제외합니다. |

## 액티브 룰 {#active}

액티브 룰은 직접 요청을 보냅니다. 자동 파이프라인은 프로젝트 스캔 모드가 `active`나 `aggressive`일 때만 이 룰을 실행합니다. 플로우별 **Run active scan**과 `gori run probe --active`는 어느 모드에서든 실행합니다. 기본적으로 안전한 메서드(`GET` / `HEAD`)만 다시 보내고, 고유한 표면마다 한 번씩만 테스트합니다. 파라미터를 검사하는 룰은 ID만 다르고(`/users/1/orders`, `/users/2/orders`) 같은 종류의 페이지로 응답하는 경로를 한 표면으로 보고, 그중 둘을 테스트합니다. 나머지는 해당 플로우만 따로 스캔하면 테스트합니다. 네 룰은 예외입니다. `graphql_introspection_active`와 `graphql_batching`은 `POST` 엔드포인트를 `POST`로 유지하고(캡처된 본문 대신 고정된 읽기 전용 쿼리), 앞의 룰은 캡처된 `GET` 엔드포인트가 그 쿼리에 `GET`으로 답하지 않을 때도 같은 `POST`를 보냅니다. `graphql_csrf`는 아무 필드도 부르지 않는 뮤테이션을 `POST`로 보냅니다. `insecure_http_methods`는 자체 `OPTIONS`와 `TRACE`를 보냅니다.

인젝션 룰은 쿼리, 폼과 `multipart/form-data` 필드(파일 제외), JSON 본문에서 파라미터를 읽으며 중첩된 값도 포함합니다. 본문이 JSON이면 Content-Type과 관계없이 읽고, 파라미터 안에 든 JSON(`filter={"name":"x"}`)도 문자열마다 따로 검사합니다. JSON 배열은 첫 번째 요소만 봅니다. 모든 파라미터를 한 요청에서 바꾸는 룰은 JSON 숫자를 그대로 두고 중첩된 값은 두 번째 요청으로 보냅니다. 파라미터를 하나씩 확인하는 룰은 숫자도 문자열로 바꿔 검사합니다. GraphQL이나 JSON-RPC 호출 자체를 이루는 항목(`query`, `method` 등)은 캡처된 그대로 둡니다. 페이지를 비교하는 룰은 요청 하나에서 파라미터를 여섯 개까지(AGGRESSIVE 모드는 열 개) 검사합니다. 룰이 검사하는 수보다 파라미터가 많으면 페이지·표시 설정(`page`, `limit`, `lang`), 빈 값, 켜고 끄는 값(`true`, `off`), 반복된 이름의 두 번째 이후 값은 뒤로 미룹니다. 경로 조각(마지막 조각을 보는 `backend_request_injection`은 예외), 쿠키, `User-Agent`는 검사하지 않습니다. 이런 곳은 플로우를 [Fuzzer](/ko/guide/repeater-and-fuzzer/#fuzzer)로 보내 시험하세요.

스크립트, 스타일시트, 이미지, 폰트, 미디어 파일에서는 캐시 무효화용·캠페인용 파라미터(`v`, `_`, `utm_*` 등)를 검사하지 않습니다. AGGRESSIVE 모드는 예외입니다.

**비용**은 룰이 플로우 하나에 보내는 요청 수이며, Rules 서브탭이 행 옆에 보여 주는 값과 같습니다. 범위로 적힌 룰은 그때까지의 응답으로 결과가 정해지면 바로 멈춥니다. JSON 본문에 중첩된 값이 있으면 모든 파라미터를 한 요청에서 바꾸는 룰의 비용이 두 배까지 늘 수 있습니다. 한 플로우에서 같은 요청을 보내는 룰끼리는 응답을 함께 쓰므로, 실제 스캔은 합계보다 적게 보냅니다. **비고**는 기본값만으로는 실행되지 않는 룰을 표시합니다.

- **기본 비활성**: 꺼진 채 출하됩니다. 직접 켜세요([위](#managing) 참고).
- **unsafe 필요**: 룰이 보내는 프로브가 모두 안전하지 않은 메서드라, unsafe 메서드를 허용하기 전에는(팝업의 **unsafe methods** 체크, `--unsafe`, AGGRESSIVE 모드) 아무것도 만들지 않습니다.
- **OAST 필요**: 켜져 있지만, 프로젝트에 페이로드를 발급할 [OAST](/ko/guide/oast/) 리스너가 등록되기 전까지는 작동하지 않습니다. 그때까지 비용은 추정치에서 빠집니다.

| ID | 이름 | 범주 | 비용 | 비고 | 검사 내용 |
|----|------|----------|------|-------|----------------|
| `reflected_param` | Reflected parameter | `active` | 1-7 |  | 쿼리·폼·JSON 파라미터에 canary를 보내고, 인코딩되지 않고 반사되면 표시합니다(잠재적 XSS). 따옴표를 이스케이프한 JSON 응답은 Info입니다. 마크업을 넣을 수 있거나, 값을 감싼 속성·스크립트 문자열을 따옴표로 닫을 수 있으면 Medium입니다. 서버가 요청을 거절하면 숫자나 날짜처럼 형식이 정해진 값은 원래대로 두고 한 번 더 보내고, 그래도 거절되면 파라미터 세 개까지 하나씩 보냅니다. 루트 아래에 중첩된 JSON 값과, JSON 문서를 담은 파라미터 전체는 각각 별도 요청으로 보냅니다. |
| `cors_reflection` | CORS arbitrary origin | `cors` | 1-2 |  | CORS를 하는 엔드포인트에 외부 Origin으로 요청을 다시 보내고, 거절되었을 때만 유사 Origin을 보냅니다. 유사 Origin은 캡처에서 서버가 신뢰한 프런트엔드 Origin이 있으면 그것을, 없으면 대상 호스트를 품습니다(`https://<host>.gori-cors-<기본 도메인>`). 바로 그 Origin을 `Allow-Credentials: true`와 함께 돌려주면 표시합니다. 2xx는 High, 4xx/5xx는 인증된 응답을 보지 못했으므로 Medium입니다. 쓰기 요청의 preflight 캡처도 시험합니다(Medium). `If-None-Match`/`If-Modified-Since`는 빼고 보내며, `*`나 자격 증명 없는 반사는 그 자리에서 멈춥니다. ID만 다른 경로는 한 번만 시험합니다. `cors_arbitrary_origin` 또는 `cors_lookalike_origin`으로 기록됩니다. |
| `cors_null_active` | CORS null origin (active) | `cors` | 1 |  | 호스트마다 한 번, CORS를 하는 엔드포인트에 `Origin: null`로 요청을 다시 보내고 `null`을 `Allow-Credentials: true`와 함께 돌려주면 표시합니다. `cors_null_origin`으로 기록됩니다. |
| `forbidden_bypass` | Access-control bypass (IP headers) | `active` | 1-6 |  | 거부된(401/403) 요청을 위조한 클라이언트 IP 헤더(`X-Forwarded-For`, `Forwarded` 등)와 함께 재전송하고, 헤더가 없는 요청은 계속 거부되는데 헤더를 붙인 요청은 두 번 모두 2xx로 우회되고, 존재하지 않는 경로는 그 페이지를 받지 않으면 표시합니다. 사이트 전체가 거부되고 헤더를 붙이면 모든 경로가 같은 페이지를 받는 경우와, 헤더를 붙이면 리다이렉트로 응답하는 경우에는 Low로 표시합니다. |
| `nginx_alias_traversal` | NGINX alias traversal | `active` | 2-6 |  | `Last-Modified`나 `ETag`가 있는 정적 자산을 접힌 `..`(/static../static/…) 경로로 다시 가져와, 바이트 단위로 같은 응답이 오고, 상위로 이동할 수 없는 경로에는 그 응답이 오지 않으면 표시합니다. alias 디렉터리 이름이 다른 경우를 위해 `/static..`도 요청해, nginx가 디렉터리로 리다이렉트하면 표시합니다. |
| `backslash_powered` | Backslash-powered scanning | `active` | 2-54 |  | 쿼리·폼·JSON 파라미터마다 `\`와 `\\`를 덧붙여, 백슬래시 하나는 응답을 바꾸지만 둘은 그렇지 않은 파라미터를 표시합니다(서버 측 문자열 해석). 파라미터 하나에 2개가 넘는 요청은 페이지가 달라졌을 때만 보냅니다. 원래 페이지를 다시 요청하고 두 형태를 두 번 더 반복하며, 모두 캐시에 없는 URL을 씁니다. 숫자, 날짜, 토큰, 페이지에 출력된 값 자체는 차이로 보지 않습니다. |
| `backend_request_injection` | Backend request injection | `active` | 2-88 |  | 애플리케이션이 내부 서비스로 보내는 요청에 인코딩 없이 끼워 넣는 값을 찾습니다(server-side parameter pollution, secondary context). 쿼리·폼·JSON 파라미터마다 인코딩한 `&`, `#`과 `?`, 또는 `/.`을 덧붙이고, 경로 끝의 ID에는(AGGRESSIVE 모드에서는 모든 마지막 경로 조각에) `#`과 `?`를 덧붙입니다. 구분자를 붙이면 페이지가 그대로이고 그 자리에서 의미가 없는 문자를 붙이면 달라지는 일이 번갈아 세 번 반복되면 표시합니다. 읽히지 않는 파라미터에는 요청 두 개, 읽히지만 구분자에 반응하지 않으면 네 개, 반응하면 최대 13개를 보냅니다. 값이 URL이나 경로이면 건너뜁니다. 애플리케이션이 값을 직접 URL로 해석하거나 `&`에서 자르거나 그 이름의 디렉터리를 여는 경우에도 똑같이 답하므로 Repeater에서 확인하세요. |
| `sqli_error_based` | Error-based SQL and XPath injection | `active` | 2-62 |  | 쿼리·폼·JSON 파라미터마다 따옴표로 구문을 깨는 페이로드를 덧붙이고, 정상 baseline에는 없는 데이터베이스 또는 XPath 오류 서명이 프로브 응답에 나타나면 표시합니다. 데이터베이스가 값 변환을 거부했거나 연결에 실패한 오류는 구문 자체는 파싱된 것이므로 세지 않습니다. 따옴표 순서를 바꿔도 같은 오류가 나와야 보고합니다. 메시지 없이 서버 오류만 내는 파라미터에는 작은따옴표 한 개, 두 개, 세 개와 큰따옴표 한 개를 보내, 작은따옴표가 한 개와 세 개일 때만 오류가 나면 표시합니다. XPath 엔진의 오류는 같은 응답에서 `xpath_injection_error`로 기록합니다. |
| `sqli_boolean_based` | Boolean-based blind SQL injection | `active` | 2-180 |  | 파라미터마다 항상 참인 SQL 조건과 항상 거짓인 조건을 덧붙여, 참 쪽은 baseline과 같고 거짓 쪽은 달라지는 파라미터를 표시합니다(오류도 반사도 없는 블라인드 인젝션). 같은 요청에 똑같이 답하는 페이지는 행 하나가 빠진 것까지, 리다이렉트는 가리키는 곳까지 비교합니다. 요청마다 내용이 바뀌는 페이지는 상태 코드만 비교합니다. 값이 숫자이면 따옴표 없는 형태도, 텍스트이면 괄호로 묶인 함수나 목록 안과 `LIKE '%…%'` 안에서도, 따옴표에 페이지가 달라지면 모두 큰따옴표 안에서도, 정렬 필드나 정렬 방향이면 `ORDER BY` 안에서도 시험합니다. 이 둘과 열 목록, 숫자, 페이지 크기는 값 뒤에 SQL 주석을 붙인 형태로도 시험합니다. `aggressive`는 모든 값을 따옴표 없는 형태와 `LIKE` 안에서도 시험합니다. XPath 쿼리에 대한 인젝션도 같은 조건에 반응하므로 여기에 함께 보고됩니다. 로그인 요청이거나 따옴표를 붙여도 페이지가 그대로이면 `LIKE` 형태는 보내지 않습니다. 숫자 뒤의 주석도 따옴표에 페이지가 그대로이면 보내지 않습니다. 10개가 넘는 요청은 페이지가 달라졌을 때만 보냅니다. |
| `sqli_time_based` | Time-based blind SQL injection | `active` | 4-18 | 기본 비활성 | 파라미터마다 서버 측 지연(SLEEP/pg_sleep/WAITFOR)을 주입하고, baseline과 점점 늘린 두 번의 지연에 걸쳐 응답 지연 시간으로 확인한 뒤, 통한 지연을 한 번 더 반복합니다. 프로브마다 지연만큼 기다리기 때문에 기본 비활성으로 출하됩니다. |
| `graphql_introspection_active` | GraphQL introspection (active) | `infoleak` | 1-2 |  | GraphQL 엔드포인트에 introspection 쿼리를 보내 스키마가 노출되는지 확인합니다. 캡처된 `GET` 엔드포인트에는 `GET`으로 묻고, GraphQL 응답이 아니면(404, 405, 탐색기 페이지) `POST`로 한 번 더 묻습니다. |
| `graphql_batching` | GraphQL array batching (active) | `infoleak` | 1 |  | 캡처된 GraphQL `POST` 엔드포인트에 새 별칭을 붙인 `__typename` 쿼리 두 개를 JSON 배열 하나로 보내고, 서버가 각 쿼리에 따로 답하면 표시합니다. 그러면 요청 하나에 로그인이나 OTP 시도를 여러 번 실어 요청 단위 레이트리밋을 피할 수 있습니다. 배열 배치는 `GET`으로 표현할 수 없어 `GET` 엔드포인트는 검사하지 않습니다. |
| `graphql_csrf` | GraphQL CSRF | `active` | 1-5 |  | 요청에 세션 쿠키가 있고 다른 자격 증명은 없는 GraphQL 엔드포인트에, `__typename`만 묻는 뮤테이션을 다른 사이트의 페이지가 보낼 수 있는 방식으로 보냅니다. `GET`을 먼저 보내고, 이어서 폼, `text/plain`, `multipart/form-data` `POST`를 보냅니다. 서버가 실행한 첫 방식을 표시하며, `GET`은 `medium`, `POST`는 `low`입니다. API의 필드를 부르지 않는 뮤테이션이라 아무것도 바꾸지 않습니다. 캡처된 연산이 쿼리이면 같은 방식으로 한 번 더 보내고, 로그인한 사용자로 답하지 않는 서버는 표시하지 않습니다. 확인하지 못했으면 근거에 `session not checked`라고 적습니다. 브라우저가 쿠키를 실제로 보내는지는 쿠키의 SameSite 속성에 달려 있습니다. |
| `csrf_token_unchecked` | CSRF token not checked | `active` | 1-3 | unsafe 필요 | CSRF 방지 토큰이 든 캡처된 `POST`를 다른 사이트의 폼이 보내는 것처럼 다시 보냅니다. 세션 쿠키와 다른 사이트의 `Origin`·`Referer`를 싣고, 커스텀 헤더는 빼며, JSON은 `text/plain`으로 보냅니다. 토큰을 먼저 빼 보고, 다음에는 다른 값으로 바꿔 봅니다. 서버가 캡처된 응답과 똑같이 답하고(상태 코드, 리다이렉트 위치, 쿠키, 코드와 문구가 같고 ID, 시각, 생성된 값만 다름), 세션을 뺀 같은 요청에는 다르게 답하면 표시합니다. **캡처된 동작을 다시 실행하며,** 잘못된 토큰을 받으면 세션을 끊는 서버에서는 캡처된 세션도 끊깁니다. 응답이 HTML 페이지면 폼을 다시 보여 준 것일 수 있어 Low입니다. 거부했는데 같은 곳으로 리다이렉트하면 성공처럼 보이므로, 실제로 반영됐는지와 세션 쿠키의 `SameSite`를 확인하세요. 로그아웃 요청과 GraphQL 엔드포인트는 건너뜁니다. |
| `lfi_param_traversal` | Parameter path traversal | `active` | 2-11 |  | 파일 파라미터를 접힌 `..`(file=docs/../docs/a.pdf) 경로로 다시 가져와, 같은 내용이 돌아오면 표시합니다. `..`은 그대로, 퍼센트 인코딩으로, 그리고 `../`를 한 번 지우는 필터에 맞춰 겹쳐 쓴 형태로 시도합니다. 루트 위까지 올라가는 경로에도 같은 내용이 오면 제외하고, 그 경로만 따로 거절하면서 루트 아래에 머무는 같은 수의 `..`에는 답하는 서버도 제외합니다. 디렉터리를 벗어났다는 증거는 아니므로 Medium입니다. 절대 경로는 `/proc/self/root` 아래에서 다시 요청합니다. Linux에서처럼 같은 파일이 돌아오고 `/dev/null`이 빈 내용으로 돌아오면 High입니다. AGGRESSIVE는 `/etc/passwd`도 요청하며, 읽히면 Critical입니다. CSRF 값이나 타임스탬프처럼 요청마다 바뀌는 토큰은 차이로 보지 않습니다. 일반적인 숫자는 내용입니다. 숫자만 다른 두 보고서는 서로 다른 파일입니다. 검색 필드(`q`, `search`)는 값이 `/`로 시작할 때만, 일반 단어는 PHP 페이지가 include할 만한 자리(`index.php?page=about`)에서만 검사합니다. |
| `open_redirect` | Open redirect | `active` | 1-4 |  | 리다이렉트 파라미터를 외부 호스트로 바꾸고, Location이 그 호스트를 따라가거나 페이지가 `Refresh` 헤더나 `<meta http-equiv="refresh">`로 브라우저를 그 호스트로 보내면 표시합니다(3초 이상 기다리면 Low). 절대 URL, 스킴 상대 URL, 느슨한 검사를 통과하는 유사 값 순서로 시도합니다. 유사 값은 경로면 `/\host`와 `////host`, 사이트가 값 앞에 자기 주소를 붙이면 `@host`, 절대 URL이면 허용된 호스트로 시작하고 끝나는 외부 호스트입니다. 호스트 이름만 담은 파라미터에는 외부 호스트 이름만 넣습니다. |
| `host_header_injection` | Host header injection | `active` | 1 |  | 합성한 X-Forwarded-Host를 보내고, 그 값이 절대 URL의 authority로 반사되면 표시합니다. JSON이나 XML 응답에서는 캡처된 응답에 사이트 자신의 호스트가 있던 자리일 때만 셉니다. 새 쿼리 파라미터를 붙여 공유 캐시에 프로브 응답이 남지 않게 합니다. |
| `crlf_injection` | CRLF header injection | `active` | 1-7 |  | 요청 파라미터(쿼리/폼/JSON)에 인코딩된 CRLF와 헤더를 주입하고, 응답 헤더로 반사되면 표시합니다. 요청 경로를 그대로 되풀이하는 리다이렉트는 최상위 디렉터리마다 한 번 경로로 시험합니다. |
| `path_normalization_bypass` | Access-control bypass (path normalization) | `active` | 5-25 |  | 거부된(401/403) 경로를 정규화 트릭(`/admin/..;/`, 인코딩한 글자, 겹치거나 끝에 붙인 슬래시, 대문자)으로 다시 요청하고, 존재하지 않는 경로가 같은 트릭으로 받는 페이지와 다른 2xx로 우회되면 표시합니다. 이 control 요청은 트릭이 통했을 때만 보내고, 그다음 통한 트릭과 거부된 경로를 두 번씩 더 요청해 확인합니다. |
| `url_rewrite_bypass` | Access-control bypass (URL-rewrite headers) | `active` | 1-9 |  | 401/403/404로 응답한 경로를 X-Original-URL/X-Rewrite-URL에 담아 /를 요청하고, 루트와도, 존재하지 않는 경로를 담았을 때와도 다른 페이지가 2xx로 제공되면 표시합니다. 루트는 출처와 사용자별로 기억하므로, 루트만 돌려주는 경로는 대부분 두 번째부터 요청 하나로 끝납니다. |
| `ssti` | Server-side template injection | `active` | 1-12 |  | 템플릿 산술 폴리글롯(Jinja2, Twig, FreeMarker, ERB, Razor 등)을 주입하고, Mako나 Smarty처럼 폴리글롯에 페이지가 오류를 내면 `${…}`만 따로 보냅니다. 값이 평가되거나 Django·Go 템플릿이 두 표현식 모두 자체 파싱 오류로 거절하는 파라미터를 표시합니다. |
| `nextjs_middleware_bypass` | Next.js middleware bypass (CVE-2025-29927) | `active` | 1-6 |  | 미들웨어가 거절한 GET(401 또는 403, 또는 로그인 경로나 요청 경로를 되돌려 주는 리다이렉트)을 `x-middleware-subrequest`에 미들웨어 이름(`middleware`, `src/middleware` 각 다섯 번과 `pages/_middleware`)을 넣어, 캡처 그대로, 무작위 값을 넣어 차례로 다시 보냅니다. 이름을 넣은 요청이 거절 페이지가 아닌 2xx로 응답하고 그 뒤에 보낸 무작위 값은 여전히 거절되는 일이 두 번 이어지고, 존재하지 않는 경로는 같은 페이지를 받지 않으면 표시합니다. 이름을 넣어도 통과하지 못하면 요청 하나로 끝납니다. |
| `request_smuggling` | HTTP request smuggling / desync (CL.TE/TE.CL/TE.TE, 0.CL-by-Expect, CL.0, H2.CL/H2.TE) | `active` | 2-21 | 기본 비활성 · unsafe 필요 | 불완전한 CL.TE/TE.CL/TE.TE 또는 완전한 Expect: 100-continue 프레이밍 프로브(h1), 혹은 H2.CL/H2.TE 다운그레이드 프로브(h2)를 보내고, 타이밍 hang으로 프런트엔드/백엔드 디싱크를 표시합니다. CL.0과 차분 확인은 aggressive+unsafe에서 실행됩니다. 기본 비활성이며 POST 본문을 보냅니다. |
| `ssrf_oast` | Blind SSRF (out-of-band) | `active` | 1 | OAST 필요 | 쿼리, 폼, JSON의 URL 파라미터 하나를 OAST 페이로드로 향하게 하고, 서버에서 콜백이 오면 발견으로 올립니다. |
| `cmd_injection` | OS command injection | `active` | 1-12 |  | 셸 산술 폴리글롯(`;`, `\|`, 줄바꿈, 큰따옴표·작은따옴표 탈출, cmd.exe `set /a`)을 모든 파라미터에 덧붙이고, 곱이 돌아오면 피연산자를 바꿔 한 번 더 보냅니다. 두 응답 모두 그 파라미터의 카나리 사이에 각자의 곱이 나타나면 보고합니다. |
| `cmd_injection_time_based` | Time-based blind OS command injection | `active` | 3-10 | 기본 비활성 | 따옴표 없는 인자, 큰따옴표 인자, 작은따옴표 인자 어디서든 한 번만 실행되는 셸 `sleep`을 파라미터 최대 두 개에 덧붙이고, baseline 두 번과 증가하는 지연 두 번의 응답 시간으로 확인한 뒤, 통한 지연을 한 번 더 반복합니다. 일부러 기다리므로 기본값이 꺼져 있습니다. |
| `cmd_injection_oast` | Blind OS command injection (out-of-band) | `active` | 1 | OAST 필요 | 명령/진단 파라미터에 셸 브레이크아웃 OAST 페이로드를 덧붙이고, 서버의 셸에서 콜백이 오면 발견으로 올립니다. |
| `xxe_oast` | XML external entity (out-of-band) | `active` | 1 | OAST 필요 · unsafe 필요 | XML 본문에 외부 파라미터 엔티티 하나를 추가합니다. OAST 콜백이 오면 해석된 것으로 확인합니다. unsafe 옵트인이 필요합니다. |
| `rfi_oast` | Remote file inclusion (out-of-band) | `active` | 1 | OAST 필요 | 포함형 파라미터 하나를 언어 표식이 담긴 OAST 리소스로 향하게 하고, 서버에서 콜백이 오면 발견으로 올립니다. |
| `ratelimit_bypass` | Rate-limit bypass (spoofed client IP) | `active` | 1-8 |  | 레이트리밋에 걸린(429) 요청을 캡처 그대로, 이어서 위조한 클라이언트 IP 헤더와 함께 주소를 최대 네 개까지 바꿔 재전송합니다. 위조한 요청은 다시 보내도 처리되고 원래 요청은 그 앞뒤로 계속 제한되면 표시하며, 각각 두 번씩 이어서 확인합니다. 401, 404, 422도 제한을 통과한 응답이므로 처리된 것으로 봅니다(`aggressive`는 다른 호스트 이름도 함께 보내므로 404는 제외). |
| `forbidden_method_bypass` | Access-control bypass (HTTP method) | `active` | 1-14 |  | 거부된(401/403) 리소스를 메서드 대소문자 변형으로, unsafe에서는 대체 메서드와 메서드 오버라이드 헤더로도 다시 요청해 2xx로 우회되면 표시합니다. 일반 `POST`나 `PUT`만 처리되면 다른 공개 동작일 수 있어 Low이고, 오버라이드는 헤더 없는 같은 메서드가 처리되지 않을 때만 인정합니다. |
| `insecure_http_methods` | Insecure HTTP methods | `active` | 2 |  | OPTIONS와 TRACE를 보내, TRACE가 요청을 되돌려 주면 Cross-Site Tracing으로, Allow 헤더에 위험한 메서드가 있으면 그 메서드를 표시합니다. 메서드는 Low이고, REST 리소스처럼 `PUT`, `PATCH`, `DELETE`만 있으면 Info입니다. 숫자만 다른 경로(`/users/1`, `/users/2`), 한 디렉터리에 있는 같은 종류의 정적 파일, 한 디렉터리에서 `GET`에 404로 응답한 경로는 한 번만 테스트합니다. |
| `jwt_signature_not_verified` | JWT signature not verified | `active` | 2-7 |  | JWT로 인증한 요청을 서명을 훼손한 토큰과 alg:none 토큰으로 재전송합니다. 변조한 토큰이 원래 토큰과 똑같이 처리되고, 토큰을 뺀 요청과 토큰이 아닌 값을 넣은 요청은 거부되면 표시합니다. 어떤 값에도 데이터를 돌려주는 엔드포인트는 Medium이고, 토큰이 쿠키에 있으면 Low입니다. ID만 다른 경로(`/users/1`, `/users/2`, UUID)는 한 번만 테스트합니다. 쿼리 문자열의 토큰은 응답이 페이지나 이벤트 스트림이 아니라 데이터(JSON, 파일)일 때 시험합니다. |
| `jwt_key_confusion` | JWT key confusion | `active` | 1-11 |  | 요청의 JWT를 클레임은 그대로 두고 누구나 알 수 있는 키로 다시 서명합니다. 공개 키 알고리즘 토큰은 서버의 공개 키를 비밀 값으로 써서 HS256으로 서명합니다. 공개 키는 같은 오리진의 `/.well-known/jwks.json`이나 OpenID 설정의 `jwks_uri`에서 읽고, 캡처된 토큰이 그 키로 검증될 때만 씁니다. `kid`가 있는 HMAC 토큰은 `kid`를 `/dev/null`로 바꾸고 빈 키로 서명합니다. 이 토큰이 원래 토큰처럼 두 번 처리되고, 같은 토큰을 무작위 키로 서명한 것은 세 번 거절되면 표시합니다. 받아들여진 요청을 대상으로 리소스(`/api/users`)마다 한 번 검사하고, 공개 키가 없는 오리진에는 10분 동안 다시 묻지 않으며, 다른 도메인이 발급한 토큰은 건너뜁니다. |
| `nosql_operator_injection` | NoSQL operator injection | `active` | 2-54 |  | 쿼리, 폼, JSON 파라미터마다 같음 / 같지 않음 연산자 쌍(`name[$eq]` / `name[$ne]`)으로 바꿔 보냅니다. 같음 쪽은 baseline과 같고 같지 않음 쪽은 다르면 표시합니다. 파라미터 하나에 2개가 넘는 요청은 페이지가 달라졌을 때만 보냅니다. `PUT`·`PATCH`·`DELETE`와, 메서드를 이 셋으로 바꿔 부르는 `POST`는 AGGRESSIVE 모드에서만 검사합니다. 쓰기 요청의 같지 않음 연산자는 나머지 레코드를 모두 바꾸거나 지울 수 있기 때문입니다. |
| `exposed_files_active` | Exposed configuration files (active) | `infoleak` | 1-8 |  | 캡처된 요청이 어떤 메서드든 오리진마다 한 번, 자격 증명 없는 GET으로 `.git/config`, `.env`, `.DS_Store`, `server-status`, `actuator/env`, `.htpasswd`, `phpinfo.php`를 요청합니다. 각 파일은 고유 서명으로 확인하고, 무작위 경로 control과 비교합니다. `exposed_config`로 기록되며, `server-status`는 `ops_endpoint_exposed`로 기록됩니다. |
| `ops_endpoints_active` | Operations endpoints (active) | `infoleak` | 1-4 |  | 캡처된 요청이 어떤 메서드든 오리진마다 한 번, 자격 증명 없는 GET으로 `/metrics`, `/actuator`, `/debug/pprof/`를 요청합니다. 각 응답은 출력 형식으로 확인하고, 무작위 경로 control과 비교합니다. `ops_endpoint_exposed`로 기록됩니다. |
| `log4shell_oast` | Log4Shell JNDI lookup (out-of-band) | `active` | 1 | OAST 필요 | 오리진마다 한 번, OAST 호스트를 가린 JNDI lookup을 User-Agent, Referer, X-Api-Version에 넣습니다. 서버가 그 호스트를 조회하면 발견으로 올립니다. |
| `java_deserialization_oast` | Java deserialization (out-of-band) | `active` | 1 | OAST 필요 | 값이 Java 직렬화 스트림인(패시브 `serialized_object`가 알아보는 base64나 hex이고 실제로 디코딩되는) 첫 쿼리·폼·JSON 필드나 쿠키를 같은 인코딩의 URLDNS 객체 그래프로 바꿉니다. 그래프에는 OAST 호스트가 들어 있고, 서버가 역직렬화하며 그 호스트를 조회하면 발견으로 올립니다. DNS를 보는 프로바이더(interactsh, BOAST)가 필요하며, HTTP URL 프로바이더로는 계획하지 않습니다. |
| `api_docs_active` | API documentation exposed (active) | `infoleak` | 1-9 |  | 캡처된 요청이 어떤 메서드든 오리진마다 한 번, 자격 증명 없는 GET으로 `/openapi.json`, `/swagger.json`, `/v3/api-docs`, `/v2/api-docs`, `/swagger/v1/swagger.json`, `/openapi/v1.json`, `/api-json`, `/swagger/doc.json`을 요청합니다. 최상위에 OpenAPI 3 또는 Swagger 2 버전 키와 `paths` 객체가 있는 JSON 문서인지 무작위 경로 control과 비교해 확인합니다. `api_docs_exposed`로 기록됩니다. |
| `websocket_origin_active` | Cross-site WebSocket hijacking (active) | `headers` | 1-2 |  | 서버가 수락했고 쿠키가 실린 HTTP/1.1 WebSocket 핸드셰이크를 접두사·부분 문자열·점 없는 접미사 허용 목록을 통과하도록 만든 외부 Origin(`https://<host>.gori-ws-<기본 도메인>`)으로 쿠키와 함께 한 번, 쿠키 없이 한 번 다시 보냅니다. 비밀 이름의 URL 값이나 자격 증명 모양의 서브프로토콜이 실린 핸드셰이크는 건너뜁니다. 쿠키가 있는 쪽은 업그레이드되고 쿠키 없는 쪽은 분명히 거절(3xx, 또는 408/429를 뺀 4xx)되면 표시합니다. 프레임은 보내지 않습니다. `ws_cross_site_cookie`로 기록됩니다. |
| `oauth_redirect_uri` | OAuth redirect_uri not validated | `active` | 1-2 |  | 등록된 `redirect_uri`의 호스트로 리다이렉트된 인가 요청을 `redirect_uri`만 바꿔 다시 보냅니다. 호스트를 외부 호스트로, 거절되었을 때만 등록된 호스트를 품은 유사 호스트로 바꿉니다. 브라우저가 읽는 방식으로 읽은 `Location`이 그 호스트로 가면 `open_redirect`와 같은 High로 표시하고, 코드나 토큰이 함께 갔는지는 제목이 알려 줍니다. 엔드포인트와 `client_id`마다 한 번 보내며 PAR, JAR, `form_post`, unsafe 메서드를 허용하지 않은 POST는 건너뜁니다. `oauth_redirect_unchecked`로 기록됩니다. |
| `verbose_error` | Verbose error on malformed input | `infoleak` | 1 |  | 요청 하나에서 모든 쿼리, 폼, JSON 파라미터를 스칼라 대신 배열(`name[]=value`, `["value"]`)로 보냅니다. anti-CSRF 토큰은 그대로 두고, GraphQL이나 JSON-RPC 호출은 variables나 params만 바꿉니다. 캡처된 응답에 없던 서버 스택 트레이스나 프레임워크 디버그 페이지가 나오면 표시합니다. 트레이스는 4xx/5xx 응답일 때만 셉니다. 페이로드는 보내지 않습니다. |
| `sourcemap_active` | Source map served (active) | `infoleak` | 1 |  | GET에 대한 2xx JavaScript 응답에서, 스크립트가 가리키는 같은 오리진의 소스맵(가리키는 것이 없으면 `<script>.map`)을 캡처된 세션으로 요청하고 `version`, `sources` / `mappings` / `sections` 키로 버전 3 소스맵인지 확인합니다. 스크립트 디렉터리마다 한 번만 요청하고, 잘 알려진 공개 라이브러리는 건너뜁니다. |

## 커스텀 룰 {#custom}

직접 만든 매치 룰은 같은 카탈로그의 `custom` 범주에 `custom_p_7` 같은 id로 들어갑니다. 룰마다 문자열, 정규식, 명령 중 하나로 모든 캡처 플로우의 한 영역을 검사합니다. Rules 서브탭(`a`), `gori run probe rules add`, MCP `create_probe_rule` 도구로 추가합니다. 필드는 [Probe: 스캐너](/ko/guide/scanning/#probe-the-scanner)를, 명령 형태는 [프로세스 훅](/ko/guide/scripting/#process-hooks)을 보세요.
