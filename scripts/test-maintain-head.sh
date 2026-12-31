#!/usr/bin/env bash
# Exercise the workflow's actual mutation with a simulated branch advance.
set -euo pipefail
workflow=.github/workflows/maintain.yml
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
yq -r '.jobs.update.steps[] | select(.name == "Push one signed commit") | .run' "$workflow" >"$tmp/push.sh"
export REPO=example/project RUNNER_TEMP="$tmp" BASE_SHA
BASE_SHA=$(git rev-parse HEAD)
export REMOTE_HEAD="$BASE_SHA"
export GIT_DIR GIT_WORK_TREE
GIT_DIR=$(git rev-parse --absolute-git-dir)
GIT_WORK_TREE="$tmp/tree"
export GIT_INDEX_FILE="$tmp/index"
mkdir "$GIT_WORK_TREE"
cd "$GIT_WORK_TREE"
git read-tree HEAD
git checkout-index -a
echo change >>README.md
echo change >"$tmp/headline.txt"
echo details >"$tmp/body.md"
function gh() {
	if [[ $2 == graphql ]]; then
		jq -r '.variables.input.expectedHeadOid' >"$RUNNER_TEMP/expected"
		[[ $(cat "$RUNNER_TEMP/expected") == "$REMOTE_HEAD" ]] || return 1
	else
		echo "$REMOTE_HEAD"
	fi
}
export -f gh
bash "$tmp/push.sh"
rm "$tmp/expected"
export REMOTE_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
if bash "$tmp/push.sh"; then
	echo 'The bot submitted old files against the new head.' >&2
	exit 1
fi
[[ $(cat "$tmp/expected") == "$BASE_SHA" ]]
echo 'maintain: accepted the checkout and rejected the moved head'
