+++
title = "JWT 공격"
description = "JSON Web Token을 디코드하고, 클레임을 변조하고, 서버가 실제로 서명을 검증하는지 시험합니다."
weight = 70

[extra]
group = "워크벤치"
+++

이 플레이북에서는 캡처한 요청에서 토큰을 꺼내 클레임을 읽고, 하나를 바꿔 다시 서명한 뒤, 대표적인 검증 우회 페이로드(alg:none, 약한 비밀키 추측, 헤더 인젝션)를 보내 서버가 어느 것을 받아들이는지 확인합니다. 10분 정도 걸립니다.

> **시작하기 전에.** 테스트 권한이 있는 호스트의 프로젝트와 스코프를 준비하고([엔게이지먼트 준비](/ko/playbooks/set-up-an-engagement/)), JWT를 담은 플로우를 캡처하세요. JWT는 보통 `Authorization: Bearer eyJ…` 헤더에 있습니다. 예시는 `api.example.com`을 대상으로 합니다.

## 1. JWT 탭으로 토큰 보내기 {#1-send-a-token-to-the-jwt-tab}

**JWT** 탭은 기본적으로 바 밖에 있습니다. <strong>`0`</strong>을 누르고 "jwt"를 입력하거나 `Ctrl-P` → **Go to JWT**를 쓰세요. 토큰을 자주 다룬다면 **Settings → Appearance → Tabs**에서 아홉 슬롯 중 하나를 내주면 됩니다. 토큰을 찾으려면 캡처한 플로우를 **History**에서 열고, 요청 상세에서 `Bearer ` 뒤의 토큰 텍스트를 선택한 뒤 `Space` `S`(**Send selection to…**) → `j` **JWT**를 누르세요. 그러면 새 JWT 서브탭이 시드되고, Decode 렌즈에서 토큰이 **header**, **payload**, **signature**로 라이브 디코드됩니다.

디코드는 토큰이 *주장하는* 바를 보여 줄 뿐 서명을 검사하지는 않으므로, 깔끔하게 디코드된다고 해서 서버가 신뢰하는 토큰이라는 뜻은 아닙니다. 이 플레이북의 나머지 단계에서 서버가 서명을 검증하는지 확인합니다.

<figure class="tui-shot">
  <img src="/images/tui/jwt.svg" alt="디코드된 HS256 토큰이 있는 gori JWT 탭: →ENCODE 렌즈 칩 아래의 INPUT 토큰, 디코드된 header JSON, VERIFIED를 표시하는 KEY 카드, 그리고 alg=none 대소문자 변형과 서명 제거를 포함한 생성된 페이로드의 ATTACKS 목록" width="1206" height="520">
  <figcaption><strong>JWT</strong> 탭은 토큰을 라이브로 디코드하고(header, payload, signature) 바로 보낼 수 있는 공격 페이로드(alg:none, weak-secret, header injection)를 나열합니다.</figcaption>
</figure>

**체크포인트.** JWT 탭에 토큰의 header와 payload가 JSON으로, 그 아래에 signature가 보입니다.

## 2. 클레임 변조 {#2-tamper-a-claim}

`Ctrl-T`로 Encode 렌즈로 전환하거나, `Space` → **Load decoded claims**로 디코드된 토큰을 Encode 편집기로 불러오세요. **PAYLOAD** JSON을 편집합니다. `role`을 올리거나 `sub`를 바꾸거나 `exp`를 늘리세요. `Ctrl-A`로 알고리즘을 고릅니다(HMAC 계열 → `RS`/`PS`/`ES`의 256/384/512 → `EdDSA` → `none` 순환). HMAC 알고리즘이면 **SECRET**을 넣고, 비대칭 알고리즘이면 **KEY** 카드에 PEM 개인키 경로를 지정하세요. 다시 서명된 토큰이 OUTPUT에 라이브로 나타납니다. `y`로 복사하세요.

같은 클레임 편집을 헤드리스로도 할 수 있으며, 토큰은 인수나 stdin에서 받습니다. `--set KEY=VALUE`는 클레임 하나를 패치하고(반복 가능), `--payload`는 클레임 전체를 교체합니다:

```bash
gori run jwt eyJhbGci... --encode --set role=admin --secret s3cret       # 클레임 하나를 올림
gori run jwt eyJhbGci... --encode --payload '{"sub":"1","admin":true}' --secret s3cret
```

`--set` 값은 가능하면 JSON으로 파싱하므로 `admin=true`는 불리언, `role=admin`은 문자열입니다. MCP에서도 `jwt_encode`가 같은 `set` / `payload` 편집을 받습니다.

토큰이 `ES256` / `RS256` / `EdDSA`이고 서명 키가 있다면 `--key`로 넘기세요(PEM 본문 또는 경로). 디코드가 하지 않는 서명 검증은 `--verify`가 합니다:

```bash
gori run jwt eyJhbGci... --encode --alg ES256 --key ./private.pem --set role=admin
gori run jwt eyJhbGci... --verify --key ./public.pem                # verified: yes | no (exit 0 | 1)
```

**체크포인트.** OUTPUT에, 편집한 클레임을 담아 고른 알고리즘과 비밀키로 다시 서명한 토큰이 있습니다.

캡처한 토큰이 HMAC을 쓰고 비밀키를 모른다면 재서명 전에 워드리스트를 시도하세요. Decode 렌즈의 **KEY** 카드에서 `Enter`를 누르고 목록을 고르면 됩니다. CLI에서는 이렇게 합니다:

```bash
gori run jwt "$TOKEN" --crack --wordlist secrets.txt --json
# 또는: --crack --secrets 'first,second' --wordlist saved-list-name
```

찾으면 `secret`과 `tried`를 반환하고, 없으면 `found:false`와 시도 횟수를 반환합니다(종료 코드 1). 찾은 비밀키를 2단계에 사용하세요. MCP에서는 `jwt_crack`에 `token`, `wordlist`와/또는 `secrets` 배열을 넘깁니다. 오프라인으로 HS256/HS384/HS512만 지원합니다. 찾은 키가 캡처 토큰을 서명한다는 뜻이며, 서버가 변조 토큰을 받아들이는지는 재전송으로 확인합니다.

## 3. 공격 프리셋 실행 {#3-run-the-attack-presets}

비밀키를 아는 경우는 드무니, gori가 우회 시도를 생성하게 하세요. Decode 렌즈의 디코드된 부분 아래에 토큰으로 만든 **공격 페이로드** 목록이 있으며, 항목을 선택할 수 있습니다:

| 공격 | 무엇을 시험하는가 |
|--------|---------------|
| **alg:none** | 서명을 제거하고 `alg`를 `none`으로 설정합니다(`None` / `NONE` 대소문자 변형 포함). 서명 없는 토큰을 받아들이는 서버를 잡습니다. |
| **Weak secret** | 흔한 약한 HMAC 비밀키 목록으로 다시 서명합니다. 추측 가능한 서명 키를 잡습니다. |
| **Header injection** | `kid`, `jku`, `x5u`, `jwk` 헤더 파라미터를 조작합니다. 공격자가 제공한 키 자료를 신뢰하는 서버를 잡습니다. |
| **Algorithm confusion** | 서버의 공개키가 필요합니다. `RS`/`PS`/`ES` 토큰을 `HS256`으로 낮추고 공개키 바이트 자체를 HMAC 키로 씁니다. 토큰의 `alg`로 분기하면서 검증 키를 재사용하는 서버를 잡습니다. |

같은 세트를 헤드리스로 생성합니다:

```bash
gori run jwt eyJhbGci... --attacks
gori run jwt eyJhbGci... --attacks --key ./server-public.pem   # ...algorithm confusion까지
```

생성된 세트를 쓰는 대신 헤더 주입 토큰을 직접 만들려면(`kid`가 파일을 가리키게 하거나 `jku`/`jwk`를 내가 통제하는 키 자료로 설정하는 경우) `--encode`에서 `--set-header FIELD=VALUE`(반복 가능)나 `--header JSON`으로 헤더를 편집하세요. `alg`는 이때도 `--alg`로 정합니다:

```bash
gori run jwt eyJhbGci... --encode --set-header kid=../../dev/null --secret ''   # 빈 키 kid 경로 조작
gori run jwt --encode --header '{"jku":"https://you/jwks.json"}' --payload '{"sub":"admin"}' --alg RS256 --key ./yours.pem
```

공개키는 대상이 공개하는 것이면 무엇이든 됩니다. JWKS의 `x5c` 인증서도 순수 `PUBLIC KEY` 블록과 똑같이 동작하며, gori가 어느 쪽이든 서버가 들고 있을 SPKI PEM으로 변환합니다.

MCP에서는 `jwt_attacks` 도구가 같은 키를 `public_key`로 받아 같은 목록을 반환합니다. `jwt_decode` / `jwt_verify` / `jwt_encode`는 1·2단계를 담당합니다. 직접 만든 헤더는 `jwt_encode`의 `header`에 헤더 JSON 전체로 넘깁니다. 필드 단위의 `--set-header`에 해당하는 인자는 없습니다. 모두 `--read-only`에서도 쓸 수 있는 읽기 도구로, 네트워크를 건드리지 않고 아무것도 쓰지 않습니다. 다만 `key` / `public_key`를 경로로 주면 디스크에서 파일을 읽습니다.

세그먼트가 셋이 아니라 다섯인 **암호화된** 토큰은 JWE이며, 위 내용은 적용되지 않습니다. 조작할 클레임 세그먼트도 제거할 서명도 없으므로, gori는 보호 헤더(`alg`, `enc`, `kid`)를 보여주고 페이로드는 생성하지 않습니다.

**체크포인트.** ATTACKS 목록에 바로 보낼 수 있는 토큰 변형이 채워져 있습니다.

## 4. 재생하고 확인하기 {#4-replay-and-confirm}

위조 토큰이 통하는지는 서버에 보내 봐야 알 수 있습니다. 2단계에서 변조한 토큰이나 3단계의 프리셋 중에서 페이로드를 하나 고르세요. `y`로 복사한 뒤 캡처한 요청을 **Repeater**에서 열어 `Authorization` 헤더에 붙여 넣고 `Ctrl-R`로 다시 보냅니다. 상태 코드를 잘못된 토큰에 엔드포인트가 반환해야 할 값과 비교하세요:

- `401` 또는 `403`이면 서버가 서명을 검증해 위조를 거부한 것입니다.
- 거부될 것으로 예상한 요청에 `200`이 나오면 서명을 검증하지 *않고* 위조 토큰을 받아들인 것입니다.

**체크포인트.** 받아들여진 위조(성공 상태)와 거부된 위조(`401` / `403`)를 구분할 수 있고, 서버가 통과시킨 프리셋이 있다면 어느 것인지 압니다.

## 다음 단계 {#next-steps}

- [세션 쿠키 크랙과 위조](/ko/playbooks/crack-and-forge-cookies/): 서명된 세션 쿠키에 쓰는 같은 읽기-변조-재생 루프
- [JWT](/ko/guide/jwt/): 두 렌즈, 재서명, 모든 공격을 깊이 있게
- [CLI Reference](/ko/reference/cli/#run-jwt): `gori run jwt`의 모든 옵션
