#!/usr/bin/env python3
"""Record a maintain run's failed jobs in one rolling issue.

    report_maintenance.py --repo baskingspot/gh-actions --run-id 123

Reads the run's jobs and failed job logs through the Actions API, extracts one
useful error line per job, and creates, updates, reopens, or closes the issue
titled `maintain: failed jobs`. Needs GH_TOKEN with actions read and issues
write on the repository. --dry-run prints the result without changing the
issue.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Any, Protocol

API = "https://api.github.com"
TITLE = "maintain: failed jobs"
REPORT_JOB = "report"
FAILED_CONCLUSIONS = {
    "failure",
    "cancelled",
    "timed_out",
    "action_required",
    "startup_failure",
}
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
TIMESTAMP_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\S+ ")
COMPILER_ERROR_RE = re.compile(r":\s+error:\s+")
TOOL_ERROR_RE = re.compile(r"^(?:[A-Z]\d+:|would format:|gh: )")
MAX_REASON = 160


@dataclass(frozen=True)
class Failure:
    name: str
    steps: str
    reason: str
    url: str


class NoAuthRedirect(urllib.request.HTTPRedirectHandler):
    """Follow a log download redirect without sending the API token."""

    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: Any,
        code: int,
        msg: str,
        headers: Any,
        newurl: str,
    ) -> urllib.request.Request:
        headers = {
            key: value
            for key, value in req.headers.items()
            if key.lower() != "authorization"
        }
        return urllib.request.Request(newurl, headers=headers, method=req.get_method())


class Client:
    def __init__(self, token: str) -> None:
        self.token = token
        self.opener = urllib.request.build_opener(NoAuthRedirect)

    def _request(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
        accept: str = "application/vnd.github+json",
    ) -> bytes:
        url = path if path.startswith("https://") else f"{API}/{path.lstrip('/')}"
        data = None
        headers = {
            "Accept": accept,
            "Authorization": f"Bearer {self.token}",
            "User-Agent": "baskingspot-maintain",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        request = urllib.request.Request(url, data=data, headers=headers, method=method)
        with self.opener.open(request, timeout=60) as response:
            return response.read()

    def json(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
    ) -> Any:
        return json.loads(self._request(method, path, body))

    def paginated(self, path: str) -> list[Any]:
        sep = "&" if "?" in path else "?"
        items: list[Any] = []
        page = 1
        while True:
            chunk = self.json("GET", f"{path}{sep}per_page=100&page={page}")
            items.extend(chunk)
            if len(chunk) < 100:
                return items
            page += 1

    def text(self, path: str) -> str:
        return self._request("GET", path).decode("utf-8", "replace")


class GitHub(Protocol):
    def json(
        self, method: str, path: str, body: dict[str, Any] | None = None
    ) -> Any: ...

    def paginated(self, path: str) -> list[Any]: ...

    def text(self, path: str) -> str: ...


def clean_line(line: str) -> str:
    line = ANSI_RE.sub("", line.replace("\r", ""))
    return TIMESTAMP_RE.sub("", line).strip()


def truncate(text: str) -> str:
    text = re.sub(r"\s+", " ", text).strip()
    if len(text) > MAX_REASON:
        return text[: MAX_REASON - 1].rstrip() + "…"
    return text


def extract_reason(log_text: str) -> str:
    """The most useful error line from a failed job's log."""
    candidates: list[tuple[int, str]] = []
    for raw in log_text.splitlines():
        line = clean_line(raw)
        if not line or line.startswith("##["):
            continue
        if "testingx:" in line and re.search(r"\d+ passed, \d+ failed", line):
            continue
        if COMPILER_ERROR_RE.search(line) or line.startswith("gh: "):
            candidates.append((0, line))
        elif line.startswith(("error: ", "fatal: ", "Error: ")):
            if line.startswith("error: recipe "):
                candidates.append((3, line))
            elif "Process completed" not in line:
                candidates.append((1, line))
        elif TOOL_ERROR_RE.match(line):
            candidates.append((2, line))
    if candidates:
        _, line = min(candidates, key=lambda candidate: candidate[0])
        return truncate(line)
    return "see the job log"


def failure_from_job(client: GitHub, repo: str, job: dict[str, Any]) -> Failure:
    failed_steps = [
        step["name"]
        for step in job.get("steps", [])
        if step.get("conclusion") in FAILED_CONCLUSIONS
    ]
    step_text = ", ".join(failed_steps) if failed_steps else job.get("conclusion", "")
    try:
        log = client.text(f"repos/{repo}/actions/jobs/{job['id']}/logs")
        reason = extract_reason(log)
    except (urllib.error.URLError, TimeoutError):
        reason = "log unavailable"
    return Failure(
        name=job["name"],
        steps=step_text,
        reason=reason,
        url=job["html_url"],
    )


def collect_failures(client: GitHub, repo: str, run_id: str) -> list[Failure]:
    jobs: list[dict[str, Any]] = []
    page = 1
    while True:
        data = client.json(
            "GET",
            f"repos/{repo}/actions/runs/{run_id}/jobs"
            f"?filter=latest&per_page=100&page={page}",
        )
        chunk = data["jobs"]
        jobs.extend(chunk)
        if len(chunk) < 100:
            break
        page += 1
    failed = [job for job in jobs if is_failed(job)]
    failures = [failure_from_job(client, repo, job) for job in failed]
    return sorted(failures, key=lambda failure: failure.name)


def escape_cell(text: str) -> str:
    return (
        text.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace("|", "\\|")
        .replace("`", "'")
        .replace("\n", " ")
    )


def render_body(run_id: str, run_url: str, failures: list[Failure]) -> str:
    count = len(failures)
    noun = "job" if count == 1 else "jobs"
    lines = [
        f"Maintenance run [{run_id}]({run_url}) failed {count} {noun}.",
        "",
        "| Job | Failed step | Reason | Link |",
        "| --- | --- | --- | --- |",
    ]
    for failure in failures:
        lines.append(
            f"| `{escape_cell(failure.name)}` | {escape_cell(failure.steps)} | "
            f"{escape_cell(failure.reason)} | [log]({failure.url}) |"
        )
    return "\n".join(lines) + "\n"


def clean_body(run_id: str, run_url: str) -> str:
    return f"Maintenance run [{run_id}]({run_url}) completed with no failed jobs.\n"


def find_issue(issues: list[dict[str, Any]]) -> dict[str, Any] | None:
    for issue in issues:
        if issue.get("title") == TITLE and "pull_request" not in issue:
            return issue
    return None


def is_failed(job: dict[str, Any]) -> bool:
    return job.get("name") != REPORT_JOB and job.get("conclusion") in FAILED_CONCLUSIONS


def sync_issue(
    client: GitHub,
    repo: str,
    body: str,
    failed_count: int,
    dry_run: bool,
) -> str:
    issues = client.paginated(f"repos/{repo}/issues?state=all")
    issue = find_issue(issues)
    if failed_count:
        if issue is None:
            if dry_run:
                return f"would create issue {TITLE!r}"
            created = client.json(
                "POST", f"repos/{repo}/issues", {"title": TITLE, "body": body}
            )
            return f"created {created['html_url']}"
        if dry_run:
            return f"would update issue #{issue['number']}"
        updated = client.json(
            "PATCH",
            f"repos/{repo}/issues/{issue['number']}",
            {"state": "open", "body": body},
        )
        return f"updated {updated['html_url']}"
    if issue is None or issue.get("state") == "closed":
        return "no open issue"
    if dry_run:
        return f"would close issue #{issue['number']}"
    closed = client.json(
        "PATCH",
        f"repos/{repo}/issues/{issue['number']}",
        {"state": "closed", "body": body},
    )
    return f"closed {closed['html_url']}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN")
    if not token:
        sys.exit("GH_TOKEN is not set")
    client = Client(token)
    failures = collect_failures(client, args.repo, args.run_id)
    run_url = f"https://github.com/{args.repo}/actions/runs/{args.run_id}"
    body = (
        render_body(args.run_id, run_url, failures)
        if failures
        else clean_body(args.run_id, run_url)
    )
    result = sync_issue(client, args.repo, body, len(failures), args.dry_run)
    print(result)
    if args.dry_run:
        sys.stdout.write(body)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
