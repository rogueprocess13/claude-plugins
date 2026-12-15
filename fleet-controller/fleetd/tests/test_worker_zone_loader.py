"""Every script that calls a `wz_…` function loads lib/worker-zone.sh through
the same block (two-user-split, slice P3b; the block is rendered by
worker_zone_loader.py, and test-worker-zone.sh runs it).

Fix a finding with
    python3 fleet-controller/fleetd/tests/worker_zone_loader.py --write
"""
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import worker_zone_loader as loader  # noqa: E402

LIBRARY = loader.REPO / 'ticket-auto-pipeline/lib/worker-zone.sh'


class Blocks(unittest.TestCase):

    def test_every_script_has_the_rendered_block(self):
        self.assertEqual(loader.findings(), [])

    def test_the_search_finds_the_scripts(self):
        found = loader.scripts()
        for name in ('ticket-auto-pipeline/lib/verifier-result.sh',
                     'ticket-auto-pipeline/lib/manifest-read.sh',
                     'fleet-controller/lib/fleet-intervene.sh',
                     'ticket-auto-pipeline/skills/ticket-flow/flow.sh'):
            self.assertIn(name, found)

    def test_every_function_has_a_stand_in(self):
        defined = set(re.findall(r'^wz_(\w+)\(\)', LIBRARY.read_text(),
                                 re.M))
        self.assertEqual(defined, set(loader.STAND_INS))

    def test_nothing_else_loads_the_library(self):
        for name, source in loader.scripts().items():
            with self.subTest(name=name):
                self.assertNotIn('worker-zone.sh"',
                                 loader.without_block(source))

    def test_a_script_through_another_library_names_it(self):
        for name, library in loader.THROUGH.items():
            self.assertIn(Path(library).name,
                          (loader.REPO / name).read_text())

    def test_a_changed_or_missing_block_is_found(self):
        source = 'wz_append "$f" x\n'
        self.assertEqual(loader.calls(source), {'append'})
        self.assertEqual(loader.calls('# wz_append\nwz_guard x\n'), set())
        block = loader.render({'append'})
        self.assertEqual(loader.calls(block), set())
        self.assertEqual(loader.BLOCK.findall(block + source), [block])
        self.assertEqual(
            loader.without_block(block + source).count('\n'),
            (block + source).count('\n'))


if __name__ == '__main__':
    unittest.main()
