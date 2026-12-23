+++
title = "브랜드 키트"
description = "gori 마크와 팔레트, 월페이퍼. 모두 바로 내려받을 수 있습니다."
weight = 40
+++

이 페이지의 파일은 이 사이트가 쓰는 것들입니다. 헤더의 마크를 우클릭하면
같은 로고 다운로드가 메뉴로 열립니다. 이 페이지는 거기에 팔레트와 월페이퍼를
더하고, 어떤 변형을 어디에 써야 하는지 정리합니다.

## 마크 {#mark}

변형은 세 가지이며, 각각 SVG·PNG·WebP로 제공합니다. 래스터 파일은 512 × 512이고,
SVG는 `0 0 512 512` viewBox에 그려져 있어 어떤 크기로도 확대됩니다.

<div class="art-gallery">
  <figure>
    <img src="/images/gori.png" alt="gori 마크: 하나의 띠로 그려진 맞물린 두 개의 고리, 단색 브랜드 골드" width="512" height="512">
    <figcaption><strong>Mark</strong>: 단색 <code>#d9c28b</code><br>
      <a href="/images/gori.svg" download="gori-logo.svg">SVG</a> ·
      <a href="/images/gori.png" download="gori-logo.png">PNG</a> ·
      <a href="/images/gori.webp" download="gori-logo.webp">WebP</a></figcaption>
  </figure>
  <figure>
    <img style="--plate:#faf9f7" src="/images/gori_dark.png" alt="같은 gori 마크를 검은 실루엣으로만 채운 형태" width="512" height="512" loading="lazy" decoding="async">
    <figcaption><strong>Mono</strong>: 단색 <code>#000000</code><br>
      <a href="/images/gori_dark.svg" download="gori-logo-mono.svg">SVG</a> ·
      <a href="/images/gori_dark.png" download="gori-logo-mono.png">PNG</a> ·
      <a href="/images/gori_dark.webp" download="gori-logo-mono.webp">WebP</a></figcaption>
  </figure>
  <figure>
    <img src="/images/gori_white.png" alt="같은 gori 마크를 옅은 크림에서 짙은 청동으로 흐르는 금박 그러데이션으로 채운 형태" width="512" height="512" loading="lazy" decoding="async">
    <figcaption><strong>Gradient</strong>: 금박 그러데이션<br>
      <a href="/images/gori_white.svg" download="gori-logo-gradient.svg">SVG</a> ·
      <a href="/images/gori_white.png" download="gori-logo-gradient.png">PNG</a> ·
      <a href="/images/gori_white.webp" download="gori-logo-gradient.webp">WebP</a></figcaption>
  </figure>
</div>

| 변형 | 이럴 때 쓰세요 |
|------|----------------|
| **Mark** | 기본. 밝은 배경에서도 어두운 배경에서도 잘 보이는 단색 골드이며, 파비콘 크기로 줄여도 알아볼 수 있습니다 |
| **Mono** | 단색 인쇄, 이미 색이 많은 밝은 배경, 또는 골드가 다른 색과 부딪히는 자리 |
| **Gradient** | 크게 쓸 때만. 표지 슬라이드, 스티커, 히어로 이미지용입니다. 램프는 `#f7ecd0 → #e9d49d → #d9c28b → #8c7458`이고, 96 px 아래로 내려가면 뭉개집니다 |

파일 이름은 각각 `gori`, `gori_dark`, `gori_white`이고, 헤더의 다운로드 메뉴는
이 셋을 각각 **마크**, **다크**, **컬러**로 부릅니다.
`gori_white`는 흰색 마크가 아니라 *그러데이션*입니다. 파일 이름이 이 라벨보다
먼저 생겼고 다른 곳에서 이 경로를 참조하고 있어 이름은 그대로 둡니다. 어두운
배경용으로 뒤집은 흰색 마크는 없습니다. 어두운 배경에는 단색 골드를 쓰세요.

## 컬러 {#colours}

<div class="swatches">
  <div class="swatch" style="--c:#d9c28b"><b aria-hidden="true"></b><span><em>Brand gold</em>#d9c28b</span></div>
  <div class="swatch" style="--c:#f7ecd0"><b aria-hidden="true"></b><span><em>Gold highlight</em>#f7ecd0</span></div>
  <div class="swatch" style="--c:#c8a860"><b aria-hidden="true"></b><span><em>Leaf gold</em>#c8a860</span></div>
  <div class="swatch" style="--c:#8a6a28"><b aria-hidden="true"></b><span><em>Deep gold</em>#8a6a28</span></div>
  <div class="swatch" style="--c:#0a0a0b"><b aria-hidden="true"></b><span><em>Ink</em>#0a0a0b</span></div>
  <div class="swatch" style="--c:#080a11"><b aria-hidden="true"></b><span><em>Indigo-black</em>#080a11</span></div>
  <div class="swatch" style="--c:#6c7eb2"><b aria-hidden="true"></b><span><em>Cloud indigo</em>#6c7eb2</span></div>
  <div class="swatch" style="--c:#faf9f7"><b aria-hidden="true"></b><span><em>Paper</em>#faf9f7</span></div>
</div>

터미널과 이 사이트는 같은 팔레트를 씁니다. 그래서 값 대부분이 두 군데에
있습니다.

| 컬러 | Hex | 역할 | 값이 있는 곳 |
|------|-----|------|--------------|
| Brand gold | `#d9c28b` | 마크, 지금 주목받는 것을 감싸는 포커스 테두리 | `gori.svg`의 fill, `goridark` 테마의 `focus_gold`, 사이트 워드마크 그러데이션의 마지막 스톱 |
| Gold highlight | `#f7ecd0` | 그러데이션 마크에서 빛을 받는 모서리 | `gori_white.svg`의 첫 스톱 |
| Leaf gold | `#c8a860` | 이 사이트의 링크·구분선·강조 | 사이트의 `--accent` |
| Deep gold | `#8a6a28` | 밝은 캔버스에서 같은 역할을 하되 읽히도록 낮춘 값 | `goriday`의 `focus_gold`. 이 사이트는 `#a8791f`를 씁니다 |
| Ink | `#0a0a0b` | 터미널 캔버스 | `goridark`의 `bg` |
| Indigo-black | `#080a11` | 이 사이트의 캔버스. 같은 밤을 한 톤 푸르게 | 사이트의 `--bg` |
| Cloud indigo | `#6c7eb2` | 사이트 배경의 은은한 색조와 참고 상자 | 사이트의 `--cloud-rgb` |
| Paper | `#faf9f7` | 터미널과 사이트 양쪽의 밝은 캔버스 | `goriday`의 `bg`, 사이트의 라이트 `--bg` |

TUI에서 기능적인 색을 유지하는 것은 HTTP 상태뿐이며, 그 색은 테마가
정합니다. 기본 제공 팔레트 서른네 개는 [테마 가이드](/ko/guide/themes/)에 있습니다.

## 월페이퍼 {#wallpaper}

**금선 오봉**은 조선 시대 어좌 뒤에 펼치던 병풍인 일월오봉도에서 영감을 받았습니다.
은빛 달과 붉은 해 사이에 다섯 봉우리를 가는 금빛 선으로 그렸습니다.
두 버전 모두 1920 × 1080 크기입니다.

<div class="art-gallery">
  <figure>
    <img src="/images/gori-wallpaper.webp" alt="금빛 선으로 그린 다섯 봉우리 위에 금색 gori 마크와 워드마크가 있고 왼쪽에는 달, 오른쪽에는 해가 떠 있는 그림" width="1920" height="1080" loading="lazy" decoding="async">
    <figcaption><strong>마크 포함</strong>: 1920 × 1080<br>
      <a href="/images/gori-wallpaper.webp" download="gori-wallpaper.webp">WebP</a></figcaption>
  </figure>
  <figure>
    <img src="/images/wallpaper.webp" alt="은빛 달과 붉은 해 아래 금빛 선으로 그린 다섯 봉우리, 로고 없는 버전" width="1920" height="1080" loading="lazy" decoding="async">
    <figcaption><strong>로고 없음</strong>: 1920 × 1080<br>
      <a href="/images/wallpaper.webp" download="gori-wallpaper-plain.webp">WebP</a></figcaption>
  </figure>
</div>

## 사용 {#usage}

gori의 Apache-2.0 라이선스는 코드에만 적용되며 마크는 포함하지 않습니다. 이 파일은
gori를 언급할 때 쓰세요. 글, 발표, 비교 표, gori와 연동되는 것에 다는 배지 같은
경우입니다.

마크를 다시 칠하거나, 새로 그려 흉내 내거나, 자기 프로젝트나 제품의 마크로 삼는
것은 삼가 주세요. gori가 무언가를 보증하는 것처럼 보이게 쓰는 것도 마찬가지입니다.
애매하면 [물어보세요](https://github.com/hahwul/gori/issues).
