"""Frontend CAM_NAME must match Tesla's physical camera semantics and backend CAM_NUM/CAM_SUFFIX."""
import importlib.util
import re
import sys
import types
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]


def _load_viewer():
    if "fcntl" not in sys.modules:
        try:
            import fcntl  # noqa: F401
        except ImportError:
            sys.modules["fcntl"] = types.ModuleType("fcntl")
    spec = importlib.util.spec_from_file_location("sentry_viewer_cam_test", REPO / "sentry-viewer.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _parse_frontend_cam_name(src):
    m = re.search(r"const\s+CAM_NAME\s*=\s*\{([^}]+)\}", src)
    if not m:
        raise AssertionError("CAM_NAME definition not found in sentry-viewer.py")
    return dict(re.findall(r"(\w+)\s*:\s*'([^']+)'", m.group(1)))


class CameraLabelMappingTest(unittest.TestCase):
    def test_frontend_cam_name_matches_physical_cameras_and_backend(self):
        src = (REPO / "sentry-viewer.py").read_text(encoding="utf-8")
        viewer = _load_viewer()
        cam_name = _parse_frontend_cam_name(src)

        self.assertEqual(cam_name["front"], "前视")
        self.assertEqual(cam_name["back"], "后视")
        self.assertEqual(cam_name["left_pillar"], "左B柱")
        self.assertEqual(cam_name["right_pillar"], "右B柱")
        self.assertEqual(cam_name["left_repeater"], "左前翼")
        self.assertEqual(cam_name["right_repeater"], "右前翼")

        # Verify consistency with backend event.json camera IDs (3/4 = B-pillar, 5/6 = repeater)
        self.assertEqual(viewer.CAM_SUFFIX[3], "left_pillar")
        self.assertEqual(viewer.CAM_SUFFIX[4], "right_pillar")
        self.assertEqual(viewer.CAM_SUFFIX[5], "left_repeater")
        self.assertEqual(viewer.CAM_SUFFIX[6], "right_repeater")
        self.assertIn("B柱", viewer.CAM_NUM[3])
        self.assertIn("B柱", viewer.CAM_NUM[4])
        self.assertIn("翼", viewer.CAM_NUM[5])
        self.assertIn("翼", viewer.CAM_NUM[6])


if __name__ == "__main__":
    unittest.main()
