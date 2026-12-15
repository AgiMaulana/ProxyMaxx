# proxymaxx-cli

The shell front-end of ProxyMaxx. It drives the same proxy, the same rules and the same
captured traffic as the Mac app, so an AI agent can work from a terminal while a person watches
in the window.

The app and this CLI are one tool with two ways to drive it. They share these files under
`~/Library/Application Support/ProxyMaxx/`:

- `rules.json` holds the Map Local and SSL Proxying rules.
- `proxy-registry.json` names the process that currently runs the engine.
- `ipc/` carries live commands, and `ipc/flows/` carries captured flows between the two
  front-ends.
- `session.ndjson` is the append-only record of the current session: one JSON flow per line,
  written by whoever hosts the engine, never deleted by a reader. `proxymaxx-cli flows` reads
  it, so capture outlives the process that produced it.
- `browser-bridge.json` tells the browser companion which port the engine listens on. Whichever
  side owns the engine publishes it, so the extension follows a CLI-run proxy exactly as it
  follows the app's.

Only one process runs the engine at a time. Whichever starts first becomes the host and records
itself in the registry; the other attaches to it. Attaching is not a degraded mode: the host
publishes every captured flow into `ipc/flows/`, so the app shows CLI traffic live and the CLI
reads app traffic the same way. "Host here instead" in the app (or `proxymaxx-cli serve` when
the app is idle) just moves the engine role, it does not change what either side can see.

## Build

```sh
swift build --product proxymaxx-cli
# binary: the path from `swift build --show-bin-path`
# or: Scripts/build-cli.sh  ->  Resources/proxymaxx-cli
```

`Scripts/bundle-app.sh` copies that artifact into the app, so an installed copy runs from
inside the bundle:

```sh
/Applications/ProxyMaxx.app/Contents/Resources/proxymaxx-cli status
```

The source checkout is not needed at that point: the bundled binary is the same one the build
just produced. In the app, **ProxyMaxx → Command Line Tool…** shows that path with **Copy
Path**, **Open in Finder**, and two buttons: **Open in Terminal** opens a window that can run
the tool right away without changing your profile, and **Export Permanently** writes the
profile block described below.

## Install on PATH

`proxymaxx-cli export` makes the bundled binary callable from any terminal. It performs the
same profile update as **Every terminal → Add to PATH** in the app's Command Line Tool sheet,
and works from scripts and AI agents without a window to click:

```sh
/Applications/ProxyMaxx.app/Contents/Resources/proxymaxx-cli export
```

It adds the folder that holds the binary — `Contents/Resources`, not the binary itself — to
`PATH`. The command appends a marked block to the profile for your shell (`~/.zshrc`,
`~/.bash_profile`, or `~/.config/fish/config.fish`), so every new terminal finds the tool.
Repeat runs rewrite the block instead of duplicating it, and `--remove` deletes it.

A child process cannot change the environment of the shell that launched it, so the terminal
you are already in needs one more step. Press ⌘T for a new tab, or run:

```sh
source ~/.zshrc
```

Verify the shell can find the tool with `which proxymaxx-cli`. The path it prints identifies
the copy that will run. The app's sheet includes a button to copy this verification command.

For a one-off without touching `PATH`, print the line and evaluate it in place:

```sh
eval "$(/Applications/ProxyMaxx.app/Contents/Resources/proxymaxx-cli export --print)"
```

Flags: `--print` prints the export line and writes nothing, `--remove` deletes the marked
block, `--shell zsh|bash|fish` overrides detection from `$SHELL`, and `--profile PATH` writes
to a specific file.

## Commands

```sh
proxymaxx-cli serve  [--port N] [--socks-port N] [--rules PATH] [--flow-mode summary|full]
                     [--upstream-socks HOST[:PORT]]
                     [--http2 | --no-http2] [--client-h2 | --no-client-h2]
                     [--out PATH] [--detach]
proxymaxx-cli stop   [--force]
proxymaxx-cli flows  [--filter TEXT] [--method M] [--errors-only] [--host H] [--app A]
                     [--pinned] [--saved] [--since 30s|5m|2h|1d] [--limit N]
                     [--flow-mode summary|full] [--out PATH] [--follow] [--text]
                     [--fail-on-match] [--format har [--output PATH]]
proxymaxx-cli compose --url URL [-H "Name: value"]... [--method M]
                     [--body TEXT | --body-file PATH] [--via-proxy] [--port N]
                     [--timeout SECONDS] [--format text|json|full]
proxymaxx-cli compose --saved NAME [route and format flags as above]
proxymaxx-cli compose list [--json]
proxymaxx-cli compose save --name NAME --url URL [-H …] [--method] [--body|--body-file]
proxymaxx-cli compose delete --name NAME
proxymaxx-cli status
proxymaxx-cli mcp    [--rules PATH] [--out PATH]
proxymaxx-cli version [--short] [--json]
proxymaxx-cli proxy on | off | status
proxymaxx-cli proxy-host
proxymaxx-cli maplocal on | off
proxymaxx-cli clear-session
proxymaxx-cli export [--print] [--shell zsh|bash|fish] [--profile PATH] [--remove]
proxymaxx-cli paths
```

`serve` runs the engine headless. It refuses to start when an engine is already up (exit code
`3`) so agents can fall back to attach mode instead of fighting over the port.

HTTP/2 stream decoding is on by default (see `docs/http2.md`). `--no-http2` relays h2
tunnels verbatim and captures them as one opaque connection-level flow; `--http2` states
the choice explicitly, and the two flags are mutually exclusive. Decoding also covers
plaintext tunnels whose client speaks h2c prior knowledge (#99): a CONNECT or SOCKS5
tunnel to a cleartext h2 service is decoded per stream and tagged undecrypted — with
`--no-http2` those tunnels run verbatim with no capture at all.

`--client-h2` (mutually exclusive with `--no-client-h2`) serves HTTP/2 to clients that
connect to the listener itself speaking the h2c prior-knowledge preface (#98): the proxy
acts as an H2 server on the direct leg, with `:authority` routing, per-stream upstream
forwarding, Map Local, and CONNECT over h2. It is off by default — no client is known to
refuse HTTP/1.1 toward proxies — and HTTP/1.1 stays the per-connection fallback either
way: the listener sniffs the connection preface, and a client that does not send it keeps
the HTTP/1.1 path untouched.

`serve --detach` starts the engine in the background and returns immediately (exit `0`, with a
status object on stdout): the fire-and-forget form for an agent, without a second verb that
starts the engine. Every other flag is inherited by the background process, and its stdout
stream is discarded, so flows go to the session log instead. Diagnostics land in `serve.log`
beside it. `proxymaxx-cli stop` stops whichever process owns the engine, CLI or app, and is
idempotent: stopping when nothing runs still succeeds. If a run was killed before it could
clean up, `stop` also repairs the macOS system proxy: a leftover `proxy-registry.json` whose
dead writer's `httpPort` is still the system proxy target is proof enough to turn it off, so a
SIGKILL no longer leaves networking pointed at a dead engine.

`flows` reads the session log and prints one flow per line, narrowed exactly like the app's
filter bar. `--http2` keeps only the flows that spoke HTTP/2 — intercepted tunnels, the direct
client leg, and cleartext h2c tunnels all share the tag — and every line carries the version
(`httpVersion` on the NDJSON object; a compact `h2`/`h1` beside the status on `--text`).
`--follow` tails new flows until interrupted or the engine stops; `--text` prints a
human line instead of the NDJSON object `serve` streams. A flow is printed once, when it
closes: the log holds every snapshot the engine emits (request, response head, throttled body,
completion), and `--follow` waits for the closing one so the line carries its body and
duration, exactly as `flows` would print it afterwards. A flow still open when the engine stops
is printed from its latest snapshot. The filter flags map one-to-one onto the app's menu:

| App filter | Flag |
|------------|------|
| Filter text | `--filter TEXT` (matches url, host, method, status) |
| Method | `--method GET|POST|...` |
| Errors only | `--errors-only` |
| Domain | `--host api.example.com` |
| App | `--app com.example.app` (bundle ID, app name or executable path) |
| Pinned | `--pinned` |
| Saved | `--saved` |

`--host`, `--app`, `--pinned` and `--saved` all describe one sidebar choice, so at most one
may be given. `--since` takes a duration or seconds; `--limit` keeps the newest N flows, and
with `--follow` it stops after N flows.

`--format har` writes the selected flows as one HTTP Archive (HAR 1.2) instead of NDJSON, to
stdout by default or to `--output PATH`. The same filter flags apply, so a capture can be
narrowed to one host or one app before it is exported. It is a document rather than a stream,
so it cannot be combined with `--follow` or `--text`.

```sh
proxymaxx-cli flows --host api.example.com --format har --output api.har
```

Bodies are written decoded, with `Content-Encoding`, `Transfer-Encoding` and `Content-Length`
dropped from the copied headers when the body was inflated — the same shape `rule import-har`
expects — so an exported archive imports back as the equivalent Map Local rules. A body that
is not valid UTF-8 is base64-encoded and marked `encoding: "base64"`; a body a flow lost to the
capture cap, a Map Local response and an open h2 connection number are called out in the
entry's `comment` rather than dropped silently. Timings use HAR's `-1` for a phase the proxy
did not observe.

Both front-ends attribute each connection to the local process that opened it, so every flow
carries the app that made the request. `clientApp` in the NDJSON line is that app's display
name. `--app` accepts its bundle identifier, its name or its executable path, and ignores
case in the name, so `--app com.example.app` and `--app "Example"` select the same flows.
Flows whose connection had no single owner, because the socket was inherited or macOS would
not describe the process, have no `clientApp` and are only reachable without `--app`.

`--fail-on-match` prints every selected flow, then exits `4` if at least one matched. No
matches exit `0`; command and input failures keep their existing exit codes. Combine it with
`--errors-only` to fail CI on HTTP 4xx/5xx responses or transport errors while retaining the
NDJSON diagnostics:

```sh
proxymaxx-cli flows --out "$LOG" --errors-only --flow-mode full --fail-on-match \
  > failing-flows.ndjson
```

`compose` sends one request and prints the exchange in the same shape `flows` emits, so an
agent parses the response with the parser it already has. No relay path exists: the request
leaves through `URLSession` and the result is an ordinary flow.

```sh
proxymaxx-cli compose --url https://api.example.com/users \
    -H "Authorization: Bearer $TOKEN" -H "Accept: application/json" \
    --method POST --body '{"name":"x"}' --format full
```

`direct` (the default) dials the origin regardless of the system proxy and the engine's
state; `--via-proxy` points at `--port`, else the running engine's port, else `9090`, so Map
Local, Map Remote, the Allow/Block lists and capture all apply. `--format full` adds headers
and a decoded body preview; `--format text` prints the one-line view. A transport failure or
an unparsable URL exits `1`, usage exits `2`.

Saved requests live in `compose.json` beside the rules file, and `save` replaces a request of
the same name instead of appending a copy:

```sh
proxymaxx-cli compose save --name "Smoke test" --url https://httpbin.org/get
proxymaxx-cli compose --saved "Smoke test" --format json
proxymaxx-cli compose list --json
proxymaxx-cli compose delete --name "Smoke test"
```

The app reads the same file when its Compose window opens, so a request saved here appears
there without a relaunch.

Rules come in two surfaces that write the same file.

The JSON surface, for a parser that already speaks the envelope:

```sh
proxymaxx-cli rules map-local    list | get <id> | create <url> | update <id> | delete <id>
                                 | enable [<id>] | disable [<id>]
proxymaxx-cli rules map-remote   <the same actions>
proxymaxx-cli rules block-list   <the same actions>
proxymaxx-cli rules allow-list   <the same actions>
proxymaxx-cli rules protobuf     <the same actions>
proxymaxx-cli rules reverse-proxy <the same actions>
proxymaxx-cli rules scripting    <the same actions>
proxymaxx-cli rules breakpoint   <the same actions>
proxymaxx-cli rules websocket    <the same actions>
proxymaxx-cli rules ssl-proxying list
    | create --list include|exclude --pattern P
    | delete --list include|exclude --pattern P
    | enable | disable
```

The short surface, for typing by hand:

```sh
proxymaxx-cli rule list [--rules PATH] [--text]
proxymaxx-cli rule add    --url PATTERN --file PATH [--method M] [--name NAME]
                          [--style contains|wildcard|regex|exact] [--host-only] [--delay SECONDS]
proxymaxx-cli rule template [--out PATH] [--force] [--print]
proxymaxx-cli rule remove  (--id UUID | --name NAME | --url PATTERN)
proxymaxx-cli rule enable  (--id UUID | --name NAME | --url PATTERN)
proxymaxx-cli rule disable (--id UUID | --name NAME | --url PATTERN)
proxymaxx-cli rule move    --id UUID --by (-1|1 ...)
proxymaxx-cli rule clear
```

### ZIP bundles

Share a self-contained collection of rules and response files with `bundle export`, then
import it on another machine or before an automated test run:

```sh
# Export all current overrides, or select rules by name, URL pattern or UUID.
proxymaxx-cli bundle export --name "Post Consultation" --output post-consultation.zip
proxymaxx-cli bundle export --include consultation,prescription --output selected.zip

# Import disabled, then activate, or import with --activate on a fresh configuration.
proxymaxx-cli bundle import post-consultation.zip
proxymaxx-cli bundle activate post-consultation
proxymaxx-cli bundle list --text
proxymaxx-cli bundle show post-consultation
proxymaxx-cli bundle export post-consultation --output edited-post-consultation.zip
proxymaxx-cli bundle deactivate post-consultation
proxymaxx-cli bundle remove post-consultation
```

Every bundle command accepts `--rules PATH`. An explicit path operates on that file;
otherwise commands use the GUI's live state when it hosts the proxy. Select imported bundles
by UUID, case-insensitive name, or an unambiguous filename-style name such as
`post-consultation` for “Post Consultation”. `list` emits NDJSON and `show` emits one JSON object.

Import defaults incoming rules to disabled and leaves existing switches alone.
`bundle import ZIP --activate` imports and activates in one transaction. Activation enables
the collection and Local Override, disabling every outside rule. Deactivation disables only
that collection's members. Removal deletes owned rules and managed response files; files
still used by ordinary overrides are kept. Editing a member does not detach it: later
exports include its current matching fields, response, and order.
Activation is rejected when a collection has no remaining rules; existing switches stay unchanged.

The ZIP contains `manifest.json` and `map-local/<rule UUID>/<response basename>`.
The manifest has `formatVersion: 1`, a bundle `id`, a `name`, and an `overrides` array using
the existing `MapLocalRule` schema. Each rule's `destination` contains a relative file or
directory path under `map-local/`. Directories include their complete contents. Full HTTP
response files retain status, headers and body; direct `FILE_URL` responses are materialized
so they no longer depend on the source machine. Import copies responses beside the rule file
under `local-override-bundles/<bundle UUID>/` and rewrites only the local destination paths.

Validation completes before configuration changes. Unsupported versions, malformed rules,
missing responses, traversal paths, symlinks, corrupt data, and duplicate bundle names,
bundle UUIDs or rule UUIDs are rejected. Re-import never silently replaces a collection;
remove it explicitly first. CLI export refuses an existing output path.
Format 1 accepts ordinary stored/deflated ZIPs, not encrypted, split or ZIP64 archives.
Limits are 10,000 entries, 512 MiB per response, 1 GiB total, and 4 MiB for the manifest.

The top-level JSON `import` and `export --output` commands below remain configuration transfers.
They contain local paths and are not portable response bundles. `export` without `--output`
is the PATH helper described above.

`rules map-local create` and `update` take the response source and its shape:

```sh
proxymaxx-cli rules map-local create 'api.example.com/v1/*' --path /tmp/stub.json
#   --kind file|directory  --delay-ms N  --name N
#   --method M  --match wildcard|regex|contains|exact
#   --include-subpaths BOOL  --enabled BOOL  --input PATH|-
```

`--input` reads the rule from stdin or a file when a shell hand-typed command is awkward.

### Protobuf

`protobuf` decodes binary bodies with the message types in your own `.desc` descriptor
sets. Without a schema a body still renders, but by field number; with one, fields, nested
messages and enums render by name.

Make a descriptor set with `protoc` and import it once:

```sh
protoc --include_imports --descriptor_set_out=schema.desc -I proto proto/user.proto
proxymaxx-cli protobuf import schema.desc
proxymaxx-cli protobuf list            # schema files and every message type they define
```

Point at which bodies decode which way. A rule matches the shared URL/method pattern and
names a message type; the request and response may differ:

```sh
proxymaxx-cli rules protobuf create 'api.example.com/users.*' --message-type demo.User
proxymaxx-cli rules protobuf create 'api.example.com/*' \
    --message-type demo.Request --response-message-type demo.Response --payload-mode delimited
```

A gRPC body is deframed automatically (`application/grpc`). A `writeDelimitedTo` stream
needs `--payload-mode delimited`. A body may also declare its own type in the header —
`application/grpc+proto; messageType=demo.User` — which needs no rule at all. A rule that
names a type no imported schema defines reports `has_schema: false`, and the body still
renders by field number.

```sh
proxymaxx-cli rules protobuf list [--enabled true|false]
proxymaxx-cli rules protobuf update <id> --message-type demo.Other
proxymaxx-cli rules protobuf delete <id>
proxymaxx-cli rules protobuf enable | disable   # the whole tool, or one rule with <id>
proxymaxx-cli protobuf delete schema.desc
```

### Map Remote

`rules map-remote` sends a matched request to another origin instead of the address its URL
names — point a production API at a local build without touching the client. It takes the
same verbs as `rules map-local` and writes the same `rules.json`.

```sh
# Send one endpoint to a local build, keeping the request's own path.
proxymaxx-cli rules map-remote create 'api.example.com/v1/*' --to http://127.0.0.1:3000 --name local-build

# A destination given field by field, with the path replaced outright.
proxymaxx-cli rules map-remote create '*/users/*' --scheme https --host staging.example.com --port 443 --path /stub --match wildcard

proxymaxx-cli rules map-remote list [--enabled true|false]
proxymaxx-cli rules map-remote update <id> --to http://127.0.0.1:8080
proxymaxx-cli rules map-remote delete <id>
proxymaxx-cli rules map-remote disable          # the whole tool
```

Fields: `--name --method --match contains|wildcard|regex|exact --include-subpaths --enabled`,
plus `--to URL` for a one-stop destination or `--scheme --host --port --path` field by
field, `--preserve-host` to keep the client's `Host`, and `--input PATH|-` as for Map
Local. A `--to` URL may carry a path. `--path` replaces the request's path; leave it unset
to keep the path and query the client asked for. The flow a remap produces carries
`remapped: true`, `remappedBy` and `remappedTo`.

### DNS Spoofing

`rules dns-spoofing` sends a matched host name's dial to another address without changing
the client's URL, the `Host` header or TLS SNI. A spoofed HTTPS request still verifies
against the local CA, because only the address the proxy connects to changes.

```sh
proxymaxx-cli rules dns-spoofing create 'api.example.com' --to 127.0.0.1 --name local-api
proxymaxx-cli rules dns-spoofing create '*.example.test' --to 10.0.0.5 --match wildcard

proxymaxx-cli rules dns-spoofing list [--enabled true|false]
proxymaxx-cli rules dns-spoofing update <id> --to 10.0.0.6
proxymaxx-cli rules dns-spoofing delete <id>
proxymaxx-cli rules dns-spoofing disable          # the whole tool
proxymaxx-cli dns-spoofing on | off
```

Fields: `--name --match contains|wildcard|regex|exact --enabled`, plus `--to ADDR` (or
`--target`) naming an IPv4/IPv6 literal or another host. Only the address changes; the port
is the request's own. A positional host names the pattern. The flow a spoof produces keeps
the client's URL and carries `dnsSpoofed: true`, `dnsSpoofedBy` and `dnsSpoofedTo`.

### Network Throttling

`rules throttling` slows matched traffic to a simulated link — a download rate, an upload
rate and a latency. It takes the same verbs as `rules map-local` and writes the same
`rules.json`. Throttling shapes how fast a forwarded exchange moves; it never decides
whether the request is sent, so Map Local, Map Remote and the Allow/Block lists still
apply. The shipped CLI's `network-condition` name reaches the same tool.

```sh
# A CDN pushed through a slow 3G link.
proxymaxx-cli rules throttling create 'cdn.example.com/*' --download-kbps 400 --upload-kbps 400 --latency 2000

# Slow uploads only, on every request to one host.
proxymaxx-cli rules throttling create 'uploads.example.com/*' --upload-kbps 200 --name slow-uploads

proxymaxx-cli rules throttling list [--enabled true|false]
proxymaxx-cli rules throttling update <id> --download-kbps 2000 --latency 150
proxymaxx-cli rules throttling delete <id>
proxymaxx-cli rules throttling disable          # the whole tool
proxymaxx-cli throttling off                    # the master switch, as its own command
```

Fields: `--download-kbps --upload-kbps` (empty or 0 = no limit for that direction),
`--latency` (milliseconds added before the first byte), plus the shared `--name --method
--match contains|wildcard|regex|exact --include-subpaths --enabled` and `--input PATH|-`.
The JSON form (`list`, `get`) reports rates as bytes per second
(`download_bytes_per_second`, `upload_bytes_per_second`, `latency_ms`) beside a
human-readable `summary`.

### Scripting

`rules scripting` runs JavaScript over matched requests and responses. Rules match like
every other tool (URL pattern, style, optional method), and the first match wins. The
request script runs before the request is dialled; the response script runs on the
response that came back.

```sh
cat > /tmp/add-header.js <<'EOF'
request.headers.push({ name: "X-ProxyMaxx", value: "on" });
EOF

cat > /tmp/stub-body.js <<'EOF'
response.status = 200;
response.headers.push({ name: "Content-Type", value: "application/json" });
response.body = JSON.stringify({ stubbed: true });
EOF

proxymaxx-cli rules scripting create 'api.example.com/v1/*' \
  --request-file /tmp/add-header.js --response-file /tmp/stub-body.js --name local-stub
proxymaxx-cli rules scripting list
proxymaxx-cli rules scripting disable            # the whole tool
proxymaxx-cli scripting on                       # turn it back on
```

Globals in scope:

- `request` — `{ method, scheme, host, port, path, httpVersion, headers, body }`, where
  `headers` is an array of `{ name, value }`. Mutate any field; the edited request is the
  one that is dialled. Assign `response` to answer the request here instead of dialling.
- `response` — `{ status, httpVersion, headers, body }`. Mutate it; the edited response is
  what the client receives, reframed with a `Content-Length` that matches the new body.
- `console.log` / `info` / `warn` / `error` write to the engine's diagnostics.

A body that is not UTF-8 crosses as `bodyBase64` instead of `body`. A script is bounded
by an execution-time limit, and a throw or a timeout is reported as a diagnostic while the
exchange is forwarded unchanged — a broken script never breaks the traffic it inspects.

The flow a script touches carries `scriptedBy`. A request rewrite applies to HTTP/1.1
traffic; on a decoded HTTP/2 stream the original HEADERS block cannot be re-encoded from
here, so a rewrite is reported and the request is forwarded unchanged, while a response
script and a scripted answer work on both.

### WebSocket frames

A `101 Switching Protocols` hands the connection to a raw relay, so every frame that
crosses it is recorded on the upgrade flow. `ws` addresses a live connection by that
flow's id — the only handle that identifies it.

```sh
proxymaxx-cli ws list
proxymaxx-cli ws push <flow-id> --direction server --opcode text --body '{"event":"ready"}'
proxymaxx-cli ws push <flow-id> --direction client --opcode binary --body-file frame.bin
proxymaxx-cli ws push <flow-id> --direction server --opcode ping --body ''
```

`--direction server` writes toward the client (a server push), `--direction client` toward
the origin. The relay frames the push itself, so a client-bound frame is masked and a
server-bound one is not (RFC 6455 §5.3). Exactly one payload source: `--body` (UTF-8),
`--body-file` (any bytes) or `--base64`. The push is recorded on the flow as **injected**,
and HAR export keeps that marker. Pushing into a connection that already closed fails with
a reason rather than writing to a stale socket. A running engine is required — the app or
`proxymaxx-cli serve`.

### WebSocket rules

`rules websocket` runs JavaScript over the frames of a connection whose handshake matched.
Rules match like every other tool (URL pattern, style, optional method) and the first match
wins. A rule also picks a side and an opcode; the connection is only put on the inspecting
path while at least one rule matches it, so every other socket stays the verbatim relay.

```sh
cat > /tmp/stub.js <<'EOF'
if (frame.opcode !== "text") return {};                 // forward unchanged
if (frame.payload.startsWith("auth:")) return { forward: false };
return { payload: frame.payload.toUpperCase() };
EOF

proxymaxx-cli rules websocket create 'chat.example.com/socket' \
  --direction server --opcode text --script-file /tmp/stub.js --name stub-frames
proxymaxx-cli rules websocket list
proxymaxx-cli rules websocket disable            # the whole tool
proxymaxx-cli websocket on                       # turn it back on
```

Fields: `--direction both|client|server`, `--opcode text|binary` (empty matches both), plus
the shared `--name --method --match contains|wildcard|regex|exact --include-subpaths
--enabled` and `--input PATH|-`. The script travels as `--script-file PATH|-` or inline
`--script BODY`.

`frame` in scope:

- `direction` — `clientToServer` or `serverToClient`.
- `opcode` — `text` or `binary`; control frames are never scripted.
- `payload` — the message as text, or `null` for binary (then read `payloadBase64`).
- `isFinal`, `connectionID`, `flowID`.
- `console.log` / `info` / `warn` / `error` write to the engine's diagnostics.

Return nothing (or `{}`) to forward the message unchanged, `{ forward: false }` to drop it
and keep the connection open, `{ payload: "…" }` to rewrite it, or
`{ send: { opcode: "text", payload: "…" } }` to write an extra frame first. An unknown key,
a throw, or a run past the execution-time limit is reported and the frame is forwarded
unchanged. Fragments arrive assembled as one message and are written back as one frame; on
a `permessage-deflate` connection a rewrite is re-emitted as DEFLATE stored blocks so the
peer's inflate window stays in step. The frame a rule touched carries `scriptedBy`, and a
dropped one carries `isDropped`, on the upgrade flow.

### Allow and Block lists
`rules block-list` and `rules allow-list` take the same verbs as `rules map-local` and
write the same `rules.json`, so a `serve` watcher reloads them live. A block match is
refused with the rule's status and body instead of being forwarded; an allow match is
checked first and exempts the request from every block rule.

```sh
proxymaxx-cli rules block-list create '*/analytics/*' --match wildcard --name analytics
proxymaxx-cli rules block-list create 'api.example.com/v1/admin/*' --method POST --status 451
proxymaxx-cli rules allow-list create '*/analytics/health' --name health-check

# The same rule verbs, including an id to flip one rule instead of the whole tool:
proxymaxx-cli rules block-list list [--enabled true|false]
proxymaxx-cli rules block-list get <id>
proxymaxx-cli rules block-list update <id> [--body TEXT] [--status N]
proxymaxx-cli rules block-list delete <id>
proxymaxx-cli rules block-list disable          # the whole tool
```

Fields: `--name --method --match contains|wildcard|regex|exact --include-subpaths
--status --body --enabled`, plus `--input PATH|-` as for Map Local. `--status` and
`--body` only matter on the block list; an allow rule never answers anything. The flow a
refusal produces carries `blocked: true` and `blockedBy`, which `flows` prints and a HAR
export records in the entry's comment.

Certificates and transfer:

```sh
proxymaxx-cli cert status | install | uninstall | export --out PATH
proxymaxx-cli android devices
proxymaxx-cli android install [--serial S] [--mode auto|google-apis|play-magisk|manual]
                              [--magisk] [--no-magisk] [--certificate-only]
                              [--include-physical]
proxymaxx-cli android status  [--serial S]
proxymaxx-cli android revert  [--serial S] [--magisk|--no-magisk] [--include-physical]
proxymaxx-cli export --output PATH [--mode all|enabledRules]
proxymaxx-cli import --input  PATH [--mode append|override]
```

Short options (`-o`, `-i`, `-m`) work alongside the long ones.

## Android setup

`android install` is the CLI form of the app's one-click emulator guide: it installs the
root CA as a system certificate, configures interception, and installs and launches the
tunnel app. It runs the same bundled installer script with the same arguments, so a device
prepared here is indistinguishable from one prepared in the window. `prepare` is the same
command.

```sh
# From a clean state: one command starts the engine if none runs, then sets up the device.
proxymaxx-cli android install --serial emulator-5554

# A Google Play AVD needs Magisk consent on the command line; the GUI toggle is not read.
proxymaxx-cli android install --serial emulator-5554 --magisk

# After a reboot the system CA is gone; reinstall only the certificate.
proxymaxx-cli android install --serial emulator-5554 --magisk --certificate-only

# Is the CA trusted, is the proxy set, is the tunnel installed? Read-only.
proxymaxx-cli android status --serial emulator-5554

# Undo: clear the proxy, remove the certificate and tunnel, restore a Magisk AVD.
proxymaxx-cli android revert --serial emulator-5554
```

`install` targets the first emulator when `--serial` is omitted, else the first attached
device, the same choice the guide makes. It starts a detached engine when none is running,
so it works from a clean state and also succeeds from inside the running app.
`--certificate-only` assumes the proxy and tunnel are already in place and reinstalls just
the CA. When the tunnel APK is bundled, the engine must also have a SOCKS5 listener, which
the command does not add to an engine it did not start. A build without the tunnel APK
still installs the certificate and sets the HTTP proxy. A real phone is only changed with
`--include-physical`, even when `--serial` names it.

The route matches the guide:

| `--mode` | What runs |
|----------|-----------|
| `auto` (default) | `adb root` on a Google APIs image; the bundled Magisk route on a Play AVD only when `--magisk` is given |
| `google-apis` | Only the `adb root` path; an unrootable AVD is reported, never patched |
| `play-magisk` | Same as `auto` with `--magisk` implied |
| `manual` | Prints the exact installer command in `commandLine`; touches nothing |

Magisk is never enabled implicitly: a headless run must state `--magisk` (or
`--mode play-magisk`), and the app's stored consent is not read. `--no-magisk` is accepted
and states the refusal outright. Revert restores a Magisk session unless `--no-magisk`
is given. Each command prints one JSON object (`action`, `ok`, `serial`, ports, `magisk`,
`tunnel`, `log`) and streams the installer's own log to stderr with a
`[proxymaxx-cli] android:` prefix.

While the installer runs, `install` prints one NDJSON object per step transition — the
same six steps the app's screen shows, in the order the script runs them:

```json
{"state":"running","step":"Checking for devices"}
{"state":"done","step":"Checking for devices"}
{"state":"running","step":"Installing the certificate"}
{"state":"done","step":"Installing the certificate"}
{"state":"running","step":"Setting the proxy"}
...
{"state":"failed","step":"Installing the certificate"}
```

A `❌` line closes the running step as `failed`, and the command exits non-zero.

## JSON envelope

Every `rules` command answers with one JSON object:

```json
{"action":"list","api_version":1,"ok":true,"tool":"map-local","data":{}}
{"action":"list","api_version":1,"ok":false,"tool":"map-local","error":{"code":"app_not_running","message":"..."}}
```

Keys are sorted, so two runs over the same state produce identical bytes. A failed command
prints the error envelope and exits `1`.

## Typical agent loop

```sh
# 1. Start the engine in the background and walk away. Returns at once.
proxymaxx-cli serve --detach --port 9090
#    -> {"ok":true,"owner":"cli","pid":4242,"httpPort":9090}
#    Foreground form, when you want a pipeline instead:
#    proxymaxx-cli serve --port 9090 > /tmp/flows.ndjson

# 2. Ask questions of the session whenever you like; the engine keeps capturing.
proxymaxx-cli flows --host api.example.com --method POST --limit 20
proxymaxx-cli flows --filter '/v1/user/profile' --flow-mode full

# 3. Create a valid override response, then map the URL to it. The engine reloads
#    without a restart. The template is a full HTTP/1.1 message: status and headers,
#    a blank line, then the JSON body. Edit the body below that blank line.
#    The .http extension marks the file as a whole message; a .json file is a body.
proxymaxx-cli rule template --out /tmp/stub-profile.http
#    -> {"bytes":103,"path":"/tmp/stub-profile.http","template":"http-response"}
proxymaxx-cli rule add --url 'api.example.com/v1/user/profile' --file /tmp/stub-profile.http
#    Prefer to build the file yourself? Print the same bytes and redirect:
#    proxymaxx-cli rule template --print > /tmp/my-stub.http

# 4. Repeat the request. The flow reports mappedLocally=true and the rule name.
proxymaxx-cli flows --filter '/v1/user/profile'

# 5. Undo, then stop the engine.
proxymaxx-cli rule remove --url 'api.example.com/v1/user/profile'
proxymaxx-cli stop
```

`flows --follow` is the live form: it tails new flows until you interrupt it or the engine
stops. Each flow is printed once, from its closing snapshot. Joining a session in progress
does not replay what the engine already captured: those flows belong to the session, not to
you, and a flow caught mid-transfer is printed once when it closes. With no engine running,
it reads the whole retained log instead; `--out` always reads that log from its start.
Because the session log is plain NDJSON, `grep`, `jq` and the built-in filters work over the
same file.

Open the Mac app at any point. It attaches to the running engine and shows the same flows,
because the host writes them into `ipc/flows/` as it captures them.

## MCP server

`proxymaxx-cli mcp` runs a Model Context Protocol (MCP) server over stdio using newline-delimited
JSON-RPC 2.0. Diagnostics go to `stderr` (`[proxymaxx-mcp] ...`) so `stdout` stays a clean
JSON-RPC stream.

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

Optional flags `--rules PATH` and `--out PATH` set the default rules file and session log for
MCP tool calls when a caller does not override them per request.

Exposed tools: `proxy_status`, `proxy_start`, `proxy_stop`, `system_proxy`, `proxy_host`,
`flows_list`, `flows_diff`, `clear_session`, `compose_send`, `compose_saved`, `rules_manage`,
`breakpoint_control`, `websocket_control`, `bundle_manage`, `protobuf_schemas`, `rule_import_har`, `cert_manage`,
`android_manage`, `config_transfer`, and `proxy_info`.

Exposed resources: `proxymaxx://status`, `proxymaxx://version`, `proxymaxx://paths`, and
`proxymaxx://template/http-response`.

## Unsupported tools

These names are recognised but not implemented, so an agent that discovers them does not
mistake a missing feature for a crash. Each answers with an `unsupported` envelope and exits
`1`:

`no-caching`, `activate`, `unlink`, `custom-cert`, `export-log`.

Bare `block-list` and `allow-list` are also recognised but answer with a pointer instead:
the lists are managed through `rules block-list …` and `rules allow-list …`, which is the
shape every other rule tool uses.

`activate` and `unlink` have no work to do here: this build has no licence key.

## Notes for agents

- stdout from `serve` is a machine stream, one JSON flow object per snapshot. Status and errors
  go to stderr with a `[proxymaxx-cli]` prefix. `serve --detach` returns a single status object
  instead and sends the stream to the session log.
- `flows` reads `session.ndjson`, which the engine host, this CLI or the app, appends to and
  never deletes. It works whether or not the CLI is the host, and it survives the engine
  stopping, so a session can be inspected after the fact. Unlike `serve`'s raw stdout, `flows`
  and `flows --follow` collapse the snapshots, so each flow is one line.
- `clientApp` is the display name of the local process behind a flow, resolved from the socket
  owner. It is `null` when macOS cannot name a single owner; `--app` then cannot select that
  flow, and the rest of the line is unaffected.
- Exit codes: `0` success, `1` error, `2` bad usage, `3` an engine is already running.
- `serve` starts a fresh session; the previous `session.ndjson` is replaced. Read what you need
  before starting another engine.
- `cert install` adds the local root CA to the user trust domain, with no admin prompt. Check
  `cert status` before expecting HTTPS flows to decrypt. The Android command does not need
  this: it installs the CA on the device, and root is obtained there, not on the Mac.
- `android prepare` leaves the engine running; `proxymaxx-cli stop` stops it when the
  session is over.
- The CLI never touches the macOS system proxy. Point clients at the port yourself, with
  `http_proxy`/`https_proxy`, an emulator, or the app's toggle.
- Rules are shared with the app. Editing `rules.json` by hand while the app owns the engine
  races the app's autosave; use the commands instead, and they apply live.
