#!/usr/bin/env bash
set -u
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$HOME/dotfiles/bin/src/capture.bash"
failures=0
checks=0
assert() {
	checks=$((checks + 1))
	if ! "$@"; then printf 'not ok - %s\n' "$*" >&2; failures=$((failures + 1)); fi
}
if [[ ! -f "$root/scripts/build-budget" || ! -f "$root/scripts/build-oom-watch" ]]; then
	printf 'not ok - build resource implementation missing\n' >&2
	exit 1
fi
# The same controls can verify the immutable executable before/after handover.
source "${BUILD_BUDGET_IMPLEMENTATION:-$root/scripts/build-budget}"
source "$root/scripts/build-oom-watch"

# Project labels form a classifier over accepted and rejected input sets.
for project in validate validate_gui a-b foo123; do assert build_budget_valid_project "$project"; done
for project in '' '../bad' 'two words' '-flag' 'a/b' $'a\nb'; do
	if build_budget_valid_project "$project"; then assert false; else assert true; fi
done
args=()
build_budget_args args validate unit-id '/work/a b' bash -c 'exit 7'
assert test "${args[0]}" = '--user'
assert test "${args[3]}" = '--slice=agentbuilds.slice'
assert test "${args[4]}" = '--unit=build-validate-unit-id.scope'
assert test "${args[5]}" = '--working-directory=/work/a b'
# MemoryHigh equals MemoryMax: with no swap, the band between them only reclaims
# page cache, so an over-budget job crawled to its runtime limit instead of failing.
assert test "${args[6]}" = '--property=MemoryHigh=16G'
assert test "${args[7]}" = '--property=MemoryMax=16G'
assert test "${args[8]}" = '--property=MemorySwapMax=0'
assert test "${args[9]}" = '--property=OOMPolicy=stop'
assert test "${args[10]}" = '--property=RuntimeMaxSec=1800'
assert test "${args[11]}" = '--property=TimeoutStopSec=5s'
assert test "${args[12]}" = '--expand-environment=no'
assert test "${args[13]}" = '--'
assert test "${args[16]-}" = 'exit 7'

# The scope's unit Result is systemd's own view (success unless systemd stopped
# it), not the command's outcome: a command that fails or is killed by an outside
# signal still leaves Result=success. The verdict classifies both together.
for case in \
	'0|success|passed' '0||passed' \
	'1|success|failed' '7|success|failed' '101|success|failed' '126|success|failed' '127|success|failed' '255|success|failed' \
	'130|success|interrupted' '134|success|interrupted' '137|success|interrupted' '143|success|interrupted' '166|success|interrupted' \
	'143|timeout|runtime-limit' '0|timeout|runtime-limit' \
	'137|oom-kill|memory-limit' '1|oom-kill|memory-limit' \
	'1|exit-code|failed' '143|signal|interrupted'; do
	IFS='|' read -r case_exit case_result case_verdict <<< "$case"
	assert test "$(build_budget_verdict "$case_exit" "$case_result")" = "$case_verdict"
done
out='' err='' rc=0
capture build_budget_main --project '../bad' -- true
assert test "$rc" -eq 2
capture build_budget_main --project validate
assert test "$rc" -eq 2
capture build_budget_main --help
assert test "$rc" -eq 0
assert test "${out#*build-budget}" != "$out"

message='oom-kill:constraint=CONSTRAINT_MEMCG,nodemask=(null),cpuset=build-validate-123.scope,mems_allowed=0,oom_memcg=/user.slice/user-1000.slice/user@1000.service/agentbuilds.slice/build-validate-123.scope,task_memcg=/user.slice/user-1000.slice/user@1000.service/agentbuilds.slice/build-validate-123.scope,task=test,pid=42,uid=1000'
capture build_oom_record "$message" '2026-10-09T23:00:00Z' 17179869184 17179869184
assert test "$rc" -eq 0
assert test "$(jq -r '.classification' <<< "$out")" = 'job-limit'
assert test "$(jq -r '.unit' <<< "$out")" = 'build-validate-123.scope'
assert test "$(jq -r '.project' <<< "$out")" = 'validate'
assert test "$(jq -r '.pid' <<< "$out")" = '42'
assert test "$(jq -r '.peak_bytes' <<< "$out")" = '17179869184'
assert test "$(jq -r '.datetime' <<< "$out")" = '2026-10-09T23:00:00Z'
uuid_message=${message//build-validate-123.scope/build-validate_gui-295d25a8-cd52-4749-abb1-ef152074d4b8.scope}
capture build_oom_record "$uuid_message" now 42 99
assert test "$rc" -eq 0
assert test "$(jq -r '.project' <<< "$out")" = 'validate_gui'
aggregate_message=${message/oom_memcg=\/user.slice\/user-1000.slice\/user@1000.service\/agentbuilds.slice\/build-validate-123.scope,/oom_memcg=\/user.slice\/user-1000.slice\/user@1000.service\/agentbuilds.slice,}
capture build_oom_record "$aggregate_message" now 42 99
assert test "$rc" -eq 0
assert test "$(jq -r '.limit_cgroup' <<< "$out")" = '/user.slice/user-1000.slice/user@1000.service/agentbuilds.slice'
assert test "$(jq -r '.cgroup' <<< "$out")" = '/user.slice/user-1000.slice/user@1000.service/agentbuilds.slice/build-validate-123.scope'
global_message='oom-kill:constraint=CONSTRAINT_NONE,nodemask=(null),cpuset=/,mems_allowed=0,global_oom,task_memcg=/system.slice/example.service,task=worker,pid=99,uid=1000'
capture build_oom_record "$global_message" now '' max
assert test "$rc" -eq 0
assert test "$(jq -r '.classification' <<< "$out")" = 'host-oom'
assert test "$(jq -r '.limit_bytes' <<< "$out")" = 'null'
assert test "$(jq -r '.project' <<< "$out")" = 'null'
assert test "$(jq -r '.unit' <<< "$out")" = 'example.service'
assert test "$(jq -r '.limit_cgroup' <<< "$out")" = 'null'
capture build_oom_record 'unrelated message' now '' ''
assert test "$rc" -ne 0

# End-to-end watch path: must persist oom.ndjson and format notify-send body with zero jq errors.
oom_fixture=$(mktemp -d) || exit 1
oom_msg_1="$message"
oom_msg_2="$global_message"
journalctl() {
	printf '{"MESSAGE":%s}\n' "$(jq -Rn --arg m "$oom_msg_1" '$m')"
	printf '{"MESSAGE":%s}\n' "$(jq -Rn --arg m "$oom_msg_2" '$m')"
}
notify-send() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$oom_fixture/notified"; }
XDG_STATE_HOME="$oom_fixture/state" capture build_oom_watch_main
unset -f journalctl notify-send
assert test "$rc" -eq 0
assert test -z "$err"
assert test "$(jq -s 'length' "$oom_fixture/state/build-budget/oom.ndjson")" = '2'
assert test "$(sed -n '1p' "$oom_fixture/notified")" = $'--urgency=critical\tMemory incident: attributed\tjob-limit: validate, process test (PID 42). Peak unknown bytes; cap unknown bytes.'
assert test "$(sed -n '2p' "$oom_fixture/notified")" = $'--urgency=critical\tMemory incident: attributed\thost-oom: example.service, process worker (PID 99). Peak unknown bytes; cap unknown bytes.'
rm-safe -r -- "$oom_fixture" >/dev/null

# A FUSE mount refusing metadata must not abort the top-level cleanup inventory.
source "$root/scripts/tmp-cleanup"
fixture=$(mktemp -d) || exit 1
trap 'rm-safe -r -- "$fixture" >/dev/null' EXIT
export MECHATRON_ADMISSION_DIR="$fixture/admission"
mkdir -p "$MECHATRON_ADMISSION_DIR"
: > "$MECHATRON_ADMISSION_DIR/admission.lock"
mkdir -p "$fixture/tmp/mounted" "$fixture/proc/self" "$fixture/work"
printf '1 0 0:1 / %s rw - fuse fuse rw\n' "$fixture/tmp/mounted" > "$fixture/proc/self/mountinfo"
printf 'keep\n' > "$fixture/tmp/mounted/content"
printf 'stale\n' > "$fixture/tmp/.hidden-stale"
find() {
	if [[ "$1" == "$fixture/tmp" ]]; then printf 'fixture: FUSE metadata denied\n' >&2; return 1; fi
	command find "$@"
}
capture tmp_cleanup_run "$fixture/tmp" "$fixture/proc" "$fixture/work" 10000000000 dry-run
assert test "$rc" -eq 0
assert test -f "$fixture/tmp/.hidden-stale"
assert test -f "$fixture/tmp/mounted/content"
assert test "$err" = ''
assert test "${out#*removed=1}" != "$out"
unset -f find

# Receipt-driven retention cleanup is confined to this user's own old scratch,
# and requires a known inactive/expired transient unit. Tests touch fixtures only.
prune_base="$fixture/prune/tmp"
prune_state="$fixture/prune/state"
prune_runtime="$fixture/prune/runtime"
mkdir -p "$prune_base" "$prune_state" "$prune_runtime" "$fixture/prune/outside"
prune_now=$(date -u +%s)
mkdir "$prune_base/build-demo.ABCDEFGH" "$prune_base/build-demo.IJKLMNOP" \
	"$prune_base/build-demo.QRSTUVWX" "$prune_base/build-demo.YZabcdef" \
	"$fixture/prune/outside/build-demo.GHIJKLMN" "$prune_base/build-demo.WXYZabcd" \
	"$prune_base/build-demo.HIJKLMNO"
ln -s "$fixture/prune/outside" "$prune_base/build-demo.OPQRSTUV"
touch -d "@$((prune_now - 3601))" "$prune_base/build-demo.ABCDEFGH" \
	"$prune_base/build-demo.IJKLMNOP" "$prune_base/build-demo.YZabcdef" \
	"$fixture/prune/outside/build-demo.GHIJKLMN" "$prune_base/build-demo.WXYZabcd" \
	"$prune_base/build-demo.HIJKLMNO"
touch -d "@$((prune_now - 3000))" "$prune_base/build-demo.QRSTUVWX"
prune_receipt() {
	local path="$1" unit="$2" project="${3:-demo}" age="${4:-3601}" completed
	completed=$(date -u -d "@$((prune_now - age))" +%Y-%m-%dT%H:%M:%SZ)
	jq -cn --arg p "$path" --arg u "$unit" --arg project "$project" --arg completed "$completed" \
		'{schema:"build-budget/v1",project:$project,unit:$u,scratch:$p,datetime:$completed}' >> "$prune_state/runs.ndjson"
}
: > "$prune_state/runs.ndjson"
prune_receipt "$prune_base/build-demo.ABCDEFGH" 'build-demo-11111111-1111-1111-1111-111111111111.scope'
prune_receipt "$prune_base/build-demo.IJKLMNOP" 'build-demo-22222222-2222-2222-2222-222222222222.scope'
prune_receipt "$prune_base/build-demo.QRSTUVWX" 'build-demo-33333333-3333-3333-3333-333333333333.scope' demo 3000
prune_receipt "$prune_base/build-demo.YZabcdef" 'build-demo-44444444-4444-4444-4444-444444444444.scope'
prune_receipt "$fixture/prune/outside/build-demo.GHIJKLMN" 'build-demo-55555555-5555-5555-5555-555555555555.scope'
prune_receipt "$prune_base/build-demo.OPQRSTUV" 'build-demo-66666666-6666-6666-6666-666666666666.scope'
prune_receipt "$prune_base/build-demo.WXYZabcd" 'build-other-77777777-7777-7777-7777-777777777777.scope' other
prune_receipt "$prune_base/build-demo.HIJKLMNO" 'build-demo-88888888-8888-8888-8888-888888888888.scope'
printf '{not-json}\n' >> "$prune_state/runs.ndjson"
build_budget_scratch_owned() {
	[[ "$1" != "$prune_base/build-demo.HIJKLMNO" ]] && [[ -d "$1" && ! -L "$1" && -O "$1" ]]
}
systemctl() {
	case "${*: -1}" in
		*22222222*) return 0 ;; # unit active
		*44444444*) return 1 ;; # ambiguous status, retain
		*33333333*|*55555555*|*66666666*|*77777777*|*88888888*|*11111111*) return 3 ;;
		*) return 1 ;;
	esac
}
BUILD_BUDGET_NOW_EPOCH="$prune_now" build_budget_prune_scratch "$prune_runtime" "$prune_state" "$prune_base" /run/current-system/sw/bin/rm
assert test ! -e "$prune_base/build-demo.ABCDEFGH"
assert test -d "$prune_base/build-demo.IJKLMNOP"
assert test -d "$prune_base/build-demo.QRSTUVWX"
assert test -d "$prune_base/build-demo.YZabcdef"
assert test -d "$fixture/prune/outside/build-demo.GHIJKLMN"
assert test -L "$prune_base/build-demo.OPQRSTUV"
assert test -d "$prune_base/build-demo.WXYZabcd"
assert test -d "$prune_base/build-demo.HIJKLMNO"
# Count parser invocations and rows, not elapsed time. Old successes without
# scratch should leave the working set, even with a malformed neighbor.
jq -nc --arg p "$prune_base/build-demo.GONE0000" '
    range(23000) | {schema:"build-budget/v1",project:"demo",result:"success",
    scratch:$p,unit:"build-demo-11111111-1111-1111-1111-111111111111.scope",
    datetime:"2025-10-01T00:00:00Z"}' >> "$prune_state/runs.ndjson"
jq() {
	printf 'parser\n' >> "$fixture/parsers"
	tee "$fixture/input" | command jq "$@"
}
prune_again() {
	: > "$fixture/parsers"
	BUILD_BUDGET_NOW_EPOCH="$prune_now" build_budget_prune_scratch "$prune_runtime" "$prune_state" "$prune_base" /run/current-system/sw/bin/rm
	assert test "$(wc -l < "$fixture/parsers")" -eq 1
}
prune_again
assert test "$(wc -l < "$fixture/input")" -ge 23000
mkdir "$prune_base/build-demo.TEST0001"
touch -d "@$((prune_now - 3601))" "$prune_base/build-demo.TEST0001"
printf '{"schema":"build-budget/v1","result":"success","exit_code":7,"scratch":"%s/build-demo.TEST0001","unit":"build-demo-11111111-1111-1111-1111-111111111111.scope","project":"demo","datetime":"2025-10-01T00:00:00Z"}\n' "$prune_base" >> "$prune_state/runs.ndjson"
prune_again
assert test "$(wc -l < "$fixture/input")" -lt 12
assert test ! -e "$prune_base/build-demo.TEST0001"
assert test -d "$prune_base/build-demo.IJKLMNOP"
assert test -d "$prune_base/build-demo.YZabcdef"
assert test -L "$prune_base/build-demo.OPQRSTUV"
assert test "$(wc -l < "$prune_state/runs.ndjson")" -eq 23010
unset -f jq
# A partial append, a failed reader and a competing scanner cannot lose an
# outstanding candidate. A fresh inode must be read even at the same length.
mkdir "$prune_base/build-demo.TEST0002"
touch -d "@$((prune_now - 3601))" "$prune_base/build-demo.TEST0002"
prune_receipt "$prune_base/build-demo.TEST0002" 'build-demo-11111111-1111-1111-1111-111111111111.scope'
prune_fixture() {
	BUILD_BUDGET_NOW_EPOCH="$prune_now" build_budget_prune_scratch "$prune_runtime" "$prune_state" "$prune_base" /run/current-system/sw/bin/rm
}
printf '{' >> "$prune_state/runs.ndjson"
capture prune_fixture
assert test -d "$prune_base/build-demo.TEST0002"
assert test "${err#*deferring cleanup}" != "$err"
printf '}\n' >> "$prune_state/runs.ndjson"
dd() { command dd "$@"; return 1; }
capture prune_fixture
unset -f dd
assert test -d "$prune_base/build-demo.TEST0002"
assert test "${err#*deferring cleanup}" != "$err"
exec {prune_gate}> "$prune_runtime/.scratch-prune.lock"
flock "$prune_gate"
prune_fixture
exec {prune_gate}>&-
assert test -d "$prune_base/build-demo.TEST0002"
prune_fixture
assert test ! -e "$prune_base/build-demo.TEST0002"
mkdir "$prune_base/build-demo.TEST0003"
touch -d "@$((prune_now - 3601))" "$prune_base/build-demo.TEST0003"
sed 's/TEST0002/TEST0003/g' "$prune_state/runs.ndjson" > "$prune_state/replacement"
mv "$prune_state/replacement" "$prune_state/runs.ndjson"
prune_fixture
assert test ! -e "$prune_base/build-demo.TEST0003"
unset -f build_budget_scratch_owned
unset -f systemctl

# Real CLI composition with a recording systemd adapter: status, receipts and
# task-owned scratch retention/cleanup, without launching another build.
systemctl() {
	case "$*" in
		*'show agentbuilds.slice -p MemoryMax'*) printf '%s\n' "$adapter_envelope" ;;
		*'is-active'*) return "${adapter_active_status:-3}" ;;
		*) printf 'success\n1234\n' ;;
	esac
}
systemd-run() {
	local argument
	printf '%s\0' "$@" > "$fixture/requested-arguments"
	if [[ "${adapter_check_slot_fd:-0}" -eq 1 ]]; then
		if [[ -e "/proc/$BASHPID/fd/$slot_fd" ]]; then return 76; fi
		# An actual child must inherit no reservation, including a descriptor
		# Bash might save temporarily while applying a command redirection.
		bash -c 'for fd in /proc/$$/fd/*; do case "$(readlink "$fd")" in */slot-1.lock|*/slot-2.lock) exit 76 ;; esac; done' || return 76
		if command flock -n "$XDG_RUNTIME_DIR/build-budget/slot-1.lock" true; then return 77; fi
		printf 'child-slot-fds=none parent-reservation=held\n' > "$fixture/slot-custody"
	fi
	for argument in "$@"; do
		if [[ "$argument" == TMPDIR=* ]]; then printf '%s\n' "${argument#TMPDIR=}" > "$fixture/scratch-path"; fi
	done
	return "$adapter_status"
}
export XDG_RUNTIME_DIR="$fixture/runtime"
export XDG_STATE_HOME="$fixture/state"
export TMPDIR="$fixture/tmp"
adapter_envelope=infinity
adapter_status=0
capture build_budget_main --project validate -- true
assert test "$rc" -eq 1
assert test ! -e "$fixture/requested-arguments"
assert test ! -e "$fixture/state/build-budget/runs.ndjson"
adapter_envelope=34359738368
build_budget_runtime_limit() { printf '1800\n'; }
build_budget_priority_names() { printf '[]\n'; }
build_budget_wait() { :; }
adapter_status=7
capture build_budget_main --project validate -- bash -c 'exit 7'
assert test "$rc" -eq 7
scratch=$(< "$fixture/scratch-path")
assert test -d "$scratch"
assert test "$(jq -s '.[0].exit_code' "$fixture/state/build-budget/runs.ndjson")" = 7
assert test "$(jq -s '.[0].peak_bytes' "$fixture/state/build-budget/runs.ndjson")" = 1234
assert test "$(jq -r -s '.[0].verdict' "$fixture/state/build-budget/runs.ndjson")" = failed
assert test "${err#*build-budget: exit=7 (failed); scratch retained at }" != "$err"
adapter_status=0
dd() {
	if command flock -n "$XDG_RUNTIME_DIR/build-budget/slot-1.lock" true &&
		command flock -n "$XDG_RUNTIME_DIR/build-budget/slot-2.lock" true; then
		printf 'free\n' >> "$fixture/scan-before-slot"
	fi
	command dd "$@"
}
capture build_budget_main --project validate -- true
unset -f dd
assert test "$(cat "$fixture/scan-before-slot")" = free
assert test "$rc" -eq 0
scratch=$(< "$fixture/scratch-path")
assert test ! -e "$scratch"
assert test "$(jq -s 'length' "$fixture/state/build-budget/runs.ndjson")" = 2
assert test "$(jq -r -s '.[1].verdict' "$fixture/state/build-budget/runs.ndjson")" = passed

# Admission is a state-transition classifier, not a timed race. The recording
# lock adapter releases slot1 on the bounded slot2 wait's timeout. Retrying1
# must admit the job; permanent lock errors and cancellation must not spin.
flock() {
	local path slot
	path=$(readlink "/proc/$BASHPID/fd/${!#}")
	case "$path" in
		*/slot-1.lock|*/slot-2.lock) ;;
		*) command flock "$@"; return $? ;;
	esac
	slot=${path##*/}
	slot_calls=$((slot_calls + 1))
	printf '%s %s\n' "$*" "$slot" >> "$fixture/slot-effects"
	if [[ $slot_calls -gt 9 ]]; then return 76; fi
	case "$slot_case:$slot_calls" in
		free-one:1) return 0 ;;
		free-two:1|release-two:1) return 75 ;;
		free-two:2|release-two:2) return 0 ;;
		release-one:1|release-one:2) return 75 ;;
		release-one:3) [[ "$slot" == slot-1.lock ]] && return 0; return 75 ;;
		three-intervals:1|three-intervals:2|three-intervals:3|three-intervals:4|three-intervals:5|three-intervals:6) return 75 ;;
		three-intervals:7) return 0 ;;
		wait-error:1|wait-cancel:1|wait-interrupt:1) return 75 ;;
		wait-error:2|nonblock-error:1) return 74 ;;
		wait-cancel:2) kill -TERM "$BASHPID"; return 76 ;;
		wait-interrupt:2) kill -INT "$BASHPID"; return 76 ;;
		*) return 76 ;;
	esac
}
for slot_case in free-one free-two release-one release-two three-intervals wait-error wait-cancel wait-interrupt nonblock-error; do
	slot_calls=0
	# A unique adapter side-effect path proves whether a job was admitted.
	fixture_previous="$fixture"
	fixture="$fixture_previous/$slot_case"
	mkdir -p "$fixture"
	: > "$fixture/slot-effects"
	capture build_budget_main --project validate -- true
	case "$slot_case" in
		wait-error|nonblock-error) expected_status=74 ;;
		wait-cancel) expected_status=143 ;;
		wait-interrupt) expected_status=130 ;;
		*) expected_status=0 ;;
	esac
	assert test "$rc" -eq "$expected_status"
	if [[ "$expected_status" -eq 0 ]]; then
		assert test -f "$fixture/requested-arguments"
		case "$slot_case" in free-two|release-two) expected_slot='slot-2.lock' ;; *) expected_slot='slot-1.lock' ;; esac
		assert test "$(tail -n 1 "$fixture/slot-effects" | awk '{print $NF}')" = "$expected_slot"
	else
		assert test ! -e "$fixture/requested-arguments"
	fi
	if [[ "$slot_case" == release-one ]]; then
		assert test "$(wc -l < "$fixture/slot-effects")" -eq 3
		assert test "$(sed -n '2p' "$fixture/slot-effects" | cut -d' ' -f1-3)" = '-n -E 75'
	fi
	fixture="$fixture_previous"
done
unset -f flock

# Real private-FD integration: close the reservation only in the command's
# environment. The wrapper must retain it through the call, while a launched
# descendant must not keep it alive after the wrapper completes.
adapter_check_slot_fd=1
capture build_budget_main --project validate -- true
assert test "$rc" -eq 0
adapter_check_slot_fd=0
assert test "$(cat "$fixture/slot-custody")" = 'child-slot-fds=none parent-reservation=held'
assert flock -n "$XDG_RUNTIME_DIR/build-budget/slot-1.lock" true
assert flock -n "$XDG_RUNTIME_DIR/build-budget/slot-2.lock" true

# Raw-source callers can inherit a guarded rm on PATH. Test the real removal
# effect, separately from the recording adapter used for the boundary set.
mkdir "$fixture/guard-bin"
printf '#!%s\n' "$(command -v bash)" > "$fixture/guard-bin/rm"
printf '%s\n' 'printf called >> "$GUARD_CALLS"' 'exit 64' >> "$fixture/guard-bin/rm"
chmod +x "$fixture/guard-bin/rm"
export GUARD_CALLS="$fixture/guard-calls"
export PATH="$fixture/guard-bin:$PATH"
capture build_budget_main --project validate -- true
assert test "$rc" -eq 0
scratch=$(< "$fixture/scratch-path")
assert test ! -e "$scratch"
assert test ! -e "$GUARD_CALLS"

# Classify the whole scratch-boundary set through recorded deletion requests.
printf '#!%s\n' "$(command -v bash)" > "$fixture/delete-adapter"
printf '%s\n' 'printf "%s\0" "$@" >> "$DELETE_RECORD"' 'exit "${DELETE_STATUS:-0}"' >> "$fixture/delete-adapter"
chmod +x "$fixture/delete-adapter"
export BUILD_BUDGET_RM="$fixture/delete-adapter" DELETE_RECORD="$fixture/deletions"
export TMPDIR="$fixture/tmp with spaces"
mkdir -p "$TMPDIR" "$fixture/outside"
mktemp() { printf '%s\n' "$controlled_scratch"; }
for boundary in valid wrong-project wrong-base symlink file missing failed active adapter-error; do
	controlled_scratch="$TMPDIR/build-validate.$boundary"
	adapter_status=0; adapter_active_status=3; DELETE_STATUS=0
	case "$boundary" in
		wrong-project) controlled_scratch="$TMPDIR/build-other.example"; mkdir "$controlled_scratch" ;;
		wrong-base) controlled_scratch="$fixture/outside/build-validate.example"; mkdir "$controlled_scratch" ;;
		symlink) ln -s "$fixture/outside" "$controlled_scratch" ;;
		file) touch "$controlled_scratch" ;;
		missing) : ;;
		failed) mkdir "$controlled_scratch"; adapter_status=7 ;;
		active) mkdir "$controlled_scratch"; adapter_active_status=0 ;;
		adapter-error) mkdir "$controlled_scratch"; DELETE_STATUS=71 ;;
		*) mkdir "$controlled_scratch" ;;
	esac
	export DELETE_STATUS
	: > "$DELETE_RECORD"
	capture build_budget_main --project validate -- true
	assert test "$rc" -eq "$adapter_status"
	if [[ "$boundary" == valid || "$boundary" == adapter-error ]]; then
		mapfile -d '' -t requested_delete < "$DELETE_RECORD"
		assert test "${#requested_delete[@]}" -eq 5
		assert test "${requested_delete[0]-}" = '-r'
		assert test "${requested_delete[1]-}" = '--one-file-system'
		assert test "${requested_delete[2]-}" = '--preserve-root=all'
		assert test "${requested_delete[3]-}" = '--'
		assert test "${requested_delete[4]-}" = "$controlled_scratch"
	else
		assert test ! -s "$DELETE_RECORD"
	fi
	if [[ "$boundary" == adapter-error ]]; then
		assert test -d "$controlled_scratch"
		assert test "${err#*scratch cleanup failed}" != "$err"
	fi
done
unset -f mktemp
adapter_status=0; adapter_active_status=3
: > "$fixture/requested-arguments"
BUILD_BUDGET_RM=rm capture build_budget_main --project validate -- true
assert test "$rc" -eq 1
assert test ! -s "$fixture/requested-arguments"
unset -f systemctl systemd-run
printf 'build resources: %d checks, %d failure(s)\n' "$checks" "$failures"
exit "$failures"
