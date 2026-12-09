"""fleetd marks its own detection scan (epic-cleanup-sweep, design D3).

The bash scan (`fleet_detect_all`) is also run by the dashboard and the
monitor. Only fleetd's subprocess carries `FLEETD_SCAN=1`, which is what lets
the epic cleanup sweep create a ticket from one process only.

Hermetic: `subprocess.run` is replaced, so no bash runs.
"""

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import supervisor as sup  # noqa: E402


class DetectionScanEnv(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.ws = self._tmp.name
        self.addCleanup(self._tmp.cleanup)

    def test_env_helper_sets_the_marker_and_the_log_dir(self):
        with mock.patch.dict(os.environ, {'FLEETD_SCAN': '0', 'TST_KEEP': 'x'}):
            env = sup._detection_scan_env(self.ws)
        self.assertEqual(env['FLEETD_SCAN'], '1')
        self.assertEqual(env['TST_KEEP'], 'x')
        self.assertTrue(os.path.isabs(env['FLEET_PIPELINE_LOG_DIR']))

    def test_scan_subprocess_env_carries_the_marker(self):
        seen = {}

        def fake_run(argv, **kwargs):
            seen['argv'] = argv
            seen['env'] = kwargs.get('env')
            return mock.Mock(returncode=0, stdout='{"pipelines": []}', stderr='')

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop('FLEETD_SCAN', None)
            with mock.patch.object(sup.subprocess, 'run', side_effect=fake_run):
                result = sup.DetectionCycle().run(self.ws)
            self.assertNotIn('FLEETD_SCAN', os.environ)

        self.assertEqual(result, {'pipelines': []})
        # The text of the `bash -c` call; the script and the workspace follow
        # it as arguments.
        self.assertIn('fleet_detect_all', seen['argv'][2])
        self.assertIsNotNone(seen['env'])
        self.assertEqual(seen['env'].get('FLEETD_SCAN'), '1')

    def test_reconcile_subprocess_is_not_marked(self):
        # Only the detection scan is marked. The marker is not put into
        # fleetd's own environment, so no other subprocess inherits it.
        src = Path(sup.__file__).read_text()
        self.assertEqual(src.count("'FLEETD_SCAN'"), 1)


if __name__ == '__main__':
    unittest.main()
