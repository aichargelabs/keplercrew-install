"""Licence key step of the shell installers, with a stand-in licence server (fake curl)."""
import os
from pathlib import Path
import shutil
import subprocess
import re
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ["install.sh", "beta/install.sh"]
CTRL_C = "\x03"
FAKE_CURL = r"""#!/bin/sh
body=""
case "$*" in *validate-key*) body=$(cat) ;; *) exit 22 ;; esac
[ "${FAKE_OFFLINE:-}" = 1 ] && exit 6
case "$body" in
  *good-*) echo '{"data":{"id":"lic-1","attributes":{"expiry":"2026-12-31T16:34:23.753Z"}},"meta":{"valid":true,"code":"VALID"}}' ;;
  *expired*) echo '{"data":{"id":"lic-2","attributes":{"expiry":"2026-12-05T08:29:59.356Z"}},"meta":{"valid":false,"code":"EXPIRED"}}' ;;
  *) echo '{"data":null,"meta":{"valid":false,"code":"NOT_FOUND"}}' ;;
esac
"""


@unittest.skipIf(os.name == "nt", "needs a POSIX terminal")
class LicenseKeyTest(unittest.TestCase):
    def run_step(self, script, app=None, installer=None, answers=None, shorten_wait=False, **extra):
        """Run the licence step for real, then print which key it chose."""
        source = (ROOT / script).read_text()
        head = source[:source.index("# 2b. Licence terms:")]
        if shorten_wait:
            self.assertIn("min 0 time 200", head)
            head = head.replace("min 0 time 200", "min 0 time 5")
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "bin").mkdir()
            curl = tmp / "bin" / "curl"
            curl.write_text(FAKE_CURL)
            curl.chmod(0o755)
            (tmp / "home/.kepler-trial").mkdir(parents=True)
            (tmp / "inst/licenses").mkdir(parents=True)
            app_file, inst_file = tmp / "home/.kepler-trial/license.key", tmp / "inst/licenses/customer.key"
            if app:
                app_file.write_text(app + "\n")
            if installer:
                inst_file.write_text(installer)
            step = tmp / "step.sh"
            step.write_text(head + '\necho "CHOSEN=$key"\nsave_license_key\n')
            env = {"PATH": f"{tmp / 'bin'}:{os.environ['PATH']}", "HOME": str(tmp / "home"),
                   "KEPLER_INSTALL_DIR": str(tmp / "inst"), **extra}
            if answers is None:
                done = subprocess.run(["sh", str(step)], env=env, text=True, capture_output=True,
                                      stdin=subprocess.DEVNULL, start_new_session=True, timeout=30)
                out, code = done.stdout + done.stderr, done.returncode
            else:
                out, code = self.in_terminal(step, env, answers)
            files = [p.read_text().strip() if p.exists() else None for p in (app_file, inst_file)]
            modes = [p.stat().st_mode & 0o777 for p in (app_file, inst_file) if p.exists()]
            return out, code, files, modes

    def in_terminal(self, step, env, answers):
        import pty
        pid, fd = pty.fork()
        if pid == 0:
            os.execvpe("sh", ["sh", str(step)], env)
        out, left = "", list(answers)
        while True:
            try:
                chunk = os.read(fd, 4096).decode(errors="replace")
            except OSError:
                break
            if not chunk:
                break
            out += chunk
            asked = len(re.findall(r"license key(?: \([^)]*\))?: ", out))
            if left and asked > len(answers) - len(left):
                answer = left.pop(0)
                # A long paste arrives in pieces.
                os.write(fd, answer[:300].encode())
                time.sleep(0.05)
                os.write(fd, (answer[300:] + ("" if answer == CTRL_C else "\n")).encode())
        return out, os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])

    def each(self):
        for script in SCRIPTS:
            with self.subTest(script=script):
                yield script

    def test_enter_keeps_the_working_key(self):
        for s in self.each():
            out, code, files, _ = self.run_step(s, "good-old", "good-old", [""])
            self.assertEqual(code, 0, out)
            self.assertIn("valid until 2026-12-31", out)
            self.assertIn("CHOSEN=good-old", out)

    def test_pasted_key_replaces_both_copies(self):
        for s in self.each():
            out, code, files, modes = self.run_step(s, "good-old", "good-old", ["good-new"])
            self.assertEqual(code, 0, out)
            self.assertEqual(files, ["good-new", "good-new"])
            self.assertEqual(modes, [0o600, 0o600])

    def test_long_key_and_ctrl_c(self):
        long_key = "good-" + "x" * 900
        for s in self.each():
            out, code, files, _ = self.run_step(s, "good-old", "good-old", [long_key])
            self.assertEqual((code, files), (0, [long_key, long_key]), out)
            out, code, files, _ = self.run_step(s, "good-old", "good-old", [CTRL_C])
            self.assertEqual(code, 130, out)
            self.assertNotIn("CHOSEN", out)

    def test_nobody_answers(self):
        for s in self.each():
            out, code, files, _ = self.run_step(s, "good-old", "good-old", answers=[], shorten_wait=True)
            self.assertEqual((code, files), (0, ["good-old", "good-old"]), out)
            self.assertIn("CHOSEN=good-old", out)

    def test_expired_key_asks_for_a_new_one(self):
        for s in self.each():
            out, code, files, _ = self.run_step(s, "expired", "expired", ["typo", "good-new"])
            self.assertEqual(code, 0, out)
            self.assertIn("it expired on 2026-12-05", out)
            self.assertEqual(files, ["good-new", "good-new"])

    def test_three_wrong_keys_stop_and_change_nothing(self):
        for s in self.each():
            out, code, files, _ = self.run_step(s, "expired", "expired", ["a", 'b"c', "d"])
            self.assertEqual(code, 1, out)
            self.assertEqual(files, ["expired", "expired"])

    def test_first_install_asks_and_leaves_the_app_copy_to_the_app(self):
        for s in self.each():
            out, code, files, _ = self.run_step(s, answers=["good-new"])
            self.assertEqual((code, files), (0, [None, "good-new"]), out)

    def test_keep_key_does_not_ask(self):
        for s in self.each():
            out, code, _, _ = self.run_step(s, "good-old", answers=[], KEPLER_KEEP_KEY="1")
            self.assertEqual(code, 0, out)
            self.assertNotIn("Press Enter", out)

    def test_without_a_terminal(self):
        for s in self.each():
            out, code, files, _ = self.run_step(s, "expired", "good-old")
            self.assertEqual(code, 0, out)
            self.assertIn("CHOSEN=good-old", out)
            self.assertEqual(files, ["expired", "good-old"], "the app's own key is not replaced silently")
            out, code, _, _ = self.run_step(s, "expired")
            self.assertEqual(code, 1)
            self.assertIn("Set KEPLER_LICENSE_KEY", out)
            out, code, _, _ = self.run_step(s)
            self.assertEqual(code, 1)
            self.assertIn("set KEPLER_LICENSE_KEY", out)

    def test_env_key_and_offline(self):
        for s in self.each():
            out, code, files, _ = self.run_step(s, "good-old", "good-old", KEPLER_LICENSE_KEY="good-env")
            self.assertEqual((code, files), (0, ["good-env", "good-env"]), out)
            out, code, files, _ = self.run_step(s, "good-old", "good-old", FAKE_OFFLINE="1")
            self.assertEqual((code, files), (1, ["good-old", "good-old"]), out)
            self.assertIn("could not check", out)


if __name__ == "__main__":
    unittest.main()
