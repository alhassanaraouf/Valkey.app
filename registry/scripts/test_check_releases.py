"""Offline checks: never invoke gh, even on failure."""
import json
import unittest
from unittest.mock import patch

import check_releases as tracker


def releases(*tags):
    return [dict(tag_name=tag, draft=False, prerelease=False) for tag in tags]


def entries(*versions):
    return [dict(version=v) for v in versions]


class CheckReleases(unittest.TestCase):
    def test_lines_gaps_numeric_sort_and_history(self):
        known = entries("8.0.8", "8.0.10", "9.2.1")
        upstream = releases("9.3.1", "8.0.10", "8.0.9", "8.0.11", "9.3.0",
                            "7.2.21", "8.0.7", "9.1.8", "9.2.0", "10.0.0", "9.2.2")
        self.assertEqual(tracker.missing("valkey", known, upstream),
                         ["8.0.9", "8.0.11", "9.2.2", "9.3.0", "9.3.1", "10.0.0"])

    def test_stable_only(self):
        upstream = releases("2.0.0", "2.0.1", "v1.1.0", "1.1.0", "v1.1.1",
                            "1.2.0-rc1", "unstable", "1.3", "1.2.3+build")
        upstream[0]["draft"] = True
        upstream[1]["prerelease"] = True
        self.assertEqual(tracker.missing("json", entries("1.0.0"), upstream),
                         ["1.1.0", "v1.1.1"])

    def test_missing_baseline_fails_instead_of_backfilling(self):
        with self.assertRaises(ValueError):
            tracker.missing("search", [], releases("1.1.0"))

    @patch.object(tracker.subprocess, "check_output")
    def test_paginated_report(self, gh):
        registry = {"versions": entries("9.2.1"), "modules": [
            dict(name=name, version="1.0.9") for name in ("json", "bloom", "bloom", "search")
        ]}
        gh.side_effect = [json.dumps([[], releases("9.2.2")])] + [
            json.dumps([releases("1.0.8", "1.0.9"), releases("1.0.10", "v1.0.10")])
        ] * 3
        body = tracker.report(registry, "owner/repo")
        self.assertEqual(body.count("publish-module.yml"), 3)
        self.assertIn("owner/repo/actions/workflows/publish-valkey.yml", body)
        for name in ("json", "bloom", "search"):
            self.assertIn(f"valkey-io/valkey-{name}/releases/tag/1.0.10", body)
        for call in gh.call_args_list:
            self.assertIn("--paginate", call.args[0])
            self.assertIn("--slurp", call.args[0])

    @patch.object(tracker.subprocess, "run")
    @patch.object(tracker.subprocess, "check_output")
    def test_issue_lifecycle(self, gh, run):
        body = tracker.MARKER + "\nnew versions"
        issue = dict(number=42, body=body, state="open", user={"login": "github-actions[bot]"})
        unrelated = [dict(issue, user={"login": "human"}), dict(issue, pull_request={})]

        def sync(report, *existing):
            gh.return_value = json.dumps([unrelated, existing])
            run.reset_mock()
            tracker.sync_issue("org/app", report)

        sync("")
        run.assert_not_called()
        sync(body)
        run.assert_called_once()
        self.assertIn("POST", run.call_args.args[0])
        sync(body, issue)
        run.assert_not_called()
        sync(body + " updated", issue)
        self.assertIn("PATCH", run.call_args.args[0])
        self.assertIn("repos/org/app/issues/42", run.call_args.args[0])
        self.assertEqual(json.loads(run.call_args.kwargs["input"])["body"], body + " updated")
        sync("", issue)
        self.assertEqual(json.loads(run.call_args.kwargs["input"])["state"], "closed")
        sync("", dict(issue, state="closed"))
        run.assert_not_called()
        sync(body, dict(issue, state="closed"))
        self.assertEqual(json.loads(run.call_args.kwargs["input"])["state"], "open")


if __name__ == "__main__":
    unittest.main()
