import base64
import hashlib
import json
import os
import socket
import sqlite3
import subprocess
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from http.client import HTTPConnection
from pathlib import Path
from statistics import median


@contextmanager
def server(db):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        endpoint = sock.getsockname()
        address = "%s:%d" % endpoint
    env = dict(os.environ, ELINK_CLOUD_LISTEN=address, ELINK_CLOUD_DB=str(db),
               ELINK_CLOUD_REGISTRATION="open", ELINK_CLOUD_SMTP_URL="smtp://127.0.0.1",
               ELINK_CLOUD_MAIL_FROM="test@example.test")
    with subprocess.Popen(["target/release/elink-cloud"], env=env) as proc:
        a = HTTPConnection(address, timeout=5)
        b = HTTPConnection(address, timeout=5)
        with closing(a), closing(b):
            try:
                for _ in range(200):
                    if proc.poll() is not None:
                        raise RuntimeError("server exited")
                    try:
                        a.connect()
                        break
                    except ConnectionRefusedError:
                        time.sleep(0.025)
                else:
                    raise TimeoutError("server startup")
                yield a, b
            finally:
                proc.kill()


def send(conn, path, body, token=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    conn.request("POST", "/v1/" + path, json.dumps(body), headers)


def post(conn, path, body, token=None):
    send(conn, path, body, token)
    response = conn.getresponse()
    data = json.load(response)
    assert response.status == 200, (response.status, data)
    return data


def devices(db, clients):
    email = "test@example.test"
    with closing(sqlite3.connect(db)) as conn, conn:
        conn.execute("INSERT INTO email_codes VALUES (?, 'register', ?, ?, 0)",
                     (email, hashlib.sha256(b"123456").digest(), int(time.time()) + 60))
    auth = dict(email=email, auth_key=base64.b64encode(bytes(32)).decode())
    a = post(clients[0], "register", dict(auth, code="123456", kdf_version=1, wrapped="test",
                                      device_id="a", device_name="A"))
    b = post(clients[1], "login", dict(auth, device_id="b", device_name="B"))
    return a["token"], b["token"]


def sync(conn, token, cursor, records=()):
    return post(conn, "sync", dict(cursor=cursor, records=records), token)


def pull(conn, token, cursor=0):
    records = []
    while True:
        page = sync(conn, token, cursor)
        if not page["records"]:
            assert page["cursor"] == cursor and not page["has_more"]
            return cursor, records
        assert page["cursor"] > cursor
        records.extend(page["records"])
        cursor = page["cursor"]
        if not page["has_more"]:
            return cursor, records


def benchmark(clients, tokens, records):
    a, b = clients
    sync(a, tokens[0], 0, records[:256])
    sync(a, tokens[0], 256, records[256:])
    first, empty, cold = [], [], []
    tcp, http = [], []
    expected = dict(cursor=441, records=[], has_more=False)
    for _ in range(5):
        b.close()
        start = time.perf_counter()
        page = pull(b, tokens[1])
        first.append((time.perf_counter() - start) * 1000)
        assert page == (441, records)
        reused = []
        for _ in range(100):
            start = time.perf_counter()
            page = sync(b, tokens[1], 441)
            reused.append((time.perf_counter() - start) * 1000)
            assert page == expected
        empty.append(sorted(reused)[94])
        connects, requests, totals = [], [], []
        for _ in range(100):
            b.close()
            start = time.perf_counter()
            b.connect()
            connected = time.perf_counter()
            page = sync(b, tokens[1], 441)
            end = time.perf_counter()
            assert page == expected
            connects.append((connected - start) * 1000)
            requests.append((end - connected) * 1000)
            totals.append((end - start) * 1000)
        tcp.append(sorted(connects)[94])
        http.append(sorted(requests)[94])
        cold.append(sorted(totals)[94])
    for label, values in [("441 records", first), ("empty p95 keep-alive", empty),
                          ("TCP connect p95", tcp), ("empty p95 after connect", http),
                          ("empty p95 new connection", cold)]:
        print(f"{label} ms: median {median(values):.3f}, range {min(values):.3f}..{max(values):.3f}")
    if max(cold) >= 20:
        print("New TCP connections exceeded the 20 ms empty sync target.")
    assert max(first) < 500 and max(empty) < 20


def check(directory):
    records = [dict(record_id=f"{i:064x}", revision=1,
                    sealed=base64.b64encode(os.urandom(276)).decode()) for i in range(1000)]
    db = directory / "retry.db"
    with ThreadPoolExecutor(2) as pool:
        with server(db) as clients:
            tokens = devices(db, clients)
            batches = [records[:250], records[500:750]]
            list(pool.map(sync, clients, tokens, [0, 0], batches))
            checkpoint = pull(clients[0], tokens[0])
            assert checkpoint[0] == 500
        with server(db) as clients:
            assert pull(clients[1], tokens[1]) == checkpoint
            list(pool.map(sync, clients, tokens, [0, 0], batches))
            assert pull(clients[1], tokens[1]) == checkpoint
            batches = [records[250:500], records[750:]]
            for conn, token, batch in zip(clients, tokens, batches):
                send(conn, "sync", dict(cursor=500, records=batch), token)
        with server(db) as clients:
            cursor, recovered = pull(clients[0], tokens[0], 500)
            first, second = batches
            assert recovered in ([], first, second, first + second, second + first)
            assert cursor == 500 + len(recovered)
            list(pool.map(sync, clients, tokens, [500, 500], batches))
            a, b = pool.map(pull, clients, tokens)
            assert a == b and a[0] == 1000
            assert sorted(a[1], key=lambda r: r["record_id"]) == records
            assert pull(clients[0], tokens[0], 500) == (1000, a[1][500:])
            print("SIGKILL + replay: identical checkpoint and final records, cursor 1000")
            updated = dict(a[1][0], revision=2, sealed=base64.b64encode(os.urandom(276)).decode())
            sync(clients[0], tokens[0], 1000, [updated])
            assert pull(clients[1], tokens[1]) == (1001, a[1][1:] + [updated])

    db = directory / "bench.db"
    with server(db) as clients:
        benchmark(clients, devices(db, clients), records[:441])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp))
