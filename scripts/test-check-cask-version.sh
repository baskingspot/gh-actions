#!/usr/bin/env bash
# Tests the check-cask installed-version gate offline with fake brew and binaries.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "${here}/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

fail() {
	printf 'check-cask version: %s\n' "$*" >&2
	exit 1
}

workflow=${root}/.github/workflows/release.yml
gate=${work}/gate.sh
yq -r '.jobs.check-cask.steps[] | select(.name == "Install the cask and run the program") | .run' "${workflow}" >"${gate}"
[[ -s ${gate} ]] || fail "missing install-cask step"

mkdir -p "${work}/bin"
cat >"${work}/bin/brew" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
install) exit 0 ;;
--prefix) printf '%s\n' "${MOCK_PREFIX}" ;;
*) exit 1 ;;
esac
EOF
chmod +x "${work}/bin/brew"

make_case() {
	local name=$1 cask_version=$2 binary=$3 tag=$4
	local dir="${work}/${name}"
	mkdir -p "${dir}/cask" "${work}/${name}-prefix/bin"
	{
		printf 'cask "tool" do\n'
		if [ -n "${cask_version}" ]; then
			printf '  version "%s"\n' "${cask_version}"
		fi
		printf '  on_linux do\n'
		if [ -n "${binary}" ]; then
			printf '    binary "tool-v#{version}-linux-arm64/%s"\n' "${binary}"
		fi
		printf '  end\nend\n'
	} >"${dir}/cask/tool.rb"
	printf '%s\n' "${tag}" >"${dir}/tag"
}

install_binary() {
	local name=$1 stream=$2 output=$3 status=${4:-0}
	local path="${work}/${name}-prefix/bin/tool"
	{
		printf '#!/usr/bin/env bash\n'
		printf "if [ \"\${1:-}\" = --help ]; then exit 0; fi\n"
		printf "printf '%%s\\\\n' '%s' >&%s\n" "${output}" "${stream}"
		printf 'exit %s\n' "${status}"
	} >"${path}"
	chmod +x "${path}"
}

run_gate() {
	local name=$1 expected=$2 tag_set=${3:-yes} check_version=${4:-true}
	local dir="${work}/${name}"
	local -a unsets=() assigns=()
	if [ "${tag_set}" = yes ]; then
		assigns+=(GITHUB_REF_NAME="$(cat "${dir}/tag")")
	else
		unsets+=(-u GITHUB_REF_NAME)
	fi
	if [ "${check_version}" = missing ]; then
		unsets+=(-u CHECK_VERSION)
	else
		assigns+=(CHECK_VERSION="${check_version}")
	fi
	set +e
	(
		cd "${dir}" || exit 1
		env "${unsets[@]}" "${assigns[@]}" PATH="${work}/bin:${PATH}" \
			MOCK_PREFIX="${work}/${name}-prefix" bash "${gate}"
	) >"${work}/${name}.stdout" 2>"${work}/${name}.stderr"
	local status=$?
	set -e
	if [ "${expected}" = ok ]; then
		[ "${status}" -eq 0 ] || {
			cat "${work}/${name}.stdout" "${work}/${name}.stderr" >&2
			fail "${name}: exited ${status}"
		}
	else
		[ "${status}" -ne 0 ] || fail "${name}: expected failure"
	fi
}

make_case stdout-match 1.2.3 tool v1.2.3
install_binary stdout-match 1 "tool 1.2.3"
run_gate stdout-match ok

make_case stderr-match 1.2.3 tool v1.2.3
install_binary stderr-match 2 "tool 1.2.3"
run_gate stderr-match ok

make_case no-v-tag 1.2.3 tool 1.2.3
install_binary no-v-tag 1 "tool 1.2.3"
run_gate no-v-tag ok

make_case wrong-version 1.2.3 tool v1.2.3
install_binary wrong-version 1 "tool 1.2.4"
run_gate wrong-version fail
grep -qF "expected 'tool 1.2.3'" "${work}/wrong-version.stderr" ||
	fail "wrong-version: missing expected message"

make_case nonzero 1.2.3 tool v1.2.3
install_binary nonzero 1 "tool 1.2.3" 7
run_gate nonzero fail
grep -qF -- "--version failed" "${work}/nonzero.stderr" || fail "nonzero: missing failure message"

make_case empty-output 1.2.3 tool v1.2.3
install_binary empty-output 1 ""
run_gate empty-output fail

make_case extra-output 1.2.3 tool v1.2.3
install_binary extra-output 1 "tool 1.2.3 extra"
run_gate extra-output fail

make_case cask-version-mismatch 1.2.4 tool v1.2.3
install_binary cask-version-mismatch 1 "tool 1.2.3"
run_gate cask-version-mismatch fail
grep -qF "does not match tag v1.2.3" "${work}/cask-version-mismatch.stderr" ||
	fail "cask-version-mismatch: missing tag message"

make_case missing-cask-version "" tool v1.2.3
install_binary missing-cask-version 1 "tool 1.2.3"
run_gate missing-cask-version fail

make_case missing-binary 1.2.3 "" v1.2.3
run_gate missing-binary fail

make_case empty-tag 1.2.3 tool ""
install_binary empty-tag 1 "tool 1.2.3"
run_gate empty-tag fail

make_case unset-tag 1.2.3 tool 1.2.3
install_binary unset-tag 1 "tool 1.2.3"
run_gate unset-tag fail no

# The opt-in guard skips the new checks for missing or false check-version.
make_case opt-out-wrong 1.2.4 tool v1.2.3
install_binary opt-out-wrong 1 "tool 1.2.4" 7
run_gate opt-out-wrong ok yes false

make_case opt-out-missing-tag 1.2.4 tool ""
install_binary opt-out-missing-tag 1 "tool 1.2.4" 7
run_gate opt-out-missing-tag ok no false

make_case missing-opt-in 1.2.4 tool v1.2.3
install_binary missing-opt-in 1 "tool 1.2.4" 7
run_gate missing-opt-in ok yes missing

echo 'check-cask version: ok'
