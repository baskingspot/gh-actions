"""Tests for report_maintenance.py. They need no network."""

import unittest
from typing import Any

import report_maintenance as rm


class ExtractReasonTest(unittest.TestCase):
    def test_prefers_a_compiler_error_over_a_format_notice(self) -> None:
        log = (
            "2026-12-14T23:00:00.0000000Z \x1b[31mwould format: src/lint.zig\x1b[0m\n"
            "2026-12-14T23:00:01.0000000Z src/main.zig:12:4: error: bad type\n"
        )
        self.assertEqual(rm.extract_reason(log), "src/main.zig:12:4: error: bad type")

    def test_test_runner_pass_lines_are_not_reasons(self) -> None:
        log = (
            "testingx: 549 passed, 0 failed, 0 skipped (of 549 total)\n"
            "error: recipe `test` failed on line 42 with exit code 2\n"
        )
        self.assertEqual(
            rm.extract_reason(log),
            "error: recipe `test` failed on line 42 with exit code 2",
        )

    def test_lint_notice_is_used_when_nothing_else_matches(self) -> None:
        log = "would format: src/capi.zig\nerror: recipe `lint-zig` failed\n"
        self.assertEqual(rm.extract_reason(log), "would format: src/capi.zig")

    def test_ziglint_rule_is_used(self) -> None:
        log = "Z039: src/Decl.zig:1: import block is not sorted\n"
        self.assertEqual(
            rm.extract_reason(log),
            "Z039: src/Decl.zig:1: import block is not sorted",
        )

    def test_github_error_line_is_used(self) -> None:
        log = (
            "##[error]Process completed with exit code 1.\n"
            '2026-12-14T23:00:00Z gh: Expected branch to point to "abc" but it did not.\n'
        )
        self.assertEqual(
            rm.extract_reason(log),
            'gh: Expected branch to point to "abc" but it did not.',
        )

    def test_returns_fallback_when_log_has_nothing_usable(self) -> None:
        self.assertEqual(
            rm.extract_reason("##[error]Process completed.\n"), "see the job log"
        )

    def test_long_reason_is_truncated(self) -> None:
        log = "src/main.zig:1:1: error: " + "x" * 300
        reason = rm.extract_reason(log)
        self.assertLessEqual(len(reason), rm.MAX_REASON)
        self.assertTrue(reason.endswith("…"))


class RenderTest(unittest.TestCase):
    def test_body_has_one_row_per_failure(self) -> None:
        failures = [
            rm.Failure(
                "deps image",
                "Run the repo's CI",
                "src/a.zig:1: error: bad | thing",
                "https://example.test/job/1",
            ),
            rm.Failure(
                "pins release-probe",
                "Run the repo's CI",
                "`error`",
                "https://example.test/job/2",
            ),
        ]
        body = rm.render_body("123", "https://example.test/run/123", failures)
        self.assertIn("failed 2 jobs", body)
        self.assertIn("| `deps image` | Run the repo's CI |", body)
        self.assertIn("bad \\| thing", body)
        self.assertIn("[log](https://example.test/job/1)", body)
        self.assertIn("'error'", body)

    def test_one_failure_is_singular(self) -> None:
        body = rm.render_body(
            "123",
            "https://example.test/run/123",
            [rm.Failure("discover", "", "boom", "u")],
        )
        self.assertIn("failed 1 job.", body)

    def test_clean_body_names_the_run(self) -> None:
        self.assertEqual(
            rm.clean_body("123", "https://example.test/run/123"),
            "Maintenance run [123](https://example.test/run/123) completed with no failed jobs.\n",
        )


class FakeIssues:
    def __init__(self, issues: list[dict[str, Any]]) -> None:
        self.issues = issues
        self.calls: list[tuple[str, str, dict[str, Any] | None]] = []

    def json(self, method: str, path: str, body: dict[str, Any] | None = None) -> Any:
        self.calls.append((method, path, body))
        if method == "POST":
            return {"html_url": "https://example.test/issues/9"}
        if method == "PATCH":
            return {"html_url": "https://example.test/issues/4"}
        return {}

    def paginated(self, path: str) -> list[Any]:
        self.calls.append(("GET", path, None))
        return self.issues

    def text(self, path: str) -> str:
        return ""


class FindIssueTest(unittest.TestCase):
    def test_ignores_pull_requests_and_other_titles(self) -> None:
        issues = [
            {"title": rm.TITLE, "number": 1, "pull_request": {}},
            {"title": "other", "number": 2},
            {"title": rm.TITLE, "number": 3, "state": "open"},
        ]
        self.assertEqual(rm.find_issue(issues), issues[2])


class SyncIssueTest(unittest.TestCase):
    def test_creates_an_issue_when_none_exists(self) -> None:
        client = FakeIssues([])
        result = rm.sync_issue(client, "o/r", "body", 2, False)
        self.assertIn("created", result)
        self.assertEqual(client.calls[-1][0], "POST")
        body = client.calls[-1][2]
        assert body is not None
        self.assertEqual(body["title"], rm.TITLE)

    def test_reopens_and_updates_an_existing_issue(self) -> None:
        issue = {"title": rm.TITLE, "number": 4, "state": "closed"}
        client = FakeIssues([issue])
        result = rm.sync_issue(client, "o/r", "body", 1, False)
        self.assertIn("updated", result)
        method, path, body = client.calls[-1]
        self.assertEqual(method, "PATCH")
        self.assertEqual(path, "repos/o/r/issues/4")
        self.assertEqual(body, {"state": "open", "body": "body"})

    def test_closes_an_open_issue_when_clean(self) -> None:
        issue = {"title": rm.TITLE, "number": 4, "state": "open"}
        client = FakeIssues([issue])
        result = rm.sync_issue(client, "o/r", "clean", 0, False)
        self.assertIn("closed", result)
        self.assertEqual(client.calls[-1][2], {"state": "closed", "body": "clean"})

    def test_does_nothing_when_clean_and_closed(self) -> None:
        issue = {"title": rm.TITLE, "number": 4, "state": "closed"}
        client = FakeIssues([issue])
        result = rm.sync_issue(client, "o/r", "clean", 0, False)
        self.assertEqual(result, "no open issue")
        self.assertEqual([call[0] for call in client.calls], ["GET"])

    def test_dry_run_never_writes(self) -> None:
        client = FakeIssues([{"title": rm.TITLE, "number": 4, "state": "open"}])
        rm.sync_issue(client, "o/r", "body", 1, True)
        self.assertEqual([call[0] for call in client.calls], ["GET"])


class JsonClient:
    def __init__(self, jobs: list[dict[str, Any]], log: str) -> None:
        self.jobs = jobs
        self.log = log

    def json(self, method: str, path: str, body: dict[str, Any] | None = None) -> Any:
        return {"jobs": self.jobs}

    def paginated(self, path: str) -> list[Any]:
        return []

    def text(self, path: str) -> str:
        return self.log


class CollectFailuresTest(unittest.TestCase):
    def test_filters_report_and_passing_jobs(self) -> None:
        jobs = [
            {"name": "report", "conclusion": "failure", "id": 1, "html_url": "u"},
            {"name": "deps image", "conclusion": "success", "id": 2, "html_url": "u"},
            {
                "name": "deps grpc",
                "conclusion": "failure",
                "id": 3,
                "html_url": "https://example.test/job/3",
                "steps": [
                    {"name": "Checkout", "conclusion": "success"},
                    {"name": "Run the repo's CI", "conclusion": "failure"},
                ],
            },
        ]
        client = JsonClient(jobs, "src/main.zig:1:2: error: boom\n")
        failures = rm.collect_failures(client, "o/r", "123")
        self.assertEqual(len(failures), 1)
        self.assertEqual(failures[0].name, "deps grpc")
        self.assertEqual(failures[0].steps, "Run the repo's CI")
        self.assertEqual(failures[0].reason, "src/main.zig:1:2: error: boom")


if __name__ == "__main__":
    unittest.main()
