#!/usr/bin/env bash
set -u
root="$(cd "$(dirname "$0")/.." && pwd)"
artifact="${BUILD_BUDGET_ARTIFACT:-}"
if [[ -z "$artifact" ]]; then
	package=$(nix build "$root#build-resources" --no-link --print-out-paths 2>/dev/null) || { printf 'FAIL: build-budget artifact preparation\n' >&2; exit 1; }
	artifact="$package/bin/build-budget"
fi
fixture=$(mktemp -d) || exit 1
trap 'rm-safe -r -- "$fixture" >/dev/null' EXIT
mkdir -p "$fixture/home" "$fixture/runtime" "$fixture/state" "$fixture/tmp" "$fixture/admission"
: > "$fixture/admission/admission.lock"
systemctl() {
	case "$*" in
		*'show agentbuilds.slice'*) printf '34359738368\n' ;;
		*is-active*) return 3 ;;
		*) printf 'success\n1\n' ;;
	esac
}
systemd-run() { printf '%s\0' "$@" > "$ARTIFACT_ARGS"; }
export -f systemctl systemd-run
# Compare the recorded command with the caller's actual argv, including empty
# arguments. Only Bash, never the scope launcher, may interpret the pipeline.
payload=(bash -c 'false | true; echo "status=${PIPESTATUS[0]} home=${HOME:+set}"; false | true; exit ${PIPESTATUS[0]}' probe
	'$HOME' '${UNSET_NAME}' 'prefix${HOME}suffix' '' 'two words' '*;|&' '--expand-environment=yes')
HOME="$fixture/home" XDG_RUNTIME_DIR="$fixture/runtime" XDG_STATE_HOME="$fixture/state" TMPDIR="$fixture/tmp" \
	MECHATRON_ADMISSION_DIR="$fixture/admission" ARTIFACT_ARGS="$fixture/args" \
	timeout --kill-after=1s 3s "$artifact" --project artifact -- "${payload[@]}" > "$fixture/out" 2> "$fixture/err"
status=$?
if [[ "$status" -ne 0 ]]; then
	printf 'FAIL: packaged interpreter cannot admit an isolated job (exit %s)\n' "$status" >&2
	head -n 5 "$fixture/err" >&2
	exit 1
fi
if [[ ! -f "$fixture/args" ]]; then printf 'FAIL: packaged command never reached the recording scope adapter\n' >&2; exit 1; fi
found=false
while IFS= read -r -d '' value; do [[ "$value" != --property=RuntimeMaxSec=1800 ]] || found=true; done < "$fixture/args"
if [[ "$found" != true ]]; then printf 'FAIL: packaged scope has no default runtime limit\n' >&2; exit 1; fi
mapfile -d '' -t argv < "$fixture/args"
literal=false
for i in "${!argv[@]}"; do
	case "${argv[i]}" in
		--) break ;;
		--expand-environment=no) literal=true ;;
		--expand-environment=*) literal=false ;;
	esac
done
if [[ "$literal" != true ]]; then printf 'FAIL: scope can expand shell references before Bash runs\n' >&2; exit 1; fi
if [[ ${argv[i]} != -- || ${argv[i+1]-} != env || ${argv[i+2]-} != TMPDIR=* ]] ||
	! cmp -s <(printf '%s\0' "${payload[@]}") <(printf '%s\0' "${argv[@]:i+3}"); then
	printf 'FAIL: scope changed command arguments\n' >&2
	exit 1
fi
output=$(HOME="$fixture/home" "${argv[@]:i+3}")
status=$?
if [[ "$output" != 'status=1 home=set' || "$status" != 1 ]]; then
	printf 'FAIL: pipeline status lost (exit %s, output %s)\n' "$status" "$output" >&2
	exit 1
fi
if [[ $(jq -s 'length' "$fixture/state/build-budget/runs.ndjson") != 1 ]]; then printf 'FAIL: packaged command has no terminal receipt\n' >&2; exit 1; fi
printf 'build-budget actual executable/interpreter: PASS\n'
