#!/usr/bin/env bash
# Tests the release plan job's release.yaml validation and outputs offline.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "${here}/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

fail() {
	printf 'release plan: %s\n' "$*" >&2
	exit 1
}

workflow=${root}/.github/workflows/release.yml
plan=${work}/plan.sh
yq -r '.jobs.plan.steps[] | select(.id == "plan") | .run' "${workflow}" >"${plan}"
[[ -s ${plan} ]] || fail "missing plan step"

case_yaml() {
	local name=$1
	mkdir -p "${work}/${name}/.github"
	cat >"${work}/${name}/.github/release.yaml"
}

run_plan() {
	local name=$1
	local dir="${work}/${name}"
	: >"${dir}/out"
	set +e
	(
		cd "${dir}" || exit 1
		GITHUB_OUTPUT="${dir}/out" bash "${plan}"
	) >"${dir}/stdout" 2>"${dir}/stderr"
	status=$?
	set -e
}

output_value() {
	awk -v key="$2" 'index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }' "$1"
}

expect_ok() {
	local name=$1 check_version=$2 platforms=$3 binary=$4
	run_plan "${name}"
	local dir="${work}/${name}"
	[ "${status}" -eq 0 ] || {
		cat "${dir}/stdout" "${dir}/stderr" >&2
		fail "${name}: exited ${status}"
	}
	[ "$(output_value "${dir}/out" binary)" = "${binary}" ] ||
		fail "${name}: wrong binary output"
	[ "$(output_value "${dir}/out" check_version)" = "${check_version}" ] ||
		fail "${name}: wrong check_version output"
	[ "$(jq 'length' <<<"$(output_value "${dir}/out" matrix)")" = "${platforms}" ] ||
		fail "${name}: wrong platform count"
}

expect_invalid() {
	local name=$1
	run_plan "${name}"
	local dir="${work}/${name}"
	[ "${status}" -ne 0 ] || fail "${name}: expected failure"
	grep -qF 'check-version must be true or false' "${dir}/stderr" ||
		fail "${name}: missing check-version error"
}

case_yaml missing <<'EOF'
binary: bs
EOF
expect_ok missing false 3 bs

case_yaml false_opt <<'EOF'
binary: tool
check-version: false
EOF
expect_ok false_opt false 3 tool

case_yaml true_opt <<'EOF'
binary: tool
check-version: true
EOF
expect_ok true_opt true 3 tool

invalid=0
for value in '"true"' '1' 'null' '[true]'; do
	case_yaml "invalid-${invalid}" <<EOF
binary: tool
check-version: ${value}
EOF
	expect_invalid "invalid-${invalid}"
	invalid=$((invalid + 1))
done

case_yaml bs-plan <<'EOF'
# What .github/workflows/release.yml ships on a v* tag: bs for the org's
# default platforms (linux-x64, linux-arm64, macos-arm64), each built by
# `just release-build`.
binary: bs
EOF
expect_ok bs-plan false 3 bs

case_yaml shed-plan <<'EOF'
# What .github/workflows/release.yml ships on a v* tag: shed for the org's
# default platforms (linux-x64, linux-arm64, macos-arm64), each built by
# `just release-build`.
binary: shed
EOF
expect_ok shed-plan false 3 shed

case_yaml ziglint-plan <<'EOF'
# What a release ships. The names and the archive layout are the org's, set by
# the shared release workflow. A program names its binary, and its platforms if
# it ships fewer than the default three: linux-x64, linux-arm64, macos-arm64.
# windows-x64 is a zip, and nothing else: no cask, no other channel.
binary: ziglint
platforms: [linux-x64, linux-arm64, macos-arm64, windows-x64]
EOF
expect_ok ziglint-plan false 4 ziglint

case_yaml zigdoc-plan <<'EOF'
# What a release ships. The names and the archive layout are the org's, set by
# the shared release workflow. A program names its binary, and its platforms if
# it ships fewer than the default three: linux-x64, linux-arm64, macos-arm64.
# windows-x64 is a zip, and nothing else: no cask, no other channel.
binary: zigdoc
platforms: [linux-x64, linux-arm64, macos-arm64, windows-x64]
EOF
expect_ok zigdoc-plan false 4 zigdoc

echo 'release plan: ok'
