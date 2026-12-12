"""Guard the two metadata failures that produced blank Finder windows."""
from importlib.util import find_spec
from pathlib import Path
import plistlib
import tempfile
import unittest

import dmg_layout


class FinderMetadataTests(unittest.TestCase):
    def test_icon_view_has_complete_background_settings(self):
        for name in ('SideExtend.app', 'SideExtend Receiver.app'):
            with self.subTest(app=name):
                entries = dmg_layout.finder_entries(name, b'alias')
                icon_view = entries[('.', b'icvp')][1]
                self.assertEqual(icon_view['backgroundType'], 2)
                self.assertEqual(icon_view['backgroundImageAlias'], b'alias')
                for channel in ('Red', 'Green', 'Blue'):
                    value = icon_view['backgroundColor' + channel]
                    self.assertIsInstance(value, float)
                    self.assertTrue(0 <= value <= 1)
                self.assertEqual(icon_view['iconSize'], 136)

    @unittest.skipUnless(find_spec('ds_store'), 'Run under build/release-tools/bin/python')
    def test_finder_can_read_a_single_leaf(self):
        from ds_store import DSStore
        from ds_store.store import DSStoreEntry

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / '.DS_Store'
            records = dmg_layout.finder_entries('SideExtend.app', b'alias')
            dmg_layout.write_store(path, records)
            self.assertEqual(dmg_layout.read_store(path), records)
            # The library accepts this malformed depth. Finder silently uses
            # the default window size and small icons instead.
            entries = [DSStoreEntry(name, code, kind, plistlib.dumps(value)
                                    if isinstance(value, dict) else value)
                       for (name, code), (kind, value) in records.items()]
            with DSStore.open(str(path), 'w+', initial_entries=entries):
                pass
            with self.assertRaisesRegex(dmg_layout.LayoutError, 'depth zero'):
                dmg_layout.read_store(path)
