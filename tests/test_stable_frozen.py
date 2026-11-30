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
FROZEN_SHA256 = {
    "install.ps1": "f5f528144abc3b9e903a8b44344d5034ee04b344af32fced5beb73093a825136",
    "install.sh": "cdd471ffe2cf764cfb339364221cbc868824c5b9a2e26183617819ec3558f09a",
}


class StableFrozenTest(unittest.TestCase):
    def test_stable_installers_match_frozen_hashes(self):
        for name, expected in FROZEN_SHA256.items():
            with self.subTest(installer=name):
                actual = hashlib.sha256((ROOT / name).read_bytes()).hexdigest()
                self.assertEqual(actual, expected)


if __name__ == "__main__":
    unittest.main()
