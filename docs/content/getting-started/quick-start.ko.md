+++
title = "gori 빠른 시작"
description = "직접 따라 하는 튜토리얼입니다. CA를 신뢰하고, 실제 요청을 캡처해 살펴본 뒤 Repeater에서 재전송합니다."
weight = 20
+++

이 페이지는 처음부터 끝까지 따라 하는 튜토리얼입니다. 갓 설치한 상태에서 시작해 HTTPS 요청을 캡처하고, 살펴보고, **Repeater**로 보내 편집한 뒤 재전송합니다. 모두 터미널 안에서 합니다. 10분 정도 걸립니다.

각 단계는 **체크포인트**로 끝납니다. 다음으로 넘어가기 전에 보여야 하는 상태입니다. 화면이 다르다면 거기서 멈추고 바로잡으세요.

> **시작하기 전에.** [gori를 설치](/ko/getting-started/installation/)하고 브라우저를 준비하세요. 자신의 브라우징을 캡처하므로, 테스트 권한이 있는 사이트(자신의 앱, 스테이징 서버, 또는 의도적으로 취약하게 만든 연습용 타깃)를 고르세요. 정확한 결과가 필요한 부분에서는 안정적인 일회용 타깃인 `example.com`을 사용합니다.

## 1. gori 시작하기 {#1-start-gori}

하위 명령 없이 실행하면 프로젝트 선택 화면이 열립니다. 프로젝트를 열면 프록시가 시작됩니다:

```bash
gori
```

첫 실행 시 짧은 [설정 마법사](#first-run-wizard)(테마와 Miss Ring 마스코트, 기본 포트가 사용 중이면 전역 바인드도)가 실행되고, 이어서 [가이드 UI 투어](#guided-ui-tour)를 제안합니다. 제안의 기본 선택은 **Skip**입니다. 거기서 투어를 고르거나 나중에 팔레트에서 실행하면 됩니다. 이 페이지는 같은 내용을 실제 트래픽으로 다룹니다.

프로젝트 선택 화면에서 **New project**를 고르고 이름을 입력한 뒤 `Enter`를 누르세요. 첫 프로젝트는 바로 열립니다. 이후 프로젝트는 `Enter`가 선택 사항인 설명과 태그로 넘어가므로 모두 세 번 누르고, 첫 프로젝트에서도 `↓`로 그 칸에 갈 수 있습니다. 태그 칸에서는 `,`나 `Enter`로 태그를 추가하고, `Tab`으로 다른 프로젝트에서 이미 쓰는 태그를 완성합니다. 선택 화면 검색창에 `#태그`를 입력하면 그 태그가 붙은 프로젝트를 찾습니다. 첫 실행에서 가이드 투어를 마치면 이 화면으로 돌아옵니다.

<figure class="tui-shot">
  <img src="/images/tui/new-project.svg" alt="이름에 storefront를 입력하고 설명과 태그는 비워 둔 새 프로젝트 화면" width="891" height="430" loading="lazy" decoding="async">
  <figcaption>하단에 <strong>Enter:Create</strong>가 보이면 이름만 입력해도 첫 프로젝트를 만들 수 있습니다.</figcaption>
</figure>

토큰, 호스트, 엔드포인트 등을 어느 프로젝트에서 캡처했는지 찾으려면 프로젝트 선택 화면에서 `Ctrl-F`를 누르고 입력하세요. gori가 모든 프로젝트의 플로우를 호스트와 경로로 검색하고, 세 글자 이상 입력하면 본문 텍스트로도 검색한 뒤 결과를 프로젝트별로 보여 줍니다. `Enter`를 누르면 그 플로우의 상세 화면이 펼쳐진 채로 해당 프로젝트가 열립니다. `Esc`는 아직 진행 중인 검색을 멈추고, 검색이 끝난 뒤에는 검색 창을 닫습니다.

기본적으로 프록시는 `127.0.0.1:8070`에서 수신합니다. 한 번만 재정의하려면(프로젝트에 바인드가 설정되어 있으면 그쪽이 우선합니다):

```bash
gori --listen 0.0.0.0 --port 8080
```

**체크포인트.** 프로젝트 세션이 **History** 탭에서 열렸습니다. 탭 바에 Project, Target, History, …가, 상단 바에 프록시 주소 `127.0.0.1:8070`이 보입니다.

## 2. CA 신뢰 후 첫 플로우 캡처 {#2-trust-the-ca-and-capture-your-first-flow}

HTTPS를 읽으려면 클라이언트가 gori의 루트 인증서(첫 실행 시 `~/.gori/ca` 아래에 생성됨)를 신뢰해야 합니다. 가장 쉬운 방법은 사전 신뢰된 브라우저입니다.

### Option A: 사전 신뢰된 브라우저 열기 (권장) {#option-a-open-a-pre-trusted-browser-recommended}

TUI 안에서:

1. `Ctrl-P`를 눌러 **커맨드 팔레트**를 엽니다.
2. `proxy browser`를 입력하고 **Open browser**를 실행합니다.
3. 설치된 브라우저(Chrome, Chromium, Brave, Edge, Firefox, …)를 고릅니다.

gori는 실행 중인 프록시를 통해 HTTP와 HTTPS 요청을 보냅니다. 프록시가 꺼져 있다면 프로젝트의 캡처를 담당하는 창에서 캡처를 시작한 뒤 다시 시도하세요. 새 브라우저 창에서 `https://example.com`을 열고 테스트할 사이트를 방문하세요.

gori는 `~/.gori/browser/` 아래에 쿠키와 로그인 상태를 저장합니다. **Open browser**와 `gori run browser`는 브라우저, 프록시 호스트와 포트, CA가 같을 때 같은 프로필을 사용합니다. 하나라도 바뀌면 별도 프로필을 엽니다. 이전 버전의 프로필은 디스크에 그대로 남으며, 업그레이드 후 처음 열 때 다시 로그인해야 할 수 있습니다.

> **Firefox 참고.** CA 자동 신뢰에는 `PATH`에 있는 `certutil`(NSS)이 필요합니다. 없으면 gori가 프록시는 설정하지만 Firefox가 CA를 신뢰하지 않아 HTTPS 사이트에서 보안 경고가 뜹니다. 먼저 설치하고(macOS는 `brew install nss`, Debian/Ubuntu는 `apt install libnss3-tools`, Fedora는 `dnf install nss-tools`) 브라우저를 다시 열거나, 같은 창에서 직접 신뢰 등록하세요. `about:preferences#privacy`를 열고 **인증서 보기**, **인증기관** 탭으로 가서 `gori ca`가 출력한 파일을 **가져오기** 하면 됩니다.

### Option B: 클라이언트를 직접 지정하기 {#option-b-point-any-client-yourself}

CA 경로를 출력하고 그 파일을 시스템 또는 브라우저 신뢰 저장소에 **신뢰된 루트 CA**로 가져오세요:

```bash
gori ca
```

그런 다음 클라이언트가 `127.0.0.1:8070`을 HTTP **및** HTTPS 프록시로 사용하도록 설정하세요. 다른 터미널에서 간단히 동작을 확인합니다:

```bash
curl -x http://127.0.0.1:8070 https://example.com
```

gori는 필요할 때 루트로 호스트별 리프 인증서를 발급하므로, 루트만 한 번 신뢰하면 됩니다.

커맨드라인 도구를 쓸 때는 `gori run shell`(또는 팔레트의 **Open shell**)로 셸을 엽니다. 이 셸에서는 OS 설정을 건드리지 않아도 curl, git, Python, Go, Node 트래픽이 실행 중인 gori를 거치고 gori의 CA를 신뢰합니다. `gori run shell -- curl https://example.com`은 명령 하나만 그렇게 실행합니다. [`gori run shell`](/ko/reference/cli/#run-shell)을 참고하세요.

> gori의 개인 키는 `0600` 권한으로 기록되며 이 머신 밖으로 나가지 않습니다. 이전의 모든 신뢰를 무효화하려 할 때만 팔레트(**Regenerate CA certificate**)에서 교체하세요.

### Option C: 휴대폰이나 태블릿에 CA 설치하기 {#option-c-install-the-ca-on-a-phone-or-tablet}

휴대폰은 파일 시스템에서 CA를 읽을 수 없으므로, gori가 네트워크로 제공합니다.

1. 기기가 접근할 수 있도록 프록시를 바인딩하고 머신의 LAN IP를 확인하세요:

   ```bash
   gori --listen 0.0.0.0 --port 8070
   ```

2. 기기에서 WiFi의 HTTP **및** HTTPS 프록시를 `<LAN-IP>:8070`으로 설정합니다.
3. 그 기기의 브라우저에서 <strong>`http://gori.proxy/`</strong>로 접속합니다(`http://gori/`도 됩니다).
4. 인증서를 내려받아 신뢰 등록합니다. iOS는 두 단계입니다. 프로파일을 설치한 뒤 **설정 → 일반 → 정보 → 인증서 신뢰 설정**에서 활성화하세요. Android는 **설정 → 보안 → 암호화 및 인증 정보 → 인증서 설치 → CA 인증서**에서 설치합니다.

`gori.proxy`는 gori가 스스로 응답하는 예약된 이름입니다. 프록시를 설정한 뒤에만 동작하며 네트워크로 나가지 않습니다. 프록시를 설정하기 전이라면 `http://<LAN-IP>:8070/`으로 접속해도 같은 페이지가 나옵니다.

### Option D: adb로 Android 에뮬레이터 설정하기 {#option-d-set-up-an-android-emulator-over-adb}

`adb`가 `PATH`에 있고(또는 `ANDROID_HOME`이 설정되어 있고) 에뮬레이터가 실행 중이거나 USB 디버깅을 켠 기기가 연결되어 있으면 gori가 설정을 대신합니다. 프록시는 loopback에 그대로 있고, 기기의 트래픽은 `adb reverse`로 전달됩니다.

```bash
gori run android setup --dry-run   # adb 명령을 먼저 출력
gori run android setup --system    # Play Store 없는 에뮬레이터, 또는 루팅된 기기
gori run android undo              # 프록시와 포트 매핑 해제
```

`--system`은 root 권한으로 gori의 루트 인증서를 시스템 저장소에 넣으므로, 앱은 network security config 없이도 신뢰합니다. 기기를 재부팅하면 사라집니다. root가 필요하며 Android 14+(API 34)는 아직 지원하지 않습니다. 기본값인 `--user`는 인증서를 `/sdcard/Download/gori-ca.crt`에 올리고 보안 설정을 열어 **CA 인증서**로 설치하게 합니다. API 24 이상을 대상으로 하는 앱은 network security config에서 허용해야만 사용자 CA를 신뢰합니다. TUI에서는 팔레트의 **Set up Android device**가 같은 단계를 실행합니다. [`gori run android`](/ko/reference/cli/#run-android)를 참고하세요.

**체크포인트.** **History**로 전환하세요(`3`). 행이 하나 이상 보여야 합니다. `200` 상태의 `GET https://example.com/` 요청입니다. History가 비어 있다면 트래픽이 gori에 닿지 않고 있습니다. 프록시 설정(Option B)을 다시 확인하거나 **Open browser**(Option A)를 사용하세요.

## 3. 두 가지 탐색 표면 익히기 {#3-learn-the-two-discovery-surfaces}

탭별 단축키를 외울 필요는 없습니다. 키 두 개면 모든 동작을 찾을 수 있습니다.

| 표면 | 키 | 용도 |
|---------|-----|----------------|
| **space 메뉴** | `Space` | 지금 있는 패널(History 행, 플로우 상세, Repeater 편집기, …)에서 가장 자주 하는 동작, 동작마다 글자 하나 |
| **커맨드 팔레트** | `Ctrl-P` | 모든 동작을 이름을 입력해 찾기: 그 패널의 동작이 먼저, 이어서 설정이나 **Open browser** 같은 앱 전역 동작 |

둘 다 동작 옆에 단축키를 보여주므로, 열어 보는 것만으로도 키를 익힐 수 있습니다. 방금 캡처한 플로우로 바로 해 보세요.

1. **History**에서 `↓`로 플로우를 고른 뒤 `Space`를 누릅니다. 행 왼쪽 글자는 그 행을 실행하고, 오른쪽 키(**Send to Repeater** 옆의 `^R`)는 메뉴 없이 같은 일을 합니다. `>` <strong>Send flow to…</strong>처럼 `›`가 붙은 행은 두 번째 카드를 열고, `Esc`는 한 단계 뒤로 갑니다. 메뉴가 닫힐 때까지 `Esc`를 누르세요.
2. `Ctrl-P`를 누르고 `send`를 입력합니다. History의 동작이 `THIS TAB` 아래 먼저 나오고, 각 동작을 실행하는 키나 메뉴 경로가 함께 보입니다(`Space → > → c`는 `Space`, `>`, `c` 순서). `Esc`를 누릅니다.

<figure class="tui-shot">
  <img src="/images/tui/command-palette.svg" alt="History에서 send를 검색한 커맨드 팔레트. THIS TAB 아래 결과 다섯 개 중 Repeater에는 Ctrl+R, Comparer에는 Space → &gt; → c가 표시됩니다." width="1206" height="520">
  <figcaption>History에서 <kbd>Ctrl-P</kbd>를 누르고 <code>send</code>를 입력하세요. 오른쪽 열에서 각 동작의 단축키나 메뉴 경로를 확인할 수 있습니다.</figcaption>
</figure>

[space 메뉴와 팔레트](/ko/guide/space-menu-and-palette/)에서 `Z` **Display…**, `P` **Protocol…** 카드와 팔레트에만 있는 동작까지 자세히 다룹니다.

전역 토글 세 가지:

| 키 | 동작 |
|-----|--------|
| `c` | **캡처** 토글(끄면 프록시가 리스닝을 멈추고 아무것도 기록하지 않음) |
| `i` | **인터셉트** 토글(일치하는 요청을 잡아 forward / drop / edit) |
| `s` | **스코프 렌즈** 토글(뷰를 스코프 내 트래픽으로 필터) |

## 4. TUI 이동하기 {#4-move-around-the-tui}

gori의 화면은 한 줄로 늘어선 탭입니다. 기본 순서는 Project → Target → **History** → Intercept → Repeater → Fuzzer → … 로 시작합니다.

| 키 | 동작 |
|-----|--------|
| `[` / `]` | 이전 / 다음 탭 |
| `1`-`9` | N번째 표시된 탭으로 이동(기본값에서 History는 `3`) |
| `Enter` / `↓` | 탭 바에서 탭 본문으로 진입 |
| `Esc` | 포커스를 탭 바 쪽으로 되돌림 |
| `Tab` / `Shift-Tab` | 탭 바와 패널 사이로 포커스 이동 |

마우스는 활성화하면(Preferences → **Editor & Keys** → **Mouse**) 동작합니다. 탭을 클릭하고, 행을 클릭해 선택하고, 한 번 더 클릭해 엽니다. `?`를 누르면 키 치트시트가 팝업으로 열리고, 지금 있는 탭의 섹션부터 보여줍니다.

## 5. History에서 플로우 읽기 {#5-read-a-flow-in-history}

History가 활성화되어 있는지 확인하세요(`3`). 모든 요청/응답은 *플로우*입니다. 플로우에는 시작 줄, 헤더, 본문(기본값으로 앞 2 MiB까지 저장)이 담기고, 해당하면 HTTP/2 또는 HTTP/3 프레임, WebSocket 메시지, 디코드된 JWT / SAML / GraphQL도 함께 담깁니다.

이 예제에서는 HTTP/1.1이나 HTTP/2가 보입니다. 기본 포워드 프록시는 TCP를 사용하고 [HTTP/3(QUIC)](/ko/reference/capabilities/#protocols-and-operations)은 UDP를 사용하기 때문입니다.

<figure class="tui-shot">
  <img src="/images/tui/history.svg" alt="시간, 메서드, 프로토콜, 호스트, 경로, 상태, 유형, 크기, 소요 시간 열로 캡처된 HTTP 플로우를 나열하는 gori History 탭" width="1206" height="520" loading="lazy" decoding="async">
  <figcaption><strong>History</strong> 탭: 메서드, 상태, 크기, 타이밍이 담긴 모든 캡처 플로우를 쿼리 언어로 필터할 수 있습니다.</figcaption>
</figure>

다음을 하나씩 해 보세요:

| 키 | 동작 |
|-----|--------|
| `↑` / `↓` (또는 `j` / `k`) | 선택 이동 |
| `Enter` | 요청/응답 상세 열기 |
| `/` | [쿼리 언어](/ko/reference/query-language/)로 필터 |
| `Shift+B` | 최신 플로우로 이동하고 Follow 켜기 |
| `Space` `Z` `f` | Follow(최신 따라가기) 켜기 또는 끄기 |
| `y` | 선택한 플로우 복사 |

`/`를 누르고 필터를 입력한 뒤 `Enter`를 누르세요:

```text
host:example.com
```

History가 그 호스트로 좁혀집니다. 필터를 지우면(`/`, 지우기, `Enter`) 다시 전체가 보입니다. 나중에 시도해 볼 몇 가지:

```text
status:5xx
method:POST body:password
```

이제 `example.com` 플로우를 선택하고 `Enter`를 누르세요. 상세 화면에서는 `↑` / `↓`로 스크롤하고 `y`로 복사하며, hex / whitespace / pretty 본문은 `Ctrl-X` / `b` / `p`로 토글합니다. `Esc`로 목록에 돌아옵니다.

**체크포인트.** History를 호스트 하나로 필터하고, 플로우를 열어 요청과 응답을 읽을 수 있습니다.

## 6. Repeater로 보내 재전송하기 (핵심 루프) {#6-send-it-to-repeater-and-re-send-the-core-loop}

작업 시간 대부분은 이 루프에서 보냅니다. 캡처한 요청을 가져와 무언가를 바꾸고, 다시 보내고, 비교합니다.

1. **History**에서 `example.com` 플로우를 선택합니다.
2. `Ctrl-R`을 누릅니다. gori가 플로우를 **Repeater** 탭으로 복사하고 그쪽으로 전환합니다.
3. 요청 패널에서 `Enter` 또는 `i`를 눌러 편집합니다(INS 모드). 작은 것 하나를 바꿔 보세요. 예를 들어 헤더 한 줄을 추가합니다:
   ```http
   X-Gori-Test: 1
   ```
4. `Esc`로 편집 모드를 벗어난 뒤 `Ctrl-R`로 **전송**합니다.

   편집 중에 복사할 때, `Shift`+화살표는 두 모드에서 똑같이 선택하지만 복사 키는 다릅니다. READ에서는 `y`입니다. INS에서 `y`는 리터럴 문자라 선택 위에 입력하면 선택을 덮어쓰므로 `Ctrl-Y`를 쓰세요. `Esc`로 INS를 나와도 선택이 유지되므로 `Esc` 뒤 `y`도 됩니다. 키 입력이 선택을 덮어썼다면 `Ctrl-Z` 한 번으로 되돌립니다.
5. 응답과 타이밍, 이전 응답 대비 diff가 오른쪽에 나타납니다. `Tab`으로 target → request → response를 순회합니다.

<figure class="tui-shot">
  <img src="/images/tui/repeater.svg" alt="Repeater 왼쪽에 X-Gori-Test 헤더를 추가한 example.com HTTP/2 요청이 있고 오른쪽에 200 응답과 HTML 본문이 보입니다." width="1206" height="520" loading="lazy" decoding="async">
  <figcaption><strong>Repeater</strong> 왼쪽에서 요청을 편집하고 <kbd>Ctrl-R</kbd>로 전송하세요. 오른쪽에 응답과 소요 시간이 표시됩니다.</figcaption>
</figure>

**체크포인트.** Repeater 상태 줄에 `sent → 200 in … ms` 같은 문구가 보이고, `Ctrl-R`로 원하는 만큼 재전송할 수 있습니다.

## 7. 다음으로 갈 곳 {#7-where-to-go-next}

[Playbooks](/ko/playbooks/)는 스코프·매핑·인터셉트·퍼징·리포트를 한 번에 하나씩 체크포인트와 함께 끝까지 안내합니다. 아래는 다음 단계 몇 가지이며, 각각 [가이드](/ko/guide/)에서 깊이 다룹니다:

- **파라미터 퍼징.** 플로우를 선택하고 `Shift-I`로 **Fuzzer**에 보낸 뒤, 위치를 표시하고(`Ctrl-A`가 흔한 파라미터를 자동 표시), 워드리스트를 붙이고 `Ctrl-R`로 실행합니다. [Repeater & Fuzzer](/ko/guide/repeater-and-fuzzer/)를 보세요.
- **오가는 도중에 잡아 편집하기.** `i`를 눌러 일치하는 요청을 잡아 두고, 계속 진행되기 전에 forward, drop, 또는 수정합니다. [Proxy & History](/ko/guide/proxy/#intercept)를 보세요.
- **찾은 것 추적하기.** 보고할 가치가 있는 것은 `Shift-F`로 **Issue**로 만들고, 둘러보는 동안 **Probe** 탭에서 패시브 결과를 읽으세요. [Scanning & Issues](/ko/guide/scanning/)를 보세요.

## Day-1 키 맵 {#day-1-key-map}

| 키 | 위치 | 동작 |
|-----|--------|--------|
| `Space` | 포커스된 패널 | space 메뉴: 이 패널의 동작, 동작마다 글자 하나 |
| `Ctrl-P` | 어디서나 | 커맨드 팔레트: 아무 동작이나 이름으로 찾기 |
| `?` | 어디서나 | Help: 키 목록 팝업, 지금 탭의 섹션부터 |
| `Ctrl-,` | 어디서나 | Preferences(모든 설정을 담은 모달 하나) |
| `c` / `i` / `s` | 어디서나 | 캡처 / 인터셉트 / 스코프 렌즈 |
| `[` `]` · `1`-`9` | 어디서나 | 탭 전환 |
| `/` | History | 쿼리 언어 필터 |
| `Enter` | History | 플로우 상세 열기 |
| `Ctrl-R` | History | → Repeater |
| `Shift-I` | History | → Fuzzer |
| `>` | History | Send flow to…로 아무 도구에나 보내기(`>` `c` → Comparer) |
| `Ctrl-R` | Repeater / Fuzzer | 요청 전송 / 퍼즈 실행 |
| `Esc` | 대부분의 곳 | 한 단계 뒤로 |

## 첫 실행 마법사 {#first-run-wizard}

가이드 설정(전역 프록시 바인드 기본값, 테마, 그다음 Miss Ring)을 언제든 다시 실행할 수 있습니다:

```bash
gori wizard
```

첫 실행에서는 기본 주소(`127.0.0.1:8070`)를 쓸 수 있으면 마법사가 테마 스텝에서 시작하고, `Shift-Tab`으로 바인드 스텝에 돌아갈 수 있습니다. `gori wizard`는 항상 바인드 스텝에서 시작합니다. 수신 IP의 기본값 `127.0.0.1`은 이 컴퓨터에서만 접속할 수 있고, `0.0.0.0`을 고르면 다른 기기에서도 접속할 수 있습니다. 첫 `Enter`는 IP에서 포트로 이동하고 다음 `Enter`는 계속 진행합니다. 이 값은 `settings.json`의 공유 기본값이 됩니다. 프로젝트별 주소는 Project 탭에서 따로 고정할 수 있습니다. 포트가 이미 사용 중이면 `Enter`를 한 번 더 눌러 그대로 유지할 수 있습니다. `Esc`를 두 번 누르면 마법사를 건너뜁니다.

<figure class="tui-shot">
  <img src="/images/tui/wizard-companion.svg" alt="설정 마법사에서 Show Miss Ring을 선택한 모습. 오른쪽에 미리보기가 있고 Motion은 lively로 설정되어 있습니다." width="882" height="394" loading="lazy" decoding="async">
  <figcaption><strong>Show Miss Ring</strong>을 고르면 <strong>Motion</strong>이 나타납니다. 다음 단계로 넘어가기 전에 <code>←</code>와 <code>→</code>로 움직임을 바꿔 보세요.</figcaption>
</figure>

마지막 **Review** 스텝은 선택한 값을 요약하고, 현재 [에디터 키셋](/ko/guide/hotkeys/#editor-keysets)과 바꾸는 곳을 알려 줍니다(마법사는 키셋을 바꾸지 않습니다). 편집할 수 있는 행은 **Shortcuts** 하나입니다. `←`/`→`로 gori 내장 키 조합 패밀리(`^P` `^N` `^W` `^1-9`)의 모디파이어를 `Ctrl`과 `Option (⌥)` 사이에서 전환합니다. Option을 고르면 Ctrl은 그대로 두고 `⌥` 별칭을 추가합니다. 터미널이나 멀티플렉서가 Ctrl 형태를 전달하지 않을 때 쓰세요. macOS의 Option-as-Meta 요구사항은 [커맨드 모디파이어](/ko/guide/hotkeys/#command-modifier)를 참고하세요.

## 가이드 UI 투어 {#guided-ui-tour}

목업 UI로 진행하는 안내입니다. 탭/패널 이동, space 메뉴(두 번째 카드 포함), 커맨드 팔레트 검색, READ/INS 편집 모드를 차례로 익힌 뒤 트래픽으로 넘어갑니다. 트래픽에서는 클라이언트를 어디로 향하게 하고 CA를 어떻게 신뢰시키는지, 캡처 스위치, 인터셉트를 다룹니다. 실제 프록시 세션 없이 안전하게 실행할 수 있습니다. 각 레슨은 짧은 데모를 보여 주고 실제 키를 눌러 보게 합니다. 앞의 네 가지 동작은 실습 샌드박스에서 직접 해 보고, 투어는 도움말과 종료 방법, 첫 세션 체크리스트로 끝납니다. 목업 메뉴는 재지정한 키를 포함해 설치된 gori와 같은 글자와 키를 씁니다.

```bash
gori tutorial
```

<figure class="tui-shot">
  <img src="/images/tui/tutorial.svg" alt="탭과 패널 이동, space 메뉴, 커맨드 팔레트, 편집, 트래픽 캡처를 소개하는 가이드 투어 첫 화면" width="1206" height="538" loading="lazy" decoding="async">
  <figcaption>가이드 투어는 탭과 패널, space 메뉴, 팔레트, READ / INS 편집 모드를 안내합니다. 각 키를 눌러 본 뒤, 안전한 샌드박스에서 네 가지를 모두 연습하세요.</figcaption>
</figure>

이 투어는 첫 실행 마법사의 마지막에도 제안되며, 세션 안에서는 팔레트 명령 **Guided tour**(`Ctrl-P`)로 열 수 있습니다. 마지막 카드는 투어를 마치면 프로젝트 선택 화면, `--db` 세션, 셸, 현재 세션 중 어디로 이어지는지 안내합니다.

## 다음 단계 {#next-steps}

- [설정](/ko/getting-started/configuration/): 저장소 구조, 네트워크 설정, CA
- [Proxy & History](/ko/guide/proxy/): 캡처, 인터셉트, 스코프, 가져오기, match & replace
- [Repeater & Fuzzer](/ko/guide/repeater-and-fuzzer/): 테스트 워크벤치와 env 토큰
- [Query Language](/ko/reference/query-language/): 전체 필터 문법
- [space 메뉴와 팔레트](/ko/guide/space-menu-and-palette/): 키를 외우지 않고 모든 동작 찾기
- [Hotkeys](/ko/guide/hotkeys/): 위의 키 조합을 원하는 대로 재지정
