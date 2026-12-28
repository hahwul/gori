+++
title = "TUI 설정"
description = "Settings에서 gori의 설정을 찾고 변경하는 방법을 설명합니다."
weight = 90

[extra]
group = "커스터마이즈"
shot = "preferences"
+++

프로젝트를 고를 때도, 작업 중에도 **Settings**에서 gori의 설정을 변경할 수 있습니다.

## Settings 열기 {#opening-preferences}

| 여는 방법 | 처음 표시되는 화면 |
|-----------|-----------|
| 어디서나 `Ctrl-,` | 설정 그룹 목록 |
| 상단 바의 `⚙` | `Ctrl-,`와 동일 |
| `Ctrl-P` → **Settings: …** 항목 | 선택한 항목의 설정 화면 |

프로젝트를 연 뒤 커맨드 팔레트에서 **Settings** 또는 이전 이름인 `Preferences`를 검색하세요. `keys`로 **Settings: Key Behavior**를, `hotkeys`로 **Settings: Key Bindings**를 찾을 수 있습니다. 두 섹션 모두 **Editor & Keys**에 있습니다.

`Ctrl-,`로 Settings를 열고 바로 입력하면 모든 그룹을 검색합니다. 항목을 편집하는 중에는 오른쪽 위의 **Search**를 클릭하거나 `Ctrl-F`를 누르세요. 텍스트 입력 칸 밖에서는 `/`로도 검색할 수 있습니다.

설정 이름, 그룹, 선택지, 설명에서 검색어를 찾습니다. 결과는 한 줄에 하나씩 표시되며 선택한 항목의 설명은 하단에서 확인할 수 있습니다. 예를 들어 `gutter`를 입력하면 **Line numbers**를 찾을 수 있습니다. `↑`와 `↓`로 결과를 선택한 뒤 `↵`로 해당 항목에 이동하거나 `Esc`로 원래 위치로 돌아가세요. 어느 쪽이든 저장하지 않은 변경 사항은 유지됩니다.

## 이동하기 {#moving-around}

모달 위쪽에는 그룹 스트립(여섯 개 그룹)이 있고, 그 아래에 포커스된 그룹의 섹션이 놓입니다. `Ctrl-,`로 열면 스트립에서 시작하고, 팔레트로 바로 들어가면 필드에서 시작합니다.

<figure class="tui-shot">
  <img src="/images/tui/preferences.svg" alt="Settings 상단에서 Appearance를 선택해 아래에 Theme과 Display 섹션이 보이는 모습" width="1206" height="520" loading="lazy" decoding="async">
  <figcaption><strong>Appearance</strong>에서 <code>↓</code>를 누르면 <strong>Theme</strong>으로, 한 번 더 누르면 <strong>Display</strong>의 첫 항목으로 이동합니다.</figcaption>
</figure>

| 키 | 동작 |
|----|------|
| `←` / `→` | 그룹 전환(스트립에 포커스가 있을 때) |
| `↓` / `↵` | 스트립에서 필드로 내려가기 |
| `↑` / `↓` | 필드 이동. 첫 필드에서 `↑`는 스트립으로 돌아갑니다 |
| `↵` | 현재 섹션 저장, 또는 섹션의 편집기 열기 |
| `Ctrl-R` | 포커스한 섹션을 기본값으로 되돌리기 |
| `Esc` | 닫기. 저장하지 않은 편집이 있으면 첫 번째는 경고하고, 두 번째에 버림 |

편집 내용은 작업 사본에 쌓입니다. `↵`를 누르기 전에는 아무것도 기록되지 않고, `Esc`를 두 번 누르면 버립니다(첫 번째는 저장하지 않은 섹션을 알려줍니다). 저장은 재시작 없이 즉시 적용됩니다.

필드 행에서 `Ctrl-R`은 해당 섹션의 기본값을 작업 사본에 되돌려 놓으며, 저장하려면 `↵`가 필요합니다. **오프너** 행에는 작업 사본이 없으므로 확인을 물은 뒤 바로 기록합니다. 탭 바, 테마, 단축키를 이렇게 되돌릴 수 있습니다. **Env**, **User-Agents**, **Host overrides**는 직접 입력한 항목을 담으므로, 그곳의 `Ctrl-R`은 항목을 비우지 않고 그렇다고 알려 줍니다. 이 항목은 아래의 공장 초기화로 지우며, 지우기 전에 경고가 나옵니다.

## 전역 설정과 프로젝트 설정 {#global-and-project-settings}

프로젝트를 연 뒤 편집기 상단의 `global`과 `project` 표시로 변경 범위를 확인하세요.

| 전역 편집기 | 프로젝트 편집기 | 적용되는 값 |
|---|---|---|
| **Variables → Env** | **Project → Env** | 같은 키가 있으면 프로젝트 값이 우선합니다. 프로젝트 항목을 지우면 같은 키의 전역값이 있을 때 다시 적용됩니다. |
| **Network → Host overrides** | **Project → Hosts** | 같은 호스트 이름이 있으면 프로젝트 항목이 우선합니다. 이 항목을 지워도 전역 목록은 그대로 남습니다. |
| **Variables → Prefix** | — | 자체 변수가 있는 프로젝트를 포함해 모든 프로젝트의 접두사가 바뀝니다. |

**Project → Settings**에서 행을 선택하면 저장된 값의 출처가 보입니다. **inherits global**은 전역 기본값이 바뀌면 함께 바뀝니다. **project override**는 이 프로젝트에 따로 저장한 값으로, 해제하면 다시 전역값을 따릅니다. **project only**에는 상속할 전역값이 없습니다. 해제하려면 필드를 비우고 `Enter`를 누르세요. Bind IP, Bind Port, 두 타임아웃, 캡처 한도가 전역값으로 돌아갑니다. 아직 적용하지 않은 수정이 있으면 카드 테두리에 `● unsaved`가 표시됩니다.

## 필드 종류 {#field-types}

| 종류 | 편집 방법 |
|------|-----------|
| **텍스트** | 필드에 입력(바인드 주소, 에디터 명령, 스테이터스라인 명령) |
| **토글** | `Space`, `←`, `→`로 on/off 전환 |
| **선택지** | `←` / `→`로 순환 |
| **오프너** | `↵`로 해당 섹션의 전용 편집기 열기 |

오프너는 한 줄짜리 필드로는 부족한 섹션에 쓰입니다. 테마 목록, 탭 바, 환경 변수, 단축키, 키셋 연습장(Keyset playground), 호스트네임 오버라이드, User-Agent 목록이 여기에 해당합니다.

## 섹션 {#the-sections}

### General {#general}

| 섹션 | 필드 |
|------|------|
| **General** | Clipboard (OSC 52), Confirm before quit, Update check, History retention (flows), Record Repeater sends |
| **Notifications** | Bell on result, Toast on result, Retention (count) |
| **Statusline** | Statusline on/off, Command, Interval (s), Timeout (s) |
| **Reset** | 액션: 모든 설정을 공장 기본값으로 되돌리기 |

알림은 Miner, Fuzzer, Probe, Discover의 백그라운드 결과에서 발생합니다. [Statusline](/ko/guide/statusline/)은 셸 명령을 일정 간격으로 실행해 stdout을 맨 아래 줄에 표시합니다. 명령은 라이브 세션을 설명하는 [JSON 컨텍스트](/ko/guide/statusline/#context)를 stdin으로 받으며, 그대로 붙여 넣을 수 있는 [프리셋](/ko/guide/statusline/#presets)도 있습니다.

**Reset**은 한 섹션이 아니라 파일 전체입니다. `↵`(또는 `Ctrl-P` → **Settings: Reset**)로 확인을 거치면 `settings.json`이 갓 설치한 상태로 돌아가고, 테마·키맵·탭 바·목록과 미리보기 설정·프록시 바인드까지 즉시 반영됩니다. 같은 파일에 들어 있는 데이터도 함께 사라집니다. 전역 env 값, 호스트네임 오버라이드, 전역 OAST 프로바이더, 저장한 디코더 체인, 전역 Rewriter·Colormarker·Probe 규칙, 저장한 뷰, 리댁션 프로필, 업스트림 규칙, 아웃바운드 TLS 설정, 추가 리스너, User-Agent 목록이 그렇습니다. MCP 권한은 모든 묶음이 켜진 상태로, MCP features는 모든 탭이 켜진 상태로, Channel delivery는 꺼진 상태로 돌아갑니다. 프로젝트와 캡처, 프로젝트가 고정한 바인드와 env는 그대로 남습니다.

초기화 뒤에도 두 가지가 남습니다. 리댁션 태그의 키는 버리면 이미 쓴 산출물의 자리표시자가 모두 깨지므로 유지됩니다. 전역 규칙 id 카운터도 유지됩니다. 프로젝트는 전역 Rewriter·Colormarker 규칙을 id로 오버라이드할 수 있고, 그 오버라이드는 설정 초기화가 열지 않는 프로젝트 DB에 남습니다. 새 규칙이 옛 오버라이드가 가리키는 id를 다시 쓰면 안 되므로, 카운터는 계속 올라가고 `settings.json`에는 카운터 값을 기록하는 규칙 없는 블록이 남습니다.

### Appearance {#appearance}

| 섹션 | 필드 |
|------|------|
| **Theme** | 오프너: 테마 선택기(내장 테마와 직접 만든 테마) |
| **Display** | *lists:* History list order, History list time, History Req/Res preview, Probe finding preview, Issues preview, Sitemap expand depth · *message panes:* Default detail pane, Line numbers, Wrap long lines, Preview body limit (KiB) · *window:* Tab numbers, Tab bar slots, Resource meter, Terminal title, [Picker wallpaper](/ko/guide/wallpapers/) |
| **Tabs** | 구분선 위의 탭에 순서대로 번호가 붙습니다. `⇧K`와 `⇧J`로 탭 순서를 바꾸고 `Space`로 구분선 반대편으로 옮깁니다. **Tab bar slots**가 켜져 있고 9칸이 모두 찼다면 `⇧K`로 마지막 탭을 교체하세요. `0`으로 전체 탭 목록을 열 수 있습니다. |
| **Companion** | Companion (Miss Ring), Placement, Motion, Notices, Agent replies |

**Tabs**에서 도구를 선택하고 `→`를 누르면 **Sidebar**, `←`를 누르면 기본값인 **Tabs**가 됩니다. `Enter`로 저장하세요. 상단 탭 순서를 바꾸거나 탭을 구분선 아래로 옮겨도 도구별 설정이 유지됩니다. 창이 작아지면 일시적으로 가로 탭을 표시합니다.

사이드바에 포커스가 있을 때 `↑`/`↓` 또는 `k`/`j`로 서브탭을 전환합니다. `→` 또는 `Enter`로 본문에 들어가고 `←`로 상단 탭에 돌아갑니다. 마우스 휠은 사이드바에 포커스가 있을 때만 서브탭을 전환합니다. 긴 목록에서는 스크롤바를 클릭하거나 드래그해 이동할 수 있습니다. Rewriter에서는 기존처럼 `Tab`과 `Shift+Tab`으로 전환합니다.

서브탭 필터를 입력할 때는 `Enter`로 적용하거나 `Esc`로 지운 뒤 본문을 클릭하세요. 상단 탭을 클릭하면 입력 중인 필터가 지워집니다. Project의 Hosts나 Env에서 행을 수정했다면 `Enter`로 저장하거나 `Esc`로 취소한 뒤 다른 서브탭으로 이동하세요.

<figure class="tui-shot">
  <img src="/images/tui/tab-bar.svg" alt="탭 바 편집기에서 아홉 칸이 모두 찬 상태. 9번은 Notes이고 구분선 바로 아래의 Miner가 선택되어 있습니다." width="1206" height="520" loading="lazy" decoding="async">
  <figcaption>번호가 붙는 탭은 구분선 위에 있습니다. 이 상태에서 <code>Shift+K</code>를 누르면 Miner가 9번에 들어가고 Notes는 구분선 아래로 이동합니다.</figcaption>
</figure>

Theme 행은 현재 테마를 인라인으로 미리 보여줍니다. 이름과 팔레트 스와치가 함께 표시됩니다. [테마 가이드](/ko/guide/themes/)를 참고하세요.

Companion은 기본값이 on입니다. **Companion → off**는 Miss Ring을 끕니다. 그보다 약한 선택지로, Motion `still`은 Miss Ring이 스스로 시작하는 다시 그리기를 전부 없애고 얼굴만 남기며, Placement `bar`는 Miss Ring을 늘 상태 줄에 둡니다. `body`에서도 아무것도 가리지 않습니다. 탭이 그 구석에 무언가를 그리거나 터미널이 100×30보다 작으면 스스로 상태 줄로 자리를 옮깁니다. 금빛 고리 마스코트 Miss Ring은 처음 나타나는 프레임에서 인사를 건네고, 이후 스스로 눈을 깜빡이고 윙크하며 백그라운드 작업 결과에 반응합니다. 90초간 아무 입력이 없으면 잠들어 애니메이션을 멈춥니다. 25초에 한 번쯤은 일곱 가지 idle 제스처 중 하나를 무작위로 꺼내기도 합니다. 하품, 미소, 실눈, 뚱한 표정, 알겠다는 듯 바뀌는 궁금한 표정, 눈을 깜빡여 털어 내는 작은 콧방귀, 눈을 가늘게 뜬 "흠"입니다. 표정은 눈만큼 눈썹도 만듭니다. 편안하게 열린 얼굴에서는 두 속눈썹이 함께 올라가고, 찌푸린 얼굴에서는 뒤집히며, 갸웃하는 얼굴에서는 한 번에 하나씩 올라갑니다. 반응은 두 단계로 나뉩니다. 결과가 도착하면 정점을 찍고(활짝 웃거나, 긴장하거나, 움찔하거나), 1.5초 뒤에 더 차분한 표정으로 가라앉아 반응이 끝날 때까지 머뭅니다. Motion을 `calm`으로 두면 눈 깜빡임 주기가 절반이 되고 제스처는 꺼집니다. SSH나 배터리 환경용입니다. `still`은 깜빡임까지 꺼서 Miss Ring이 스스로 움직이거나 다시 그리는 일이 없습니다. 잠든 상태처럼 비용이 들지 않으면서 90초를 기다릴 필요가 없어, asciinema 녹화나 스크린 리더, 공유 tmux 팬에 맞습니다. 반응은 세 모드 모두에서 남습니다. `still`은 그중 움직임인 부분, 즉 오류에 움찔하는 동작만 끄고 표정은 유지합니다. 백그라운드 작업이 도는 동안(fuzz, discover, mine, 전송 중인 repeater) 배지 칸에서 점이 위아래로 움직입니다. 상태 줄의 활동 스피너와 같은 카운터로 움직이므로 박자가 맞습니다. `body` 배치에서는 활동 칩이 화면 밖에 있으므로, 작업이 아직 돌고 있다는 표시는 이 점뿐입니다. 반응이 이 표시보다 우선하므로 작업 도중 실패는 여전히 `×`로 나타납니다. 작업이 도는 동안에는 잠들지 않으며, 에이전트가 MCP로 시작한 작업도 Miss Ring을 깨웁니다. 세션에서 Miss Ring이 먼저 꺼내는 말은 이 인사뿐이고, gori 실행당 한 번 나옵니다. Notices를 끄면 아무 말도 하지 않습니다.

프로젝트 선택 화면에도 Miss Ring이 서 있습니다. 카드 옆 우하단 구석입니다. 인사는 gori 실행당 한 번, 처음 나타난 화면에서 나옵니다. 릴리스당 한 번 뜨는 **update available** 알림도 선택 화면에서 Miss Ring이 전합니다. 먼저 인사를 건네고, 한 박자 뒤에 새 버전이 나왔다는 사실과 설치 방법을 알려줍니다. 말하는 방식은 세션과 같습니다. 머리 위 말풍선이 뜨고, 말하는 몇 초 동안 카드 오른쪽 가장자리 위로 떠 있습니다. 카드 옆에 앉힐 수 없을 만큼 좁은 터미널에서는 나타나지 않으며, 알림도 Companion이 꺼져 있을 때처럼 가운데 정렬된 한 줄로 돌아갑니다.

독립 실행 화면 두 곳에도 Miss Ring이 나옵니다. **설정 마법사**에는 COMPANION 단계가 있습니다. 켜기/끄기 선택과 모션 옆에 정지 이미지가 놓이므로, 처음 실행하는 사용자가 Miss Ring을 만나기 전에 원하는지 먼저 정할 수 있습니다. 마칠 때까지 아무것도 기록되지 않으므로 Esc로 빠져나가면 설정은 원래대로 남습니다. **가이드 투어**(`gori tutorial`)는 Miss Ring이 안내에 참여하는 유일한 곳입니다. 카드 오른쪽에 서서 탭 전환, 팔레트 열기, 액션 메뉴, INS 모드를 각각 한 번씩 해낼 때마다 확인해 주고, 마지막에 인사하고 물러납니다. 투어 카드가 옆에서 원래 폭을 유지할 수 있을 때(대략 94칸 이상)에만 서 있고, 말풍선도 카드 밖에 들어갈 때만 띄우므로, 80칸 터미널에서는 Companion을 끈 것과 같이 그려집니다. 수업 내용은 카드에 있고 Miss Ring은 반응만 하므로, Notices를 끄면 격려만 사라지고 투어 내용은 모두 남습니다.

Placement는 *세션에서의* 비용을 결정합니다 (선택 화면에는 자리가 하나뿐입니다). `body`는 탭 본문 우하단이 비어 있는 동안 그 자리에 8&times;3 스프라이트를 두고 결과를 말풍선으로 알립니다. 목록이나 패널이 그 구석을 채우면 상태 줄로 옮겼다가 비면 돌아옵니다. `bar`는 상태 줄 맨 오른쪽, 시계보다 더 바깥에 여덟 칸짜리 칩을 둡니다. 고리의 위아래를 뺀 얼굴과 기분 배지가 들어갑니다. 아무것도 가리지 않고, 대사가 상태 줄의 텍스트 슬롯으로 나가므로 말풍선도 없습니다. 이 배지 덕분에 칩에서도 반응을 읽을 수 있습니다. 배지가 없으면 칩은 오류를 금색이 조금 붉어지는 것으로만 알리게 되는데, 색이 바랜 터미널에서는 그 차이가 거의 보이지 않습니다. 어떤 표정에서도 폭이 같으므로, 눈을 깜빡여도 시계나 CPU/MEM 표시가 밀리지 않습니다. 그 슬롯은 메시지를 하나만 담으므로, 토스트와 Miss Ring의 알림 중 더 최신인 쪽이 표시됩니다. Notices는 어느 쪽이든 하단 상태바 토스트와 독립적으로 동작합니다. 두 배치 모두에서 Miss Ring을 클릭하면 알림 목록이 열리고, 방금 말한 줄이 그 목록의 가장 최신 항목입니다.

**Agent replies**는 에이전트가 MCP `reply_to_operator` 도구로 보낸 말을 Miss Ring이 얼마나 오래 들고 있을지 정합니다. 기본값 `hold`에서는 답장이 다음 키 입력이나 클릭까지 말풍선(`bar`에서는 상태 줄)에 남습니다. 그 뒤에 도착한 작업 결과는 표정만 바꾸고 대사는 바꾸지 못하며, 더 새 답장만 그 자리를 차지합니다. 답장이 도착할 때 이미 누르던 키로는 답장이 지워지지 않습니다. 다른 알림처럼 몇 초는 떠 있습니다. `timed`는 답장도 다른 알림처럼 그 몇 초 뒤에 내립니다. 어느 쪽이든 열려 있는 창의 알림이고 우편함이 아닙니다. 프로젝트에 gori TUI가 열려 있지 않을 때 온 답장은 하나씩 다시 띄우지 않습니다. 다음에 여는 창이 노트 하나로 요약해 같은 방식으로 들고 있으며, 에이전트도 그 사실을 전달받습니다.

### Editor & Keys {#editor-keys}

| 섹션 | 필드 |
|------|------|
| **Editor** | External editor, Markdown highlight, Pretty-print bodies |
| **Key Behavior** | Command modifier, Editor keyset, Keyset playground(오프너) |
| **Key Bindings** | 오프너: 단축키 재지정, OS 기본 프로파일 선택 |
| **Mouse** | Mouse, Drag release |

**External editor**는 편집 가능한 필드에서 `^E`가 여는 프로그램입니다. 비워 두면 `$VISUAL` / `$EDITOR` / `vi`(Windows에서는 `notepad`) 순으로 넘어갑니다. 경로에 공백이 있으면 따옴표로 감싸세요. Windows에서 흔한 경우입니다: `"C:\Program Files\Notepad++\notepad++.exe" -multiInst`. Windows에서는 `.exe` 자체를 지정해야 합니다. gori는 VS Code의 `code` 같은 `.cmd` 런처를 실행하지 못합니다.

**Mouse**는 포인터 전반을 다룹니다. 끄면 클릭·휠·드래그가 터미널로 돌아가므로 터미널 고유의 텍스트 선택을 다시 쓸 수 있습니다. **Drag release**는 텍스트 패널 위에서 드래그를 놓았을 때 무엇을 할지 정합니다. `select only`는 선택 영역만 남기고 복사 키(READ에서는 `y`, 입력 중에는 `^Y`)를 기다립니다. gori의 원래 동작입니다. `select + copy`는 놓는 순간 클립보드에도 넣습니다. 터미널의 기본 선택(primary selection)과 같습니다. 그냥 클릭하면 선택되는 것이 없으므로 `select + copy`에서도 아무것도 복사되지 않습니다. 이 모드는 드래그가 만든 영역에만 작동하고 복사 키와 같은 경로로 복사하므로, 토스트 문구와 탭별 "복사"의 의미는 어느 모드에서나 같습니다.

**Key Behavior**는 gori 내장 키 조합 패밀리(`^P` `^N` `^W` `^1-9`)를 어떤 모디파이어로 열지 고릅니다. `Option (⌥)`은 Ctrl을 포기하지 않고 `⌥` 별칭을 추가하며, Ctrl 형태가 전달되지 않는 터미널에 유용합니다. **Key Bindings**는 개별 동작을 재지정합니다. Key Behavior에서는 텍스트 패널의 READ 모드 키 표기를 바꾸는 **Editor keyset**(`helix` 또는 `vim`)도 고릅니다. [에디터 키셋](/ko/guide/hotkeys/#editor-keysets)을 참고하세요. [커맨드 모디파이어](/ko/guide/hotkeys/#command-modifier), [단축키](/ko/guide/hotkeys/), [환경 변수](/ko/guide/repeater-and-fuzzer/#environment-variables)를 참고하세요.

### Variables {#variables}

| 섹션 | 필드 |
|------|------|
| **Env** | 오프너: 아웃바운드 요청에 쓰는 전역 `$ENV.KEY` 변수. 적용 중인 토큰 문법도 함께 보여 줍니다. 문법은 [`gori settings env-syntax`](/ko/reference/cli/#env-syntax)로 바꾸며, 이 명령이 이미 저장된 토큰도 다시 적어 줍니다 |
| **Prefix** | 모든 프로젝트에 적용할 변수 접두사를 편집합니다. 기본값은 `$`입니다. |
| **User-Agents** | 오프너: `$GEN.USER_AGENT`가 쓰는 직접 만든 목록(한 줄에 하나). 내장 브라우저 목록을 대체하며, 비워 두면 내장 목록을 씁니다 |

### Network {#network-tabs}

| 섹션 | 필드 |
|------|------|
| **Network** | Bind IP, Bind Port, Upstream proxy, Proxy host, Proxy port, Proxy TLS CA, Verify proxy TLS, Verify upstream TLS, Info page and CA download, Connect timeout (s), Idle timeout (s), Capture body limit (MiB), HTTP/2, Strip HTTP/3 Alt-Svc, TLS passthrough, Probe hosts at once, Upstream rules(읽기 전용), Environment proxy(읽기 전용), Outbound TLS(읽기 전용), Host overrides(오프너) |

여기의 Network는 **전역 기본값**입니다. 프로젝트는 **Project** 탭에서 자체 바인드 주소, 포트, 업스트림을 고정할 수 있고 그 프로젝트에서는 그쪽이 우선합니다. 전체 우선순위는 [설정](/ko/getting-started/configuration/#network)을 참고하세요.

### AI {#ai}

| 섹션 | 필드 |
|------|------|
| **MCP server** | Channel delivery (off), Usage log (off) |
| **MCP permissions** | Send traffic, Intercept control, Edit project data, Change scope & sandbox, Manage projects, Run local commands (각각 `on`·`ask`·`off`. 기본값은 `on`이고 Change scope & sandbox만 `ask`) |
| **MCP features** | 워크벤치 탭마다 체크박스 하나, Target부터 Notes까지 (기본값은 모두 켜짐) |

**MCP server**에는 `gori mcp` 서버에 대한 스위치가 둘 있습니다. **Channel delivery**는 "Tell the agent…" 메시지를 붙어 있는 에이전트에게 전달하는 방식에 관한 것입니다. inbox socket, Codex queue, tool-result, `operator_messages` poll 계층은 항상 동작합니다. **Channel delivery**는 그 *뒤에* `claude/channel` push를 놓습니다. 전달을 확인할 수 있는 경로가 하나도 답하지 않았을 때에만 시도합니다. 개발 채널 플래그로 Claude Code를 띄워야 하는 research preview라 기본은 off입니다. 이 값은 `gori mcp` 프로세스가 시작할 때 읽으므로, 이미 떠 있는 에이전트는 받았던 답을 그대로 유지합니다. [gori가 보내는 메시지](/ko/guide/mcp/#messages-from-gori)를 참고하세요.

**Usage log**를 켜면 `gori mcp`가 도구 호출마다 이름, 인자 이름, 결과, 크기, 걸린 시간을 `~/.gori/mcp-usage.jsonl`에 기록합니다. 인자의 값, 응답, 호스트, 프로젝트 이름은 남기지 않습니다. 어디로도 전송되지 않으며, `gori mcp --usage`가 요약을 출력합니다. 기본은 off이고, Channel delivery처럼 서버가 시작할 때 읽습니다. [사용 기록](/ko/guide/mcp/#usage-log)을 참고하세요.

**MCP permissions**는 `gori mcp`로 붙은 에이전트가 무엇을 할 수 있는지 묶음 단위로 정합니다. `off`는 그 묶음을 막고, `ask`는 각 호출을 TUI의 `ask:` 카드에 올려 승인을 기다리게 합니다. 캡처를 읽는 것은 항상 허용됩니다. 이 설정도 Channel delivery처럼 서버가 시작할 때 읽습니다. [Settings에서 권한 정하기](/ko/guide/mcp/#permissions-from-preferences)를 참고하세요.

**MCP features**는 `gori mcp`가 어떤 워크벤치 탭의 도구를 제공할지 정합니다. 탭의 체크를 끄면 그 탭의 도구가 `tools/list`에서 빠지고, 에이전트가 컨텍스트에 싣는 양도 그만큼 줄어듭니다. 코어 도구(캡처 읽기, 프로젝트, scope, env, 운영자 채널)는 항상 제공됩니다. 이 설정도 서버가 시작할 때 읽습니다. [Settings에서 기능 고르기](/ko/guide/mcp/#features-from-preferences)를 참고하세요.

## 프로젝트 선택기에서 {#in-the-project-picker}

`Ctrl-,`는 프로젝트를 열기 전, 프로젝트 선택기에서도 같은 모달을 엽니다. 첫 실행에서 테마를 정할 수 있습니다. 폼 섹션은 모두 그곳에서도 편집할 수 있지만, 오프너는 **Theme**만 동작합니다. 실행 중인 프로젝트가 필요한 섹션(Tabs, Env, Prefix, Key Bindings, 키셋 연습장, 호스트네임 오버라이드, User-Agents)은 숨겨지거나 프로젝트를 먼저 열라고 안내합니다. 공장 초기화는 실행 중인 세션에 적용해야 하므로 **Reset**도 마찬가지입니다.

## 설정이 저장되는 곳 {#where-settings-live}

여기서 저장한 내용은 모두 gori 홈 디렉터리의 `settings.json`에 기록됩니다. 경로를 출력하거나 바로 열려면:

```bash
gori settings          # print the settings.json path
gori settings --edit   # open it in your editor
```

프로젝트별 재정의는 이 파일에 없습니다. 프로젝트 데이터베이스에 저장되며 **Project** 탭에서 편집합니다.

## 다음 단계 {#next-steps}

- [설정](/ko/getting-started/configuration/): 저장소 레이아웃, 네트워크 우선순위, 루트 CA
- [설정 레퍼런스](/ko/reference/config/): `settings.json`의 모든 키
- [테마](/ko/guide/themes/): 컬러 테마 전환하거나 직접 만들기
- [단축키](/ko/guide/hotkeys/): 단축키 재지정과 키 예산 규칙
