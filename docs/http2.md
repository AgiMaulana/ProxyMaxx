# HTTP/2 in ProxyMaxx

HTTP/2 support shipped in six phases ([epic #85](https://github.com/AgiMaulana/ProxyMaxx/issues/85)):
ALPN plumbing, the SwiftNIO engine layer, decode-only capture, tooling parity (Map Local,
cURL), and hardening + rollout. This document describes the behavior as of Phase 5 (#84).

## What you see

When a client and an origin negotiate h2 through an intercepted tunnel, the connection is
decoded into **one flow per stream**: `:method`/`:scheme`/`:authority`/`:path` become the
request fields, `:status` becomes the response, DATA frames become bodies, and trailers
(such as gRPC's `grpc-status`) fold into the header list. Every flow is tagged
`HTTP/2`, and the existing UI, CLI, session log, rules, and cURL generation work on
those flows unchanged. cURL generated from an h2 flow includes `--http2` so the replay
does not silently downgrade.

The capture caps match HTTP/1.1 (`maxCapturedResponseBodyBytes` for regular responses,
`streamingBodyCaptureBytes` for detected streaming media, `maxCapturedRequestBodyBytes`
for uploads). A body larger than its cap is truncated **in capture only** — the client
still receives every byte.

## The flag

`http2DecodingEnabled` is **on by default**. Turning it off restores the Phase 1
behavior: h2 tunnels are relayed verbatim and captured as a single connection-level
flow whose head is the RFC 7540 § 3.5 preface (`PRI * HTTP/2.0`), bodies opaque.

- **App**: Settings → Proxy → "Decode HTTP/2 streams" (applies on the next proxy start).
- **CLI**: `proxymaxx-cli serve --http2 | --no-http2` (default on; `--no-http2` notes it).

## Edge-frame behavior

| Frame | Behavior |
|---|---|
| `SETTINGS`, `WINDOW_UPDATE`, `PRIORITY`, `PING` | Consumed per leg; the middle negotiates flow control independently with each side and answers `PING` via each leg's own handler. Never relayed. |
| `GOAWAY` | Relayed across the middle so the client drains gracefully; streams above the sender's `lastStreamID` are failed immediately with a named `GOAWAY` error instead of hanging until the socket dies. |
| `PUSH_PROMISE` | Refused, not honored: the promised stream is reset on the origin leg, the push's frames are consumed at the origin relay, and nothing about the push reaches the client leg. The connection stays usable (one diagnostic per connection). |
| `RST_STREAM` | Relayed; the captured flow fails with "h2 stream reset by client/origin" and is terminal. |
| Trailers (`HEADERS` + `END_STREAM`) | Folded into the captured request/response headers and relayed; the client leg's handler re-encodes them into its own HPACK table. `te: trailers` (required by gRPC) is preserved in capture. |

## Flow control

The decode path runs **two independent h2 connections**, and the middle's inline
`NIOHTTP2Handler`s never replenish their own receive windows (that is the stream
multiplexer's job, which the proxy does not use). `HTTP2WindowReplenisher` sits on each
leg and grants received DATA bytes back in halves of the default window — per stream
while it is open, and per connection always — so bodies beyond the initial 65535 bytes
cannot stall. Without it, any transfer past the default window hung forever; the byte
pass-through path never had the problem because there the client and origin share one
end-to-end h2 connection whose `WINDOW_UPDATE`s cross verbatim.

## Memory

A stream is dropped from the capture dictionary the moment it completes — what it
captured was emitted, so a connection that lives for hours does not accumulate one
recorder per request it ever carried. Streams answered by a Map Local rule keep only
their ID behind, so a late client reset for a stream the origin never saw is swallowed
instead of relayed into a protocol error there.

## Performance gates

`Tests/ProxyKitTests/HTTP2PerformanceGateTests.swift` pins the acceptance thresholds
that gated the default-on rollout, in the style of the capture performance phases
(`docs/capture-performance.md`):

```
swift test --filter HTTP2PerformanceGateTests
```

- Client receives every byte while capture stays capped (4 MiB streaming video →
  ≤ 256 KiB captured; 9 MiB JSON → exactly the 8 MiB cap).
- Emissions stay bounded (capped stream ≤ 10 snapshots; 16-stream multiplexed burst
  within a per-stream budget; request DATA frames ride the emit throttle).
- No stuck streams (30 sequential requests on one tunnel all complete; a 2 MiB upload
  completes under flow control).

## Browser interop matrix

Verified through the engine with decode on, sessions read from `session.ndjson`:

| Client | Origins | Result |
|---|---|---|
| `curl --http2` (8.7.1) | google.com, github.com, api.github.com, wikipedia.org, httpbin.org | h2 negotiated, all flows decoded with correct status |
| Chrome (headless) | github.com, api.github.com | h2 flows decoded; pages render through the MITM |
| Firefox (headless, profile proxy + enterprise roots) | api.github.com + Mozilla background services | 8 h2 flows decoded; a mid-session client GOAWAY failed its in-flight flow with the GOAWAY diagnostic instead of hanging |
| Safari | — | Attempted via the system proxy on this host's active (VPN) service and underlying link; macOS scoped proxy settings did not propagate to Safari, so no traffic reached the engine. Verify manually on a non-VPN machine: Settings → Proxy on, then browse major sites and confirm `HTTP/2` rows. |

nghttp2.org was excluded from the matrix because its httpbin backend returned 502
directly at the time of testing (not a proxy issue).

## h2c tunnels (#99)

The last deferred item from the epic: cleartext prior-knowledge h2 inside plaintext
tunnels — the case where no ALPN ever runs. A client that opens a CONNECT tunnel to a
host excluded from SSL Proxying (or reaches the target through SOCKS5 without TLS) and
then sends the RFC 7540 §3.5 preface into the tunnel gets the same per-stream decode as
the MITM leg: `NIOHTTP2Handler` as an h2 server toward the client and as an h2 client
toward the origin, both over the cleartext tunnel, with the shared capture in between.
Map Local, body caps, window replenishment, GOAWAY/RST lifecycle, and per-connection
grouping all apply as on the intercepted leg.

The **capture tag** is what separates these flows from the MITM leg's: `isIntercepted`
is false (no TLS was ever terminated — the UI/CLI show them as undecrypted) and the
scheme is the h2c client's own `:scheme` (`http`). The version string stays `HTTP/2`,
which is what the traffic is.

Classification is per connection, from the client's first bytes:

- A preface match switches that tunnel to the decode path; a diagnostic names it
  (`h2c prior-knowledge detected on plaintext tunnel to host:port`).
- Anything else keeps the verbatim relay byte-for-byte — TLS through an excluded host,
  echo protocols, banner-first clients all behave exactly as before the sniff existed.
- The origin's side is held until the decision so an origin that speaks on accept
  (which a prior-knowledge h2c origin does — its SETTINGS must be its opening frame)
  cannot desync a client leg that is about to become an h2 endpoint. When the origin
  speaks while the client has sent nothing, a short grace follows before the tunnel is
  settled as a plain relay — enough that a busy h2c client is still captured, cheap for
  a banner-first protocol that was waiting for the greeting anyway.

`http2DecodingEnabled: false` skips the classification entirely: the relay runs
verbatim, h2c still works end to end, and nothing is captured.

## Out of scope (per the epic)

WebSocket over h2 extended CONNECT (RFC 8441) remains pinned to its fallback (#97).
h2c cleartext prior-knowledge, listed here as deferred since the epic, shipped as the
section above.

## Client-leg h2 (#98)

The deferred client-leg surface shipped behind `http2ClientLegEnabled` (default off —
the recorded #83 decision stands until a client that refuses HTTP/1.1 toward proxies
shows up; the CLI exposes it as `--client-h2`, the app as a settings toggle).

With it on, the listener sniffs each direct connection for the RFC 7540 §3.5
prior-knowledge preface. A client that sends it gets the proxy as an H2 server:
requests routed by `:scheme`/`:authority`/`:path`, one buffered request per stream
dialed upstream over HTTP/1.1 (no ALPN, same as the h1 path), responses mapped back
into HEADERS/DATA/trailers, flows tagged `HTTP/2` with `isIntercepted` false, Map Local
applied before dialing, and the same body caps (an oversized upload is refused with
`413` + `RST_STREAM`). CONNECT over h2 (RFC 7540 §8.3) opens a DATA-relayed tunnel for
hosts outside the decryption policy. A client that never sends the preface keeps the
HTTP/1.1 path byte-for-byte — the fallback is per connection, not a mode.

Refused with a clear diagnostic, deliberately: CONNECT over h2 to a decryption-enabled
host (decryption would mean a TLS handshake inside the stream's DATA frames; no client
needs it), extended CONNECT (`:protocol`, RFC 8441 — still #97), a `ws`/`wss` scheme on
the direct leg, and a WebSocket `101` seen from an h1 upstream. TLS on the proxy
listener itself (h2-over-TLS to the proxy) remains out of scope.
