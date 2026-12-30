#!/usr/bin/env bash
# Run the zizmor workflow gate step offline against a mocked compare API.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "${here}/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

fail() {
	printf 'not ok: %s\n' "$*" >&2
	exit 1
}

eq() {
	[ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"
}

workflow=${root}/.github/workflows/zizmor.yml
gate=${work}/gate.sh
yq -r '.jobs.zizmor.steps[] | select(.id == "gate") | .run' "${workflow}" >"${gate}"
[[ -s ${gate} ]] || fail "missing gate script"
# Both checkout and the audit must depend on the same gate.
conditions=$(yq -r '.jobs.zizmor.steps[] | select(.uses) | .if' "${workflow}")
condition="\${{ !cancelled() && steps.gate.outputs.audit != 'false' }}"
eq "${conditions}" "${condition}"$'\n'"${condition}" 'gate conditions'

mkdir -p "${work}/bin"
cat >"${work}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${MOCK_GH_LOG}"
if [ "${MOCK_GH_FAIL:-0}" = 1 ]; then
	printf 'mock compare failure\n' >&2
	exit 22
fi
cat "${MOCK_GH_RESPONSE}"
EOF
chmod +x "${work}/bin/gh"

before_sha=1111111111111111111111111111111111111111
after_sha=2222222222222222222222222222222222222222
base_sha=3333333333333333333333333333333333333333
head_sha=4444444444444444444444444444444444444444
other_sha=5555555555555555555555555555555555555555
export PATH="${work}/bin:${PATH}" GH_TOKEN=test-token EVENT_NAME=push
export REPOSITORY=baskingspot/example MOCK_GH_RESPONSE="${work}/response.json" MOCK_GH_FAIL=0
export PUSH_BEFORE="${before_sha}" PUSH_AFTER="${after_sha}" PR_BASE="${base_sha}" PR_HEAD="${head_sha}"
response=
count=0

run_gate() {
	local name=$1 expected=$2 calls=${3:-1}
	local out="${work}/${name}.out" log="${work}/${name}.log" status actual endpoint
	: >"${out}"
	: >"${log}"
	printf '%s' "${response}" >"${MOCK_GH_RESPONSE}"
	set +e
	GITHUB_OUTPUT="${out}" MOCK_GH_LOG="${log}" bash "${gate}" \
		>"${work}/${name}.stdout" 2>"${work}/${name}.stderr"
	status=$?
	set -e
	if [ "${status}" -ne 0 ]; then
		cat "${work}/${name}.stdout" "${work}/${name}.stderr" >&2
		fail "${name}: exit ${status}"
	fi
	actual=$(awk -F= '$1 == "audit" {print $2}' "${out}")
	eq "${actual}" "${expected}" "${name}: decision"
	eq "$(awk 'END {print NR}' "${log}")" "${calls}" "${name}: compare calls"
	if [ "${calls}" = 1 ]; then
		case "${EVENT_NAME}" in
		push) endpoint="api repos/${REPOSITORY}/compare/${PUSH_BEFORE}...${PUSH_AFTER}" ;;
		pull_request) endpoint="api repos/${REPOSITORY}/compare/${PR_BASE}...${PR_HEAD}" ;;
		*) fail "${name}: an unexpected event used the API" ;;
		esac
		eq "$(cat "${log}")" "${endpoint}" "${name}: endpoint"
	fi
	count=$((count + 1))
}

compare() {
	local name=$1 expected=$2 status=$3 merge_base=$4 files=$5
	response=$(jq -cn --arg s "${status}" --arg m "${merge_base}" \
		"{status: \$s, merge_base_commit: {sha: \$m}, files: ${files}}")
	run_gate "${name}" "${expected}"
}

raw() {
	response=$2
	run_gate "$1" true
}

modified() {
	jq -cn --arg p "$1" '[{filename: $p, status: "modified"}]'
}

irrelevant=(
	'README.md' 'src/main.zig' '.GitHub/workflows/ci.yml' 'docs/action.yml.bak'
	'action.yml.d/ci.yml' 'zizmor.yml.bak' 'not-zizmor.yml' '.gitignore.example'
	'pre-commit-config.yaml' $'docs/a b\tc\n`$()`*.zig'
)
for i in "${!irrelevant[@]}"; do
	compare "irrelevant-${i}" false ahead "${before_sha}" "$(modified "${irrelevant[i]}")"
done

relevant=(
	'.github' '.github/workflows/ci.yml' 'nested/.github/workflows/ci.yml' 'action.yml'
	'actions/demo/action.yaml' 'zizmor.yml' 'zizmor.yaml' '.zizmor.yml' 'config/zizmor.yaml'
	'.gitignore' 'nested/.gitignore' '.ignore' 'nested/.ignore'
	'.pre-commit-config.yaml' '.pre-commit-hooks.yaml'
)
for i in "${!relevant[@]}"; do
	compare "relevant-${i}" true ahead "${before_sha}" "$(modified "${relevant[i]}")"
done

compare empty-push false identical "${before_sha}" '[]'
EVENT_NAME=pull_request
compare irrelevant-pr false diverged "${base_sha}" "$(modified 'src/main.zig')"
compare relevant-pr true ahead "${base_sha}" "$(modified '.github/workflows/ci.yml')"
EVENT_NAME=push
compare rename-away true ahead "${before_sha}" \
	'[{filename: "docs/ci.md", previous_filename: ".github/workflows/ci.yml", status: "renamed"}]'
compare rename-to true ahead "${before_sha}" \
	'[{filename: "actions/demo/action.yml", previous_filename: "docs/ci.md", status: "renamed"}]'
compare rename-irrelevant false ahead "${before_sha}" \
	'[{filename: "docs/new.md", previous_filename: "docs/old.md", status: "renamed"}]'

bad_files=(
	'[{status: "modified"}]' '[{filename: "", status: "modified"}]' '[{filename: 7, status: "modified"}]'
	'[null]' '[{filename: "README.md"}]' '[{filename: "README.md", status: "mystery"}]'
	'[{filename: "docs/new.md", status: "renamed"}]' '[{filename: "docs/new.md", status: "copied"}]'
	'[{filename: "docs/new.md", previous_filename: null, status: "renamed"}]'
	'[{filename: "docs/new.md", previous_filename: 7, status: "renamed"}]'
)
for i in "${!bad_files[@]}"; do
	compare "bad-file-${i}" true ahead "${before_sha}" "${bad_files[i]}"
done

compare non-ancestor-push true diverged "${other_sha}" "$(modified 'README.md')"
compare inconsistent-push true ahead "${other_sha}" "$(modified 'README.md')"
compare behind-push true behind "${before_sha}" "$(modified 'README.md')"
EVENT_NAME=pull_request
compare unknown-pr-status true mystery "${base_sha}" "$(modified 'README.md')"
EVENT_NAME=push
compare files-299 false ahead "${before_sha}" "$(jq -cn '[range(0; 299) | {filename: "src/file-\(.) .zig", status: "modified"}]')"
compare files-300 true ahead "${before_sha}" "$(jq -cn '[range(0; 300) | {filename: "src/file-\(.) .zig", status: "modified"}]')"

raw missing-files "$(printf '{"status":"ahead","merge_base_commit":{"sha":"%s"}}' "${before_sha}")"
raw null-files "$(printf '{"status":"ahead","merge_base_commit":{"sha":"%s"},"files":null}' "${before_sha}")"
raw missing-compare-status "$(printf '{"merge_base_commit":{"sha":"%s"},"files":[]}' "${before_sha}")"
raw missing-merge-base '{"status":"ahead","files":[]}'
raw array-response '[]'
raw malformed-json 'not json'
MOCK_GH_FAIL=1 raw api-error '{}'

PUSH_BEFORE=0000000000000000000000000000000000000000 run_gate new-branch true 0
PUSH_AFTER=0000000000000000000000000000000000000000 run_gate deleted-branch true 0
PUSH_BEFORE=invalid run_gate invalid-push true 0
EVENT_NAME=pull_request PR_HEAD='' run_gate missing-pr-head true 0
EVENT_NAME=workflow_dispatch run_gate unknown-event true 0
REPOSITORY='' run_gate missing-repo true 0

printf 'zizmor-gate: ok (%d cases)\n' "${count}"
