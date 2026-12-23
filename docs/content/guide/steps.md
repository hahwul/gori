+++
title = "Testing Multi-Step Flows"
description = "Send a checkout, signup or approval flow with one step skipped, repeated, moved or sent as another user, and see which answers change."
weight = 72

[extra]
group = "Workbenches"
+++

Some flaws show only across several requests: an order confirmed without a payment, a coupon that works three times, a confirmation that belongs to someone else. **Steps** sends a flow in order, then sends it again with one thing changed, and shows which answers are different.

The **Steps** tab is off the bar by default. Press `0` and type `steps`.

## Try It {#try-it}

1. Go through the flow once in your browser. In **History**, mark its requests with `t` and press `Space` `>` `S`. They become steps, oldest first. From the **Repeater**, the same keys send the marked sub-tabs, or the one in front.
2. Connect the values. If the login sets a session or a step returns a cart id, add an [extract rule](/guide/proxy/#session-bindings) for it, and write `$BIND.NAME` in the later requests in place of the captured value. The `SETS` column shows which step filled each name on the last run.
3. Move to a step and press `m` to add a variant. **Skip each step** adds one variant per step in a single press.
4. Press `Ctrl-R`. gori says how many requests it will send and how many of them change state, then sends them one at a time.

```text
 #  STEP     REQUEST        SETS  base  no pay  coupon ×3  confirm as bob
 1  login    POST /login    SID   200   200     200        200
 2  cart     POST /cart     CART  200   200     200        200
 3  coupon   POST /coupon         200   200     200 ×3 ≠   200
 4  pay      POST /pay            200   skip    200 ≠      200
 5  confirm  POST /confirm        200   200 ≠   200 ≠      200 ≠
```

## Variants {#variants}

| Variant | What it asks |
|---------|--------------|
| **Skip** | Does the flow go on without this step? |
| **Repeat** | Does a one-time action work 2 to 20 times in a row? |
| **Move** | Does the server care about the order? |
| **Send as** | Does one step work for another [session slot](/guide/authorize/#session-slots-one-list-two-readers), such as another user confirming this order? |

A step sends what its Repeater sub-tab holds when the run starts. Press `g` to go to that request and edit it.

## Reading the Grid {#reading-the-grid}

Each row is a step and each column a variant. `base` is the normal flow. A `≠` means the answer differs from the normal one. Select the cell to see what changed:

```text
confirm · no pay vs base
- paid: true
+ paid: false

ignored  order (different on every run)
```

A `≠` is a lead, not a verdict. Here the order was confirmed with no payment, which is a flaw. In another flow the same mark may be a correct error message.

- gori sends the normal flow twice. What differs between those two runs, such as an order number or a time, is left out of every comparison and listed as `ignored`.
- Every pass starts without the session the one before it logged in to, so a variant that skips the login really has no session. A flow that begins already logged in keeps that session in every pass.
- When the normal flow itself is answered with a 4xx or 5xx, the variants are not sent. The next run offers to send them anyway.
- Press `p` for past runs. gori keeps the newest 20 of a scenario.

Press `⇧F` on a variant's cell to file it as an issue. A cell without a `≠` can be filed too: another user getting the normal answer is often the flaw itself. gori fills in the answer a fixed server should give, which you can change.

The issue gets a [retest](/guide/scanning/#retest-the-check-a-finding-carries) that sends the variant again up to that step. A variant that sends a step as another session slot, or that runs without the session the flow logs in to, gets no retest, because a retest always sends as the project's own session.

## Keys {#keys}

| Key | Action |
|-----|--------|
| `Ctrl-R` · `⇧R` | Run everything · only the variant under the cursor |
| `Ctrl-X` | Stop after the request in flight |
| `m` | Add a variant of this step |
| `⇧A` | Add a Repeater sub-tab as a step |
| `⇧K` · `⇧J` | Move the step up · down |
| `g` · `o` | Go to the step's request · open the flow this cell sent |
| `p` | Show a past run |
| `⇧F` | File this answer as an issue |
| `d` | Delete the variant, or on the step's own columns remove the step |
| `Ctrl-N` · `Ctrl-W` | New scenario · delete this one |

## What a Step Can Be {#limits}

A step is an HTTP request saved as a Repeater sub-tab. A sub-tab that is not saved with the project, such as a split request or an HTTP/2 field list, cannot be a step. Neither can a WebSocket session, or a request that still holds `§…§` markers.

JSON answers are compared value by value and pages line by line. A binary answer, a gRPC message or a body over 512 KB is compared as a whole. When such a body changes on every run, only its size is compared.

Requests go out one at a time. To send several at the same instant, mark them in the Repeater and press `Ctrl-R` for a race.

## Headless and From an Agent {#headless}

```bash
gori run steps create checkout --flows=11,14,15,17,20
gori run steps vary 1 --skip-each
gori run steps vary 1 --repeat=3:3
gori run steps vary 1 --as=5:bob
gori run steps run 1            # says what it would send
gori run steps run 1 --yes
gori run steps issue 1 --variant=2 --step=5
```

See [`gori run steps`](/reference/cli/#run-steps) for every option. Over MCP, `create_steps`, `update_steps` and `run_steps` do the same, and `create_steps_issue` files an answer as an issue. Every request is scope-gated and kept in History as `src:steps`.

## Next Steps {#next-steps}

- [Authorization Testing](/guide/authorize/): one request under many identities
- [Session bindings](/guide/proxy/#session-bindings): how a value moves from an answer to the next request
- [Repeater & Fuzzer](/guide/repeater-and-fuzzer/): edit the requests, or race them
