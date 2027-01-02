# baskingspot/gh-actions: the shared workflows and the job that keeps every
# org repo current. README.md says what lives here. AGENTS.md holds the
# working conventions.

[private]
default:
    @just --list

[doc("Check formatting, lint the scripts and the workflows, and audit them with zizmor")]
[group("lint")]
lint:
    baskingspot-lint .
    nix fmt -- --ci
    shfmt -d scripts
    shellcheck scripts/*.sh
    ruff check scripts
    ruff format --check scripts
    ty check scripts
    oxfmt --check README.md AGENTS.md .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    nix fmt
    shfmt -w scripts
    ruff format scripts
    oxfmt README.md AGENTS.md .github
    just --fmt

[doc("Run the tests for the maintenance scripts, which need no network")]
[group("test")]
test:
    scripts/test-pin-images.sh
    scripts/test-blocked-summary.sh
    scripts/test-check-cask-version.sh
    scripts/test-maintain-head.sh
    scripts/test-release-plan.sh
    scripts/test-package.sh
    scripts/test-release-notes.sh
    scripts/test-setup-zig.sh
    scripts/test-zizmor-gate.sh
    scripts/test-self-release.sh
    cd scripts && python3 -m unittest -v test_render_cask
    cd scripts && python3 -m unittest -v test_render_dependencies
    cd scripts && python3 -m unittest -v test_report_maintenance

[doc("Everything CI runs")]
[group("ci")]
ci: test lint

[doc("Pin every Action to a commit SHA, leaving versions as they are. Needs GITHUB_TOKEN")]
[group("actions")]
pin:
    pinact run

# Three days of trailing age for other people's actions, so a hijacked tag has
# time to be caught. Our own org's actions skip the age rule, so a release in
# baskingspot/gh-actions reaches every repo at once.
[doc("Pin every Action to its newest release. Outside baskingspot, at least three days old. Needs GITHUB_TOKEN")]
[group("actions")]
update:
    pinact run --update --min-age 3 --exclude '^baskingspot/'
    pinact run --update --include '^baskingspot/'
