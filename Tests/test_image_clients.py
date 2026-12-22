"""Verify mobile image options without launching the app or touching a device."""
import importlib.util
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

CLIENT = Path(__file__).resolve().parents[1] / "Sources" / "Client"
sys.path.insert(0, str(CLIENT))
from app_runtime import BundledApp


class ImageClientTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location("image_cli", CLIENT / "cli.py")
        self.cli = importlib.util.module_from_spec(spec)
        bundle = Mock(run=Path("/unused"), logs=Path("/unused"))
        with patch.object(BundledApp, "from_client_directory", return_value=bundle), patch.object(sys, "path", sys.path.copy()):
            spec.loader.exec_module(self.cli)

    def invoke(self, *args):
        with patch.object(self.cli, "request", return_value={}) as request, patch.object(self.cli, "save_image"), \
             patch.object(sys, "argv", ["deviceuse", *args]), patch.object(sys, "stdout", io.StringIO()):
            self.cli.main()
        return request.call_args.args

    def test_capture_choices(self):
        for path, fmt in [("out", "png"), ("out.png", "png"), ("out.JPG", "jpeg"), ("out.jpeg", "jpeg")]:
            op, data = self.invoke("screenshot", path, "--device", "iphone")
            self.assertEqual((op, data["tool"], data["device"]), ("device_tool", "screenshot", "iphone"))
            self.assertNotIn("scale", data["arguments"])
            self.assertEqual(data["arguments"]["format"], fmt)
        _, data = self.invoke("screenshot", "out.png", "--scale", "0.5", "--format", "jpeg")
        self.assertEqual((data["arguments"]["scale"], data["arguments"]["format"]), (0.5, "jpeg"))

    def test_lossless_is_per_recording(self):
        for flags in [("--lossless",), ()]:
            op, data = self.invoke("recording", "start", "--device", "ipad", *flags)
            self.assertEqual((op, data), ("recording_start", {"device": "ipad", "lossless": bool(flags)}))
        with self.assertRaises(ValueError):
            self.invoke("recording", "stop", "--lossless")
