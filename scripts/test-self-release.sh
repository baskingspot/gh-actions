#!/usr/bin/env bash
# Offline tests for self-release.sh with a mock gh. No test uses the network.
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/self-release.sh"
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
sha=0123456789abcdef0123456789abcdef01234567
other=fedcba9876543210fedcba9876543210fedcba98
mock="${work}/bin"
mkdir "${mock}"

cat >"${mock}/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
state=${MOCK_STATE:?}
all=$*
printf '%s\n' "${all}" >>"${state}/calls"

serve() {
	local status
	status=$(<"${state}/$1.status")
	if [[ ${status} == 200 ]]; then
		cat "${state}/$1.json"
	else
		echo "gh: HTTP ${status} (mock)" >&2
		exit 1
	fi
}

case ${all} in
"run list "*)
	name=ci
	[[ ${all} == *"--workflow zizmor.yml"* ]] && name=zizmor
	count=0
	[[ -f ${state}/${name}.count ]] && count=$(<"${state}/${name}.count")
	count=$((count + 1))
	printf '%s\n' "${count}" >"${state}/${name}.count"
	if [[ -f ${state}/${name}.${count}.fail ]]; then
		echo 'gh: HTTP 502 (mock)' >&2
		exit 1
	fi
	file="${state}/${name}.${count}.json"
	[[ -f ${file} ]] || file="${state}/${name}.json"
	cat "${file}"
	;;
"api repos/baskingspot/gh-actions/git/ref/tags/"*) serve ref ;;
"api repos/baskingspot/gh-actions/releases/tags/"*) serve release ;;
"api --paginate repos/baskingspot/gh-actions/tags?per_page=100") cat "${state}/tags.json" ;;
"api --method POST repos/baskingspot/gh-actions/git/refs --field ref=refs/tags/"*)
	ref=${all#*--field ref=}
	ref=${ref%% *}
	printf 'create-ref %s %s\n' "${ref}" "${all##*--field sha=}" >>"${state}/writes"
	: >"${state}/tag.created"
	printf '{"ref":"%s"}\n' "${ref}"
	;;
"release create "*)
	if [[ ! -f ${state}/tag.created && $(<"${state}/ref.status") != 200 ]]; then
		echo 'mock gh: release create called before the tag exists' >&2
		exit 1
	fi
	printf 'create-release %s\n' "${*:3}" >>"${state}/writes"
	echo "https://example.invalid/releases/$3"
	;;
*)
	echo "mock gh: unexpected call: ${all}" >&2
	exit 2
	;;
esac
MOCK
chmod +x "${mock}/gh"

case_dir=
write_runs() {
	local file=$1 status=$2 conclusion=$3 run_sha=$4 branch=${5:-main} c=null
	[[ ${conclusion} == null ]] || c="\"${conclusion}\""
	printf '[{"headSha":"%s","headBranch":"%s","status":"%s","conclusion":%s}]\n' \
		"${run_sha}" "${branch}" "${status}" "${c}" >"${case_dir}/${file}.json"
}

new_case() {
	case_dir="${work}/$1"
	mkdir "${case_dir}"
	printf '0.20.0\n' >"${case_dir}/VERSION"
	printf '404\n' >"${case_dir}/ref.status"
	printf '404\n' >"${case_dir}/release.status"
	printf '[{"name":"v0.19.0"}]\n' >"${case_dir}/tags.json"
	: >"${case_dir}/calls"
	: >"${case_dir}/writes"
	write_runs ci completed success "${sha}"
	write_runs zizmor completed success "${sha}"
}
set_ref() {
	printf '200\n' >"${case_dir}/ref.status"
	printf '{"object":{"type":"%s","sha":"%s"}}\n' "$1" "$2" >"${case_dir}/ref.json"
}
set_release() {
	printf '200\n' >"${case_dir}/release.status"
	printf '{"draft":%s}\n' "${1:-false}" >"${case_dir}/release.json"
}
set_tags() {
	local tag separator=
	printf '[' >"${case_dir}/tags.json"
	for tag in "$@"; do
		printf '%s{"name":"%s"}' "${separator}" "${tag}" >>"${case_dir}/tags.json"
		separator=,
	done
	printf ']\n' >>"${case_dir}/tags.json"
}
run_script() {
	(
		cd "${case_dir}" || exit
		export PATH="${mock}:${PATH}" GH_REPO=baskingspot/gh-actions
		export SELF_RELEASE_SHA="${sha}" SELF_RELEASE_MAX_ATTEMPTS=3
		export SELF_RELEASE_POLL_SECONDS=0 MOCK_STATE="${case_dir}"
		"${script}" "$@"
	) >"${case_dir}/out" 2>"${case_dir}/err"
}
expect_success() {
	run_script "$@" || {
		echo "expected success: $*" >&2
		cat "${case_dir}/err" >&2
		exit 1
	}
}
expect_failure() {
	if run_script "$@"; then
		echo "expected failure: $*" >&2
		exit 1
	fi
}
expect_error() {
	grep -qF "$1" "${case_dir}/err" || {
		echo "missing error: $1" >&2
		cat "${case_dir}/err" >&2
		exit 1
	}
}
assert_no_writes() {
	[[ ! -s ${case_dir}/writes ]] || {
		echo "unexpected writes:" >&2
		cat "${case_dir}/writes" >&2
		exit 1
	}
}

# Pending runs are retried. Other commits, branches, and non-push successes do not count.
new_case verify-pending
cat >"${case_dir}/ci.1.json" <<JSON
[{"headSha":"${other}","headBranch":"main","status":"completed","conclusion":"success"},
 {"headSha":"${sha}","headBranch":"feature","status":"completed","conclusion":"success"},
 {"headSha":"${sha}","headBranch":"main","status":"in_progress","conclusion":null}]
JSON
write_runs ci.2.json completed success "${sha}"
expect_success verify
[[ $(<"${case_dir}/ci.count") == 2 ]]
assert_no_writes

# A transient read error stays inside the bounded wait.
new_case verify-transient
: >"${case_dir}/ci.1.fail"
write_runs ci.2.json completed success "${sha}"
expect_success verify
[[ $(<"${case_dir}/ci.count") == 2 ]]
assert_no_writes

# Runs that never finish exhaust the attempt limit without a write.
new_case verify-timeout
write_runs ci in_progress null "${sha}"
write_runs zizmor queued null "${sha}"
expect_failure verify
expect_error 'timed out waiting for ci.yml and zizmor.yml'
[[ $(<"${case_dir}/ci.count") == 3 ]]
assert_no_writes

# A green ci.yml cannot publish without a green zizmor.yml.
new_case verify-zizmor-required
write_runs zizmor completed failure "${sha}"
expect_failure verify
expect_error 'zizmor.yml completed without success'
[[ $(<"${case_dir}/zizmor.count") == 1 ]]
assert_no_writes

# Invalid input fails before the first API call.
new_case invalid-version
printf '0.20\n' >"${case_dir}/VERSION"
expect_failure verify
expect_error 'VERSION must contain one strict X.Y.Z version'
[[ ! -s ${case_dir}/calls ]]

# A new version creates one lightweight ref at the exact push SHA, then a release.
new_case new-release
expect_success publish
cat >"${case_dir}/expected-writes" <<EXPECTED
create-ref refs/tags/v0.20.0 ${sha}
create-release v0.20.0 --repo baskingspot/gh-actions --verify-tag --target ${sha} --title v0.20.0 --generate-notes
EXPECTED
cmp "${case_dir}/expected-writes" "${case_dir}/writes"

# A rerun with both objects is a no-op, even after a later release exists.
new_case idempotent
set_ref commit "${sha}"
set_release
set_tags v0.20.0 v0.21.0
expect_success publish
grep -qF 'release v0.20.0 already exists' "${case_dir}/out"
assert_no_writes

# An existing ref at another commit is a conflict and is never moved.
new_case tag-conflict
set_ref commit "${other}"
expect_failure publish
expect_error "v0.20.0 points at ${other}, not ${sha}"
assert_no_writes

# An annotated tag does not satisfy the lightweight-tag contract.
new_case annotated-tag
set_ref tag "${sha}"
expect_failure publish
expect_error 'v0.20.0 is not a lightweight tag'
assert_no_writes

# A draft is a conflict, not a published release.
new_case draft-release
set_ref commit "${sha}"
set_release true
expect_failure publish
expect_error 'release v0.20.0 is a draft'
assert_no_writes

# An interrupted run creates only the missing release, never another tag.
new_case interrupted
set_ref commit "${sha}"
set_tags v0.20.0
expect_success publish
grep -q '^create-ref ' "${case_dir}/writes" && {
	echo "interrupted run created the tag twice" >&2
	exit 1
}
grep -qxF "create-release v0.20.0 --repo baskingspot/gh-actions --verify-tag --target ${sha} --title v0.20.0 --generate-notes" "${case_dir}/writes"

# A release without its tag is a conflict, not a reason to recreate the tag.
new_case orphan-release
set_release
expect_failure publish
expect_error 'release v0.20.0 exists but its tag is missing'
assert_no_writes

# A version at or below the greatest existing version cannot publish.
new_case downgrade
printf '0.19.0\n' >"${case_dir}/VERSION"
set_tags v0.20.0
expect_failure publish
expect_error 'version 0.19.0 does not move past existing version 0.20.0'
assert_no_writes

new_case same-version-without-ref
set_tags v0.20.0
expect_failure publish
expect_error 'version 0.20.0 does not move past existing version 0.20.0'
assert_no_writes

# A non-404 lookup error fails closed instead of treating the tag as absent.
new_case ref-api-error
printf '500\n' >"${case_dir}/ref.status"
expect_failure publish
expect_error 'HTTP 500'
assert_no_writes

# Numeric comparison handles component lengths without integer conversion.
new_case numeric-version
printf '0.10.0\n' >"${case_dir}/VERSION"
set_tags v0.9.10
expect_success publish
grep -qxF "create-ref refs/tags/v0.10.0 ${sha}" "${case_dir}/writes"

echo 'self-release: 16 tests ok'
