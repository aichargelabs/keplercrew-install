"""The stable installer entry points must remain byte-identical."""
import hashlib
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]

# bump only on a deliberate stable installer change. CI runs this file on every installer push.
# 2026-11-26: bumped for the self-update and live-run guards, then again for the
# guard fixes: refusal override, cross-platform age and PID identity checks,
# then removal of the stale-live-record escape.
# 2026-11-27: skip live-run lookup when no data home is configured.
# Only the installer guard block changed in the stable scripts; release logic is frozen.
# 2026-11-30: licence terms gate (KeplerCrew Licence Terms v1.0) after the licence check;
# release logic unchanged.
# 2026-12-04: in-app update progress file (KEPLER_PROGRESS_FILE): one JSON object
# per install stage, written atomically; release logic unchanged.
# 2026-12-04: the artifact size for the progress file comes from the "filesize"
# field of the artifact metadata (older answers say "size"); release logic unchanged.
# 2026-12-04: the progress file is replaced with Move-Item plus retries; File.Replace
# with a $null backup name always failed on Windows PowerShell, so only the first
# stage was ever written; release logic unchanged.
# 2026-12-04: the folder swap steps out of the install folder, falls back to moving
# the contents when the folder itself cannot be renamed, starts the old version
# again when the swap fails, and returns exit 1 to the in-app updater.
# 2026-12-04: the installer waits for the old launcher (run.ps1 and its helper jobs)
# to finish its exit cleanup before it starts the new version.
# 2026-12-04: the new version is started without the packed backend's private runtime
# settings (_MEIPASS2, _PYI_*) that the in-app updater inherits from the old backend.
# 2026-12-24: the licence key step offers to keep or change the saved key, asks again when
# the saved key is dead, and writes a new key to both places the app reads; the app is
# started without KEPLER_LICENSE_KEY; release logic unchanged.
FROZEN_SHA256 = {
    "install.ps1": "124a0b4b4167e3a56c2a49576095af2ba0d4165e96e133e3696fa479e7168ea5",
    "install.sh": "2bd5c884aa3d1c9864922b3707bb4407297933569e3971d1d0d1da020e90d641",
}


class StableFrozenTest(unittest.TestCase):
    def test_stable_installers_match_frozen_hashes(self):
        for name, expected in FROZEN_SHA256.items():
            with self.subTest(installer=name):
                actual = hashlib.sha256((ROOT / name).read_bytes()).hexdigest()
                self.assertEqual(actual, expected)


if __name__ == "__main__":
    unittest.main()
