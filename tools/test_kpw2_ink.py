"""Exercise the sender offline, without touching SSH, the reader or real state."""

import io
import json
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch

if __package__:
    from . import kpw2_ink as ink
else:
    import kpw2_ink as ink


class SenderTest(unittest.TestCase):
    def test_closed_pipe_during_send_does_not_kill_sender(self):
        def interrupted(child):
            child.wait(timeout=3)
            child.stdin.write(b"frame\n")
            child.stdin.flush()

        with patch.object(ink, "stream", side_effect=interrupted):
            ink.connect([sys.executable, "-B", "-c", "pass"])

    def test_pin_does_not_move_with_dhcp(self):
        argv = ink.ssh("10.0.0.2")
        self.assertIn("root@10.0.0.2", argv)
        self.assertIn("HostKeyAlias=kpw2-board", argv)
        interactive = ink.ssh_args("10.0.0.3")
        self.assertIn("HostKeyAlias=kpw2-board", interactive)
        self.assertIn(str(ink.KEY), interactive)
        self.assertNotIn(ink.RECEIVER, interactive)
        self.assertEqual(interactive[-1], "root@10.0.0.3")
        self.assertIn("StrictHostKeyChecking=yes", argv)
        self.assertIn("BatchMode=yes", argv)
        for invalid in ("8.8.8.8", "127.0.0.1", "example.test", "-oProxyCommand=x"):
            with self.assertRaises(ValueError):
                ink.ssh(invalid)

    def test_service_refuses_fixtures_and_redirects(self):
        for code, fixture in ((302, False), (200, True)):
            with patch.object(ink, "TOKEN") as token, patch.object(ink.http.client, "HTTPConnection") as client:
                token.read_text.return_value = "fake"
                response = client.return_value.getresponse.return_value
                response.status = code
                response.read.return_value = json.dumps({"version": 1, "fixture": fixture,
                    "view": {"mode": "idle", "source_fresh": True}})
                self.assertEqual(ink.sample(), {"mode": "offline", "pages": []})
                client.assert_called_once_with("127.0.0.1", 18404, timeout=6)
                client.return_value.request.assert_called_once_with(
                    "GET", "/v1/status", headers={"Authorization": "Bearer fake"})
                client.return_value.close.assert_called_once()

    def test_visibility_and_message_framing(self):
        child = SimpleNamespace(stdin=io.BytesIO(), stdout=io.BytesIO(b"hidden\nvisible\nhidden\n"))
        data = {"mode": "work", "pages": [{"title": "A\nB '\\$()"}]}
        with patch.object(ink.select, "select", return_value=([1], [], [])), \
             patch.object(ink.time, "sleep"), patch.object(ink, "sample", return_value=data) as sample:
            ink.stream(child)
        sample.assert_called_once()
        first, middle, last = child.stdin.getvalue().splitlines()
        self.assertEqual(first + last, b"")
        self.assertEqual(json.loads(middle), data)

    def test_graphs_hold_but_requests_and_privacy_change_immediately(self):
        old = {"mode": "work", "metrics": {"cpu": 17}, "stats": {"today_minutes": 5},
               "pages": [{"state": "working"}]}
        current = {"mode": "work", "metrics": {"cpu": 76}, "stats": {"today_minutes": 6},
                   "pages": [{"state": "approval"}]}
        expected = dict(old, pages=current["pages"])
        self.assertEqual(json.loads(ink.frame(current.copy(), old, True)), expected)
        self.assertEqual(json.loads(ink.frame(current.copy(), old, False)), current)
        away = {"mode": "away", "pages": []}
        self.assertEqual(json.loads(ink.frame(away.copy(), old, True)), away)


if __name__ == "__main__":
    unittest.main()
