#!/usr/bin/env bash
# Unit tests for setup-zig.sh. No network: the full install runs in
# .github/workflows/setup-zig.yml on every runner the org uses.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
. "${here}/setup-zig.sh"

fail() {
	printf 'not ok: %s\n' "$*" >&2
	exit 1
}

eq() {
	[ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"
}

eq "$(solve_filename 0.16.0 aarch64 linux)" zig-aarch64-linux-0.16.0.tar.xz 'the new tarball name'
eq "$(solve_filename 0.14.1 x86_64 linux)" zig-x86_64-linux-0.14.1.tar.xz 'the version the name changed'
eq "$(solve_filename 0.14.0 x86_64 linux)" zig-linux-x86_64-0.14.0.tar.xz 'the old tarball name'
eq "$(solve_filename 0.16.0 x86_64 windows)" zig-x86_64-windows-0.16.0.zip 'Windows is a zip'
eq "$(solve_filename 0.16.0 aarch64 macos)" zig-aarch64-macos-0.16.0.tar.xz 'macOS'

at_least 0.16.0 0.14.1 || fail '0.16.0 is at least 0.14.1'
at_least 0.14.1 0.14.1 || fail 'a version is at least itself'
at_least 0.14.0 0.14.1 && fail '0.14.0 is not 0.14.1'
at_least 0.17.0-dev.1+abcdef012 0.14.1 || fail 'a development build is newer'

signature_names $'timestamp:1776174236\tfile:zig-x.tar.xz\thashed' zig-x.tar.xz ||
	fail 'the file field'
signature_names $'timestamp:1\tfile:zig-x.tar.xz.evil\thashed' zig-x.tar.xz &&
	fail 'a longer name is not the name'
signature_names $'timestamp:1\tfile:other.tar.xz\thashed' zig-x.tar.xz &&
	fail 'another name is not the name'

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

# A stand-in for ziglang.org/download/index.json, in its own shape: version
# keys at the top, and the same version inside a tarball URL, which must not be
# mistaken for a key.
index=$(
	cat <<'JSON'
{
  "master": {
    "version": "0.18.0-dev.1708+99ab0934a",
    "src": { "tarball": "https://ziglang.org/builds/zig-0.18.0-dev.1708+99ab0934a.tar.xz" }
  },
  "0.17.1": {
    "x86_64-linux": { "tarball": "https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz" }
  },
  "0.17.0": { "date": "2026-10-01" },
  "0.16.0": { "date": "2026-04-01" },
  "0.15.2": { "date": "2025-12-01" }
}
JSON
)

eq "$(newest_in_line 0.17.0 <<<"${index}")" 0.17.1 'the newest patch in the floor line'
eq "$(newest_in_line 0.16.0 <<<"${index}")" 0.16.0 'a line whose only release is the floor'
eq "$(newest_in_line 0.15.0 <<<"${index}")" 0.15.2 'a floor older than every patch in its line'
eq "$(newest_in_line 0.19.0 <<<"${index}")" '' 'a line the index does not know'
eq "$(newest_in_line 0.17.0 </dev/null)" '' 'an empty index'

# curl is the only network call in the script, so these tests replace it and
# zig_index and resolve_line run exactly as shipped. The mirror is asked first
# and the publisher second; `offline` makes both of them fail.
log="${work}/curl.log"
curl() {
	printf '%s\n' "${*: -1}" >>"${log}"
	[ -z "${offline:-}" ] || return 6
	printf '%s\n' "${index}"
}

# resolve_line is the whole rule: the index when it answers, the floor when it
# does not, and never a downgrade.
eq "$(resolve_line 0.17.0 2>/dev/null)" 0.17.1 'the floor resolves to the newest patch'
eq "$(resolve_line 0.16.0 2>/dev/null)" 0.16.0 'a floor with nothing newer in its line'
eq "$(resolve_line 0.17.5 2>/dev/null)" 0.17.5 'a floor newer than the index is not downgraded'
eq "$(resolve_line 0.17.0-dev.1234+abcdef012 2>/dev/null)" \
	0.17.0-dev.1234+abcdef012 'a development build is one build, not a line'

eq "$(sed -n 1p "${log}")" "${MIRROR}/download/index.json" 'the mirror is asked first'

: >"${log}"
offline=1
eq "$(resolve_line 0.17.0 2>/dev/null)" 0.17.0 'an unreachable index falls back to the floor'
eq "$(sed -n 2p "${log}")" 'https://ziglang.org/download/index.json' 'the publisher is the fallback'
unset offline

eq "$(canonical_url zig-x86_64-linux-0.16.0.tar.xz 0.16.0)" \
	'https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz' 'a release'
eq "$(canonical_url zig-x86_64-linux-0.17.0-dev.1+abcdef012.tar.xz 0.17.0-dev.1+abcdef012)" \
	'https://ziglang.org/builds/zig-x86_64-linux-0.17.0-dev.1+abcdef012.tar.xz' 'a development build'

printf '.minimum_zig_version = "0.17.0",\n' >"${work}/build.zig.zon"
eq "$(cd "${work}" && zon_floor)" 0.17.0 'the floor from build.zig.zon'

mkdir -p "${work}/empty"
if (cd "${work}/empty" && zon_floor 2>/dev/null); then
	fail 'a missing version and build.zig.zon must fail'
fi

printf 'ok\n'
