# Live status protocol

Use `GET /events` over WSS for session status and `POST /rpc` for commands and saved history. Tailscale Serve terminates TLS. The bridge listens on loopback port 4318; set `AUTOLITH_BRIDGE_PORT` to select another port.

Send `Authorization: Bearer <companion-token>` on both endpoints. The bridge authenticates before the WebSocket upgrade and rejects browser Origin headers. Capabilities include `eventStreamVersion: 1` and `backendTransport: "management-rpc"`.

## Subscription

Send one text message within ten seconds of the upgrade:

\```json
{"operation":"subscribe","id":"session-id"}
\```

Each socket watches one session. Open a new socket to change sessions. The session ID must be nonempty and at most 1,024 UTF-8 bytes. Optional `epoch` must be a string; optional `after` must be an integer from 0 through 9007199254740991. These cursors are validated but ignored: each subscription starts with a fresh epoch and current state.

The bridge requests only the selected session's status and transcript source description immediately and every two seconds. It skips a polling tick while the previous request is outstanding. Replay segment identities, sizes, nanosecond modification/change times, and live local-operation context determine the source revision without reading message history. For backend installation and gateway configuration, see [README.md](README.md#companion-bridge).

## Snapshots

Every successful poll sends a replacement snapshot with `version: 1`, `type: "snapshot"`, `sessionID`, `epoch`, `sequence`, `status`, `transcriptRevision`, and `activity: []`. The revision includes durable outbox and read-state changes. The client synchronizes history when this revision changes or a new stream epoch starts. Legacy snapshots without a revision still trigger synchronization. Sequence numbers start at 1 and increase within the connection's epoch, including when status is unchanged.

The current implementation supplies session status rather than token or tool activity. Fetch conversation history separately through RPC. The client supports additional event envelope types for compatibility, but the polling bridge emits snapshots.

A missing session or backend failure produces an error and closes the connection. Error text is bounded to 4,096 characters.

## Limits and lifecycle

The bridge admits four simultaneous streams separately from HTTP operation slots. Incoming WebSocket messages are limited to 8,192 bytes and pending sends to 2 MiB. Closing a stream cancels its polling timer and outstanding backend request context.

The bridge sends pings every 15 seconds and closes connections whose last matching pong is over 45 seconds old. The app closes its socket in the background and reconnects in the foreground with retry delays bounded at 30 seconds.

## Validation

Run `swift test`. Event-stream tests cover subscription validation, authentication and Origin rejection, upgrade-byte handoff, successive polling snapshots with a stable epoch, independent stream admission, and HTTP connection reuse. Client tests cover revision-based invalidation, replacement snapshots, sequence gaps and epoch changes, compatibility events, and activity bounds.

## Live transcript stream (additive, `liveTranscriptVersion: 1`)

`capabilities` reports `liveTranscriptVersion: 1` on bridge builds with the optional native-backed live stream adapter. Existing clients that do not request it keep the snapshot-stream contract above unchanged; requesting clients still fall back to polling if the native endpoint cannot be opened.

A subscription may include `"liveTranscriptVersion": 1` alongside `operation` and `id`. Any other value is invalid. When accepted, the bridge opens one read-only native Autolith client-protocol subscription to the session's channel with `:watches-p t` and forwards a version 2 envelope stream over this socket instead of polling snapshots. If the native subscription cannot be opened before the first envelope, the bridge falls back to the legacy snapshot stream.

A version 2 envelope keeps the shared fields `version` (2), `type`, `sessionID`, `epoch`, and `sequence`. The bridge generates a fresh `epoch` per WebSocket connection and starts `sequence` at 1, incrementing for every envelope it sends.

- `type: "snapshot"` carries `status` using the existing Session JSON shape, `activity` (currently always `[]` on the live path), and an optional `transcriptRevision`. The client uses it as the baseline and synchronizes the transcript window through HTTP as before. Live v2 events do not currently carry activity changes.
- `type: "event"` carries `kind` and `payload`:
  - `kind: "status"`, `payload: {"status": Session}` replaces the session status.
  - `kind: "transcript"` carries one of:
    - `{"op":"insert","events":[Event...]}`
    - `{"op":"append","id":String,"offset":Int,"text":String,"retainFrom":Int?}`
    - `{"op":"replace","removeIds":[String],"events":[Event...]}`
  - `kind: "resync"`, `payload: {"reason": String}` explicitly tells the client to refresh the transcript and treat later deltas as a fresh baseline.
- `type: "error"` keeps the bounded error string and closes the socket with code 1011.

Durable native record identifiers map to decimal conversation sequence strings, matching `transcript-sync` event IDs. Volatile native identifiers map to deterministic `v:`-prefixed strings. Insert and replace events only carry visible transcript kinds (`:message`, `:tool-call`, `:tool-result`) with the existing Event JSON shape and roles `user`, `assistant`, `tool-call`, and `tool-result`. Append IDs refer to the volatile event they extend; the client validates the offset and requests resync on a mismatch.

A native `subscription-closed` with `slow-consumer`, `resync-required`, or `stale-incarnation`, a native receive timeout or transport failure after setup, and any native epoch/sequence gap or record conversion failure, produces an explicit `kind: "resync"` event before the stream closes for reconnection. Stream setup errors from an unavailable world endpoint or unsupported world protocol fall back to legacy polling instead.
