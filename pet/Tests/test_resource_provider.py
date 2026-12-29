"""Offline tests. No service, installed executable, ledger or user data."""
import json
import sys
import tempfile
import unittest
import uuid
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from resource_provider import Proof, ResourceProvider, Snapshot, Unavailable, temporary_example


class Wire:
    def __init__(self):
        self.ops = []
        self.change = lambda: None
        self.request = False
        self.fail = False
        self.ticket = str(uuid.uuid4())
        self.proofs = []

    def __call__(self, message):
        op = message["op"]
        self.ops.append(op)
        if op == "offer":
            self.offer = message
            return dict(id=str(uuid.uuid4()), key=str(uuid.uuid4()) * 2, state="watching")
        if op == "report":
            self.facts = message["facts"]
            if not self.request:
                return dict(state="watching")
            self.change()
            return dict(state="return", revision=str(self.facts["revision"]), receipt=self.ticket)
        if op != "verify" or message["receipt"] != self.ticket:
            raise AssertionError()
        if self.fail:
            raise OSError(message["key"])
        self.proofs.append(message["proof"])
        if not message["proof"]["released"]:
            return dict(state="pending")
        return dict(state="closed" if len(self.proofs) > 1 else "verifying")


class Checks(unittest.TestCase):
    def setUp(self):
        self.wire = Wire()
        self.s = Snapshot("generation", 1, True, 0, False, False, False, False, False,
                          True, True, True)
        self.releases = []

    def owner(self, **opts):
        args = dict(name="临时文件", task="验证", kind="storage", adopted=True, temporary=True,
                    snapshot=lambda: self.s, release=self.releases.append,
                    verify=lambda g: Proof(g in self.releases, True, True, False),
                    _transport=self.wire)
        args.update(opts)
        return ResourceProvider(**args)

    def test_loan_and_confirm(self):
        with tempfile.TemporaryDirectory() as directory:
            old, tempfile.tempdir = tempfile.tempdir, directory
            try:
                p, f = temporary_example(_transport=self.wire)
                with f:
                    with p.borrow():
                        self.assertEqual(p.poll(), "watching")
                        self.assertEqual(self.wire.facts["users"], 1)
                    self.assertFalse(f.closed)
                    self.wire.request = True
                    self.assertEqual(p.poll(), "verifying")
                    self.assertTrue(f.closed)
                    self.assertEqual(p.poll(), "closed")
                    self.assertEqual(self.wire.ops, ["offer", "report", "report", "verify", "verify"])
                    with self.assertRaises(Unavailable), p.borrow():
                        pass
            finally:
                tempfile.tempdir = old

    def test_adoption(self):
        with self.assertRaises(ValueError):
            self.owner(adopted=None)
        p = self.owner()
        self.assertEqual(p.poll(), "watching")
        self.assertTrue(self.wire.offer["adopted"])
        self.assertFalse(self.releases)
        self.assertNotIn("key", self.wire.offer)
        self.assertNotIn("instance", self.wire.facts)

    def test_blockers(self):
        self.wire.request = True
        for field in ("finished", "busy", "queued", "writing", "restarting", "protected",
                      "exclusive", "canReturn", "canVerify", "users"):
            with self.subTest(field=field):
                s = replace(self.s, **{field: 1 if field == "users" else not getattr(self.s, field)})
                self.assertEqual(self.owner(snapshot=lambda: s).poll(), "pending")
        self.assertEqual(self.owner(temporary=False).poll(), "pending")
        self.assertFalse(self.releases)

    def test_change_during_request(self):
        self.wire.request = True
        for change in [dict(users=1), dict(queued=True), dict(writing=True), dict(revision=3),
                       dict(instance="replacement"), dict(busy=0)]:
            original = self.s
            self.wire.change = lambda: setattr(self, "s", replace(original, **dict({"revision": 2}, **change)))
            p = self.owner()
            try:
                p.poll()
            except Unavailable:
                pass
            self.s = original
            self.assertEqual(p.poll(), "pending")
            self.assertFalse(self.releases)

    def test_brief_loan(self):
        p = self.owner()
        def loan():
            with p.borrow():
                pass
        self.wire.change = loan
        self.wire.request = True
        self.assertEqual(p.poll(), "pending")
        self.assertFalse(self.releases)

    def test_negative_users_cannot_cancel_a_loan(self):
        self.wire.request = True
        self.s = replace(self.s, users=-1)
        p = self.owner()
        with p.borrow(), self.assertRaises(Unavailable):
            p.poll()
        self.assertFalse(self.wire.ops)
        self.assertFalse(self.releases)

    def test_stale_ticket(self):
        self.wire.request = True
        with patch("resource_provider.time.time", side_effect=[1000, 1021]):
            self.assertEqual(self.owner().poll(), "pending")
        self.assertFalse(self.releases)

    def test_report_disconnect(self):
        self.wire.request = True
        def offline():
            raise OSError()
        self.wire.change = offline
        with self.assertRaises(Unavailable):
            self.owner().poll()
        self.assertFalse(self.releases)
        self.assertFalse(self.wire.proofs)

    def test_verify_disconnect(self):
        p = self.owner()
        self.wire.request = self.wire.fail = True
        with self.assertRaises(Unavailable) as caught:
            p.poll()
        self.assertIsNone(caught.exception.__context__)
        self.wire.fail = False
        self.assertEqual(p.poll(), "verifying")
        self.assertEqual(self.releases, ["generation"])
        self.assertEqual(self.wire.ops.count("report"), 1)

    def test_uncertain_release(self):
        def release(g):
            self.releases.append(g)
            raise RuntimeError()
        p = self.owner(release=release)
        self.wire.request = True
        with self.assertRaises(Unavailable):
            p.poll()
        self.assertEqual(p.poll(), "verifying")
        self.assertEqual(self.releases, ["generation"])

    def test_invalid_receipt(self):
        self.wire.request = True
        self.wire.ticket = "invalid"
        with self.assertRaises(Unavailable):
            self.owner().poll()
        self.assertFalse(self.releases)

    def test_relative_path(self):
        with self.assertRaises(Unavailable):
            self.owner(_transport=None, executable="DustkeeperPet")

    def test_packaged_client_stdin_only(self):
        with tempfile.TemporaryDirectory() as directory:
            contents = Path(directory).resolve() / "DustkeeperPet.app" / "Contents"
            client = contents / "MacOS" / "DustkeeperPet"
            client.parent.mkdir(parents=True)
            client.touch()
            module = contents / "Resources" / "resource_provider.py"
            def fake(args, **kwargs):
                self.assertEqual(args, [str(client), "--resource"])
                self.assertEqual(set(kwargs["env"]), {"PATH"})
                response = self.wire(json.loads(kwargs["input"]))
                return SimpleNamespace(returncode=0, stdout=json.dumps(response).encode())
            with patch("resource_provider.__file__", str(module)), patch("subprocess.run", fake):
                p = self.owner(_transport=None)
                self.assertEqual(p.poll(), "watching")
                client.write_bytes(b"changed")
                self.wire.request = True
                with self.assertRaises(Unavailable):
                    p.poll()
                self.assertFalse(self.releases)


if __name__ == "__main__":
    unittest.main()
