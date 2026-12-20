"""Synthetic, offline fixtures for the Kindle status projection."""

import copy
import json
import unittest

if __package__:
    from .kpw2_snapshot import compact
else:
    from kpw2_snapshot import compact


def fixture():
    return {
        "version": 1,
        "settings": {"show_title": True, "token": "PRIVATE"},
        "view": {
            "mode": "work", "now": 1000.5, "source_fresh": True, "statistics_live": True,
            "presence": {"available": True, "locked": False, "away": False},
            "pages": [{
                "source": "opencode", "state": "working", "session_id": "PRIVATE",
                "title": "中文\n标题\u202e", "project": "/PRIVATE/demo", "elapsed_seconds": 119.9,
                "detail_kind": "step", "detail_id": "PRIVATE", "detail": "检查\x00排版",
                "progress": {"kind": "plan", "completed": 2, "total": 4, "label": "PRIVATE"},
            }],
            "summary": {"done": 2, "needs_you": 1, "away_seconds": 611},
            "stats": {
                "completed_today": 4, "today_seconds": 180,
                "per_source": {
                    "claude": {"completed": 3, "seconds": 100.9},
                    "opencode": {"completed": 1, "seconds": 171, "id": "PRIVATE"},
                    "PRIVATE": {"completed": 1, "seconds": 12},
                },
            },
            "metrics": {"cpu": 18.5, "memory": 0, "history": [
                {"at": 997, "cpu": 41, "memory": 60, "payload": "PRIVATE"},
                {"at": 990, "cpu": 11},
                {"at": 820.5, "cpu": 21},
                {"at": 821, "memory": 71.2},
                {"at": 1001, "cpu": 91},
            ]},
            "weather": {
                "enabled": True, "usable": True, "fresh": True, "updated_at": 990.5,
                "city": {"name": "武汉", "label": "PRIVATE"},
                "current": {"temperature_c": 17.8, "condition": "晴"},
            },
            "payload": {"chat": "PRIVATE"},
        },
    }


class SnapshotTest(unittest.TestCase):
    def test_projection_is_detached_and_timestamp_free(self):
        value = fixture()
        original = copy.deepcopy(value)
        snapshot = compact(value)
        self.assertEqual(value, original)
        self.assertEqual(snapshot["mode"], "work")
        self.assertEqual(snapshot["pages"], [{
            "source": "opencode", "state": "working", "project": "demo", "title": "中文 标题",
            "elapsed_minutes": 1, "detail": "检查排版", "completed": 2, "total": 4,
        }])
        self.assertEqual(snapshot["weather"], "武汉 晴 18°")
        self.assertEqual(snapshot["stats"], {
            "completed_today": 4, "today_minutes": 3,
            "per_source": [{"source": "opencode", "completed": 1, "minutes": 2},
                           {"source": "claude", "completed": 3, "minutes": 1}],
        })
        self.assertNotIn("done", snapshot)
        encoded = json.dumps(snapshot, allow_nan=False)
        for marker in ["PRIVATE", '"at"', '"now"', "updated_at", "null", "detail_id", "session_id"]:
            self.assertNotIn(marker, encoded)
        snapshot["pages"][0]["state"] = "error"
        self.assertEqual(compact(value), compact(original))

    def test_time_buckets_keep_gaps_and_newest_observation(self):
        metrics = compact(fixture())["metrics"]
        self.assertEqual(metrics, {
            "cpu": 19, "memory": 0,
            "history": [{"memory": 71}] + [{}] * 10 + [{"cpu": 41, "memory": 60}],
        })

    def test_privacy_and_stale_sources_cannot_replay_cached_work(self):
        for patch, expected in [
            ({"paused": True}, "paused"), ({"presence": {"locked": True}}, "paused"),
            ({"presence": {"available": False}}, "paused"), ({"presence": {"away": True}}, "paused"),
            ({"source_fresh": False}, "offline"), ({"display_hold": True}, "offline"),
            ({"mode": "away", "paused": True}, "away"), ({"mode": "new"}, "unknown"),
        ]:
            with self.subTest(patch=patch):
                value = fixture()
                value["view"].update(patch)
                result = compact(value)
                self.assertEqual(result["mode"], expected)
                self.assertEqual(result["pages"], [])
                self.assertNotIn("metrics", result)
                self.assertNotIn("opencode", json.dumps(result))
        for mode in ("idle", "quiet", "offline", "recap"):
            value = fixture()
            value["view"]["mode"] = mode
            self.assertEqual(compact(value)["pages"], [])
        recap = compact(value)
        self.assertEqual((recap["done"], recap["needs_you"], recap["away_minutes"]), (2, 1, 10))

    def test_priority_title_filter_guardians_and_limit(self):
        value = fixture()
        value["settings"]["show_title"] = False
        pages = value["view"]["pages"]
        pages.extend([
            {"source": "codex", "title": "Guardian review a1b2 c3d4", "state": "working"},
            {"source": "codex", "agent_kind": "guardian", "state": "error"},
            {"source": "workbuddy", "state": "question", "detail_kind": "question", "detail": "哪一项？"},
            {"source": "claude", "state": "approval", "detail_kind": "step", "detail": "PRIVATE"},
            {"source": "antigravity", "state": "new"},
        ])
        output = compact(value)["pages"]
        self.assertEqual([r["state"] for r in output], ["approval", "question", "working", "unknown"])
        self.assertEqual(output[0]["detail"], "")
        self.assertEqual(output[1]["detail"], "哪一项？")
        self.assertTrue(all(not r["title"] for r in output))
        value["settings"]["show_title"] = True
        value["view"]["pages"] = [dict(pages[0], title="中" * 512, detail="文" * 900)] * 20
        result = compact(value)
        self.assertEqual(len(result["pages"]), 6)
        self.assertLessEqual(len(result["pages"][0]["title"]), 128)
        self.assertLessEqual(len(result["pages"][0]["detail"]), 256)

    def test_missing_or_invalid_numbers_never_become_zero_or_fake_progress(self):
        value = fixture()
        view = value["view"]
        view.update(metrics={"cpu": True, "memory": float("nan")}, statistics_unavailable=True)
        page = view["pages"][0]
        page.update(elapsed_seconds=float("inf"))
        for plan in ({"kind": "tools", "completed": 20}, {"kind": "plan", "completed": 2, "total": 1},
                     {"kind": "plan", "completed": True}, {"kind": "plan", "completed": "3"}):
            page["progress"] = plan
            result = compact(value)
            self.assertNotIn("stats", result)
            self.assertNotIn("metrics", result)
            for key in ("elapsed_minutes", "completed", "total"):
                self.assertNotIn(key, result["pages"][0])
        page["progress"] = {"kind": "plan", "completed": 0}
        row = compact(value)["pages"][0]
        self.assertEqual(row["completed"], 0)
        self.assertNotIn("total", row)

    def test_weather_requires_valid_current_data(self):
        for flag in ({"stale": True}, {"usable": False}, {"enabled": False},
                     {"fresh": False}, {"current": {"temperature_c": None}}):
            value = fixture()
            value["view"]["weather"].update(flag)
            self.assertNotIn("weather", compact(value))

    def test_invalid_envelopes_and_missing_fields(self):
        for invalid in (None, {}, [], {"version": True, "view": {}}, {"version": 2, "view": {}},
                        {"version": 1, "view": []}):
            with self.assertRaises(ValueError):
                compact(invalid)
        self.assertEqual(compact({"version": 1, "view": {}}), {"mode": "offline", "pages": []})


if __name__ == "__main__":
    unittest.main()
