+++
title = "여러 단계로 된 흐름 테스트"
description = "결제, 가입, 승인 같은 흐름에서 한 단계를 빼거나, 반복하거나, 순서를 바꾸거나, 다른 사용자로 보내고 어떤 응답이 달라지는지 확인하세요."
weight = 72

[extra]
group = "워크벤치"
+++

요청 하나만 봐서는 드러나지 않는 결함이 있습니다. 결제하지 않은 주문이 확정되거나, 쿠폰이 세 번 적용되거나, 다른 사람의 주문을 확정할 수 있는 경우입니다. **Steps**는 흐름을 순서대로 보낸 다음, 한 가지만 바꿔 다시 보내고 어떤 응답이 달라졌는지 보여줍니다.

**Steps** 탭은 기본으로 바에 나타나지 않습니다. `0`을 누르고 `steps`를 입력하세요.

## 사용해 보기 {#try-it}

1. 브라우저에서 흐름을 한 번 끝까지 진행합니다. **History**에서 해당 요청을 `t`로 표시하고 `Space` `>` `S`를 누르세요. 오래된 요청부터 차례로 단계가 됩니다. **Repeater**에서 같은 키를 누르면 표시한 서브탭이, 없으면 지금 보고 있는 서브탭이 들어갑니다.
2. 값을 이어 줍니다. 로그인이 세션을 만들거나 어떤 단계가 장바구니 id를 돌려준다면, 그 값에 [추출 규칙](/ko/guide/proxy/#session-bindings)을 만들고 뒤쪽 요청에서 캡처된 값 대신 `$BIND.NAME`을 쓰세요. 마지막 실행에서 어느 단계가 이름을 채웠는지는 `SETS` 열에 나옵니다.
3. 단계로 이동해 `m`을 누르면 변형을 추가할 수 있습니다. **Skip each step**을 고르면 단계마다 하나씩 빼는 변형을 한 번에 만듭니다.
4. `Ctrl-R`을 누르세요. gori가 보낼 요청 수와 그중 상태를 바꾸는 요청 수를 알려준 뒤 하나씩 보냅니다.

```text
 #  STEP     REQUEST        SETS  base  no pay  coupon ×3  confirm as bob
 1  login    POST /login    SID   200   200     200        200
 2  cart     POST /cart     CART  200   200     200        200
 3  coupon   POST /coupon         200   200     200 ×3 ≠   200
 4  pay      POST /pay            200   skip    200 ≠      200
 5  confirm  POST /confirm        200   200 ≠   200 ≠      200 ≠
```

## 변형 {#variants}

| 변형 | 확인하는 것 |
|------|-------------|
| **Skip** | 이 단계 없이도 흐름이 이어지는가 |
| **Repeat** | 한 번만 되어야 할 동작이 연속 2~20번 되는가 |
| **Move** | 서버가 순서를 확인하는가 |
| **Send as** | 한 단계를 다른 [세션 슬롯](/ko/guide/authorize/#session-slots-one-list-two-readers)으로 보내도 되는가. 예를 들어 다른 사용자가 이 주문을 확정할 수 있는가 |

단계는 실행할 때 Repeater 서브탭에 들어 있는 요청을 보냅니다. `g`를 누르면 그 요청으로 이동해 고칠 수 있습니다.

## 표 읽기 {#reading-the-grid}

행은 단계, 열은 변형입니다. `base`는 원래 흐름입니다. `≠`는 응답이 원래 흐름과 다르다는 뜻이고, 그 칸을 고르면 무엇이 달라졌는지 보입니다.

```text
confirm · no pay vs base
- paid: true
+ paid: false

ignored  order (different on every run)
```

`≠`는 살펴볼 단서이지 판정이 아닙니다. 위에서는 결제 없이 주문이 확정됐으므로 결함입니다. 다른 흐름에서는 올바른 오류 메시지 때문에 같은 표시가 나올 수도 있습니다.

- gori는 원래 흐름을 두 번 보냅니다. 주문 번호나 시각처럼 두 실행 사이에 달라진 값은 비교에서 빼고 `ignored`에 적습니다.
- 매번 앞선 실행이 로그인한 세션 없이 시작합니다. 그래서 로그인을 뺀 변형은 정말로 세션이 없습니다. 이미 로그인한 상태로 시작하는 흐름은 매번 그 세션을 그대로 씁니다.
- 원래 흐름이 4xx나 5xx를 받으면 변형은 보내지 않습니다. 다음에 실행할 때 그래도 보낼지 고를 수 있습니다.
- `p`를 누르면 지난 실행을 볼 수 있습니다. 시나리오마다 최근 20개를 보관합니다.

변형의 칸에서 `⇧F`를 누르면 이슈로 등록합니다. `≠`가 없는 칸도 등록할 수 있습니다. 다른 사용자가 정상 응답을 받았다면 그 자체가 결함일 때가 많기 때문입니다. 고친 서버가 돌려줄 응답을 gori가 미리 채워 주며, 바꿀 수 있습니다.

이슈에는 그 단계까지 변형을 다시 보내는 [리테스트](/ko/guide/scanning/#retest-the-check-a-finding-carries)가 붙습니다. 단계를 다른 세션 슬롯으로 보내는 변형과 흐름이 로그인한 세션 없이 실행되는 변형에는 리테스트가 붙지 않습니다. 리테스트는 항상 프로젝트의 세션으로 보내기 때문입니다.

## 키 {#keys}

| 키 | 동작 |
|----|------|
| `Ctrl-R` · `⇧R` | 전부 실행 · 커서가 있는 변형만 실행 |
| `Ctrl-X` | 지금 보낸 요청까지만 하고 중지 |
| `m` | 이 단계의 변형 추가 |
| `⇧A` | Repeater 서브탭을 단계로 추가 |
| `⇧K` · `⇧J` | 단계를 위로 · 아래로 이동 |
| `g` · `o` | 단계의 요청으로 이동 · 이 칸이 보낸 플로우 열기 |
| `p` | 지난 실행 보기 |
| `⇧F` | 이 응답을 이슈로 등록 |
| `d` | 변형 삭제. 단계 열에서는 단계 제거 |
| `Ctrl-N` · `Ctrl-W` | 새 시나리오 · 이 시나리오 삭제 |

## 단계로 쓸 수 있는 것 {#limits}

단계는 Repeater 서브탭으로 저장된 HTTP 요청입니다. 나눠 보내는 요청이나 HTTP/2 필드 목록처럼 프로젝트에 저장되지 않는 서브탭, WebSocket 세션, `§…§` 마커가 남아 있는 요청은 단계로 쓸 수 없습니다.

JSON 응답은 값마다, 페이지는 줄마다 비교합니다. 바이너리 응답, gRPC 메시지, 512 KB가 넘는 본문은 통째로 비교합니다. 그런 본문이 실행마다 달라지면 크기만 비교합니다.

요청은 하나씩 나갑니다. 여러 요청을 동시에 보내려면 Repeater에서 표시한 뒤 `Ctrl-R`을 눌러 레이스를 고르세요.

## 헤드리스와 에이전트 {#headless}

```bash
gori run steps create checkout --flows=11,14,15,17,20
gori run steps vary 1 --skip-each
gori run steps vary 1 --repeat=3:3
gori run steps vary 1 --as=5:bob
gori run steps run 1            # 무엇을 보낼지만 알려줍니다
gori run steps run 1 --yes
gori run steps issue 1 --variant=2 --step=5
```

모든 옵션은 [`gori run steps`](/ko/reference/cli/#run-steps)에 있습니다. MCP에서는 `create_steps`, `update_steps`, `run_steps`가 같은 일을 하고 `create_steps_issue`가 응답을 이슈로 등록합니다. 모든 요청은 scope 검사를 거치며 History에 `src:steps`로 남습니다.

## 다음 단계 {#next-steps}

- [접근 제어 테스트](/ko/guide/authorize/): 요청 하나를 여러 아이덴티티로 보내기
- [세션 바인딩](/ko/guide/proxy/#session-bindings): 응답의 값을 다음 요청으로 옮기는 방법
- [Repeater & Fuzzer](/ko/guide/repeater-and-fuzzer/): 요청을 고치거나 레이스로 보내기
