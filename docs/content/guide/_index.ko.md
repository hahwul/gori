+++
title = "HTTP 프록시와 웹 보안 가이드"
description = "gori의 탭 구성과 단축키, HTTP 인터셉트, Repeater, 퍼징, 스캔, MCP 연동을 다룹니다."
weight = 20
+++

## 인터페이스 한눈에 보기 {#the-interface-at-a-glance}

`[`와 `]`로 이전 탭과 다음 탭으로 이동합니다. 탭에 표시된 숫자를 누르면 해당 탭이 바로 열립니다.

현재 패널에서 자주 쓰는 명령은 `Space`로 열어 보세요. 명령 이름으로 검색하려면 `Ctrl-P`를 누르세요. 자세한 사용법은 [Space 메뉴와 팔레트](/ko/guide/space-menu-and-palette/)에, 기본 단축키는 [빠른 시작](/ko/getting-started/quick-start/)에 정리했습니다.

| 탭 | 용도 |
|-----|---------|
| **Project** | 홈: 스코프, 호스트 오버라이드, 환경 변수, 설명과 태그, 네트워크 |
| **Activity** | 프로젝트 이벤트와 AI 에이전트의 작업 기록 |
| **Target** | Sitemap(host → path 엔드포인트 트리) + Discover(스파이더 & 디렉터리 브루트포스) + Diff(리테스트: 프로젝트 두 개를 엔드포인트 단위로 비교) + Params(엔드포인트별 파라미터 목록) |
| **History** | 캡처하거나 가져온 플로우 목록과 요청·응답 상세 정보 |
| **Intercept** | 요청/응답을 붙잡아 두고 수동으로 판단 |
| **Repeater** | 요청 워크벤치 (WebSocket 및 gRPC 모드 포함) |
| **Fuzzer** | 네 가지 공격 모드를 갖춘 Intruder 스타일 Fuzzer |
| **Steps** | 여러 요청으로 된 흐름을 한 단계를 빼거나, 반복하거나, 옮기거나, 다른 사용자로 바꿔 다시 보내고 비교 |
| **Miner** | 숨은 파라미터 탐색 |
| **OAST** | 블라인드 취약점을 위한 아웃오브밴드 콜백 리스너 |
| **Sequencer** | 토큰 무작위성 / 예측 가능성 분석 |
| **Decoder** | 인코드 / 디코드 / 해시 파이프라인 |
| **JWT** | JSON Web Token 디코드, 재서명, 공격 |
| **Cookie** | Flask / Rack / Django 세션 쿠키 디코드, 검증, 크랙, 재서명 |
| **Comparer** | 두 플로우를 나란히 놓고 비교 |
| **Rewriter** | 오가는 트래픽을 그 자리에서 재작성하는 Match & Replace 규칙 |
| **Colormarker** | 쿼리로 History 행 색을 칠하는 규칙 |
| **Probe** | 패시브 및 light-touch 액티브 보안 스캐너 |
| **DOM** | 페이지가 브라우저 안에서 위험한 싱크에 쓴 값과 `message` 리스너 |
| **Authorize** | 요청을 여러 아이덴티티로 재전송해 접근 제어 결함 탐지 |
| **Issues** | 심각도와 상태별로 이슈 분류 |
| **Evidence** | 프로젝트에 저장한 요청·응답 스냅숏 |
| **Notes** | 프로젝트별 마크다운 노트 |
| **Help** | 단축키 목록과 관련 링크 |

기본 탭 바에는 다음 9개 탭이 표시됩니다.

```text
1:Project  2:Target  3:History  4:Intercept  5:Repeater  6:Fuzzer  7:Probe  8:Issues  9:Notes   0:Tabs
```

`1`~`9`를 누르면 해당 번호의 탭이 열립니다. `0`을 누르면 탭 바에 없는 탭까지 모두 표시됩니다. 이름을 입력하면 목록을 좁힐 수 있습니다. **Evidence**는 프로젝트에 첫 스냅숏을 저장한 뒤에 나타납니다. 단축키 목록은 어느 탭에서든 `?`로 열 수 있습니다.

탭 순서를 바꾸려면 Settings(`Ctrl-,`) → **Appearance** → **Tabs**를 열거나 커맨드 팔레트에서 `settings:tabs`를 선택하세요. 구분선 위의 탭은 목록 순서대로 번호가 매겨집니다.

- `⇧K`와 `⇧J`로 선택한 탭을 위아래로 옮깁니다. 9칸이 모두 찼을 때 다른 탭을 구분선 위로 올리면 마지막 탭이 구분선 아래로 내려갑니다.
- `Space`를 누르면 선택한 탭이 구분선 반대편으로 이동합니다. 빈자리가 없으면 `⇧K`로 탭을 교체하세요.
- **Display → Tab bar slots**를 끄면 탭 수 제한이 사라집니다. 이때도 `0`으로 전체 목록을 열 수 있습니다.

어느 탭에서든 **캡처**(`c`), **인터셉트**(`i`), **스코프 필터**(`s`)를 켜고 끌 수 있습니다.
