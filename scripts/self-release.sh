#!/usr/bin/env bash
# Verify and publish a gh-actions release from a VERSION change on main.
#
#   self-release.sh verify    Wait for green ci.yml and zizmor.yml runs on the push SHA.
#   self-release.sh publish   Create a lightweight tag and its GitHub release.
#
# The workflow supplies GH_TOKEN, GH_REPO, and SELF_RELEASE_SHA. verify polls at
# most SELF_RELEASE_MAX_ATTEMPTS times, sleeping SELF_RELEASE_POLL_SECONDS
# between attempts. The test mocks gh and needs no network.

set -euo pipefail

mode=${1:-}
repo=${SELF_RELEASE_REPO:-${GH_REPO:-}}
sha=${SELF_RELEASE_SHA:-${GITHUB_SHA:-}}
max_attempts=${SELF_RELEASE_MAX_ATTEMPTS:-240}
poll_seconds=${SELF_RELEASE_POLL_SECONDS:-15}
version_re='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

fail() {
	echo "self-release: $*" >&2
	exit 1
}

[[ ${repo} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail "GH_REPO must name owner/repository"
[[ ${sha} =~ ^[0-9a-fA-F]{40}$ ]] || fail "SELF_RELEASE_SHA must be a full commit SHA"
sha=${sha,,}
[[ ${max_attempts} =~ ^[1-9][0-9]*$ ]] || fail "SELF_RELEASE_MAX_ATTEMPTS must be a positive integer"
[[ ${poll_seconds} =~ ^[0-9]+$ ]] || fail "SELF_RELEASE_POLL_SECONDS must be a non-negative integer"
[[ -f VERSION ]] || fail "VERSION does not exist"
version=$(<VERSION)
[[ ${version} =~ ${version_re} ]] || fail "VERSION must contain one strict X.Y.Z version, got ${version}"
tag="v${version}"

# Print the state of the workflow runs at this exact main push. A read error is
# retried inside the bounded wait.
run_state() {
	local workflow=$1 runs
	if ! runs=$(gh run list --repo "${repo}" --workflow "${workflow}" \
		--commit "${sha}" --event push --limit 100 \
		--json headSha,headBranch,status,conclusion); then
		echo "self-release: could not read ${workflow} runs; will retry" >&2
		echo pending
		return 0
	fi
	jq -r --arg sha "${sha}" '
		[.[] | select(.headSha == $sha and .headBranch == "main")] as $runs
		| if any($runs[]; .status == "completed" and .conclusion == "success") then "success"
		  elif any($runs[]; .status != "completed") then "pending"
		  elif ($runs | length) > 0 then "failed"
		  else "pending" end
	' <<<"${runs}" || echo pending
}

wait_for_checks() {
	local attempt ci='' zizmor=''
	for ((attempt = 1; attempt <= max_attempts; attempt++)); do
		[[ ${ci} == success ]] || ci=$(run_state ci.yml)
		[[ ${zizmor} == success ]] || zizmor=$(run_state zizmor.yml)
		[[ ${ci} == failed ]] && fail "ci.yml completed without success at ${sha}"
		[[ ${zizmor} == failed ]] && fail "zizmor.yml completed without success at ${sha}"
		if [[ ${ci} == success && ${zizmor} == success ]]; then
			echo "ci.yml and zizmor.yml succeeded at ${sha}"
			return 0
		fi
		((attempt < max_attempts)) && sleep "${poll_seconds}"
	done
	fail "timed out waiting for ci.yml and zizmor.yml at ${sha}"
}

# Set body to an API object and return 0, or return 1 when it is absent. Any
# other error stops the release instead of looking like absence.
body=
api_optional() {
	local endpoint=$1 err="${work}/api-error"
	body=
	if body=$(gh api "${endpoint}" 2>"${err}"); then
		return 0
	fi
	if grep -q 'HTTP 404' "${err}"; then
		return 1
	fi
	cat "${err}" >&2
	fail "could not read ${endpoint}"
}

publish_release() {
	local tag_exists=0 release_exists=0 tag_type tag_sha
	local tags names latest newest

	if api_optional "repos/${repo}/git/ref/tags/${tag}"; then
		tag_exists=1
		tag_type=$(jq -r '.object.type // empty' <<<"${body}")
		tag_sha=$(jq -r '.object.sha // empty' <<<"${body}")
		[[ ${tag_type} == commit ]] || fail "${tag} is not a lightweight tag"
		[[ ${tag_sha,,} == "${sha}" ]] || fail "${tag} points at ${tag_sha}, not ${sha}"
	fi

	if api_optional "repos/${repo}/releases/tags/${tag}"; then
		release_exists=1
		[[ $(jq -r '.draft // false' <<<"${body}") != true ]] || fail "release ${tag} is a draft"
	fi

	if ((tag_exists == 1 && release_exists == 1)); then
		echo "release ${tag} already exists at ${sha}"
		return 0
	fi
	if ((tag_exists == 0 && release_exists == 1)); then
		fail "release ${tag} exists but its tag is missing"
	fi

	tags=$(gh api --paginate "repos/${repo}/tags?per_page=100") || fail "could not read repository tags"
	names=$(jq -r '.[].name' <<<"${tags}") || fail "could not parse repository tags"
	latest=$(grep -E '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' <<<"${names}" |
		sed 's/^v//' | sort -V | tail -n 1 || true)

	# An existing exact tag may finish an interrupted release. Every other
	# publication must move past the greatest existing version.
	if [[ -n ${latest} ]] && { ((tag_exists == 0)) || [[ ${version} != "${latest}" ]]; }; then
		newest=$(printf '%s\n%s\n' "${latest}" "${version}" | sort -V | tail -n 1)
		[[ ${version} != "${latest}" && ${newest} == "${version}" ]] ||
			fail "version ${version} does not move past existing version ${latest}"
	fi

	if ((tag_exists == 0)); then
		# Create one lightweight ref. Never PATCH or DELETE an existing ref.
		gh api --method POST "repos/${repo}/git/refs" \
			--field "ref=refs/tags/${tag}" --field "sha=${sha}" >/dev/null
		echo "created lightweight tag ${tag} at ${sha}"
	fi

	if ((release_exists == 0)); then
		gh release create "${tag}" --repo "${repo}" --verify-tag \
			--target "${sha}" --title "${tag}" --generate-notes >/dev/null
		echo "created release ${tag}"
	fi
}

case "${mode}" in
verify)
	wait_for_checks
	;;
publish)
	publish_release
	;;
*)
	echo "usage: $0 verify|publish" >&2
	exit 2
	;;
esac
