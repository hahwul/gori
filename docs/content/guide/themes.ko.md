+++
title = "TUI 테마"
description = "기본 제공 테마를 바꾸거나 직접 만든 테마를 추가하는 방법을 설명합니다."
weight = 100

[extra]
group = "커스터마이즈"
shot = "theme-dancheong"
+++

밝은 테마와 어두운 테마를 전환하거나 원하는 색으로 직접 설정할 수 있습니다.

[테마 플레이그라운드](/ko/themes/)에서 내장 테마를 비교하고, 마음에 드는 색을 잠근 뒤 커스텀 팔레트를 내려받으세요.

한국어와 영어를 오가도 편집한 색, 잠금 상태, 생성 모드는 유지됩니다. **링크 공유**를 누르면 팔레트만 담은 링크가 복사됩니다. 대비 경고를 펼치면 읽기 어려운 색 조합을 확인할 수 있습니다.

[프로젝트 선택 화면의 배경](/ko/guide/wallpapers/)에 직접 그린 ASCII 그림을 추가하면 선택한 테마에 맞춰 색이 바뀝니다.

<details class="theme-list">
<summary>내장 테마 34개 보기</summary>

gori는 내장 컬러 테마 34개를 제공합니다. `goridark`(기본값), `goriday`, `dancheong`, `hanji`, `latte`, `espresso`, `tokyonight`, `gruvbox`, `nord`, `dracula`, `solarized_light`, `rosepine_dawn`, `catppuccin_mocha`, `monokai`, `everforest`, `onedark`, `kanagawa`, `github_dark`, `zenburn`, `synthwave84`, `cyberpunk`, `matrix`, `cobalt2`, `high_contrast`, `github_light`, `gruvbox_light`, `one_light`, `ayu_light`, `rosepine`, `tokyonight_day`, `solarized_dark`, `everforest_light`, `cheongja`(청자빛 라이트), `najeon`(자개빛 다크)입니다.

</details>

## 테마 전환 {#switching-themes}

`Ctrl-,` 또는 상단 바의 `⚙`로 Settings를 열고 **Appearance**로 이동하세요. **Theme** 행에 현재 테마의 이름과 색상 견본이 보입니다. 이 행에서 `↵`를 누르거나 커맨드 팔레트(`Ctrl-P`)에서 **Settings: Theme**를 선택하면 테마 목록이 열립니다. 프로젝트 선택기에서도 `r`로 임의의 테마를 미리 볼 수 있고, `Esc`를 누르면 이전 테마로 바로 돌아갑니다.

목록에서 다른 테마로 이동하면 화면 색상이 바로 바뀝니다. `r`을 누르면 목록에서 임의의 다른 테마를 미리 봅니다. `Enter`로 선택한 테마를 저장하세요. `Esc`를 누르고 변경 취소를 확인하면 원래 테마로 돌아갑니다.

<figure class="tui-shot">
  <img src="/images/tui/appearance-themes.svg" alt="각 테마 이름 오른쪽에 대표 색상이 나란히 표시된 테마 선택기" width="1206" height="466" loading="lazy" decoding="async">
  <figcaption><code>↑</code>와 <code>↓</code>로 <strong>dancheong</strong>과 <strong>hanji</strong>를 오가며 어두운 테마와 밝은 테마를 비교해 보세요.</figcaption>
</figure>

`Ctrl-,`는 프로젝트 선택기에서도 동작하므로, 프로젝트를 열기 전 첫 실행에서 테마를 정할 수 있습니다. 폼 섹션은 모두 그곳에서도 편집할 수 있지만, 오프너는 Theme만 동작합니다. 나머지 오프너(Tabs, Env, Hotkeys, 키셋 연습장, 호스트네임 오버라이드, User-Agents)는 프로젝트를 열어야 합니다.

같은 History 뷰를 내장 테마 여섯 개에서 나란히 본 모습입니다.

<div class="tui-gallery">
  <figure>
    <img src="/images/tui/theme-goridark.svg" alt="goridark 테마의 gori History 탭: 은은한 골드 포커스 아웃라인이 있는 거의 검은 캔버스" width="1206" height="520">
    <figcaption>goridark (기본값)</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-goriday.svg" alt="goriday 라이트 테마의 gori History 탭: 어두운 텍스트가 있는 따뜻한 오프화이트 캔버스" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>goriday (라이트)</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-tokyonight.svg" alt="tokyonight 테마의 gori History 탭: 차분한 강조색이 있는 짙은 파란 캔버스" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>tokyonight</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-gruvbox.svg" alt="gruvbox 테마의 gori History 탭: 복고풍 앰버와 그린 강조색이 있는 따뜻한 어두운 캔버스" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>gruvbox</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-dancheong.svg" alt="dancheong 테마의 gori History 탭: 단청 올린 서까래처럼 오방색 안료가 살아 있는 녹흑색 옻칠 캔버스와 금박 포커스 아웃라인" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>dancheong</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-hanji.svg" alt="hanji 라이트 테마의 gori History 탭: 먹으로 쓴 따뜻한 상아빛 한지 캔버스와 쪽빛 포커스 아웃라인" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>hanji (라이트)</figcaption>
  </figure>
</div>

## 커스텀 테마 {#custom-themes}

직접 만든 테마를 JSON 파일로 추가할 수 있습니다. 다음 위치에 넣으세요.

```
~/.gori/themes/<name>.json
```

(`~/.gori`는 gori 홈 디렉터리입니다. `$GORI_HOME`으로 재정의하세요.) 파일 이름이 테마 이름입니다. `ocean.json`은 테마 `ocean`이 됩니다. 커스텀 테마는 선택기에서 내장 테마 다음에 파일 이름 순으로 나타납니다. gori는 시작할 때와 테마 선택기를 열 때마다 테마를 다시 로드하므로, 파일을 넣고 재시작 없이 선택기를 다시 열 수 있습니다.

### 형식 {#format}

테마는 팔레트 필드를 `#rrggbb` 헥스 컬러에 매핑하는 JSON 객체입니다. 선택적 `"base"` 키를 사용하면 재정의하지 않은 모든 색을 내장 테마에서 상속하므로, 색 하나만 바꾸는 테마도 만들 수 있습니다.

```json
{
  "base": "goridark",
  "accent": "#ff33cc",
  "syn_header": "#33ccff"
}
```

`"base"`가 없으면 기본값(`goridark`)이 생략된 색을 채웁니다.

### 전체 테마 {#a-full-theme}

모든 필드를 나열한 것입니다. 생략한 필드는 `base`에서 상속합니다.

```json
{
  "base": "goridark",

  "bg":            "#0a0a0b",
  "panel":         "#141417",
  "elevated":      "#1b1b1f",
  "border":        "#2a2a30",
  "border_focus":  "#3a3a42",
  "focus_gold":    "#d9c28b",
  "accent":        "#fafafa",
  "accent_bg":     "#26262c",
  "selection_dim": "#19191c",
  "text":          "#c8c8cc",
  "text_bright":   "#fafafa",
  "muted":         "#6f6f77",
  "green":         "#52c77a",
  "yellow":        "#d6a13a",
  "red":           "#e5534b",
  "orange":        "#d9813f",
  "syn_header":    "#82a8c4",
  "syn_string":    "#8fb87a",
  "syn_number":    "#ca9b6a",
  "syn_literal":   "#b08ec2",
  "syn_comment":   "#6f8172",
  "syn_keyword":   "#d08c9a"
}
```

| 필드 | 사용처 |
|-------|----------|
| `bg` | 캔버스(메인 배경) |
| `panel` | 상단 바, 상태 바, 오버레이 |
| `elevated` | 헤더 밴드, 활성 세그먼트 |
| `border` | 기본 상태의 얇은 구분선 |
| `border_focus` | 활성 모달 카드의 아웃라인 |
| `focus_gold` | 포커스된 본문 패널의 아웃라인 |
| `accent` | 강조색(선택 마커, 강조) |
| `accent_bg` | 포커스된 패널의 선택 밴드 |
| `selection_dim` | 포커스되지 않은 패널의 선택 밴드 |
| `text` | 본문 텍스트 |
| `text_bright` | 강조 / 활성 텍스트 |
| `muted` | 보조 / 흐린 텍스트 |
| `green` | 2xx 상태 |
| `yellow` | 4xx 상태 |
| `red` | 5xx 상태 / 오류 |
| `orange` | 경고용 강조색 |
| `syn_header` | 헤더/필드 이름, JSON 키, 태그 이름 |
| `syn_string` | 따옴표 문자열 |
| `syn_number` | 숫자, 태그 속성 이름 |
| `syn_literal` | `true` / `false` / `null` |
| `syn_comment` | 주석(GraphQL `#`, JSONC `//`, HTML `<!-- -->`) |
| `syn_keyword` | 언어 키워드, 인증 스킴 |

### 참고 {#notes}

- `"base"`는 내장 테마 이름이어야 합니다. 커스텀 테마를 다른 커스텀 테마의 base로 쓸 수 없고, 알 수 없는 base는 `goridark`로 폴백합니다.
- 파일 이름은 소문자 `a-z 0-9 - _`로 정규화되며, 다른 문자는 제거됩니다(`My Theme!.json` → `mytheme`).
- 이름이 내장 테마와 충돌하는 파일(예: `goridark.json`)은 무시됩니다. 내장 테마는 재정의할 수 없습니다.
- 읽을 수 없는 파일, 잘못된 JSON, 객체가 아닌 것은 건너뜁니다. 잘못된 색은 `base` 값으로 폴백하고, 나머지 색은 정상적으로 로드됩니다. 깨진 테마 파일이 TUI를 죽이는 일은 없습니다.
- 가독성을 위해, 기능적인 색(text, status, syntax)은 `bg`와 충분히 대비되게 유지하세요. 내장 테마는 WCAG AA(≥ 4.5:1)를 목표로 합니다.

## 다음 단계 {#next-steps}

- [Hotkeys](/ko/guide/hotkeys/): 같은 방식으로 gori의 단축키를 재지정합니다
- [Settings](/ko/guide/settings/): Settings 모달과 그 안의 모든 섹션
- [Configuration](/ko/getting-started/configuration/): `settings.json`이 있는 위치와 그 밖에 담는 내용
