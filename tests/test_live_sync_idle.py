"""Unit tests for idle mtime fast-skip helpers and ExFat directory parse cache."""
import importlib.util
import os
import struct
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[1]


def _load_sync():
    if "fcntl" not in sys.modules:
        try:
            import fcntl  # noqa: F401
        except ImportError:
            sys.modules["fcntl"] = types.ModuleType("fcntl")
    spec = importlib.util.spec_from_file_location("tesla_live_sync_test", REPO / "tesla-live-sync.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_entry_set(name, size, cluster=5):
    """Build a valid exFAT file directory entry set (0x85 + 0xC0 + 0xC1)."""
    name_utf16 = name.encode("utf-16-le")
    chunks = [name_utf16[i:i + 30] for i in range(0, len(name_utf16), 30)] or [b""]
    sec_count = 1 + len(chunks)
    e85 = bytearray(32)
    e85[0] = 0x85
    e85[1] = sec_count
    ec0 = bytearray(32)
    ec0[0] = 0xC0
    ec0[1] = 0x03
    struct.pack_into("<Q", ec0, 8, size)
    struct.pack_into("<I", ec0, 20, cluster)
    struct.pack_into("<Q", ec0, 24, size)
    raw = bytearray(e85) + ec0
    for ch in chunks:
        ec1 = bytearray(32)
        ec1[0] = 0xC1
        ec1[2:2 + len(ch)] = ch
        raw.extend(ec1)
    cs = 0
    for i, b in enumerate(raw):
        if i in (2, 3):
            continue
        cs = ((cs << 15) | (cs >> 1)) & 0xFFFF
        cs = (cs + b) & 0xFFFF
    struct.pack_into("<H", raw, 2, cs)
    return bytes(raw)


class LiveSyncIdleAndCacheTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tls = _load_sync()

    def test_cat_has_work_respects_pending_failures_and_candidate(self):
        recent = self.tls.RecentSchedule()
        self.assertFalse(self.tls._cat_has_work({}, "SentryClips", 1000, recent))
        self.assertFalse(self.tls._cat_has_work({}, "RecentClips", 1000, recent))

        pending_state = {"__pending__": {"SentryClips/ev1/a.mp4": [10, 10, 100]}}
        self.assertTrue(self.tls._cat_has_work(pending_state, "SentryClips", 1000, recent))
        self.assertFalse(self.tls._cat_has_work(pending_state, "RecentClips", 1000, recent))

        backoff_state = {
            "__pending__": {"SentryClips/ev1/a.mp4": [10, 10, 100]},
            "__failures__": {"SentryClips/ev1/a.mp4": {"sig": [10, 10, 100], "fail_count": 1, "next": 1200}},
        }
        self.assertFalse(self.tls._cat_has_work(backoff_state, "SentryClips", 1100, recent))
        self.assertTrue(self.tls._cat_has_work(backoff_state, "SentryClips", 1200, recent))

        recent.candidate = (("2026-12-13_12-00-00", ()), 500.0)
        self.assertTrue(self.tls._cat_has_work({}, "RecentClips", 1000, recent))
        self.assertFalse(self.tls._cat_has_work({}, "SentryClips", 1000, recent))

    def test_img_sig_tracks_mtime_and_size(self):
        with tempfile.NamedTemporaryFile(delete=False) as tf:
            path = tf.name
            tf.write(b"abc")
        try:
            os.utime(path, ns=(1000000000, 1000000000))
            sig1 = self.tls._img_sig(os.stat(path))
            os.utime(path, ns=(1000000000, 1000000001))
            sig2 = self.tls._img_sig(os.stat(path))
            self.assertNotEqual(sig1, sig2)
            with open(path, "ab") as f:
                f.write(b"def")
            os.utime(path, ns=(1000000000, 1000000001))
            sig3 = self.tls._img_sig(os.stat(path))
            self.assertNotEqual(sig2, sig3)
        finally:
            os.unlink(path)

    def test_exfat_list_dir_caches_unchanged_clusters_and_invalidates_on_change(self):
        exfat = object.__new__(self.tls.ExFat)
        exfat.cluster_size = 4096
        exfat.cluster_count = 100
        exfat._dir_cache = {}
        raw_a = _make_entry_set("clip1-front.mp4", 12345).ljust(4096, b"\x00")
        raw_b = (_make_entry_set("clip1-front.mp4", 12345) +
                 _make_entry_set("clip2-front.mp4", 67890)).ljust(4096, b"\x00")
        buf = [raw_a]
        exfat.chain = lambda first, limit=None: [first]
        exfat.read_cluster = lambda c: buf[0]

        with patch.object(self.tls.ExFat, "_set_checksum", wraps=self.tls.ExFat._set_checksum) as csum:
            first = exfat.list_dir(2)
            self.assertEqual([e.name for e in first], ["clip1-front.mp4"])
            self.assertEqual(csum.call_count, 1)

            # Unchanged cluster bytes: cache hit, _set_checksum not called again
            second = exfat.list_dir(2)
            self.assertEqual([e.name for e in second], ["clip1-front.mp4"])
            self.assertEqual(csum.call_count, 1)

            # Modified cluster bytes: cache miss, reparsed immediately
            buf[0] = raw_b
            third = exfat.list_dir(2)
            self.assertEqual([e.name for e in third], ["clip1-front.mp4", "clip2-front.mp4"])
            self.assertEqual(csum.call_count, 3)


if __name__ == "__main__":
    unittest.main()
