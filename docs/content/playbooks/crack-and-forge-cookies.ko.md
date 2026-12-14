+++
title = "세션 쿠키 크랙과 위조"
description = "서명된 Flask, Rack, Django 쿠키를 읽고, 그것을 서명하는 비밀키를 복구하고, 직접 만들어 냅니다."
weight = 80

[extra]
group = "워크벤치"
+++

서명 비밀키가 노출되지 않는 한, 서버는 서명된 세션 쿠키로 클라이언트가 변조한 값을 거부할 수 있습니다. 이 플레이북에서는 캡처한 Flask, Rack, Django 쿠키를 읽고, 후보 비밀키를 대조하고, 쿠키를 서명한 비밀키를 무차별 대입으로 찾고, 원하는 클레임을 담아 쿠키를 다시 서명한 뒤, 서버가 그 위조를 받아들이는지 재생해 확인합니다. 워드리스트 실행 시간을 빼면 10분 정도 걸립니다.

**Cookie** 탭에서 이 모든 작업을 대화형으로 할 수 있습니다. 기본적으로 탭 바 밖에 있으니 <strong>`0`</strong>을 누르고 "cookie"를 입력하거나 `Ctrl-P` → **Go to Cookie**를 쓰세요([Cookie 가이드](/ko/guide/cookie/) 참고). 이 플레이북에서는 같은 엔진을 셸에서 구동하므로 모든 단계를 스크립트로 만들 수 있습니다. `gori run cookie` 서브커맨드(스토어 없는 로컬 연산으로, 쿠키는 인수나 stdin에서 받습니다)와 MCP 도구 네 개를 사용합니다.

> **시작하기 전에.** gori를 프록시로 실행해 두고, 서명된 세션 쿠키를 설정하는 응답을 캡처하세요. 이런 쿠키는 보통 로그인 응답의 `Set-Cookie` 헤더에 있습니다. 크랙 단계에는 후보 비밀키 워드리스트(한 줄에 하나)도 필요합니다. 공격 권한이 있는 호스트의 쿠키만 테스트하세요. 예시는 `api.example.com`을 대상으로 합니다.

## 1. 쿠키 디코드 {#1-decode-the-cookie}

캡처한 응답의 `Set-Cookie` 헤더에서 쿠키 값을 복사해 디코드합니다. 디코드는 키 없이도 쿠키를 **payload**, **timestamp**, **signature**로 파싱하므로, 캡처한 어떤 쿠키에도 동작합니다. gori가 프레임워크(**Flask**, **Rack**, **Django**)를 자동으로 감지하며, `--type`으로 고정할 수도 있습니다:

```bash
gori run cookie 'eyJ1c2VyIjoi...'                 # decode is the default; framework auto-detected
gori run cookie 'eyJ1c2VyIjoi...' --type flask    # force the format
```

MCP에서는 `cookie_decode` 도구입니다. 디코드는 쿠키가 *주장하는* 바를 드러낼 뿐 서명을 검사하지는 않으므로, 세션의 내용은 알 수 있지만 서버가 신뢰할지는 알 수 없습니다.

**체크포인트.** 디코드된 payload와 timestamp, signature가 출력됩니다.

## 2. 후보 비밀키로 검증 {#2-verify-against-a-candidate-secret}

짐작 가는 비밀키가 있다면(프레임워크 기본값, 재사용된 키, 소스에서 뽑은 값) 워드리스트를 쓰기 전에 확인하세요. 검증은 비밀키 하나를 쿠키의 서명에 대조합니다:

```bash
gori run cookie 'eyJ1c2VyIjoi...' --verify --secret hunter2
```

MCP에서는 `cookie_verify`입니다. 이 비밀키로 이 서명이 만들어지는지 알려 줍니다.

**체크포인트.** 후보 비밀키가 쿠키의 서명과 맞는지가 검증 결과로 나옵니다.

## 3. 비밀키 크랙 {#3-crack-the-secret}

비밀키를 모를 때는 무차별 대입합니다. 크랙은 각 후보로 쿠키를 다시 서명해 서명이 일치하는 것에서 멈추며, 후보는 줄바꿈으로 구분된 파일(`--wordlist`)이나 쉼표로 구분된 목록(`--secrets`)에서 가져옵니다:

```bash
gori run cookie 'eyJ1c2VyIjoi...' --crack --wordlist secrets.txt
gori run cookie 'eyJ1c2VyIjoi...' --crack --secrets 'dev,changeme,secret'
```

MCP에서는 `cookie_crack`입니다. 검증을 목록 전체에 걸쳐 돌리는 것이라, 워드리스트의 질이 결과를 좌우합니다. Django 쿠키라면 앱이 SHA-256과 구형 SHA-1 중 무엇으로 서명하는지 몰라도 됩니다. `--algorithm`을 비워 두면 검증과 크랙이 서명의 바이트 길이로 알고리즘을 판별합니다.

**체크포인트.** 복구된 비밀키가 출력되거나, 목록에 비밀키가 없었다는 결과가 나옵니다.

Django 쿠키가 올바른 비밀키인데도 `invalid`로 나오면 세션 쿠키일 가능성이 높습니다. 세션 쿠키는 `django.core.signing` 기본이 아니라 `--salt django.contrib.sessions.backends.signed_cookies`로 서명합니다. `gori run cookie`에서 Django 검증·크랙이 실패하면 이 힌트를 출력합니다(MCP `cookie_verify` / `cookie_crack`은 출력하지 않습니다).

## 4. 직접 위조하기 {#4-forge-your-own}

비밀키를 알아냈다면, 원하는 클레임과 유효한 서명을 담은 쿠키를 만듭니다. 위조는 payload를 비밀키로 다시 서명하며, 형태는 프레임워크에 따라 다릅니다:

```bash
gori run cookie --forge --type flask  --secret s3cret --payload '{"user":"admin"}'
gori run cookie --forge --type django --secret s3cret --payload '{"user":"admin"}' --salt <salt> --algorithm sha256
gori run cookie --forge --type rack   --secret s3cret --value <base64-marshal>
```

Flask와 Django에서 `--payload`는 서명할 세션 JSON입니다. Django는 `--salt`와 `--algorithm`(`sha256` 기본, 또는 `sha1`)도 받습니다. Rack은 `--payload` 대신 `--value`로 넘기는 불투명한 Base64 Marshal 블롭을 서명합니다. 현재 시각이 아닌 특정 시각(초 단위)을 찍으려면 `--timestamp=UNIX`를 추가하세요. MCP에서는 `cookie_forge`입니다.

위조한 쿠키를 **Repeater**로 가져가세요. 인증이 필요한 엔드포인트에서 요청의 `Cookie` 헤더로 설정하고 `Ctrl-R`로 다시 보냅니다. 서버가 위조한 세션(관리자 화면, 다른 사용자의 데이터)을 돌려주면, 내 서명을 신뢰한 것입니다.

**체크포인트.** 서버가 위조한 쿠키를 받아들여, 고른 클레임에 해당하는 인증된 응답을 돌려줍니다.

## 다음 단계 {#next-steps}

- [토큰 무작위성 평가](/ko/playbooks/grade-token-randomness/): 토큰이 서명되지 않았다면 예측 가능한지 시험하기
- [CLI Reference](/ko/reference/cli/#run-cookie): `--salt`, `--algorithm`, `--timestamp`를 포함한 `gori run cookie`의 모든 플래그
- [JWT 공격](/ko/playbooks/attack-a-jwt/): 서명된 JSON Web Token을 같은 방식으로 다루는 워크플로우
