#!/usr/bin/env bash
# Print a markdown section for the blocked proposals in update-deps.py --apply
# output read from FILE. Print nothing when no proposal is blocked.
set -euo pipefail

if [ "$#" -ne 1 ]; then
	printf 'usage: %s FILE\n' "$0" >&2
	exit 2
fi

blocked=$(awk '
	/^[^ ].*: keep / { keep = 1; print; next }
	keep && /^  / { print; next }
	{ keep = 0 }
' "$1")

if [ -z "${blocked}" ]; then
	exit 0
fi

# shellcheck disable=SC2016 # The backticks are Markdown fences, not a command.
printf '## Blocked dependency updates\n\n```text\n%s\n```\n' "${blocked}"
