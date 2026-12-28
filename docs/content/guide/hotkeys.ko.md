+++
title = "키보드 단축키"
description = "Settings에서 단축키를 확인하고 자주 쓰는 명령에 원하는 키를 지정하세요."
weight = 110

[extra]
group = "커스터마이즈"
shot = "hotkeys"
+++

단축키를 변경하려면 `Ctrl-,`로 Settings를 열고 **Editor & Keys** → **Key Bindings**에서 `↵`를 누르세요. 커맨드 팔레트(`Ctrl-P`)에서 <strong>`Settings: Key Bindings`</strong>를 선택해도 됩니다.

Settings에서 `Ctrl-F`를 누르면 모든 그룹의 항목과 섹션, 별칭을 검색할 수 있습니다.
`vim`을 입력하면 **Editor keyset**을, `hotkeys`를 입력하면 **Key Bindings**를 찾습니다.
텍스트 입력란 밖에서는 `/`로도 검색할 수 있습니다. `↑`와 `↓`로 결과를 고르고 `Enter`로
해당 항목으로 이동하세요. `Esc`로 검색을 취소하거나 다른 항목으로 이동해도 작성 중인 값은 유지됩니다.

Settings에서 `Ctrl-S`를 누르면 아직 저장하지 않은 변경 사항을 모아 볼 수 있습니다.
`Enter`로 선택한 필드를 수정하거나 `Esc`로 돌아갈 수 있습니다. 목록에서 `Ctrl-S`를
다시 누르면 표시된 변경 사항을 모두 저장합니다. 잘못된 값이 있으면 입력한 내용을
유지한 채 해당 필드로 이동합니다. 일반 입력 화면에서 `Enter`는 현재 섹션만 저장합니다.
**Key Bindings** 등 별도 편집기에서는 기존 방식으로 저장하세요.

**Key Bindings** 편집기에는 단축키를 바꿀 수 있는 명령이 GLOBAL, HISTORY, REPEATER 등 적용 범위별로 표시됩니다. 원하는 행을 선택하고 새 키를 누르세요.

```text
Ctrl-,  → Editor & Keys → Key Bindings
Ctrl-P  → Settings: Key Bindings
```

## 하단 단축키 안내 읽기 {#reading-the-footer}

`Enter:Open`에서 굵게 표시한 부분은 누를 키이고 뒤의 단어는 실행할 동작입니다.
필터 자동완성 목록이 열리면 `Enter:Accept`는 선택한 제안을 입력하고 `Esc:Close`는
검색어를 유지한 채 목록만 닫습니다. 목록을 닫으면 같은 두 키로 필터를 적용하거나
지울 수 있습니다. History에서 행을 선택해 두었다면 `Esc:Unmark`로 선택을 풀고,
Esc를 한 번 더 눌러 탭 바로 돌아갑니다.

프로젝트 선택 화면의 전체 검색에서 `Enter:Search`를 누르면 대기 중인 검색을 바로 시작합니다.
열 수 있는 결과를 선택하면 `Enter:Open`이 표시됩니다. `Esc:Stop`은 지금까지 찾은 결과를
남겨 두고 검색을 중단합니다. Esc를 한 번 더 누르면 검색 창이 닫힙니다.

태그 편집 창에서 `Enter:Add`는 입력 중인 단어를 태그로 추가합니다. 입력란이 비면
`Enter:Save`로 목록을 저장할 수 있습니다. 새 프로젝트 양식에서 `Tab:Complete`는
선택한 제안을 입력합니다. 화면에 제안이 없으면 `Tab:Next`로 다음 입력란으로 이동합니다.

| 표기 | 입력 방법 |
| --- | --- |
| `Shift+Tab` | Shift를 누른 채 Tab을 누릅니다. |
| `y → y` | y를 두 번 누릅니다. Vim 모드에서 선택한 텍스트가 없으면 현재 줄을 복사합니다. |
| `Enter/o` | 둘 중 하나를 누릅니다. |
| `Space → T → n` | 차례로 누릅니다. 서브탭에 포커스가 있으면 경로가 짧아질 수 있습니다. |
| `↑↓` 또는 `←→` | 두 방향 중 하나로 이동합니다. |
| `1–9` | 범위 안의 숫자 하나를 누릅니다. |

하단에는 현재 동작과 메뉴, 나가기 키가 먼저 표시됩니다. 화면이 좁으면
마스코트나 BODY 표시가 잠시 사라질 수 있습니다. 편집 중에는 READ 또는
INS 표시가 남습니다. 기본 키 설정에서는 탭 바에서 **?:Help**로 도움말을
열거나 **Ctrl+P:Palette**로 명령을 검색할 수 있습니다.

History에서 Follow가 꺼지면 하단에 **Back to live**가 표시됩니다. 화면이 좁으면
**Live**로 줄어듭니다. `Shift+B`를 누르면 최신 플로우로 이동하고 다시 따라갑니다.
Space 메뉴의 **Display**에서도 Follow를 켜거나 끌 수 있습니다.

화면이 좁아지면 `↵`는 Enter, `↹`는 Tab, `^`는 Ctrl, `⇧`는 Shift를 뜻합니다.
짧은 메뉴 경로의 첫 글자 `␣`는 Space입니다. ASCII 콘솔에서는 키 이름을 그대로 씁니다.
공간이 부족해서 생략된 동작은 메뉴나 커맨드 팔레트에서 확인할 수 있습니다.
프로젝트 선택 화면에서는 `Ctrl+,:Settings` 같은 단축키 안내를 클릭해도 됩니다.

## 메뉴와 본문의 단축키 {#shortcuts-outside-the-footer}

Space 메뉴에서 왼쪽 글자는 메뉴가 열린 동안 누르는 키입니다. 오른쪽에는
메뉴를 닫은 상태에서 쓸 수 있는 직접 단축키가 표시됩니다. 예를 들어 설정에
`ctrl-r`로 저장한 키는 화면에 `Ctrl+R`로, 폭이 좁으면 `^R`로 보입니다.
Help와 Key Bindings 편집기에서는 세 표기 모두 검색할 수 있습니다. Help에서는
키가 정확히 일치하는 동작이 설명에 해당 글자가 들어간 동작보다 먼저 나옵니다.
History에서 `?`를 누르고 `/`로 검색을 연 뒤 `d`를 입력하면 삭제 단축키를 확인할 수 있습니다.

단어로 검색하면 gori의 모든 동작을 제목과 다른 이름으로도 찾습니다. 도움말에 없는
동작은 결과 끝의 **ACTIONS** 아래에 키와 탭 이름이 함께 나옵니다. 예를 들어 `sourcemap`은
<strong>Unpack source map (History)</strong>를, `macro`는 **Session slot**을 찾습니다.

Help에서 `End`를 검색하면 영역별 동작을 확인할 수 있습니다. History 목록에서
`Home`과 `End`는 현재 정렬 순서의 첫 항목과 마지막 항목으로 이동합니다.
정렬 방향과 관계없이 최신 항목을 따라가려면 `Shift+B`를 누르세요.
`PgDn`, `PageDown`, `Page Down`은 모두 같은 키로 검색됩니다.
Help 팝업에서 Home이나 End를 누르면 검색 결과가 스크롤되고,
Key Bindings 검색창에서는 입력 커서가 이동합니다.

<figure class="tui-shot">
  <img src="/images/tui/help-search.svg" alt="Help에서 Home을 검색한 결과가 History, Tabs &amp; Focus, Editors로 나뉜 모습" width="1026" height="412" loading="lazy" decoding="async">
  <figcaption><code>?</code>를 누르고 <code>/</code>로 검색을 연 뒤 <code>Home</code>을 입력하세요. 각 결과 위의 제목을 보면 어느 영역에서 쓰는 키인지 알 수 있습니다.</figcaption>
</figure>

편집기에서 `Home`과 `End`는 현재 줄의 처음과 끝으로 이동합니다. Ctrl을 함께 누르면
전체 텍스트의 처음과 끝으로 이동합니다. History 필터에서는 `Ctrl+A`와 `Ctrl+E`로
줄의 처음과 끝으로 이동합니다. `Ctrl+W`는 앞 단어를, `Ctrl+U`는 커서부터 줄의
시작 지점까지를 지웁니다.

Intercept에서 Condition의 기본 키 `/`를 해제하면 빈 큐와 하단에 Space 메뉴를
통한 경로가 표시됩니다. 탭 바에 있다면 먼저 ↓로 본문에 들어가세요.
조건을 입력하는 동안에는 필터를 적용하거나 지우는 키가 표시됩니다.

Intercept 큐에서 `?`를 누르면 도움말 맨 위에 Condition이 나옵니다. 화면이 좁으면
긴 설명은 여러 줄로 나뉩니다. `/`로 검색한 뒤 Esc를 누르면 읽던 위치로 돌아갑니다.

## 단축키를 정하는 기준 {#key-budget-how-new-shortcuts-earn-a-key}

글자 하나로 실행할 수 있는 명령의 수는 한정되어 있습니다. gori는 명령을 얼마나 자주, 어느 화면에서 쓰는지에 따라 단축키를 정합니다.

| 분류 | 실행 방법 | 사용 빈도 | 예시 |
|------|-------|------|----------|
| **L0 기본 조작** | `Esc` `Enter` `Tab` 화살표 `Space` | 항상 | 포커스 이동, 열기와 닫기, READ/INS 전환, Space 메뉴 |
| **L1 자주 쓰는 명령** | 글자 하나 또는 키 조합(`^R` 등) | 분당 여러 번 | History와 Issues의 `j/k`, `/`, `y`, `t`(표시), History의 `v`(뷰), 서브탭 목록의 `t`(표시), Repeater 전송 |
| **L2 공통 명령** | 모든 탭에서 쓰는 `c`, `i`, `s` | 세션당 여러 번 | 캡처, 인터셉트, 스코프 필터 |
| **L3 패널별 명령** | `Space`를 누른 뒤 메뉴에 표시된 글자 입력 | 특정 패널에서 가끔 | 비교, 마이닝, 다른 도구로 보내기, 형식을 선택해 복사 |
| **L4 드문 동작 / 설정** | 팔레트(`Ctrl-P`) 또는 Settings(`Ctrl-,`) | 드물게 | 설정, Match & Replace, 알림 |

단축키를 배정할 때는 다음 원칙을 따릅니다.

- 새 패널 명령은 우선 Space 메뉴(L3)에 넣습니다. 자주 반복해서 쓰는 명령에는 별도 단축키를 지정합니다.
- **Ctrl** 조합은 텍스트 입력 중(INS)에도 필요한 명령과 실행·중지(`Ctrl-R`과 `Ctrl-X`)에 씁니다.
- **Shift**는 탭 전체를 비우는 동작을 맡습니다. `⇧X`는 clear가 있는 모든 탭(History·Probe·DOM·Authorize·Issues·Activity 피드)에서 같은 키이고, Space 메뉴 글자는 그 옆의 `X`입니다. 글자가 `x`인 이유는 맨 `x`가 그 여섯 스코프 어디에도 바인딩되어 있지 않지만 맨 `c`는 여섯 곳 모두에서 쓰이고(`capture.toggle`, Probe 목록에서는 dismiss), 프로젝트를 지우는 동작이 하루 종일 누르는 키에 shift만 더한 자리에 있으면 안 되기 때문입니다. 파괴적인 코드는 누르기 전에 읽을 수 있는 곳에 이름이 적혀 있어야 하고(Space 메뉴만이 아니라 Help 시트와 그 탭의 본문 힌트에), 먼저 확인을 물어야 합니다.
- **`d`는 삭제입니다.** 맨 `d`는 이 키를 바인딩한 모든 스코프(17곳)에서 선택한 행을 삭제하거나 무시합니다. Repeater의 응답 diff는 `⇧D`에 있으므로 `d`가 표시 토글에 걸리지 않습니다. 메뉴 행은 `Z` `d`(**Display…** → **Response diff**)입니다. 첫 단계의 `d`는 모든 서브탭 스트립에서처럼 **서브탭 복제**입니다([Space 메뉴](#space-menu) 참고). 삭제가 아닌 새 패널 동작은 `d`를 가져가지 않습니다.
- **패널 고유의 키는 그 패널에서만 응답합니다.** Repeater의 `p`(본문 보기 좋게)와 `⇧D`(diff)는 응답 패널에서, Fuzzer의 `m`(매치된 것만)과 `v`(분포 사이드바)는 RESULTS에서만 동작합니다. 요청 패널과 템플릿 패널에서는 이 렌즈가 그릴 것이 없으므로 맨 키도 동작하지 않습니다. Fuzzer 템플릿에서 `v`는 메뉴의 **Clear selection**입니다.
- **입력 중에도 복사할 수 있습니다.** READ에서는 `y`, INS에서는 `Ctrl-Y`로 선택한 내용을 복사합니다. INS에서 `y`를 누르면 글자가 입력되어 선택한 내용을 덮어씁니다. 두 단축키는 같은 복사 명령(`*.copy`)을 실행합니다. READ의 `y`는 바꾸거나 해제할 수 있지만 `Ctrl-Y`는 항상 사용할 수 있습니다.
- **복사할 수 있는 목록에서는 `y`를 사용합니다.** Intercept 큐, Evidence 보관함, Activity 피드, OAST 콜백 상세 화면에서도 같은 키를 씁니다. 한 화면에서 서로 다른 두 복사 명령을 지원하면 하나에만 단축키를 지정하고 다른 하나는 Space 메뉴에 둡니다.
- **`/`는 지금 보고 있는 목록을 거릅니다.** 스크롤이 필요한 목록은 모두 이 키에 응답하며, 세 규칙 목록(Colormarker, Match & Replace, 세 섹션에 걸친 내장 규칙 약 40개가 있는 Probe **RULES** 서브탭)도 포함됩니다. 이 바는 **렌즈**입니다. 행을 숨길 뿐 비활성화하지 않으며, `Esc`로 지웁니다. History, Sitemap, Issues, Probe, Intercept, Evidence의 질의 바에서는 바가 비었을 때 `↑`를 누르면 마지막 필터가 돌아옵니다. 순서에 따라 이기는 규칙이 정해지는 두 목록에서는 질의가 걸린 동안 이동이 거절됩니다. 걸러진 목록은 규칙 엔진이 들고 있는 순서를 보여주지 않기 때문입니다.
- **`f`는 계층이 둘이고 예외가 하나입니다.** 증거 맥락(Issue의 RELATED 카드, 증거 뷰어)에서는 **freeze**이고, 서브탭 스트립에서는 **find**입니다. 계층이 다르므로 충돌할 수 없습니다. History의 follow와 Comparer의 변경 없는 줄 접기는 세션에 드물게 뒤집는 토글이므로 `Space` 메뉴 항목(L3)입니다. 예외는 **Intercept 큐**입니다. 거기서 `f`는 잡아둔 요청을 전달하고 `⇧F`는 전부 전달합니다. 그 탭 고유의 루프 키이고 `f`/`⇧F` 짝이 일관되므로 그대로 둡니다. History → Repeater의 `Ctrl-R`과 같습니다.
- **`x`는 줄을 선택하고, `t`는 행의 플래그를 뒤집습니다.** `x`는 열여섯 개 스코프에서 "이 줄 선택"입니다. 네 규칙 목록(Colormarker·Match & Replace·Probe **RULES** 목록·OAST providers)은 `t`로 규칙을 켜고 끕니다. `t`는 History·Issues·Sitemap·Intercept 큐에서 <strong>표시(mark)</strong>를 뜻하고, 규칙 목록에는 표시가 없으므로 충돌하지 않습니다. Rewriter의 토글도 평범한 재지정 가능 코드입니다.
- **`s`는 출처로 가거나, scope 렌즈를 뒤집습니다.** 의미는 이 둘뿐입니다. `s`는 행이 속한 탭을 엽니다(Evidence 보관함, Issue의 RELATED 카드, Probe 목록과 상세. DOM 탭에서는 값을 쓴 스크립트). 그 밖의 모든 곳에서는 전역 scope 렌즈입니다. Comparer와 Diff의 A ⇄ B 교체는 `w`이고, Colormarker와 Match & Replace 규칙 목록의 global ⇄ project는 `Space` 메뉴 항목이라 렌즈를 가리지 않습니다. 가리는 곳이 한 군데 남아 있습니다. **Activity** 피드의 `s`는 source 칩을 순환합니다. 그 패널의 `/` 바는 자유 텍스트 질의라 `source:` / `level:` / `actor:`를 파싱하지 않으므로, 세 칩을 그 안으로 합칠 수 없기 때문입니다.
- Space 메뉴는 INS에서 동작하지 않습니다. 텍스트 에디터가 키를 먼저 받으므로 그곳에서 `Space`는 그냥 문자입니다. 타이핑 중에도 쓸 수 있어야 하는 동작에는 니모닉만이 아니라 Ctrl 코드가 필요합니다. 그래서 `Ctrl-Y`를 Copy에 넘겨준 Repeater/Fuzzer의 디코더 체인 편집기는 `Ctrl-Q`에 있습니다.
- **History → Repeater**와 **Repeater 전송**은 <strong>`Ctrl-R`</strong>로 유지됩니다(손에 익은 키 그대로). History→Repeater를 맨 글자 `r`로 옮기지 마세요.
- **`r`은 Repeater로 보내고, `Ctrl-R`은 실행합니다.** 맨 `r`은 보낼 플로우가 있는 다섯 스코프에서 "이 행을 Repeater로 보내기"이고, 그 밖에서는 아무 동작도 하지 않습니다. Diff의 Run은 `Ctrl-R`로 옮겼고(아홉 스코프에서 이미 Run을 맡고 있습니다), OAST의 Resume listener는 `Shift-R`로, Activity 피드의 Refresh는 팔레트 전용(`Ctrl-P` → **Refresh feed**)이 되었습니다. 피드는 진입할 때, 피어가 쓸 때, 폴링할 때 이미 다시 읽기 때문입니다. 서브탭 스트립은 `r`이 아니라 메뉴의 Rename 글자인 `e`로 이름을 바꿉니다.
- Match & Replace와 알림은 키 없이(팔레트 / 배지) 제공됩니다. Global 키 조합을 원하면 재지정하세요.

## 글자별 단축키의 의미 {#grammar}

탭이 달라도 같은 글자는 같은 용도로 씁니다. 아래 표에 맞는 글자가 없는 명령은 Space 메뉴(L3)에 배치합니다.

| 키 | 뜻 |
|-----|-------|
| `Enter` | 이 행을 그 자리에서 보여주기 |
| `o` | 이 행의 상세 열기(`Enter`의 별칭. Sitemap에서는 `Enter`가 펼치기이므로 `o`가 유일한 키) |
| `s` | 이 행이 속한 탭으로 가기, 아니면 scope 렌즈 |
| `d` | 선택한 행 삭제·무시 |
| `y` | 복사 |
| `t` | 이 행의 플래그 뒤집기(표시, 또는 규칙의 on/off) |
| `a` | 여기에 행 추가 |
| `e` | 선택한 행 편집 |
| `/` | 이 목록 거르기 |
| `f` | freeze(증거) · find(서브탭 스트립) |
| `r` | 이것을 Repeater로 보내기 |
| `Ctrl-R` | 실행 |
| `w` | A ⇄ B 교체 |
| `x` | 이 줄 선택 |
| `Shift-X` | 이 탭 비우기(먼저 확인) |
| `Space` | 이 탭의 명령 메뉴 |

예외는 셋이며, 각각 그 탭 고유의 루프 키입니다. **Intercept**의 `f`는 전달하고(`Shift-F`는 전부 전달), **History → Repeater**와 **Repeater 전송**은 `Ctrl-R`을 유지하며, **Activity** 피드의 `s`는 source 칩을 순환합니다.

## 편집 {#editing}

에디터는 작업 복사본을 엽니다. `Enter`를 누르기 전에는 아무것도 저장되지 않으며, `Esc`는 모든 변경을 버립니다.

| 키 | 동작 |
|-----|--------|
| `↑` / `↓` (또는 `j` / `k`), 휠 | 선택 이동 |
| `/` | 동작 목록 검색 |
| `e` 또는 `Space` | 선택한 동작 재지정, 그다음 새 키를 누릅니다 |
| `x` 또는 `Backspace` | 선택한 동작의 바인딩 해제 |
| `r` | 선택한 동작을 기본값으로 초기화 |
| `Shift-R` | 모든 동작을 기본값으로 초기화 |
| `←` / `→` | OS 기본 프로파일 순환(아래 참고) |
| `Enter` | 저장 + 적용(실시간, 재시작 없음) |
| `Esc` | 버리고 닫기 |

<figure class="tui-shot">
  <img src="/images/tui/hotkeys.svg" alt="Hotkeys에서 tab으로 검색해 Go to tab을 선택한 모습. 오른쪽에 현재 단축키 0이 보입니다." width="1206" height="466" loading="lazy" decoding="async">
  <figcaption><code>tab</code>을 검색해 <strong>Go to tab…</strong>을 선택하세요. <code>Enter</code>로 검색창을 나온 뒤 <code>e</code>를 누르면 선택한 동작에 새 키를 지정할 수 있습니다.</figcaption>
</figure>

재지정을 시작하면 푸터에 *"press a key to bind"*가 표시됩니다. 아래 *예약된 키*에 나열된 키를 제외하고, 원하는 키 조합을 수식 키와 함께 누르세요. 키가 예약되어 있거나 같은 위치의 다른 동작에서 이미 사용 중이면, 에디터가 거부하고 이유를 알려줍니다. 키 입력 대기 상태가 유지되므로 다른 키를 눌러 보면 됩니다.

바인딩된 것이 없으면 행의 키 조합에 `(unbound)`가 표시됩니다. `●` 마커는 기본값에서 변경했음을 뜻하고, `·`은 기본값 상태를 뜻합니다.

## 충돌 {#conflicts}

두 동작은 다른 위치에서 발생할 때만 키를 공유할 수 있습니다. `s`는 거의 모든 곳에서 "scope 렌즈"지만 Probe에서는 "출처로 가기"입니다. `c`는 전역으로는 "toggle capture"지만 Intercept 큐에서는 catch 방향을 순환하고, Probe에서는 dismiss, Cookie에서는 crack, Evidence에서는 compare, Sequencer에서는 재설정입니다. 에디터는 같은 위치의 충돌만 막습니다. 거기서는 키맵이 둘 중 하나만 남길 수 있기 때문입니다.

## 숫자 키 패밀리 {#digits}

탭 바는 **번호가 매겨진 아홉 개의 슬롯**이고, 탭을 옮겨 다니는 기본 수단은 그 숫자입니다.

| 키 | 동작 |
|----|------|
| `1`-`9` | 번호로 탭 열기. 같은 숫자를 한 번 더 누르면 서브탭을 건너뛰고 본문으로 들어갑니다 |
| `0` | **Go to tab…** 열기. 탭별 설명을 확인하고 이름으로 검색할 수 있습니다. |
| `⇧1`-`⇧9` | 현재 탭에서 번호로 서브탭 열기 |
| `⇧0` | **Find sub-tab…** 열기. 서브탭 목록에서 `f`를 눌러도 됩니다. |

<figure class="tui-shot">
  <img src="/images/tui/tab-goto.svg" alt="Go to tab 창의 검색란과 탭별 설명. 탭 바에 있는 항목에만 1부터 9까지 번호가 붙어 있습니다." width="1206" height="520">
  <figcaption><code>0</code>을 누르면 번호가 없는 탭까지 모두 표시됩니다.</figcaption>
</figure>

탭 바, 서브탭 목록, 상세 화면, 읽기 전용 패널 등에서 이 단축키를 쓸 수 있습니다. 텍스트 입력 중에는 숫자와 `Space`가 그대로 입력됩니다. 예를 들어 Decoder의 CHAIN 필드에 `base64`, `sha256`, `rot13`을 입력해도 탭이 바뀌지 않습니다.

기본적으로 탭 이름 옆에 번호가 표시됩니다. 번호 표시는 **Settings → Appearance → Display → Tab numbers**(`settings:display`)에서 바꿀 수 있습니다.

마지막 탭 오른쪽의 `0:Tabs`는 `0`으로 전체 탭 목록을 열 수 있다는 뜻입니다. 창이 좁아지면 이 표시는 오른쪽에 고정되고 탭 이름만 스크롤됩니다.

`0`으로 목록을 열고 탭을 찾은 뒤 `Ctrl-S`를 누르면 탭 바 끝에 고정하거나 고정을 해제할 수 있습니다.
검색어와 선택은 그대로 유지됩니다. `Enter`로 선택한 탭을 열 수 있습니다.
변경 사항은 모든 프로젝트에 즉시 저장되며 `Esc`는 목록만 닫습니다.
탭은 하나 이상 고정해야 합니다. 9칸이 가득 찼다면 다른 탭의 고정을 먼저 해제하세요.

### 탭 바가 가득 찼을 때 {#nine-slots-and-the-tenth-tab}

탭 바에 이미 9개가 있으면 `settings:tabs`에서 탭을 추가할 수 없다는 안내가 나옵니다. 구분선 바로 아래의 탭을 `⇧K`로 올리면 9번째 탭과 자리가 바뀝니다.

이전 버전에서 탭을 10개 이상 저장했다면 기존 순서대로 처음 9개만 탭 바에 표시됩니다. 나머지 탭의 이름은 전환 시 한 번 안내합니다.

`0`으로 탭 바에 없는 탭을 열면 오른쪽 끝에 번호 없이 표시됩니다. 다른 탭으로 옮기면 사라집니다.

탭 수 제한을 없애려면 **Settings → Appearance → Display → Tab bar slots**를 끄세요. `‹`와 `›`로 탭 바를 스크롤할 수 있습니다. `1`-`9`는 처음 9개 탭을 열고 `0`은 전체 목록을 엽니다.

### 키보드 레이아웃 {#keyboard-layouts}

**kitty 키보드 프로토콜**을 쓰는 터미널은 `⇧3`을 `3` + shift 플래그로 보고하고, gori는 이 조합을
바인딩합니다. 다른 터미널은 시프트된 숫자를 **문자**로 보냅니다(US 레이아웃에서는 `#`).
gori는 이 문자를 다시 `⇧3`으로 해석합니다. **비(非)US 레이아웃**에서는 그 문자가 달라지므로,
`⇧1`-`⇧9`는 터미널이 shift 모디파이어를 보고하는 경우에만 동작합니다. 대체 수단 두 가지는
언제나 동작합니다. 서브탭 스트립의 `f`는 `⇧0`과 같은 피커를 열고, `Ctrl-1`…`Ctrl-9`는 이 조합을
전달하는 터미널에서 `⇧1`-`⇧9`의 별칭입니다.

시프트 줄의 나머지 문장 부호는 반대로 처리합니다. Shift를 눌러야만 나오는 문자(`>`, `?`, `{`,
`}`, `~`, `|` 등)는 그 자체로 Shift를 눌렀다는 뜻이므로, 터미널이 함께 보고하는 shift 플래그(kitty의
report-all-keys, xterm의 `modifyOtherKeys`)를 gori가 버립니다. 그래서 이런 터미널에서도 맨 `>`가
[Send flow to…](#send-flow-to)를 열고 `?`가 Help를 엽니다.

## Space 메뉴 {#space-menu}

> **메뉴를 처음 익히나요?** [Space 메뉴와 팔레트](/ko/guide/space-menu-and-palette/)가 Space 메뉴와 두 번째 카드, 팔레트 검색을 5분 연습과 함께 차근차근 안내합니다. 이 절은 레퍼런스입니다. 모든 글자 뒤의 규칙과 전체 표가 있습니다.

탐색 가능한 패널에서 `Space`를 누르면 지금 있는 자리의 액션 메뉴가 열립니다. 그 패널의
동사가 `COMMON`과 포커스된 영역 레이블 아래 묶이고, 각 행 앞에 니모닉 한 글자가 붙습니다.
팔레트와 달리 입력이나 필터가 없습니다. 각 행은 키 한 번으로 실행됩니다.

### 메뉴 안에서 움직이기 {#menu-nav}

`↑`/`↓`나 `j`/`k`는 선택을 옮기고, `←`/`→`나 `h`/`l`은 열을 바꾸며, `↵`는 강조된 행을
실행합니다. 어느 단계에서도 `h`, `j`, `k`, `l` 글자를 쓰는 행은 없으므로, 이 넷은 앱의 모든
목록에서처럼 언제나 움직이기만 합니다. 이를 어기는 행이 있으면 gori가 시작하지 않습니다.
**Send selection to…** 카드(`S`)는 메뉴 단계가 아니라 피커입니다. JWT에 `j`, Cookie에 `k`를
쓰고 화살표로 움직입니다.

이 규칙에 따라 <strong>Link…</strong>와 **Manage links**는 모든 탭에서 `L`(원래 `k`나 `l`),
**Add host to scope**는 `H`(원래 `h`), Activity 피드의 **Filter by level**은 메뉴에서 `L`입니다(맨
키는 여전히 `l`). Discover 탭의 다음/이전 실행과 Fuzzer의 **Add List payload set**은
[팔레트](#palette-only)에만 있습니다.

### 탭의 동작을 이름으로 찾기 {#palette-search}

이름으로 찾고 싶다면 팔레트(`Ctrl-P`)에 입력하세요. 검색어를 입력하면 팔레트는 앱 전체 명령과
함께 팔레트를 연 패널의 동작도 찾습니다. 그 자리에서 `Space`가 보여줄 목록과 같고, 메뉴 글자가
없는 동작도 포함됩니다. 패널의 결과가 `THIS TAB` 아래 먼저 나오고, 앱 명령은 `APP` 아래에
이어집니다. 탭 행의 오른쪽에는 가장 빠른 길이 표시됩니다. 키가 있으면 그 키를, 없으면 메뉴
글자를 보여줍니다(`␣ t`는 `Space` 다음 `t`, `␣ > c`는 [Send flow to…](#send-flow-to) 안의 행). 표시해 둔 행이 있으면 Space 메뉴처럼 제목이
`COMMANDS · 3 MARKED`로 바뀌고, 일괄 동작이 그 행 전부에 적용됩니다. 검색어가
비어 있으면 앱 명령만 나열합니다.

검색 결과가 없으면 같은 탭에서 해당 명령을 쓸 수 있는 다른 패널을 안내하기도 합니다.
안내가 보일 때 `Enter`를 눌러도 명령은 실행되지 않습니다. `Esc`로 팔레트를 닫고 안내된 패널로
이동한 뒤 팔레트를 다시 여세요.

History 플로우 상세 위에서 열면 팔레트는 상세의 동작을 찾습니다. 팔레트에서 `Esc`를 누르면 그
상세로 돌아가고, 고른 동작은 화면에 떠 있는 플로우에 적용됩니다.

### 탭과 노트로 돌아가기 {#return-to-tab}

`Ctrl-P`에서 **Go back**, **Go forward**, **Recent tabs**를 검색하면 현재 프로젝트 창에서
방문한 탭으로 돌아갈 수 있습니다. **Key Bindings**에서 원하는 단축키를 지정할 수도 있습니다.
프로젝트를 정상적으로 닫으면 이동 기록 중 마지막 탭 이름만 저장합니다. 다음에 열 때도
해당 탭이 탭 바에 있으면 그곳에서 시작합니다. 임시 프로젝트는 위치를 저장하지 않습니다.

Repeater, Fuzzer, Miner, Sequencer에서 **Reopen closed tab**을 검색하면 이 창에서 닫은 서브탭을
되살립니다. 닫은 탭이 둘 이상이면 목록에서 고릅니다. 탭은 원래 자리에 새 세션으로 돌아오며
요청, 대상, 프로토콜, 이름, 태그를 그대로 가집니다. Repeater 탭은 마지막 응답도, 나머지 세 도구는
설정도 돌아옵니다. 이슈와 노트 링크, Steps와 세션 슬롯 연결, WebSocket 기록, 실행 결과는 돌아오지
않고, Fuzzer 세션의 저장된 실행은 완전히 삭제됩니다. 도구마다 마지막 12개를 32MiB까지 메모리에
보관하며, 프로젝트를 나가면 사라집니다.

Notes에서 **Reopen closed note**를 검색하면 마지막으로 닫은 노트의 본문을 링크 없이 새 노트로
복구합니다. 빈 노트는 건너뛰고 최대 12개, 합계 8MiB까지 메모리에 보관합니다. 프로젝트 창을
닫으면 복구 기록도 사라집니다.

**Notifications**에서 새 알림에는 `●`가 표시됩니다. **Last read** 구분선 아래는
이미 읽은 알림입니다. 목록을 닫으면 처음 열 때 있던 알림만 읽음으로 바뀝니다.
목록이나 상세 화면, Activity를 보는 동안 도착한 알림은 다음에 열어도 새 알림으로 남습니다.

저장 오류 메시지가 사라졌다면 팔레트에서 **Notifications**를 열고 `e`를 누르세요.
경고와 오류만 모아 볼 수 있고, 한 번 더 누르면 전체 알림으로 돌아갑니다.
`j`로 읽기 전용 백그라운드 작업 목록을 열고 닫을 수 있습니다.

**Activity** 기록이 연결된 알림에서 `a`를 누르면 현재 필터에 가려진 기록도 바로 볼 수 있습니다.
`Esc`를 누르면 기존 알림 목록에서 읽던 항목으로 돌아갑니다. Activity의 필터와 읽던 위치도 유지됩니다.
`Enter`는 질문, 상세 내용, 결과가 있으면 해당 항목을 열고, 기록이 연결된 요약 알림에서는
Activity를 엽니다. 기록이 삭제된 뒤에도 `v`나 `Space`로 알림 전문을 읽을 수 있습니다.

### 팔레트에만 있는 동작 {#palette-only}

단축키가 있는 일부 편집·이동 명령과 가끔 쓰는 설정은 Space 메뉴에서 생략합니다. 해당 탭에서 `Ctrl-P`를 누르고 명령 이름을 입력하면 `THIS TAB` 아래에서 찾을 수 있습니다. 기존 단축키도 그대로 쓸 수 있습니다. Help에는 단축키가 표시되며, 단축키가 없는 명령은 `^P → <이름>`으로 표시됩니다.

| 탭 | 동작 | 키 |
|-----|--------|-----|
| Repeater | Mark word · Edit decoder chain · Pretty-print request | `Ctrl-K` · `Ctrl-Q` · `Ctrl-U` |
| Repeater | Minimize request · Use as refresh for slot… · GraphQL: insert introspection query · GraphQL: insert legacy introspection query | 팔레트 |
| Repeater | GraphQL: multiply operation (batched array) · GraphQL: multiply operation (aliased) · Edit gRPC message as JSON · Add gRPC field · Send WS message as binary (hex) | 팔레트 |
| Fuzzer | Mark word · Edit decoder chain · Pretty-print template | `Ctrl-K` · `Ctrl-Q` · `Ctrl-U` |
| Fuzzer | Add List payload set · Save results | `Ctrl-L` · `⇧E` |
| Fuzzer | Move payload set up · Move payload set down (CONFIG) | `⇧K` · `⇧J` |
| Fuzzer | Run history | 팔레트 |
| History | gRPC: reflect schema · Check cache for a session leak | 팔레트 |
| Miner | Check cache poisoning | 팔레트 |
| JWT · Cookie | Toggle decode/encode (decode/forge) · Cycle signing alg (format) | `Ctrl-T` · `Ctrl-A` |
| Comparer | Next change · Previous change | `⇧N` · `⇧P` |
| Decoder | Save chain by name · Load a saved chain · Cycle output mode | `Ctrl-S` · `Ctrl-O` · `Ctrl-X` |
| 이슈 상세 | Edit title/severity · Retest… | `t` · `⇧R` |
| 이슈 상세 | Raise severity · Lower severity | 팔레트 (**Set severity**는 `Space` `s` 그대로) |
| Rewriter · Colormarker | Move up · Move down | `⇧K` · `⇧J` |
| Rewriter · Colormarker | Reload rules | 팔레트 |
| Discover | Previous run · Next run | 팔레트 |
| Sequencer | Export report (JSON)… | 팔레트 (**Export report**는 `Space` `E` 그대로) |
| Activity | Refresh feed | 팔레트 |
| Notes | Go to line, Reopen closed note | 팔레트 |
| Repeater · Fuzzer · Miner · Sequencer | Reopen closed tab | 팔레트 |

### 포커스와 무관하게, 탭당 하나의 메뉴 {#one-menu-per-tab-whatever-has-focus}

**서브탭 스트립**이 있는 탭은 열 개입니다. Repeater, Fuzzer, Steps, Miner, Sequencer, Decoder, JWT,
Cookie, Comparer, Notes입니다.

스트립의 액션은 별도의 `SUB-TABS` 버킷을 이루고, 스트립이 있는 탭이라면 모든 레벨의
메뉴에 들어갑니다. 본문 패널, 스트립, 탭 바입니다. `⇧1`-`⇧9`는 어디로든 데려다주므로,
`Space`가 보여주는 것은 커서가 놓인 행과 상관없이 같습니다.

본문 패널에서 이 버킷은 한 행, `T` <strong>Sub-tabs…</strong>입니다. 누르면 아래 글자 그대로 버킷이
든 카드가 열립니다. 요청 편집기에서 `Space` `T` `w`가
서브탭을 닫습니다. 스트립이나 탭 바에 포커스가 있을 때는 스트립 자체가 맥락이므로 버킷이 첫
단계에 펼쳐져 그려지고 Sub-tabs… 행은 없습니다. 어느 쪽이든 글자는 같습니다. 스트립에서 `n`은
패널에서 `T` `n`입니다. **Paste cURL**(`U`, Repeater)은 패널에서도 별도 행으로 남으며,
`Ctrl-N` / `Ctrl-W`는 어디서나 동작합니다.

### 모든 스트립에서 똑같은 아홉 글자 {#the-same-nine-letters-on-all-nine-strips}

필터에 맞는 서브탭이 없으면 편집기 자리에 빈 결과 안내가 나타납니다. 편집 내용과 마크는
그대로 유지되며, 검색 결과가 다시 나타날 때까지 숨은 탭을 조작할 수 없습니다.
`Esc`로 필터를 지우거나, 필터를 적용한 뒤 `/`로 검색어를 수정하세요.

모든 스트립이 같은 글자를 씁니다. 해당 액션이 없는 탭은 그 행을 빼고, 그 글자를 다른 데
쓰지 않습니다.

| 키 | 동작 | 단축키 |
|-----|--------|--------------|
| `n` | 새 서브탭 | `Ctrl-N` |
| `w` | 서브탭 닫기 (마크된 것 전부) | `Ctrl-W` |
| `d` | 서브탭 복제 | |
| `e` | 서브탭 이름 변경 | 스트립에서 `e` |
| `t` | 현재 서브탭 마크 / 해제 | 스트립에서 `t` |
| `f` | 서브탭 검색(`⌕` 피커) | 스트립에서 `f`, 어디서나 `⇧0` |
| `/` | 스트립 필터 (이름 / 호스트 / 메서드 / 태그) | 스트립에서 `/` |
| `T` | 필터가 보여주는 서브탭 전부 마크 | 스트립에서 `⇧T` |
| `N` | 서브탭 마크 해제 | 스트립에서 `Esc` |
| `g` | 서브탭 태그 (Repeater) | |

`Ctrl-N`과 `Ctrl-W`는 해당 행 옆에 표시되며, 이 탭들의 어느 패널에서도 동작합니다. Miner와 Sequencer는 실행으로 세션을 만들므로 `n`이
없습니다.

패널에서는 `T` `T`가 서브탭 전부를 마크하므로(예전에는 `T` 하나였습니다), 예전 습관대로 눌러도 맞는 카드가 열립니다.
메뉴의 `t`는 스트립의 `t`와 같이 지금 서브탭을 마크하므로, Repeater의 태그는 어느 스트립 키와도
겹치지 않는 `g`에 있습니다.

아홉 글자는 해당 탭의 COMMON 행에서 예약됩니다. COMMON은 스트립에서 펼쳐진 버킷과 같은 카드를
쓰기 때문이며, COMMON 행이 이를 어기면 gori가 시작하지 않습니다. 패널에서는 버킷이 한 단계
아래에 있으므로 패널의 행은 이 글자를 쓸 수 있습니다. 거기서 쓸 수 없는 글자는 Sub-tabs…
행의 `T`뿐입니다. 모든 패널이 버킷 전체를 그리던 때 아홉 글자를 내준 패널 동작은 당분간 다른
글자를 그대로 씁니다. Repeater/Fuzzer 편집기의 Mark word와 JWT·Cookie의 렌즈 토글(지금은
`Ctrl-K`와 `Ctrl-T`의 [팔레트 전용](#palette-only) 동작), JWT와 Cookie의 OUTPUT 복사(`C`),
Notes의 `$EDITOR`(`o`)입니다.

### 의도 하나에 글자 하나 {#one-intent-one-letter}

여러 탭에 반복되는 동작은 그 동작이 있는 모든 탭에서 같은 메뉴 글자를 씁니다. 글자는 소스의
표 하나(`Verb::Lexicon`)에서 오므로, 두 탭의 글자가 서로 달라질 수 없습니다.

| 키 | 동작 |
|-----|--------|
| `/` | 이 목록 필터 |
| `d` | 선택한 행 삭제 또는 해제 |
| `x` · `v` | 줄 선택 · 선택 해제 |
| `y` · `Y` · `S` | 복사 · 다른 형식으로 복사… · 선택 영역 보내기… |
| `t` · `T` · `N` | 마크 · 전부 마크 · 마크 해제 (규칙 목록에서 `t`는 켜기/끄기) |
| `o` | 선택한 행 열기 (`↵`의 별칭) |
| `a` · `e` | 추가 · 편집. 대부분의 탭에서 `a`는 이슈 등록도 맡습니다 |
| `r` · `s` | 실행·전송·다시 읽기 (`Ctrl-R`의 메뉴 대응) · 중지, A ⇄ B 맞바꾸기, 스코프 렌즈, 이슈 심각도 지정 |
| `E` | 내보내기 |
| `K` | 워크벤치 입력 비우기 (먼저 확인을 묻습니다) |
| `I` | `§` 마커 삽입 |
| `C` | `§` 마커 전부 지우기 · 이슈 상태 설정 · 규칙 복제 |
| `L` · `H` | Link…(이슈나 노트에 첨부, 또는 링크 관리) · 호스트를 스코프에 추가 |
| `O` · `M` · `V` | OAST 페이로드 삽입(History에서는 복사) · 이 응답을 모킹 · 이슈의 CVSS 설정 |
| `X` | 탭 비우기 (먼저 확인을 묻습니다). 다른 용도로는 쓰지 않습니다 |

`/` `d` `x` `y` `Y` `S` `t` `T` `N`과 `X`는 **예약**입니다. 그 동작이 있는 탭에서는 다른 행이 그 글자를 쓰지 않습니다.
나머지는 그 동작이 있는 곳에서는 그 동작의 글자이고, 없는 탭에서는 탭 고유의 행이 써도 됩니다.
`X`는 비우기이므로 Rewriter와 Colormarker의 **Enable/disable everywhere**는 `T`입니다.

그 글자를 직접 바인딩하지 않는 탭에서는 어떤 행도 `c`나 `i`를 쓰지 않습니다. 거기서 `Space`를 빠뜨린
입력은 전역 키로 넘어가는데, 그 두 키는 캡처를 멈추고 모든 트래픽을 잡아 둡니다. 상태 설정,
규칙 복제, 마커 지우기는 대신 `C`이고, Diff의 **Add issue**는 자기 `⇧F`와 같은 `F`입니다.

### Send flow to… {#send-flow-to}

선택한 플로우를 다른 도구로 넘기는 동작은 **`>` Send flow to…** 한 행이고, 누르면 두 번째 카드가
열립니다. 그 안에서는 도구마다 모든 탭에서 같은 글자를 씁니다.

| 키 | 플로우를 보내는 곳 |
|----|--------------------|
| `r` | Repeater |
| `f` | Fuzzer |
| `c` | Comparer |
| `m` | Miner (Params 탭의 Mine parameters도) |
| `s` | Sequencer |
| `a` | Authorize |
| `D` | Discover |
| `S` | Steps |
| `b` | 브라우저 (Open response in browser) |

History, Sitemap, Repeater 탭, Fuzzer 결과 어디서든 `Space` `>` `c`가 Comparer로 보냅니다.
탭은 자기가 보낼 수 있는 도구만 보여줍니다. 글자는 **Send selection to…** 카드(`S`)와 같습니다.
두 카드 모두 Sequencer가 `s`이고, Decoder가 거기서 `d`를 쓰므로 Discover는
`D`입니다.

- **`>`만 눌러도 이 카드가 열립니다.** 이 행이 있는 모든 탭에서 `>` `f`는 `Space` 없이 Fuzzer로
  보내고, `Space`를 빠뜨려도 같은 카드에 도착합니다. `>`를 다른 동작에 쓰는 탭은 없습니다.
- **Send to Repeater는 원래 글자도 유지합니다.** History, 상세, Sitemap, Probe, Evidence,
  이슈에서는 `r`, `r`이 탭을 실행하는 Fuzzer와 Miner에서는 `R`입니다.
- `>` 행은 탭에 보내기 동작이 있으면 선택한 것이 없어도 그려집니다. 그때 카드는
  **nothing here right now**라고 보여주므로, `Space` `>` `r`을 빠르게 쳐도 아래 패널로 새지
  않습니다.
- `Esc`나 `Backspace`는 한 단계 뒤로 가고, `Esc`를 한 번 더 누르면 닫힙니다. 그 밖의 키는 첫
  단계에서와 마찬가지로 메뉴 전체를 닫습니다.
- 제목은 `SPACE › SEND FLOW TO`이고, 표시한 행이 있으면 `· 3 MARKED`가 붙습니다.
- 직접 키는 그대로입니다. Repeater로 `Ctrl-R` / `r`, Fuzzer로 `⇧I`가 여전히 동작합니다.

History에서 이 동작들은 예전에 `c` `z` `m` `q` `u` `d` `⇧B`였습니다. Discover가 `d`에서
빠졌으므로 삭제는 맨 키와 같은 `d`입니다. 상세의 삭제도 `d`입니다.

### Display…와 Protocol… {#display-protocol}

토글은 카드 두 장에 들어 있습니다. <strong>`Z` Display…</strong>는 패널이 내용을 그리는 방식을 바꾸는
토글이고, <strong>`P` Protocol…</strong>은 Repeater나 Fuzzer 요청이 보내는 내용을 바꾸는 토글입니다. 요청
자체를 고쳐 쓰는 동작(pretty-print request, `Ctrl-U` 등)은 토글이 아니므로 두 카드 어디에도
들어가지 않습니다.

| Display… | | Protocol… | |
|-----|---|-----|---|
| `x` | 헥스 (History 상세, Repeater 두 패널) | `2` · `3` | HTTP/2 · HTTP/3 |
| `p` · `u` · `b` | Pretty · Unicode 이스케이프 · 공백 | `s` | SNI 재정의 |
| `d` · `e` | 응답 diff · envelope/decoded | `c` | Content-Length 자동 계산 |
| `s` · `f` · `c` | 정적 자산 · follow · Columns… (Fuzzer는 Extractors…) | `w` | Sec-WebSocket-Key 재사용 |
| `g` · `q` · `J` | id 접기 · 쿼리 접기 · JS 참조 | `r` · `f` | gRPC reframe · gRPC 필드 편집기 |
| `m` · `v` · `G` | Fuzzer: 매치만 · 분포 · 응답 모양별 묶기 | `t` | TLS 지문 |
| `t` · `z` | Comparer: 요청/응답 · 변경 없는 구간 접기 | `o` · `b` | WebSocket 라이브 세션 · Engine.IO 하트비트 |
| `a` | 모두 보기: Probe의 닫힌 탐지 결과, Params 탭의 표준 헤더, DOM 탭의 출처 없는 쓰기 | | |
| `C` | Probe: 체크별(기본), 사이트별로 묶기 또는 끄기 | | |
| `U` | Sitemap: [아직 테스트하지 않은 엔드포인트만](/ko/guide/proxy/#untested) | | |
| `S` | History 상세: 요청과 응답 나란히(기본 켜짐, 저장됨) | | |
| `r` | 응답의 [반사된 값](/ko/guide/proxy/#reflected-values) 표시. History 상세와 Repeater 공통(저장됨) | | |

두 카드는 **sticky**입니다. 행을 실행하면 카드가 같은 행에서 다시 열리므로 한 번에 여러 개를
바꿀 수 있습니다. 각 행은 상태를 보여줍니다. `●`는 켜짐, `○`는 꺼짐, TLS 프리셋 이름 같은 값도
있습니다. `Esc`로 닫습니다. 행이 SNI 필드, gRPC 필드 목록, 요청 헥스 편집기, 컬럼 편집기 같은
화면을 열었거나 포커스를 옮겼다면 카드는 다시 열리지 않습니다.

- **`⇧Z`와 `⇧P`만 눌러도 카드가 열립니다.** `>`와 같습니다. `Space` 없이 `Z` `c`를 쳐도
  캡처를 멈추는 맨 `c`가 아니라 Columns…에 도착합니다.
- Display…는 `V`가 아니라 `Z`입니다. `vim` 키셋에서는 이 토글이 있는 모든 패널에서 `⇧V`가 줄을
  선택하므로, `Space`를 빠뜨리면 카드 대신 선택이 일어납니다.
- Fuzzer의 **Cycle sort**는 결과를 읽을 때 가장 자주 누르는 행이라 직접 행(`Space` `o`)으로
  남습니다.
- 직접 키는 그대로입니다. `Ctrl-X` 헥스(Repeater에서는 포커스가 있는 패널의 것: 요청의 헥스 편집이나
  응답의 헥스 덤프이며, 두 행 모두 이 키를 보여줍니다), `p` pretty, `u` Unicode, `b` 공백, `⇧D` diff,
  `Ctrl-T` envelope, `a` 모두 보기, `Ctrl-V` HTTP/2, `Ctrl-S` SNI, `Ctrl-L` Content-Length 자동 계산.
  HTTP/3에는 직접 키가 없습니다. `P` `3`으로 바꾸며, HTTP/3 요청에서 `Ctrl-V`를 누르면 HTTP/1.1로 돌아갑니다.

헥스는 예전에 History 상세에서 `e`, Repeater 요청 패널에서 `x`, 응답 패널에서 `h`였고 이제
셋 모두 `Z` `x`입니다. Probe의 **Show closed**와 Params 탭의 **All headers**는 `Space` `a`였고
이제 `Z` `a`이며, Params의 Mine parameters는 `Space` `m`에서 `>` `m`으로 옮겼습니다. 맨 `a`와
`m`은 그대로 동작합니다. Fuzzer의 결과 저장은 더 이상 `P`가 아닙니다. 내보내기 코드인 `⇧E`이며, [팔레트 전용](#palette-only)입니다.
History 상세에는 **Copy flow** 행이 없습니다. REQUEST 패널에서 `Space` `Y`(Copy as…)의
**Raw request**가 같은 텍스트입니다.

## 에디터 키셋 {#editor-keysets}

gori의 텍스트 패널은 **모달**입니다. `Esc`와 `i`로 READ와 INSERT를 오가고, READ에서는 맨 글자가 명령입니다. 기본으로 제공되는 문법은 helix 형태로, 먼저 선택하고 그다음 동작합니다. `x`로 줄을 선택한 뒤 `y`로 복사하거나 `d`로 지우고, `p`로 붙여넣습니다. vim에서는 같은 편집을 `yy`, `dd`, `p`, 또는 `V` 다음 `y` / `d`로 씁니다.

**Settings → Editor & Keys → Key Behavior → Editor keyset**(`Ctrl-,`) 또는 팔레트의 <strong>`Settings: Key Behavior`</strong>에서 전환합니다. 팔레트(`Ctrl-P`)에 `vim`, `helix`, `keyset`을 입력해도 이 항목이 나옵니다. 첫 실행 마법사(`gori wizard`)는 키셋을 묻지 않습니다. Review 스텝에서 현재 키셋과 이곳을 알려 줍니다. Editor keyset 아래의 **Keyset playground** 행은 시험 중인 키셋으로 동작하는 세 줄짜리 연습 패드를 열고, 그 키셋의 READ 모드 키를 모두 그 아래에 보여 줍니다. 고르기 전에 `x` `d`와 `dd`를 직접 눌러 볼 수 있습니다. `↑`/`↓`로 키셋을 바꾸고, `⇥`, `↵`, 아무 글자를 누르면 패드로 들어갑니다. playground는 키셋을 바꾸지 않습니다. 키셋은 바로 위의 Editor keyset 행에서 고르세요. 패드에서 복사한 내용은 gori의 붙여넣기 레지스터에만 남고 클립보드에는 들어가지 않으며, playground는 닫힐 때 레지스터를 원래대로 되돌립니다.

<figure class="tui-shot">
  <img src="/images/tui/keyset-playground.svg" alt="Keyset playground에서 vim-ish로 연습 중인 모습. 한 줄이 선택되어 있고 아래에 READ 단축키가 표시됩니다." width="1206" height="592" loading="lazy" decoding="async">
  <figcaption><strong>vim-ish</strong>를 고르고 <code>Tab</code>으로 연습 칸에 들어가 <code>Shift+V</code>로 한 줄을 선택해 보세요. 저장된 키셋은 그대로 유지됩니다.</figcaption>
</figure>

| 키셋 | 줄 선택 | 줄 삭제 | 줄 복사 | 붙여넣기 | 실행 취소 | 다시 실행 | 찾기 | 뒤에 삽입 | 맨 위 / 맨 아래 |
|------|---------|---------|---------|----------|-----------|-----------|------|-----------|-----------------|
| **helix-ish** (기본) | `x` | `x` 다음 `d` | `x` 다음 `y` | `p` | `Ctrl-Z` | `⇧U` | `Ctrl-F` | — | — |
| **vim-ish** | `⇧V` | `dd` | `yy` | `p` | `u` | `⇧U` | `/` | `a` | `g` / `⇧G` |

표에 없는 것은 gori가 이미 vim과 같게 쓰고 있어 두 키셋에서 동일합니다. `i`로 INSERT에 들어가고, `Esc`로 나오고, `Ctrl-G`로 줄로 이동하고, 화살표에 `Shift`를 더해 선택을 넓힙니다. READ에서는 모든 텍스트 패널에서 `h` `j` `k` `l`이 화살표처럼 커서를 움직이고, `⌥←` / `⌥→`(Linux와 Windows에서는 `Ctrl`)는 단어 단위로 이동합니다. 삭제와 복사 키는 줄뿐 아니라 어떤 선택에도 작용합니다. `vim-ish`에서 `⇧V` 다음 `d`나 `y`는 vim과 같이 동작합니다.

줄 선택은 넓혀도 줄 단위를 유지합니다. 두 키셋 모두 `⇧↑` / `⇧↓`가 한 줄씩 더하고, `vim-ish`에서는 그냥 `j` / `k`도 그렇게 하므로 `⇧V` `j` `j` `d`는 세 줄을 지웁니다. 옆으로 움직이면 보통의 문자 선택이 됩니다. 두 키셋 모두 READ 선택 위에서 `Esc`를 누르면 선택이 풀립니다. `Esc`를 한 번 더 누르면 전처럼 패널에서 나갑니다.

`vim-ish`에서는 READ에서 `w` / `b`로 단어 단위 이동을 하고, `⇧A` / `⇧I`로 커서가 있는 줄의 끝 / 처음에서 입력을 시작합니다.

### READ에서 삭제와 붙여넣기 {#read-edits}

모든 텍스트 에디터 패널에서 동작합니다. Repeater 요청, Fuzzer 템플릿, Intercept 에디터, Notes, 이슈 노트, Project 설명, Decoder·JWT·Cookie 입력입니다.

- **삭제**(선택 뒤 `d`, `vim-ish`에서는 `dd`)는 텍스트를 지우고 `p`로 붙여넣을 수 있게 보관합니다. 줄 전체를 선택했다면 줄바꿈까지 함께 지워 빈 줄이 남지 않습니다.
- **붙여넣기**(`p`)는 마지막으로 복사하거나 지운 것을 캐럿 뒤에 되돌려 놓습니다. 줄 단위로 가져온 것은 캐럿이 있는 줄 아래에 새 줄로 들어갑니다. 그 밖의 것은 줄 안에 삽입됩니다.
- `p`가 붙여넣는 내용은 gori 자체의 **붙여넣기 레지스터**에 있습니다. gori의 모든 복사(`y`와 복사 선택기)와 모든 삭제가 이 레지스터를 채웁니다. 터미널이 클립보드 내용을 돌려주지 않거나 먼저 확인을 요구하므로 시스템 클립보드는 읽지 않습니다. 다른 프로그램의 텍스트는 지금처럼 터미널 붙여넣기로 가져오세요. 그러면 INSERT가 저절로 열립니다. 삭제는 시스템 클립보드를 덮어쓰지 않습니다.
- READ에서 한 편집도 평범한 편집이고, 패널은 직접 입력한 것과 같이 다룹니다. Repeater는 `Content-Length`를 맞추고, Fuzzer는 `§` 마커를 계속 보호하며, 노트와 이슈 노트는 `Esc`처럼 저장됩니다. `Ctrl-Z`(`vim-ish`에서는 `u`)는 삭제를 한 번에 되돌리고, 붙여넣기는 그 패널에서 터미널 붙여넣기가 되돌아가는 방식대로 되돌립니다. 대부분 한 번이지만, 붙여넣기를 키 단위로 받는 Project 설명과 이슈 노트에서는 줄 단위로 되돌아갑니다.
- 선택이 없으면 `helix-ish`의 `d`는 지우지 않고 그렇다고 알려 줍니다. `vim-ish`에서는 첫 `d`나 `y`가 두 번째 키를 기다립니다. 다른 키를 누르면 취소되며, `Esc`는 메시지 없이 취소합니다. `vim-ish`에서 선택 없이 누른 `y`는 패널 전체를 복사하지 않고 `yy`를 기다리므로, 전체 복사에는 `Ctrl-Y`를 쓰세요.
- 읽기 전용 패널은 자기 글자를 유지합니다. Repeater 응답과 History 상세에서 `p`는 여전히 **Pretty bodies**입니다.

### 실행 취소와 다시 실행 {#undo}

`Ctrl-Z`는 글자를 입력하는 모든 곳에서 마지막 편집을 취소합니다. 텍스트 에디터, `TARGET`과 `SNI`, `/` 필터, 찾기·이름 바꾸기·태그 프롬프트, 폼과 설정의 입력 칸, `Ctrl-X`로 여는 바이트 에디터가 모두 해당합니다. 입력한 글자는 단어 단위로 취소됩니다.

**다시 실행**은 취소한 편집을 되살립니다. 에디터 패널에서는 READ의 `⇧U`입니다. `Ctrl-⇧Z`는 READ, INSERT, 한 줄 입력 칸에서 모두 동작하지만, 터미널이 이 키를 구별해 보내야 합니다. 일부 터미널은 `Ctrl-Z`로 보내므로 한 단계가 더 취소됩니다. 그때는 `Esc`를 누른 뒤 `⇧U`를 쓰세요. 새로 편집하면 다시 실행할 내용이 사라지고, 남은 것이 없으면 상태줄에 `nothing to redo`가 표시됩니다.

칸마다 기록이 따로 있으므로 `TARGET`에서 취소해도 요청은 바뀌지 않습니다. **Follow redirect** 뒤에는 요청에서 한 번 취소하거나 다시 실행하면 요청과 대상이 함께 움직입니다.

### 키셋은 매핑이지 에뮬레이션이 아닙니다 {#a-keyset-is-a-mapping-not-an-emulation}

키셋은 몇 가지 정해진 에디터 동작의 **키 재정의 묶음**입니다. [OS 기본 프로파일](#os-default-profiles)과 같은 메커니즘을 한 층 위에 얹은 것입니다. 연산자 뒤의 모션도, 반복 횟수도, 텍스트 오브젝트도, 이름 붙은 레지스터도, gori의 패널에 없는 편집 연산도 추가하지 않습니다. READ 모드 패널에는 캐럿, 선택 영역, 복사, 삭제, 붙여넣기가 있고, 키셋은 이것들에만 키를 붙입니다.

다음 vim 표기는 제공하지 않습니다.

- **`dd`와 `yy`를 뺀 `gg` 등 두 키 시퀀스 전부.** gori의 키 조합은 한 번의 키 입력입니다. `dd`와 `yy`만 예외로, 첫 입력이 두 번째를 기다립니다. `g` 하나가 패널 맨 위입니다. `d`와 `y`는 모션을 받지 않으므로 `dw`, `dj`, `d2d`는 취소됩니다.
- **`$`와 `0`.** `$`는 네 번째 서브탭으로 이동하는 `⇧4`로 들어오고, `0`은 Go to tab을 엽니다. 에디터가 둘 중 하나를 가져가면 텍스트 패널 안에서 그 키를 잃습니다. 줄 끝과 처음은 두 키셋 모두 `End`와 `Home`으로 갑니다.
- **`:42`를 포함한 `:` 명령.** 맨 `:`는 gori 자체의 명령줄로 [예약](#reserved-keys)되어 있으므로, go-to-line은 두 키셋 모두에서 `Ctrl-G`로 남습니다.
- **`x`, `D`, `P`, `o`, `J` 등 vim의 나머지 편집 키.** gori의 READ 모드 편집은 삭제와 붙여넣기입니다. 나머지는 INSERT에서 일어납니다.
- **규칙 목록의 활성/비활성**(Colormarker, Probe rules, OAST providers, Rewriter). 넷 모두 `t`입니다. 선택이 아니므로 어떤 키셋도 옮기지 않습니다.
- **Intercept 큐의 줄 선택.** 키가 없습니다. 그 패널에서는 Space 메뉴로 실행하고, 키셋은 있는 키의 표기만 바꾸므로 키를 새로 주지 않습니다.

### 재정의 순서 {#the-override-order}

가장 구체적인 것부터 네 겹입니다.

```text
직접 지정한 재바인딩  >  키셋  >  OS 기본 프로파일  >  기본 제공 키 조합
```

`vim-ish`를 고른 뒤 [Key Bindings 에디터](#editing)에서 동작 하나를 재지정하면, 그 하나는 지정한 자리에 남습니다. 행의 "기본값으로 되돌리기"는 현재 키셋의 표기로 되돌아가며, 기본 제공 키로 돌아가지 않습니다.

하단 안내, Help 탭, 커맨드 팔레트, Space 메뉴, Key Bindings 에디터는 현재 키맵을 따릅니다. `vim-ish`에서 Notes의 READ 모드에는 `/:Find`가 표시됩니다. INS 모드에서 `/`는 글자로 입력되므로 Find의 조합 키가 표시됩니다. `⇧V`는 Select line이 이미 사용하므로 다른 동작에 지정할 수 없습니다.

### Space 메뉴의 글자는 건드리지 않습니다 {#it-does-not-touch-the-space-menus-letters}

키셋은 패널에서 누르는 키를 옮기고, [Space 메뉴](#space-menu)가 각 행 앞에 붙이는 글자는 옮기지 않습니다. 개별 재지정도 같은 규칙을 따르므로 메뉴 글자는 바뀌지 않습니다. `vim-ish`에서도 메뉴는 Select line 앞에 여전히 `x`를 붙이고, 그 옆에 실제 키 조합을 함께 보여 줍니다.

```text
│ x Select line   ⇧V │
```

카드에 둘 다 나옵니다. 아홉 개 `SUB-TABS` 글자(`n` `w` `d` `e` `t` `f` `/` `T` `N`, 패널에서는 **Sub-tabs…** 안)도 어떤 키셋을 고르든 모든 스트립에서 같은 뜻입니다. 메뉴는 모달이고 키셋은 키맵에만 쓰므로 둘은 충돌할 수 없습니다.

`/`도 마찬가지로 `SUB-TABS` 글자이면서 `vim-ish`의 찾기 키입니다. 메뉴 글자는 카드가 떠 있는 동안 스트립에 작용하고, 키 조합은 지금 있는 텍스트 패널을 검색합니다. 겹치는 패널 키 하나는 Repeater의 읽기 전용 응답에서 쓰는 `u`입니다. 표시 전용 JSON 유니코드 디코딩을 켜고 끕니다. 요청 편집기는 여전히 Editor 스코프에 있어 `u`가 실행 취소입니다. `validate_chords!`는 부팅 시 같은 스코프 안의 충돌을 검사하며, 이 교차 스코프 예외는 `spec/verb/keyset_spec.cr`에 고정했습니다.

몇몇 메뉴 글자는 편집기 패널에서 `vim-ish` 모션이기도 합니다. Auto-mark `a`(append), Repeater·Cookie·이슈 상세의 `g`(맨 위), Send race `⇧G`(맨 아래), Set CVSS `V`(줄 선택), Insert marker `⇧I`와 Probe active `⇧A`(줄 끝·처음에서 입력 시작)입니다. 그 앞의 `Space`를 빠뜨리면 키는 vim이 하는 대로 동작하며, 이동하거나 선택하거나 입력을 시작할 뿐 보내거나 쓰거나 지우지 않습니다. 편집 글자도 두 키셋 모두에서 겹칩니다. 텍스트 에디터 안에서 `d`, `y`, `p`는 에디터의 글자이므로, 메뉴의 `d`(이슈 노트의 Delete issue)나 `y`(Copy) 앞의 `Space`를 빠뜨리면 그 패널의 텍스트를 편집하거나 복사하고, 그렇다고 알려 주며, 실행 취소로 되돌릴 수 있습니다. 패널에서 그 밖의 동작에 걸리는 메뉴 글자는 허용하지 않습니다.

### 무엇을 고르든 그대로인 것 {#what-still-works-whatever-you-pick}

`vim-ish`에서도 `Ctrl-Z`는 INSERT 안에서 계속 실행 취소입니다. 그 가드가 모든 텍스트 에디터에서 키맵보다 먼저 동작하기 때문입니다. 다시 실행은 READ의 `⇧U`입니다. `Ctrl-F`도 INSERT를 포함해 계속 찾기 프롬프트를 엽니다. `/`는 READ에서 그 옆에 추가될 뿐입니다. 에디터 옆의 읽기 전용 패널(Repeater 응답, Fuzzer 결과, Decoder 출력)에서 `i`는 두 키셋 모두에서 메시지와 함께 거절됩니다.

## 예약된 키 {#reserved-keys}

터미널이나 gori가 쓰는 일부 키는 재지정할 수 없습니다.

- **종료**: `Ctrl-C`, `Ctrl-D`.
- **명명된 키와 구별 불가**: `Ctrl-M` / `Ctrl-J` (Enter), `Ctrl-I` (Tab), `Ctrl-H` (Backspace), `Ctrl-[` (Escape).
- **구조적**: `Enter`, `Esc`, `Tab`, `Backspace`, `Space`(Space 메뉴 리더), 맨 `:`(명령줄).
- **키맵보다 먼저 점유되는 gori 단축키**: `Ctrl-G` (go to line), `Ctrl-F` (find, `Tab`으로 find & replace), `Ctrl-B` (reveal whitespace), `Ctrl-E` (external editor), `Ctrl-P` (command palette), `Ctrl-N` (new repeater/fuzz/note), `Ctrl-W` (서브탭 닫기, 마크가 있으면 전부), `Ctrl-Z` (undo. 모든 텍스트 에디터가 소비합니다: Repeater, Fuzzer, Notes, Issues, Intercept, Decoder, JWT, Cookie, Rewriter, Project 설명), `Ctrl-,` (Settings), `Ctrl-1`…`Ctrl-9` (switch sub-tab, `⇧1`-`⇧9`의 **별칭**입니다. [숫자 키 패밀리](#digits) 참고). 이 키들은 키맵보다 먼저 하드코딩된 가드로 처리되므로, 여기에 바인딩해도 발동하지 않습니다. 같은 이유로 **Command palette**, **Reveal whitespace**, **Quit**, **Back to projects**, 각 탭의 **New …**(Repeater, Fuzzer, Decoder, JWT, Cookie, Notes, Comparer)와 서브탭 닫기 동작은 에디터에 나열되지 않습니다. 그 키는 고정입니다.

  이 패밀리에서 개별 키를 옮길 수는 없지만, 패밀리 전체에 두 번째 모디파이어를 줄 수는 있습니다. 아래 [커맨드 모디파이어](#command-modifier)를 참고하세요.

  `Ctrl-G` / `Ctrl-F`는 포커스가 있는 여러 줄 패널에 적용됩니다. Repeater의 요청/응답, History 상세, Intercept 편집기, Notes, Project 설명, Decoder의 INPUT/OUTPUT, Fuzzer의 템플릿/결과 상세입니다. 편집 가능한 여섯 곳에서는 `Tab`이 find를 find & replace로 바꿉니다. 나머지는 읽기 전용이고, 프롬프트가 교체를 제안하지 않고 그렇다고 알려줍니다. `Ctrl-F`는 마지막 검색어를 선택한 상태로 열고 일치하는 곳을 강조합니다. `↵`는 첫 일치 항목으로 이동하고, 입력하면 검색어가 바뀝니다.

`Ctrl-S` 같은 흐름 제어/시그널 키 조합은 예약되어 있지 않습니다. gori는 터미널을 raw 모드로 실행하므로 이 조합도 앱에 도달합니다(Repeater의 SNI 토글은 `Ctrl-S`로 제공됩니다).

## OS 기본 프로파일 {#os-default-profiles}

`←` / `→` 프로파일 선택기는 새(재정의되지 않은) 바인딩이 어떤 **기본** 키 세트를 사용할지 고릅니다. `auto`(gori가 빌드된 플랫폼을 따름), `macOS`, `Linux`, `Windows` 중 하나입니다. 직접 지정한 재바인딩은 OS와 무관하게 항상 선택한 프로파일 위에 얹힙니다.

현재 OS별 기본값은 동일합니다. 터미널에서 `Ctrl`+글자 조합은 macOS, Linux, Windows 모두에서 애플리케이션에 도달하며, 위험한 키는 위의 예약된 제어 문자들입니다(어디서나 차단됨). 프로파일은 터미널별 충돌이 생겼을 때 디스패치를 건드리지 않고 바로잡기 위해 있습니다. `auto`를 쓰세요.

## 커맨드 모디파이어 {#command-modifier}

*예약된 키*에 나열된 키 조합 패밀리는 키맵보다 먼저 하드코딩된 가드가 소비하기 때문에 고정입니다. 터미널이 Ctrl 형태를 전달하지 않으면 문제가 됩니다.

- **`Ctrl-1`…`Ctrl-9`는 상당수 터미널에서 전달 불가**입니다. 대응하는 제어 문자가 없어서 서브탭 점프가 도착하지 않습니다. 없어도 됩니다. 서브탭 점프의 기본 키는 `⇧1`-`⇧9`이고([숫자 키 패밀리](#digits)), 서브탭 스트립에서는 어느 칩에 있든 `f`로 열려 있는 서브탭 전체를 나열·검색할 수 있습니다. 스트립 왼쪽 끝의 `⌕`도 같은 목록을 엽니다. 클릭하거나, 첫 칩에서 `←`를 누르면 됩니다.
- **멀티플렉서가 키 조합을 먼저 가로챕니다.** tmux의 기본 프리픽스는 `Ctrl-B`인데, gori도 reveal-whitespace로 씁니다.

**Settings → Editor & Keys → Key Behavior → Command modifier**(`Ctrl-,`), 또는 팔레트의 <strong>`Settings: Key Behavior`</strong>에서 이 패밀리의 모디파이어를 `Ctrl`과 `Option (⌥)` 중에서 고릅니다. Ctrl을 유지한 채 별칭을 추가합니다. Option을 고르면 `⌥P`와 `^P` 모두 팔레트를 엽니다. 바뀌는 것은 표시뿐입니다. 상태 힌트, Help 탭, 팔레트가 모두 `⌥P`, `⌥N`, `⌥1-9`로 표시됩니다.

| 모디파이어 | 동작 |
|-----------|------|
| `Ctrl` (기본) | `^P` `^N` `^W` `^G` `^F` `^B` `^E` `^Z` `^,` `^1`-`^9` |
| `Option (⌥)` | 위 전부 **더하기** `⌥P` `⌥N` `⌥W` `⌥G` `⌥F` `⌥B` `⌥E` `⌥Z` `⌥,` `⌥1`-`⌥9` |

Ctrl이 계속 동작하므로 Option을 골라도 팔레트에 못 들어가는 상황은 생기지 않습니다. **macOS에서는 터미널이 Option을 Meta/Esc+로 보내도록 설정해야** 합니다. 그러지 않으면 `⌥P`가 `π`로 도착해 아무 일도 일어나지 않습니다.

- **Terminal.app**: 설정 → 프로파일 → 키보드 → *Option을 Meta 키로 사용*
- **iTerm2**: Settings → Profiles → Keys → Left/Right Option key → *Esc+*

에디터에서 이미 재지정할 수 있는 키 조합(`^R` send, `^S` SNI 등)은 건드리지 않습니다. 이런 조합은 동작별로 재지정하세요. 이 패밀리의 `Option` 조합(예: `alt-n`)에 어떤 동작을 바인딩해 뒀다면, 별칭을 켜는 순간 가려집니다. 가드가 이기고 해당 동작은 기본값으로 되돌아가며, 저장 토스트가 그 동작을 알려줍니다.

첫 실행 마법사의 Review 스텝에서도 이 값을 요약해 보여주므로, 앱에 들어가기 전에 모디파이어를 고를 수 있습니다.

## 저장 위치 {#where-its-stored}

`~/.gori/settings.json`(디렉터리는 `$GORI_HOME`으로 재정의)의 `hotkeys` 블록에, 필요한 값만 담아 저장됩니다. 변경한 바인딩만 동작 id별 키 조합 라벨 목록으로 기록되며, 빈 목록은 명시적 바인딩 해제입니다.

```json
{
  "hotkeys": {
    "os": "auto",
    "command_modifier": "alt",
    "keyset": "vim",
    "bindings": {
      "rules.edit": ["g"],
      "scope.edit": []
    }
  }
}
```

`command_modifier`는 `"ctrl"`(기본) 또는 `"alt"`이고, `keyset`은 `"helix"`(기본) 또는 `"vim"`입니다. [에디터 키셋](#editor-keysets)을 참고하세요. 둘 다 알 수 없는 값은 키가 없는 상태가 아니라 기본값으로 되돌아갑니다. 손대지 않은 설치본은 `hotkeys` 블록을 쓰지 않습니다.

없는 동작은 프로파일 기본값을 사용합니다. 알 수 없는 id와 파싱할 수 없는 키 조합은 로드할 때 무시되므로, 손으로 고친 파일이나 다른 버전의 파일도 로드됩니다.

## 제약 {#limitations}

- 동작의 **주** 키 조합만 표시/편집됩니다. 탐색 별칭(예: `j` / `k`의 화살표 키 중복)은 나열되지 않습니다.
- 재지정 가능한 키 조합을 표시하는 모든 화면은 유효 키맵에서 읽습니다. **커맨드 팔레트**, **Space 메뉴**, **Help** 탭과 팝업, 상태 표시줄의 힌트 스트립, 빈 상태 카드가 여기에 해당합니다. 리터럴로 남는 것은 동작(verb)이 아닌 키입니다. 예약된 `^P` / `^N` / `^W` / `^1-9` 계열과 구조 키(`esc`, `↵`, 화살표, `↹`)가 그렇습니다.
- 단축키를 바꿔도 Space 메뉴에서 명령 왼쪽에 표시되는 글자는 그대로입니다.
- **서브탭 스트립**이 어떤 동작에 글자를 바인딩해 두었다면 메뉴도 같은 글자로 그 동작을 씁니다. `t`는 서브탭 마크, `f`는 서브탭 목록·검색, `⇧T`는 스트립 전체 마크, `e`는 이름 변경입니다. Repeater·Fuzzer·Miner·Sequencer에서 `r`은 `Ctrl-R`의 메뉴 대응인 Run/Send이므로, 스트립의 이름 변경(원래 `r`)은 메뉴와 같은 `e`이고 스트립의 `r`은 아무 동작도 하지 않습니다. 전체 표는 [Space 메뉴](#space-menu)를 참고하세요.
- 에디터 동작은 개별로도, [에디터 키셋](#editor-keysets)으로 한 벌씩도 재지정할 수 있습니다. 재지정 에디터는 하드코딩된 가드가 먼저 응답하는 몇 개를 옮기지 않습니다. `Esc`(READ로 복귀), `Ctrl-Z`, `Ctrl-F`, `Ctrl-G`입니다. 이 키들은 Help 시트에 실려 있고, 키셋은 여기에 두 번째 맨 글자 표기를 줄 수 있습니다. `vim-ish`의 `u`와 `/`가 그렇게 동작합니다.
- 탐색 가능한 컨텍스트에서 <strong>`?`</strong>를 누르면 지금 있는 패널 위에 키 치트시트가 팝업으로 열리고, 그 탭의 섹션부터 보여줍니다. 팝업 안에서 <strong>`?`</strong>를 한 번 더 누르면 전체 **Help** 탭으로 갑니다.

## 다음 단계 {#next-steps}

- [Settings](/ko/guide/settings/): Settings 모달과 그 안의 모든 섹션
- [Themes](/ko/guide/themes/): 같은 방식으로 컬러 테마를 전환하거나 만듭니다
- [Configuration Reference](/ko/reference/config/): `settings.json`의 `hotkeys` 키
