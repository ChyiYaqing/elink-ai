import json
import socket
import tempfile
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

import pytest

from elink_agent.api import AgentHTTPServer, from_website
from elink_agent.config import AgentConfig
from elink_agent.display.mock import MockDisplay
from elink_agent.service import AgentService


def test_device_api_and_mode_change():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        config = AgentConfig(output_path=root / "frame.png", state_path=root / "state.json")
        service = AgentService(config, MockDisplay(config.output_path))
        server = AgentHTTPServer("127.0.0.1", 0, service)
        server.start()
        port = server.server.server_address[1]
        try:
            with urlopen(f"http://127.0.0.1:{port}/v1/device") as response:
                obj = json.load(response)
            assert obj["device_type"] == "elink-agent"
            # 无头设备靠这个字段被发现；断网时是 null，不是缺字段
            assert "ip_address" in obj
            assert obj["ip_address"] is None or obj["ip_address"].count(".") == 3
            assert all(set(item) == {"name", "address"} for item in obj["interfaces"])
            assert obj["last_refresh_kind"] == "none"
            assert obj["last_refresh_region_count"] == 0
            assert obj["last_refresh_area"] == 0
            assert obj["last_refresh_reason"] == "none"
            request = Request(
                f"http://127.0.0.1:{port}/v1/display/mode",
                method="POST",
                data=b'{"mode":"claude"}',
                headers={"Content-Type": "application/json"},
            )
            with urlopen(request) as response:
                assert response.status == 202
            assert service.runtime.mode == "claude"

            for headers in ({"Origin": "https://evil.example"}, {"Host": "evil.example"}):
                blocked = Request(f"http://127.0.0.1:{port}/v1/display/mode", method="POST",
                                  data=b'{"mode":"codex"}', headers=headers)
                with pytest.raises(HTTPError) as error:
                    urlopen(blocked)
                assert error.value.code == 403
            assert service.runtime.mode == "claude"

            for head in (b"Host: x\r\nHost: y", b"broken line\r\nHost: evil.example"):
                with socket.create_connection(("127.0.0.1", port), timeout=5) as conn:
                    conn.sendall(b"GET /v1/device HTTP/1.1\r\n" + head + b"\r\n\r\n")
                    assert b"403" in conn.makefile("rb").readline()

            raw = (b"POST /v1/display/refresh HTTP/1.1\r\n"
                   b"Host: localhost\r\nContent-Length: -1\r\n\r\n")
            with socket.create_connection(("127.0.0.1", port), timeout=5) as conn:
                conn.sendall(raw)
                status_line = conn.makefile("rb").readline()
            assert b"400" in status_line
        finally:
            server.stop()


def test_local_names_pass_and_websites_do_not():
    for host in ("127.0.0.1:8766", "192.0.2.5", "[::1]:8766", "localhost:8766", "pi:8766",
                 "Epaper.local.:8766", "pi.lan", None):
        assert not from_website(host, None), host
    for host in ("evil.example", "evil.example.:8765", "127.0.0.1.evil.example", "local.evil.example",
                 "", ":8765", "mac:80.evil.example", "mac/evil.example", "[evil.example]", "[127.0.0.1]", "[::1", "evil.example.."):
        assert from_website(host, None), host
    for origin in ("https://evil.example", "null", "", "http://127.0.0.1:8766"):
        assert from_website("127.0.0.1:8766", origin), origin
