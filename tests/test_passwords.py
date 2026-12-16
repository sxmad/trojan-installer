#!/usr/bin/env python3
"""Exercise the real password lifecycle without changing any host services."""
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "install.sh").read_text()


class PasswordTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.config = self.root / "config"
        self.config.mkdir()
        self.file = self.config / "server.json"
        self.state = self.root / "state"
        self.state.mkdir()
        self.export = self.root / "trojan-proxy.example.com"
        self.events = self.root / "events"
        self.script = self.root / "installer.sh"
        code = SOURCE.replace("/root/", str(self.root) + "/")
        for name, item in {"CONFIG_DIR": self.config, "STATE_DIR": self.state,
                           "BACKUP_DIR": self.root / "backup", "BINARY": "/bin/true",
                           "RENEW_SCRIPT": self.root / "renew"}.items():
            code = re.sub(rf"^readonly {name}=.*$", f"readonly {name}={shlex.quote(str(item))}",
                          code, flags=re.M)
        code = code.replace('exec 7>"/run/', f'exec 7>"{self.root}/')
        self.script.write_text(code)
        self.env = dict(os.environ, EVENTS=str(self.events))
        self.shell = r'''
source "$1"
shift
require_root() { :; }
chown() { :; }
install() {
  if [[ "$1" == -d ]]; then mkdir -p "${@: -1}"; else command install "$@"; fi
}
systemctl() {
  case "$1" in
    is-active) echo "${STATUS:-active}" ;;
    restart) echo restart >> "$EVENTS"; [[ -z "${FAIL_ONCE:-}" || $(wc -l < "$EVENTS") -gt 1 ]] ;;
    *) return 1 ;;
  esac
}
sleep() { :; }
port_ready() { :; }
# Capture the exact URI handed to each PNG encoder.
qrencode() { cat >"$2"; }
'''

    def run_script(self, body, *args, data=None, ok=True, **env):
        result = subprocess.run(["bash", "-c", self.shell + body, "test", self.script, *args],
                                input=data, text=True, capture_output=True, timeout=8,
                                env=dict(self.env, **env))
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result

    def install(self, *args, data=None, ok=True):
        return self.run_script('DOMAIN=proxy.example.com; EMAIL=a@example.com; PORT=8443\n'
                               'parse_args "$@"\nvalidate_inputs\nwrite_config\n'
                               'echo domain=$DOMAIN > "$STATE_FILE"\nexport_connections',
                               *args, data=data, ok=ok)

    def values(self):
        return self.run_script("installed_passwords").stdout.splitlines()

    def add(self, value, **kwargs):
        return self.run_script('main add-password --password-stdin', data=value, **kwargs)

    def test_import_retains_leading_zeros_and_creates_backup_password_and_qrs(self):
        result = self.install("--password-stdin", data="001234")
        old, generated = self.values()
        self.assertEqual(old, "001234")
        self.assertEqual(len(generated), 16)
        self.assertEqual(self.file.stat().st_mode & 0o777, 0o640)
        self.assertIn(str(self.file), result.stdout)
        self.assertNotIn(generated, result.stdout + result.stderr)
        text_path = Path(str(self.export) + ".txt")
        self.assertEqual(text_path.stat().st_mode & 0o777, 0o600)
        for suffix, value in [("", old), ("-2", generated)]:
            png = Path(str(self.export) + suffix + ".png")
            self.assertEqual(png.stat().st_mode & 0o777, 0o600)
            self.assertIn(f"://{value}@proxy.example.com:8443", png.read_text())
            self.assertIn(png.read_text(), text_path.read_text())
        self.assertTrue((self.state / "install.sh").exists())
        self.install()
        self.assertEqual(self.values(), [old, generated])

    def test_short_form_csv_needs_no_terminal_and_reruns_append_only(self):
        args = ["proxy.example.com", "a@example.com"]
        self.install(*args, "--add-pass", "001234,abc789,001234")
        old, second, generated = self.values()
        self.assertEqual((old, second), ("001234", "abc789"))
        self.assertEqual(len(generated), 16)
        self.run_script('main "$@"', *args, "--add-pass", "001234,abc789")
        self.run_script('main "$@"', *args)
        self.assertFalse(self.events.exists())
        self.run_script('main "$@"', *args, "--add-pass", "abc789,extra1")
        self.assertEqual(self.values(), [old, second, generated, "extra1"])
        for bad in ["", ",abc789", "abc789,", "123456,,abc789", "abc789,short", "abc789\nxyz789"]:
            self.run_script('main "$@"', *args, "--add-pass", bad, ok=False)
        self.assertEqual(self.values(), [old, second, generated, "extra1"])

    def test_file_import_and_invalid_input(self):
        path = self.root / "original passwords"
        path.write_bytes(b"001234\r\nsample_2\r\n001234")
        self.install("--password-file", path)
        values = self.values()
        self.assertEqual(len(values), 3)
        self.assertEqual(values[:2], ["001234", "sample_2"])
        for bad in [b"", b"12345", b"001234\nbad!", b"12\0" + b"3456", b"X"*129, b"\n"]:
            path.write_bytes(bad)
            self.install("--password-file", path, ok=False)
        self.install("--password-file", path, "--password-stdin", data="123456", ok=False)
        self.assertEqual(self.values(), values)

    def test_legacy_add_preserves_existing_and_skips_duplicates(self):
        self.install()
        first, = self.values()
        before = self.file.read_bytes()
        self.add("001234")
        self.assertEqual(self.values(), [first, "001234"])
        self.assertEqual(self.events.read_text().splitlines(), ["restart"])
        self.assertEqual(next((self.root / "backup").glob("*/" + self.file.name)).read_bytes(), before)
        self.add("001234")
        self.assertEqual(self.events.read_text().splitlines(), ["restart"])
        self.add("x.y_7-")
        self.assertEqual(self.values(), [first, "001234", "x.y_7-"])
        self.assertEqual(len(self.events.read_text().splitlines()), 2)
        self.assertEqual(json.loads(self.file.read_text())["local_port"], 8443)

    def test_restart_failure_restores_old_config_and_stopped_service_stays_stopped(self):
        self.install()
        before = self.file.read_bytes()
        self.add("001234", ok=False, FAIL_ONCE="1")
        self.assertEqual(self.file.read_bytes(), before)
        self.assertEqual(self.events.read_text().splitlines(), ["restart", "restart"])
        self.events.unlink()
        self.add("001234", STATUS="inactive")
        self.assertFalse(self.events.exists())
        self.assertIn("001234", self.values())

    def test_unsupported_config_and_bad_password_never_replace_existing(self):
        self.install()
        before = self.file.read_bytes()
        self.add("short", ok=False)
        self.assertEqual(self.file.read_bytes(), before)
        custom = '{"local_port":8443,"password":"bad"}'
        self.file.write_text(custom)
        self.add("001234", ok=False)
        self.assertFalse(self.events.exists())
        self.assertEqual(self.file.read_text(), custom)


if __name__ == "__main__":
    unittest.main(verbosity=2)
