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
FROZEN_SHA256 = {
    "install.ps1": "6ec60dd1c96862432d551457b8b6c34164edee13b5a572a1fc9e87929ada438d",
    "install.sh": "51641cb94c57c472ab9568b846ca2aad38e6fd2031c9742893bd9430aa8d5bd2",
}


class StableFrozenTest(unittest.TestCase):
    def test_stable_installers_match_frozen_hashes(self):
        for name, expected in FROZEN_SHA256.items():
            with self.subTest(installer=name):
                actual = hashlib.sha256((ROOT / name).read_bytes()).hexdigest()
                self.assertEqual(actual, expected)


if __name__ == "__main__":
    unittest.main()
