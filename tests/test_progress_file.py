"""The installers report every stage to the in-app updater.

The in-app updater runs the installer without a terminal and reads ONE json
object from KEPLER_PROGRESS_FILE to show progress. These tests drive the real
installer scripts with fake tools (curl, tar, chmod, pgrep, sha256sum) so the
stage order, the file format and the "unset changes nothing" rule are proven
against the shipped scripts.

The PowerShell installers are checked statically here: no PowerShell host runs
on the machines that execute this file.
"""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SHELL_SCRIPTS = ["install.sh", "beta/install.sh"]
PS1_SCRIPTS = ["install.ps1", "beta/install.ps1"]

# The frozen contract: stage ids in this order.
CONTRACT_STAGES = [
    "validating",
    "terms",
    "resolving",
    "downloading",
    "verifying",
    "stopping",
    "installing",
    "starting",
    "done",
]

# The key must never reach the progress file.
LICENSE_KEY = "sk-test-NEVER-LEAK-4f2c9d"

# The release each installer resolves. The beta installer takes the prerelease.
SCRIPT_CASES = [
    ("install.sh", "9.9.9", "stable"),
    ("beta/install.sh", "9.9.9-beta.1", "beta"),
]

FAKE_UNAME = """#!/bin/sh
case "$1" in
  -s) echo Darwin ;;
  -m) echo arm64 ;;
  *) echo Darwin ;;
esac
"""

# The fake curl answers every call the installer makes and records the
# progress file exactly as the installer left it.
FAKE_CURL = r'''
import base64, json, os, sys

args = sys.argv[1:]
try:
    sys.stdin.read()
except Exception:
    pass


def value(flag):
    return args[args.index(flag) + 1] if flag in args else None


url = next((a for a in args if a.startswith("http")), "")
out = value("-o")
headers = value("-D")
progress = os.environ.get("FAKE_PROGRESS_FILE", "")
log = os.environ.get("FAKE_STAGE_LOG", "")


def capture(label):
    content = ""
    if progress and os.path.exists(progress):
        with open(progress, "r", encoding="utf-8", errors="replace") as handle:
            content = handle.read()
    if log:
        with open(log, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"label": label, "content": content}) + "\n")


if "validate-key" in url:
    capture("validate-key")
    print('{"meta":{"valid":true},"data":{"id":"lic-test-1"}}')
elif "terms-acceptance" in url:
    capture("terms-record")
    print("{}")
elif "/releases?" in url:
    capture("releases")
    body = {"data": json.loads(os.environ["FAKE_RELEASES"])}
    with open(out, "w", encoding="utf-8") as handle:
        handle.write(json.dumps(body, separators=(",", ":")))
    print("200", end="")
elif "/artifacts/" in url:
    capture("artifact-metadata")
    release_id = url.split("/releases/", 1)[1].split("/", 1)[0]
    if release_id in json.loads(os.environ["FAKE_BUNDLES"]):
        with open(headers, "w", encoding="utf-8") as handle:
            handle.write("HTTP/1.1 303 See Other\r\nLocation: https://example.invalid/bundle\r\n\r\n")
        # The licence server names the artifact size "filesize"; older answers
        # say "size". FAKE_SIZE_FIELD picks which one the answer carries.
        size_field = os.environ.get("FAKE_SIZE_FIELD", "filesize")
        size_value = str(os.environ["FAKE_SIZE"]) if os.environ.get("FAKE_SIZE_QUOTED") == "1" else int(os.environ["FAKE_SIZE"])
        attributes = {"checksum": os.environ["FAKE_CHECKSUM"]}
        if size_field == "filesize":
            attributes["filesize"] = size_value
        elif size_field == "size":
            attributes["size"] = size_value
        meta = {"data": {"attributes": attributes}}
        with open(out, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(meta, separators=(",", ":")))
    else:
        with open(headers, "w", encoding="utf-8") as handle:
            handle.write("HTTP/1.1 404 Not Found\r\n\r\n")
        with open(out, "w", encoding="utf-8") as handle:
            handle.write("{}")
elif "example.invalid/bundle" in url:
    capture("download")
    with open(out, "wb") as handle:
        handle.write(base64.b64decode(os.environ["FAKE_BUNDLE_B64"]))
else:
    raise SystemExit("unexpected URL: " + url)
'''

# The fake tar records the stage, then does the real extraction.
FAKE_TAR = r'''
import json, os, sys

args = sys.argv[1:]
progress = os.environ.get("FAKE_PROGRESS_FILE", "")
content = ""
if progress and os.path.exists(progress):
    with open(progress, "r", encoding="utf-8", errors="replace") as handle:
        content = handle.read()
log = os.environ.get("FAKE_STAGE_LOG", "")
if log:
    with open(log, "a", encoding="utf-8") as handle:
        handle.write(json.dumps({"label": "tar", "content": content}) + "\n")
os.execv(os.environ["FAKE_REAL_TAR"], ["tar"] + args)
'''

# The fake chmod records the stage, then does the real chmod. It is the hook
# that sees the "starting" stage: the installer chmods run.sh right after it
# reports that it starts the app.
FAKE_CHMOD = r'''
import json, os, sys

args = sys.argv[1:]
progress = os.environ.get("FAKE_PROGRESS_FILE", "")
content = ""
if progress and os.path.exists(progress):
    with open(progress, "r", encoding="utf-8", errors="replace") as handle:
        content = handle.read()
log = os.environ.get("FAKE_STAGE_LOG", "")
if log:
    with open(log, "a", encoding="utf-8") as handle:
        handle.write(json.dumps({"label": "chmod", "content": content}) + "\n")
os.execv(os.environ["FAKE_REAL_CHMOD"], ["chmod"] + args)
'''

# The fake pgrep records the stage and finds no running app.
FAKE_PGREP = r'''
import json, os, sys

progress = os.environ.get("FAKE_PROGRESS_FILE", "")
content = ""
if progress and os.path.exists(progress):
    with open(progress, "r", encoding="utf-8", errors="replace") as handle:
        content = handle.read()
log = os.environ.get("FAKE_STAGE_LOG", "")
if log:
    with open(log, "a", encoding="utf-8") as handle:
        handle.write(json.dumps({"label": "pgrep", "content": content}) + "\n")
sys.exit(1)
'''

# The fake hash tool records the stage when it hashes a FILE (the archive
# checksum). Hashing standard input (the terms text) is not recorded.
FAKE_HASH = r'''
import hashlib, json, os, sys

args = sys.argv[1:]
files = []
skip = False
for arg in args:
    if skip:
        skip = False
        continue
    if arg == "-a":
        skip = True
        continue
    if arg.startswith("-"):
        continue
    files.append(arg)
progress = os.environ.get("FAKE_PROGRESS_FILE", "")
content = ""
if files and progress and os.path.exists(progress):
    with open(progress, "r", encoding="utf-8", errors="replace") as handle:
        content = handle.read()
log = os.environ.get("FAKE_STAGE_LOG", "")
if files and log:
    with open(log, "a", encoding="utf-8") as handle:
        handle.write(json.dumps({"label": "checksum", "content": content}) + "\n")
if files:
    for name in files:
        digest = hashlib.sha256()
        with open(name, "rb") as handle:
            for chunk in iter(lambda: handle.read(65536), b""):
                digest.update(chunk)
        print(digest.hexdigest() + "  " + name)
else:
    print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest() + "  -")
'''


def write_fake(path, source):
    path.write_text("#!" + sys.executable + "\n" + textwrap.dedent(source))
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


def build_bundle(root):
    """A tar.gz with the run.sh the installer expects after extraction."""
    payload = root / "payload"
    payload.mkdir()
    (payload / "run.sh").write_text("#!/bin/sh\nexit 0\n")
    bundle = root / "bundle.tar.gz"
    with tarfile.open(bundle, "w:gz") as tar:
        tar.add(payload / "run.sh", arcname="run.sh")
    return bundle.read_bytes()


def release(version, channel):
    return {
        "id": "rid-" + version.replace(".", "-"),
        "attributes": {"version": version, "status": "PUBLISHED", "channel": channel},
    }


class ProgressFileTest(unittest.TestCase):
    def run_installer(self, script, version, channel, with_progress=True, installed_version="",
                      size_field="filesize", size_quoted=False):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp, True)
        root = Path(tmp)
        fakebin = root / "bin"
        fakebin.mkdir()
        stage_log = root / "stages.log"

        bundle = build_bundle(root)
        checksum = hashlib.sha256(bundle).hexdigest()

        write_fake(fakebin / "curl", FAKE_CURL)
        write_fake(fakebin / "tar", FAKE_TAR)
        write_fake(fakebin / "chmod", FAKE_CHMOD)
        write_fake(fakebin / "pgrep", FAKE_PGREP)
        write_fake(fakebin / "sha256sum", FAKE_HASH)
        write_fake(fakebin / "shasum", FAKE_HASH)
        uname = fakebin / "uname"
        uname.write_text(FAKE_UNAME)
        uname.chmod(uname.stat().st_mode | stat.S_IEXEC)

        install_dir = root / "install"
        progress = root / "state" / "update-progress.json"
        progress.parent.mkdir(parents=True, exist_ok=True)

        if installed_version:
            # An install that is already on the resolved version: the installer
            # takes the no-op path and has to say so with a final "done".
            install_dir.mkdir(parents=True, exist_ok=True)
            (install_dir / "version.txt").write_text(installed_version)

        env = dict(os.environ)
        for name in (
            "KEPLER_VERSION",
            "KEPLER_FORCE",
            "KEPLER_CHANNEL",
            "KEPLER_DRY_RUN",
            "KEPLER_ACCEPT_STABLE",
            "KEPLER_PROGRESS_FILE",
            "KEPLER_NO_LAUNCH",
            "XDG_DATA_HOME",
        ):
            env.pop(name, None)
        env.update(
            PATH=str(fakebin) + os.pathsep + os.environ["PATH"],
            HOME=str(root),
            APEX_HOME=str(root / "apex"),
            KEPLER_LICENSE_KEY=LICENSE_KEY,
            KEPLER_ACCEPT_TERMS="v1",
            KEPLER_INSTALL_DIR=str(install_dir),
            FAKE_RELEASES=json.dumps([release(version, channel)]),
            FAKE_BUNDLES=json.dumps(["rid-" + version.replace(".", "-")]),
            FAKE_CHECKSUM=checksum,
            FAKE_SIZE=str(len(bundle)),
            FAKE_SIZE_FIELD=size_field,
            FAKE_SIZE_QUOTED="1" if size_quoted else "0",
            FAKE_BUNDLE_B64=base64.b64encode(bundle).decode("ascii"),
            FAKE_STAGE_LOG=str(stage_log),
            FAKE_PROGRESS_FILE=str(progress),
            FAKE_REAL_TAR=shutil.which("tar") or "/usr/bin/tar",
            FAKE_REAL_CHMOD=shutil.which("chmod") or "/bin/chmod",
        )
        if with_progress:
            env["KEPLER_PROGRESS_FILE"] = str(progress)

        # A reader that never stops looking: a progress file that is written
        # in place (instead of written to a temporary file and renamed) shows
        # up here as a half written object.
        torn = []
        stop = threading.Event()

        def watch():
            while not stop.is_set():
                try:
                    raw = progress.read_text()
                except OSError:
                    raw = ""
                if raw.strip():
                    try:
                        json.loads(raw)
                    except ValueError:
                        torn.append(raw)
                time.sleep(0.002)

        watcher = threading.Thread(target=watch, daemon=True)
        watcher.start()
        try:
            result = subprocess.run(
                ["sh", str(ROOT / script)],
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=180,
            )
        finally:
            stop.set()
            watcher.join(timeout=5)

        entries = []
        if stage_log.exists():
            for line in stage_log.read_text().splitlines():
                line = line.strip()
                if not line:
                    continue
                try:
                    entries.append(json.loads(line))
                except ValueError:
                    self.fail("the stage log holds a broken line: " + line)

        return {
            "root": root,
            "result": result,
            "stdout": result.stdout,
            "stderr": result.stderr,
            "progress": progress,
            "progress_text": progress.read_text() if progress.exists() else "",
            "entries": entries,
            "torn": torn,
            "leftovers": sorted(p.name for p in progress.parent.glob("*.tmp*")),
            "version": version,
            "size": len(bundle),
        }

    def observed_stages(self, entries):
        stages = []
        for entry in entries:
            content = entry.get("content") or ""
            if not content.strip():
                continue
            record = json.loads(content)
            stage = record.get("stage")
            if stage and (not stages or stages[-1] != stage):
                stages.append(stage)
        return stages

    def normalize(self, text, root):
        return text.replace(str(root), "<ROOT>")

    def test_every_installer_writes_the_contract_stages_in_order(self):
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel)
                self.assertEqual(run["result"].returncode, 0, run["stdout"] + run["stderr"])
                stages = self.observed_stages(run["entries"])
                final = json.loads(run["progress_text"])["stage"]
                stages.append(final)
                self.assertEqual(stages, CONTRACT_STAGES)

    def test_up_to_date_run_still_reports_the_done_stage(self):
        # The updater waits for a final stage. An install that is already up to
        # date must not leave it waiting forever.
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel, installed_version=version)
                self.assertEqual(run["result"].returncode, 0, run["stdout"] + run["stderr"])
                record = json.loads(run["progress_text"])
                self.assertEqual(record["stage"], "done")
                self.assertEqual(record["version"], version)

    def test_unset_progress_file_writes_nothing_and_prints_the_same(self):
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                without = self.run_installer(script, version, channel, with_progress=False)
                with_file = self.run_installer(script, version, channel, with_progress=True)
                self.assertEqual(without["result"].returncode, 0, without["stdout"] + without["stderr"])
                self.assertFalse(without["progress"].exists())
                self.assertEqual(
                    self.normalize(without["stdout"], without["root"]),
                    self.normalize(with_file["stdout"], with_file["root"]),
                )
                self.assertEqual(
                    self.normalize(without["stderr"], without["root"]),
                    self.normalize(with_file["stderr"], with_file["root"]),
                )

    def test_progress_objects_are_valid_json_with_the_contract_fields(self):
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel)
                records = []
                for entry in run["entries"]:
                    if entry.get("content", "").strip():
                        records.append(json.loads(entry["content"]))
                records.append(json.loads(run["progress_text"]))
                self.assertTrue(records)
                for record in records:
                    self.assertIn(record["stage"], CONTRACT_STAGES)
                    self.assertRegex(record["at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
                    self.assertIsInstance(record["version"], str)
                    if record["stage"] == "downloading":
                        self.assertTrue(record["archive"])
                        self.assertIsInstance(record["total_bytes"], int)
                    else:
                        self.assertNotIn("archive", record)
                        self.assertNotIn("total_bytes", record)

    def downloading_record(self, run):
        records = [
            json.loads(entry["content"])
            for entry in run["entries"]
            if entry.get("content", "").strip()
        ]
        downloading = [r for r in records if r["stage"] == "downloading"]
        self.assertTrue(downloading)
        return downloading[0]

    def test_downloading_stage_carries_the_archive_and_the_artifact_size(self):
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel)
                record = self.downloading_record(run)
                self.assertEqual(record["total_bytes"], run["size"])
                self.assertTrue(record["archive"].endswith(".tar.gz"))
                self.assertEqual(record["version"], version)

    def test_downloading_stage_reads_the_license_server_filesize_field(self):
        # The licence server names the artifact size "filesize".
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel, size_field="filesize")
                record = self.downloading_record(run)
                self.assertEqual(record["total_bytes"], run["size"])

    def test_downloading_stage_falls_back_to_the_old_size_field(self):
        # Older answers say "size".
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel, size_field="size")
                record = self.downloading_record(run)
                self.assertEqual(record["total_bytes"], run["size"])

    def test_downloading_stage_reads_quoted_numeric_sizes(self):
        for script, version, channel in SCRIPT_CASES:
            for size_field in ("filesize", "size"):
                with self.subTest(script=script, size_field=size_field):
                    run = self.run_installer(script, version, channel, size_field=size_field, size_quoted=True)
                    record = self.downloading_record(run)
                    self.assertEqual(record["total_bytes"], run["size"])

    def test_downloading_stage_reports_zero_when_the_metadata_has_no_size(self):
        # An answer without any size is unknown, not a wrong number.
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel, size_field="none")
                record = self.downloading_record(run)
                self.assertEqual(record["total_bytes"], 0)
                self.assertTrue(record["archive"].endswith(".tar.gz"))

    def test_progress_file_never_holds_the_license_key(self):
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel)
                self.assertNotIn(LICENSE_KEY, run["progress_text"])
                for entry in run["entries"]:
                    self.assertNotIn(LICENSE_KEY, entry.get("content", ""))
                record = json.loads(run["progress_text"])
                self.assertNotIn("key", record)
                self.assertNotIn("license", record)

    def test_progress_file_is_written_atomically(self):
        for script, version, channel in SCRIPT_CASES:
            with self.subTest(script=script):
                run = self.run_installer(script, version, channel)
                self.assertEqual(run["torn"], [])
                self.assertEqual(run["leftovers"], [])

    def test_installers_report_the_contract_stages(self):
        for name in SHELL_SCRIPTS + PS1_SCRIPTS:
            with self.subTest(installer=name):
                text = (ROOT / name).read_text()
                if name.endswith(".sh"):
                    found = re.findall(r"progress_write ([a-z]+)", text)
                else:
                    found = re.findall(r"Write-KeplerProgress -Stage '([a-z]+)'", text)
                stages = []
                for stage in found:
                    if not stages or stages[-1] != stage:
                        stages.append(stage)
                for stage in CONTRACT_STAGES:
                    self.assertIn(stage, stages)
                # The no-op paths (already up to date, dry run) finish with "done"
                # before the download, so the download block is the reference for
                # the order of the remaining stages.
                download_at = stages.index("downloading")
                before = [stage for stage in stages[:download_at] if stage != "done"]
                self.assertEqual(before, ["validating", "terms", "resolving"])
                self.assertEqual(
                    stages[download_at:],
                    ["downloading", "verifying", "stopping", "installing", "starting", "done"],
                )

    def test_installers_write_the_progress_file_through_a_temporary_file(self):
        for name in SHELL_SCRIPTS:
            with self.subTest(installer=name):
                text = (ROOT / name).read_text()
                self.assertRegex(text, r"progress_tmp=")
                self.assertRegex(text, r'mv -f "\$progress_tmp" "\$PROGRESS_FILE"')
        for name in PS1_SCRIPTS:
            with self.subTest(installer=name):
                text = (ROOT / name).read_text()
                self.assertIn("'.tmp.' + $PID", text)
                self.assertIn("Move-Item -LiteralPath $tmp -Destination $path -Force", text)

    def test_powershell_installers_silence_the_progress_bar_before_the_download(self):
        for name in PS1_SCRIPTS:
            with self.subTest(installer=name):
                text = (ROOT / name).read_text()
                self.assertIn("$ProgressPreference = 'SilentlyContinue'", text)

    def test_shell_installers_read_the_filesize_field_before_the_size_field(self):
        # The licence server names the artifact size "filesize". The quoted key
        # keeps "filesize" from being read as "size", so the two tries are
        # separate and "filesize" is tried first.
        for name in SHELL_SCRIPTS:
            with self.subTest(installer=name):
                text = (ROOT / name).read_text()
                filesize_at = text.index('"filesize":')
                size_at = text.index('"size":')
                self.assertLess(filesize_at, size_at)

    def test_powershell_installers_read_the_filesize_field_before_the_size_field(self):
        for name in PS1_SCRIPTS:
            with self.subTest(installer=name):
                text = (ROOT / name).read_text()
                block_at = text.index("$artifactBytes = 0")
                filesize_at = text.index("$meta.data.attributes.filesize", block_at)
                size_at = text.index("$meta.data.attributes.size", block_at)
                self.assertLess(filesize_at, size_at)


if __name__ == "__main__":
    unittest.main()


class ProgressReplaceOnWindowsTest(unittest.TestCase):
    """File.Replace with a $null backup name fails on Windows PowerShell (the
    $null becomes an empty string), which left every stage after the first
    unwritten. The writer must replace the file with Move-Item -Force."""

    def test_ps1_never_uses_file_replace(self):
        for name in PS1_SCRIPTS:
            text = (ROOT / name).read_text(encoding="utf-8")
            self.assertNotIn("[System.IO.File]::Replace(", text, name)
            self.assertIn("Move-Item -LiteralPath $tmp -Destination $path -Force", text, name)


class SwapSurvivesAFolderInUseTest(unittest.TestCase):
    """The in-app updater starts the installer from inside the install folder,
    and Windows will not rename a folder a process is standing in. Found on a
    real update: the app was stopped, the swap failed, the app stayed down."""

    def test_ps1_steps_out_and_falls_back_to_moving_the_contents(self):
        for name in PS1_SCRIPTS:
            text = (ROOT / name).read_text(encoding="utf-8")
            self.assertIn("Set-Location -LiteralPath $installParent", text, name)
            self.assertIn("$contentsSwapped = $true", text, name)
            self.assertIn("Put the old version back exactly as it was", text, name)
            self.assertIn("(error SWAP-RESTORE)", text, name)
            self.assertIn("Never start a half restored install.", text, name)

    def test_ps1_failed_swap_restarts_the_old_version_and_reports_it(self):
        for name in PS1_SCRIPTS:
            text = (ROOT / name).read_text(encoding="utf-8")
            self.assertIn("The installed version was started again.", text, name)
            self.assertIn("(error SWAP-FAILED)", text, name)
            self.assertIn("if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) { exit 1 }", text, name)


class OldLauncherFinishesFirstTest(unittest.TestCase):
    """Found on a real update: the old run.ps1 was still in its exit cleanup
    when the new version started, stopped the new model server through the
    shared state file, and the new launcher died before starting the backend."""

    def test_ps1_waits_for_the_old_launcher_before_the_new_start(self):
        for name in PS1_SCRIPTS:
            text = (ROOT / name).read_text(encoding="utf-8")
            self.assertIn("'(run|assistant-start|voice-start)\\.ps1'", text, name)
            self.assertIn("$launcherDeadline = (Get-Date).AddSeconds(30)", text, name)
            self.assertLess(text.index("$launcherDeadline"), text.index("# 10. Launch, then verify"), name)


class NewVersionStartsWithACleanEnvironmentTest(unittest.TestCase):
    """Found on three real in-app updates: the files were swapped, then the new
    backend exited with code -1 because it inherited the old backend's packed
    runtime settings and looked for a folder that no longer existed."""

    def test_ps1_clears_the_packed_app_settings_before_every_start(self):
        for name in PS1_SCRIPTS:
            text = (ROOT / name).read_text(encoding="utf-8")
            self.assertIn("$_.Name -eq '_MEIPASS2' -or $_.Name -like '_PYI_*'", text, name)
            self.assertEqual(text.count("Clear-KeplerPackedAppEnvironment"), 3, name)
