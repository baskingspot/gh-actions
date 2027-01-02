#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2030,SC2031 # GitHub expressions are literal; exported mocks live in step subshells.
# Exercise the maintain composite action and its bounded workflow retries.
set -euo pipefail

workflow=.github/workflows/maintain.yml
action_file=.github/actions/maintain-attempt/action.yml
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

fail() {
	printf 'maintain-head: %s\n' "$*" >&2
	exit 1
}

# Four commits so bounded retries can advance the remote every attempt.
shared="${work}/shared"
mkdir -p "${shared}/src/scripts"
git init -q -b main "${shared}/src"
git -C "${shared}/src" config user.name test
git -C "${shared}/src" config user.email test@example.invalid
git -C "${shared}/src" config commit.gpgsign false
cat >"${shared}/src/scripts/update-toolchain-data.sh" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
printf 'GH_TOKEN=%s GITHUB_TOKEN=%s READ_TOKEN=%s\n' \
	"${GH_TOKEN-unset}" "${GITHUB_TOKEN-unset}" "${READ_TOKEN-unset}" >>"${MOCK_DIR}/toolchain-env"
printf 'toolchain\n' >>README.md
SCRIPT
chmod +x "${shared}/src/scripts/update-toolchain-data.sh"
printf 'one\n' >"${shared}/src/README.md"
git -C "${shared}/src" add README.md scripts/update-toolchain-data.sh
git -C "${shared}/src" commit -q -m one
sha_a=$(git -C "${shared}/src" rev-parse HEAD)
printf 'two\n' >>"${shared}/src/README.md"
git -C "${shared}/src" commit -q -am two
sha_b=$(git -C "${shared}/src" rev-parse HEAD)
printf 'three\n' >>"${shared}/src/README.md"
git -C "${shared}/src" commit -q -am three
sha_c=$(git -C "${shared}/src" rev-parse HEAD)
printf 'four\n' >>"${shared}/src/README.md"
git -C "${shared}/src" commit -q -am four
sha_d=$(git -C "${shared}/src" rev-parse HEAD)

case_dir=
base_sha=
mock_fail=
always_stale=
task_commit=
no_change=
ci_fail_head=
task_name=deps
dep_value=
repo_name=example/project
MOCK_DIR=
CASE_ORIGIN=
MOCK_FAIL=
MOCK_ALWAYS_STALE=
MOCK_TASK_COMMIT=
MOCK_NO_CHANGE=
MOCK_CI_FAIL_HEAD=
MOCK_UPCOMING=

gh() {
	local request expected n=0 url="https://github.com/example/project/commit/0123456789abcdef" next remote
	request=$(cat)
	printf '%s\n' "$*" >>"${MOCK_DIR}/gh-calls"
	printf 'GH_TOKEN=%s GITHUB_TOKEN=%s READ_TOKEN=%s\n' \
		"${GH_TOKEN-unset}" "${GITHUB_TOKEN-unset}" "${READ_TOKEN-unset}" >>"${MOCK_DIR}/gh-env"
	[ -f "${MOCK_DIR}/gh-count" ] && n=$(<"${MOCK_DIR}/gh-count")
	n=$((n + 1))
	printf '%s\n' "${n}" >"${MOCK_DIR}/gh-count"
	printf '%s\n' "${request}" >"${MOCK_DIR}/request-${n}.json"
	if [ "${1:-}" != api ] || [ "${2:-}" != graphql ]; then
		printf 'mock gh: unexpected call: %s\n' "$*" >&2
		return 2
	fi
	expected=$(jq -r '.variables.input.expectedHeadOid' <<<"${request}")
	printf '%s\n' "${expected}" >>"${MOCK_DIR}/gh-heads"
	if [ -s "${MOCK_DIR}/upcoming" ]; then
		next=$(head -n 1 "${MOCK_DIR}/upcoming")
		tail -n +2 "${MOCK_DIR}/upcoming" >"${MOCK_DIR}/upcoming.tmp"
		mv "${MOCK_DIR}/upcoming.tmp" "${MOCK_DIR}/upcoming"
		git --git-dir="${CASE_ORIGIN}" update-ref refs/heads/main "${next}"
		printf '%s\n' "${next}" >"${MOCK_DIR}/remote"
	fi
	remote=$(<"${MOCK_DIR}/remote")
	if [ "${MOCK_FAIL:-}" = forbidden ]; then
		jq -nc '{errors:[{type:"FORBIDDEN",path:["createCommitOnBranch"],message:"Resource not accessible by integration"}]}'
		printf 'gh: Resource not accessible by integration\n' >&2
		return 1
	fi
	if [ "${MOCK_ALWAYS_STALE:-}" = 1 ] || [ "${expected}" != "${remote}" ]; then
		jq -nc --arg expected "${expected}" \
			'{data:{createCommitOnBranch:null},errors:[{type:"STALE_DATA",path:["createCommitOnBranch"],locations:[{line:1,column:48}],message:("Expected branch to point to \"" + $expected + "\" but it did not.  Pull and try again.")}]}'
		printf 'gh: Expected branch to point to "%s" but it did not.  Pull and try again.\n' "${expected}" >&2
		return 1
	fi
	jq -nc --arg url "${url}" '{data:{createCommitOnBranch:{commit:{url:$url}}}}'
}
export -f gh

nix() {
	local head env_line
	head=$(git rev-parse HEAD)
	env_line="GH_TOKEN=${GH_TOKEN-unset} GITHUB_TOKEN=${GITHUB_TOKEN-unset} READ_TOKEN=${READ_TOKEN-unset}"
	case "$*" in
	"develop ../meta --command python3 ../meta/scripts/update-deps.py "*)
		printf '%s\n' "${head}" >>"${MOCK_DIR}/nix-updates"
		printf '%s\n' "${env_line}" >>"${MOCK_DIR}/nix-env"
		if [ "${MOCK_NO_CHANGE:-}" != 1 ]; then
			printf 'updated at %s\n' "${head}" >>README.md
			if [ "${MOCK_TASK_COMMIT:-}" = 1 ]; then
				git commit -q -am local
				printf 'after commit\n' >>README.md
			fi
		fi
		printf 'example: refreshed dependencies at %s\n' "${head}"
		;;
	"develop ../tools --command pinact "*)
		printf '%s\n' "${env_line}" >>"${MOCK_DIR}/pin-env"
		printf 'pinned\n' >>README.md
		printf 'pinact updated actions\n'
		;;
	"develop --command just ci")
		printf '%s\n' "${head}" >>"${MOCK_DIR}/nix-ci"
		printf '%s\n' "${env_line}" >>"${MOCK_DIR}/nix-env"
		if [ -n "${MOCK_CI_FAIL_HEAD:-}" ] && [ "${head}" = "${MOCK_CI_FAIL_HEAD}" ]; then
			printf 'error: recipe `ci` failed on line 1 with exit code 1\n' >&2
			return 1
		fi
		;;
	*)
		printf 'mock nix: unexpected call: %s\n' "$*" >&2
		return 2
		;;
	esac
}
export -f nix

make_case() {
	case_dir="${work}/$1"
	mkdir -p "${case_dir}/tools" "${case_dir}/run" "${case_dir}/mock"
	ln -s "${scripts_dir}" "${case_dir}/tools/scripts"
	git init -q --bare "${case_dir}/origin.git"
	git -C "${shared}/src" push -q "${case_dir}/origin.git" main:refs/heads/all
	git --git-dir="${case_dir}/origin.git" update-ref refs/heads/main "${sha_a}"
	git --git-dir="${case_dir}/origin.git" update-ref -d refs/heads/all
	git --git-dir="${case_dir}/origin.git" symbolic-ref HEAD refs/heads/main
	printf '%s\n' "${sha_a}" >"${case_dir}/mock/remote"
	: >"${case_dir}/mock/upcoming"
	: >"${case_dir}/mock/gh-calls"
	: >"${case_dir}/mock/gh-env"
	: >"${case_dir}/mock/gh-heads"
	: >"${case_dir}/mock/nix-updates"
	: >"${case_dir}/mock/nix-ci"
	: >"${case_dir}/mock/nix-env"
	: >"${case_dir}/mock/pin-env"
	: >"${case_dir}/mock/toolchain-env"
}

run_action_step() {
	local step_name=$1 output_file=$2 cwd=$3 status=0
	local env_json="${work}/step-env.json" env_sh="${work}/step-env.sh" script="${work}/step.sh"
	local key val
	name="${step_name}" yq -r '.runs.steps[] | select(.name == strenv(name)) | .run' "${action_file}" >"${script}"
	[ -s "${script}" ] || fail "action has no run step named ${step_name}"
	name="${step_name}" yq -o=json '.runs.steps[] | select(.name == strenv(name)) | (.env // {})' "${action_file}" >"${env_json}"
	: >"${env_sh}"
	while IFS= read -r key; do
		val=$(jq -r --arg k "${key}" '.[$k]' "${env_json}")
		case "${val}" in
		'${{ inputs.read-token }}') val=read-token ;;
		'${{ inputs.token }}') val=app-token ;;
		'${{ inputs.dep }}') val="${dep_value}" ;;
		'${{ inputs.repo }}') val="${repo_name}" ;;
		'${{ steps.target.outputs.commit }}') val="${base_sha}" ;;
		*) fail "unexpected action env ${key}=${val}" ;;
		esac
		printf 'export %s=%q\n' "${key}" "${val}" >>"${env_sh}"
	done < <(jq -r 'keys[]' "${env_json}")
	: >"${output_file}"
	(
		cd "${cwd}" || exit 1
		unset GH_TOKEN GITHUB_TOKEN READ_TOKEN
		export RUNNER_TEMP="${case_dir}/run"
		export GITHUB_OUTPUT="${output_file}"
		export GITHUB_STEP_SUMMARY="${case_dir}/run/summary.md"
		export MOCK_DIR="${case_dir}/mock"
		export CASE_ORIGIN="${case_dir}/origin.git"
		export MOCK_UPCOMING="${case_dir}/mock/upcoming"
		export MOCK_FAIL="${mock_fail}"
		export MOCK_ALWAYS_STALE="${always_stale}"
		export MOCK_TASK_COMMIT="${task_commit}"
		export MOCK_NO_CHANGE="${no_change}"
		export MOCK_CI_FAIL_HEAD="${ci_fail_head}"
		# shellcheck disable=SC1090
		source "${env_sh}"
		export -f gh nix
		bash "${script}"
	) >"${case_dir}/run/out-${step_name// /-}" 2>"${case_dir}/run/err-${step_name// /-}" || status=$?
	printf '%s\n' "${status}" >"${case_dir}/run/status-${step_name// /-}"
}

prepare_attempt() {
	run_action_step "Start with a fresh checkout" "${case_dir}/run/cleanup.out" "${case_dir}"
	[ "$(<"${case_dir}/run/status-Start-with-a-fresh-checkout")" = 0 ] || fail "the cleanup step failed"
	[ ! -e "${case_dir}/target" ] || fail "the cleanup step did not remove the target"
	git clone -q "${case_dir}/origin.git" "${case_dir}/target"
	git -C "${case_dir}/target" config user.name test
	git -C "${case_dir}/target" config user.email test@example.invalid
	git -C "${case_dir}/target" config commit.gpgsign false
	base_sha=$(git -C "${case_dir}/target" rev-parse HEAD)
}

task_step_name() {
	case "$1" in
	deps) printf '%s\n' "Update the org dependencies" ;;
	pins) printf '%s\n' "Update pinned Actions" ;;
	toolchain) printf '%s\n' "Update the Zig toolchain data" ;;
	*) fail "unexpected test task $1" ;;
	esac
}

run_attempt() {
	local task_step changed stale=false
	prepare_attempt
	task_step=$(task_step_name "${task_name}")
	run_action_step "${task_step}" "${case_dir}/run/task.out" "${case_dir}/target"
	if [ "$(<"${case_dir}/run/status-${task_step// /-}")" != 0 ]; then
		printf 'failed\n' >"${case_dir}/run/attempt"
		: >"${case_dir}/run/stale"
		return 0
	fi
	run_action_step "Check for changes" "${case_dir}/run/changed.out" "${case_dir}/target"
	changed=$(sed -n 's/^changed=//p' "${case_dir}/run/changed.out" | tail -n 1)
	[ -n "${changed}" ] || changed=false
	if [ "${changed}" = true ]; then
		run_action_step "Run the repo's CI" "${case_dir}/run/ci.out" "${case_dir}/target"
		if [ "$(<"${case_dir}/run/status-Run-the-repo's-CI")" != 0 ]; then
			printf 'failed\n' >"${case_dir}/run/attempt"
			: >"${case_dir}/run/stale"
			return 0
		fi
		run_action_step "Push one signed commit" "${case_dir}/run/push.out" "${case_dir}/target"
		if [ "$(<"${case_dir}/run/status-Push-one-signed-commit")" != 0 ]; then
			printf 'failed\n' >"${case_dir}/run/attempt"
			: >"${case_dir}/run/stale"
			return 0
		fi
		stale=$(sed -n 's/^stale=//p' "${case_dir}/run/push.out" | tail -n 1)
		[ -n "${stale}" ] || stale=false
	fi
	printf 'ok\n' >"${case_dir}/run/attempt"
	printf '%s\n' "${stale}" >"${case_dir}/run/stale"
}

# The workflow and action keep credentials on the checkout and push steps.
[ -f "${action_file}" ] || fail "missing .github/actions/maintain-attempt/action.yml"
[ "$(yq -r '.outputs.stale.value' "${action_file}")" = '${{ steps.push.outputs.stale }}' ] || fail "the stale output must come from the push step"
[ "$(yq -r '.runs.steps[] | select(.name == "Push one signed commit") | .id' "${action_file}")" = push ] || fail "the push step needs id push"
[ "$(yq -r '.runs.steps[] | select(.name == "Check for changes") | .id' "${action_file}")" = changed ] || fail "the check step needs id changed"
name="Run the repo's CI" yq -r '.runs.steps[] | select(.name == strenv(name)) | .if' "${action_file}" >"${work}/ci-if"
[ "$(<"${work}/ci-if")" = "steps.changed.outputs.changed == 'true'" ] || fail "CI must run only when changed"
[ "$(yq -r '.runs.steps[] | select(.name == "Push one signed commit") | .if' "${action_file}")" = "steps.changed.outputs.changed == 'true'" ] || fail "push must run only when changed"
ci_line=$(grep -n "name: Run the repo" "${action_file}" | cut -d: -f1)
push_line=$(grep -n "name: Push one signed commit" "${action_file}" | cut -d: -f1)
[ "${ci_line}" -lt "${push_line}" ] || fail "CI must run before push"
[ "$(yq -r '[.jobs.update.steps[] | select(.uses == "./tools/.github/actions/maintain-attempt")] | length' "${workflow}")" = 3 ] || fail "the workflow must run the action three times"
for n in 1 2 3; do
	[ "$(id="attempt${n}" yq -r '.jobs.update.steps[] | select(.id == strenv(id)) | .uses' "${workflow}")" = "./tools/.github/actions/maintain-attempt" ] || fail "attempt${n} must load the action from tools"
	[ "$(id="attempt${n}" yq -r '.jobs.update.steps[] | select(.id == strenv(id)) | .with.token' "${workflow}")" = "\${{ steps.token-flake.outputs.token || steps.token-pins.outputs.token }}" ] || fail "attempt${n} must pass the App token as an input"
	[ "$(id="attempt${n}" yq -r '.jobs.update.steps[] | select(.id == strenv(id)) | .with."read-token"' "${workflow}")" = "\${{ github.token }}" ] || fail "attempt${n} must pass the read-only token as an input"
	[ "$(id="attempt${n}" yq -r '.jobs.update.steps[] | select(.id == strenv(id)) | (.env // {}) | keys | length' "${workflow}")" = 0 ] || fail "attempt${n} must not set token env"
done
[ "$(yq -r '.jobs.update.steps[] | select(.id == "attempt2") | .if' "${workflow}")" = "steps.attempt1.outputs.stale == 'true'" ] || fail "attempt2 condition is wrong"
[ "$(yq -r '.jobs.update.steps[] | select(.id == "attempt3") | .if' "${workflow}")" = "steps.attempt2.outputs.stale == 'true'" ] || fail "attempt3 condition is wrong"
[ "$(yq -r '.jobs.update.steps[] | select(.name == "Stop after three moved heads") | .if' "${workflow}")" = "steps.attempt3.outputs.stale == 'true'" ] || fail "the final failure condition is wrong"
[ "$(grep -cF "ref: \${{ matrix.repo == github.event.repository.name && github.event.repository.default_branch || '' }}" "${workflow}")" = 3 ] || fail "every attempt must preserve the checkout ref expression"
[ "$(grep -cF 'inputs.token' "${action_file}")" = 2 ] || fail "the App token must map only to checkout and push"
[ "$(grep -cF 'inputs.read-token' "${action_file}")" = 2 ] || fail "the read token must map only to pinact and the toolchain update"
[ "$(yq -r '.runs.steps[0].name' "${action_file}")" = "Start with a fresh checkout" ] || fail "the action must remove the target first"
grep -qF 'rm -rf -- target' "${action_file}" || fail "the action must remove the literal target path"
[ "$(yq -r '.runs.steps[] | select(.id == "target") | .with.token' "${action_file}")" = '${{ inputs.token }}' ] || fail "checkout must receive the App token"
[ "$(yq -r '.runs.steps[] | select(.id == "target") | .with.repository' "${action_file}")" = '${{ inputs.repo }}' ] || fail "checkout must receive the repo input"
[ "$(yq -r '.runs.steps[] | select(.id == "target") | .with.ref' "${action_file}")" = '${{ inputs.ref }}' ] || fail "checkout must preserve the ref input"
[ "$(yq -r '.runs.steps[] | select(.id == "target") | .with.persist-credentials' "${action_file}")" = false ] || fail "checkout must not persist credentials"
[ "$(yq -r '.runs.steps[] | select(.name == "Push one signed commit") | .env.GH_TOKEN' "${action_file}")" = '${{ inputs.token }}' ] || fail "push must receive the App token"
[ "$(yq -r '.runs.steps[] | select(.name == "Push one signed commit") | .env.BASE_SHA' "${action_file}")" = '${{ steps.target.outputs.commit }}' ] || fail "push must use the checkout SHA"
[ "$(yq -r '.runs.steps[] | select(.name == "Push one signed commit") | .env.REPO' "${action_file}")" = '${{ inputs.repo }}' ] || fail "push must receive the repo"
[ "$(yq -r '.runs.steps[] | select(.name == "Push one signed commit") | .env | keys | join(",")' "${action_file}")" = "BASE_SHA,GH_TOKEN,REPO" ] || fail "push has unexpected env"
[ "$(yq -r '.runs.steps[] | select(.name == "Update pinned Actions") | .env.GITHUB_TOKEN' "${action_file}")" = '${{ inputs.read-token }}' ] || fail "pinact must receive the read token"
[ "$(yq -r '.runs.steps[] | select(.name == "Update pinned Actions") | .env | keys | join(",")' "${action_file}")" = "GITHUB_TOKEN" ] || fail "pinact has unexpected env"
[ "$(yq -r '.runs.steps[] | select(.name == "Update the Zig toolchain data") | .env.GITHUB_TOKEN' "${action_file}")" = '${{ inputs.read-token }}' ] || fail "the toolchain update must receive the read token"
[ "$(yq -r '.runs.steps[] | select(.name == "Update the Zig toolchain data") | .env | keys | join(",")' "${action_file}")" = "GITHUB_TOKEN" ] || fail "the toolchain update has unexpected env"
[ "$(yq -r '.runs.steps[] | select(.name == "Update the org dependencies") | .env | keys | join(",")' "${action_file}")" = "DEP" ] || fail "the deps update has unexpected env"
for name in "Update flake.lock" "Update pinned base images" "Check for changes" "Run the repo's CI"; do
	[ "$(name="${name}" yq -r '.runs.steps[] | select(.name == strenv(name)) | (.env // {}) | keys | length' "${action_file}")" = 0 ] || fail "${name} must not receive credentials"
done

# A stale head retries on a fresh checkout and reruns the task and CI.
make_case retry
mock_fail=
always_stale=
task_commit=
no_change=
ci_fail_head=
task_name=deps
printf '%s\n' "${sha_b}" >"${case_dir}/mock/upcoming"
run_attempt
[ "$(<"${case_dir}/run/attempt")" = ok ] && [ "$(<"${case_dir}/run/stale")" = true ] || fail "the first attempt did not report a stale head"
if grep -q '^gh: ' "${case_dir}/run/err-Push-one-signed-commit"; then
	fail "a recovered stale attempt echoed the gh error line"
fi
grep -qF 'maintain: the branch head moved before the commit' "${case_dir}/run/err-Push-one-signed-commit" || fail "the stale attempt did not report the moved head"
run_attempt
[ "$(<"${case_dir}/run/attempt")" = ok ] && [ "$(<"${case_dir}/run/stale")" = false ] || fail "the retry did not succeed: $(<"${case_dir}/run/err-Push-one-signed-commit")"
[ "$(wc -l <"${case_dir}/mock/gh-calls")" = 2 ] || fail "expected two commit attempts"
expected_heads=$(printf '%s\n%s' "${sha_a}" "${sha_b}")
[ "$(<"${case_dir}/mock/gh-heads")" = "${expected_heads}" ] || fail "each attempt must use its own checkout SHA"
[ "$(<"${case_dir}/mock/nix-updates")" = "${expected_heads}" ] || fail "the task did not rerun on the new head"
[ "$(<"${case_dir}/mock/nix-ci")" = "${expected_heads}" ] || fail "CI did not rerun on the new head"
[ "$(git -C "${case_dir}/target" rev-parse HEAD)" = "${sha_b}" ] || fail "the retry did not start from a fresh checkout"
request2="${case_dir}/mock/request-2.json"
[ "$(jq -r '.variables.input.expectedHeadOid' "${request2}")" = "${sha_b}" ] || fail "the retry submitted the old head"
[ "$(jq -r '.variables.input.message.headline' "${request2}")" = "deps: align the org dependencies" ] || fail "the retry lost the commit headline"
jq -r '.variables.input.fileChanges.additions[] | select(.path == "README.md") | .contents' "${request2}" |
	base64 -d >"${case_dir}/run/readme2"
grep -qx 'two' "${case_dir}/run/readme2" || fail "the retry reused files from the old checkout"
grep -qF "updated at ${sha_b}" "${case_dir}/run/readme2" || fail "the retry did not update the new head"
if grep -qF "updated at ${sha_a}" "${case_dir}/run/readme2"; then
	fail "the retry kept old update contents"
fi
if grep -qvxF 'GH_TOKEN=unset GITHUB_TOKEN=unset READ_TOKEN=unset' "${case_dir}/mock/nix-env"; then
	fail "a task or CI inherited a token: $(<"${case_dir}/mock/nix-env")"
fi
if grep -qvxF 'GH_TOKEN=app-token GITHUB_TOKEN=unset READ_TOKEN=unset' "${case_dir}/mock/gh-env"; then
	fail "the commit mutation did not receive only the App token"
fi
if grep -rq '^gh: ' "${case_dir}/run"/err-*; then
	fail "a recovered stale attempt echoed the gh error line"
fi

# A CI failure on the fresh retry checkout stops before the mutation.
make_case ci_fail
mock_fail=
always_stale=
task_commit=
no_change=
ci_fail_head=${sha_b}
task_name=deps
printf '%s\n' "${sha_b}" >"${case_dir}/mock/upcoming"
run_attempt
[ "$(<"${case_dir}/run/stale")" = true ] || fail "the first attempt did not report a stale head"
run_attempt
[ "$(<"${case_dir}/run/attempt")" = failed ] || fail "the second CI failure did not fail the attempt"
[ "$(wc -l <"${case_dir}/mock/gh-calls")" = 1 ] || fail "a mutation ran after the second CI failed"
[ ! -e "${case_dir}/mock/request-2.json" ] || fail "a failed CI still sent a second mutation"
[ "$(<"${case_dir}/mock/nix-ci")" = "${expected_heads}" ] || fail "CI did not run on both checkouts before failing"

# A head that keeps moving stops after three attempts.
make_case bounded
mock_fail=
always_stale=
task_commit=
no_change=
ci_fail_head=
task_name=deps
printf '%s\n%s\n%s\n' "${sha_b}" "${sha_c}" "${sha_d}" >"${case_dir}/mock/upcoming"
for n in 1 2 3; do
	run_attempt
	[ "$(<"${case_dir}/run/attempt")" = ok ] && [ "$(<"${case_dir}/run/stale")" = true ] || fail "bounded attempt ${n} did not report stale"
done
[ "$(wc -l <"${case_dir}/mock/gh-calls")" = 3 ] || fail "the retry bound was not three attempts"
[ "$(<"${case_dir}/mock/gh-heads")" = "$(printf '%s\n%s\n%s' "${sha_a}" "${sha_b}" "${sha_c}")" ] || fail "bounded attempts used the wrong checkout SHAs"
[ "$(<"${case_dir}/mock/nix-updates")" = "$(printf '%s\n%s\n%s' "${sha_a}" "${sha_b}" "${sha_c}")" ] || fail "the bounded retry did not rerun the task three times"
[ "$(<"${case_dir}/mock/nix-ci")" = "$(printf '%s\n%s\n%s' "${sha_a}" "${sha_b}" "${sha_c}")" ] || fail "the bounded retry did not rerun CI three times"
[ "$(<"${case_dir}/mock/remote")" = "${sha_d}" ] || fail "the remote did not advance three times"
final_run=$(yq -r '.jobs.update.steps[] | select(.name == "Stop after three moved heads") | .run' "${workflow}")
printf '%s\n' "${final_run}" >"${work}/final.sh"
status=0
bash "${work}/final.sh" >"${case_dir}/run/out-final" 2>"${case_dir}/run/err-final" || status=$?
[ "${status}" != 0 ] || fail "the bound failure step succeeded"
grep -qF 'moved on all 3 attempts' "${case_dir}/run/err-final" || fail "the bound failure did not name the attempts"

# Any other mutation error stops without a retry.
make_case forbidden
mock_fail=forbidden
always_stale=
task_commit=
no_change=
ci_fail_head=
task_name=deps
run_attempt
[ "$(<"${case_dir}/run/attempt")" = failed ] || fail "a forbidden mutation succeeded"
[ "$(wc -l <"${case_dir}/mock/gh-calls")" = 1 ] || fail "a non-stale error was retried"
[ "$(wc -l <"${case_dir}/mock/nix-updates")" = 1 ] || fail "a non-stale error reran the task"
grep -qF 'Resource not accessible' "${case_dir}/run/err-Push-one-signed-commit" || fail "the forbidden error was not reported"

# A local checkout change fails before the mutation.
make_case moved
mock_fail=
always_stale=
task_commit=1
no_change=
ci_fail_head=
task_name=deps
run_attempt
[ "$(<"${case_dir}/run/attempt")" = failed ] || fail "a moved checkout was accepted"
[ ! -s "${case_dir}/mock/gh-calls" ] || fail "a moved checkout reached the commit API"

# A task with no diff does not run CI or the mutation.
make_case nothing
mock_fail=
always_stale=
task_commit=
no_change=1
ci_fail_head=
task_name=deps
run_attempt
[ "$(<"${case_dir}/run/attempt")" = ok ] && [ "$(<"${case_dir}/run/stale")" = false ] || fail "a no-change task failed"
[ ! -s "${case_dir}/mock/gh-calls" ] || fail "a no-change task called the commit API"
[ ! -s "${case_dir}/mock/nix-ci" ] || fail "a no-change task ran CI"
grep -qxF 'changed=false' "${case_dir}/run/changed.out" || fail "a no-change task did not report changed=false"

# The read-only token reaches pinact, not the repo CI or push.
make_case pins
mock_fail=
always_stale=
task_commit=
no_change=
ci_fail_head=
task_name=pins
run_attempt
[ "$(<"${case_dir}/run/attempt")" = ok ] && [ "$(<"${case_dir}/run/stale")" = false ] || fail "a pins update failed: $(<"${case_dir}/run/err-Update-pinned-Actions")"
[ "$(wc -l <"${case_dir}/mock/pin-env")" = 2 ] || fail "both pinact runs must receive the read-only token"
if grep -qvxF 'GH_TOKEN=unset GITHUB_TOKEN=read-token READ_TOKEN=unset' "${case_dir}/mock/pin-env"; then
	fail "pinact did not receive only the read-only token"
fi
if grep -qvxF 'GH_TOKEN=unset GITHUB_TOKEN=unset READ_TOKEN=unset' "${case_dir}/mock/nix-env"; then
	fail "the pins CI inherited a token"
fi
if grep -qvxF 'GH_TOKEN=app-token GITHUB_TOKEN=unset READ_TOKEN=unset' "${case_dir}/mock/gh-env"; then
	fail "the pins push did not receive the App token"
fi
[ "$(jq -r '.variables.input.message.headline' "${case_dir}/mock/request-1.json")" = "ci: update pinned actions" ] || fail "the pins headline changed"

# The toolchain task gets the read-only token, not the App token.
make_case toolchain
mock_fail=
always_stale=
task_commit=
no_change=
ci_fail_head=
task_name=toolchain
run_attempt
[ "$(<"${case_dir}/run/attempt")" = ok ] && [ "$(<"${case_dir}/run/stale")" = false ] || fail "a toolchain update failed: $(<"${case_dir}/run/err-Update-the-Zig-toolchain-data")"
[ "$(<"${case_dir}/mock/toolchain-env")" = 'GH_TOKEN=unset GITHUB_TOKEN=read-token READ_TOKEN=unset' ] || fail "the toolchain script received the wrong credentials"
if grep -qvxF 'GH_TOKEN=unset GITHUB_TOKEN=unset READ_TOKEN=unset' "${case_dir}/mock/nix-env"; then
	fail "the toolchain CI inherited a token"
fi
[ "$(jq -r '.variables.input.message.headline' "${case_dir}/mock/request-1.json")" = "zig-toolchain: update the release data" ] || fail "the toolchain headline changed"

echo 'maintain-head: ok'
