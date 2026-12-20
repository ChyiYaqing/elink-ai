# elink-cloud

Account server for elink-ai. A new machine joins by signing in, without any
change on the machines that already sync. The design and the remaining steps are
in [`docs/cloud-sync-plan.md`](../docs/cloud-sync-plan.md). The macOS client uses the server for account sync.

The password never reaches the server. Clients derive one key to sign in and a
second key to unlock the account's data key. The server stores a hash of the
first and cannot compute the second.

For Docker behind an existing Nginx server, see [Deployment](DEPLOY.md).

## Configuration

| Variable | Meaning |
| --- | --- |
| `ELINK_CLOUD_DB` | Path to the SQLite database |
| `ELINK_CLOUD_SMTP_URL` | `smtps://user:pass@host` or `smtp://user:pass@host:587?tls=required` |
| `ELINK_CLOUD_MAIL_FROM` | Sender, such as `Elink AI <noreply@example.com>` |
| `ELINK_CLOUD_REGISTRATION` | `open`, `gmail` for the exact `gmail.com` domain, or a comma-separated list of addresses |
| `ELINK_CLOUD_LISTEN` | Listen address. Default `127.0.0.1:8787` |

Run the server behind one HTTPS reverse proxy that sets `X-Forwarded-For`, and
do not expose its port directly. Rate limits trust the last address in that
header.

## API

Bodies are JSON. `token` goes in `Authorization: Bearer <token>`. `auth_key` is
32 bytes in Base64. Errors look like `{"error": "invalid_code"}`.

| Request | Body | Result |
| --- | --- | --- |
| `POST /v1/codes` | `email`, `purpose` (`register` or `reset`) | Always 202, whether or not the address has an account |
| `POST /v1/register` | `email`, `code`, `auth_key`, `kdf_version`, `wrapped`, `device_id`, `device_name` | `token` |
| `POST /v1/login` | `email`, `auth_key`, `device_id`, `device_name` | `token`, `kdf_version`, `wrapped` |
| [`POST /v1/sync`](../docs/protocol.md#cloud-account-sync-v1) | `cursor`, `records`, optional `streams` | `cursor`, `records`, `has_more`, optional `supported_streams` |
| `POST /v1/sync/streams` | Same as sync, for tagged uploads | Same as sync |
| `GET /v1/devices` | | `current`, `devices` |
| `DELETE /v1/devices/{id}` | | 204, and that device's token stops working |
| `POST /v1/password` | `current_auth_key`, `auth_key`, `kdf_version`, `wrapped` | 204, and other devices are signed out |
| `POST /v1/reset` | Same as register, plus `data` (`keep` or `erase`) | `token`, or `null` after `keep` |
| `DELETE /v1/account` | `auth_key` | 204 |

Reset with `keep` needs the token of a device signed in to that account, because
only such a device still holds the data key. `erase` starts the account over.

## Test

```bash
cargo test
```

To check concurrent uploads, restart recovery and local HTTP latency, run
the following commands from `elink-cloud`. The script uses Python 3, temporary
databases and loopback ports. It sends no email.

```bash
cargo build --release --locked
python3 tests/check_sync.py
```

Each of five rounds pulls 441 records, then measures 100 empty syncs on a
reused connection and 100 on new connections. For new connections the script
reports the p95 of TCP setup, the HTTP round trip after setup, and the full
request. It computes each percentile from individual samples. The HTTP timing
includes JSON encoding and decoding.

The script fails if the pull takes 500 ms or more or the reused connection
reaches 20 ms at p95. It reports a separate warning if new connections reach
20 ms at p95. Check this warning even when the script exits successfully.
