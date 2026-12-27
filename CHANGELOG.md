# Changelog

## Unreleased

- Probe reports fewer false positives. Parameter path traversal no longer treats two files that differ only in ordinary numbers as the same file, and the source-code and operations-endpoint checks leave public code-host and paste-site raw views alone.
- Parameters, the OpenAPI export and LLM call details read a JSON list that mixes numbers with objects correctly. In `{"items":[1,{"id":"x"}]}` the parameter was named `items[].items` instead of `items[].id`, and a tool call could lose its input (#2452).
- In **Settings → Tabs**, choose a left sidebar for each tool or keep the default horizontal sub-tabs. Use ↑/↓ or drag the scrollbar to switch sub-tabs, then → to enter the pane (#2432).

- Authorize calls fewer requests a bypass that are not one, and misses fewer that are. An expired baseline session, a single-page app's empty shell, an answer without data and a static file no longer read `same`, and a page that only carries a fresh token no longer reads `review`. A refusal at `200` now reads `different`: an error or an empty list in JSON, a denial page, a script that sends the browser to sign in, a gRPC status. A busy server's `429`, a bot check, a CSRF failure or a refusal that still holds some of the baseline's data no longer counts as `enforced` (#2390, #2405).
- Authorize runs several times faster. It replays up to four requests at once and reuses each identity's own connections, and it holds far less memory when responses are large. It asks nobody else when the baseline gets no answer, replays a request that `--query` finds several times only once, and judges large responses in about half the CPU time (#2394, #2405).
- Authorize waits when a server says to slow down, then sends the refused request again. It stops asking a host that no longer answers, and says when an identity was only ever asked to sign in, because its session may have expired (#2405).
- Authorize passes over sign-out requests, which ended the sessions the rest of the run needed. `--unsafe-methods` replays them (#2390).
- **Compress** warns about low disk space and stops if it detects a project change before deletion. If reclaiming space fails after deletion, **Retry** runs only VACUUM.

- The OAST tab is faster and holds far less memory. A project with thousands of callbacks opens at once, a callback of several MB scrolls without lag, and a burst of callbacks or a large poll no longer freezes the screen (#2372).
- OAST callbacks are no longer lost when you stop a listener or leave the project during a poll, or when the project database is busy. The tab says so, keeps them in memory and saves them again. A provider that answers with a log of more than 2,000 entries no longer announces all of them on every poll (#2372).
- When an interactsh server no longer holds a session, for example after a restart, the error says so and that resuming the listener brings its payloads back (#2372).
- A Fuzzer run with large responses can be saved again. Its archive gave up as soon as answers arrived faster than the disk took them, so `Shift-E`, `gori run fuzz save` and MCP `save_results` lost the run (#2363).
- The Fuzzer's count and time left stay current on a fast run, where they used to stop near 256. A run also takes less CPU, and less than half the memory when responses are large (#2363, #2444).
- A Fuzzer run against a rate-limited target tests every payload. It waits for as long as the target lets some requests through, settles near the rate it allows, and waits out a request-time macro step answered `429` too. It used to give up on a payload after two tries and leave most of a list untested. Payloads the target refuses for their content can hold up the run for a minute or two, not at every refusal. A run against a slow limiter can now take minutes, and Param Miner paces itself the same way (#2444).
- `gori run fuzz save` finishes the saved run when you close the terminal, press `Ctrl-C` twice or pipe it into `head`. The run used to stay `running` without its last results (#2444).
- Deleting a large saved Fuzzer run no longer freezes the screen, closing several running Fuzzer tabs waits two seconds at most for all of them, and reopening a large run reads only the bodies the list can show. A result you opened stays on screen when a long run drops its row from the list (#2444).
- `--retries` in the Fuzzer no longer sends a POST again when the target had begun to answer it, and keeps to `--rate` (#2444).
- Auto-marking no longer takes an XML body for a form, which percent-encoded an XXE payload, and it marks the values of a JSON body of any size (#2444).
- gori raises its own open-file limit at start, so a run with 300 connections works where the system allows a program 256. If it still runs out, a failed request says so instead of `host unreachable` (#2444).
- MCP keeps the rows of finished fuzz jobs up to 256 MB in total. Past that, the job that ended first loses its rows and keeps its counts, and `results_emptied` says where to read them (#2444).
- Auto-calibration in the Fuzzer (`--ac`) no longer drops an answer only because it is as large as the noise. A response stays when its words, headers, cookies, redirect or gRPC status differ from every sample, so `Invalid password` stands out from `Invalid username`, and a value that varies in length floods the results less often (#2392).
- Auto-calibration finishes sooner, because its samples go out in parallel: 0.4 s instead of 6.8 s for 40 positions at 50 ms a request. It also waits out a rate limit instead of taking the 429 for the target's normal answer. A sweep whose answers repeat takes a half to a quarter of the CPU when they are compressed or large (#2392).
- A saved Fuzzer result shows the request sent on the wire only when it differs from the one the run built. In JSON, `wire` is null otherwise (#2363).
- Undone edits can be redone: `⇧U` in READ, or `Ctrl-⇧Z` where the terminal reports it. `Ctrl-Z` now also works in `TARGET` and `SNI`, the `/` filters, the find, rename and tag prompts, settings and form fields, the JWT and Cookie key and salt fields, and the byte editors, and takes back typing in one-line fields a word at a time. `Ctrl-U` clears those key and salt fields and the Decoder's CHAIN up to the cursor (#2356, #2387).
- The Repeater is faster. Typing in a 64 KB or larger request no longer lags, a project with many large tabs opens sooner, and a response shows as soon as it arrives. Past sends keep at most 64 MB per tab, so a tab sent many times against a large response holds fewer than 50 (#2361).
- The Issues and Notes tabs stay fast in large projects. Issues no longer keeps every issue's notes in memory, captured traffic no longer makes either tab read everything again, and typing in or saving a large note does a fraction of the work (#2371).
- Notes and an issue's notes are saved while you type, two seconds after you pause, so a closed terminal costs you a few seconds of text instead of all of it. `Esc` in Notes saves at once. `● unsaved` on the border means the text could not be saved, because another session changed it or the project is busy. (#2375)
- [Theme Playground](https://gori.hahwul.com/themes/) lets you preview themes in the TUI’s History, Detail and Settings views, edit, generate and share palettes, check contrast and download JSON for `~/.gori/themes/` while keeping edits across language switches. Press `r` in the TUI theme picker to preview another installed theme at random before or after opening a project (#2380, #2384).
- **Reopen closed tab** in `^P` brings back a Repeater, Fuzzer, Miner or Sequencer tab you closed in this window, with its request, config and name, and a Repeater tab's last response (#2355).
- The Decoder, Sequencer and Comparer handle large inputs faster and hold less memory. The Comparer switches between request and response without comparing again, and the Sequencer's report over 50,000 tokens takes about a quarter of the time (#2360).
- Typing in the Decoder's CHAIN re-runs only the steps from your edit on, so an `exec:` command that succeeded is not run again for every letter you type after it. `Enter`, with the completion list closed, runs the whole chain again (#2360).
- A live Sequencer run stops and says why once its tokens add up to 256 MiB. A token location that takes in whole pages used to fill memory (#2360).
- `gori run` takes the name a sibling command uses for the same flag: `--request` or `--request-file`, `--insecure`, `--unsafe` or `--unsafe-methods`, `--include-sensitive` for `--show-values`, and `send --target`. `send --flow 1` now names the command that resends a captured flow (#2354).
- The Sitemap can show only the endpoints you have not tested yet (`Space` `Z` `U`), and `Space` `f` lists every captured request of the selected host or path in History (#2353).
- The Repeater puts `▾` on the border of a request or response that goes on below the pane, and a sub-tab gori named keeps the end of its path, as in `GET /api…/members` (#2353).
- `⇧K` and `⇧J` move a payload set up or down in the Fuzzer's CONFIG card, which changes the position it feeds (#2353).
- `gori settings import FILE --dry-run --diff` shows which fields would change and how many entries each list would replace. Both preview modes leave local files untouched, and the diff hides command text and private values.
- Project settings show `● unsaved` until an edit is applied. Clearing Bind Port, Bind IP, a timeout or the capture limit goes back to the global value, where it used to be refused as invalid (#2353).
- Press a tab's number twice to go straight into it from anywhere: `5 5` reaches the Repeater's panes, where it used to take `5` and `Enter` twice. The tab bar names the key. A saved Repeater session now opens on REQUEST instead of TARGET, and a new one still starts on TARGET (#2350).
- Probe can group its findings by site. `Space` `Z` `C` goes from by check to by site to one row per finding. A site's row counts its findings by severity, the worst site comes first, and `c` on it dismisses the findings it shows (#2347).
- `Space` `Z` `r` marks where a response repeats what its request sent, in the History detail and the Repeater. Orange means a quote or an angle bracket came back unescaped, and the border says which one and where, such as `q · script · raw " >`. `Ctrl-F` with nothing typed steps through the marks. `gori run show --reflected` and MCP `get_flow` with `reflected:true` list the same (#2344).
- New Steps tab for flaws that span several requests, such as an order confirmed without a payment. Send a checkout, signup or approval flow in order, then again with a step skipped, repeated, moved or sent as another user, and see which answers changed. One key files an answer as an issue with a retest. `gori run steps` and MCP `run_steps` do the same (#2333).
- The Sitemap shows the screens of a single-page app that never asked the server for a page, as `route` rows. It reads them from the `Referer` of the requests they made, so it works on traffic you already captured, and with the DOM hooks on it also adds hash routes (`#/orders`, `#users/5`) and the screens that made no request. An app whose API is on another origin needs the hooks, and its host row says so. A filter on the address, such as `path:/orders`, covers the rows too. `gori run sitemap --routes` and MCP `list_sitemap` with `include_routes` give the same rows (#2422).
- An include rule such as `shop.test/api` now covers what captured JavaScript references on a non-default port. With the scope lens or `--in-scope` on, those `js` rows of the Sitemap used to disappear while the captured requests beside them stayed (#2426).
- A `-tag:` filter in the Sitemap also takes away the folders and hosts it leaves empty. Their bare rows used to stay behind (#2422).
- New DOM tab. Turn its hooks on and gori records what in-scope pages write to dangerous sinks such as `innerHTML`, where each value came from, and how `message` listeners check the sender. `gori run dom`, `gori run capture --dom-hooks` and MCP `list_dom_events` cover the same data (#2322).
- MCP `send_request` says what the project's rules did: `extracted` names each value an extract rule found, or why it found none, `skipped_rules` gives the reason a Match & Replace rule did not apply, and `sent_as_text` lists a `$BIND` name nothing filled in. `gori run` prints the last two on STDERR. Fuzz, mine, sequence and minimize runs report `sent_as_text` too, and a minimize that sent one no longer saves the trimmed request, which had lost its session header (#2327, #2376).
- The Repeater keeps its place in the response when you send again, and `Ctrl-F` opens with your last search (#2327).
- When an agent or `gori run` rewrites and sends a request you have open in the Repeater, the new response arrives with it. The tab used to show the new request beside the old response (#2376).
- `n` in Discover starts a run on a URL you type. With finished runs listed, you had to dismiss them all first (#2387).
- An issue an agent deletes takes its mark with it. The mark used to stay as `1 hidden` and take the severity and delete actions out of the menu (#2387).
- An Intercept edit you undo no longer counts as an edit: the message goes out exactly as it was held, a mismatched `Content-Length` included (#2387).
- Saving a Repeater tab no longer overwrites what an agent or another window changed in it since you opened it. Both are kept, yours in a new tab next to it (#2385).
- Quitting or leaving a project names the edited Repeater tabs it cannot save, such as `Repeater (SAML): 1`. Those edits used to be lost without a word (#2376).
- **Run history** in the Fuzzer (`Ctrl-P`) also lists the runs an agent or `gori run fuzz save` stored, and opens one in a tab of its own with the first request it sent. It works with no Fuzzer tab open (#2385).
- The byte editor and the hex views show 8 bytes a row in a pane too narrow for 16, where the last ones used to be cut off. After you leave the byte editor, `Ctrl-Z` takes back the byte edits, then the typing before them (#2385).
- The Sitemap sends `/blog/` to the Repeater, where it used to say that the path had no captured request, and says how many of the marked paths it could not open (#2385).
- A number typed in the sub-tab finder picks the tab with that number, before the tabs that only have the digit in their path (#2385).
- gori says how many bytes follow the last chunk of a chunked body, and a comparison no longer calls two messages identical when only those bytes differ (#2376).
- A request the scope refuses no longer uses up `--max-requests`. A fuzz run whose first payloads were refused used to stop with its budget spent and nothing sent (#2379).
- A minimized request whose body was removed says `Content-Length: 0`. It kept the old length, so sending it waited for a body that never came (#2379).
- `body:` searches the whole body instead of the first 8 KiB, and finds text in compressed and chunked bodies. Results are complete while the search index is still being built, so `gori run` and MCP no longer refuse a search for it. `body~` reads compressed bodies too, and is much faster when the pattern holds a fixed word (#2389, #2402).
- A search finds text that was encoded on its way: `path:`, `url:`, `header:` and a bare word match percent-encoding (`path:<b>` finds `%3Cb%3E`), and `body:` and `ws:` match JSON and HTML escapes too. `header:` no longer matches the request line or the status line; `header~` still does. `body:` with a two-character Korean, Chinese or Japanese word is much faster (#2411).
- An address pasted into a flow filter finds its flows: `https://acme.test/login`, `localhost:3000`, `host:acme.test:8443`. `dur:12` and `size:3.4k` match what the column shows, `status:<400` leaves out flows that failed with no response, and an upload is no longer hidden as a static asset (#2402).
- The History detail is faster with large bodies: moving between request and response, selecting text, and keeping `Ctrl-F` open (#2402).
- MCP no longer passes over what it did not do. `jwt_encode` asks for a missing `secret` instead of signing with an empty one, `update_*` tools refuse a call whose blank fields change nothing, a payload set or processor refuses a key it does not know, and `macro_every: 0` says that the steps do not run (#2389).
- `cookie_verify`, `cookie_crack`, `cookie_forge` and `gori run cookie` refuse an `algorithm` that Flask and Rack cookies cannot be signed with. It used to be ignored, so "invalid" was about another algorithm (#2389).
- A Fuzzer run that matches on 429 (`--mc 429`) no longer says that those payloads were not tested (#2389).
- An extract rule's condition and an agent's or `gori run`'s intercept filter refuse an unknown field or a value that can never match, such as `status:>=foo`, and say why (#2379).
- An object id test in Authorize names the identities it left out because no id was given for them. MCP `authorize_start` and its results used to list them as tested (#2376).
- The JWT tab fills SECRET with the key that verified the token when you go to Encode, and warns when a token is signed with an empty key (#2327).
- Finding a JWT or cookie signing secret is two to five times faster in the tabs, `gori run` and MCP. The JWT and Cookie tabs redraw large tokens and many sub-tabs faster, and a cookie crack stops when you change its input or close its sub-tab (#2357).
- The Cookie tab finds a signing secret the way the JWT tab does. `Enter` in SECRET picks a wordlist, the card counts the candidates tried, and `Esc` stops the search. A `~/` path or a saved list's name typed there is now read as that list, where it used to be tried as the secret itself (#2367).
- A query takes `request.` and `response.` prefixes, so `response.status:404` works, and `status_code:200` points to `status:`. Both used to find nothing without a word (#2327).
- `gori run` says when the path in `--target` is not used, and when it is waiting for a request on stdin (#2327).
- On an 80-column screen the Intercept queue shows each request's path instead of the same host on every row, and the forward and drop keys come back as soon as something is held (#2330).
- Intercept marks a held message whose client has disconnected (HTTP/1.1) or cancelled the request (HTTP/3): `gone` in the queue and `CLIENT GONE` on the open message, `client_gone` in `gori run intercept` and MCP. It stays held, and forwarding the request still sends it to the origin (#2369).
- Intercept stays quick while it holds messages of several MB. Typing, moving through the queue and drawing no longer slow down with the size of the body, and use far less memory (#2358).
- In the Fuzzer results, `y` copies the selected row, and a cursor you have not moved stays on the first row, so a new sort shows its top result (#2330).
- `Option-←` and `Option-→` move by word in Terminal.app and Ghostty with their default settings (#2330).
- When a bare word finds nothing, History, the Sitemap, `gori run` and MCP say that it searches the method, host and path, and point to `body:` (#2330).
- After an import, gori says when the current History view hides the imported flows (#2330).
- The palette finds Link… by `issue`, Toggle capture by `stop capture`, Session slot by `identity` and Answer the agent… by `approve` (#2330).
- `gori tui --project NAME` opens a project directly. `gori run` accepts an id the way it prints it (`#58`), and an unknown flag gets a better hint: `-mc` points to `--mc`, and `--status` on a command that takes a query points to `-q 'status:…'` (#2330).
- Probe explains its boolean and time-based SQL injection findings and gives them CWE-89 (#2330).
- MCP `get_current_context` names the open Repeater tab as `active_repeater`, with the `id` and `tui_index` the other tools take (#2330).
- A saved Fuzzer run that had no match rule says so when you reopen or list it, instead of counting every response as a hit. MCP and `--format json` report it as `match_rules` (#2334).
- A race or timing comparison accepts a captured request beside a copy you edited. It is still refused when the capture's own bytes would change (#2334).
- The answer to an approval tells the agent whether to retry the call, and `APPROVAL_PENDING` says when no gori window is open to show the card (#2334).
- MCP `fuzz_results`, `mine_results`, `authorize_results`, `discover_results` and `sequence_results` take `wait_ms`, and a server started with a tool profile names the features it left out (#2334).
- `Enter` in Authorize opens the selected identity's request and response in full, and `Tab` moves to the next identity at the same line. From there or from the list, send that request to the Repeater or the Fuzzer, compare its response with the baseline's in the Comparer, or press `Shift-F` to file an issue with both exchanges attached. In the space menu, Run all moved from `a` to `A` (#2339).
- A flow opened from the Sitemap, Discover, Params, Probe, Activity, Steps, the DOM tab or a link in an issue or note returns there on `Esc`, as you left it, instead of to the History list. `Esc` on the card that Mine parameters, Send to Sequencer or Send to Steps opens returns to the flow (#2339).
- Mark two or more Repeater sub-tabs and press `Ctrl-R`: one card asks whether to send them separately, on one connection, at once as a race, or as a timing comparison of two. Each answer lands in its own tab, with its status beside the tab name. This replaces Send group, Race marked sub-tabs and Timing analysis in the space menu and the `%%%` separator; a tab saved with `%%%` offers to open each request in its own sub-tab (#2326).
- **Link…** on a Fuzzer result attaches that row's request and response to an issue or a note, and a new issue starts with its host and payload. It used to link only the session, so the issue had no evidence (#2342).
- When you edit a match rule after a Fuzzer run, the RESULTS border says `rule changed · ^R to apply`. The hits on screen still answer the old rule, and nothing said so (#2348).
- A History flow recorded from a Fuzzer row that followed redirects now says that its response came from the last redirect (#2342).
- With `--json`, every `gori run` command that refuses to run prints an error object with an `error_code`. About half of the refusals printed nothing on stdout (#2345).
- A masked credential header carries a tag, such as `[REDACTED:3f1c9ab4]`, in MCP, `gori run` and exported reports. The same value always gets the same tag, so you can tell two users' cookies apart without seeing them. The key behind the tags is now kept in `redaction.key`, so no read or export rewrites `settings.json` (#2345).
- The Fuzzer can send its payloads in groups that arrive at the same moment, to get past a limit that only holds for one request at a time. Set **Together** in the CONFIG card, and the `group` column shows which requests went out together. `gori run fuzz --race=N` and MCP `race_count` do the same when a position is marked, where they used to ignore the payloads and send copies (#2338).
- A Fuzzer race over HTTP/2 or HTTP/3 now really arrives together, in one packet on one connection. It used to send the copies one after another and still call the run a race (#2337).
- History and Activity use far less CPU in a project with a lot of traffic. A filtered History no longer searches the whole project again after each of gori's own writes, which it did even while idle, and Activity reads only the events added since its last refresh. A large response open in the detail no longer keeps a core busy, a list with large responses loads faster, a sorted list no longer re-sorts the whole project during capture, and scrolling deep into a long one-line Korean, Japanese or Chinese body stays smooth (#2323, #2364).
- Authorize reports a bypass only when an identity got exactly the baseline's response. A similar one, such as another user's own order list, now reads `review` and says how many values differ, and the summary counts it as `to review`. A leaked page that carries a fresh token on each load also reads `review`. A row also says how many identities were not sent (`enforced · 1 not tested`), and a drop header written with its value is refused instead of dropping nothing (#2324).
- The approval card for an agent's send shows the method, the path and what the call changes, with header names only. It used to look the same for a `GET` and a `DELETE`. Rewriting the saved session before the retry, its WebSocket messages included, or changing an env var it uses asks again. A run of saved steps names the host each step dials (#2324, #2343).
- MCP `update_repeater` can change only the `method`, `path`, `headers` or `body` of a saved request. It refuses to save the text `[REDACTED]` over a stored credential, sends that carry that text say so, and `minimize_repeater` masks credentials unless you pass `include_sensitive` (#2324).
- Quitting gori or leaving a project asks first when unsaved Fuzzer hits, Param Miner findings, Sequencer tokens or requests that Authorize flagged would be lost (#2324).
- The Repeater marks the answer on screen as the previous one while a new send is out, and shows the answer to a session an agent created and sent (#2324).
- Copying a line from a JWT pane, or sending it to another tab, gives the whole token instead of the shortened one on screen (#2324).
- Param Miner no longer leaves the JSON body unchecked for a `PUT` after you mined a `GET` (#2324).
- The active Host-header check no longer risks leaving its response in a shared cache: it sends its own cache key, which also finds the bug behind a warm cache (#2319).
- Probe reports fewer false positives. The request smuggling, NGINX alias, path traversal, template injection, JWT signature, rate-limit, path normalization, HTTP method and backslash checks now confirm a hit against a control. AWS key ids in signed URLs, private-key headers with no key, empty `.env` values, pages that only mention a debugger, `Set-Cookie` on a response every cache must revalidate, `message` listeners on workers and sockets, and page redirects that stay on the same site are no longer reported (#2319). Neither are DOM values that a script only compares or sanitizes, a page that shows a random block or a fresh token on each load, a database error that only refuses a value, a search box, or a page that merely quotes a config file (#2329). A stack trace on a page that is not an error is now Low, since the page may only be quoting it (#2335). So are a CORS answer that trusts another host of the same site, and a CDN or load balancer cookie without `Secure`. An `Allow` header that lists only `PUT`, `PATCH` and `DELETE` is Info. The inheritance helper in bundled scripts and `_.set` with a fixed path are no longer reported as prototype pollution (#2336). An access-control bypass now has to repeat and must not be the page an unknown path gets. Cookies being deleted, keys in a URL that are meant to be public, prerendered or versioned JSON files, `Bearer undefined`, and text that only mentions a script tag are left alone (#2393). Nor are message handlers that check the sender in a less common way or answer a consent framework, `postMessage` calls that carry only fixed text, navigation that stays on the page's own URL, bundled scripts that only link a class to its parent, scripts inside an HTML comment, temporary AWS keys that Amazon Cognito issues to the browser (now Low), and mixed content or a missing integrity hash on a loopback address (#2395). Path traversal needs a server that does not simply keep the path inside its folder, and is now Medium until a file outside is read; error-based SQL injection must repeat, and full-text, JSON path and unknown-column errors no longer count (#2397). Placeholder and documentation secrets, analytics session ids, single-use tokens, CDN cookies, an answer that only the user's own browser may keep (now Low), a script that rebuilds the page's own URL, message data from a sender the script checks, a minified name that looks like lodash, and scripts from the site's own other hosts are left alone too, and DOM values that only the page itself can set are now Low (#2401). An access-control bypass on a site that answers every address with a page is asked for again before it is reported, and a file check stops where the server redirects every address to another host (#2404). A page or script whose name only mentions GraphQL, an empty JSON answer, a missing bucket on more storage providers' own names, Keycloak's login cookie, a manual that says you can ignore a step, and a spoofed host that an API only echoes back are left alone too (#2409). So are a page that reads or prints a JWT but serves everyone, an access rule that one server of a pool lacks, a server that waits for the rest of any unusual request, a file that the browser saves instead of showing, and a cookie deleted with an unusual date (#2439). So are sample keys in documentation, public site keys and SAML signatures in a URL, a web app manifest or public key set that caches may keep, missing headers on error pages and sign-in challenges, a script address that code puts together, the source map of a public library, a version range on a package CDN, and a lodash call with a single argument (#2446).
- Probe finds more. Active checks now test nested and numeric JSON values, GraphQL variables and multipart form fields, not only top-level JSON strings (#2329). Blind SQL and NoSQL injection show up from one missing row on a page of any size, and a hit is asked again before it is reported. Blind SQL injection into a number (`id=42`) no longer needs aggressive mode (#2331). Minified `message` handlers, multi-line `postMessage` calls, stack traces inside JSON, scripts with a regex inside a template literal, redirects to a full URL on the same site, `.env` files without a well-known key, `/gql` endpoints, and current OpenAI and Anthropic key formats are now recognized. Blind injection that shows only in where a redirect leads, redirects behind a loose host check, database errors past the first 64 KB of a page, NGINX aliases to a directory with another name, directory listings from IIS, Tomcat, Jetty and Python, and secrets in served key or config files are found as well (#2329). So are a gate that `//admin` slips past, an unverified JWT that is sent in a cookie and a header at once, a `.env` or metrics page labelled as HTML, reset-link tokens in URLs, and `pw` login fields (#2393). Active checks leave anti-CSRF tokens as captured (#2319). Message handlers passed by name, writes through `__proto__`, secrets past the first 64 KB of a page or script, more database and Java errors, JSONP served as HTML or text, OpenAPI specs in YAML, more debug toolbars, bucket listings and password hash formats, and outdated jQuery UI and PDF.js are found too (#2395). So is blind injection on pages that carry a fresh token, print the value or change with every request, in search boxes and in sort columns, along with CRLF injection through a redirect's path and open redirects through a bare host name or behind the site's own address (#2397). So are secrets anywhere in a script of up to 2 MB, tokens of ten more services, a Supabase service key, error pages of more databases, ORMs and frameworks, password hashes in Django, Spring and Next.js formats, more `.env` password names, `message` listeners registered through jQuery or `attachEvent`, a `postMessage` origin check that a look-alike host passes, and outdated libraries in more URL layouts (#2401). Active checks try again with fewer values when the server refuses the whole request over one of them. SQL injection that shows only as a server error for an odd number of quotes, in a sort direction or in a list of numbers is found, and so are blind command injection inside quotes or in a form field, GraphQL introspection on servers that look at `Accept`, and an open CORS policy on endpoints that take only writes. A reflected quote that ends its attribute or script string is now Medium (#2404). JSON sent under another content type, or inside a query or form parameter, is tested as well, and so are GraphQL variables in the malformed-input check. Open redirects behind a check that wants the allowed name at either end, rate limits that a spoofed address slips past to a login error, more Spring Boot Actuator pages, HAProxy statistics, Apache server-info, and tokens signed with more documented or Base64-decoded default keys are found too (#2409). Active checks also find an unverified JWT on pages whose content changes with every request, a spoofed address that opens a site closed as a whole, a `Host` written with escaped slashes, GraphQL introspection on servers that got a compressed request, a file parameter that stands behind a token, URL or date, and SQL injection behind a column with its direction (`sort=name desc`) or inside parentheses. Out-of-band checks read multipart fields, JSON sent as text, and JSON inside a query parameter. Passive checks know a vendor's key in a URL whatever the parameter is called, SQLite errors inside JSON, sender checks written as a loose pattern, and a policy that allows `https://*:*` (#2439). SQL injection in a sort field, a page size or a list of columns shows on every database, XPath injection shows too, and a long form no longer spends its turns on empty fields. So do redirects through `////host`, template errors of Django and Go, header injection by a line feed alone, an unverified JWT in the query string, and rate limits that count one spoofed address like any other. A path check tries upper case and a trailing slash without aggressive mode. Passive checks recognize .NET connection strings and machine keys, error texts of more databases, metrics served as plain text, a session cookie that came out of a cache, Swagger UI, libraries inside a bundle, and more token names in URLs (#2446). GitLab runner, deploy, agent, SCIM and app tokens, and the keys of Gemini (`AQ.…`), NVIDIA, Pinecone, LangSmith and Sentry, are recognized in responses, WebSocket messages and URLs (#2451).
- **Confirm smuggling…** on a Probe request smuggling finding checks whether other users can be hit, or only your own connection. It asks before it sends, compares against a harmless control, and saves the verdict with the two requests that prove it. `gori run probe confirm` and MCP `probe_confirm` do the same (#2341).
- The request smuggling check confirms a desync when the next request gets the hidden path's answer instead of its own, which it used to miss. It rates that High, not Critical: it shows a desync on your own connection only. A cache in front can no longer keep the wrong answer for other visitors (#2340).
- Probe is faster and sends fewer requests for the same findings. Scanning a page or script takes about a third of the time it did, a large image is no longer read whole to be scanned, an active check stops as soon as the answers decide its result, and a file's cache-busting parameter (`/app.js?v=3`) is no longer probed outside aggressive mode (#2319, #2320). The JWT and HTTP method checks test paths that differ only in a number (`/users/1`, `/users/2`) once (#2336). Judging the answers of an active check takes about a fifth of the time on pages of 36 KB and more, and CORS and method checks skip public static files or ask once per directory (#2393). The injection checks send about a third fewer requests to a page that ignores its parameters (#2397). In a busy project its background work no longer pauses the proxy, holds every queued body in memory, or counts a finding twice (#2359). Saving the findings of a captured page takes about a third of the time, and less still when several are saved together (#2401). The JWT, Next.js middleware and path checks stop after fewer requests on a server that refuses them (#2404). Checks of one request share the answers they have in common, and the time-based checks stop sooner on a server that does not wait (#2409). A filter that drops requests instead of refusing them no longer costs the full timeout each time, the path, file and smuggling checks send fewer requests that cannot change the result, and `gori run probe --persist` needs about a quarter of the memory on a project with 100,000 flows (#2439). The CORS and JWT checks ask once for paths that differ only in a UUID or another id (#2446).
- An active Probe scan works on several hosts at once, four by default, and still sends each host one request at a time. Set the number in Settings › Network, with `gori run probe --concurrency` or with MCP `concurrency` (#2373). A host that stops answering no longer holds up the rest: Probe checks it with the captured request, tries it again later, and names the endpoints it had to skip (#2359).
- A page or script written to be slow to scan can no longer freeze the proxy. Several Probe patterns took 1 to 35 seconds on 250 KB of repeated text, and so did redacting a token in an export (#2439).
- The time-based SQL injection check no longer comments out the rest of the statement. In an `UPDATE` that was the `WHERE`, so the probe could overwrite every row of a table. On MySQL it now waits once for a statement instead of once for each row (#2439).
- Probe's NoSQL injection check asks a `PUT`, `PATCH` or `DELETE` only in aggressive mode. Its not-equal operator could change or delete every other record, and unsafe methods alone used to allow it (#2440).
- `Ctrl-C` during `gori run probe` prints what was found so far and exits 130 (#2439).
- Probe reports a Google API key as its own Low finding, since these keys are meant to ship in a page, and recognizes the Rails web-console by the markup it really renders (#2319).
- Settings → Appearance adds two themes. `cheongja` pairs pale jade with deep teal outlines, and `najeon` brings mint and lilac accents to a midnight blue background (#2317).
- Authorize can ask for another user's object, not only replay the URL with another user's headers. Name where the id is and each identity's own id: `Space` → `o` on the Authorize tab, `gori run authorize --param path:2 --owns low-priv=2077`, or MCP `authorize_start{object_param, object_ids}`. A public object or two answers that look alike read `review`, not a bypass (#2308).
- Edit a Repeater request as the exact HTTP/2 or HTTP/3 field list, to send reordered pseudo-headers or CR, LF and NUL inside a field: `Ctrl-P` → Edit request as an HTTP/2 field list. The tab is not saved with the project, and quitting with one open asks first. `gori run repeater h2 --fields` reads the same JSON and now refuses an unknown or repeated key and a non-string body. An HTTP/2 or HTTP/3 send whose text holds those bytes is refused with a pointer to the field list.
- Test whether a service provider trusts a SAML user nobody signed: `gori run saml` and MCP `saml_attacks` build signature-removal, signature-wrapping and NameID-comment variants of a captured response, without a key. On a Repeater SAML tab, `Ctrl-P` → SAML: signature-bypass variants puts one into DECODED (#2311).
- Undoing an edit in a Repeater SAML tab sends the captured parameter byte for byte, and editing the XML keeps its CRLF line endings (#2311).
- An active Probe scan says what it did not test: endpoints outside the scope, and checks that are off, need unsafe methods, covered only part of a request or got no answer. See it on STDERR of `gori run probe --active`, as `coverage` in MCP `probe_scan`, or on the status line when a manual scan ends in the TUI. It also lists checks that met a rate limit (429) (#2446). When no probe got an answer at all, `gori run probe --active` now exits 1 instead of 0 and `probe_scan` returns `active_tested: false`, so a CI job without a scope no longer passes untested (#2315, #2324).
- A finding from an active Probe check keeps the request and response that proved it, in History as `src:probe`. Opening the finding, sending it to the Repeater and promoting it to an issue use that proof instead of the original flow (#2315, #2324). `Enter` in the list of affected URLs opens it too, and says when a URL has only a later request.
- Probe's path traversal check also finds a server that opens the path directly, by folding through the value's own directory, and AGGRESSIVE asks for `/etc/passwd` (#2315).
- Param Miner warns that mining a `POST`, `PUT`, `PATCH` or `DELETE` writes to the target. After the run it reads the URL back, reports a field that was stored without being echoed with `stored` evidence, and names the fields to restore (#2315).
- Authorize compares with the request as captured unless you mark a baseline. The first saved session slot used to become the baseline by itself, which could show a real access-control hole as `enforced`. If you captured as `admin` and saved an `admin` slot, mark that slot as the baseline (#2315).
- `--save-as-repeater` and MCP `save_as_repeater` under a session slot save the request that slot sent. They used to save the original identity's headers beside the slot's response (#2315).
- MCP `send_request{flow_id}` can change the captured request for one send: `method`, `path`, `headers`, `remove_headers` and `body`, with everything else sent as captured. `body: ""` sends no body. It used to refuse them (#2318, #2379).
- Comparing one-line JSON bodies puts each member on its own line first, so one changed field is one changed line. This covers the Comparer, the Repeater diff, `gori run compare`, `gori run repeater … --diff` and MCP `compare_flows`. Duplicate keys, key order and `1` against `1.0` still show, and `--raw-lines` (MCP `raw_lines`) compares the lines as they are (#2318).
- Encode part of a request in place: select text in the Repeater or the Fuzzer template, then `Ctrl-P` → Encode selection… to replace it with its URL, Base64, HTML or URL-decoded form (#2318).
- Insert marker wraps the selection in `§…§` in the Repeater and the Fuzzer. With nothing selected it still drops a single `§` (#2318).
- Searching Help also lists matching actions with their keys and tab, so `sourcemap` or `macro` finds a feature the cheat sheet does not cover (#2318).
- Fuzzer auto-calibration (`--ac`) keeps a row whose HTML, XML or SVG response gives a payload's `<` or `"` back unescaped. It used to drop reflected XSS as the target's noise. The run summary and MCP say how many rows it dropped and kept, and the Fuzzer's closing notice how many it hid (#2318).
- `gori run fuzz`, the Fuzzer's closing notice and MCP `fuzz_status` / `fuzz_results` name the slowest row when it is far slower than the rest of the run, including a send that timed out (#2318).
- Grouping fuzz results by shape keeps identical responses together when a payload such as `admin` is also a word of the page (#2318), or when the page holds a fresh token, nonce or JWT (#2444). Those rows used to head the rarest-first list.
- A query with a lowercase `or`, `and` or `not` that finds nothing says the word was searched as text. `gori run probe show ID` shows one Probe finding, and `gori run probe 4` points there instead of searching for "4" (#2318).
- `X-Amz-Security-Token` is redacted like `Authorization`, and is not sent when a redirect leads to another origin.
- The Sandbox judges a field-list send (`gori run repeater h2`, MCP `h2_fields`) by its `:path`, even when `:method` holds a space.
- An intercept edit that HTTP/2 or HTTP/3 cannot carry, such as a header line with no `:`, is refused and the message stays held. gori used to report it as forwarded and send the original.
- `gori run fuzz --verbatim`, `gori run repeater minimize --verbatim` and MCP `verbatim` on both keep field names in the case you wrote over HTTP/2 and HTTP/3, as the Repeater does. On these sends, the Repeater's included, a header added by a session slot goes out in lowercase.
- Decoder inspects WebAuthn, FIDO2 and passkey credential responses, authenticator data, and DPoP proofs; the JWT flow view also finds DPoP request headers. These views do not verify signatures or request binding (#2292).
- Decoder and flow details read Apple binary/XML property lists, preserving NSKeyedArchiver classes, object tables and UID references as JSON (#2299).
- History identifies A2A JSON-RPC calls and shows their task IDs, parameters and paired replies in an A2A pane. CLI and MCP flow details identify these calls too (#2294).
- History details identify gRPC-Web and Connect calls and show application errors from body trailers, end-stream messages or unary JSON responses. (#2295)
- WebSocket detail views, `gori run show --format json` and MCP `get_flow` decode SignalR MessagePack, MQTT, Phoenix Channels JSON v1/v2 and v2 binary frames, and WAMP v2 JSON/MessagePack while retaining the captured bytes in MESSAGES (#2296, #2300)
- WebSockets opened over HTTP/3 extended CONNECT appear in History with their message transcript when the origin offers the protocol. The proxy relays that offer to clients and keeps other extended CONNECT protocols opaque.
- Filter captured flows by first-byte or total response time with `ttfb:` and `duration:`. Show or hide timing columns, sort History by either metric, or select `ttfb_us` and `duration_us` in MCP `list_history` (#2275)
- Probe now reports second-order reflection. It records the canaries that active checks send, then flags a later captured response that renders one for a request that did not carry it, naming the parameter, the check and the planting flow (#2273)
- Export an issue as a Nuclei template so CI or a team without gori can re-run the check: `gori run issues show <id> --format nuclei`, MCP `get_issue{format:"nuclei"}`, or Export → Nuclei on the Issues tab. Session headers are redacted, and a retest draft's `$ENV` and binding tokens stay as written, unless you pass `--include-sensitive`. A template that can only match the status code says so (#2274)
- `gori run cache-poisoning` and MCP `cache_poisoning_check` test the headers and query params you name for web cache poisoning, and refuse to inject when the cache buster is not part of the cache key. In the TUI, run both cache checks from the palette on a History flow or a Miner finding; a hit is recorded as a Probe finding (#2272, #2281, #2276)
- `gori run cache-deception` and `cache_deception_check` no longer miss a cached response when the captured request carried `Cache-Control: no-cache` or `Pragma` (#2281)
- Activity distinguishes an empty log, filtered results and read failures. Notes and Project show the next step with your current shortcut (#2265)
- Press `Ctrl+S` in Settings to review changes across sections and again to save them together (#2261)
- Settings shows which edits apply globally, which values a project inherits and what happens when you remove an override (#2263)
- Press `Ctrl+S` in `0:Tabs` to pin or unpin a tab without leaving your search (#2260)
- A dot marks new messages in Notifications. Closing the list marks only the messages present when you opened it as read (#2259)
- Activity keeps your place across tabs. Press `v` to read the full event, or `a` in Notifications to open a linked event and `Esc` to return to the original notification (#2259)
- Start typing on the Settings group bar, click **Search** or press `Ctrl+F` to find fields by name, option or description and preview each match without losing edits. Searching the command palette for `Preferences` still opens Settings (#2261, #2264)
- Settings groups tab layout under Appearance and global Env, Prefix and User-Agents under Variables. Key Behavior and Key Bindings separate editor preferences from individual shortcuts.
- Project Overview shows up to three recent events. Click one or use `Recent activity` in the palette to open the exact record in Activity (#2262)
- Activity has its own tab for project events and agent actions. Project shows its overview and description together, with Scope, Hosts, Env and Settings in separate cards.
- `just build` downloads and builds missing HTTP/3 libraries once and reuses them on later builds. That build needs CMake, curl, and tar with xz support (#825)
- `just build light` and `just dev light` omit debug info to save memory. On supported Linux systems, the first light build prepares a compiler that later builds and large test batches reuse (#2378)
- Comparer shows edits near the 1,500-line cutoff more accurately and returns to the same line after unfolding. Large comparisons and horizontal scrolling use less memory (#2242)
- The README and Brand Kit feature Five Peaks in Gold, inspired by the Korean royal screen *Irworobongdo*. Choose it under Display → Picker wallpaper or keep the default starfield (#2237)
- Sequencer clears finished run resources and hidden pane content, resets request counts and detail focus for a new run, and avoids rebuilding report rows twice per frame (#2238)
- Rewriter keeps the selected rule when filtering across scopes, clips rows to the card, and marks disabled bindings even when a previous value remains. Long rows use less memory and hidden previews skip redraws (#2239)
- gRPC responses keep their status and message across split HTTP/2 trailers and compressed gRPC-Web trailers. JSON messages display as JSON, including in gRPC-Web text responses.
- The TUI draws tabs, menus, status bars and wrapped Unicode notes faster and uses less memory when clicking in long notes or moving, selecting and scrolling through long fields. It clears stray characters after wide glyphs overlap, keeps controls and the cursor inside narrow windows and preserves combined characters during colour changes, searches and selection, even next to invalid UTF-8 (#2228, #2233, #2241, #2250, #2254, #2288, #2290, #2291)
- Probe uses parsed request and response media types for HTML, JavaScript, JSON, GraphQL, API-spec, operations-endpoint, and body-leak checks.
- Probe ignores placeholder session IDs, rejects non-JSON hash claims, and accepts vendor JSON and GraphQL response types where their structures match.
- Probe reads credential bodies by parsed request type, reports cacheable vendor JSON, and matches `Pragma: no-cache` / `Cache-Control: no-store` as exact directives.
- Probe narrows cleartext-auth findings to non-loopback traffic with real Basic credentials and rendered password fields.
- Probe treats cookie scopes rejected by browsers as non-exposures and checks JSONP on every successful response status.
- Probe confirms CORS exposure only when a body or an exposed custom response header is readable.
- Probe requires exact operations media types and a non-empty Prometheus version parameter.
- The WebSocket view preserves backslashes in STOMP 1.0 headers and reads Action Cable JSON with surrounding whitespace. It reports truncation only for omitted records, without marking valid STOMP batches as unreadable or changing the primary protocol (#1009)
- The Issues tab keeps drafts recoverable when another window deletes an issue during a save conflict. Large notes preview faster, copying many rows uses less memory, and the edit form keeps its controls visible in narrow windows (#2243)
- SSE views show the latest events beyond 100,000 and mark data cut at 8 MiB. CLI and MCP report the full event count, and CLI text preserves trailing empty data lines (#1631)
- Colormarker keeps the selected rule and custom colour across filtering and reloads. History and rule previews skip work on rows already claimed by an earlier rule. (#2246)
- gori intercepts HTTP/3 on transparent and reverse listeners with `http3` on, bounds frame buffering per stream, and supports HTTP/3 in Repeater, `gori run`, MCP and the `proto:h3` filter. The snap and Windows builds include HTTP/3 using one OpenSSL version per binary. Builds without OpenSSL 3.5 leave it out and say so (#825, #2224)
- Claude Desktop can install gori from a `.mcpb` bundle attached to each release. The bundle includes that platform's binary and starts the MCP server unbound, with the `@recon` tools (#2032)
- On the classic Windows console, Hangul uses a fullwidth face for the session, captured text keeps its own symbols, and the selection bar and follow mark have ASCII fallbacks (#2222)
- Decoder tabs from two windows on the same project no longer overwrite each other when you leave the tab or quit. The other window's tabs appear when you reopen the project.
- Decoder opens large outputs faster with less memory. It keeps input selections when leaving insert mode and moves or deletes combined characters as a unit in the chain field (#2245)
- Text editors use less memory for large documents and dense Unicode search results, wrap, scroll and move between words faster, copy less during typing, paste and IME input, and release cached data when you switch documents or close Find. Undo keeps up to 100 steps per editor within a 16 MiB budget, always retaining the latest step even if it exceeds the budget (#2231, #2229, #2236, #2240, #2252, #2289, #2293)
- Param Miner tries the names a page uses itself before the built-in list: the parameters its error message asks for, its form fields, the queries of its links, and the keys in its scripts and JSON. The fields that captured JSON responses return, such as `role`, are tried as well: from the TUI, or with the `response-names` projection of `--payload-from` in `gori run mine`, `fuzz` and MCP (#2423, #2434).
- Param Miner finds fields inside the ones a request already has, such as `user[role]` beside `user[name]` or `Input.IsAdmin` beside `Input.Email`, and no longer reports `user` itself, or `id` where the request has `Id` and the target ignores case. A captured `GET` that checks a cached copy is mined without `If-None-Match` and the like, which could hide a difference behind a `304` (#2434).
- Param Miner finds hidden fields on endpoints that refuse every name they do not know, such as an API with a strict schema: it reports the names that are not refused. It also spots a name that is missing where the page lists what it ignored. When the refusal does not list the unknown names, each name takes a request of its own (#2413, #2434).
- Param Miner misses far fewer hidden parameters on long pages and pages that vary. It now sees one word or number changed or repeated on a long page or a list in another order (`content` evidence), also beside an advertisement that changes each time, a header or cookie whose value changes, and a value that comes back in another letter case. The built-in list has over 1,000 names, in both spellings (`redirect_url`, `redirectUrl`) and with headers such as `X-Forwarded-Host` (#2407, #2413, #2430).
- Param Miner finds parameters that only react to their own value, such as `debug=1` or `format=json`, by sending the names it did not find again with `1`, with `true`, and with the value the name suggests. This takes about two and a half times the requests and is off for a request that writes; choose with the values row of the TUI popup, `gori run mine --values` or MCP `values` (#2417, #2423).
- Param Miner no longer reports hundreds of names when the session expires, a WAF starts to block or the server begins to answer with errors during a run, or names at random when the target fails now and then. It waits and asks those names again, also when the target stops answering at all, leaves out one that causes it (`logout`), and stops with the reason if the target does not come back (#2407, #2413).
- Param Miner is faster when a page reflects many names, and copies a large request body once per probe (#2362).
- Param Miner waits out a rate-limited answer (429, or 503 with `Retry-After`) instead of reporting it as a parameter, and settles near the rate the target accepts, so a limiter that keeps answering some requests no longer leaves names untested (#2362). A name whose probe failed is reported as not tested, calibration holds to `--rate`/`--throttle`, a header name is tested once whatever its case, and a status the baseline itself returns is not a finding.
- Param Miner isolates a name that makes the request time out or drop and reports it with `error` evidence, and reports a name that only adds or removes a response header with `response_headers` evidence. The TUI popup has a rate limit row, and a page whose size varies by itself no longer yields a false parameter.
- The Compress project popup shows the current size and the estimated size after compression, updated as options change, including free pages and pruned old flows (#2218)
- The project picker shows each project's size in its row, and under the list the flow count, issue count, creation date and tags of the project the cursor is on (#2220)
- Listing projects (`gori run project list`, MCP `list_projects`) no longer marks an idle project as active just now when its database has no WAL file or another listing is reading it (#2220)
- JWT attack payloads follow the token more closely: a padded signature still reports a found secret, the `/dev/null` kid keeps an HS384/HS512 alg, EdDSA tokens get algorithm confusion, and a token with extra segments or a row equal to the input yields no payload. The JWT tab also reads a pasted `Bearer` or cookie value, a padded or line-wrapped token is read whole, including a lowercase alg and text after the signature, the flow JWT pane finds tokens behind a non-Bearer scheme or inside a quoted cookie, and `--encode --key` now needs `--alg`. A new KEY card in the tab checks the signature with a secret or a public key, finds an HMAC secret with a wordlist, and adds the algorithm-confusion payloads.
- Security: a hostile response can no longer freeze gori or fill its memory. Long runs of blank lines and folded headers, HTTP/2 frames with no payload or sent a byte at a time, oversized HTTP/2 and HTTP/3 header blocks, pages of unclosed tags or links, large OAST callbacks, XML with thousands of namespaces, multipart parts that are all headers, broken JWTs, WebSocket messages and SSE records, deep gRPC descriptors, small tokens and messages whose nested JSON indents to hundreds of megabytes, and very long lines in a note each cost seconds of a stopped proxy or gigabytes of memory. A peer that floods tiny frames no longer starves the other connections and the TUI, a `timeout` you set also ends an HTTP/2 or HTTP/3 answer that is still trickling in, and a slow network no longer makes HTTP/3 abort gori (#2343, #2352, #2357).
- Security: an import no longer stops the proxy while its file is read, and you can cancel it then. A collection, OpenAPI spec, WSDL or pasted curl command that expands far past its own size is refused, or cut with a note at 50,000 operations (#2352).
- Security: a request a page wrote keeps its bytes when you open it from Evidence, a Fuzzer or Miner result or the Sitemap, send it from the Repeater to the Fuzzer, Param Miner or Sequencer, or reopen its tab after its flow was deleted. A `$ENV` name in it used to be filled in, and a command chain in it could run, on the next send. The same holds for a captured host, SNI name and the headers Discover takes from a flow, and a redirect or link whose host decodes to such a name is not followed (#2343, #2352).
- Security: when a captured or pasted request brings a `§…¦exec:…§` marker of its own, gori names the command and asks before a send can run it (#2352).
- Security: unpacking a source map sends no session slot headers, `$ENV` or `$BIND` values to a host the page chose, and fetches a map from another origin than the script only when the scope includes it, even with `--allow-unscoped` (#2343, #2352).
- Security: a project archive can no longer hide an enabled `pipe` rule or `exec` Probe rule from the import checks. The import also says how many Rewriter and extract rules stay on, and when the archive turns off redaction by default or brings its own redaction profile. An agent gets the archive's project description as data, not as your guidance, until you write one (#2343, #2352).
- Security: importing a settings profile says what it would send or open: a rule that writes an `$ENV` or `$BIND` value into traffic needs `--allow-commands`, and a new upstream proxy, a listener beyond loopback or certificate checks turned off are named (#2352).
- Security: gori no longer follows links planted next to a `--db` database or `settings.json` in a folder others can write to, and `gori run shell`, `browser` and `android` take no proxy address or CA from a capture another user started (#2352).
- Security: MCP asks for **Run local commands** on every call that saves a request whose chain runs a program, which `send_request{save_as_repeater}`, `create_steps` and a request with `%%%` did not. A rule that answers with a local file or folder asks for it too. Changing an env var that a slot's automatic refresh uses turns that refresh off. `list_rules` masks the credentials a rule holds unless you pass `include_sensitive` (#2343).
- Security: an MCP approval card names every host a call reaches, the flags that widen it and the program it runs. MCP also refuses gori's own files as a wordlist or an import, writes an OpenAPI export only to a visible `.json` or `.yaml` file, and asks for the token again when an OAST provider moves to another host (#2352).
- Security: on Windows, a hook, editor or browser named without a path never runs from the folder you started gori in. Write `.\tool` for a program that is there (#2343).
- Security: with the Sandbox on, HTTP/3 to a host that no scope rule names, because the rule is a path such as `/api/` or a regex, falls back to TCP, where the request is checked before gori contacts the host. A host rule keeps HTTP/3 (#2343).
- Security: `gori run` listings and the TUI log no longer pass control characters from captured traffic to your terminal, the `fetch` export escapes them, and a captured method or header can no longer become an option of the `httpie` command. Redaction covers a credential header captured with a space in its name, and `--ready-file` replaces a symlink instead of writing through it (#2343).
- Security: a copied cURL, HTTPie or wscat command cannot run captured text when you paste it into fish or zsh, and its notes come after the command. Issue and Diff reports show captured titles, URLs and evidence as text instead of live Markdown, and the Nuclei export refuses a request with a line such as `@Host:`, which Nuclei reads as an instruction (#2352).
- Security: **Add host to scope** skips a captured host with a `*` and asks before it adds one label such as `com`, which covers every host under it. On macOS, opening an unknown binary response no longer unpacks it (#2352).
- Security: `install.sh` ignores a `json.py` in the folder you run it from, and the AUR package checks the binary's checksum (#2343).
- gori finds the JWTs in a request or response that also holds a header or query value that is not valid UTF-8 (#2343).
- In the filter bars, `↑` on an empty bar brings back the filter `Esc` cleared (#2351).
- The Repeater's **Past sends…** says what each send changed from the one before it, such as `Cookie, body changed`, and closing marked sub-tabs names them (#2351).
- A running Fuzzer shows the elapsed time and about how long is left. In a new number set, typing replaces the prefilled value instead of adding to it (#2351).
- In a narrow window the Comparer header shows the part of a long path that differs instead of the host both sides share, and a Repeater side names its path (#2351).
- `gori history` points to `gori run history` instead of printing the whole help, and `gori run help fuzz` shows that command's help (#2351).
- MCP takes `issue_id`, `note_id`, `step_id` and `rule_id` where a tool's own argument is `id`, and a parameter search that found nothing explains how to test names that need a specific value (#2351).
- The Rewriter, Colormarker and Activity tabs do much less work: rule previews, `body:` searches and long Activity messages no longer hold up the screen. A `pipe` rule that keeps failing writes one Activity row instead of about one a second (#2366).
- The Linux binaries are built with Crystal 1.22.3. The 1.22.0 they used before could read past the end of a string while replacing text, which could crash gori (#2374).

## v0.11.1

- Probe adds checks for default signing secrets, unsigned ViewState, exposed source maps, GraphQL batching, Next.js middleware bypass, Java deserialization and injection (#2214)
- Open browser checks the live proxy before launch and isolates profiles by proxy and CA. You may need to sign in again (#2215, #2217)
- The README and guides show updated TUI screenshots and shortcuts (#2216)

## v0.11.0

### New features

- Probe adds 10 passive and 10 active checks, including exposed data, vulnerable JavaScript libraries, JWT verification and OAuth redirects (#2154, #2203, #2204)
- Fuzzer can target one parameter with `--param` or MCP `params` and highlights rare responses when no match rule is set (#2157)
- `gori mcp --tools=@notes` supports note search, previews and appending text. MCP and CLI revision checks protect edits against concurrent changes (#2173, #2178, #2179, #2181, #2186)
- The TUI remembers each project's last tab and lets you revisit recent tabs or recover closed notes in the same window. Notes keeps newer edits and links when another window closes a stale copy, and large notes use less memory during editing and listing (#2200, #1415)
- Search Help by key or action with `?` then `/`, drag scrollbars, or press `Shift+B` in History to resume following live traffic (#2170, #2171, #2172)

### Changes

- MCP **Change scope & sandbox** now defaults to `ask`. Agents need approval for scope changes, Sandbox changes, host overrides and out-of-scope sends (#2199)
- Saving a request to Repeater or applying minimization through MCP now requires **Edit project data** (#2199)
- MCP startup guidance omits workspace paths and asks clients to check operator messages only when a project is selected (#2174)
- Discover covers intermediate directories, skips redundant paths and can run without a project via `gori run discover --no-store` (#2157)
- Discover and Fuzzer back off and retry rate-limited requests. Fuzzer stops when a target stops responding (#2157)
- The docs add section search, zoomable screenshots and a visual guide to setup and shortcuts (#2197, #2201)
- The demo project follows one order across History, Notes and Decoder (#2202)

### Fixes

- Sandbox rechecks intercepted requests on release and enforces scope across port restrictions, IPv6 aliases and proxy upgrades (#2199)
- MCP rejects ambiguous startup options that could disable `--read-only` or expose unintended tools, and preserves unrecognized client settings during installation (#2208)
- Probe reports fewer false positives and leaves compressed, chunked or truncated request bodies intact (#2154, #2203, #2204)
- Discover filters out more soft 404s, and Fuzzer calibration ignores echoed payloads while preserving explicit matches (#2157)
- View-only windows show the address of the proxy capturing the project (#2198)
- TUI edits preserve combined Hangul syllables and emoji, and confirmation dialogs stay readable after resizing (#2153, #2206, #2213)
- `gori run` keeps JSON errors readable for malformed arguments and rejects duplicate input options (#2173, #2207)
- Windows fixes cover console rendering, clipboard access, external editors, project paths and dual-stack listeners (#2155)
- Linux builds no longer fail at startup with an undefined symbol (#2207, #2208)

## v0.10.1

### Changes

- The install script requires a verifiable SHA-256 checksum. Set `GORI_INSTALL_ALLOW_UNVERIFIED=1` to proceed if a checksum or verifier is unavailable (#2044)
- `gori run project scope sync` preserves omitted sections. Host apps can use the returned generation and the capture's `applied_generation` to tell when a scope update takes effect (#2044)
- `gori run capture` removes its ready and status files when the stdout reader disconnects (exit 141), its monitored parent exits (`--parent-pid`), or stdin closes (`--exit-on-stdin-close`). The last two exit with status 4, and shutdown also completes with backed-up stdout (#2045)
- **Go to flow…** in the command palette opens a captured flow by ID and lets you retry if the ID is invalid or missing (#2065)
- Project Activity names the objects agents acted on, opens associated flows, searches by client name, and masks configured secrets in previews (#2139, #2140)

### Fixes

- Sandbox applies case and port rules consistently and gives excludes precedence over bypass entries. A refusal caused by the `Host` header names that header, and the History scope lens recognizes equivalent IPv4 spellings (#2044)
- Stopping capture discards buffered HTTP/1.1 requests, clears holds across HTTP/1.1, HTTP/2 and WebSocket, and closes their connections. Stopping or rebinding listeners also drops queued clients (#2081, #2085, #2093, #2094, #2095, #2122, #2123)
- History retains partial bodies and interim responses when HTTP/1.1 exchanges are interrupted or HTTP/2 streams are cancelled. It also marks HTTP/2 streams excluded by GOAWAY and identifies which side of a WebSocket write failed (#2086, #2090, #2092, #2095, #2121, #2128, #2135)
- The HTTP/1.1 proxy reconnects when a reused upstream connection has already closed. Upstream CONNECT waits for the final reply and has a timeout for the TLS handshake (#2082, #2083)
- SOCKS5 distinguishes incomplete greetings from silent connections and reads the full destination before refusing unsupported commands. Blind TCP tunnels keep relaying replies after a peer shuts down writes (#2084, #2092)
- HTTP/2 History records the transport scheme for cleartext CONNECT and stores refused WebSocket responses once. Live WebSocket injection works through CONNECT with a client tag (#2081, #2082)
- History uses less memory for HTTP/2 frame logs and refreshes live WebSocket captures without rereading recent messages. SSE previews show the last stored bytes at the capture limit, and redaction preserves event times when the response body is unchanged (#492, #663, #1588, #1631, #2098, #2110, #2114, #2116, #2119, #2148)
- Fuzz saves, restores and cleans up large result sets in indexed batches. Closing a project during a save releases the temporary files after the last reader finishes (#897, #1573, #2101, #2103, #2109, #2144)
- The CLI preserves literal option values that resemble flags, rejects ambiguous project selectors and invalid TUI or MCP startup arguments, and expands quoted `~/` paths for their file options (#2048, #2049, #2050, #2062, #2064, #2070, #2076, #2079)
- `gori run` returns structured argument and Notes errors when JSON output is selected. Import validates its source before writing, accepts a UTF-8 BOM in curl input, and warns when retrying a partial import could duplicate flows (#2052, #2063, #2064, #2066, #2068)
- Project archive export preserves the requested filename and rejects duplicate output options. Import can finish after the validated source archive is moved (#2067)
- Small terminals keep picker options readable where space allows and pause TUI commands below 40×8. Hidden dialogs ignore clicks and shortcuts, and resizes and key presses cancel pending pointer gestures (#2046, #2047, #2051, #2055, #2056, #2057, #2058, #2061, #2087, #2100, #2104, #2126, #2149)
- TUI confirmation buttons accept only left mouse clicks. Setup preserves existing settings when skipped, can retry saving, and brackets IPv6 addresses that include a port (#2053, #2054, #2059, #2074, #2078, #2088)
- The project picker returns to the list after import and preserves archive path drafts when resized. Project keeps inline drafts and restores the full Activity feed when the active filter is closed (#2111, #2112, #2126, #2130, #2141)
- History, Issues and Probe keep the current detail selected when its row is clicked again or a neighbor disappears. Find and replace explains blocked edits, and Ctrl+Z works in READ mode in Notes, Decoder, JWT and Cookie (#2060, #2099, #2102)
- MCP honors `--use-active-project` over inherited selectors, retains workspace metadata when selecting by database path or the active TUI, and recommends only tools the server advertises (#2072, #2073)
- MCP recovers request IDs for parse errors where possible, rejects invalid parameter objects, and exits if writing to the client fails (#2069, #2071, #2075)
- MCP distinguishes a detached TUI's last recorded selection from a live one and reports unknown presence when it cannot access presence markers. Query diagnostics explain split field terms and identify when separate dropped terms widen the query (#2107, #2108, #2131, #2132, #2133, #2134)
- MCP flags redacted headers and trailers and preserves the original response body in `get_flow` when redacting an original request trailer. MCP body reads and Repeater previews distinguish partial decodes from complete bodies (#2106, #2120, #2124, #2125, #2147)
- The MCP handshake puts the `operator_messages` instruction near the beginning. Operator message delivery and usage are recorded after replies are flushed, and the usage report combines counts for profiles with the same label (#2080, #2089, #2105, #2129, #2150, #2151)

## v0.10.0

### New features

- Repeater: Follow redirect sends a 3xx's next hop one press at a time, with `gori run send -L` / `--max-redirs` and MCP `send_request{follow_redirects}`; no cookies, credentials or scope waiver cross to another origin (#2038, #2040)
- Repeater: Change request method and Convert body to JSON, form-urlencoded, multipart or XML as one undoable edit, also as `gori run send --change-method` / `--body-as` and MCP `send_request{change_method, body_as}` (#2041)
- GraphQL: import an introspection schema as one unsent request template per query and mutation, from the TUI, CLI and MCP (#1948, #2031)
- JWT: find HS256/384/512 signing secrets offline with `gori run jwt --crack` or MCP `jwt_crack` (#1946)
- Source maps: unpack the `.map` a JS response points at and list the endpoints hidden in its original sources (History action, `gori run sitemap js --unpack`, MCP `unpack_sourcemap`) (#1932)
- LLM targets: QL `llm:` finds LLM API calls, the Fuzzer matches a streamed reply as reassembled text, **Copy as… › LLM transcript** writes a call as Markdown, and the **Test an AI target** playbook covers LLM and MCP targets (#1912)
- Probe: request smuggling adds CL.0, H2.CL, H2.TE and the 0.CL `Expect: 100-continue` desync, still off by default (#1931, #1945)
- Probe: passive checks for OAuth password grants and token responses without `no-store`, credentials in a cross-origin Referer, cleartext SAML assertions, cross-site WebSockets carrying cookies, CSP3 script directives, and an MCP tool description that hides from the user (#1912, #1936, #1937, #1939)
- Fuzzer: a null-payload run repeats the request as it stands (`--null=20`), and an agent or script prepares a tab (`create_fuzzer`, `gori run fuzz create`) for the operator to review and run (#1910, #1912)
- Param Miner: every probe carries a cache-busting parameter, so a shared cache is neither read nor poisoned; `--no-cachebuster` opts out (#1930)
- WebSocket: scripted Repeater and Fuzzer sends can opt into permessage-deflate (#1897)
- Intercept: a held request opens in the Repeater without being forwarded, and a response edited at Intercept is marked EDIT in History with the origin's response kept (#2026)
- Proxy: `network.strip_extended_connect` keeps a browser's WebSockets off HTTP/2 and `network.strip_available_dictionary` keeps bodies in a coding gori decodes, so intercept and Match & Replace apply (#1896, #1898, #1903, #1904)
- Session bindings: an extract rule with a `header:` or `body:` condition also fires on Repeater sends, slot refresh steps and macro steps (#1912)
- History: DNS-over-HTTPS bodies render as JSON, and `gori run history --since` / `--before-id` page by flow id (#1899, #1944)
- TUI: a `/` filter on Target → Params, OAST callback times in local time, and `^P` finds actions by Burp Suite and Caido words such as `send to intruder` (#1938, #1944)
- MCP: `gori mcp --workspace DIR` serves the project bound to any directory, creating it on first use (#2039)
- Proxy: a client names itself with its proxy login (`HTTPS_PROXY=http://agent-1:x@127.0.0.1:8070`), and every flow it sends, through its tunnel too, carries that tag in `client:` and a new `client_tag` field in `gori run history`, capture jsonl and MCP (`_goriClientTag` in HAR); the login is never forwarded or stored (#2043)
- `gori run` for host apps: `capture --ready-file` writes the listener's address once it is up (with `-p 0` for a free port), `shell --print --format json` and `--client` hand a program the environment for its children, and `project scope sync` replaces the scope from a JSON document in one transaction (#2043)
- Bypass hosts: a project's `bypass_hosts` (exact hosts and `*.domain`, on port 443 unless an entry names one, set with `scope sync`) are relayed as blind tunnels ahead of the Sandbox and nothing about them is recorded, so an AI agent's own model API keeps working through a sandboxed capture; plain HTTP to them is still captured, and a project import drops the list (#2043)
- MCP: Preferences › AI has a checkbox per workbench tab, and an opt-in usage log that `gori mcp --usage` summarizes without recording argument values (#2014, #2015, #2030, #2031)
- MCP: `race_requests`, `timing_requests` and `minimize_repeater` run as background jobs, `list_issues` exports Markdown and SARIF reports, and `get_flow` exports curl, Python, fetch, Go, httpie and CSRF PoCs (#1944, #1947)
- MCP: a `--tools=@analysis` profile, `list_history{fields}`, engagement guidance on project binding, flow and issue counts in `list_projects`, and `sample_flow_id` in `list_sitemap` (#1911, #1916, #2021, #2022)

### Changes

- **Upgrade:** opening a project with 0.10.0 migrates its database to schema V55, after which an older gori refuses it, so every gori that opens the project (an old `gori mcp` in an agent's config, a second install) must be upgraded too (#2043)
- Sandbox: rules are judged more strictly, so some requests that passed before are refused: an origin include (`https://h/p`, `^https://h/`) admits its own host and port only, a request is also judged by its `Host` header and by the path an origin resolves (`..`, `%2e`, `%2F`, `;`, `\`, `#`), a host only a path rule admits stays on HTTP/1.1 with no blind tunnel or h2c relay, and a TLS-passthrough host needs a host rule; an include that names a port now admits that port (#2043)
- Proxy: a Basic `Proxy-Authorization` sent to gori as a forward proxy is removed before forwarding, so a client that logged in to an upstream proxy through gori now gets a 407 and the upstream's credentials belong in `network.upstream_proxy`; other schemes pass as before (#2043)
- Hosts: host patterns everywhere (scope, TLS passthrough, upstream rules) compare an IDN name in punycode and an IPv4 address in any spelling (`[::ffff:10.0.0.5]`, `167772165`) as its dotted quad (#2043)
- MCP: `gori mcp --install-*` writes `--tools=@recon` unless `--tools` is given (`--tools='*'` installs every tool), and `--install-agy` writes Antigravity's global config (#1943, #1944, #2017)
- MCP: `jwt_encode` takes an asymmetric private key only as inline PEM, storing a request whose chain runs a local command asks the `exec` permission, and `list_history{count_only}` refuses a query with a dropped term unless `strict:false` (#2018, #2019)
- History: "size" means request + response bytes in the TUI, CLI, MCP and `size:`; `respsize:` still filters on the response alone (#1943)
- Proxy: a response a browser frames shorter than gori did is framed the browser's way and the connection closes behind it, and a `101` nobody asked for gets a 502 (#2018)
- Scope: the Sandbox, scope gate and intercept judge a request by the origin gori actually dials, so a spoofed target or `:scheme` cannot pass an include or dodge an exclude (#2018)
- Sandbox: a blocked HTTP/1.1 request gets a one-line body naming the URL and the reason, and `gori run capture` shuts down cleanly on SIGHUP too (exit 129), removing its status files (#2043)
- `gori run`: an invalid `~` regex or a mistyped `probe`, `history` or `sitemap` verb is an error, `--strict` refuses a term QL would drop, every delete accepts `--yes`, and a refusal under `--json` prints the error object (#1942, #1944)
- `gori run notes`: `--id N` and `--position N` name a note either way, and under `--json` an ambiguous `<n>` is refused (#1944)
- Evidence: freezing an exchange an issue already holds with the same bytes writes no second copy (#1942, #1944)
- Performance: a `body:` search returns its first page in milliseconds, capture keeps up under bursts, retention trims without freezing the TUI, a recorded fuzz run uses about a third of the CPU, and `gori run` / `gori mcp` start with about 30% less work (#1942)

### Fixes

- Sandbox: an include that names a port admits that port only, a host only a path rule might admit is not contacted until a request passes it, an origin include no longer admits another host whose query carries its text on plain HTTP, and excludes hold against `..`, `%2e`, `%2F`, `%5C`, double encoding, `//`, `;`, `#`, userinfo, default-port, case, trailing-dot, IDN and IPv4 spellings (#2043)
- Engine audit: oversized HTTP/2 header blocks, WebSocket hold floods, slow-drip response heads, wrong headers on reused HTTP/2 sends, and project env values that could add `§…§` positions or chain steps (#2018)
- Crash and freeze sweep: very long grapheme clusters, non-UTF-8 editor buffers, damaged project archives, slow TLS handshakes, large HTTP/2 reset codes and numbers past Int64 no longer freeze or crash gori (#2029)
- Proxy: streamed responses (`multipart/x-mixed-replace`, NDJSON, Connect, gRPC-Web) are no longer stalled by a body rule or the response intercept, and HTTP/2 bodies keep their Match & Replace rule (#1899, #1901, #1902, #1905–#1907)
- TUI: editing cards, forms and Preferences ask before discarding unsaved edits, batch actions ask before acting on marks hidden by a filter, and quitting asks before forwarding held Intercept traffic (#1925, #1929, #1938, #1941, #2026–#2028)
- TUI: a paste can no longer trigger destructive keys, a tab's own key no longer falls through to stop capture or hold all traffic, and a verb run under follow acts on the row it was opened over (#2026, #2027)
- TUI: IME composition, combined characters, wide-character selection and the terminal cursor behave in fields, dialogs and filters (#1955, #1962, #1969, #1981, #1985, #2028, #2035–#2037)
- TUI: 80-column and short terminals keep run keys, status chips, Space menu rows and the palette selection on screen (#1926, #1928, #2026, #2027)
- Fuzzer: changing Mode or settings mid-run no longer changes that run, a run where every request failed ends as `all N failed`, and a saved tab this gori cannot read refuses to run instead of running a different sweep (#1942, #2018, #2026)
- Repeater: a stopped or cut-short send names its cause, and a send still waiting says so (#1942, #1943)
- Regex searches and rules no longer drop real matches on a busy machine (#1944)
- QL: `ql_explain` and empty states report dropped terms and stray field values accurately (#2020, #2024)
- Projects and settings: concurrent sessions, imports, exports and deletes keep each other's data, exports cannot overwrite the open database, and settings saves survive damaged files (#1949–#2011)
- Issues and evidence: reports mask credentials in malformed evidence, flag truncated bodies, identify frozen copies, and keep complete UTF-8 characters at the size limit (#1038, #1956, #1966, #1972, #1974, #1984, #1987, #1989, #1996, #1999)
- Decoded views: CBOR and MessagePack edge cases and GraphQL upload previews (#1954, #1958, #1959, #1968)

## v0.9.4

- TUI: quieter screens: cards drop their outer frame, a filter not being typed in takes no row, a flow's status and sizes sit on the detail's border, and Miss Ring stays out of the content; an 80×24 Repeater shows 11 rows instead of 7 (#1851, #1863, #1864)
- TUI: clearer first steps: empty cards and `Space` menus offer only what can run next, hints and footers name keys that work and keep the important ones on a narrow terminal, and the first-run wizard is shorter (#1843–#1860, #1871, #1873, #1874, #1877, #1878)
- TUI: closing a workbench session, quitting after a failed save, discarding a hotkey rebind or turning Intercept off over an edit asks first; confirmations scroll long warnings, hidden dialogs cannot commit on a tiny terminal, and quitting stops Android setup before its next ADB command (#1873, #1874, #1882–#1887, #1889, #1890)
- TUI: text fields take Ctrl-A/E/U/W, move and delete whole emoji and combining characters, and IME previews render once beside the caret (#1888, #1891, #1892, #1893)
- TUI: `^P` finds tabs by other tools' names (intruder, scanner, collaborator) and everyday words, `?` opens the shortcuts as a popup on the current tab, and `/` on the tab bar opens that tab's filter (#1852, #1876, #1878, #1880)
- CLI: under `--json`, a failed call (not found, busy, no project, duplicate) prints the MCP error object on stdout, deletes answer `{"ok":true,"deleted":true,…}`, and an MCP tool name is answered with its `gori run` command (#1876, #1878, #1879, #1881)
- CLI: `gori ca info`, `gori ca --der`, `gori update --check` (exits 10 when an update is available), and JSON output for `probe promote` and `sitemap tag --list` (#1783, #1784, #1866, #1867)
- MCP: paged lists return `next_offset`, tool annotations mark read-only, additive and idempotent tools, and a refused `fuzz_start`, `mine_start` or `sequence_start` shows the right argument shape (#1876, #1878, #1879)
- Workbench: the Sequencer rates fewer than 20 tokens INCONCLUSIVE, JWT and Cookie decode a value pasted straight from a header, Authorize counts only requests on the wire, and `fuzz --fail-if-no-matches` exits 1 when every send errored (#1875)
- Probe: faster passive checks, XHTML read as a document, and wildcard CORS lowered to informational (#1895)
- Proxy: the CA page at `http://gori.proxy/` shows the SHA-256 fingerprint and trust steps for Linux, iOS and Android (#1862)
- Settings: names match across Project settings, Preferences and the palette, the live listen port shows when `-p` or `--listen` moved it, and dim columns stay readable on the selection band in every theme (#1861, #1872, #1877)
- Docs: a tighter README (#1894)

## v0.9.3

- History: a wide flow detail shows the request beside the response (`⇧Z` → Request beside response turns it off), and `esc` from a detail's text steps back to its pane strip before it closes the detail (#1835)
- TUI: Notes, Issue notes and the Project and Probe descriptions wrap between words instead of mid-word (#1833)
- TUI: a selected Fuzzer hit keeps its ✓, a restored fuzz run no longer toasts over another tab, filter bars name their fields only once `/` opens them, and the `^P` query line, the tab-bar footer and Intercept's empty card are clearer (#1833, #1836)
- TUI: the header keeps the project name on a narrow terminal, and sub-tab names use the strip's width instead of stopping at about 16 columns (#1834)

## v0.9.2

- TUI: leaner screens: pane borders show only what is on, footers name the focused pane's keys, Probe groups a check seen on several hosts, Sitemap folds one-child folder chains, and Settings, Fuzzer Advanced and Repeater menus are regrouped (#1820, #1821)
- Repeater: `Space` → **Past sends…** restores what a tab sent, and a running TUI picks up sub-tab names and tags set elsewhere (#1807, #1808)
- MCP: list replies held to about 40 KB, `list_history{sort}` and `gori run history --sort`, and QL hints that `host:`/`path:`/`url:`/`header:` match a substring (#1823, #1824, #1828, #1829)
- Redaction: a redacted `Set-Cookie` keeps its name and attributes, and `gori run repeater show` withholds credential headers unless `--include-sensitive` is passed (#1809, #1827)
- Export: each HAR entry names its flow in `_goriFlowId` (#1825)
- Decoder: SHA3-256/512 and `html-encode-all`; Probe fingerprints WordPress (#1780, #1781, #1782)
- History: Pretty bodies fold an HTTP/2 request's split `cookie` fields into one line (#1817)
- Proxy: TLS stays in userspace when the system OpenSSL turns on kernel TLS (#1812)
- Long sessions no longer hold memory for finished work (#1819)

## v0.9.1

- MCP: leaner probe findings and list rows, a passive scan in about a third of the memory that stays cancellable, and `--install-codex`/`--install-grok` raise the tool timeout to 10 minutes (#1790, #1791, #1795)
- MCP: a client that dies mid-call stops its jobs cleanly, a cancelled `send_request` is finalized, and fixes to job lifecycle, paging, reply budgets and rule warnings (#1796, #1802)
- Issues: `gori run issues` and MCP `list_issues` filter with the Issues tab's query, and the CLI adds `issues show`, `--count` and several ids on `update`/`delete` (#1776, #1778, #1799)
- Rewriter: a regex that does not compile names the reason on the CLI and MCP (#1785, #1793)
- Repeater: a target that names an env var (`http://$ENV.BASE`) is saved as written and resolves on each send (#1774, #1775)
- Probe: the secrets rule detects Hugging Face and DigitalOcean tokens (#1779, #1794)
- TUI: fixes from a defect audit: paste guards, Intercept Tab edits, stale picks and a background Cookie crack (#1797, #1801)
- CLI: `gori run show --format csrf-poc` is accepted as an alias for `csrf` (#1777)
- Docs: a redrawn landing page (#1773, #1800)

## v0.9.0

### New features

- WebSocket: live Repeater sessions, `gori run repeater ws` and MCP `ws_session_*`, and frame injection into a socket the proxy is relaying (#1630, #1660)
- SSE: streams are captured and shown live while still open, and every send stops after a bounded number of events or seconds (#1631)
- gRPC: Connect protocol, compressed messages, and editing a whole message as JSON (#1629, #1632)
- Rewriter: `json_set`/`json_remove` ops, a record of which rules rewrote a flow with its original bytes, and body rules that keep HTTP/2 (#1589, #1599, #1628, #1635, #1637)
- Projects: a request budget shared by every run, surface and process, tags, and `project prune`, `rename` and `describe` (#1601, #1703, #1756, #1757)
- MCP: an **ask** permission approved from the TUI, docs playbooks as prompts, `wait_ms` long-polling, `graphql_schema`, body search with `find`, and `count_only` (#1585, #1596, #1648, #1740, #1742, #1743)
- MCP: captured traffic is marked by `origin` as untrusted data, and a passive rule flags text aimed at an LLM (#1586)
- History: decoded JSON-RPC/MCP and OpenAI/Anthropic LLM calls, and QL `ws:`, `rpc:`, `via:` and `port:` (#1587, #1588, #1590, #1767)
- Sitemap: per-endpoint test coverage (`touched_by`, `--untested`) (#1741)
- Fuzzer: named extractors and `--verbatim` (#1592, #1764)
- `$GEN.TOTP` one-time codes, and GraphQL batching and alias multiplication in the Repeater (#1591, #1595)
- Probe: weak OAuth/OIDC and client-side path traversal rules (#1597, #1598)
- CLI: `gori run android setup`, `browser` (with an opt-in DevTools port), and `repeater show`/`update` (#1594, #1600, #1665, #1681)
- Proxy: `GORI_SSLKEYLOGFILE` writes TLS secrets for Wireshark (#1593)

### Changes

- MCP: list replies are held to about 64 KB, and the tool catalogue is ~25% smaller (#1649, #1729, #1730)
- An unset `$ENV.KEY` in a request you wrote is refused before it dials (#1666, #1689)
- `gori run fuzz save --json` prints one `{"results":[…],"run_id":…}` object instead of a bare array (#1682)

### Fixes

- HTTP request path audit: abnormal requests you wrote keep their bytes across Repeater, Fuzzer, HTTP/2 sends, Intercept edits and Copy as cURL (#1762, #1763, #1764)
- Fixes from feature audits, crash sweeps, and dogfooding the TUI, `gori run` and `gori mcp` (#1621, #1623, #1624, #1626, #1656, #1753, #1754, #1755, #1758, #1766, #1767, #1768, #1769, #1770, #1771)

## v0.8.1

- MCP: `--pin-project`, `switch_project` with `unbind:true`, a joined `url` on flow and sitemap rows, and a **Run local commands** permission (#1508, #1556, #1558, #1560, #1584)
- MCP: `decode` with a bare name such as `base64` now decodes; spell `base64-encode` to encode (#1554)
- Security: runaway regexes time out, `.gori` imports refuse triggers and views, and redaction covers more exports (#1584)
- Fixes from a feature audit, bug and crash sweeps, and dogfooding `gori run` and `gori mcp` (#1549, #1552, #1573, #1578, #1579, #1580)
- Docs: accuracy passes, an access-control playbook, and Windows Terminal guidance (#1564, #1574, #1575, #1583)

## v0.8.0

### New features

- Windows: native x86_64 builds, a self-contained `.exe` that `gori update` replaces in place, and Chocolatey packages (#1510)
- Repeater: race several distinct requests in one release, and differential timing analysis of an A/B pair (#1236, #1246)
- Fuzzer/Miner: request-time macros, payloads from captured project data, named wordlists, results grouped by response shape, and runs that stop on a condition (#1240, #1350, #1351, #1352, #1353)
- Sitemap: one root per origin, a parameter inventory, JavaScript endpoint discovery, and OpenAPI 3.0.3 export (#1231, #1241, #1243, #1371)
- Rewriter: short-circuit rules serve local files, a captured response or a fault (#1237)
- Projects: `.gori` snapshot export/import, and cross-project flow search with `Ctrl-F` in the picker (#1229, #1230)
- Import: paste a curl command into Repeater or History (#1244)
- Session slots log back in by replaying Repeater sessions (#1233)
- Probe: blind SQL injection, out-of-band RFI and bare-LF response rules, and promoted findings become report-ready issues (#1110, #1111, #1377, #1414)
- Cache testing: a `cache:` QL field, a cache-deception check and `cache-delimiters` payloads (#1247)
- Capture: interim `1xx` responses are recorded, `static:` hides static assets, and an Intercept edit keeps the original request (#1239, #1378, #1413)
- MCP: `ask_operator`, per-group permissions, and `--tools=@recon`/`@minimal` (#1137, #1324, #1327)
- CLI: `gori run send`, `shell`, `notify` and `project network` (#1115, #1116, #1238, #1323)
- `$GEN.USER_AGENT`, and Unicode normalization, RFC 2047 and Best-Fit in the Decoder (#1112, #1245)
- TUI: a two-level space menu (`>` Send flow to…, `Z` Display…, `P` Protocol…, `T` Sub-tabs…), tab actions in the `Ctrl-P` palette, READ-mode delete/paste and `hjkl`, a keyset playground, and new themes (#1274, #1282, #1295, #1325, #1478)

### Changes

- Intercept holds requests only by default (#1505)
- First run: projects open on History, a four-step wizard, an untrusted-CA notice and guided empty states (#1512, #1513, #1514, #1515, #1516, #1524)
- CLI: `--format json` is one JSON document everywhere (`--format jsonl` for lines), `send -d` is the body and `-b` a cookie, and `GORI_PROJECT` pins the project (#1383, #1386, #1387)
- Flow, issue, rule and session ids are never reused (#1343, #1344)
- Performance: indexed History/Sitemap filters, cheaper HTTPS interception and lower memory use (#1337, #1340)
- MCP: smaller default answers, and sensitive values withheld consistently across tools (#1394, #1460)
- Settings from before v0.3 are no longer migrated; upgrade through v0.7 first (#1490)

### Fixes

- Hardened against hostile imports, deep JSON, oversized numbers and malformed proxy traffic (#1200, #1414, #1497)
- Fixes from audits of the CLI, MCP, settings, TUI, import and workbench tools (#1458, #1459, #1460, #1491, #1493, #1495, #1496, #1534)

## v0.7.1

- Network: outbound requests honor `HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY` and `NO_PROXY` (CIDR included) when no gori upstream is set, loopback stays direct, an empty proxy host fails closed, and the banner, `settings:network` and the statusline name the variable that is routing (#1114)
- CLI: a write that did not land is reported, not assumed — `repeater send --format json` carries `response_saved`/`history_saved` with the reason, a refused `discover` batch exits 1, MCP reports it as `unsaved_flows`, and a short-lived write keeps its bounded SQLite wait and names the gori holding the project (#1118)
- TUI: a double-width glyph (`✅ ⭐ ⚡` and the rest of `EastAsianWidth=W`) no longer shifts every row below it out of place for the rest of the session (#1125)
- TUI: a click places the caret without entering INSERT, a double-click takes the word in READ, and a paste aimed at a READ pane inserts instead of being refused (#1124)
- TUI: a READ selection no longer outlives its document — a sub-tab switch, a peer's rewrite, `^E` or a project switch drops the band (#1123)
- Issues: an open writeup keeps its scroll position and caret, and saving no longer reports a peer conflict against your own write (#1122, #1123)
- CLI: `gori run notes delete <n>` and `gori run issues delete <id>` require `--yes`, and the note refusal quotes the note's first line (#1120, #1317)
- Docs: an Apple `container` section in the install guide (macOS 26+), mirroring the docker recipes (#1121)

## v0.7.0

### New features

- MCP: **Messages to the agent** — send a one-line message with any marked flows into an attached agent's own session (the Claude Code inbox socket, a live Codex thread, the `claude/channel` preview, or the next tool result), answered with `reply_to_operator` (#1090)
- MCP: `get_current_context` reports what the operator marked in the TUI — the rows, the sub-tab chips and the filter they were marked under — and `list_history{ids}` fetches the whole set in one call (#1091)
- MCP: the stateless **`2026-07-28`** revision — `server/discover`, per-request version negotiation, `resultType`, `tools/list` cache hints, `subscriptions/listen`, and `annotations.readOnlyHint` on every tool (#1100, #1101, #1105)
- MCP: cancelling a request stops the work — `probe_scan`, `minimize_repeater` and `run_retest` stop sending at the next flow, candidate or step (#1103)
- Session: `gori run session from-request` and `create_session_slot{from_request_flow_id}` build a slot from selected captured headers, redacted, and a value copied off the wire stays byte-literal at send time (#1086)
- Probe: new passive rules — exposed API documentation and schemas, a session identifier in the URL, a permissive Flash/Silverlight policy — and new active rules: 429 and HTTP-method access-control bypass, TRACE/XST, and CRLF injection through form and JSON bodies (#1109)
- Probe: a WebSocket carried by an HTTP/2 extended CONNECT (RFC 8441) is scanned like any other socket (#1083)
- CLI/MCP: `project list --query` and `list_projects{query, limit, offset}` narrow over display name, directory slug, short id and bound workspace path (#1085)
- TUI: Miss Ring ships on by default, and turning her off is written to `settings.json` (#1096)

### Changes

- TUI: a misspelled filter field is named ("unknown field `hostt:` — did you mean `host:`?") instead of reading as an empty list, and a pasted URL is no longer painted as a typo (#1106)
- Project: the picker finds a project by slug, short id or workspace path, tells two same-named projects apart, and says why a create or rename was refused; `description` is readable from JSON output and `project_info` (#1108)
- Project: the ACTIVITY feed reaches every row it holds, its retention cap runs on event inserts too, and a write that changed nothing is no longer recorded as a change (#1084)
- Probe: four rules stop guessing — PHP `Warning`/`Notice` output, CORS reflection on any `Vary: Origin` endpoint, a two-segment NGINX alias, and DOM clobbering on the `window.X = window.X || {}` preamble (#1098)
- WebSocket: a stored or replayed h1 handshake reads the exact `websocket` member across repeated `Upgrade` fields, and `gori run capture` prints an RFC 8441 socket once instead of counting every frame toward `--max` (#1113)
- MCP: `--read-only --tools=SPEC` starts, three argument refusals name what the caller sent, and every start reports the tool count it will advertise instead of promising tools it does not have (#1102, #1105)
- CLI: `grpc reflect --timeout` and the Fuzzer/Discover/Miner/Sequencer `--rate` reject non-finite values as usage errors, named by the command that took them (#1104)
- TUI: the setup wizard explains local and device access, the guided tour ends with a first-session checklist, and an Issues RELATED reload keeps the same row selected (#1038, #1081)
- Discover: a `-H` header name that is not an RFC 7230 token is refused instead of written onto the wire (#1086)

## v0.6.1

- Repeater: a `$BIND.`/`$GEN.` token typed into a tab opened from History resolves at send time again — only the names the capture itself arrived with stay literal, instead of the whole tab being switched off (#1080)
- Repeater: a stored request whose head never terminates (`\r\n\r`, what shell `$(…)` leaves behind) is now said — `head_unterminated` on `repeater create`/`send`/`list`, the TUI send toast and four MCP tools. The bytes still go out verbatim; h2 and WS are exempt (#1075)
- Robustness: seven ways ordinary data ended the process — a non-UTF-8 HAR byte, a bad port or self-referential anchor in an OpenAPI spec, a drifted `match_rules` enum, a huge `"time"`, a far-future timestamp under a non-UTC `TZ` — now report what they met instead of raising (#1079)
- MCP: `create_issue` takes `notes`, so a finding is filed with its body in one call (#1076)

## v0.6.0

### New features

- Evidence: freeze an exchange as an immutable copy, so what proved a finding survives the next send and History's retention sweep — an **Evidence** tab with compare, redacted copy and export, `Space` → **Link…** freezing as it links, plus `gori run evidence` and six MCP tools (#1038, #1039)
- Retest: an Issue carries the ordered Repeater sends that reproduce it — a role per step (`setup`/`baseline`/`variant`/`control`/`cleanup`) and one assertion (`status:`, `json:`, `body:same`) — runnable from the card, from `gori run retest run` (exit 0 only on `pass`) and from ten MCP tools (#1036)
- Redaction: `--redact` replaces the values a *redaction profile* names with a keyed `[REDACTED:…]` placeholder — profiles per project and global, every `--format` covered, the stored bytes untouched — with the TUI copy menu and MCP `get_flow` following (#1035)
- Env: tokens gain namespaces — `$ENV.KEY`, `$BIND.NAME`, and `$GEN.NAME` for a fresh send-time UUID, random value or timestamp — so a GraphQL `$id` in a body needs no escape; existing projects are re-spelled on first open, with a backup beside the database (#1069)
- TUI: the tab bar is nine numbered slots — `1`-`9` jump from anywhere, `0` opens a type-to-filter **Go to tab…**, `⇧1`-`⇧9` are the same two gestures on the sub-tab strip, and `settings:tabs` is one ordered list where the position carries the visibility
- TUI: an **Editor keyset** (`helix-ish`/`vim-ish`) respells every text pane's READ grammar at once, on top of an editor scope that makes every pane key an ordinary rebindable verb
- JWT: RS/PS/ES 256-512 and EdDSA signing and verification with a PEM key you supply, `--verify` answering under the alg the token declares, the algorithm-confusion attack family, and a JWE shown by its header (#1010, #1015)
- Decoder: Java serialization, ASP.NET ViewState, PHP `serialize()` and Python pickle read as labelled JSON trees, in the tab and the detail pane; a pickle is disassembled, never executed (#1011)
- WebSocket: Socket.IO/Engine.IO, SignalR, STOMP, SockJS and Action Cable get a detail pane named after the framing and a `ws_proto` key in `show --format json` and `get_flow`, with raw frames still the truth (#1009)
- Discover: a brute-force hit's body is read for endpoints, header-declared links are followed (`Link`, `Content-Location`, `Refresh`, `Set-Cookie Path=`), the API-description documents join the well-known set, a `405` is proof a path exists, and linked assets are no longer downloaded (`--assets` restores)
- OAST: `oast listen --save` and `oast_start{persist:true}` keep a headless registration as a project session, so the blind SSRF/XXE/command-injection rules have something to plant against; plus `oast presets --check` and registration failures named by stage (#1020)
- TUI: the statusline sees what gori is about to do — `scope`, `intercept`, `probe`, `issues` and `jobs` in the stdin context, each read from the source its chip renders from — and a timed-out command gets `SIGTERM` before `SIGKILL` (#1058)
- History: `gori run history --format json` redacts sensitive header values and marks the row; `--include-sensitive` returns the exact bytes (#1002)
- CLI: `colormarker update` edits a rule in place, `issues create -n/--notes-file/--notes-stdin` writes the body in one transaction, and `repeater create --request-stdin` takes a raw request off a pipe (#1001, #1018, #1019)
- MCP: `gori mcp --install-pi` configures Pi in `~/.pi/agent/mcp.json` (#992)
- Docs: Brand Kit and Miss Ring reference pages, and a statusline guide whose every command is printed above a shot of the row it produced

### Changes

- Keys: one letter, one meaning — `d` only destroys, `y` always copies, `o` is only `↵`'s alias, `t` toggles a rule, `s` goes to the source, `r` sends and `^R` runs; the sub-tab verbs are one bucket drawn on all nine strips, and a key the registry binds is the key that fires (#1053, #1055, #1056)
- Issues: one concept for what backs a finding — the primary flow is RELATED's first row on every surface, `↵` shows a row's exchange in place, `s` goes to its source, **Link…** keeps the bytes, and failed removals are reported honestly (#1038)
- Issues, Probe: RELATED and AFFECTED URLS become bordered panes with focus of their own, remediation text scrolls instead of truncating, and both `/` bars complete the way History's does
- TUI: a pane stops shouting the name the chip above it already carries, drill-ins step with one `⇧N`/`⇧P` pair, and a measured walk through the core loop fixed a dozen hint strips naming a key that was not there (#1040, #1061)
- Performance: literal History body/header search by byte scan (`body~` over 500k flows 4.1s → 0.25s), the proxy's head read and framing decision (~26µs → ~18µs a request), Sequencer analysis (153ms → 71ms), Miner's JSON spans (~117ms → ~1ms a probe), and the Discover, Fuzzer and Probe scan paths (#997, #999, #1064, #1065, #1067, #1070)
- Colormarker: a reused `flows.id` no longer paints a new row in a deleted flow's colour, the `matches N of M` line answers for the scope being edited, a duplicate keeps the original's enabled state, and the editor prints the caveats the other two surfaces already did (#1032)
- Sequencer: six numbers that looked right and answered something else — an empty `position` range, a hex counter at concurrency > 1, a manual paste reporting its own goal, reconfigure losing its settings, and MCP not saying why a run found no tokens (#1030)
- Decoder: a hostile back-reference no longer raises out of a reader, `decoder list` measures its columns, and MCP `decode` names the converters that undo what ran, in the order that undoes it (#1011, #1031)
- Cookie: `--verify`/`--crack` and the MCP tools read Django's HMAC algorithm off the signature length, as the TUI badge already did, instead of assuming `sha256` (#1027)
- CLI: a wordlist that names a terminal is refused instead of hanging, an unreadable stdin reads as a sentence, and a refusal the arguments alone settle comes before the pipe is drained (#1034)
- MCP: the handshake `instructions` stop calling the project a pin — they are sent once and cached, so after `switch_project` they went on naming the project the server started on (#1003)
- Docs: an accuracy pass over the English and Korean guides — keys, rule host scope, colour-rule conditions, per-field `Alt-Svc` stripping, undocumented `gori run` flags and MCP tool gating
- Fixes: the scope lens is named `s` on every surface (#959), CVSS v2 vectors in NVD's parenthesised form are accepted (#994), OAST dedup keys are content hashes on every provider, and `scripts/seed_demo.cr` is type-checked in CI

## v0.5.0

### New features

- Cookie: a TUI workbench for framework signed session cookies (Flask/itsdangerous, Rack, Django) — decode, verify, crack and forge, the JWT tab's sibling (#565)
- Retest: diff two projects at endpoint scale — a Diff sub-tab, `gori run diff`, MCP `diff_projects`, and `⇧F`/`n` to file a row as an Issue or Note (#824, #845)
- Issues: CVSS v3.1/v4.0 scoring with `cvss:>=7` filtering, CVSS-aware exports and SARIF `security-severity` (#575)
- gRPC: proto descriptor sets and server reflection as schema sources, schema-aware field fuzzing (`--field`), gRPC FIELDS editing, and grpc-web outcomes read from the body frame (#823, #841, #849, #984)
- Hooks: pipe bytes through your own command — a Rewriter `pipe` op, a Decoder `exec:` step, a Probe `exec` rule, and `mine --hook` (#838, #853)
- Proxy: outbound TLS fingerprints per destination and per send (`chrome`/`firefox`/`safari`/`curl`), plus `gori settings tls-fingerprint` (#822, #844)
- Proxy: SOCKS5H, project-scoped proxy auth and destination filtering, and an upstream CONNECT proxy over TLS (`http+tls://`) (#858)
- Rewriter: one-keystroke response-modification presets (unhide fields, drop CSP or security headers, disable SRI) installed as ordinary rules (#821)
- Project: an ACTIVITY pane over the event feed, with config changes recording who changed what (#864)
- Fuzzer: save a complete run — every request/wire/response byte — with run history, bounded restore, `gori run fuzz save/list/show/delete` and MCP `save_results` (#897)
- Repeater/Fuzzer: replay a WebSocket captured over HTTP/2 (RFC 8441 extended CONNECT)
- Probe: passive takeover, cleartext-credential, shared-cache and internal-host checks; blind OS command injection and XXE over OAST (#970, #974)
- MCP: `--tools=SPEC` picks which of the 160 tools the server advertises, so a client parks the catalogue it needs instead of ~43k tokens
- TUI: `/` filters on the Discover, Miner and Authorize lists plus Help and Hotkeys; sub-tab multi-select; `y` copy on nine more lists; double-click parity; opt-in tab numbers; a Mouse settings section (#683, #860)
- Nix: the flake gains an overlay, and `gori update` recognises a relocated Nix store (#893)
- Docs: a terminal-inspired reading layout with a book-style Playbooks space in English and Korean (#991)

### Changes

- Keys: `⇧X` clears any clearable tab, `t` marks, `[`/`]` cycle tabs, `d` no longer crawls from the Sitemap, and confirm cards answer `↵` with their own verb; every hint, chip and Help row names the effective keymap, and the Copy verbs are rebindable (#898, #899, #902)
- TUI: History search yields, `^F` highlighting is byte-linear, idle settings reloads leave the render fiber, Notes takes a paste as one edit, and modals stay answerable on a small terminal (#967, #975, #976, #977)
- Writes: a rule, tag, note or intercept edit the store refused is reported as refused instead of painted as saved, on every surface (#980, #990)
- QL: `NOT(…)`/`-(…)` negates the group, `status:5XX` folds, `method~`/`scheme~` take regexes, and a field the backend cannot answer is refused instead of searched as text
- MCP: paging truth for `list_history`/`list_sitemap`, both ends of the capture window in `project_info`, cut bodies flagged in `get_flow`/`compare_flows`/`get_response_body_chunk`, and OAST transport failures marked retryable (#906, #918, #981)
- CLI: `gori run` refuses a stray positional, says when `--limit` cut the listing, pads columns in terminal cells, and names an unbound `$NAME` in the mine/sequence/minimize summaries
- Protocol: an h2 trailer can no longer restate the status, a decoded h2 response survives a transport failure, `Connection` tokens are read across repeated lines, and a refused response head is kept on the flow
- Authorize: a run whose baseline was itself refused reads `review`, not BYPASS; leaving a project stops the engine; slot names collide case-insensitively
- Export/Import: the code a "Copy as" row hands over runs, and a HAR round-trip keeps the framing the source stated
- Repeater: `--verbatim` stops a session binding too, the Sandbox gate is taken on the bytes that go on the wire, and h2 header names go out byte-exact (#910)
- Docker: gori no longer runs as PID 1 (so `docker stop` exits 143), `tzdata` ships, and `WORKDIR` is `/data`
- Fixes: 27 Decoder defects, Sequencer sample top-up, Miner framing and stop-ends-retries, Discover character references in links, Probe truncated-body false positives, and the Export request-line framing guard (#985–#990)

## v0.4.0

### New features

- Authorize: replay a captured request under saved identities against a baseline, on all three surfaces — passive replay of what the browser touches, `gori run authorize`, and the MCP tools share one plan (#707, #710)
- History views: `v` picks a named filter that stays on — seven built-ins, project/global saved views, `gori run views` / `--view`, and MCP `*_view`. A project opens on `History + Repeater` (#776)
- History provenance: a SRC column and `src:` name who sent each flow; TUI Repeater sends record by default, and Authorize and Probe ignore gori-originated traffic on the unattended path (#770)
- Proxy: a `socks5` inbound listener, and `network.strip_alt_svc` so a browser cannot leave for HTTP/3 (#786)
- Fuzzer: WebSocket session sweep, last-byte-sync race over HTTP/1.1, and URL-encoding of query/form payloads by default (#705, #795)
- Import: WSDL 1.1 becomes one SOAP template per operation (#794)
- Decoder: brotli, zstd, MessagePack and CBOR; MessagePack/CBOR bodies render as JSON in the detail pane (#786)
- Session: build a slot from a captured login (`session from-flow` / `create_session_slot{flow_id}`) (#719)
- Sitemap: query-string variants fold into one path node (`⇧G` restores the literals) (#750)
- Probe: shared insertion points, plus COOP, CSP `base-uri`, JWT key-injection, broad-domain cookie, MIME-confusion and error-based SQLi (#788, #793)
- Export: HAR round-trips WebSocket messages; Issues export SARIF (#719, #792)
- JWT: `--payload`/`--set` on the CLI, MCP set parity, tab visible by default (#747)
- QL: `scope:` makes the in-scope lens a query term (#754)
- MCP: `--install-hermes` writes `~/.hermes/config.yaml` (#785)

### Changes

- TUI: empty-tab cards; a ⌕ sub-tab picker; Help as palette cards; clickable filter chips; `Space ⇧B` opens a decoded body in the desktop opener; `^G`/`^F` find in Decoder and Fuzzer; factory reset; `y` with no selection copies the pane (#691–#704, #759, #782, #796, #801)
- CLI: hide empty projects by default; `history show --format curl`; json/jsonl rows carry `url` and `headers`; `history delete -q`; leftover verbs after `--project` no longer silently list or scan (#722, #750)
- Store: a capturing TUI no longer shares SQLite's writer with a read-only peer; live Match&Replace, extract rules and probe mode pick up a peer's edit on the tick (#752)
- Miner: refuse a phantom baseline, skip names the request already carries, retry calibration
- MCP: an unreadable integer is refused by name before the work; `rate` is fractional (#724)
- Fixes: Comparer phantom diffs; Decoder OUTPUT folding newlines; JWT weak-secret re-signs under the token's HMAC alg; host overrides reach Authorize and Probe; OAST release/poll honesty; Colormarker refused writes; Match & Replace obs-fold; HTTP/2 intercept that cannot re-encode; 33 engine defects from a source audit; TLS / WS-over-h2 / compressed-rewrite protocol gaps (#729, #741, #751, #802–#807)

## v0.3.2

A hotfix release: the bug fixes written since v0.3.1, cherry-picked onto it. The features on the way to the next minor are not in it.

- Open browser: a browser that never starts is reported with its own error and how it died, instead of `opened` — the verdict comes from waiting on the child rather than a deadline. Brave is launched without `--test-type`, which 1.92+ aborts on; Chrome still gets it, to hide the SPKI-pin infobar (#700, #716, #721)
- Scope: a regex EXCLUDE rule no longer fails **open** on a target that is not valid UTF-8 — `rescue false` read as "does not match", which is scope evasion. The History/Sitemap SQL lens also now agrees with the live gate on bracketed IPv6 hosts, brace globs and non-ASCII case (#688, #699)
- Project settings: a host override reaches gori's own reserved name from either layer and folds case and a trailing root dot into one key, and the TUI refreshes the project env table before writing back over a peer's edit (#687, #689)
- TUI: the statusline gets its own timeout and reports why it is blank, instead of killing the script that was about to answer (#690)
- Stability: a crash audit across the CLI, TUI, store and MCP — a non-UTF-8 byte no longer aborts a command through PCRE2, a stale read cursor no longer takes the session down, a poisoned release tag no longer crashes every later launch from cache, and an MCP discover job no longer flushes its findings into the project you switched to mid-run (#699)
- MCP: `--install-claude` writes Claude Desktop's config where the running platform actually keeps it — `$XDG_CONFIG_HOME/Claude/` on Linux, not a macOS path built under a Linux `$HOME` (#718)

## v0.3.1

- Filters: one query grammar on every filter surface, content terms included; `header:`/`body:` take a side, and the filter bar teaches its own syntax (#668, #674)
- Decoder: recognize GraphQL/gRPC bodies by media-type essence, decode HTML entities, and cover WS subscriptions and both-side protobuf (#663)
- Probe: scan binary WebSocket frames for credential shapes, stop DOM-XSS pairing on shapes that carry no taint, and fix two rule gates that failed silently (#671, #672, #676)
- TUI: a copy key in INS mode (`y` there types a `y`), a wrap-lines toggle with horizontal scrolling back, sandbox togglable from the palette, and a deeper brand gold in the light theme (#652, #657, #670, #677, #680)
- Performance: chunked imports, a fast path for parked TLS sockets, cheaper discover fingerprinting, n-ary miner bisection, probe findings in one writer round-trip, and probe lists paged in SQL (#655, #665, #666, #667, #669, #673, #675)
- Stability: ~40 ways gori could crash, hang, overrun a stop or lose a run's results; an MCP server that survives the three things that killed it; project delete/`--db`/durable-write and intercept ack fixes (#651, #654, #658, #659, #678, #679)
- Docs: a Playbooks section that teaches gori's workflows by doing them, AUTOMATION split into Run and MCP with a new Scripting guide, and a refreshed landing hero (#650, #664, #682)

## v0.3.0

### New features

- Colormarker: a new tab for row-colour rules in History — global and project scope, custom colours defined, recoloured and renamed in place, reorder, painted consistently across TUI/CLI/MCP (#632, #640)
- Cookie workbench: parse, verify, brute-force, and forge Flask, Rack, and Django session cookies (#569)
- HTTP/2, first-class: hold, edit and drop individual streams at intercept, a complete HPACK encoder, Match&Replace on h2 heads, a per-stream sandbox, and a field-native send path for the shapes h1 head text cannot express (#510, #512, #513, #515, #649)
- WebSocket: Match & Replace over messages, and hold/edit/drop at intercept with `proto:ws` (#500, #533, #537)
- Session bindings: extract a value from proxy traffic once, resolve `$NAME` from it at send time (#501, #530, #535)
- Proxy: reverse-proxy listener mode, transparent listeners that read the kernel's original destination, and a short-circuit rule op that answers a request without dialing upstream (#509, #520, #528)
- Decoder: schema-less protobuf/gRPC wire decoder, new encodings (quoted-printable, punycode, base36/62, xml/shell/c escapes, homoglyph/typo), saved chains callable by name, and a named library with a picker (#505, #558, #567)
- Fuzzer: built-in payload preset sets (SQLi and more), selectable across TUI/CLI/MCP (#568)
- OAST: blind SSRF — plant a payload, promote the finding when the target calls home (#609)
- Export: HAR export, with the import-side fields to round-trip it (#506)
- Miss Ring: an opt-in companion in the body's corner, and on the project picker delivering the update notice; on `lively` she also plays one of four idle gestures about once a minute, in the status-bar chip as well as the body sprite (#474, #548, #550)

### Changes

- Discover: read the target's well-known documents (OIDC/OAuth discovery, `security.txt`, sitemaps, …) and extract endpoints from JS bundles, JSON, source maps and inline `<script>`; keep each finding's request/response and open them from the findings table; hold and re-measure a drifting soft-404 baseline; report a real page on a wildcard-200 origin; and bound per-response spend so a JS literal cannot buy a brute-force sweep (#605, #638)
- Comparer: per-row change highlighting with `n`/`⇧N` navigation and `f` fold, per-column `status·size·time` headers with the A→B delta, **Send to Comparer** from the Repeater, Sitemap and Fuzzer rows, and `--context=N` fold parity in CLI/MCP
- Rewriter: rules scoped global or project (replacing the s/o preset library), shown on the tab bar by default right of Comparer (#544, #611)
- Probe: passive-rule improvements, the OAST SSRF rule classed CWE-918, and a navigable AFFECTED URLS list in a finding
- Miner: latency-bound scheduling — one work queue for all locations, parallel calibration (~2.4x)
- JWT: the lens switch (`^T`) shows on the pane it acts on; new `dancheong` (dark) and `hanji` (light) themes
- Project picker: multi-select over the project list — `Tab`/`⇧Tab` mark and step, `⇧↑`/`⇧↓` extend a range, `ctrl-a` marks what the search shows, `esc` clears. **Delete** then acts on the marks, names what it is about to wipe, says how much of the set the search is hiding, and keeps a project another gori has open
- `gori ca`: reject a flag written before the verb, repair a CA directory missing one of the key/cert pair, and reject an Ed25519/Ed448 or mismatched-key root with a legible message instead of failing at the first CONNECT
- Fixes: bracketed-paste freeze and poison in the Repeater; the `--` separator dropping subcommand args across ~60 `gori run` sites; colormarker custom-colour persistence and reorder writes; clipboard OSC 52 over tty; project-settings and host-override reload/rollback audit; OAST partial-poll evidence loss; and many dogfood-surfaced bugs

## v0.2.0

- Proxy: upstream connection rules with per-host routing, SOCKS5 and proxy auth; a TLS pass-through list that is never MITM'd; per-destination outbound TLS (client certificates, protocol floor, ciphers); a setting to force HTTP/1.1; transparent listeners and additional listeners alongside the primary bind (#434–#438)
- Proxy: harden the HTTP/2 assembler against CONTINUATION spoofing and stream-slot exhaustion, re-sync framing after a head rewrite so Match&Replace cannot smuggle, and reject bare-CR header obfuscation and ambiguous response framing (#341, #403, #409, #412, #417)
- Proxy: serve the CA-download page at a reserved host, `gori.proxy` (#347)
- TUI: multi-select in History, the Intercept queue, the Sitemap tree and the Issues list, so the space menu acts on N items at once (#442, #459, #460, #461)
- TUI: the Project tab becomes sub-tabs instead of five tiled panes, Network settings gain upstream-rules and outbound-TLS tables, a Keys section picks the command modifier (⌥ reaches the shortcuts Ctrl cannot), plus `rosepine` and `tokyonight_day` themes (#440, #454, #458, #462, #463)
- TUI: export the current note to Markdown from the Notes space menu, and ask where to write the Issues report instead of always overwriting `<project dir>/issues.{md,json}`. Export is `⇧E` on both tabs, which frees the Issues list's old `x`, so `x` now means "Select line" everywhere (#432)
- Settings: `--config PATH` plus settings export/import profiles, per-project connect/idle timeouts and capture limit, and a unified retention policy (#439, #440, #441, #448, #450, #455)
- Import: read Postman collections, Insomnia exports, and Burp XML (#453)
- Probe: active-scan rules for open redirect, CRLF/response-header injection, host-header injection, access-control bypass, NGINX-style parameter traversal, GraphQL introspection, SSTI, and Next.js server-action missing authorization; passive rules for JWT weaknesses, source maps, SRI, and directory listing; a manual unsafe-method opt-in and AGGRESSIVE mode (#299, #342, #343, #346, #349, #350, #451)
- CLI/MCP: bring `gori run` and `gori mcp` to TUI parity, and create/delete projects from `gori run project` (#351, #352)
- Performance: move trigram FTS indexing off the capture commit path, and reuse one HTTP/1.1 connection across a fuzz sweep (up to 20x on HTTPS) (#428, #433)
- Security: close request-splicing and scope-gate holes across Discover, Fuzzer, Repeater and Scope — crawled-link splicing, unvalidated redirect `Location`, per-URL probe authorization, fail-open scope, irregular request-line whitespace, and `wss://` targets dialing cleartext (#390–#397, #404–#407, #418–#422)
- Security: keep gori's own files owner-only — the CA private key is 0600 from creation and re-asserted on every load, and a settings export carrying a secret is written 0600. `--config` and `--ca-dir` no longer re-mode a directory the operator merely named (#466, #467)
- Say what went wrong instead of swallowing it: a TUI session that cannot open (a bad `--db`, an unreadable store) says why on the project picker instead of "no projects yet"; an unparseable `settings.json` announces the fallback instead of silently resetting the bind, upstream rules and pass-through list; and `--ca-dir notes.txt` is named as a non-directory rather than surfacing as `BIO_new_file(...) failed`
- Refactor: a single outbound chokepoint for the active-traffic scope gate, one Plan builder per engine (fuzz, discover, miner, repeater, sequencer) shared by TUI/CLI/MCP, and all 28 TUI modals on one Overlay seam (#354, #355, #356, #361)
- Packaging and docs: a Nix flake with an update channel, `AGENTS.md`, `DESIGN.md` with the P0–P8 principles, and an install script that survives GitHub API rate limits (#338, #345, #353, #360, #429)

## v0.1.4

- Proxy: fix HTTPS blank pages / empty History — reflect origin ALPN so h1-only origins load, resolve the system CA trust store for upstream verification, and report TLS-verify failures separately from connect failures (#332, #333, #334, #336)
- Proxy: stop an upstream RST leaving a flow stuck Pending forever (#330)
- Scope-gate every outbound path so Sandbox mode holds: Repeater, Fuzzer, Miner, Sequencer (CLI and TUI), with `--allow-unscoped` opt-out (#322, #330, #339)
- Import: reject CR/LF/NUL smuggling in HAR/OpenAPI, and neutralize control bytes in decoder/JWT text output (#322, #324, #339)
- CLI/MCP parity: add Comparer (`gori run compare` / `compare_flows`), CLI Intercept, CLI WS repeater send, MCP scope/env/host-override mutation and `import_flows`, `gori run probe --active` (#321, #326)
- MCP: fix a credential leak in `get_repeater_context`, cap unbounded h1 capture reads, and surface `PROJECT_BUSY` on rolled-back writes (#335)
- TUI: Repeater `^N` mirrors the target host into the Host header, Fuzzer wordlist field suggests recent and favorited paths, tutorial navigation fixes (#314, #315, #335)
- OAST: support global-scope providers alongside project scope (#313)
- Fix dogfooding-surfaced bugs across QL (`url:`, size and `dur:` units, uppercase schemes), Discover, Sequencer, Repeater, browser CA trust warning, `settings.json` formatting, and multipart form data (#312, #316–#319, #325, #337)

## v0.1.3

- Fix 30 confirmed bugs found across three build-and-dogfood passes: TUI (`--db`, Repeater NUL-truncated bodies, Rewriter hot-reload, Sequencer/Miner/OAST, Scope reload, log redirection), CLI (`oast listen --help` crash, Issues/Sitemap export encoding), proxy (WS close-handshake race, h2 preface on intercept), MCP, Import (HAR/OpenAPI/URL-list CRLF injection), Fuzzer auto-calibration, and more (#301, #307, #310)
- CLI: accept `-V` as a version flag alias (#298)
- TUI: match banner and wordmark gold to the real logo (#308)
- Docs: dynamic landing page, nav/sidebar reorganization, logo download menu, homepage title (#300, #302–#306, #309)

## v0.1.2

- MCP: start **unbound** outside a Git workspace so `gori mcp --install-*` always connects; agents bind via `list_projects` / `create_project` / `switch_project`. Traffic tools return `NO_PROJECT` until bound, and `--no-project` forces unbound inside a workspace (#295)
- TUI: show a startup update-available notice on the project picker (#293)
- TUI: make the NOR/INS editor mode badge more discoverable with click-to-toggle (#294)
- TUI: fix clickable OAST callbacks, pane navigation, and Rewriter preview (#296)
- Tests: expand spec coverage across pure and harness-testable modules (#297)

## v0.1.1

- Fix wide-character/emoji rendering and caret placement in the TUI editors with a per-grapheme width model (#281, #285, #289, #291)
- Fix proxy self-loop guards under wildcard binds, serve the CA cert page to LAN clients, and show a dialable bind address (#279, #284, #287)
- Stop background reconcile from resetting the caret in Repeater and Notes (#277, #286)
- Add Snap packaging and publish workflow (#276)
- Docs: install command picker, sidebar regrouping, AI setup guide, landing refresh (#275, #282, #283, #288, #290)

## v0.1.0

First Release
