"""Exercise only the installer renderer with synthetic state, without root or a VPS."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


INSTALL = (Path(__file__).resolve().parents[1] / "install.sh").read_text()
RENDER = INSTALL[INSTALL.index('HY2_INBOUND=""'):INSTALL.index("restore_lab_route()")]


class Hy2Test(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        (self.root / "hy2.crt").touch()
        self.probe = self.root / "probe.json"
        core = self.root / "sing-box"
        core.write_text('#!/bin/sh\n[ "$*" = "format -c stdin" ] || exit 2\n'
                        'cat > "$CONF_DIR/probe.json"\nexit "$PROBE_STATUS"\n')
        core.chmod(0o700)

    def render(self, enabled, status=0):
        env = dict(PATH=str(self.root) + os.pathsep + os.environ["PATH"], CONF_DIR=str(self.root),
                   UUID="example", SNI="example.invalid", VLESS_PORT="443", PRIVATE_KEY="synthetic",
                   SHORT_ID="01234567", HY2_PASSWORD="fixture", HY2_PORT="9443",
                   ENABLE_HY2=str(enabled), PROBE_STATUS=str(status))
        subprocess.run(["bash", "-Eeuo", "pipefail", "-c", "log() { :; }\n" + RENDER],
                       env=env, check=True, timeout=10)
        return json.loads((self.root / "config.json").read_text())

    def test_disabled_does_not_probe(self):
        config = self.render(0)
        self.assertFalse(self.probe.exists())
        self.assertEqual(["vless"], [item["type"] for item in config["inbounds"]])

    def test_probe_has_no_credentials_and_only_changes_receive_windows(self):
        windows = {"stream_receive_window": 16 << 20, "connection_receive_window": 32 << 20}
        legacy = self.render(1, status=1)
        self.assertEqual(legacy, self.render(1, status=124))
        self.assertEqual(self.render(0)["inbounds"], legacy["inbounds"][:1])
        hy2 = legacy["inbounds"][1]
        self.assertEqual({"type", "tag", "listen", "listen_port", "users", "tls"}, set(hy2))
        self.assertEqual(9443, hy2["listen_port"])
        self.assertEqual([{"password": "fixture"}], hy2["users"])
        self.assertEqual(["h3"], hy2["tls"]["alpn"])
        hy2.update(windows)
        self.assertEqual(legacy, self.render(1))
        self.assertEqual({"inbounds": [{"type": "hysteria2", **windows}]},
                         json.loads(self.probe.read_text()))


if __name__ == "__main__":
    unittest.main()
