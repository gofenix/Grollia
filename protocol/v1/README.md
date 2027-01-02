# Loki bidirectional device protocol v1

A session links a Mac to one or more trusted phones. Either device may observe or control the other. The target owns its generation, local permissions, action validation and execution. A Hub acknowledgement confirms routing only. Wait for an action receipt before interpreting the outcome.

## Run the reference Hub

Use Elixir 1.20 and OTP 29 (priority delivery needs OTP 28+). From `loki-hub/`, run `mix deps.get`, then `mix phx.server`. The HTTP listener binds to `0.0.0.0:4780`; set `PORT` to change the port. Pairing metadata and salted device token hashes survive restart in `~/.loki/homelab/state.json`. Override with `LOKI_HUB_STATE_PATH`. Run one Hub per state file. Pending codes, live leases and observations expire on restart. Keep the listener on a trusted network. Use TLS and redact token query strings in access logs. Pairing claims are limited to 20 attempts per IP per one-minute window (HTTP 429).

## HTTP

Send JSON objects with Content-Type application/json. Successful responses use HTTP 200. IDs and names are nonempty strings, up to 256 UTF-8 bytes. Device kinds are `mac_desktop` and `android_phone`.

| Method and path | Request | Response fields |
| --- | --- | --- |
| GET /api/homelab/info | loopback | ok, host_name, port, reachable_urls, paired_device_count, online_devices |
| GET /healthz | — | `{"ok":true,"version":"1"}` |
| POST /api/pair/start | host_device_id, host_device_name, device_kind | pair_code, pair_token, device_token, session_id, expires_at, hub_ws_url |
| POST /api/pair/claim | pair_code, device_id, device_name, device_kind | device_token, session_id, paired_with, hub_ws_url |
| GET /api/devices | Bearer | devices |
| POST /api/pair/revoke | Bearer and device_id | `{"revoked":true}` |

Use `Authorization: Bearer <device_token>` for authenticated calls. The six-digit pair_code is a string, valid once for five minutes. Preserve leading zeros. expires_at is RFC 3339 UTC. pair_token is reserved and grants no socket access. paired_with contains the host's device_id, device_name, device_kind and session_id. Device list entries also include online, capabilities, display, connection_epoch and active_lease. Unknown values are null. Revocation invalidates that session member's token and closes its socket. Invalid device fields return 400. Invalid tokens, expired codes and reused codes return 401.

## Home Lab

Start pairing from loopback on the Mac. Include the existing Mac bearer token to invite a second phone to the same session. Keep the returned credential in secure storage for the next launch. Share only `loki://pair?url=<reachable-url>&code=<pair-code>`. With no LAN or Tailscale IPv4 candidate the Swift client returns no QR URL. The URL list describes interfaces, not verified network reachability.

Join `homelab:main` with a separate join ref on the same authenticated socket as the device channel. The Hub scopes routing to the session of the authenticated device. Phones send `chat.send` with request_id, text and optional thread_id, or `jobs.control` with action (start, steer, pause, resume, cancel), optional job_id and text. An offline Mac returns a channel error. The Mac sends cumulative `chat.delta` and `chat.final` using the same request fields, `jobs.snapshot` with a jobs array, and `jobs.event` with a single job. Jobs carry job_id, title, status and optional message. All phones in the session receive the Mac feed. The current Mac channel retains its last snapshot for late joiners. Events and chat are live only.

The Swift controller requires a local mix installation and a prepared Hub directory. Call start only on explicit enable, then connect the client. The app supplies the Brain callbacks and AX envelopes, including a fresh device.hello after device channel joins. Stop and disconnect on disable. Android callers can opt in with `enableHomeLab` before connecting, then use `sendChat` and `controlJob`.

## Phoenix Channels v2

Connect to `hub_ws_url?token=<device_token>&vsn=2.0.0`. The returned URL already includes `/socket/websocket`. Use text JSON frames `[join_ref,ref,topic,event,payload]`. Send `["1","1","device:session:<session_id>","phx_join",{}]` and wait for phx_reply status ok. Keep join_ref stable, use distinct refs for requests, and send `[null,"2","phoenix","heartbeat",{}]` every 20 seconds. Push frames may have a null ref. Errors have phx_reply status error and response.reason.

[The schema](schema.json) validates the **payload**. Every device event carries v (integer 1), type (same as event), session_id, message_id, source_device_id (authenticated sender), and device_id (target, or recipient for responses). Use fresh message IDs. Unknown extension fields are allowed. [Fixtures](../fixtures/) beginning with invalid_ must fail validation.

| Event | Fields and behavior |
| --- | --- |
| device.hello | Address self. Supply device_kind, connection_epoch, capabilities and display. Include name and generation for clients. Use a strictly increasing nonnegative epoch across reconnects, including app restarts. A newer channel replaces the old one. Subsequent messages inherit the bound epoch. An explicit epoch must match. |
| device.capabilities_changed | Address self. Replace capabilities and notify the peer. Include actions, accessibility and frames. Display metrics use width, height, scale and display_epoch. |
| lease.acquire | Address an online target. A different holder receives lease_conflict. Reacquiring rotates the ID. |
| lease.granted | Hub push to requester and target, also returned in the successful reply. Contains lease_id, holder_device_id and expires_at_ms (Unix milliseconds, 30 seconds by default). |
| lease.release | Holder supplies lease_id and target. The Hub clears the lease and forwards release to the target. |
| observation.request | Address target. May include max_nodes, crop, include_frame, generation and lease_id. Observation requires no input lease. |
| observation.snapshot | Return observation_id, generation, display and nodes. Include sha256 and optional frame metadata where supported. |
| observation.delta | Return base_observation_id, observation_id, generation, changed nodes and removed node IDs. Request a snapshot on base mismatch. |
| device.command | Supply lease_id, action_id, observation_id, generation and action. The Hub verifies holder, target and expiry and forwards the payload unchanged. |
| device.preempt | Send reason, current generation and released_inputs. The Hub prioritizes peer delivery. voice_soft_hold preserves the lease. human_takeover, explicit_stop, permission_revoked, connection_lost and lease_expired revoke it. |
| action.receipt | Return action_id, generation, status, effect and optional reason. The Hub retains the last 256 receipts per session for lookup by action_id. |

Responses go to the other session member. Address the requester for interoperability. On disconnect the Hub releases leases held by or targeting the lost device and emits connection_lost. Synthetic preempts report the last generation supplied by the affected device, or 0 if unknown. This value is advisory. Never restore a target generation from a Hub event. Authorization checks token membership and the live registered channel independently of Presence.

## Action and receipt vocabulary

The action object has a kind and the following arguments. Targets may require additional context or reject unsupported operations.

| kind | arguments |
| --- | --- |
| ax.click, ax.focus | node_id |
| ax.set_text | node_id, text |
| ax.scroll | delta, optionally node_id |
| pointer.tap | x, y |
| pointer.swipe | x, y, end_x, end_y |
| key.press | key |
| system.back | none |
| app.open | app_id |

Receipt status is one of executed, rejected, stale_generation, stale_observation, risk_blocked, confirmation_required, cancelled, outcome_unknown. Effect is one of not_dispatched, dispatched, verified, unknown. An unknown outcome does not imply that retrying is safe.

## Live interoperability

From the repository root, after fetching Hub dependencies and setting up the
Swift and Android toolchains, run `python3 protocol/live.py`. It launches a
temporary Phoenix server, Swift Testing and a Gradle JVM test. The tests use
real pairing, WebSockets, Home Lab chat and job control, Android arbitration and risk checks.
The Swift test simulates Mac AX receipts. Android uses in-memory AX nodes.
No device installation or desktop Accessibility permission is required.

The Hub sends the current peer hello to a late joiner. A target awaiting local
approval can send a confirmation_required receipt followed by a final receipt
for the same action_id.
