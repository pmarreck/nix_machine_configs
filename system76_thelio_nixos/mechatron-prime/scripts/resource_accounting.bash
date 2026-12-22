#!/usr/bin/env bash
# Optional per-attempt observations; never gate builds on these measurements.

resource_accounting_cpu_usec() {
	local path="$1" field value rest
	[[ -n $path && -r $path/cpu.stat ]] || return 1
	while read -r field value rest; do
		if [[ $field == usage_usec && $value =~ ^[0-9]{1,18}$ && -z $rest ]]; then
			printf '%s\n' "$value"
			return
		fi
	done < "$path/cpu.stat"
	return 1
}

resource_accounting_record() {
	local lane="$1" attempt="$2" repo="$3" sha="$4" start_utc="$5" queued="$6"
	local start="$7" end="$8" cpu_start="$9" cpu_end="${10}" pmu="${11}"
	local elapsed=null cpu=null raw='' enabled='' running='' pmu_state=missing errno=null
	local result_re='^result ([0-9]{1,20}) ([0-9]{1,18}) ([0-9]{1,18})$'
	local missing_re='^unavailable ([0-9]{1,5})$'
	if [[ $start =~ ^[0-9]{1,12}$ && $end =~ ^[0-9]{1,12}$ ]] && (( 10#$end >= 10#$start )); then
		elapsed=$((10#$end - 10#$start))
	fi
	if [[ $cpu_start =~ ^[0-9]{1,18}$ && $cpu_end =~ ^[0-9]{1,18}$ ]] && (( 10#$cpu_end >= 10#$cpu_start )); then
		cpu=$((10#$cpu_end - 10#$cpu_start))
	fi
	if [[ $pmu =~ $result_re ]]; then
		raw=${BASH_REMATCH[1]} enabled=${BASH_REMATCH[2]} running=${BASH_REMATCH[3]}
		if (( 10#$running > 10#$enabled )); then pmu_state=invalid; raw=''
		elif (( 10#$running == 0 )); then pmu_state=not-scheduled; raw=''
		elif (( 10#$running < 10#$enabled )); then pmu_state=multiplexed
		else pmu_state=measured; fi
	elif [[ $pmu =~ $missing_re ]]; then
		pmu_state=unavailable errno=$((10#${BASH_REMATCH[1]}))
	fi
	jq -cn --arg lane "$lane" --arg attempt "$attempt" --arg repo "$repo" --arg sha "$sha" \
		--arg start "$start_utc" --arg queued "$queued" --arg os "${12}" --arg arch "${13}" \
		--arg family "${14}" --arg model "${15}" --argjson elapsed "$elapsed" --argjson cpu "$cpu" \
		--arg raw "$raw" --arg enabled "$enabled" --arg running "$running" \
		--arg state "$pmu_state" --argjson errno "$errno" '
		def nullable: if . == "" then null else . end;
		{schema:"mechatron-resource/v1", lane:$lane, attempt:$attempt, repository:$repo, commit:$sha,
		 started_at:$start, elapsed_seconds:$elapsed,
		 queue_seconds:(try (($start|fromdateiso8601)-($queued|fromdateiso8601)) catch null | if .!=null and .>=0 then . else null end),
		 executor:{os:$os,arch:$arch,cpu_family:($family|nullable),cpu_model:($model|nullable)},
		 coverage:(if $cpu!=null and $raw!="" then "partial" else "incomplete" end),
		 cpu:{scope:"lane-cgroup-v2",usage_usec:$cpu},
		 pmu:{scope:"worker-task-and-new-descendants",event:"PERF_COUNT_HW_INSTRUCTIONS",filter:"userspace",status:$state,
		      instructions_raw:($raw|nullable),time_enabled_ns:($enabled|nullable),time_running_ns:($running|nullable),errno:$errno}}'
}

# The existing lane lease already serializes writers. Keep at most two 256 KiB
# files per enabled lane, outside job logs, public badges and the result ledger.
resource_accounting_append() (
	local dir="$1/resource-accounting" row="$2" live size
	local LC_ALL=C
	umask 077
	mkdir -p -- "$dir" || return 1
	[[ -O $dir && ! -L $dir && $(stat -c %a -- "$dir") == 700 && ${#row} -le 4096 ]] || return 1
	live="$dir/attempts.ndjson"
	[[ ! -L $live && ! -L $live.previous ]] || return 1
	if [[ -e $live ]]; then
		[[ -f $live && -O $live && $(stat -c %a -- "$live") == 600 ]] || return 1
		size=$(stat -c %s -- "$live") || return 1
		if (( size + ${#row} + 1 > 262144 )); then mv -fT -- "$live" "$live.previous" || return 1; fi
	fi
	printf '%s\n' "$row" >> "$live"
)

resource_accounting_identify() {
	local key value family='' model=''
	resource_os='' resource_arch='' resource_family='' resource_model=''
	read -r resource_os resource_arch < <(uname -sm)
	while IFS=: read -r key value; do
		key=${key//[[:blank:]]/}; value=${value//[[:blank:]]/}
		case $key in
		cpufamily|CPUarchitecture)
			if [[ -z $family || $family == "$value" ]]; then family=$value; else family=mixed; fi ;;
		model|CPUpart)
			if [[ -z $model || $model == "$value" ]]; then model=$value; else model=mixed; fi ;;
		esac
	done < /proc/cpuinfo
	resource_family=$family resource_model=$model
}

resource_accounting_pmu_line() {
	read -r -t 0.1 -u "$1" "$2"
}

resource_accounting_start() {
	local path="$1" program="$2" parent=$BASHPID repo_fd="$3" lane_fd="$4" cache_fd="$5"
	resource_cpu_start=$(resource_accounting_cpu_usec "$path") || resource_cpu_start=''
	resource_pmu_status='' resource_pmu_read='' resource_pmu_control=''
	[[ -n $program && -x $program ]] || return 0
	# Nothing in the profiler may retain worker or claim leases after an abort.
	coproc MP_RESOURCE_PMU { exec "$program" "$parent"; } {repo_fd}>&- {lane_fd}>&- {cache_fd}>&-
	resource_pmu_control=${MP_RESOURCE_PMU[1]-}
	if [[ -n ${MP_RESOURCE_PMU[0]-} ]]; then
		# Keep only a duplicate read end. The original control end is CLOEXEC
		# and remains the single writer, so closing it signals EOF to the helper.
		exec {resource_pmu_read}<&"${MP_RESOURCE_PMU[0]}" || resource_pmu_read=''
	fi
	if [[ -n $resource_pmu_read ]]; then
		resource_accounting_pmu_line "$resource_pmu_read" resource_pmu_status || resource_pmu_status=''
	fi
}

resource_accounting_stop() {
	local path="$1"
	resource_cpu_end=$(resource_accounting_cpu_usec "$path") || resource_cpu_end=''
	if [[ -n $resource_pmu_control && ${MP_RESOURCE_PMU[1]-} == "$resource_pmu_control" ]]; then
		exec {resource_pmu_control}>&-
	fi
	if [[ -n $resource_pmu_read ]]; then
		if [[ $resource_pmu_status == ready ]]; then
			resource_accounting_pmu_line "$resource_pmu_read" resource_pmu_status || resource_pmu_status=''
		fi
		exec {resource_pmu_read}<&-
	fi
}
