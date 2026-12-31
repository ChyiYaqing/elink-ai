# HTTP protocol v1

The host bridge listens on TCP 8765 and the Raspberry Pi agent listens on TCP
8766. Both are plain HTTP services intended for a trusted LAN.

Both reject requests that a website could have sent, with `403`: any request
with an `Origin` header, and any `Host` that is not an IP address, a name without
dots, or a name ending in `.local`, `.lan`, `.internal` or `.home.arpa`. The
signed cluster routes between `elink-tui` hosts accept any `Host`.

## Bridge

The macOS bridge answers `/v1/status` and `/` only for loopback, the configured
e-paper device (while the device connection is on) and addresses in
`elink_bridge_allowed_ips`, and `/v1/event` only for loopback. Other addresses
get `403`. A device polling from an unknown address is
paired only after it answers `GET /v1/device` as an `elink-agent`.
The agent has no credential, so this does not prove which device it is.

`GET /v1/status` returns `schema_version`, epoch timestamps, `claude`, `codex`,
and optional additive `gemini` objects. Unknown percentages and reset times are
JSON `null`, never zero. Older bridges may omit `gemini` and clients must treat
that as an offline provider with no quota data. Each provider may also include
`model_usage_today`, sorted by descending token count, as objects containing
`model` and `tokens`. See `fixtures/status-v1.json` for the complete shape.

Each provider may also carry five additive fields. `scoped_limits` lists limits
that apply to a single model (`id`, `title`, `pct`, `reset_min`) — these sit
*inside* the account-wide window rather than replacing it, so a model can be
exhausted while the account total still has room. `extra_usage` describes the
pay-as-you-go pool on top of the subscription (`used`, `limit`, `pct`, `unit`);
it is `null` when the account has no such pool, which is different from a pool
that is merely unused. `unit` is either an ISO currency code or the literal
`credits`: Claude's pool is money, Codex's spend-control limit is counted in
credits, and rendering credits with a currency symbol calls them money. Amounts
are already converted — the producer does the minor-unit shift once so every
client agrees on the decimal point. `credit_balance` is the credits still on the
account; `null` means no credit pool at all, which is not the same as a balance
of zero. `cost_today` and `unpriced_models` report today's usage priced at list API
rates; this is not a bill, since the usage runs on a subscription, and clients
must word it as a conversion. Models with no published price are named in
`unpriced_models` rather than counted as zero, so a partial total is never read
as the whole. Older producers omit all five, and clients must treat that as
"no scoped limits", "no pool", "no credits", and "no cost figure" respectively.

A provider can also carry an optional `account_id` and `accounts` array. Each
account contains an opaque `id`, a display `label`, and that
account's quota fields (the provider's existing field names for percentages and
reset times, model-scoped limits, extra usage, credits, fetch time, cache flag
and error). Account IDs are scoped to a provider. Automatically recognized accounts use
an opaque identifier scoped to the cluster, never the raw identity or token.
An account row with `identity_known: false` represents a machine's unattributed
observation rather than a deduplicated account. An account's reset countdown uses the parent
snapshot's `generated_at`; a missing value is unknown, not zero.

Top-level provider quota stays available to older callers; `account_id` names
the account represented by that compatibility view when known. Neither the
compatibility view nor any listed account is a sum across accounts. Provider
token counts, costs and activity remain host-wide and are not attributed to
an account. Clients can use the horizontal account comparison in the dashboard
and the single-provider page for more account detail. The MCP tool returns the
accounts individually alongside its legacy quota fields. See the synthetic
`fixtures/status-v1-accounts.json` example. Keep local profile paths and
credentials off the wire; use non-sensitive aliases because anyone with access
to the bridge's LAN port can read the labels.

The optional additive `current_sessions` array contains at most three display
summaries with `id`, `provider`, `project`, `model`, `state`, and `updated_at`.
The optional `recent_events` array contains at most three state transitions
with `id`, `provider`, `kind`, and `occurred_at`; `kind` is `working`, `idle`,
or `needs_input`. Session IDs are opaque, projects are basename-only, and
neither array carries prompts, transcript text, full paths, credentials, or
tool output. Older producers may omit both arrays and clients must treat that
as an empty list.

When Multi-Host Sync is enabled, token/model fields contain the sum of all known
node snapshots. The additive `cluster` object reports `enabled`, `node_count`,
`online_count`, and `last_synced_at`. Existing v1 clients may ignore it.

The `cluster` object describes usage synchronization only. It carries no network
quality, and deliberately so: its members are the few hosts that run this app and
have paired, which is a different and much smaller set than the devices on the
nebula overlay. A `link` field once reported a round trip measured on the
15-second peer sync; it was removed because that figure included peer processing
time and, for Bonjour-discovered peers, travelled the LAN rather than the tunnel
it appeared to describe. Overlay reachability and latency now come from ICMP
against overlay addresses — see `elink-tui --headless` and the mesh view.

Node names are the only identifier published here. Overlay addresses and ports
stay on the observing host, because port 8765 is unauthenticated: exposing them
would publish internal network topology to anything that can reach the bridge.

`POST /v1/event` accepts:

```json
{"agent":"claude","event":"PreToolUse"}
```

Supported lifecycle events update working/idle state. `PermissionRequest` and
`Elicitation` set the attention flag for five minutes or until another concrete
lifecycle event arrives. Repeated hook events in the same state do not append
new recent-event entries.

## Device

- `GET /v1/device`
- `GET /v1/preview.png`
- `POST /v1/display/mode` with `{"mode":"dashboard|claude|codex|gemini"}`
- `POST /v1/display/refresh` with `{"kind":"smart|partial|full"}`
- `PUT /v1/config/bridge` with `{"bridge_url":"http://host:8765"}`

`GET /v1/device` reports the operation that actually reached the panel in
`last_refresh_kind` (`full`, `fast-full`, or `region`), rather than echoing the
requested kind. `last_refresh_region_count`, `last_refresh_area`, and
`last_refresh_reason` describe the selected frame-diff plan. `partial_count`
counts successful non-full operations. A `smart` request may perform no panel
operation when the rendered frame is unchanged; `partial` may safely fall back
to a full operation when there is no trusted displayed-frame baseline.

`ip_address` is the device's own IPv4 address on its default route, or `null`
when the device has no route. `interfaces` lists every non-loopback interface
that has an IPv4 address as `{"name", "address"}`, in kernel interface order,
so a device on an overlay network reports both its LAN and overlay addresses.
Interfaces without an address are omitted, and the list is empty where named
addresses cannot be read. The device-monitor page shows the same list in its
panel strip.

When the optional `[monitor]` idle screen is enabled, `content` is `"monitor"`
while the panel shows the device-monitor page and `"ai"` while it shows the
AI dashboard; `monitor.enabled`, `monitor.idle_after_s`, and `monitor.idle`
report whether the feature is on, the idle threshold, and whether the panel
currently sits on the monitor page. The monitor page is an idle fill-in, not a
new selectable `mode` — `mode` stays `dashboard|claude|codex|gemini`.

No endpoint accepts or returns OAuth tokens or raw session logs.

## Host peer sync protocol v2

Only `elink-tui` hosts use this protocol. The macOS app no longer has pairing,
discovery or the `/v2/cluster/*` and `/v3/cluster/*` routes; Macs sync through
the [cloud account](#cloud-account-sync-v1). The snapshot format at the end of
this section is shared by both.

Host bridges advertise `_elink-ai._tcp` over Bonjour. TXT records contain only
protocol version, node ID, cluster ID, and whether a two-minute pairing window
is open. VPN deployments may configure a peer address manually.

Pairing uses `POST /v2/cluster/pair/join`. A six-digit code authenticates an
ephemeral Curve25519 key agreement; the responder encrypts the cluster ID,
timezone, and random 256-bit cluster secret with AES-GCM. Pairing attempts are
limited to five per window.

After pairing, peer traffic uses these endpoints:

- `GET /v2/cluster/manifest` returns known `(origin_node_id, day, provider)`
  snapshot revisions and the sender's live provider state.
- `POST /v2/cluster/pull` returns up to 200 requested complete snapshots.
- `POST /v2/cluster/announce` asks a peer to reconcile immediately after local
  data changes; a full manifest comparison still runs every 15 seconds.

Every request carries the node ID, epoch timestamp, random nonce, and an
HMAC-SHA256 signature over method, path, timestamp, nonce, and body hash.
Requests outside a 60-second clock window or with a replayed nonce are rejected.
Sync request and response JSON is encrypted with AES-GCM using purpose-specific
keys derived from the cluster secret.

The node identity and cluster secret are stored in the bridge's local
`usage.db` SQLite database under the user Application Support directory. The
directory uses `0700` permissions and the database uses `0600`. Cluster
credentials are never stored in or read from macOS Keychain.

The first protocol version uses one shared secret for the cluster and does not
support individual-node revocation. To exclude a previously trusted host,
create a new cluster and pair the remaining hosts again.

Snapshots are absolute, not deltas. Receivers replace a source/day/provider
only when its revision increases, so retries, relay through another host, and
out-of-order delivery are idempotent. Offline nodes' last synchronized values
remain part of aggregate history.

Besides the required `models` map, a snapshot may carry two optional
breakdowns: `hours` (`"0"`…`"23"` → model → tokens) and `categories` (model →
`input`/`output`/`cache_read`/`cache_write`/`reasoning` → tokens). The latter
is what lets a receiver price another node's usage, since a rate depends on
both the model and the category. For both, a missing field and an empty object
mean different things: missing is "the sender did not say" and must leave any
previously stored breakdown intact, while an empty object means "there was
none that day". Conflating the two lets one sync from an older node erase a
breakdown that had already been received.

Monetary amounts are never transmitted. Each node converts usage with its own
price table, so hosts need not agree on prices — and a node that cannot price
a model reports it as unpriced rather than counting it as zero.

The content hash covers `models` only. Folding either breakdown into it would
make different versions compute different hashes for identical usage, so they
would never agree on what to pull. Receivers must also ignore snapshot fields
they do not recognize, which is what keeps a mixed-version cluster in sync when
one host upgrades first. `elink-tui` currently sends and consumes neither
breakdown; it stays interoperable by ignoring both.

## Cloud account sync v1

Send `POST /v1/sync` to the [account server](../elink-cloud/README.md) over
HTTPS with `Authorization: Bearer <device token>` and `Content-Type: application/json`.
The token selects the account. A new device starts with cursor zero. An empty
`records` array requests changes without uploading any data.

```json
{
  "cursor": 0,
  "records": [
    {
      "record_id": "8a39bcf91e261ebe83f4df8116bbf40dbf06a4969c6b25b977603d8a1eff83aa",
      "revision": 7,
      "sealed": "AgICAgICAgICAgICuFwKLdMyY1PDgl6QqKoDWd4JGBhYsaowOxmFaZM7+WGhDV/Yj7iUVA=="
    }
  ]
}
```

The example uses the [v1 crypto fixture](../fixtures/account-crypto-v1.json).
Each record has a 64-character lowercase hex ID, a positive signed 64-bit
revision and a standard Base64 string. The decoded bytes contain the AES-GCM
nonce, ciphertext and tag. Clients authenticate the ID and revision when
decrypting. The server treats the contents as opaque.

The optional plaintext record field `stream` names a stream (1–64 ASCII
letters, digits, underscores or hyphens). A pull always includes untagged
records and includes tagged records only for names in the optional request
array `streams`. When that array is present, even if empty, the server
advertises its supported streams in the response, for example
`supported_streams: ["sessions","history"]`. A server that supports only
Agent session sync advertises `["sessions"]`.
Filtering precedes pagination. Unsubscribed records can leave gaps in the
sequence and do not count toward the page limits or `has_more`.

Agent session sync is opt-in per device and account. On enabling it, pull
from zero with `"streams":["sessions"]` to recover previously skipped slots.
Only after the current sync response advertises `sessions`, send changed
slots with `"stream":"sessions"` in a separate batch to `POST /v1/sync/streams`.
This alias uses the same handler and limits as `/v1/sync` and prevents an
old server from accepting tagged writes during a version change. On disabling
sync, stop requesting sessions and clear published slots with encrypted empty
markers.

Conversation history uses the `history` stream. Clients include `"history"`
in `streams` and use the same tagged-write endpoint after the server advertises
`history`. As with sessions, pull from zero when first enabling it, and keep
requesting every enabled stream, such as `["sessions","history"]`.
All streams share the account sequence.

The encrypted plaintext is UTF-8 JSON with one of the following outer keys.

| Plaintext shape | Record key input | Revision |
| --- | --- | --- |
| `{"usage":{"snapshot":…}}` | `usage\0<originNodeID>\0<day>\0<provider>` | The snapshot’s positive revision |
| `{"live":{"status":…}}` | `live\0<nodeID>` | `observedAt` in milliseconds, rounded to the nearest integer |
| `{"session":{"snapshot":…}}` | `session\0<nodeID>\0<slot>` | Snapshot time in milliseconds, as for live status |
| `{"history":{"chunk":…}}` | `history\0<nodeID>\0<provider>\0<sessionID>\0<index>` | The greater of the previous upload revision plus one and the current Unix millisecond |

Each `\0` denotes one zero byte. The nested fields match
`ClusterUsageSnapshot` and `ClusterLiveStatus` from the direct sync protocol.
A `ClusterSessionSnapshot` carries the device ID, name, slot (0–11),
observation time and an optional session with recent conversation entries.
Each sealed slot is at most 32 KiB.

A history chunk carries `nodeID`, `provider`, `sessionID`, zero-based `index`,
`revision` and Base64 `part`, which holds one zlib stream. An empty `part`
clears that index. Clearing index zero withdraws the conversation from
the cloud. A receiving Mac discards its stored chunks and keeps the
conversation it already has.

Index zero is the head: JSON with `body` and `parts`. `body` has `title`,
optional `projectDirectory` and `model`, `startedAt`, `updatedAt`, optional
`continuedFrom` (`nodeID` and `sessionID`) and an empty `messages` array.
`parts` lists the revision of each content chunk, starting with index one.

For the content, encode each message (`seq`, `role`, optional `sentAt` and
`text`) as JSON with sorted keys, append a comma to each, and concatenate them.
Split the result every 45,000 bytes and compress each piece separately. Use IEEE
754 Double Unix seconds and preserve message text bytes. Appending a message
then changes only the last content chunk and the head. Upload changed content
chunks first and the head after them. Unchanged chunks keep their revision.

A receiving Mac keeps the chunks and applies the conversation once the stored
revisions match the head’s `parts`. It skips invalid history records without
rejecting other streams.

Dates use Unix seconds with fractional precision. After decryption, recompute
the record ID and revision from the payload before applying the page.

The server applies the batch in order. Only a new ID or a higher revision
gets a new sequence number within the account. Each ID retains its latest
version. Retrying the same upload leaves the sequence unchanged.

A successful response contains the latest records after the request cursor
in sequence order, including the client's own writes. Each record has the
same fields as in the request. A device caught up at sequence 1 receives
the following response to an empty sync with cursor 1.

```json
{"cursor": 1, "records": [], "has_more": false}
```

Apply the page and save its cursor together. The cursor is the last sequence
returned, or the input cursor for an empty page. Replacements can leave gaps.
Never compute the cursor from the record count. While `has_more` is true,
request the next page with the returned cursor and an empty array. After a
lost reply, retry from the last saved cursor. Start at zero when switching
accounts or after a reset that erases data.

| Limit | Value |
| --- | --- |
| Request | 1 MiB of JSON and at most 256 records |
| Response page | At most 256 records and 768 KiB of decoded sealed data |
| One decoded sealed record | 28 bytes to 64 KiB inclusive |
| Account, `history` | 100 MiB of decoded sealed data across current `history` records |
| Account, all other streams | 20 MiB of decoded sealed data shared by untagged, `sessions` and all other records |

Invalid input, including a cursor outside zero through the current account
sequence, returns HTTP 400 `invalid_request`. An invalid or revoked token
returns HTTP 401 `unauthorized`. The two account quotas are independent. A
batch that grows either total beyond its quota returns HTTP 413
`quota_exceeded`. A rejected batch writes
no records and consumes no sequence numbers.
