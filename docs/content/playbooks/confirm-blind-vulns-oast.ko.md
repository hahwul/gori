+++
title = "OAST로 블라인드 취약점 확인"
description = "어떤 버그는 응답에 절대 드러나지 않습니다. 서버가 나에게 연결하게 만들어 증명하고, 그 콜백을 잡으세요."
weight = 100

[extra]
group = "워크벤치"
+++

블라인드 SSRF, 블라인드 XXE, 원격 파일 포함, 대역 외(out-of-band) 인젝션은 응답에 드러나지 않습니다. 대상이 *다른* 서버에 접속하게 만듭니다. **OAST**는 그 서버를 제공합니다. gori가 리스너에 묶인 페이로드 URL을 발급하고, 그 URL을 요청에 심으면, 대상이 그 주소로 보내는 모든 DNS·HTTP 콜백이 증거로 쓸 수 있는 히트로 기록됩니다. 이 플레이북에서는 확인 과정 하나를 처음부터 끝까지 진행하며, 10분 정도 걸립니다.

> **시작하기 전에.** 먼저 [엔게이지먼트 준비](/ko/playbooks/set-up-an-engagement/)를 마치고, 후보 인젝션 지점을 하나 준비하세요. 서버가 URL을 가져오거나 원격 파일을 포함하거나 호스트명을 해석하게 만들 수 있는 파라미터, 헤더, 필드입니다. 콜백은 공개 인터랙션 서버로 가고 그 서버가 메타데이터를 보게 되므로, OAST는 테스트 권한이 있는 시스템에만 실행하고, 민감한 작업에는 가급적 self-hosted 프로바이더를 쓰세요.

## 1. 리스너를 시작하고 페이로드 받기 {#1-start-a-listener-and-grab-a-payload}

**OAST** 탭(기본적으로 탭 바 밖에 있으니 <strong>`0`</strong>을 누르고 "oast"를 입력하거나 `Ctrl-P` → **Go to OAST**)을 열고 `Ctrl-R`(또는 `Space` `r`, **Start listening**)을 눌러 리스닝을 시작합니다. gori가 선택한 프로바이더에 등록하고 폴링을 시작합니다. 새 프로젝트에는 프로바이더가 없으니 먼저 **Providers** 서브탭에서 하나를 추가하세요(`a`, 공개 `interactsh`가 미리 채워져 있습니다). 그런 다음 `g`(get payload)를 눌러 **payload**를 발급받아 복사합니다. payload는 이 세션 동안 나만 쓰는 고유한 호스트명/URL입니다. `Ctrl-R`을 건너뛰었다면 `g`가 리스너도 시작합니다.

리스너를 스크립트나 에이전트 루프에서 쓰려면 헤드리스로 실행하세요:

```bash
gori run oast listen         # 임시: 등록이 프로세스와 함께 사라짐
gori run oast listen --save  # …프로젝트 세션으로 저장
```

옵션 없는 `listen`은 저장소를 쓰지 않아 등록이 프로세스와 함께 사라지므로, 몇 시간 뒤에 콜백이 올 때는 페이로드가 더 이상 해석되지 않습니다. `--save`를 주면 등록을 프로젝트에 기록합니다. 기록한 세션은 `gori run oast list`에 나오고, 이후 프로세스에서 `gori run oast resume ID`로 이어받고, `gori run oast release ID`로 정리합니다. MCP에서는 `oast_start`의 `persist: true`가 같은 스위치이고, 목록·재개·해제는 `list_oast_sessions`, `oast_resume`, `oast_release`입니다. TUI의 `Ctrl-R`은 세션을 저장합니다. `Shift-R`(`Space` `R`, **Resume listener…**)로 재개합니다.

**체크포인트.** OAST 탭에 활성 payload URL이 보이고, **Callbacks** 표는 아직 비어 있습니다.

## 2. 페이로드 심기 {#2-plant-the-payload}

그 payload URL을 대상이 역참조할 만한 곳에 넣습니다. 후보 요청을 **Repeater**(History에서 `Ctrl-R`)나 **Fuzzer**(`Shift-I`)로 보낸 뒤, `Space` `O`(**Insert OAST payload**)로 URL을 커서 위치에 삽입합니다. 서버 측 페치나 원격 포함을 유발할 만한 곳이라면 어디든 심으세요. URL 파라미터, 파일·페이지·템플릿 필드, `Host`나 `X-Forwarded-For` 헤더, XXE용 XML 엔티티, 웹훅 필드 등입니다. 요청을 전송합니다.

**체크포인트.** 페이로드를 실은 요청이 대상에 도달했습니다. 여기서 응답은 평범해도 괜찮습니다. 중요한 것은 *서버*가 그다음 대역 밖에서 하는 일입니다.

## 3. 콜백 지켜보기 {#3-watch-for-a-callback}

다시 **OAST** 탭으로 오면, 대상 인프라가 이름을 해석하거나 다시 연결하면서 콜백이 **Callbacks** 표에 나타납니다. 각각 프로토콜(`dns` / `http` / `smtp`), 소스 IP, 타임스탬프, 어느 페이로드가 발동했는지 알려 주는 하위 식별자를 담습니다. `Ctrl-X`는 폴링을 멈추지만 등록은 유지하므로, 이미 심어 둔 페이로드는 계속 해석됩니다. `Shift-R`로 나중에 재개하면, 자리를 비운 동안 프로바이더가 버퍼링해 둔 콜백을 받아 옵니다.

<figure class="tui-shot">
  <img src="/images/tui/oast.svg" alt="interactsh 페이로드에 대한 복호화된 히트 네 건의 Callbacks 표가 있는 gori OAST 탭으로, DNS A 조회 두 건과 HTTP GET 요청 두 건이 각각 소스 IP와 목적지로서의 페이로드와 함께 나열된 모습" width="1206" height="520">
  <figcaption><strong>OAST</strong> 탭은 페이로드를 등록하고, 대상이 그리로 보내는 모든 DNS·HTTP·SMTP 콜백을 복호화하고 타임스탬프를 붙여 나열합니다.</figcaption>
</figure>

> 콜백은 대상이 닿을 이유가 없던 서버에 도달했다는 증거입니다. 콜백이 없다고 안전하다는 증거는 **아닙니다**(이그레스가 필터링될 수 있습니다). 이 경로가 조용했다는 뜻일 뿐입니다. 콜백이 없다는 이유만으로 후보를 닫지 마세요.

**체크포인트.** **Callbacks** 표에 2단계에서 심은 페이로드와 맞는 행이 최소 하나 있습니다.

## 4. 히트를 Issue로 바꾸기 {#4-turn-a-hit-into-an-issue}

콜백은 이 도구가 만들어 내는 가장 강한 증거이므로 기록하세요. 히트를 선택하고 `Shift-F`(또는 `Space` → **Add issue**)를 눌러 **Issue**로 등록합니다. 프로토콜과 소스가 미리 채워지고, 원본 인터랙션이 notes에 들어갑니다. 심각도는 **HIGH**로 시작합니다. 확정 전에 `Tab`으로 severity 행으로 옮겨 `←` / `→`로 등급을 다시 매깁니다.

**체크포인트.** 확인된 콜백이 원본 인터랙션을 notes에 담은 Issue로 **Issues** 탭에 기록됩니다.

## 다음 단계 {#next-steps}

- [분류와 리포트](/ko/playbooks/triage-and-report/): 확인된 이슈를 산출물로 만들기
- [OAST](/ko/guide/oast/): 프로바이더, 리스너 재개, interactsh self-hosting
- [CLI Reference](/ko/reference/cli/#run-oast): 모든 `gori run oast` 플래그와 저장된 프로바이더를 다루는 하위 명령
