+++
title = "gori 설치와 첫 요청 캡처"
description = "gori를 설치하고 루트 CA를 신뢰하도록 설정한 뒤 첫 HTTP 요청을 캡처합니다."
weight = 10
+++

gori가 처음이라면 [빠른 시작](/ko/getting-started/quick-start/)을 따라 해 보세요. History에서 첫 요청을 확인하고 Repeater에서 다시 보내면서 기본 단축키를 익힐 수 있습니다.

## 배울 내용 {#what-youll-learn}

1. gori를 설치하거나 소스에서 빌드하기
2. 프록시를 시작하고 브라우저에서 루트 CA를 신뢰하도록 설정하기
3. 첫 플로우를 캡처하고 필터로 찾아보기
4. Space 메뉴(`Space`)와 커맨드 팔레트(`Ctrl-P`)에서 명령 찾기
5. Repeater 또는 Fuzzer에서 요청 보내기
6. 데이터 저장 위치를 확인하고 설정 바꾸기
7. MCP로 프로젝트에 AI 에이전트 연결하기

## gori란? {#what-is-gori}

gori(고리)는 터미널에서 키보드로 조작하는 HTTP/HTTPS **인터셉트 프록시**입니다. 클라이언트와 서버 사이에서 오가는 요청과 응답을 한 쌍으로 기록합니다. 이 한 쌍을 *플로우*라고 부릅니다. 터미널에서 플로우를 열어 내용을 확인하고 요청을 다시 보내거나 퍼징과 스캔을 실행할 수 있습니다.

gori는 **HTTP/1.1, HTTP/2, HTTP/3, WebSocket, gRPC, Server-Sent Events**를 지원합니다. JWT, SAML, GraphQL, protobuf, MessagePack, CBOR 형식의 데이터는 화면에서 바로 디코딩해 볼 수 있습니다.

TUI와 `gori run`, 내장 [MCP 서버](/ko/guide/mcp/)는 같은 엔진을 사용합니다. 스크립트와 에이전트도 같은 프로젝트를 다룰 수 있습니다. 화면 이동처럼 TUI에서만 가능한 동작도 있습니다. 인터페이스별 지원 범위는 [기능 매트릭스](/ko/reference/capabilities/)에서 확인하세요.

## 다음 단계 {#next-steps}

- [설치](/ko/getting-started/installation/)에서 패키지, 바이너리, 소스 빌드 중 환경에 맞는 방법을 고르세요.
- [빠른 시작](/ko/getting-started/quick-start/)에서 첫 요청을 캡처하고 Repeater로 다시 보내 보세요.
- [플레이북](/ko/playbooks/)에서 테스트 범위 설정부터 보고서 작성까지 실습할 수 있습니다.
- [AI 설정](/ko/getting-started/ai-setup/)에서는 MCP로 에이전트를 연결하는 방법을 설명합니다.
- [설정](/ko/getting-started/configuration/)에서 데이터 저장 위치와 CA 설정을 확인하세요.
