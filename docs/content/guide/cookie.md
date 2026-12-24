+++
title = "Session Cookie Security"
description = "Decode, verify, crack, and re-sign Flask, Rack, and Django signed session cookies."
weight = 55

[extra]
group = "Workbenches"
+++

The **Cookie** tab is a workbench for framework signed session cookies: **Flask** (itsdangerous), **Rack**, and **Django**. Decode one into its parts, verify a candidate signing secret or brute-force it from a wordlist, then edit the session and re-sign it. The [Decoder](/guide/decoder/)'s read-only `cookie-decode` / `flask-decode` / `rack-decode` / `django-decode` converters only show the parts.

Select a cookie anywhere (a **History** detail pane, **Notes**, …) and `Space` `S` (**Send selection to…**) → `k` **Cookie** to seed a new workbench sub-tab with it. Sessions are ephemeral, and nothing is written to disk. The tab is off the bar by default. Press **`0`** and type "cookie", use the command palette (`Ctrl-P` → **Go to Cookie**), or give it a slot in **Settings → Appearance → Tabs**.

## Two Lenses

A session has two views, toggled with `Ctrl-T`. The top card of each lens carries the switch on its border (` →FORGE ` on INPUT, ` →DECODE ` on PAYLOAD), and clicking it also toggles:

- **Decode**: paste a cookie into INPUT and its parts decode live in DECODED. **OPTIONS** pins how it is read: the format (`Ctrl-A` cycles `auto` / `flask` / `rack` / `django`; `auto` detects it from the punctuation), the Django HMAC algorithm, and a signing salt. **SECRET** holds a candidate key, and its verdict (`VERIFIED` / `NO MATCH`) is live as you type. If you do not know the key, press `Enter` there to try a wordlist (see below).
- **Forge**: edit the session in PAYLOAD (a JSON object for Flask/Django, the opaque base64 value for Rack), set a SECRET, and the re-signed cookie appears live in OUTPUT.

`Space` → **Load decoded payload** loads the payload currently decoded on the Decode side into the Forge editor, ready to edit a value and re-sign. Copy any result with `y` from a read pane, or `Ctrl-Y` while editing (the forged cookie with `Space` → **Copy forged cookie**).

> `VERIFIED` in SECRET means that this key signs this cookie. Forge re-signs with the secret, salt, and algorithm you give it.

## The Three Formats

| Format | Shape | Signature |
|--------|-------|-----------|
| **Flask** | `value.timestamp.signature` | itsdangerous HMAC (a leading `.` on the value marks zlib compression). |
| **Rack** | `base64--40-hex` | Base64-Marshal value + HMAC-SHA1. The value is opaque bytes, so Forge takes it as base64 rather than JSON. |
| **Django** | `value:timestamp:signature` | `django.core.signing`, a salted HMAC. A **session** cookie signs under a non-default salt; see below. |

## Cracking the Secret

Press `Enter` in **SECRET**, or `c` from a read pane (INPUT in READ mode, or DECODED), and pick a wordlist: a file, or a saved list by name. gori tries every line on your machine and sends nothing. The card counts the candidates tried, and `Esc` in SECRET, or `c` again, stops the search.

You can also type what to try into SECRET first. Then the search starts without asking:

- a **path to a file** (`~/` works) or the **name of a saved list** is read as a wordlist, one candidate per line;
- a **comma-separated list** (`admin,secret,changeme`) is tried inline.

The secret it finds is put into SECRET, ready for the Forge lens. A miss says how many candidates were tried. For Flask and Django it adds *under this salt*, because the right key does not verify under the wrong salt either.

> A Django **session** cookie (`django.contrib.sessions`) is signed under a non-default salt, so cracking it with the default salt fails. When the format resolves to Django, **OPTIONS** shows a ` salt:signing ` badge. Click it (or `Space` → **Toggle Django salt**) to flip the salt field to `django.contrib.sessions.backends.signed_cookies`. Verify, crack, and forge then all sign under it. You can also type any salt by hand. The same applies to `--salt` on the CLI, where a Django `--verify` or `--crack` that fails under the default salt prints a hint naming the session salt.

## Headless

```bash
gori run cookie eyJ1c2Vy...                                  # decode (auto-detect, default)
gori run cookie eyJ1c2Vy... --verify --secret s3cret         # does this secret sign it?
gori run cookie eyJ1c2Vy... --crack --wordlist words.txt     # brute-force the secret
gori run cookie eyJ1c2Vy... --crack --secrets a,b,s3cret     # …or an inline list
gori run cookie --forge --type flask --payload '{"admin":true}' --secret s3cret
cat cookie.txt | gori run cookie                             # cookie from stdin
```

The cookie comes from the argument or stdin. No project or capture is involved, and everything is computed locally. `--type` pins the format (default: auto-detect), `--salt` sets the Flask/Django signing salt, `--algorithm` the Django HMAC algorithm (`sha256` or `sha1`), and `--format` is `text` or `json`. `--forge` defaults the algorithm to `sha256`. Left unset, `--verify`/`--crack` read it off the cookie's signature length, so an older SHA-1 app is not misread as a bad key. Flask/Django `--forge` takes a `--payload` JSON, and Rack takes the opaque `--value`. `--timestamp UNIX` stamps the forged cookie with that second instead of now. See the [CLI Reference](/reference/cli/#run-cookie).

Over MCP, `cookie_decode` / `cookie_verify` / `cookie_crack` / `cookie_forge` are read tools available even under `--read-only`, since they touch no network or state.

## Next Steps

- [JWT](/guide/jwt/): the sibling workbench for JSON Web Tokens
- [Decoder](/guide/decoder/): decode a cookie inside a longer transform chain
- [Repeater & Fuzzer](/guide/repeater-and-fuzzer/): send a forged cookie to the target
