<img src="docs/cover.png" alt="ProxyMaxx cover banner: HTTP/HTTPS debugging proxy for macOS, free and MIT licensed on Homebrew" width="100%">

# ProxyMaxx

**Website:** [agimaulana.github.io/ProxyMaxx](https://agimaulana.github.io/ProxyMaxx/)

**Docs:** [agimaulana.github.io/ProxyMaxx/docs](https://agimaulana.github.io/ProxyMaxx/docs/)

**A free, open-source HTTP/HTTPS debugging proxy for macOS.** ProxyMaxx sits between an app
or a device and the network, decrypts TLS, and shows you the decrypted traffic: headers,
bodies, timings and WebSocket frames. It is the MIT-licensed alternative to Charles Proxy,
Proxyman, HTTP Toolkit and mitmproxy for people who want a native Swift app with no licence
key, no paid tier and no account. macOS 14 or later, built with SwiftPM.

Nothing is held back behind a paid tier: every feature ProxyMaxx ships is in this repository.

![The ProxyMaxx window on macOS, showing the live traffic table, the method and status filter bar, and the flow inspector below](docs/screenshots/mac-app-proxy-served-on-the-app.png)

## Why ProxyMaxx

- **Free and open source.** MIT licence. No licence key, no trial, no subscription. Local
  diagnostics are always available; optional crash reporting is off by default and only
  runs after explicit consent. A once-a-day GitHub release check shows a new version and
  upgrades through Homebrew; it sends no identifier, and Settings → Updates has a
  **Check Now** button.
- **Native macOS app, not a Java or Qt wrapper.** SwiftUI front end on a SwiftNIO proxy
  engine, so it starts fast and looks like a Mac app.
- **HTTPS interception without a privileged helper.** The root CA goes into the user trust
  domain, so trusting the certificate needs no administrator password.
- **Works with phones, emulators and browsers.** One-click Android emulator and device
  setup, a bundled SOCKS5 listener, and a Chromium extension that survives policy overrides.
- **Knows which app sent each request.** Every accepted connection is matched to the macOS
  process that owns it, so the sidebar groups traffic by app and each flow names its origin.
- **Scriptable.** `proxymaxx-cli` drives the same engine and rules from a shell or an AI
  agent, and `proxymaxx-cli mcp` exposes them as a stdio MCP server.

## ProxyMaxx compared

| | ProxyMaxx | HTTP Toolkit | Charles Proxy | Proxyman | mitmproxy |
|---|---|---|---|---|---|
| Price | Free | Free tier + paid | Paid licence | Free tier + paid | Free |
| Licence | MIT | MIT (Pro is paid) | Proprietary | Proprietary | MIT |
| Native macOS UI | Yes | No (Electron) | Java | Yes | No (TUI or web) |
| HTTPS MITM | Yes | Yes | Yes | Yes | Yes |
| macOS only | Yes | No | No | Yes | No |
| WebSocket inspection | Yes | Yes | Yes | Yes | Yes |
| Map Local | Yes | Pro | Yes | Yes | Addon |
| Map Remote | Yes | Pro | Yes | Yes | Addon |
| Reverse Proxy | Yes | Pro | Yes | Yes | Yes |
| DNS Spoofing | Yes | Addon | Yes | Yes | Addon |
| Network Throttling | Yes | Pro | Yes | Yes | Addon |
| Breakpoints | Yes | Yes | Yes | Yes | Yes |
| Mock responses | Yes (Local Override) | Pro | Yes | Yes | Addon |
| Allow/Block list | Yes | Pro | Yes | Yes | Addon |
| Scripting | Yes (JavaScript) | Planned | Yes | Yes | Python |
| Android emulator setup | One click | One click | Manual | Manual | Manual |
| Android CA injection | One click | Pro | No | Manual | No |
| Frida unpinning | No | Pro | No | Yes | Addon |
| HAR import/export | Yes | Pro | Yes | Yes | Yes |
| Diff | Yes | No | Compare | Yes | Addon |
| Headless CLI | Yes | No | No | Yes | Yes |
| Open source | Yes | Yes | No | No | Yes |

Feature sets and prices move; treat this as a starting point and check each project's own
documentation.

## Install

```sh
brew tap agimaulana/proxymaxx
brew trust --tap agimaulana/proxymaxx
brew install --cask agimaulana/proxymaxx/proxymaxx
```

`brew trust` is needed once when the tap is added by hand, because Homebrew will not load
a cask from a tap it does not trust. The cask clears the quarantine attribute on the app it
installs, so ProxyMaxx opens without a Gatekeeper warning.

Building from source:

```sh
git clone https://github.com/AgiMaulana/ProxyMaxx.git
cd ProxyMaxx
Scripts/bundle-app.sh
open "dist/ProxyMaxx.app"
```

A DMG works too: download `ProxyMaxx-vX.Y.Z.dmg` from
[Releases](https://github.com/AgiMaulana/ProxyMaxx/releases), mount it and drag ProxyMaxx to
Applications. The app is ad-hoc signed, not notarised, so macOS quarantines that copy and
refuses the first launch. Clear the attribute once:

```sh
xattr -dr com.apple.quarantine "/Applications/ProxyMaxx.app"
```

There is no Mac App Store build.

## Features

### HTTP/HTTPS interception

- HTTP/1.1 proxy on `127.0.0.1:9090` with CONNECT tunnelling.
- HTTPS man-in-the-middle: a local root CA signs a per-host leaf certificate; decrypted
  requests and responses are captured and shown.
- **HTTP/2**: when the client and origin negotiate h2, the tunnel is decoded into one
  captured flow per stream — method, path, headers, bodies and trailers — with the same
  capture caps and Map Local / cURL tooling as HTTP/1.1. The streams of one connection
  share a connection number, so what a browser multiplexed over a single tunnel groups
  together in the list. Cleartext h2c prior-knowledge tunnels (CONNECT or SOCKS5 to a
  plaintext h2 service, such as an internal gRPC endpoint) are decoded the same way and
  shown as undecrypted traffic. Server pushes are refused without breaking the
  connection; the flag can be turned off in Settings.
- Opaque tunnelling for hosts excluded from SSL Proxying, relayed byte for byte.

### Traffic inspection

- Live traffic table (method, status, host, app, path, size, duration) with text, method
  and error filtering.
- Sidebar grouping by app, with the app icon and a flow count per app, alongside All,
  Pinned, Saved and Domain.
- Flow inspector: the originating app with its bundle identifier and pid, request and
  response headers, pretty, raw and hex bodies, JSON and form formatting, a GraphQL
  request's operation/variables/document, protobuf and gRPC bodies decoded by field
  number or, with an imported `.desc` schema, by field name, image preview,
  timings, decryption state.
- **Copy as cURL** for any request, from the inspector or the table's context menu.
- **HAR export**: save one flow or everything the current filters show as an HTTP Archive
  (HAR 1.2), from the table's **Export → HAR** menu, or headless with
  `proxymaxx-cli flows --format har --output capture.har`. Bodies are written decoded and
  binary bodies base64, so the file opens in browser devtools, Charles, Proxyman or
  mitmproxy — and `rule import-har` turns the same archive back into Map Local rules.
- SSL Proxying list with include and exclude wildcards.

### Client attribution

Each accepted connection is matched to the local process on the other end, so the table, the
sidebar and the inspector all name the app that made the request.

- The proxy asks libproc for every process's open sockets and looks for the one whose local
  endpoint is the client side of this connection and whose remote endpoint is the proxy. The
  lookup runs once per connection, off the NIO event loop, before the first byte is read.
- A helper process is folded into the app that contains it
  (`Browser Helper.app` reports as `Browser`), and the flow records the bundle identifier,
  the bundle path and the pid. An unbundled process such as `curl` is reported by executable
  name and path.
- Grouping uses the bundle identifier, falling back to the executable path and then the
  name, so an app keeps one group across restarts without merging two unrelated processes
  that happen to share a name.
- Icons come from the bundle and are cached; a process outside a bundle gets a generic icon.
- When no single owner answers, the flow still carries the client's socket address and
  shows **Unknown** instead of guessing. This happens for inherited or shared sockets, and
  for processes macOS will not describe to the app.

The CLI host runs the same resolver, so a session captured with `proxymaxx-cli serve` groups
identically and `flows --app` matches by the same identity.

![The sidebar grouped by app: curl and Xcode, each with its icon and flow count, while the traffic table's Client column names the app behind every row](docs/screenshots/mac-app-sidebar-grouped-by-app.png)

![The Xcode app selected in the sidebar, narrowing the table to its four flows, with the inspector's Client section showing the bundle identifier, pid and bundle path](docs/screenshots/mac-app-inspector-client-app.png)

### WebSocket debugging

After a `101 Switching Protocols` the connection is handed to a raw relay, so long-lived
sockets (chat, huddles, live updates) keep working through the proxy. Text, binary and
control frames are recorded on the upgrade flow and listed in the inspector; payloads
compressed by `permessage-deflate` are forwarded untouched and shown as hex.

Frames the origin never sent can be pushed. `proxymaxx-cli ws list` names the open
connections by the flow id of their handshake, and

```sh
proxymaxx-cli ws push <flow-id> --direction server --opcode text --body '{"event":"ready"}'
```

writes straight onto the socket — the way to exercise a client against a server push, a
late publication, or an auth-expiry notification without a backend. `--direction server`
reaches the client, `--direction client` reaches the origin. The relay frames the push
itself: a client-bound frame is masked and a server-bound one is not (RFC 6455 §5.3).
Pushed frames are recorded on the flow marked *injected*, and HAR export keeps that
marker, so an archive never claims the origin sent them.

#### Stubbing frames with a rule

A WebSocket rule runs JavaScript over the frames of any connection whose handshake matches
it — the same URL patterns, methods and ordering as every other rule list, in **WebSocket
Rules** (`⇧⌘W`). A rule picks a side (`both`, `client → server`, `server → client`) and an
opcode (`text`, `binary`, or both), and the first matching rule wins. Rules are off until
the list's master switch is on, and editing one only affects the next connection: a live
socket keeps the rules it started with.

```js
// Runs once per message, with `frame` in scope.
//   frame = { direction, opcode, isFinal, payload, payloadBase64, connectionID, flowID }
if (frame.opcode !== "text") return {};             // forward unchanged
if (frame.payload.startsWith("ping:")) return { forward: false };
return { payload: frame.payload.toUpperCase() };
```

- Return nothing to forward the message unchanged.
- `{ forward: false }` drops it and leaves the connection open.
- `{ payload: "…" }` forwards the same opcode with that payload.
- `{ send: { opcode: "text", payload: "…" } }` writes an extra frame first.

Fragments are assembled into one logical message before the script sees them and are
written back as a single frame; `payload` is the message as text (or `null` for binary, with
`payloadBase64` alongside). Control frames (`ping`, `pong`, `close`) are never scripted.
On a `permessage-deflate` connection a rewritten message is re-emitted compressed as DEFLATE
stored blocks, so the peer's inflate window stays in step and context takeover keeps working.
A script that throws, returns a key the contract does not name, or runs past 250 ms is
reported in the session log and the frame is forwarded unchanged — a debugging tool must not
silently eat traffic. Connections no rule matches never leave the verbatim relay, and a
message over the 16 MB frame cap switches its connection back to verbatim for good.

From a shell, the same list:

```sh
proxymaxx-cli rules websocket create 'chat.example.com/socket' \
  --direction server --opcode text --script-file stub.js
proxymaxx-cli rules websocket list
proxymaxx-cli rules websocket disable            # the whole tool
proxymaxx-cli websocket on                       # turn it back on
```

### Local Override

Answer a matched request from a local file or directory instead of the network. A file is
served either as a whole HTTP/1.x message (status, headers and body) or as a plain body with
the content type inferred from its extension; a directory answers the request path and falls
back to `index.html`. Rules match by Contains, Match Wildcard, Match Regex (full-match) or
Exact, optionally filtered by method, and can delay the response. Rules are evaluated top to
bottom and the first match wins. A rule whose file or directory is gone falls through to the
remote server.

**ZIP bundles** share a collection without maintaining scenarios or endpoint groups in the
app. Export selected rules or the complete list, then import a ZIP after previewing its
rules and response paths. Response files and directories travel with the manifest using
relative paths; import copies them into ProxyMaxx-managed storage.

Imported rules stay in the flat list and remain owned by their bundle when edited.
**Imported Bundles** offers Activate, Deactivate, Export and Remove. Activation turns the
collection's rules on and every other rule off; import defaults to inactive, and deactivation
turns off only that collection. The CLI exposes the same operations with `bundle` commands.
Invalid packages and duplicate identities are rejected before configuration changes.

![The Local Override window, with a flat ordered rule table and ZIP import/export controls](docs/screenshots/mac-app-local-override-list.png)

![The Create rule form, with URL matching above the mock response editor](docs/screenshots/mac-app-local-override-create-rule.png)

![The ZIP import preview, showing rule order and relative bundled response paths before activation](docs/screenshots/mac-app-local-override-import-bundle.png)

### Protobuf

Decode binary bodies with your own descriptor sets. Without a schema a body still
renders, but by field number; with one, fields, nested messages and enums render by
name.

- **Schemas are `.desc` files**, the artifact
  `protoc --include_imports --descriptor_set_out=schema.desc` produces. Import one with
  `proxymaxx-cli protobuf import schema.desc`; importing the same file name replaces it
  rather than duplicating.
- **A rule names the message type**: match a URL and method like every other tool, then
  say which message the request body is, and optionally a different one for the response.
  `payload-mode` covers a single message, a `writeDelimitedTo` stream, or gRPC's five-byte
  prefix per message, which `auto` detects from the content type.
- **A body can also declare its own type** in the header —
  `application/grpc+proto; messageType=demo.User` — which needs no rule at all.
- **A missing schema is named, not hidden.** A rule that points at a type no imported
  `.desc` defines still decodes by field number, and the inspector badges it
  **Schema missing** so the gap is visible instead of looking like truncated output.
- Every field added to `rules.json` decodes with a default, so a rule file written before
  this tool existed still loads whole.

### Allow/Block list

Refuse a request instead of forwarding it — the other half of Local Override. A **block**
rule matches a URL and answers with its own status and plain-text body (403 and
"Blocked by ProxyMaxx" unless the rule says otherwise), so the client sees a clean refusal
rather than a hung socket. An **allow** rule exempts a request from every block rule, which
is how an exception is carved out of a broad block.

- Rules match the same way as Map Local — Contains, Match Wildcard, Match Regex
  (full-match) or Exact, optionally filtered by method — and are evaluated top to bottom
  with the first match winning.
- Precedence is **Map Local → Allow → Block → forward**, so a mocked URL keeps winning and
  an empty configuration changes nothing.
- A refused request is recorded as a completed flow carrying the rule's name, so the table
  and the inspector say *why* it was refused instead of showing a bare 403.
- No upstream dial: the refusal happens inside the proxy, over HTTP/1.1, the HTTP/2 client
  leg and decoded h2 tunnels alike.
- Managed in the **Block List** window (⇧⌘B) or headless with `proxymaxx-cli rules
  block-list` and `rules allow-list`.

### Map Remote

Send a matched request to another origin instead of the address its URL names — point a
production API at a local build, or a staging host, without touching the client.

- Rules match the same way as Map Local — Contains, Match Wildcard, Match Regex
  (full-match) or Exact, optionally filtered by method — and are evaluated top to bottom
  with the first match winning.
- A destination carries its own scheme, host and port. The request's path and query are
  kept unless the rule names a path, so the common case — send this host's traffic to
  `127.0.0.1:3000` — leaves the endpoint the app called intact.
- **Keep the original Host header** when the destination routes on virtual hosts: the
  request still goes to the destination, but the origin sees the `Host` the client asked
  for instead of the destination's authority.
- Precedence is **Map Local → Map Remote → Allow → Block → forward**, so a mocked URL
  keeps winning, and a remap happens before a block written against the original URL.
- The captured flow keeps the URL the client asked for and names the rule and the origin
  it was sent to, so the inspector says *why* a response came from somewhere else.
- Works on HTTP/1.1 and on decoded HTTP/2 tunnels: a remapped h2 stream is given its own
  upstream dial while its neighbours on the same connection still reach the origin.
- Managed in the **Map Remote** window (⇧⌘M) or headless with `proxymaxx-cli rules
  map-remote`.

### Reverse Proxy

Point a client that cannot use a proxy at a local port, and ProxyMaxx forwards it to a
fixed upstream. Some clients ignore the system proxy or make configuring one awkward:
command-line tools, embedded runtimes, an Android TV box. Give such a client
`http://localhost:<local port>` instead and its traffic appears in the table like any
other flow.

- An **entry** names a local port, an upstream host and port, and a scheme for the
  upstream connection. The client's own scheme is independent: `http://localhost:10000`
  and `https://localhost:10000` both reach the listener, and the listener terminates
  whichever it gets with the local root CA.
- **Automatic ports.** An entry with no fixed local port picks a free one when it binds
  and says which; a port already taken is reported and the entry stays bound to the next
  free one rather than failing the proxy.
- **Preserve Host** keeps the `Host` header the client sent. Off by default, because an
  origin that routes on virtual hosts rejects an authority it does not serve.
- **Client Certificate.** An entry can present a `.p12`/`.pfx` bundle, or a PEM
  certificate plus key, on its upstream TLS handshake. The file paths live in
  `rules.json`; an optional passphrase lives in the login keychain. A missing or
  unreadable identity is reported by name and the entry keeps serving plain TLS, and the
  inspector names the certificate a flow presented.
- Every rule applies to Reverse Proxy traffic — Map Local, Map Remote, the Allow/Block
  lists and Protobuf — because the listener feeds the same forwarder as proxied traffic.
- The captured flow keeps the URL and `Host` the client used and names the entry it came
  through, so the inspector says *why* an answer came from that upstream.
- **Import from Proxyman or Charles.** A team moving over can bring its exported
  reverse-proxy settings instead of retyping them: Proxyman's JSON entries and Charles'
  `reverseProxy` config blocks both map onto entries. The import previews every parsed
  entry, and a local port that is already taken becomes an automatic port rather than a
  failed import; an unreadable or unrecognised file says why.
- Managed in the **Reverse Proxy** window (⇧⌘P) or headless with `proxymaxx-cli rules
  reverse-proxy` and `proxymaxx-cli reverse-proxy on|off`.

### DNS Spoofing

Send a host name's dial to another address without touching the client or the URL. A rule
matches a host and names the address the proxy should reach instead — an IPv4/IPv6 literal
or another name — so `api.example.com` can land on a local build or a test box.

- **Only the dial changes.** The captured request, the `Host` header and TLS SNI keep the
  name the client asked for, so a spoofed HTTPS request still verifies against the local
  CA; the origin sees the host name it expects.
- Matches like every other rule — Contains, Match Wildcard, Match Regex (full-match) or
  Exact — against the host name only, evaluated top to bottom with the first match winning.
- One choke point: the override lives inside the upstream dial, so HTTP/1.1, the h2 client
  leg and every decoded h2 stream obey the same rules.
- The captured flow keeps the original URL and names the rule and the address it dialled,
  so the inspector says *why* a response came from somewhere unexpected.
- Managed in the **DNS Spoofing** window (⇧⌘Y) or headless with `proxymaxx-cli rules
  dns-spoofing` and `proxymaxx-cli dns-spoofing on|off`.

### Network Throttling

Slow matched traffic down to a link you choose, so a page that feels fine on a fast
connection is tested the way a user on a train will meet it.

- A **rule** names a URL pattern and the link a match travels over: a **download** rate, an
  **upload** rate, and a **latency** paid before the first byte. A zero rate means no limit
  for that direction, so a rule can slow downloads without touching uploads.
- Rules match the same way Map Remote and the Allow/Block lists do — method, match style
  and path — and the first match wins in list order. Presets (**Slow 3G**, **Fast 3G**,
  **DSL**, **Wi-Fi**) fill in the three values.
- **Throttling is not a verdict.** It shapes how fast a forwarded exchange moves and never
  decides whether the request is sent, so a throttled request still goes through Map Local,
  Map Remote, Allow and Block exactly as it would unthrottled.
- The rate is a real token bucket: a rule that says 20 KB/s makes a 40 KB body take two
  seconds, not one, and the body is split into chunks so the rate is observable between
  them. A WebSocket upgrade is never paced — after a `101` the connection stops being
  request/response.
- **Coverage.** HTTP/1.1 exchanges, both directions, are paced. An h2 stream the proxy
  answers from its own dial (a Map Remote match, or an h2 client leg dialling an h1
  origin) is paced the same way. A **decoded h2 tunnel** stream that crosses the proxy
  frame-for-frame between two h2 legs is captured but not paced: it has no byte-level
  seam to insert a rate into, so a rule applies to it only once it is remapped. This is
  the one known gap, and it is a capture-path limitation rather than a rule one.
- Managed in the **Network Throttling** window (⇧⌘T) or headless with
  `proxymaxx-cli rules throttling` and `proxymaxx-cli throttling on|off`. The shipped CLI's
  `network-condition` name is accepted as the same tool.

### Scripting

Run JavaScript over matched requests and responses without leaving the app — the
rewrite-and-stub layer a debugging proxy exists for.

- A rule matches like every other tool (URL pattern, style, optional method) and runs a
  **request script** before the request is dialled and a **response script** on what came
  back. Either phase can be empty, so a rule can edit only the request, only the response,
  or both.
- The globals are plain objects: `request` carries `method`, `scheme`, `host`, `port`,
  `path`, `headers` (`[{ name, value }]`) and `body`; `response` carries `status`,
  `headers` and `body`. Mutate them and the edit is what goes on the wire.
- **Assign `response` in a request script to answer without a dial**, which is how a stub
  or an injected error is written. The origin never sees the request.
- A body the script rewrites is **reframed by the proxy**: any stale `Content-Length` or
  `Transfer-Encoding` the origin sent is dropped and replaced with a length that matches
  what the client actually receives.
- **A broken script never breaks the traffic it inspects.** A throw or a runaway loop is
  reported as a diagnostic and the exchange is forwarded unchanged; scripts run under an
  execution-time limit, so a `while (true)` cannot wedge the proxy.
- Scripts run on HTTP/1.1 and on decoded HTTP/2 tunnels. A request rewrite needs the
  HEADERS block re-encoded, which the h2 relay cannot do from here, so a rewrite on an h2
  stream is reported and the original request is forwarded; response scripts and scripted
  answers work on both.
- The captured flow says **`Scripted by`** and the rule's name, so the inspector explains
  why a response is not what the origin produced.
- Managed in the **Scripting** window (⇧⌘J) or headless with `proxymaxx-cli rules
  scripting` and `proxymaxx-cli scripting on|off`.

### Breakpoint

Pause matched requests, responses, or opaque tunnels mid-flight so you can inspect, edit,
mock, resume, or abort live traffic before it continues.

- **Rules match like every other tool** — Contains, Match Wildcard, Match Regex
  (full-match) or Exact, optionally filtered by method — evaluated top to bottom with
  the first match winning. Each rule chooses whether to break on **Request**, **Response**,
  or both.
- **Request phase** pauses before dialling or relaying upstream: edit the method, URL,
  headers or body and click **Execute**, switch to **Mock Response** to answer the client
  immediately without touching the origin, or **Abort** to reject the exchange.
- **Response phase** holds the complete upstream response before the client sees it: edit
  the status code, headers or body — `Content-Length` is reframed automatically — or
  **Abort** to drop it.
- **Covers every transport surface:** HTTP/1.1 (`HTTPForwardHandler` and Reverse Proxy),
  decoded HTTP/2 tunnels (`HTTP2FrameRelay` / `HTTP2DecodeRelay`), the direct HTTP/2
  client leg (`HTTP2ProxyHandler`), and opaque pass-through tunnels
  (`TunnelRelayHandler`). Pausing one HTTP/2 stream leaves other multiplexed streams on
  the same connection flowing.
- **Held exchanges UI and banner:** whenever exchanges are paused, a banner in the main
  window shows the count with one-click **Inspect…**, **Resume All**, and **Abort All**
  controls, alongside the **Breakpoint** window (⇧⌘I) with **Held** and **Rules** tabs.
  Stopping the proxy aborts any held exchanges cleanly.
- Managed headless with `proxymaxx-cli rules breakpoint`, `proxymaxx-cli breakpoint
  on|off`, and live pause control via `proxymaxx-cli breakpoint
  list|get|resume|respond|abort`.

### Diff

Compare two captured exchanges side by side — two flows from the session, two entries
from `.har` files, or one of each. Status, request and response headers, and bodies
line up in two columns with each side's line numbers and the changed lines tinted, so
the difference between a working response and a broken one is visible without reading
both in full.

- Open it from the **Diff** button, ⇧⌘D, or a row's **Compare with…** menu, which puts
  that row on the left and asks only for the other side.
- Bodies render exactly as the inspector renders them, so a JSON body is compared
  pretty-printed and a form body as `name = value` pairs; a body too large to render is
  truncated at the same cap.
- Binary bodies compare by size and byte equality; a body present on only one side says
  so rather than showing a misleading empty column.
- The comparison is the same engine the CLI runs: `proxymaxx-cli flows diff <id-a>
  <id-b>`, or `--file-a a.har --file-b b.har` for archives, with `--format unified`,
  `json` or `summary`. It exits non-zero when the two are identical, so
  `proxymaxx-cli flows diff a b || echo "no change"` reads naturally.

### Certificates and system proxy

- One-click certificate install into the user trust domain, and CA export.
- System proxy enable and disable for all network services.
- No administrator password and no privileged helper: see
  [Privileged operations](#privileged-operations-ca-trust-system-proxy) for why.

### Mobile and browser support

- A **SOCKS5 listener on `127.0.0.1:8989`** for clients that will not use the system proxy.
  The bundled [Android tunnel](Android/README.md) reaches the proxy this way. The port can be
  changed in Settings; if it is taken, the listener picks the next free one and says so.
- A **Chromium browser companion** ([Browser/README.md](Browser/README.md)): an extension that
  points a browser at the proxy through `chrome.proxy`, including when a policy, another
  extension or a command-line flag is overriding the system proxy, and then names which of
  the usual blockers (CA trust, loopback, HTTP/3, a foreign proxy owner) is still in the way.

  <table>
  <tr>
  <td width="50%"><img src="docs/screenshots/browser-chrome-disconnected.png" width="320" alt="The extension popup with capture off: the browser resolves proxies directly, and the proxy setting belongs to no one"></td>
  <td width="50%"><img src="docs/screenshots/browser-chrome-connected.png" width="320" alt="The extension popup with capture on: the browser sends HTTP and HTTPS to 127.0.0.1:9091, and each remaining state is named: applied, trusted, handled, bypassed, not ours, by design"></td>
  </tr>
  </table>

- **Android setup, one click**: install the CA as a system certificate, set the device's
  proxy, and install and launch the [tunnel app](docs/android.md). Works on Google APIs
  emulators through `adb root`, and on Google Play AVDs through a bundled, consent-based
  [Magisk route](Resources/android/README.md). The
  [device guide](docs/android.md) covers physical phones.

![The Android Emulator Setup Guide, with the target device, proxy address and the Magisk option for Google Play AVDs](docs/screenshots/mac-app-android-emulator-setup-guide-in-one-click.png)

  <table>
  <tr>
  <td width="50%"><img src="docs/screenshots/android-disconnected.png" width="320" alt="The Android tunnel app before connecting: the Connect button is the screen's only action, and the proxy is editable"></td>
  <td width="50%"><img src="docs/screenshots/android-connected.png" width="320" alt="The Android tunnel app while connected: the session is up, and the proxy locks to 10.0.2.2 HTTP 9091 until you disconnect"></td>
  </tr>
  </table>

### Upstream SOCKS5

Send every origin connection through another SOCKS5 proxy — a corporate egress, a test
double, or a second ProxyMaxx — while this proxy still terminates TLS and captures flows.

- Dial-only: the hop carries raw bytes, so TLS still runs end to end and the flow is
  captured exactly as if the origin were local.
- The hop resolves the destination name, so no DNS lookup of the target leaves this Mac.
- Applies to every dial the engine makes: HTTP/1.1 forwarding, the HTTP/2 client leg,
  h2c tunnels, the ALPN probe, and a Map Remote remap.
- Set it in **Settings → Proxy → Upstream SOCKS5**, or headless with
  `proxymaxx-cli serve --upstream-socks 10.0.0.5:1080`. A port in use is reported, and a
  hop that refuses fails the request with a 502 rather than hanging it.

### Automation

- A headless **CLI** that drives the same engine and rules, for scripts and AI agents. See
  [Command line](#command-line) and [cli/README.md](cli/README.md).
- An **MCP server** (`proxymaxx-cli mcp`) speaking Model Context Protocol (JSON-RPC 2.0 over
  stdio), exposing proxy lifecycle (`proxy_status`, `proxy_start`, `proxy_stop`,
  `system_proxy`, `proxy_host`), traffic inspection & diff (`flows_list`, `flows_diff`,
  `clear_session`), ad-hoc requests (`compose_send`, `compose_saved`), live rule &
  breakpoint control (`rules_manage`, `breakpoint_control`), live WebSocket pushes
  (`websocket_control`), bundles and schemas
  (`bundle_manage`, `protobuf_schemas`, `rule_import_har`, `config_transfer`), certificate
  & Android setup (`cert_manage`, `android_manage`), diagnostics (`proxy_info`), and
  read-only resources (`proxymaxx://status`, `proxymaxx://version`, `proxymaxx://paths`,
  `proxymaxx://template/http-response`).

  ```json
  {
    "mcpServers": {
      "proxymaxx": {
        "command": "/Applications/ProxyMaxx.app/Contents/Resources/proxymaxx-cli",
        "args": ["mcp"]
      }
    }
  }
  ```

- Verified end to end by integration tests that drive the proxy with real `curl`.

## Quick start

1. Launch the app and press **Start**.
2. Open **Certificates** and click **Install & Trust Certificate**. No password is needed:
   the certificate goes into the user trust domain.
3. Either toggle **System Proxy**, which applies to every network service, or point a client
   at the proxy directly:

   ```sh
   curl --proxy http://127.0.0.1:9090 http://example.com/
   curl --proxy http://127.0.0.1:9090 --cacert <exported-ca>.crt https://example.com/
   ```

4. Traffic appears in the table; choose an app in the sidebar to narrow to that process, then
   select a row to inspect it.
5. Add hosts to **SSL Proxying → Exclude** to leave their TLS untouched.
6. Open **Local Override** (Cmd+L) to answer matched URLs from a local file or directory.
   Add a rule, set its URL and matching style, then pick the file or directory under
   **Mock response**. Export selected rules or all rules as a ZIP to share a test setup;
   **Import ZIP…** previews a collection before adding it. Activate it from **Imported Bundles**.

The app's menu holds the rest: **Command Line Tool…**, **Install Browser Extension…**,
**Open Android Emulator Guide** and **Open Android Device Guide**.

## Command line

`serve` starts the proxy, `flows` reads the captured session with the same filters as the
window, and `stop` shuts it down:

```sh
Scripts/build-cli.sh                            # -> Resources/proxymaxx-cli
proxymaxx-cli serve --detach --port 9090         # fire-and-forget; returns at once
proxymaxx-cli flows --host api.example.com --method POST
proxymaxx-cli flows diff <id-a> <id-b> --format unified   # compare two captures
proxymaxx-cli compose --url https://httpbin.org/get       # send one request
proxymaxx-cli mcp                                        # stdio JSON-RPC 2.0 MCP server
proxymaxx-cli stop
```

`Scripts/bundle-app.sh` rebuilds and copies the binary into the bundle, so after installing
the app the same tool runs from `ProxyMaxx.app/Contents/Resources/proxymaxx-cli` without the
checkout. The app's **ProxyMaxx → Command Line Tool…** sheet shows that path with **Copy path**
and **Reveal**. Select **This session only**, then **Open Terminal**, for a window that can
run `proxymaxx-cli` without touching your profile. Select **Every terminal**, then **Add to
PATH**, to update your shell profile directly. The sheet shows the profile's PATH status,
offers a copyable manual command, and can **Remove from PATH** without deleting unrelated
profile entries. **Prefer to do it yourself?** starts collapsed; click anywhere on its row
to show or hide the manual command. Open a new Terminal tab and run `which proxymaxx-cli`
to verify which copy the shell finds. From a shell, scripts and AI agents can run:

```sh
/Applications/ProxyMaxx.app/Contents/Resources/proxymaxx-cli export
```

See [cli/README.md](cli/README.md) for the full surface.

![The ProxyMaxx window attached to a CLI-hosted engine on 127.0.0.1:9090, with a banner naming the proxymaxx-cli process and its pid](docs/screenshots/mac-app-proxy-served-on-cli.png)

## Build and run

```sh
swift build                       # compile everything
swift test                        # unit and end-to-end proxy tests
Scripts/bundle-app.sh             # produce dist/ProxyMaxx.app
open "dist/ProxyMaxx.app"
```

`Scripts/bundle-app.sh` builds the companions before it packages them: the CLI, the browser
extension, and, when asked, the Android tunnel. Their staged copies under `Resources/` are
gitignored, so a stale artefact cannot be bundled by accident. The tunnel is opt-in because
its Gradle build needs a JDK and the Android SDK, and a release bundle fails outright when it
is missing.

A non-release bundle carries the identifier `com.proxymaxx.app.dev`, so a local build keeps
its own settings instead of sharing the installed release's `UserDefaults` domain. Only
`release` bundles keep `com.proxymaxx.app`, which is what the cask and the update check look
for.

Every shipped binary — the app, the CLI, and the browser host — is a universal arm64+x86_64
build, so the same DMG runs on Apple silicon and Intel Macs. `Scripts/bundle-app.sh` links
both slices and fails if one is missing; `swift build` and `Scripts/run.sh` stay single-arch
for the machine you are on.

```sh
Scripts/bundle-app.sh release --with-android-vpn   # local release bundle
Scripts/build-all.sh release                       # the same thing, for CI
```

During development, use `Scripts/run.sh` rather than `swift run`: SwiftUI reads
`Localizable.strings` from the app bundle, and an unbundled binary has no `.lproj` folder, so
it shows the symbolic keys instead of English. The runner copies the localizations beside the
binary first.

```sh
Scripts/run.sh                                    # opens the window
Scripts/run.sh debug --autostart --port 9090      # start listening immediately
```

### Releases

Pushing a `vX.Y.Z` tag runs [`.github/workflows/release.yml`](.github/workflows/release.yml),
which builds the bundle on macOS and publishes `ProxyMaxx-vX.Y.Z.dmg`. The Android tunnel
travels inside the app, so it is not a separate download; it is signed from the
`KEYSTORE_BASE64`, `STORE_PASSWORD`, `KEY_ALIAS` and `KEY_PASSWORD` repository secrets.
Without them the run still succeeds, with an unsigned tunnel that installs on an emulator
only. The same workflow renders `Scripts/homebrew/proxymaxx.rb` and pushes it to the tap,
which needs `TAP_GITHUB_TOKEN` because `GITHUB_TOKEN` cannot write to another repository.
Optional error reporting reads its public DSN from the `SENTRY_DSN` repository secret and
embeds it in the bundle; without the secret the build simply has no reporting endpoint.
Events are tagged with a Sentry environment: `production` for release bundles, `development`
for local debug builds. Crash reports are only readable when Sentry has the matching `dSYM`s,
so the release build compiles with debug info and the workflow uploads every dSYM to the
project named by the same DSN, authenticating with `SENTRY_AUTH_TOKEN`. That token is a real
credential, unlike the DSN: it is used only by the upload step and never reaches the bundle.

The tap lives at [AgiMaulana/homebrew-proxymaxx](https://github.com/AgiMaulana/homebrew-proxymaxx).
Its `Casks/proxymaxx.rb` is generated: edit
[`Scripts/homebrew/proxymaxx.rb`](Scripts/homebrew/proxymaxx.rb) instead.

To build a signed tunnel locally, keep the keystore out of the checkout and point the build
at it. `STORE_FILE` is the path Gradle reads; the three credentials stay in the environment:

```sh
STORE_FILE=/path/to/release.jks STORE_PASSWORD=... KEY_ALIAS=... KEY_PASSWORD=... \
  Scripts/build-all.sh release
```

### Localization

The UI is localized with Apple's standard `Localizable.strings`. English is the source
language and lives in [`Resources/en.lproj/Localizable.strings`](Resources/en.lproj/Localizable.strings).
The keys are short, stable identifiers (`main.systemProxy`, `inspector.responseHeaders`), and
the English copy is the value. Code that builds text at runtime passes an English default, so
tests and command-line paths still read in English when no bundle is present.

To add a language, copy that file to `Resources/<language>.lproj/Localizable.strings`,
translate the values (keep the keys and any `%@` or `%lld` placeholders), and rebuild with
`Scripts/bundle-app.sh`. The bundler copies every `Resources/*.lproj` directory it finds.
Activity-log lines and Android installer output stay in English because they are diagnostics,
not UI copy.

### Privacy and crash reporting

`LogKit` writes detailed logs locally and always works. Optional remote error reporting uses
Sentry, is **off by default**, and only starts after the user enables it — either from the
first-launch balloon in the bottom-right corner or in **Settings → Privacy & Diagnostics**.
Events pass through a centralized sanitizer; intercepted
traffic, headers, cookies, credentials, request URLs and log files are never sent. Two Sentry
environments keep the data apart: `development` for debug builds and `production` for release
bundles. See the [privacy and diagnostics page](https://agimaulana.github.io/ProxyMaxx/docs/privacy.html)
for the full collection policy, the excluded data, and Sentry's retention terms.

## Privileged operations (CA trust, system proxy)

**Neither operation needs administrator rights, a password, or a privileged helper.**
Nothing is installed outside `~/Library`. Just click **Certificates → Install & Trust
Certificate**.

![The Certificates pane in ProxyMaxx, with Install & Trust Certificate, the ProxyMaxx Root CA and the manual curl setup](docs/screenshots/mac-app-certificates-pane-install-and-trust-cert.png)

Why that works, and why the obvious approaches do not:

- Trust settings live in two domains with different rules:
  ```
  com.apple.trust-settings.admin  ->  [entitled, authenticate-admin]
  com.apple.trust-settings.user   ->  [entitled-session-owner-or-authenticate-session-owner]
  ```
  The admin domain needs an Apple-private entitlement or an interactive admin
  authentication. Being root satisfies neither, which is why a root daemon attempting it
  reports `The authorization was denied since no user interaction was possible`. A privileged
  helper is therefore useless for certificate trust, and ProxyMaxx does not install one.
- The user domain needs only the logged-in owner, so the app writes it directly.
- `networksetup -setwebproxy` likewise applies as the logged-in user.

The app runs `security add-trusted-cert -r trustRoot -k <user keychain>` directly, with no
helper and no elevated prompt.

Two deliberate choices in how trust is applied:

- Trust is scoped with `-p ssl -p basic` rather than granted to every policy.
- Certificates are deleted by listing SHA-1 hashes and deleting each in Swift, rather than
  piping through `awk` or `sh`, so a common name can never reach a shell.

An optional **Certificates → Authorise certificate changes with Touch ID** adds a biometric
confirmation. It is a convenience, not a gate: no authorization is actually required.

If a locked-down configuration refuses, the app escalates to a single authorised prompt
rather than failing.

## Safety around the system proxy

Turning the system proxy on redirects all HTTP/HTTPS traffic on the machine here, so the two
ways that can go wrong are handled explicitly:

- **The root certificate must be trusted first.** Enabling the system proxy is refused until
  the CA is installed; otherwise every HTTPS client rejects the intercepted certificate
  (`CERTIFICATE_UNKNOWN`) and networking appears broken.
- **The setting is put back on exit.** Quitting restores the previous system proxy, instantly
  and silently, including on Cmd+Q.
- **Leftovers are detected and repairable.** If a previous run was killed without shutting
  down, the app notices the stale setting on launch and offers a one-click **Restore**.
- **Port conflicts are reported.** If something else already listens on the port, for example
  a previous ProxyMaxx run on 9090, the app says so instead of half-binding on top of it.
  Change the port in **Settings**.

![ProxyMaxx refusing to enable the System Proxy, with a banner naming the untrusted root certificate and an Open Certificates button](docs/screenshots/mac-app-failed-enable-system-proxy.png)

If networking is still broken after a crash, clear it from a terminal:

```sh
sudo networksetup -setwebproxystate "Wi-Fi" off
sudo networksetup -setsecurewebproxystate "Wi-Fi" off
```

## Architecture

```
Sources/
  FlowKit       Flow and HTTP models, MIME parsing, body formatting, FlowStore, FlowDiff
  ClientKit     Per-connection process attribution, app identity and icon lookup
  CertKit       Root CA and per-host leaf generation, caching, on-disk storage
  RuleKit       Wildcard matching, MatchingRule, SSLProxyingPolicy, Map Local and Map Remote
                rules, Allow/Block rules, Reverse Proxy entries, Network Throttling
                rules, Scripting rules, Breakpoint rules, RuleStore
  ProxyKit      NIO proxy engine: CONNECT, TLS MITM, opaque relay, HTTP/2 decode, flow
                recording, JavaScriptCore scripting runtime, Breakpoint pause/resume
                controller
  SystemKit     networksetup system proxy, certificate trust, the browser bridge
  CodeGenKit    request code generation (Copy as cURL)
  MCPKit        stdio JSON-RPC 2.0 MCP server wrapping the headless CLI surface
  Branding      the app icon and accent
  BrowserHost   the browser companion's native messaging host
  ProxyMaxxApp  SwiftUI app
cli/            proxymaxx-cli, the headless front-end
Android/        the tunnel app
Browser/        the Chromium extension
Tests/
  CertKitTests      certificate chain validated with SecTrust
  CodeGenKitTests   cURL generation
  FlowKitTests      flow models and formatting
  ClientKitTests    socket ownership matching and app identity
  RuleKitTests      matching rules, Map Local resolution, registry and IPC, session log
  ProxyKitTests     end-to-end MITM, HTTP/2 decode, h2c tunnels, opaque tunnel, plain HTTP,
                    Map Local, Reverse Proxy and WebSocket, driven with real curl and h2 clients
  SystemKitTests    the Android installer, browser bridge and CLI companion
  MCPKitTests       JSON-RPC 2.0 framing, MCP handshake, schema/tool dispatch, and pipe runner
```

### How the MITM works

On `CONNECT host:port` the proxy acknowledges the tunnel, then, for hosts the SSL Proxying
policy says to decrypt, inserts a TLS server handler carrying a leaf certificate for `host`
at the head of the connection pipeline and switches into tunnel mode. That certificate is
signed by the local root CA, which the user has trusted, so the client completes its
handshake with the proxy. The proxy then opens its own TLS connection upstream and relays the
decrypted request and response, recording both as a `Flow`.

Two NIO details this design depends on, both covered by tests:

- `HTTPRequestDecoder` and `HTTPResponseDecoder` are write-observing codecs, so they sit
  after their encoder in pipeline order.
- NIO's decoder stops parsing permanently after a `CONNECT`, because it is treated as an
  upgrade, so the codec is replaced while the tunnel handler is retained.

## Contributing

Issues and pull requests are welcome. Run `swift test` before sending a change; it includes
the end-to-end tests that drive the proxy with real `curl`.

## Licence

MIT. See [LICENSE](LICENSE).
