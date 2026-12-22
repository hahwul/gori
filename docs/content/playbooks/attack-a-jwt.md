+++
title = "Attack a JWT"
description = "Decode a JSON Web Token, tamper with its claims, and test whether the server actually verifies the signature."
weight = 70

[extra]
group = "Workbenches"
+++

This playbook takes a token off a captured request, reads its claims, changes one, re-signs it, and fires the classic verification-bypass payloads (alg:none, a weak-secret guess, header injection) to find out which the server accepts. Budget about ten minutes.

> **Before you begin.** Set up a project and scope for a host you're authorized to test ([Set up an engagement](/playbooks/set-up-an-engagement/)), and capture a flow that carries a JWT. An `Authorization: Bearer eyJ…` header is the usual source. The examples target `api.example.com`.

## 1. Send a token to the JWT tab

The **JWT** tab is off the bar by default. Press **`0`** and type "jwt", or use `Ctrl-P` → **Go to JWT**. Give it one of the nine slots in **Settings → Appearance → Tabs** if you work with tokens often. To find the token, open the captured flow in **History**, select the token text after `Bearer ` in the request detail, and press `Space` `S` (**Send selection to…**) → `j` **JWT**. That seeds a new JWT sub-tab and decodes the token live into its **header**, **payload**, and **signature** on the Decode lens.

The decode shows what the token *claims* without checking the signature, so a token that decodes cleanly is not necessarily one the server trusts. The rest of this playbook tests whether the server verifies it.

<figure class="tui-shot">
  <img src="/images/tui/jwt.svg" alt="gori JWT tab with a decoded HS256 token: the INPUT token under a →ENCODE lens chip, the decoded header JSON, a KEY card reading VERIFIED, and an ATTACKS list of generated payloads including alg=none case variants and signature stripping" width="1206" height="520">
  <figcaption>The <strong>JWT</strong> tab decodes a token live (header, payload, signature) and lists ready-to-send attack payloads: alg:none, weak-secret, and header injection.</figcaption>
</figure>

**Checkpoint.** The JWT tab shows the token's header and payload as JSON, with the signature below.

## 2. Tamper a claim

Switch to the Encode lens with `Ctrl-T`, or `Space` → **Load decoded claims** to load the decoded token into the Encode editors. Edit the **PAYLOAD** JSON: escalate a `role`, swap a `sub`, extend an `exp`. Pick the algorithm with `Ctrl-A`, which cycles the HMAC family, then `RS`/`PS`/`ES` at 256/384/512, `EdDSA`, and `none`. Set a **SECRET** for an HMAC algorithm, or point the **KEY** card at a PEM private key for an asymmetric one. The re-signed token appears live in OUTPUT. Copy it with `y`.

The same claim edit runs headless, taking the token from the argument or stdin. `--set KEY=VALUE` patches one claim (repeatable), or `--payload` replaces all the claims:

```bash
gori run jwt eyJhbGci... --encode --set role=admin --secret s3cret       # escalate one claim
gori run jwt eyJhbGci... --encode --payload '{"sub":"1","admin":true}' --secret s3cret
```

A `--set` value is parsed as JSON when it can be, so `admin=true` is a boolean and `role=admin` a string. Over MCP, `jwt_encode` takes the same `set` / `payload` edits.

If the token is `ES256` / `RS256` / `EdDSA` and you hold the signing key, `--key` takes it (inline PEM or a path), and `--verify` checks the signature, which the decode does not:

```bash
gori run jwt eyJhbGci... --encode --alg ES256 --key ./private.pem --set role=admin
gori run jwt eyJhbGci... --verify --key ./public.pem                # verified: yes | no (exit 0 | 1)
```

**Checkpoint.** OUTPUT holds a token carrying your edited claim, re-signed with the algorithm and secret you chose.

If the captured token uses HMAC and you do not know its secret, try a wordlist before re-signing. On the Decode lens, press `Enter` in the **KEY** card and pick a list. From the CLI:

```bash
gori run jwt "$TOKEN" --crack --wordlist secrets.txt --json
# Or: --crack --secrets 'first,second' --wordlist saved-list-name
```

A hit returns `secret` and `tried`; a miss returns `found:false` with the count (exit 1). Use the recovered secret in step 2. Over MCP, call `jwt_crack` with `token` and `wordlist` and/or a `secrets` array. This is offline and supports only HS256/HS384/HS512; a hit proves the key signs the captured token, and replay still checks what the server accepts.

## 3. Run the attack presets

You rarely know the secret, so let gori generate the bypass attempts. On the Decode lens, below the decoded parts, is a selectable list of **attack payloads** built from the token:

| Attack | What it tests |
|--------|---------------|
| **alg:none** | Strips the signature and sets `alg` to `none` (plus `None` / `NONE` case variants). Catches a server that accepts unsigned tokens. |
| **Weak secret** | Re-signs with a list of common weak HMAC secrets. Catches a guessable signing key. |
| **Header injection** | Manipulates the `kid`, `jku`, `x5u`, and `jwk` header parameters. Catches a server that trusts attacker-supplied key material. |
| **Algorithm confusion** | Needs the server's public key. Downgrades an `RS`/`PS`/`ES` token to `HS256`, HMAC-keyed with the public key's own bytes. Catches a server that dispatches on the token's `alg` and reuses its verification key. |

Generate the same set headless:

```bash
gori run jwt eyJhbGci... --attacks
gori run jwt eyJhbGci... --attacks --key ./server-public.pem   # ...plus algorithm confusion
```

To hand-craft a header-injection token rather than take the generated set (point `kid` at a file, or set a `jku`/`jwk` to key material you control), edit the header on `--encode` with `--set-header FIELD=VALUE` (repeatable) or `--header JSON`. `alg` still comes from `--alg`:

```bash
gori run jwt eyJhbGci... --encode --set-header kid=../../dev/null --secret ''   # empty-key kid traversal
gori run jwt --encode --header '{"jku":"https://you/jwks.json"}' --payload '{"sub":"admin"}' --alg RS256 --key ./yours.pem
```

The public key is whatever the target publishes. A JWKS `x5c` certificate works as well as a bare `PUBLIC KEY` block, and gori reduces either to the SPKI PEM a server would hold.

Over MCP the `jwt_attacks` tool returns the same list, taking the same key as `public_key`. `jwt_decode` / `jwt_verify` / `jwt_encode` cover steps 1 and 2. A hand-crafted header goes to `jwt_encode` as `header`, the whole header JSON, since there is no per-field `--set-header` counterpart. All of them are read tools available even under `--read-only`. They touch no network and write nothing, though a `key` / `public_key` given as a path is read from disk.

An **encrypted** token (five segments rather than three) is a JWE, and none of this applies to it. gori shows its protected header (`alg`, `enc`, `kid`) and generates no payloads, since there is no claims segment to tamper with and no signature to strip.

**Checkpoint.** The ATTACKS list is populated with ready-to-send token variants.

## 4. Replay and confirm

To find out whether a forged token works, send it to the server. Pick a payload (your tampered token from step 2, or a preset from step 3), copy it with `y`, paste it into the `Authorization` header of the captured request in **Repeater**, and re-send with `Ctrl-R`. Read the status against what the endpoint should return for a bad token:

- A `401` or `403` means the server verified the signature and rejected the forgery.
- A `200` where you expected a reject means it did *not* verify the signature and accepted the forged token.

**Checkpoint.** You can tell an accepted forgery (a success status) from a rejected one (`401` / `403`), and you know which presets, if any, the server let through.

## Next Steps

- [Crack and forge session cookies](/playbooks/crack-and-forge-cookies/): the same read-tamper-replay loop for signed session cookies
- [JWT](/guide/jwt/): the two lenses, re-signing, and every attack in depth
- [CLI Reference](/reference/cli/#run-jwt): every `gori run jwt` option
