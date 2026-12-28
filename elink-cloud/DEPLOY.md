# Deploy elink-cloud behind Nginx

Use a Linux host with Docker Compose, Nginx with the real IP module, Certbot,
Python 3 and cron. Run the app and backups as the same non-root user. Use
sudo only for Nginx and Certbot. Run the commands from `elink-cloud/`.

## Start the account service

Create a private `data` directory and a mode 0600 `.env`. Set the numeric
user and group to the output of `id -u` and `id -g`. Replace the examples.

```dotenv
ELINK_UID=1000
ELINK_GID=1000
ELINK_SMTP_HOST=smtp.example.com
ELINK_SMTP_IP=192.0.2.10
ELINK_SMTP_FROM=noreply@example.com
ELINK_SMTP_USER=noreply%40example.com
ELINK_SMTP_PASSWORD=replace-with-percent-encoded-password
```

Percent-encode the SMTP username and password separately as URL components.
The file and container environment contain credentials. Keep them private.
Shell variables override the file. Run Compose from a clean shell and use
`config --quiet` to avoid printing the expanded SMTP URL.
The container connects to `ELINK_SMTP_IP` using `ELINK_SMTP_HOST` for certificate checks.
Before starting, verify that the relay presents a trusted certificate for
the configured name. Port 587 requires STARTTLS.

```sh
openssl s_client -starttls smtp -connect 192.0.2.10:587 -servername smtp.example.com \
  -verify_hostname smtp.example.com -verify_return_error </dev/null
docker compose config --quiet
docker compose up -d --build
curl -fsS http://127.0.0.1:8787/v1/health
```

Expect `ok`. Compose publishes the app only on loopback. It allows any
verified Gmail address to register, including plus aliases. Changing the
registration policy leaves login and recovery available to existing accounts.

## Add the HTTPS site

Point the domain to the host. For Cloudflare, check the origin IP, allow
ACME HTTP validation and disable caching for this hostname. Prepare
`/etc/nginx/snippets/elink-cloudflare.conf` with one `set_real_ip_from CIDR;`
per [current Cloudflare IPv4 and IPv6 range](https://www.cloudflare.com/ips/).
Only these proxies may supply the client address for rate limits. For direct
DNS, omit the include and `real_ip_header` lines from the template.

Use a new file in the enabled sites directory. Never overwrite another site.
Replace `cloud.example.com` everywhere in `nginx.conf` with the chosen DNS
name. Install just the first server block until the certificate exists.
Check that the ACME challenge path under `/var/www/html` works from outside.

```sh
sudo nginx -t && sudo systemctl reload nginx
sudo certbot certonly --webroot -w /var/www/html -d cloud.example.com \
  --deploy-hook 'nginx -t && systemctl reload nginx'
```

Install both server blocks for the same hostname. Check the certificate paths
against `sudo certbot certificates`. Test before reloading. With Cloudflare,
use Full (strict) for this hostname after installing the certificate.

```sh
sudo nginx -t && sudo systemctl reload nginx
sudo certbot renew --cert-name cloud.example.com --dry-run
curl -fsS https://cloud.example.com/v1/health
```

Check for `ok` from outside the host. Register a test Gmail account and
confirm delivery before enabling clients.

## Back up and restore

Run `python3 backup.py` once. Add this line to the app user's crontab with
`crontab -e`, replacing the path with the absolute installation path.

```cron
15 3 * * * /usr/bin/python3 /opt/elink-cloud/backup.py
```

The SQLite backup API includes committed WAL transactions. A successful run
checks the snapshot, replaces the current day's backup atomically, then
expires snapshots older than the last 14 calendar days. Monitor cron failures.
The local backups share the host's disk and contain private account data.
Each account can store 100 MiB of history ciphertext in addition to 20 MiB
for other streams. With 14 daily snapshots, a full history quota adds up to
1,400 MiB of ciphertext per account across the backups, plus 100 MiB in the
live database. Allow extra disk space for SQLite overhead, WAL and the
temporary snapshot.

### Restore a snapshot

Pause the backup cron entry and wait for any running backup to finish.
Use the maintenance switch in this site's HTTPS location. Other Nginx sites
keep serving traffic. Verify HTTP 503 from outside before proceeding.

```sh
sudo touch /etc/nginx/elink-cloud.maintenance
curl -sS -o /dev/null -w '%{http_code}\n' https://cloud.example.com/v1/health
```

Replace the date below. The commands check a private copy, invalidate all
device sessions and pending email codes in that copy, then stop the app.
The previous database and WAL stay together under the ignored backups
directory. On error, keep maintenance enabled and inspect the failure before
starting the service. Never start with an empty data directory.

```sh
(
  set -eu
  umask 077
  snapshot=backups/usage-YYYY-MM-DD.db
  test -s "$snapshot"
  stage=$(mktemp -d backups/restore.XXXXXXXX)
  install -m 600 "$snapshot" "$stage/usage.db"
  python3 - "$stage/usage.db" <<'PYTHON'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as db:
    if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
        raise SystemExit("Invalid SQLite snapshot")
    db.execute("SELECT 1 FROM accounts LIMIT 1")
    db.execute("DELETE FROM devices")
    db.execute("DELETE FROM email_codes")
PYTHON
  docker compose stop cloud
  mv data "$stage/previous"
  install -d -m 700 data
  mv "$stage/usage.db" data/usage.db
  docker compose up -d --force-recreate cloud
  printf 'Previous data: %s/previous\n' "$stage"
)
```

Check `http://127.0.0.1:8787/v1/health` on the host. Verify login and synced
records through loopback using a test account from the snapshot. Reconcile
any account deletions or password changes since the snapshot. Clients need
to sign in again and resync from zero. Keep the previous data private and
retire it after verification. The daily cleanup only manages dated snapshots.

Only after successful verification, remove the maintenance flag, check the
public health endpoint and re-enable the backup cron entry.

```sh
sudo unlink /etc/nginx/elink-cloud.maintenance
curl -fsS https://cloud.example.com/v1/health
```

### Roll back to a server with stream support but without a history quota

The previous stream-aware server can use the upgraded database directly
because it only checks `sealed_bytes`, and the upgraded triggers keep history
bytes in `history_bytes`, preserving the 20 MiB quota for usage and other streams.
That server does not enforce the 100 MiB history limit.

### Roll back to a server without stream support

An older server reads every record as legacy data. A single session record
can block clients from syncing usage and live status. Before starting **any**
old instance, enable maintenance as above, stop all cloud instances and take
a private SQLite backup. This rollback permanently removes all non-legacy
records, including Agent sessions and conversation history, from every account
in the active database.

Run the following transaction with `sqlite3 -bail data/usage.db` so the CLI
stops on the first error. The byte counters have insert and update triggers
only, so deletion requires a recount.
The old server allocates `MAX(seq) + 1` per account, so moving the last legacy
record to the original maximum prevents reuse of numbers already passed by
offline clients. If an account has only tagged records, the `NOT NULL`
constraint stops the rollback because no legacy record can hold that maximum.

```sql
BEGIN IMMEDIATE;
CREATE TEMP TABLE rollback_seq (account_id INTEGER PRIMARY KEY, latest INTEGER, legacy INTEGER NOT NULL);
INSERT INTO rollback_seq
  SELECT account_id, MAX(seq) AS latest, MAX(seq) FILTER (WHERE stream = '') AS legacy
  FROM records GROUP BY account_id;
DELETE FROM records WHERE stream != '';
UPDATE records SET seq = rollback_seq.latest
FROM rollback_seq
WHERE records.account_id = rollback_seq.account_id
  AND records.seq = rollback_seq.legacy AND rollback_seq.legacy < rollback_seq.latest;
DROP TABLE rollback_seq;
UPDATE accounts SET sealed_bytes = (
  SELECT COALESCE(SUM(length(sealed)), 0)
  FROM records WHERE account_id = accounts.id
);
-- Omit this line for a snapshot taken before the history quota existed.
UPDATE accounts SET history_bytes = 0;
COMMIT;
```

On error, roll back and keep the service stopped. Only after a successful
commit, start the old binary. Verify health and legacy sync over loopback
before disabling maintenance. Repeat this procedure if restoring a backup
containing tagged records to an old server.
