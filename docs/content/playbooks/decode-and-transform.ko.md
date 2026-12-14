+++
title = "데이터 디코드와 변환"
description = "변환기를 파이프라인으로 이어 붙여(디코드하고, 또 디코드하고, 해시하고) 각 단계의 출력을 지켜본 뒤, 재사용하도록 저장합니다."
weight = 60

[extra]
group = "워크벤치"
+++

**Decoder**는 값을 변환기 체인(base64, URL, JWT, 해시, 압축)에 한 단계씩 통과시키며 각 단계의 출력을 보여 줍니다. 이 플레이북에서는 체인을 만들고, 어디서 성공하고 어디서 깨지는지 확인한 뒤, 이름을 붙여 저장해 다음 값을 키 한 번으로 통과시킵니다. 몇 분이면 되고 트래픽을 보내지 않습니다. 이 워크벤치는 로컬에서 값을 변환할 뿐이라, 대상도 스코프도 승인된 호스트도 필요 없습니다.

> **시작하기 전에.** gori를 실행해 두세요([Quick Start](/ko/getting-started/quick-start/)를 따라 하면 됩니다). 캡처도, 프로젝트 스코프도, 네트워크 대상도 필요 없고, Decoder가 하는 일은 내 머신 밖으로 나가지 않습니다.

## 1. Decoder 열고 입력 붙여넣기 {#1-open-the-decoder-and-paste-input}

**Decoder** 탭을 엽니다(기본적으로 탭 바 밖에 있으니 <strong>`0`</strong>을 누르고 "decoder"를 입력하거나 `Ctrl-P` → **Go to Decoder**). 카드 네 개가 위에서 아래로 놓입니다. **INPUT**(원본 텍스트), **CHAIN**(변환기 스펙), **PIPELINE**(단계마다 한 행), **OUTPUT**(최종 결과)입니다. 커서를 **INPUT**에 두고 다룰 값(쿠키, 토큰, 캡처한 플로우에서 떼어 온 Base64 블롭)을 붙여넣습니다.

열려 있는 각 변환은 **서브탭**이며, 서브탭은 프로젝트와 함께 저장됩니다. 그래서 열어 둔 스크래치 패드는 그 프로젝트를 다시 열 때 돌아오고, 다른 프로젝트에는 나타나지 않습니다.

**체크포인트.** 붙여넣은 값이 INPUT 패널에 있습니다.

## 2. 체인 만들기 {#2-build-a-chain}

**CHAIN** 줄에 변환기 이름을 `|`, `>`, 또는 `,`(모두 동일)로 구분해 입력합니다. 단계는 왼쪽에서 오른쪽으로 실행되며, 각 단계의 출력이 다음 단계로 들어갑니다:

```text
base64-decode | jwt-decode
```

결과를 해시하거나 다시 인코딩하려면 `sha256`, `url-encode`, `hex-encode` 같은 단계를 붙이세요. 별칭은 기본 이름으로 해석되고(`b64` → `base64-encode`), 자동완성은 퍼지 매칭으로 이름을 채워 줍니다. 전체 목록은 인코딩(유니코드 정규화 포함), 진법, 압축, 역직렬화(MessagePack, CBOR, Java, PHP, pickle…), `jwt-decode`와 세션 쿠키 디코더, 해시(`md5` … `sha512`, `crc32`), 이스케이프/텍스트 변환을 아우릅니다. `gori run decoder list`(또는 [Decoder 가이드](/ko/guide/decoder/#converters))에서 변환기별 카테고리와 방향을 볼 수 있습니다.

같은 체인을 헤드리스로도 실행할 수 있으며, 값은 인수나 stdin에서 받습니다:

```bash
gori run decoder 'base64-decode | jwt-decode' "$TOKEN"
echo -n secret | gori run decoder 'sha256 | base64'
```

<figure class="tui-shot">
  <img src="/images/tui/decoder.svg" alt="INPUT, CHAIN, PIPELINE, OUTPUT 패널에서 base64-decode 다음 jwt-decode 체인을 실행하며 각 단계의 중간 결과를 보여 주는 gori Decoder 탭" width="1206" height="520">
  <figcaption><strong>Decoder</strong> 워크벤치. 입력, 변환기 체인, 단계별 파이프라인이 있고 그 아래에 최종 출력이 나옵니다.</figcaption>
</figure>

**체크포인트.** PIPELINE에 변환기마다 한 행씩, 그 변환기가 만든 중간 출력과 함께 나옵니다.

## 3. 파이프라인과 최종 출력 읽기 {#3-read-the-pipeline-and-final-output}

PIPELINE은 체인을 디버깅하는 곳입니다. 위에서 아래로 읽으세요. 각 행은 한 단계의 출력이고, 마지막 행이 OUTPUT으로 들어갑니다. 어떤 단계가 다룰 수 없는 입력을 받으면(Base64가 아닌 텍스트에 `base64-decode`, 토큰이 아닌 것에 `jwt-decode`) 그 행에서 읽히던 데이터가 깨진 값이나 오류로 바뀌고, 그 아래 행은 모두 그 영향으로 깨진 결과입니다. 단계를 고치거나 체인 순서를 바꾼 뒤 다시 읽으세요.

결과가 바이너리라면 `Ctrl-X`로 OUTPUT의 표시 모드를 순환하세요(text → hex → base64). 텍스트로는 비어 보이는 바이트도 hex로는 읽을 수 있습니다. 최종 값은 READ 모드에서 `y`로, INS에서 INPUT을 편집하는 중이라면 `Ctrl-Y`로 복사합니다.

**체크포인트.** 출력이 처음 어긋나는 PIPELINE 행을 짚거나, 모든 행이 정상이고 OUTPUT에 기대한 값이 있음을 확인할 수 있습니다.

## 4. 이름 붙인 체인 저장·재사용 {#4-save-and-reuse-a-named-chain}

다시 쓸 체인이라면 이름을 붙여 두세요. `Ctrl-S`(또는 팔레트의 **Save chain by name**)로 저장합니다. 이미 있는 이름으로 저장하면 갱신됩니다. 나중에 `Ctrl-O`를 누르면 저장한 항목을 모두 보여 주는 피커가 열리고, 이름 옆에 스펙이 표시됩니다. 타이핑으로 필터하고 `Ctrl-X`로 강조된 항목을 삭제합니다.

이름 붙인 체인은 설정의 `decoder` 섹션에 저장되고 모든 프로젝트가 공유합니다. 공유되는 것은 체인뿐이고, 체인에 통과시킨 값은 프로젝트에 남습니다. 저장한 이름은 **변환기**로도 쓸 수 있습니다. 한 단계로 입력하면 저장한 스펙 전체가 그 자리에서 실행됩니다. Decoder, Repeater나 Fuzzer의 `§…§` 마커, `gori run decoder`, 인수 하나에 같은 체인을 실행하는 MCP `decode` 도구 어디서든 마찬가지입니다.

**체크포인트.** 저장한 체인을 불러오기 피커, CLI, 다른 체인 안의 한 단계 어디서든 새 입력에 다시 실행할 수 있습니다.

## 다음 단계 {#next-steps}

- [JWT 공격](/ko/playbooks/attack-a-jwt/): `jwt-decode`에서 더 나아가 토큰의 클레임을 편집하고 다시 서명하기
- [Decoder](/ko/guide/decoder/): 전체 변환기 표, 서브탭, 저장 체인 규칙
- [CLI Reference](/ko/reference/cli/#run-decoder): `gori run decoder`의 모든 옵션
