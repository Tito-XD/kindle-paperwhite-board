"""Offline checks for the shell helpers. Neither SSH nor HTTP runs here."""

import io
import json
import unittest
from unittest.mock import patch

if __package__:
    from . import kpw2_cli as cli
else:
    import kpw2_cli as cli


class CommandTest(unittest.TestCase):
    def test_missing_or_invalid_address_prevents_network_or_token_access(self):
        for value in ("", "example.test", "127.0.0.1", "8.8.8.8", "10.0.0.1@example.test"):
            with self.subTest(host=value), patch.dict(cli.os.environ, {"KPW2_HOST": value}), \
                 patch.object(cli, "push") as push, patch.object(cli.os, "execv") as execute:
                for args in (["push", "memo"], ["ssh"]):
                    with self.assertRaises(SystemExit):
                        cli.main(args)
                push.assert_not_called()
                execute.assert_not_called()

    def test_token_from_file_never_appears_in_output_or_process_arguments(self):
        env = {"KPW2_HOST": "10.0.0.2", "KPW2_TOKEN_FILE": "/test/token"}
        text = "给明天的提醒\n第二行"
        result = {"ok": True, "memo": {"id": 7, "text": text, "priority": 2}}
        with patch.dict(cli.os.environ, env), patch.object(cli.Path, "read_text", return_value="test-only\n"), \
             patch.object(cli.http.client, "HTTPConnection") as client, patch.object(cli.os, "execv") as execute, \
             patch("sys.stdout", new_callable=io.StringIO) as output:
            response = client.return_value.getresponse.return_value
            response.status = 200
            response.read.return_value = json.dumps(dict(result, extra="test-only"))
            cli.main(["push", text, "2"])
            self.assertEqual(json.loads(output.getvalue()), result)
            execute.assert_not_called()
            client.assert_called_once_with("10.0.0.2", 8787, timeout=15)
            method, path, body, headers = client.return_value.request.call_args.args
            self.assertEqual((method, path), ("POST", "/api/v1/message"))
            self.assertEqual(json.loads(body), {"text": text, "priority": 2})
            self.assertEqual(headers["Authorization"], "Bearer test-only")
            client.return_value.close.assert_called_once()

    def test_no_redirect_or_multiple_token_lines(self):
        with patch.object(cli.http.client, "HTTPConnection") as client, \
             patch.object(cli.Path, "read_text", side_effect=["first\nsecond", "test-only"]):
            with self.assertRaises(ValueError):
                cli.push("10.0.0.2", "memo", 0)
            client.assert_not_called()
            client.return_value.getresponse.return_value.status = 302
            with self.assertRaisesRegex(SystemExit, "302"):
                cli.push("10.0.0.2", "memo", 0)
            client.return_value.request.assert_called_once()
            client.return_value.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
