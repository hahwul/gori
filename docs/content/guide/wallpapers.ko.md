+++
title = "프로젝트 선택 화면의 배경"
description = "내장 배경과 직접 만든 ASCII 그림을 미리 보고 프로젝트 선택 화면에 적용하세요. 그림은 파일이나 링크로 공유할 수 있습니다."
weight = 105

[extra]
group = "커스터마이즈"
wallpaper_playground = true
+++

## 내장 배경 선택하기 {#built-in}

`Ctrl-,`를 누르고 **Appearance → Display → Picker wallpaper**에서 `Space`를 누르세요. `↑`와 `↓`로 미리 보고 `Enter`로 선택한 뒤, 설정 행에서 `Enter`를 한 번 더 눌러 저장하세요. 내장 배경은 별도 파일이 필요 없습니다.

| 설정값 | 배경 |
|---|---|
| `stars` | [별](/images/picker-stars.png) (기본값) |
| `gold` | [금선 오봉](/images/picker-gold.png) |
| `orbit` | 고리의 궤도 |
| `hanriver` | 한강 야경 |
| `neon` | 네온 지평선 |
| `plum` | 홍매화 |
| `contours` | 청록 등고선 |
| `aurora` | 극광의 숲 |

![고리의 궤도, 한강 야경, 네온 지평선, 홍매화, 청록 등고선, 극광의 숲을 적용한 프로젝트 선택 화면](/images/picker-scenes.png)

## ASCII 배경 추가하기 {#install}

1. [예제를 한꺼번에 ZIP으로 받거나](/samples/wallpapers/wallpapers.zip) 아래에서 원하는 그림 한 장을 받으세요. ZIP은 먼저 압축을 풉니다.
2. `~/.gori/wallpapers/` 폴더를 만들고 원하는 `.txt` 파일을 넣으세요. Windows에서는 `%USERPROFILE%\.gori\wallpapers\`를 사용합니다. `GORI_HOME`을 설정했다면 그 안의 `wallpapers/`를 사용하세요. `--config`와 `GORI_CONFIG`는 설정 파일 위치만 바꿉니다.
3. `Ctrl-,`로 [Settings](/ko/guide/settings/#appearance)를 열고 `picker wallpaper`를 검색하거나 **Appearance → Display → Picker wallpaper**로 이동하세요. 프로젝트를 열기 전에도 사용할 수 있습니다.
4. `Space`로 목록을 열고 `↑`와 `↓`로 미리 보세요. `Enter`로 선택하거나 `Esc`로 취소하세요. 설정 행에서 **`Enter`를 한 번 더 눌러 Display를 저장합니다.** 여러 설정을 한꺼번에 저장하려면 `Ctrl-S`로 변경 사항을 검토한 뒤 `Ctrl-S`를 다시 누르세요.

설정 행에서 `←`와 `→`로 바로 전환할 수도 있습니다. 내장 배경 다음에 파일이 이름순으로 나타납니다. 파일명이 길면 이름 끝부분과 목록 순번으로 구분하세요. 파일을 추가하거나 고쳤다면 목록을 다시 여세요. Display를 초기화하고 저장하면 기본 배경인 별로 돌아갑니다. 그림 파일은 그대로 남습니다.

## 예제 내려받기 {#examples}

gori용으로 만든 예제는 [Apache-2.0](https://github.com/hahwul/gori/blob/main/LICENSE)으로 배포합니다. 표에는 그림 전체가 들어가는 화면 크기를 예로 들었습니다. 80×24 터미널에서는 고양이, 커피, 로켓으로 시작해 보세요.

| 파일 | 그림 | 가로 × 세로 | 화면과 위치 |
|---|---|---|---|
| <a href="/samples/wallpapers/terminal-cat.txt" download>terminal-cat.txt</a> | 노트북 앞 고양이 | 11×6 | 80×24 왼쪽 |
| <a href="/samples/wallpapers/coffee.txt" download>coffee.txt</a> | 김이 나는 머그잔 | 12×8 | 80×24 왼쪽 |
| <a href="/samples/wallpapers/rocket.txt" download>rocket.txt</a> | 발사 중인 로켓 | 12×8 | 80×24 왼쪽 |
| <a href="/samples/wallpapers/sailboat.txt" download>sailboat.txt</a> | 갈매기와 돛단배 | 27×12 | 120×36 왼쪽 |
| <a href="/samples/wallpapers/moon-ridge.txt" download>moon-ridge.txt</a> | 달빛 아래 산과 호수 | 109×8 | 160×48 하단 |

그림은 왼쪽 여백에 먼저 배치됩니다. 가로로 길면 프로젝트 상세 정보 아래에서 마스코트 옆이나 바로 위에 배치됩니다. 어느 쪽에도 들어가지 않으면 잠시 별이 보이며, 창을 키우면 그림이 다시 나타납니다. 미리보기에서 그림의 일부만 보일 때도 실제 피커에서는 전체가 들어가야 표시됩니다.

### 노트북 앞 고양이

```text
  /\_/\
 ( o.o )
  > ^ <
 /|-----|\
( | >_  | )
  '-----'
```

### 커피

```text
  (  )  )
   )(  (
 .------.
 |      |__
 |  >_  |  )
 |      |-'
  \____/
'--------'
```

### 로켓

```text
.     /\
     /  \
    | () | *
    |    |
 + /|    |\
  /_|____|_\
     /\/\
      \/
```

## 만들고 공유하기 {#share}

받은 그림은 **.txt 열기**로 미리 보세요. 브라우저 안에서 파일을 읽고, 파일에 문제가 있으면 기존 그림을 유지합니다. 그림을 붙여 넣거나 예제로 시작할 수도 있습니다.

이 가이드 안에서 목차를 따라 이동해도 편집 내용은 유지됩니다. 예제를 둘러본 뒤 **내 그림**을 고르면 마지막으로 편집한 그림과 터미널 크기가 돌아옵니다. 페이지를 새로 고치거나 떠나기 전, 또는 다른 그림을 편집하기 전에는 **.txt 다운로드**로 저장하세요.

- 고정폭 글꼴로 그림을 편집하고 `my-cat.txt`처럼 저장하세요. 이름은 확장자 앞까지 1~64자입니다. 첫 글자는 영문 소문자나 숫자로 시작하고 나머지에는 하이픈과 밑줄도 쓸 수 있습니다. `con`, `nul` 등 Windows 예약 이름, 하위 폴더와 심볼릭 링크는 사용할 수 없습니다.
- 인쇄 가능한 ASCII 문자와 공백, 줄바꿈(LF 또는 CRLF)을 사용하세요. 탭은 공백으로 바꾸고 ANSI 색상 코드는 빼세요. 파일 맨 앞의 UTF-8 BOM 하나는 허용합니다. 파일당 최대 64 KiB, 한 줄 512열, 전체 256줄입니다. 바깥 빈 줄과 공통 들여쓰기는 제거하고 내부 공백은 유지합니다. 글자색은 [테마](/ko/guide/themes/)를 따릅니다.
- **한 장을 공유하려면 해당 `.txt`만 보내세요.** 여러 장이면 원하는 파일을 골라 ZIP으로 묶으세요. 받는 사람은 압축을 풀고 필요한 그림만 복사합니다. 이름이 겹치면 `my-cat-2.txt`처럼 바꾸면 됩니다.
- 이 페이지의 편집기에서 **링크 복사**를 누르면 예제는 짧은 주소로, 직접 그린 그림은 파일명과 원문이 주소의 `#` 뒤에 담긴 링크로 공유됩니다. 링크를 아는 사람은 내용을 볼 수 있으니 개인 정보는 넣지 마세요. 너무 긴 그림은 파일로 보내세요. 링크를 열면 브라우저에서만 미리 보며, 설치하려면 직접 내려받아야 합니다.

[설정 파일](/ko/reference/config/)과 내보낸 프로필은 `display.picker_wallpaper`에 선택한 이름만 저장합니다. 예를 들어 `terminal-cat.txt`를 고르면 아래와 같이 기록됩니다. 다른 기기에 그림이 없으면 선택을 유지하고 별을 표시합니다. 같은 이름의 파일을 넣고 목록을 다시 열면 복원됩니다.

```json
{
  "display": {
    "picker_wallpaper": "custom:terminal-cat"
  }
}
```

## 갤러리에 기여하기 {#contribute}

1. 완성한 그림을 내려받고 **.txt 열기**로 다시 열어 그림 전체가 들어가는 터미널 크기를 확인하세요.
2. [gori 저장소](https://github.com/hahwul/gori)를 포크하고 `docs/static/samples/wallpapers/`에 파일을 추가하세요. 기존 공유 링크가 계속 같은 그림을 가리키도록 새 파일명을 사용하세요.
3. `docs/content/guide/wallpapers.md`와 `wallpapers.ko.md`의 예제 표에서 한 줄을 복사해 다운로드 링크, 작품명, 크기, 배치 예시를 바꾸세요. 작품명 옆에 기여자와 출처 링크를 적으면 됩니다. 편집기 목록에도 자동으로 나타납니다.
4. 저장소 루트에서 `python3 docs/tools/check-wallpapers.py --pack`을 실행하고 새 ZIP을 함께 풀 리퀘스트에 포함하세요.

저작자 정보는 그림 바깥에 적으세요. 풀 리퀘스트에는 작품명, 기여자, 출처와 [프로젝트 라이선스](https://github.com/hahwul/gori/blob/main/.github/CONTRIBUTING.md#licensing)에 따른 재배포 허용 여부를 밝혀 주세요. 스크린샷이나 미리보기 링크를 첨부하면 다른 사람이 글자 간격을 확인하기 좋습니다.
