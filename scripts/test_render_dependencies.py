"""Tests for render_dependencies.py. They need no network."""

import unittest

import render_dependencies as rd

ZON = """
.{
    .dependencies = .{
        // .ignored = .{ .url = "https://baskingspot.dev/fake/v9.9.9.tar.gz" }
        .stdx = .{
            .url = "https://baskingspot.dev/stdx/v0.9.0.tar.gz",
            .hash = "stdx-0.9.0-hash",
        },
        .tls = .{
            .url = "git+https://github.com/baskingspot/tls#abcdef1234567890",
            .hash = "tls-hash",
            .lazy = true,
        },
        .external = .{
            .url = "https://example.com/foo.tar.gz",
            .hash = "foo-hash",
        },
    },
}
"""


class ParseZonTest(unittest.TestCase):
    def test_reads_urls_comments_and_lazy(self) -> None:
        deps = rd.parse_zon_dependencies(ZON)
        self.assertEqual(
            deps,
            [
                ("stdx", "https://baskingspot.dev/stdx/v0.9.0.tar.gz", False),
                (
                    "tls",
                    "git+https://github.com/baskingspot/tls#abcdef1234567890",
                    True,
                ),
                ("external", "https://example.com/foo.tar.gz", False),
            ],
        )

    def test_missing_dependencies_block_is_empty(self) -> None:
        self.assertEqual(rd.parse_zon_dependencies(".{ .name = .x }"), [])


class PinTest(unittest.TestCase):
    def test_site_url_is_a_tag_pin(self) -> None:
        self.assertEqual(
            rd.parse_internal_pin("https://baskingspot.dev/stdx/v0.9.0.tar.gz"),
            ("stdx", "v0.9.0"),
        )

    def test_git_url_is_a_short_commit_pin(self) -> None:
        self.assertEqual(
            rd.parse_internal_pin(
                "git+https://github.com/baskingspot/tls#ABCDEF1234567890"
            ),
            ("tls", "abcdef1"),
        )

    def test_external_url_is_not_an_org_pin(self) -> None:
        self.assertIsNone(rd.parse_internal_pin("https://example.com/x.tar.gz"))

    def test_unknown_org_url_fails_loudly(self) -> None:
        with self.assertRaises(ValueError):
            rd.parse_internal_pin("https://github.com/baskingspot/stdx/whatever")

    def test_latest_tag_uses_semver_order(self) -> None:
        self.assertEqual(
            rd.latest_semver_tag(
                ["v0.9.0", "v0.10.0", "nightly", "v0.2.0", "v1.0.0-rc.1"]
            ),
            "v0.10.0",
        )

    def test_no_release_tag_is_none(self) -> None:
        self.assertIsNone(rd.latest_semver_tag(["nightly", "v1"]))
        self.assertIsNone(rd.latest_semver_tag([]))


class WorkflowTest(unittest.TestCase):
    def test_only_real_uses_lines_are_read(self) -> None:
        text = """
# uses: baskingspot/gh-actions/.github/workflows/fake.yml@abc
jobs:
  ci:
    uses: baskingspot/gh-actions/.github/workflows/ci.yml@deadbeef # v1
  step:
    steps:
      - uses: baskingspot/gh-actions/actions/package@deadbeef
"""
        self.assertEqual(
            rd.parse_workflow_uses(text),
            {
                "baskingspot/gh-actions/.github/workflows/ci.yml",
                "baskingspot/gh-actions/actions/package",
            },
        )


class BenchParseTest(unittest.TestCase):
    def test_table_style_pyproject_pin(self) -> None:
        text = """
[tool.uv.sources]
ec2bench = { git = "https://github.com/baskingspot/infra", rev = "v0.1.0", subdirectory = "harness" }
"""
        self.assertEqual(
            rd.parse_bench_pyproject(text),
            [("infra", "ec2bench", "v0.1.0")],
        )

    def test_inline_pyproject_pin_shortens_a_commit(self) -> None:
        text = """
dependencies = [
  "ec2bench @ git+https://github.com/baskingspot/infra@5ef009e4461f4a51152e303b1dab714d49ce3a8f#subdirectory=harness",
]
"""
        self.assertEqual(
            rd.parse_bench_pyproject(text),
            [("infra", "ec2bench", "5ef009e")],
        )

    def test_terraform_module_pin(self) -> None:
        text = """
module "bench" {
  source = "git::https://github.com/baskingspot/infra//modules/bench-base?ref=5ef009e4461f4a51152e303b1dab714d49ce3a8f"
}
"""
        self.assertEqual(
            rd.parse_terraform_modules(text),
            [("infra", "bench-base", "5ef009e")],
        )

    def test_fetch_from_github_names_the_org_repo(self) -> None:
        text = """
src = fetchFromGitHub {
  owner = "someoneelse";
  repo = "other";
  rev = "1111111";
};
src2 = fetchFromGitHub {
  owner = "baskingspot";
  repo = "docgen";
  rev = "a195b6038ae1f921ed9898f9efc285c30080e1ce";
};
"""
        self.assertEqual(
            rd.parse_fetch_from_github(text, "baskingspot"),
            [("docgen", "a195b6038ae1f921ed9898f9efc285c30080e1ce")],
        )


class FakeGitHub:
    def __init__(
        self,
        repos: list[rd.Repo],
        trees: dict[str, list[str]],
        files: dict[tuple[str, str], str],
        tags: dict[str, list[str]],
    ) -> None:
        self._repos = repos
        self._trees = trees
        self._files = files
        self._tags = tags

    def repos(self) -> list[rd.Repo]:
        return self._repos

    def paths(self, repo: rd.Repo) -> list[str]:
        return self._trees.get(repo.name, [])

    def file(self, repo: rd.Repo, path: str) -> str | None:
        return self._files.get((repo.name, path))

    def tags(self, repo: str) -> list[str]:
        return self._tags.get(repo, [])


class CollectTest(unittest.TestCase):
    def setUp(self) -> None:
        self.repos = [
            rd.Repo("app", "main"),
            rd.Repo("homebrew-tap", "main"),
            rd.Repo("infra", "main"),
            rd.Repo("lib", "main"),
            rd.Repo("nix", "main"),
            rd.Repo("release-probe", "main"),
            rd.Repo("testingx", "main"),
        ]
        flake = 'inputs.baskingspot.url = "github:baskingspot/nix";'
        self.trees = {
            "app": [
                ".github/workflows/release.yml",
                "bench/pyproject.toml",
                "build.zig.zon",
                "flake.nix",
                "infra/main.tf",
            ],
            "homebrew-tap": ["Casks/app.rb", "flake.nix"],
            "infra": ["flake.nix"],
            "lib": ["build.zig.zon", "flake.nix"],
            "nix": [
                "flake.nix",
                "pkgs/docgen/default.nix",
                "pkgs/zig-toolchain/data/programs.json",
            ],
            "release-probe": ["README.md"],
            "testingx": ["flake.nix"],
        }
        self.files: dict[tuple[str, str], str] = {
            ("app", "build.zig.zon"): """
.{
  .dependencies = .{
    .lib = .{ .url = "https://baskingspot.dev/lib/v1.1.0.tar.gz", .hash = "x" },
    .testingx = .{
      .url = "git+https://github.com/baskingspot/testingx#abcdef123456",
      .hash = "y",
      .lazy = true,
    },
    .external = .{ .url = "https://example.com/x.tar.gz", .hash = "z" },
  },
}
""",
            ("app", "flake.nix"): flake,
            ("app", ".github/workflows/release.yml"): (
                "jobs:\n"
                "  release:\n"
                "    uses: baskingspot/gh-actions/.github/workflows/release.yml@deadbeef\n"
            ),
            ("app", "bench/pyproject.toml"): (
                "[tool.uv.sources]\n"
                'ec2bench = { git = "https://github.com/baskingspot/infra", '
                'rev = "v0.1.0", subdirectory = "harness" }\n'
            ),
            ("app", "infra/main.tf"): (
                'source = "git::https://github.com/baskingspot/infra//modules/'
                'bench-base?ref=5ef009e4461f4a51152e303b1dab714d49ce3a8f"\n'
            ),
            ("homebrew-tap", "flake.nix"): flake,
            ("infra", "flake.nix"): flake,
            ("lib", "build.zig.zon"): ".{ .name = .lib }",
            ("lib", "flake.nix"): flake,
            ("nix", "flake.nix"): 'inputs.nixpkgs.url = "github:nixos/nixpkgs";',
            ("nix", "pkgs/docgen/default.nix"): (
                "src = fetchFromGitHub {\n"
                '  owner = "baskingspot";\n'
                '  repo = "docgen";\n'
                '  rev = "a195b6038ae1f921ed9898f9efc285c30080e1ce";\n'
                "};\n"
            ),
            ("nix", "pkgs/zig-toolchain/data/programs.json"): (
                '{"app": {"version": "0.6.0"}}'
            ),
            ("testingx", "flake.nix"): flake,
        }
        self.tags = {
            "lib": ["v1.2.0", "v1.1.0", "not-a-tag"],
            "testingx": ["v0.5.0", "v0.4.0"],
        }
        self.client = FakeGitHub(self.repos, self.trees, self.files, self.tags)

    def test_collects_every_kind_of_edge(self) -> None:
        data = rd.collect(self.client, "baskingspot")
        self.assertEqual(
            data.package_pins,
            [
                rd.PackagePin("app", "lib", "v1.1.0", False),
                rd.PackagePin("app", "testingx", "abcdef1", True),
            ],
        )
        self.assertEqual(data.latest_releases, {"lib": "v1.2.0", "testingx": "v0.5.0"})
        self.assertEqual(
            data.flakes,
            {"app", "homebrew-tap", "infra", "lib", "nix", "testingx"},
        )
        self.assertEqual(
            data.nix_input_repos,
            {"app", "homebrew-tap", "infra", "lib", "testingx"},
        )
        self.assertEqual(data.workflow_callers, {"app"})
        self.assertEqual(data.release_callers, {"app"})
        self.assertEqual(data.casks, ["app"])
        self.assertEqual(
            data.nix_pins,
            [("app", "app v0.6.0"), ("docgen", "docgen a195b60")],
        )
        self.assertIn(
            rd.BenchPin("app", "infra", "ec2bench", "v0.1.0"), data.bench_pins
        )
        self.assertIn(
            rd.BenchPin("app", "infra", "bench-base", "5ef009e"), data.bench_pins
        )


def sample_pins() -> list[rd.PackagePin]:
    return [
        rd.PackagePin("alpha", "hub", "v1.2.0", False),
        rd.PackagePin("beta", "hub", "v1.1.0", True),
        rd.PackagePin("gamma", "hub", "v1.1.0", False),
        rd.PackagePin("alpha", "testx", "v0.5.0", True),
        rd.PackagePin("beta", "testx", "v0.5.0", True),
        rd.PackagePin("gamma", "testx", "v0.4.0", True),
        rd.PackagePin("hub", "leaf", "v0.2.0", False),
        rd.PackagePin("hub", "leaf2", "v0.1.0", True),
        rd.PackagePin("delta", "hub", "1234abc", False),
    ]


class RenderTest(unittest.TestCase):
    def test_graph_drops_core_targets_but_keeps_core_consumers(self) -> None:
        data = rd.OrgData(
            repos=[],
            package_pins=sample_pins(),
            latest_releases={"hub": "v1.2.0", "testx": "v0.5.0", "leaf": None},
        )
        section = rd.render_packages(data)
        self.assertIn("hub -->|v0.2.0| leaf", section)
        self.assertIn("hub -.->|v0.1.0| leaf2", section)
        self.assertNotIn("| hub", section)
        self.assertNotIn("| testx", section)

    def test_core_tables_group_by_pin_and_mark_lazy(self) -> None:
        data = rd.OrgData(
            repos=[],
            package_pins=sample_pins(),
            latest_releases={"hub": "v1.2.0", "testx": "v0.5.0", "leaf": None},
        )
        section = rd.render_shared(data)
        self.assertLess(section.index("### hub"), section.index("### testx"))
        self.assertIn("| `v1.2.0` | `alpha` |", section)
        self.assertIn("| `v1.1.0` | `beta` (lazy), `gamma` |", section)
        self.assertIn(
            "Latest release: `v0.5.0`. Every consumer takes it as a lazy dependency.",
            section,
        )
        self.assertIn("| `v0.4.0` | `gamma` |", section)
        self.assertNotIn("`gamma` (lazy)", section)

    def test_stale_table_includes_commit_pins_and_skips_no_release(self) -> None:
        data = rd.OrgData(
            repos=[],
            package_pins=sample_pins(),
            latest_releases={"hub": "v1.2.0", "testx": "v0.5.0", "leaf": None},
        )
        section = rd.render_stale(data)
        self.assertIn("| `hub` | `v1.2.0` | `v1.1.0` | `beta`, `gamma` |", section)
        self.assertIn("| `hub` | `v1.2.0` | `1234abc` | `delta` |", section)
        self.assertIn("| `testx` | `v0.5.0` | `v0.4.0` | `gamma` |", section)
        self.assertNotIn("`leaf`", section)

    def test_flake_statement(self) -> None:
        repos = [
            rd.Repo("nix", "main"),
            rd.Repo("release-probe", "main"),
            rd.Repo("stdx", "main"),
        ]
        data = rd.OrgData(
            repos=repos,
            flakes={"nix", "stdx"},
            nix_input_repos={"stdx"},
        )
        self.assertEqual(
            rd.render_flakes(data),
            "## Flake inputs\n\n"
            "Every repo with a `flake.nix` takes `github:baskingspot/nix` as an input, "
            "except\n`nix` itself. `release-probe` has no `flake.nix`.",
        )

    def test_workflow_statement_keeps_the_code_span_whole(self) -> None:
        repos = [rd.Repo("internal", "main"), rd.Repo("stdx", "main")]
        data = rd.OrgData(repos=repos, workflow_callers={"stdx"})
        self.assertEqual(
            rd.render_workflows(data),
            "## Shared workflows\n\n"
            "Every repo except `internal` calls at least one workflow in\n"
            "`baskingspot/gh-actions`.",
        )

    def test_tooling_graph_labels_and_aliases(self) -> None:
        data = rd.OrgData(
            repos=[],
            release_callers={"ziglint", "bs"},
            casks=["bs", "ziglint"],
            nix_pins=[
                ("ziglint", "ziglint v0.11.1"),
                ("docgen", "docgen a195b60"),
            ],
        )
        section = rd.render_tooling(data)
        self.assertIn("  gh_actions[gh-actions]", section)
        self.assertIn("  homebrew_tap[homebrew-tap]", section)
        self.assertIn("  bs -->|release.yml| gh_actions", section)
        self.assertIn("  gh_actions -->|casks| homebrew_tap", section)
        self.assertIn("  nix -->|docgen a195b60| docgen", section)
        self.assertIn("  nix -->|ziglint v0.11.1| ziglint", section)

    def test_benchmark_edges_combine_relations_at_one_pin(self) -> None:
        data = rd.OrgData(
            repos=[],
            bench_pins=[
                rd.BenchPin("tls", "infra", "ec2bench", "5ef009e"),
                rd.BenchPin("tls", "infra", "bench-base", "5ef009e"),
                rd.BenchPin("tls", "infra", "bench-iam", "5ef009e"),
                rd.BenchPin("compress", "infra", "ec2bench", "v0.1.0"),
            ],
        )
        section = rd.render_benchmarks(data)
        self.assertIn(
            "  tls -->|ec2bench, bench-base, bench-iam 5ef009e| infra", section
        )
        self.assertIn("  compress -->|ec2bench v0.1.0| infra", section)
        self.assertLess(section.index("compress"), section.index("tls"))


if __name__ == "__main__":
    unittest.main()
