"""Local, synthetic handoff tests. Never read the actual home or any transcript."""
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import time
import unittest

spec = importlib.util.spec_from_file_location("task_links", Path(__file__).resolve().parents[1] / "task_links.py")
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)


class LinkTests(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(sandbox.cleanup)
        self.home = Path(sandbox.name).resolve()
        self.root = self.home / ".dustkeeper-pet"
        self.root.mkdir(mode=0o700)
        self.project = "Documents/ChatGPT/Example"
        self.key = "22222222-1111-0000-6666-555555555555"
        log = self.home / ".codex" / "sessions" / "2026" / "01" / "01" / ("rollout-2026-01-01T00-00-00-" + self.key + ".jsonl.zst")
        log.parent.mkdir(parents=True)
        log.write_bytes(b"Never open this file")
        self.art = self.home / self.project / "outputs" / "sky.mp4"
        self.art.parent.mkdir(parents=True)
        self.art.write_bytes(b"test")
        self.now = int(time.time())
        self.event = dict(start=self.now-40, end=self.now, state="delivery", partial=False, work=["Try-3"], cited=[], outputs=["sky.mp4"])
        self.thread = dict(key=self.key, wd=self.project, live="ended", incomplete=False, turns=[self.event],
                           scratch=dict(end=self.now, linked=False, final=True))
        self.data = dict(observed=self.now, partial=False, threads=[self.thread])

    def payload(self):
        return bridge.pack(self.data, self.home, self.now)

    def test_no_paths_or_text_in_index(self):
        first = self.payload()
        self.assertNotEqual(first, self.payload())
        for text in (self.key, self.project, "sky.mp4", "Try-3", "Never open"):
            self.assertNotIn(text, first.decode())
        info = json.loads(first)["threads"][0]
        self.assertTrue(info["mark"])
        self.assertEqual(len(info["events"][0]["outputs"]), 1)

    def test_opaque_child_veto_and_missing_pin(self):
        self.event["cited"] = ["Try-3"]
        self.event["pins"] = ["Try-3/take4"]
        def tokens():
            raw = self.payload()
            self.assertNotIn(b"take4", raw)
            self.assertNotIn(b"Try-3", raw)
            return json.loads(raw)["threads"][0]["events"][0]["cited"]
        self.assertEqual(len(tokens()), 3)
        self.event["partial"] = True
        self.assertEqual(len(tokens()), 1)
        self.event["partial"] = False
        self.event["pins"].append("Try-3")
        self.assertEqual(len(tokens()), 1)
        self.event["pins"] = ["Try-3/a/b"]
        with self.assertRaises(ValueError):
            self.payload()

    def test_reject_extra_input_or_paths(self):
        self.thread["text"] = "not accepted"
        with self.assertRaises(ValueError):
            self.payload()
        del self.thread["text"]
        symlink = self.art.with_name("link.mp4")
        symlink.symlink_to(self.art)
        self.event["outputs"] = ["../sky.mp4", "link.mp4", "/tmp/demo", ".env", "a:b"]
        self.assertEqual(json.loads(self.payload())["threads"][0]["events"][0]["outputs"], [])
        self.event["outputs"] = ["sky.mp4"]
        self.event["end"] = self.now-10
        self.assertEqual(json.loads(self.payload())["threads"][0]["events"][0]["outputs"], [])

    def test_private_install_and_foreign_target(self):
        payload = self.payload()
        path = self.root / bridge.INDEX
        bridge.install(self.home, payload, False)
        self.assertEqual(path.read_bytes(), payload)
        self.assertEqual(path.stat().st_mode & 0o077, 0)
        with self.assertRaises(FileExistsError):
            bridge.install(self.home, self.payload(), False)
        bridge.install(self.home, self.payload(), True)
        self.assertNotEqual(path.read_bytes(), payload)
        path.write_text('{"unrelated":true}')
        with self.assertRaises(ValueError):
            bridge.install(self.home, payload, True)
        self.assertEqual(path.read_text(), '{"unrelated":true}')

    def test_duplicate_or_future(self):
        with self.assertRaises(ValueError):
            json.loads('{"x":0,"x":1}', object_pairs_hook=bridge.distinct)
        self.data["observed"] += 10
        with self.assertRaises(ValueError):
            self.payload()


if __name__ == "__main__":
    unittest.main()
