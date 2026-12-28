#!/usr/bin/env bash
# Tests blocked-summary.sh without network or GitHub.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

printf 'http: up to date\n' >"${work}/none"
if [ -n "$("${here}/blocked-summary.sh" "${work}/none")" ]; then
	printf 'a clean run produced a summary\n' >&2
	exit 1
fi

cat >"${work}/mixed" <<'EOF'
age: testingx v0.6.0 -> v0.7.0
grpc: keep tls v0.9.0
  proposed: grpc → tls v0.12.0
  pinned:   grpc → http 99ecd94 → tls v0.9.0
  needs:    an http release with tls v0.12.0
http: up to date
EOF

out=$("${here}/blocked-summary.sh" "${work}/mixed")
grep -qF '## Blocked dependency updates' <<<"${out}"
grep -qF '```text' <<<"${out}"
grep -qF 'grpc: keep tls v0.9.0' <<<"${out}"
grep -qF '  needs:    an http release with tls v0.12.0' <<<"${out}"
if grep -qF 'age: testingx' <<<"${out}" || grep -qF 'http: up to date' <<<"${out}"; then
	printf 'non-blocked lines leaked into the summary\n' >&2
	exit 1
fi

echo 'blocked-summary: ok'
