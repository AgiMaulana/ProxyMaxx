# Scripting

Run JavaScript over matched requests and responses. A scripting rule is the rewrite-and-stub
layer a debugging proxy exists for: change a header, point a call at a stub, or answer a
request locally with a body you control.

Open **Scripting** with ⇧⌘J, or drive it headless with
`proxymaxx-cli rules scripting` and `proxymaxx-cli scripting on|off`.

## A rule

A rule has the fields every other tool shares — a URL pattern, a match style (Contains,
Match Wildcard, Match Regex, Exact), an optional method, and "include all subpaths" — plus
two script bodies:

- **Request** runs before the request is dialled.
- **Response** runs on the response that came back.

Either body can be empty. Rules are evaluated top to bottom and the first match wins, so a
rule with nothing written in it is skipped rather than swallowing a match a later rule could
use.

## The globals

`request` is an object:

```js
{
  method: "GET",
  scheme: "https",
  host: "api.example.com",
  port: 443,
  path: "/v1/users?page=2",
  httpVersion: "HTTP/1.1",
  headers: [{ name: "Accept", value: "application/json" }],
  body: ""
}
```

`response` is an object:

```js
{
  status: 200,
  httpVersion: "HTTP/1.1",
  headers: [{ name: "Content-Type", value: "application/json" }],
  body: "{}"
}
```

Mutate either object and the edit is what goes on the wire. `headers` is an array of
`{ name, value }`, so duplicates and order survive; push, splice or rewrite entries.

`console.log`, `console.info`, `console.warn` and `console.error` write to the engine's
diagnostics — open the log with **Help → Show Log**, or read the flow's diagnostic lines
from the CLI.

## Rewriting

Add a header, by way of a request script:

```js
request.headers.push({ name: "X-Debug-Proxy", value: "on" });
```

Point a call elsewhere:

```js
request.path = "/v1/users?page=1&pageSize=10";
```

Stub the response body:

```js
response.status = 200;
response.headers = [{ name: "Content-Type", value: "application/json" }];
response.body = JSON.stringify({ items: [], total: 0 });
```

The proxy frames the edited response itself: any `Content-Length` or `Transfer-Encoding` the
origin sent describes bytes the script may have replaced, so it is dropped and a length
matching the body actually written is added.

## Answering without a dial

Assigning `response` in a **request** script answers the exchange on the spot. The origin
never sees the request:

```js
response = {
  status: 503,
  headers: [{ name: "Content-Type", value: "application/json" }],
  body: JSON.stringify({ error: "maintenance" })
};
```

This is how an error is injected, a slow endpoint is simulated (pair it with a Map Local
delay), or an unavailable endpoint is replaced without a file on disk.

## Bodies that are not text

A UTF-8 body crosses as `body`, a string. A binary body crosses as `bodyBase64`, so a script
that only touches headers does not corrupt it. A non-empty `body` wins; otherwise
`bodyBase64` is decoded, and an empty `bodyBase64` clears the body.

## Safety

- **A broken script never breaks the traffic it inspects.** A throw is reported as a
  diagnostic and the exchange is forwarded unchanged, with the origin's original request and
  response.
- **Scripts run under an execution-time limit** (250 ms per execution). A `while (true)` is
  terminated and reported, and the request proceeds. The proxy's event loop is never wedged.
- Scripts are off by default: turn the tool on in the Scripting window, or with
  `proxymaxx-cli scripting on`.

## What the capture says

A flow a script touched carries **Scripted by** and the rule's name, in the inspector and as
`scriptedBy` in the CLI's flow lines. A scripted answer is recorded like a Map Local answer:
the client's response is what the script produced, not a network exchange that never
happened.

## HTTP/2

Scripts run on HTTP/1.1 traffic and on decoded HTTP/2 tunnels.

- A **response script** works on both: the origin's frames are held, the script edits the
  assembled response, and the edited one is written onto the stream.
- A **scripted answer** works on both: the stream is answered and the origin never sees it.
- A **request rewrite** applies to HTTP/1.1. On a decoded h2 stream the request has already
  crossed as a compressed HEADERS block that the relay cannot re-encode from here, so the
  rewrite is reported as a diagnostic and the original request is forwarded — never
  silently dropped.

## Headless

```sh
cat > /tmp/stub.js <<'EOF'
response.status = 200;
response.body = JSON.stringify({ stubbed: true });
EOF

proxymaxx-cli rules scripting create 'api.example.com/v1/*' --response-file /tmp/stub.js --name stub
proxymaxx-cli rules scripting list
proxymaxx-cli rules scripting disable        # the whole tool, or
proxymaxx-cli scripting off
```

`--request-file` and `--response-file` take a path, or `-` to read standard input, so a
heredoc works. `--request-script` and `--response-script` take a short inline body for a
one-liner. The remaining flags are the shared ones: `--name --method --match
contains|wildcard|regex|exact --include-subpaths --enabled`, and `--input PATH|-` for a
complete JSON rule.

`proxymaxx-cli serve` watches `rules.json` and reloads scripting rules live, so a rule
created from a second shell takes effect without restarting the proxy.
