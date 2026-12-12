"""Opt-in controlled HTTP test. Run python3 -B speed_loopback.py > events.jsonl."""
import http.client
import http.server
import json
import tempfile
import threading
import time
from unittest.mock import patch
from test_vps_app import load_collector

app, _ = load_collector()
counts = [0, 0]


class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        size = 0 if self.path == "/backend/empty.php" else int(self.path.split("=")[1]) * 1048576
        self.send_response(200)
        self.send_header("Content-Length", str(size))
        self.end_headers()
        while size:
            n = min(size, 32768)
            time.sleep(n / 1250000)
            self.wfile.write(bytes(n))
            counts[0] += n
            size -= n

    def do_POST(self):
        size = int(self.headers["Content-Length"])
        while size:
            n = len(self.rfile.read(min(size, 32768)))
            assert n
            time.sleep(n / (1250000 if int(time.monotonic()) % 2 else 2500000))
            counts[1] += n
            size -= n
        self.send_response(200)
        self.end_headers()


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Peer) as server, tempfile.TemporaryDirectory() as tmp:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    app.STATE_DIR = tmp
    events = []
    app.emit = events.append

    def connect(host, timeout):
        assert host == "la.speedtest.clouvider.net"
        return http.client.HTTPConnection(*server.server_address, timeout=timeout)

    with patch.object(http.client, "HTTPSConnection", connect), patch.object(app.os, "geteuid", return_value=1001):
        assert app.speed_test(False) == 0
    server.shutdown()
    counts[1] -= next(e["used"] for e in events if e["event"] == "probe")
    assert counts == [e["used"] for e in events if e["event"] == "end"]
    for e in events:
        print(json.dumps(e))
