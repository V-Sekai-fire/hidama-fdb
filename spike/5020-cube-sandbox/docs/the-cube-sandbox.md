# The cube sandbox

> A networked-physics cube sandbox you enter in VR from a browser. The client is Babylon.js + WebXR;
> the authoritative physics and the website itself live in
> [hidama](https://github.com/V-Sekai-fire/hidama-fdb) — a strong-consistency relational-logic store
> on FoundationDB — reached over HTTP/3. Builds on hidama's
> [edge & transport](https://github.com/V-Sekai-fire/hidama-fdb/blob/main/docs/design/edge-transport.md)
> design and the 100-byte `contract-entity-packet` wire format.

## Decisions

- **The website is in the store.** `fdbserver` speaks HTTP/3 (hidama's edge), so the static site is
  served by the same process that owns the data — no CDN, no reverse proxy, no container filesystem.
  The assets are FoundationDB values; the `fdbserver` GET handler reads and streams them. The store is
  the web server.
- **Assets are chunked, path-keyed tuples.** Each asset is stored under `("web", <path>, <chunk>)` →
  up to 64 KB of raw bytes, because a FoundationDB value is capped at 100 KB and the Babylon runtime is
  ~7 MB. The GET handler range-reads a path's chunks: the tuple's terminated string element makes the
  range exact (`/index.html` never catches `/index.htmlx`), and the integer chunk index sorts ascending,
  so read order is concatenation order. Content-type is inferred from the path extension; the value
  carries no metadata.
- **Authority is the store's, not the client's.** Grab, take and release are opcodes the client sends
  over WebTransport; the owning `fdbserver` applies each in one strict-serializable guarded commit (the
  FlowRV referee), so two clients contending for a cube serialize to exactly one winner and the world
  never forks. The client predicts; the commit decides.
- **The wire is 100 integral bytes.** State rides the fixed EntityPacket — position in micrometres,
  velocity and acceleration as Int16 codes, a swing-twist rotation, a hybrid logical clock — all
  little-endian, no floats on the wire. The client decodes it and dead-reckons between snapshots.
- **Prediction is exact and shared.** Both ends compute the same displacement with integer Makima
  dead-reckoning (modified-Akima over the velocity samples), every rounding written down, so the
  client's predicted position and the committed authority agree to the micrometre.
- **One runtime, entered in VR.** The client is a single static page: Babylon.js renders the cubes,
  WebXR puts you in immersive-VR with controller grab/throw, and it runs on the headset's own browser —
  no PC streaming.

## The site in FoundationDB

The packaging tool (`tools/pack-web-assets.py`) walks the built site and writes each file into the
store; the GET handler serves it back. One asset, keyed by request path, split into ordered chunks:

| Key | Value |
|-----|-------|
| `("web", "/index.html", 0)` | first ≤64 KB of `index.html` |
| `("web", "/index.html", 1)` | next ≤64 KB (only if larger) |
| `("web", "/net/predict.mjs", 0)` | the whole small module (one chunk) |

A request for `/p` serves the ordered concatenation of the range `("web", "/p", *)`. Content-Length is
the sum of the chunk lengths — known from the range read before the first byte, so the handler streams
each chunk to the response as it arrives rather than buffering the whole asset. 64 KB is chosen over a
smaller size because a range read batches regardless and 64 KB maps to one stream write; it stays under
the 100 KB value limit, and one asset fits in one transaction (under the 10 MB limit). Writing a path
first clears its existing `("web", path, *)` range, so re-packing is idempotent.

## The wire

The EntityPacket is 100 little-endian bytes (`spec/Hidama/EntityPacket.lean`):

| Offset | Field | Type |
|-------:|-------|------|
| 0  | `gid` | UInt32 |
| 4  | `posUm` (x,y,z) | 3 × Int64, micrometres |
| 28 | `vel` (x,y,z) | 3 × Int16 code (500000 µm/tick full-scale) |
| 34 | `accel` (x,y,z) | 3 × Int16 code (1000000 µm/tick² full-scale) |
| 40 | `hlc` | UInt64 (high 48 bits ms, low 16 counter) |
| 48 | `classOwner` | UInt32 (`class << 24 \| owner`) |
| 52 | `subIndex` | UInt32 |
| 56 | `rot` | 3 × Int16 swing-twist codes |
| 62 | `payload` | 36 bytes |

Authority requests are a 13-byte datagram: `action` (`GRAB=0 TAKE=1 STATE=2 RELEASE=3`) then `zone`,
`gid`, `player` as big-endian UInt32. The reply is the `outcome` (`COMMITTED=0 DENIED=1 CONFLICT=2
ERR=3`) and the `gid`. The client reconciles the STATE feed against its prediction: the owning
`fdbserver` is truth, the predictor fills the gaps between snapshots.

## Rendering and VR

Babylon.js draws the cubes posed from the decoded state each frame. WebXR (`navigator.xr`
immersive-VR, local-floor reference space) enters VR on the headset's own browser; controller
squeeze/trigger grab and throw map to the authority opcodes, with velocity taken from the controller
delta. A desktop pointer-drag is the non-VR fallback. The look follows the
[contract-design-chibifire](https://github.com/V-Sekai-fire/contract-design-chibifire) tokens
(`tokens.css`, Observatory scheme).

## Where the pieces are

- **Client** — this repository: `index.html`, `tokens.css`, `net/*.mjs`.
- **Codec + predictor** — `net/entity-packet.mjs` and `net/predict.mjs`, ports of hidama's
  `spec/Hidama/EntityPacket.lean` and `EntityPacket/Predict.lean`; `net/selftest.mjs` checks them
  offline (the spec vectors, a round-trip, predictor odd-symmetry).
- **Packaging** — `tools/pack-web-assets.py` writes the site into FDB under `("web", …)`.
- **Server** — the `fdbserver` HTTP/3 GET handler and the WebTransport authority path live in hidama
  (its edge-transport design and the fdbserver data-plane work); the FDB cluster, OpenBao and the fork
  `fdbserver` run on one Fly machine.
