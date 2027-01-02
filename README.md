<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="gh-actions" height="48">
  </picture>
</h1>

Shared GitHub Actions workflows for baskingspot, and the job that keeps every org repo current.

Every repo in the org has the same shape: a Nix flake, a justfile with a `ci` recipe, and workflows pinned by SHA. This repo holds the workflows they share and the job that keeps them up to date.

## Workflows

- `ci.yml` runs a repo's `just ci` recipe inside its Nix devshell. It installs Nix 2.35.3 with the Cachix installer and uses the `baskingspot` Cachix cache. A run on the default branch pushes new store paths to the cache. A pull request only reads from it. A new push to a pull request cancels the run it supersedes, so an old commit does not keep jobs queued behind the scarce macOS runners. A run on the default branch is never cancelled. A repo that ships a program, and so has `.github/release.yaml`, also gets its flake's default package built on the default branch, so `nix run github:baskingspot/REPO` downloads a binary instead of building one; a program with no default package fails that job. Pass `recipes` to run others.
- `ci-retry.yml` reruns a run whose failed jobs were all cancelled before any step ran, which is what happens when a hosted macOS arm64 runner is not acquired in the queue window: the job has conclusion `cancelled`, no steps, and annotations about runner acquisition and capacity. The workflow run conclusion is `failure`, because the plan job succeeded. GitHub has no automatic retry for that, so a repo with a macOS job calls this workflow from a `ci-retry.yml` on `workflow_run` that watches both `ci` and `macos`. Each failed attempt triggers one retry, up to five attempts in all. A job that fails after it starts stops the retry. See the header of the file for the caller.
- `release-library.yml` tags a library release and opens its GitHub release. It requires a completed green CI run for the release commit; a red or pending CI run blocks both the tag and the release.
- `deploy-docs.yml` builds a repo's docs site and deploys it to the repo's Cloudflare Worker, with the repo's `doc-deploy` recipe. The token is scoped to that Worker. See the header of the file for the caller.
- `release.yml` publishes a program on a `v*` tag, and is the only way the org does it. It runs the repo's CI, builds each platform in `.github/release.yaml`, bundles it the way the org dictates (`BINARY-TAG-ASSET.tar.gz`, or `.zip` for Windows, one folder holding the program and the `LICENSE`), writes `SHA256SUMS`, attests the archives, writes the Homebrew cask, then creates the GitHub release (notes are `docs/releases/TAG.md` if the repo has it, else the commits since the last tag, plus an install section). The cask description is the repo's About text: 1 to 79 characters, and it must not start with an article (`a`, `an`, or `the`), because `brew style` rejects one. `plan` checks it before a release exists. `publish` then runs `check-cask`, installs the cask on Homebrew on Linux and macOS and runs the program, and only after that commits it to `baskingspot/homebrew-tap` as norm. See the header of the file for the caller. The caller needs `APP_PRIVATE_KEY` and `APP_CLIENT_ID`, which are org values scoped to selected repos: add a repo to both when it starts shipping a program. A repo can set `check-version: true` in `.github/release.yaml` to make `check-cask` compare the installed binary's `--version` with the tag and the cask version. Another channel is another job after `publish`. A second build of a tag gives the same archive on all four targets: `release-build` strips, which keeps the Mach-O debug map out of the binary and with it the object mtimes that otherwise move `LC_UUID` and the signature.
- `zizmor.yml` audits workflows and uploads the findings to the Security tab. On a push or pull request, it skips checkout and the audit if the diff excludes all audit inputs. Changes to `.github/`, action manifests, zizmor configuration or ignore files trigger an audit. If GitHub cannot supply a reliable diff or reports 300 or more files, the audit runs.
- `self-release.yml` publishes this repo when `VERSION` changes on `main`. It waits for `ci.yml` and `zizmor.yml` to pass on that commit, then creates a lightweight `vX.Y.Z` tag and a GitHub release. A rerun can finish an interrupted release but never moves a tag.

A repo calls them like this:

```yaml
name: ci

on:
  push:
    branches: [main]
  pull_request:

permissions: {}

jobs:
  ci:
    permissions:
      contents: read
    uses: baskingspot/gh-actions/.github/workflows/ci.yml@COMMIT # vX.Y.Z
    secrets:
      CACHIX_AUTH_TOKEN: ${{ secrets.CACHIX_AUTH_TOKEN }}
```

`CACHIX_AUTH_TOKEN` is an org secret, visible to every repo. A workflow that calls another one does not pass secrets on its own, so the call lists it. Without it the run still works, and only reads the cache.

A repo with a macOS job also gets `.github/workflows/ci-retry.yml`:

```yaml
name: ci-retry

on:
  # The workflow only calls the shared retry workflow, which reads job
  # metadata and reruns a zero-step cancelled job; it never checks out or
  # runs code from the triggering run.
  workflow_run: # zizmor: ignore[dangerous-triggers]
    # Watch the advisory macos workflow too; a hosted macOS job cancelled
    # during runner acquisition leaves that run failed, with zero steps.
    workflows: [ci, macos]
    types: [completed]

permissions: {}

jobs:
  retry:
    permissions:
      actions: write
    uses: baskingspot/gh-actions/.github/workflows/ci-retry.yml@COMMIT # vX.Y.Z
```

The jobs come from `.github/ci.yaml` in the calling repo, which is the way to configure a repo. Without that file, the `recipes`, `runners`, and `non-blocking` inputs below apply.

```yaml
# .github/ci.yaml
zig-cache: false # optional
jobs:
  - recipe: test
  - recipe: lint
  - recipe: check-target x86_64-linux
  - recipe: check-target x86-linux
    blocking: false # a stretch goal: it runs and shows, and never fails CI
  - recipe: test
    runners: [macos-26] # the default is [ubuntu-26.04]
    blocking: false
  - recipe: check-backend-boringssl
    shell: boringssl # the default devshell is `default`
```

Each entry is a job. `recipe` is a `just` recipe with its arguments. A `runners` list makes one job per runner. `shell` names the devshell, for a job that needs its own, such as a backend that links a different TLS library. `blocking: false` marks a stretch goal. A short first job reads the file and plans the matrix, which takes about 10 seconds. The caller then needs no `with:` block:

```yaml
jobs:
  ci:
    permissions:
      contents: read
    uses: baskingspot/gh-actions/.github/workflows/ci.yml@COMMIT # vX.Y.Z
    secrets:
      CACHIX_AUTH_TOKEN: ${{ secrets.CACHIX_AUTH_TOKEN }}
```

The inputs work as before when a repo has no `ci.yaml`.

To run the recipe on more than one runner, pass `runners`, a JSON array of labels. Each label is a separate job, and they run in parallel. All of these are free on a public repo:

```yaml
with:
  runners: '["ubuntu-26.04", "ubuntu-26.04-arm", "macos-26"]'
```

`ubuntu-26.04` is x86_64 Linux, `ubuntu-26.04-arm` is arm64 Linux, and `macos-26` is arm64 macOS. The default is `["ubuntu-26.04"]`. A repo only lists the runners where its recipe can pass: tools that exist only on Linux, like `perf`, fail on macOS.

To run more than one recipe, pass `recipes`, a JSON array. Each recipe is its own job, so tests, lint, and a docs build run at the same time. Each job installs Nix, which takes about 10 s with the Cachix cache, so split a recipe only when it is longer than that. `ci` stays the recipe a person runs locally to get everything:

```yaml
with:
  recipes: '["test", "lint", "doc"]'
```

To let some entries fail without failing the run, list them in `non-blocking`. It is for a target that is not first class: its job still runs and shows its result, but a failure leaves the run green.

```yaml
with:
  recipes: '["check x86_64-linux", "check wasm32-wasi"]'
  non-blocking: '["check wasm32-wasi"]'
```

The `ci` workflow skips jobs whose runner starts with `macos-` by default. GitHub cancels a hosted macOS job that never acquires a runner, and a cancelled job fails the workflow even when `blocking` is false. Run the macOS jobs from a separate advisory workflow that calls this one with `macos: true`. It reads the same `.github/ci.yaml`, keeps only its macOS entries, and its failures cannot fail the main CI run or hold a release.

```yaml
name: macos

on:
  push:
    branches: [main]
  pull_request:
  workflow_dispatch:

permissions: {}

jobs:
  macos:
    permissions:
      contents: read
    uses: baskingspot/gh-actions/.github/workflows/ci.yml@COMMIT # vX.Y.Z
    with:
      macos: true
    secrets:
      CACHIX_AUTH_TOKEN: ${{ secrets.CACHIX_AUTH_TOKEN }}
```

A recipe may carry arguments: `'["check x86_64-linux", "check wasm32-wasi"]'` runs `just check x86_64-linux` and `just check wasm32-wasi` as two jobs. This is how one slow recipe, such as a cross-target compile gate, becomes a job per target.

Recipes and runners multiply: three recipes on two runners is six jobs. The default is `["ci"]`. The jobs are named `<recipe> (<runner>)`.

For a Zig repo, pass `zig-cache: true` to try the build cache. Measure it before you keep it. A build for the `native` CPU is keyed on the runner's CPU model, and GitHub's runners are a mix, so the cache hits only when a run lands on the same kind of machine. On stdx it helped `doc` and `test-fast` a little and did nothing for `test-safe`. With `zig-cache: true`, the job sets `SHED_DISABLE=true` before `nix develop` so Zig uses `~/.cache/zig` and `.zig-cache` even on a cache miss. The job restores the newest cache for that recipe and runner. A run on `main` saves a new one. A pull request reads the cache and never writes it. The cache is keyed by recipe, so each parallel job keeps its own.

Pin the call by commit SHA. The maintenance job moves the pin when this repo changes.

## Installing Zig without Nix

`actions/setup-zig` installs a compiler for a repo that has no flake, such as a small program or a personal repo:

```yaml
- uses: baskingspot/gh-actions/actions/setup-zig@COMMIT # vX.Y.Z
  with:
    version: 0.16.0
```

It downloads from `zig.baskingspot.dev`, the org's pull-through cache in front of the Zig community mirrors, and checks the Zig Software Foundation's minisign signature before it unpacks anything. The signature's trusted comment must name the requested tarball, so an upstream cannot swap in another build.

`version` may be empty when the checkout has a `build.zig.zon` with `minimum_zig_version`. That value is a floor it promises its consumers, not the version to install, so the newest patch in its release line is installed: a floor of `0.17.0` gets 0.17.1, the same rule the Nix devshells apply. A patch never adds API, so moving it cannot break the build. An explicit `version` installs exactly that version, which is how a repo tests the floor it promises. A floor that names one build, such as `0.17.0-dev.1234+abc`, installs as given. If `ziglang.org` will not answer, the floor is installed. There is no `latest`: CI must name the compiler line it tests. The minisign binary is the upstream static release, pinned by sha256. macOS is arm64 only, because upstream publishes no Intel build.

## Keeping repos current

`maintain.yml` runs every Monday at 05:23 UTC. It lists the org's repos, skipping archived repos, forks, and any repo whose `stage` property is not `stable`: `incubating` repos are being hacked on, and `mirror` repos have to stay identical to someone else's. For each repo it runs up to three updates, one repo at a time:

- `flake.lock: update inputs`, for a repo that has a `flake.lock`. The commit message shows what moved.
- `ci: update pinned actions`, for a repo with workflows. It runs `pinact run --update`. Actions from other owners must be at least three days old. Our own `baskingspot/` actions skip that rule, so a release of a shared workflow reaches every repo at once.

- `docker: update pinned base images`, for a repo with a `Dockerfile` in its root. `scripts/pin-images.sh` pins every base image to a digest, as `alpine:3@sha256:...`. It reads the `FROM` lines of `Dockerfile*` and the `*IMAGE` variables of `*.hcl` bake files. The tag stays, and a later run follows the tag to its new digest. A reference with no tag is reported and left alone. A repo that builds and publishes its images rebuilds when the pin changes, because the commit touches the Dockerfile.

A change has to pass the repo's own `just ci` first. Then it lands on the default branch as one commit, signed by the baskingspot GitHub App. There are no pull requests. If `just ci` fails, nothing is pushed and the run fails, so the failure shows in Actions. A repo needs nothing of its own to take part, except a `ci` recipe. If a repo protects its default branch, add the App as a bypass actor in the ruleset.

After the per-repo updates, a `dependencies` job runs `scripts/render_dependencies.py` over every repo's default branch and commits `DEPENDENCIES.md` to `baskingspot/internal` when it changed. The page groups the core libraries by pin and lists every pin that is off the latest release. It uses no Nix and takes its data through the REST API.

A `report` job runs after both, even when an earlier job failed. It records every failed job in one rolling issue in this repo titled `maintain: failed jobs`, with the failed step, one extracted error line, and a link to the job log. When a run is clean, it closes the issue.

To run it now for one repo:

```sh
gh workflow run maintain.yml -f repo=NAME
```

The job reads the App's client ID from the org variable `APP_CLIENT_ID` and its private key from the secret `APP_PRIVATE_KEY`. Until the variable is set, the job skips. The key is limited to this repo, and every change to a workflow here needs review, because anyone who can change a workflow can read the key.

## Work on it

Direnv loads the dev shell from `.envrc`, which provides the tools. `just` lists the recipes, and `just ci` runs what CI runs.

## License

MIT. See `LICENSE`. The logo files in `docs/static/` are baskingspot marks and are not covered by it. See `docs/static/LICENSE`.

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
