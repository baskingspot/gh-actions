#!/usr/bin/env python3
"""Render DEPENDENCIES.md from the default branch of every org repo.

    render_dependencies.py --out DEPENDENCIES.md

Reads build.zig.zon, flake.nix, workflow files, benchmark pins, and the nix
packaging files through the GitHub REST API. Needs GH_TOKEN with read access
to every repo in the org. The output is the page the maintain workflow commits
to baskingspot/internal.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import textwrap
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict
from collections.abc import Iterable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Protocol

ORG = "baskingspot"
API = "https://api.github.com"
CORE_MIN_CONSUMERS = 3
TAG_RE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)$")
CHECKOUT_USES_RE = re.compile(r"^\s*(?:-\s+)?uses:\s*['\"]?([^\s'\"]+)")
NIX_INPUT_RE = re.compile(r'github:baskingspot/nix(?:[?"#/]|$)')
ATTR_RE = r"\b{}\s*=\s*\"([^\"]+)\""


@dataclass(frozen=True)
class Repo:
    name: str
    default_branch: str


@dataclass(frozen=True)
class PackagePin:
    consumer: str
    dependency: str
    pin: str
    lazy: bool


@dataclass(frozen=True)
class BenchPin:
    consumer: str
    target: str
    relation: str
    pin: str


@dataclass
class OrgData:
    repos: list[Repo]
    package_pins: list[PackagePin] = field(default_factory=list)
    latest_releases: dict[str, str | None] = field(default_factory=dict)
    flakes: set[str] = field(default_factory=set)
    nix_input_repos: set[str] = field(default_factory=set)
    workflow_callers: set[str] = field(default_factory=set)
    release_callers: set[str] = field(default_factory=set)
    casks: list[str] = field(default_factory=list)
    nix_pins: list[tuple[str, str]] = field(default_factory=list)
    bench_pins: list[BenchPin] = field(default_factory=list)


class GitHub(Protocol):
    def repos(self) -> list[Repo]: ...

    def paths(self, repo: Repo) -> list[str]: ...

    def file(self, repo: Repo, path: str) -> str | None: ...

    def tags(self, repo: str) -> list[str]: ...


class GitHubAPI:
    def __init__(self, token: str, org: str = ORG) -> None:
        self.token = token
        self.org = org
        self._trees: dict[str, list[str]] = {}
        self._files: dict[tuple[str, str], str | None] = {}
        self._tags: dict[str, list[str]] = {}

    def _request(self, path: str, accept: str) -> bytes:
        url = f"{API}/{path.lstrip('/')}"
        request = urllib.request.Request(
            url,
            headers={
                "Accept": accept,
                "Authorization": f"Bearer {self.token}",
                "User-Agent": "baskingspot-maintain",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.read()

    def _json(self, path: str) -> Any:
        return json.loads(self._request(path, "application/vnd.github+json"))

    def _paginated(self, path: str) -> list[Any]:
        sep = "&" if "?" in path else "?"
        items: list[Any] = []
        page = 1
        while True:
            page_items = self._json(f"{path}{sep}per_page=100&page={page}")
            items.extend(page_items)
            if len(page_items) < 100:
                break
            page += 1
        return items

    def repos(self) -> list[Repo]:
        raw = self._paginated(f"orgs/{self.org}/repos?type=all")
        repos = [
            Repo(item["name"], item["default_branch"])
            for item in raw
            if not item.get("archived") and not item.get("fork")
        ]
        return sorted(repos, key=lambda repo: repo.name)

    def paths(self, repo: Repo) -> list[str]:
        cached = self._trees.get(repo.name)
        if cached is not None:
            return cached
        ref = urllib.parse.quote(repo.default_branch, safe="")
        tree = self._json(f"repos/{self.org}/{repo.name}/git/trees/{ref}?recursive=1")
        if tree.get("truncated"):
            raise RuntimeError(f"the git tree for {repo.name} is truncated")
        paths = sorted(item["path"] for item in tree["tree"] if item["type"] == "blob")
        self._trees[repo.name] = paths
        return paths

    def file(self, repo: Repo, path: str) -> str | None:
        key = (repo.name, path)
        if key in self._files:
            return self._files[key]
        quoted_repo = urllib.parse.quote(repo.name, safe="")
        quoted_path = urllib.parse.quote(path, safe="/")
        quoted_ref = urllib.parse.quote(repo.default_branch, safe="")
        url = (
            f"{API}/repos/{self.org}/{quoted_repo}/contents/{quoted_path}"
            f"?ref={quoted_ref}"
        )
        request = urllib.request.Request(
            url,
            headers={
                "Accept": "application/vnd.github.raw",
                "Authorization": f"Bearer {self.token}",
                "User-Agent": "baskingspot-maintain",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                text = response.read().decode("utf-8")
        except urllib.error.HTTPError as error:
            if error.code == 404:
                self._files[key] = None
                return None
            raise RuntimeError(
                f"reading {repo.name}:{path} failed with {error.code}"
            ) from error
        self._files[key] = text
        return text

    def tags(self, repo: str) -> list[str]:
        cached = self._tags.get(repo)
        if cached is not None:
            return cached
        items = self._paginated(f"repos/{self.org}/{repo}/tags")
        names = [item["name"] for item in items]
        self._tags[repo] = names
        return names


def strip_comments(text: str) -> str:
    """Remove // line comments outside strings."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    while i < n:
        char = text[i]
        if in_string:
            out.append(char)
            if char == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if char == '"':
                in_string = False
            i += 1
            continue
        if char == '"':
            in_string = True
            out.append(char)
            i += 1
            continue
        if char == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        out.append(char)
        i += 1
    return "".join(out)


def matching_brace(text: str, open_index: int) -> int:
    """Index of the } that closes the { at open_index, skipping strings."""
    depth = 0
    in_string = False
    i = open_index
    n = len(text)
    while i < n:
        char = text[i]
        if in_string:
            if char == "\\":
                i += 2
                continue
            if char == '"':
                in_string = False
        elif char == '"':
            in_string = True
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise ValueError("unbalanced braces")


def dependency_entries(body: str) -> list[tuple[str, str]]:
    """Top-level .name = .{...} entries inside a .dependencies body."""
    entries: list[tuple[str, str]] = []
    i = 0
    n = len(body)
    while i < n:
        char = body[i]
        if char == '"':
            i += 1
            while i < n:
                if body[i] == "\\":
                    i += 2
                    continue
                if body[i] == '"':
                    i += 1
                    break
                i += 1
            continue
        if char == ".":
            match = re.match(r"\.(\w+)\s*=\s*\.\s*\{", body[i:])
            if match is not None:
                open_index = i + match.end() - 1
                close_index = matching_brace(body, open_index)
                entries.append((match.group(1), body[open_index + 1 : close_index]))
                i = close_index + 1
                continue
        i += 1
    return entries


def parse_zon_dependencies(text: str) -> list[tuple[str, str, bool]]:
    """(name, url, lazy) for every entry in .dependencies."""
    clean = strip_comments(text)
    match = re.search(r"\.dependencies\s*=\s*\.\s*\{", clean)
    if match is None:
        return []
    open_index = match.end() - 1
    close_index = matching_brace(clean, open_index)
    body = clean[open_index + 1 : close_index]
    deps: list[tuple[str, str, bool]] = []
    for name, entry in dependency_entries(body):
        url_match = re.search(r"\.url\s*=\s*\"([^\"]+)\"", entry)
        if url_match is None:
            continue
        lazy = re.search(r"\.lazy\s*=\s*true\b", entry) is not None
        deps.append((name, url_match.group(1), lazy))
    return deps


def parse_internal_pin(url: str) -> tuple[str, str] | None:
    """The dependency repo and display pin for an org dependency URL."""
    site = re.fullmatch(r"https://baskingspot\.dev/([^/]+)/(.+)\.tar\.gz", url)
    if site is not None:
        return site.group(1), site.group(2)
    git = re.fullmatch(
        r"(?:git\+)?https://github\.com/baskingspot/([^#]+)#([0-9a-fA-F]{7,40})",
        url,
    )
    if git is not None:
        return git.group(1), git.group(2)[:7].lower()
    if "baskingspot.dev/" in url or "github.com/baskingspot/" in url:
        raise ValueError(f"unrecognized baskingspot dependency URL: {url}")
    return None


def latest_semver_tag(tags: Iterable[str]) -> str | None:
    best: tuple[tuple[int, int, int], str] | None = None
    for tag in tags:
        match = TAG_RE.fullmatch(tag)
        if match is None:
            continue
        version = (int(match.group(1)), int(match.group(2)), int(match.group(3)))
        if best is None or (version, tag) > best:
            best = (version, tag)
    return None if best is None else best[1]


def parse_workflow_uses(text: str) -> set[str]:
    """Every non-comment uses target, without its @ref."""
    uses: set[str] = set()
    for line in text.splitlines():
        code = line.split("#", 1)[0]
        match = CHECKOUT_USES_RE.match(code)
        if match is not None:
            target = match.group(1).split("@", 1)[0]
            uses.add(target)
    return uses


def short_ref(ref: str) -> str:
    if re.fullmatch(r"[0-9a-fA-F]{7,40}", ref):
        return ref[:7].lower()
    return ref


def parse_bench_pyproject(text: str) -> list[tuple[str, str, str]]:
    """(target repo, dependency name, pin) for org git dependencies."""
    results: list[tuple[str, str, str]] = []
    table = re.compile(r"(?m)^\s*([A-Za-z0-9_.-]+)\s*=\s*\{([^}]*)\}", re.DOTALL)
    for match in table.finditer(text):
        name, body = match.group(1), match.group(2)
        git = re.search(r'git\s*=\s*"https://github\.com/baskingspot/([^"]+)"', body)
        if git is None:
            continue
        ref = re.search(r'\b(?:rev|ref)\s*=\s*"([^"]+)"', body)
        if ref is None:
            continue
        results.append((git.group(1), name, short_ref(ref.group(1))))
    inline = re.compile(
        r"['\"]?([A-Za-z0-9_.-]+)\s*@\s*"
        r"git\+https://github\.com/baskingspot/([^@\s\"'#]+)@([^#\s\"']+)"
    )
    for match in inline.finditer(text):
        name, target, ref = match.groups()
        results.append((target, name, short_ref(ref)))
    return results


def parse_terraform_modules(text: str) -> list[tuple[str, str, str]]:
    """(target repo, module name, pin) for org module sources."""
    pattern = re.compile(
        r"git::https://github\.com/baskingspot/([^/\s\"]+)//modules/"
        r"([^?\s\"#]+)\?ref=([0-9A-Za-z._-]+)"
    )
    results: list[tuple[str, str, str]] = []
    for match in pattern.finditer(text):
        target, module_path, ref = match.groups()
        module = module_path.rsplit("/", 1)[-1]
        results.append((target, module, short_ref(ref)))
    return results


def parse_fetch_from_github(text: str, org: str) -> list[tuple[str, str]]:
    """(repo, rev) for fetchFromGitHub blocks that name an org repo."""
    results: list[tuple[str, str]] = []
    for block in re.finditer(r"fetchFromGitHub\s*\{(.*?)\}", text, re.DOTALL):
        body = block.group(1)
        owner = re.search(ATTR_RE.format("owner"), body)
        repo = re.search(ATTR_RE.format("repo"), body)
        rev = re.search(ATTR_RE.format("rev"), body)
        if (
            owner is not None
            and repo is not None
            and rev is not None
            and owner.group(1) == org
        ):
            results.append((repo.group(1), rev.group(1)))
    return results


def collect(client: GitHub, org: str = ORG) -> OrgData:
    repos = client.repos()
    data = OrgData(repos=repos)
    repo_by_name = {repo.name: repo for repo in repos}

    for repo in repos:
        paths = client.paths(repo)
        path_set = set(paths)

        if "flake.nix" in path_set:
            data.flakes.add(repo.name)
            flake = client.file(repo, "flake.nix") or ""
            if NIX_INPUT_RE.search(flake):
                data.nix_input_repos.add(repo.name)

        if "build.zig.zon" in path_set:
            zon = client.file(repo, "build.zig.zon") or ""
            for _name, url, lazy in parse_zon_dependencies(zon):
                parsed = parse_internal_pin(url)
                if parsed is not None:
                    dependency, pin = parsed
                    data.package_pins.append(
                        PackagePin(repo.name, dependency, pin, lazy)
                    )

        calls: set[str] = set()
        for path in paths:
            if path.startswith(".github/workflows/") and path.endswith(
                (".yml", ".yaml")
            ):
                calls |= parse_workflow_uses(client.file(repo, path) or "")
            elif path == "bench/pyproject.toml":
                for target, relation, pin in parse_bench_pyproject(
                    client.file(repo, path) or ""
                ):
                    data.bench_pins.append(BenchPin(repo.name, target, relation, pin))
            elif path.endswith(".tf"):
                for target, relation, pin in parse_terraform_modules(
                    client.file(repo, path) or ""
                ):
                    data.bench_pins.append(BenchPin(repo.name, target, relation, pin))
            elif repo.name == "nix" and path == "pkgs/zig-toolchain/data/programs.json":
                programs = json.loads(client.file(repo, path) or "{}")
                for name, info in programs.items():
                    version = info.get("version")
                    if isinstance(version, str) and version:
                        data.nix_pins.append((name, f"{name} v{version}"))
            elif repo.name == "nix" and re.fullmatch(r"pkgs/[^/]+/default\.nix", path):
                for target, rev in parse_fetch_from_github(
                    client.file(repo, path) or "", org
                ):
                    data.nix_pins.append((target, f"{target} {rev[:7]}"))
            elif repo.name == "homebrew-tap" and re.fullmatch(r"Casks/[^/]+\.rb", path):
                data.casks.append(Path(path).stem)

        if any(
            call.startswith("baskingspot/gh-actions/.github/workflows/")
            for call in calls
        ):
            data.workflow_callers.add(repo.name)
        if "baskingspot/gh-actions/.github/workflows/release.yml" in calls:
            data.release_callers.add(repo.name)

    dependencies = sorted({pin.dependency for pin in data.package_pins})
    for dependency in dependencies:
        if dependency not in repo_by_name:
            raise ValueError(f"{org}/{dependency} is not a non-archived org repo")
        data.latest_releases[dependency] = latest_semver_tag(client.tags(dependency))

    data.casks = sorted(set(data.casks))
    data.nix_pins = sorted(set(data.nix_pins))
    return data


def format_names(names: Iterable[str]) -> str:
    ordered = sorted(set(names))
    if len(ordered) == 1:
        return f"`{ordered[0]}`"
    if len(ordered) == 2:
        return f"`{ordered[0]}` and `{ordered[1]}`"
    quoted = [f"`{name}`" for name in ordered]
    return ", ".join(quoted[:-1]) + f", and {quoted[-1]}"


def wrap_paragraph(text: str) -> str:
    return textwrap.fill(text, width=80, break_long_words=False, break_on_hyphens=False)


def pin_sort_key_desc(pin: str) -> tuple[Any, ...]:
    match = TAG_RE.fullmatch(pin)
    if match is not None:
        return (
            0,
            -int(match.group(1)),
            -int(match.group(2)),
            -int(match.group(3)),
            pin,
        )
    return (1, 0, 0, 0, pin)


def pin_sort_key_asc(pin: str) -> tuple[Any, ...]:
    match = TAG_RE.fullmatch(pin)
    if match is not None:
        return (
            0,
            int(match.group(1)),
            int(match.group(2)),
            int(match.group(3)),
            pin,
        )
    return (1, 0, 0, 0, pin)


def mermaid_id(name: str) -> str:
    return re.sub(r"[^A-Za-z0-9_]", "_", name)


def render_mermaid(edges: list[tuple[str, str, str, bool]]) -> str:
    nodes = sorted({edge[0] for edge in edges} | {edge[1] for edge in edges})
    lines = ["```mermaid", "flowchart LR"]
    for node in nodes:
        if mermaid_id(node) != node:
            lines.append(f"  {mermaid_id(node)}[{node}]")
    for source, target, label, lazy in edges:
        arrow = "-.->" if lazy else "-->"
        lines.append(f"  {mermaid_id(source)} {arrow}|{label}| {mermaid_id(target)}")
    lines.append("```")
    return "\n".join(lines)


def render_intro() -> str:
    return (
        "# Org dependencies\n\n"
        "Generated from the default branch of every repo in the org. Do not edit.\n\n"
        "Every arrow points from the consumer to the dependency. Update the far end\n"
        "first."
    )


def pins_by_dependency(data: OrgData) -> dict[str, list[PackagePin]]:
    grouped: dict[str, list[PackagePin]] = defaultdict(list)
    for pin in data.package_pins:
        grouped[pin.dependency].append(pin)
    return grouped


def core_libraries(
    pins_by_dep: dict[str, list[PackagePin]],
) -> list[str]:
    counts = {
        dep: len({pin.consumer for pin in pins}) for dep, pins in pins_by_dep.items()
    }
    return sorted(dep for dep, count in counts.items() if count >= CORE_MIN_CONSUMERS)


def render_packages(data: OrgData) -> str:
    core = core_libraries(pins_by_dependency(data))
    graph_edges = [
        (pin.consumer, pin.dependency, pin.pin, pin.lazy)
        for pin in sorted(
            data.package_pins,
            key=lambda pin: (pin.consumer, pin.dependency, pin.pin),
        )
        if pin.dependency not in core
    ]
    return (
        "## Zig packages\n\n"
        "From `build.zig.zon`. Solid arrows are required dependencies; dotted arrows are\n"
        "lazy (`.lazy = true`). The label is the pinned release, or the short commit when\n"
        "the consumer pins a git revision.\n\n" + render_mermaid(graph_edges)
    )


def render_core_table(
    dependency: str,
    pins: list[PackagePin],
    latest: str | None,
) -> str:
    all_lazy = all(pin.lazy for pin in pins)
    status = "No release tag." if latest is None else f"Latest release: `{latest}`."
    if all_lazy:
        status += " Every consumer takes it as a lazy dependency."
    grouped: dict[str, list[PackagePin]] = defaultdict(list)
    for pin in pins:
        grouped[pin.pin].append(pin)
    lines = [f"### {dependency}", "", status, "", "| Pin | Packages |", "| --- | --- |"]
    for version in sorted(grouped, key=pin_sort_key_desc):
        packages: list[str] = []
        for pin in sorted(grouped[version], key=lambda item: item.consumer):
            label = f"`{pin.consumer}`"
            if pin.lazy and not all_lazy:
                label += " (lazy)"
            packages.append(label)
        lines.append(f"| `{version}` | {', '.join(packages)} |")
    return "\n".join(lines)


def render_shared(data: OrgData) -> str:
    pins_by_dep = pins_by_dependency(data)
    core = core_libraries(pins_by_dep)
    tables = [
        render_core_table(
            dependency,
            sorted(
                pins_by_dep[dependency],
                key=lambda pin: (pin.consumer, pin.pin),
            ),
            data.latest_releases.get(dependency),
        )
        for dependency in core
    ]
    body = "\n\n".join(tables) if tables else "No library has three or more consumers."
    return (
        "## Shared libraries\n\n"
        "Libraries with three or more consumers. `(lazy)` marks a lazy dependency; the\n"
        "rest are required.\n\n" + body
    )


def render_stale(data: OrgData) -> str:
    grouped: dict[tuple[str, str], list[str]] = defaultdict(list)
    for pin in data.package_pins:
        latest = data.latest_releases.get(pin.dependency)
        if latest is None or pin.pin == latest:
            continue
        grouped[(pin.dependency, pin.pin)].append(pin.consumer)
    rows = sorted(
        grouped.items(),
        key=lambda item: (item[0][0], pin_sort_key_asc(item[0][1])),
    )
    lines = [
        "## Not on the latest release",
        "",
        "Pins that differ from the dependency's latest release. A short hash is a commit",
        "pin on a library that has releases.",
    ]
    if not rows:
        return "\n".join(lines + ["", "Every pin matches the latest release."])
    lines += [
        "",
        "| Dependency | Latest | Pin | Packages |",
        "| --- | --- | --- | --- |",
    ]
    for (dependency, pin), consumers in rows:
        names = ", ".join(f"`{name}`" for name in sorted(set(consumers)))
        latest = data.latest_releases[dependency]
        lines.append(f"| `{dependency}` | `{latest}` | `{pin}` | {names} |")
    return "\n".join(lines)


def render_flakes(data: OrgData) -> str:
    all_repos = {repo.name for repo in data.repos}
    missing = sorted(data.flakes - data.nix_input_repos)
    no_flake = sorted(all_repos - data.flakes)
    if data.flakes:
        sentence = (
            "Every repo with a `flake.nix` takes `github:baskingspot/nix` as an input."
        )
        if missing:
            exception = "`nix` itself" if missing == ["nix"] else format_names(missing)
            sentence = sentence[:-1] + f", except {exception}."
    else:
        sentence = "No repo has a `flake.nix`."
    if no_flake:
        if len(no_flake) == 1:
            sentence += f" `{no_flake[0]}` has no `flake.nix`."
        else:
            sentence += f" Repos without a `flake.nix`: {format_names(no_flake)}."
    return "## Flake inputs\n\n" + wrap_paragraph(sentence)


def render_workflows(data: OrgData) -> str:
    all_repos = {repo.name for repo in data.repos}
    missing = sorted(all_repos - data.workflow_callers)
    if missing:
        sentence = (
            f"Every repo except {format_names(missing)} calls at least one workflow in "
            "`baskingspot/gh-actions`."
        )
    else:
        sentence = "Every repo calls at least one workflow in `baskingspot/gh-actions`."
    return "## Shared workflows\n\n" + wrap_paragraph(sentence)


def render_tooling(data: OrgData) -> str:
    edges: list[tuple[str, str, str, bool]] = []
    for caller in sorted(data.release_callers):
        edges.append((caller, "gh-actions", "release.yml", False))
    if data.casks:
        edges.append(("gh-actions", "homebrew-tap", "casks", False))
    for target, label in sorted(set(data.nix_pins)):
        edges.append(("nix", target, label, False))
    return "## Tooling and packaging\n\n" + render_mermaid(edges)


def render_benchmarks(data: OrgData) -> str:
    grouped: dict[tuple[str, str, str], list[str]] = {}
    for pin in data.bench_pins:
        key = (pin.consumer, pin.target, pin.pin)
        relations = grouped.setdefault(key, [])
        if pin.relation not in relations:
            relations.append(pin.relation)
    edges: list[tuple[str, str, str, bool]] = []
    for (consumer, target, pin), relations in sorted(grouped.items()):
        label = f"{', '.join(relations)} {pin}"
        edges.append((consumer, target, label, False))
    return "## Benchmarks\n\n" + render_mermaid(edges)


def render(data: OrgData) -> str:
    sections = [
        render_intro(),
        render_packages(data),
        render_shared(data),
        render_stale(data),
        render_flakes(data),
        render_workflows(data),
        render_tooling(data),
        render_benchmarks(data),
    ]
    return "\n\n".join(sections) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--org", default=ORG)
    parser.add_argument("--out", type=Path, default=None)
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token:
        sys.exit("GH_TOKEN is not set")
    client = GitHubAPI(token, args.org)
    data = collect(client, args.org)
    text = render(data)
    if args.out is None:
        sys.stdout.write(text)
    else:
        args.out.write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
