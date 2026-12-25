# Batched single-evaluation target resolution and build for multi-target manifests.
# Evaluates each distinct top-level flake output attribute (e.g., checks, packages)
# once via `nix eval --json`, builds all deduplicated `.drv^outputs` in one
# `nix build --no-link --keep-going` invocation, and attributes per-target pass/fail
# authoritatively via `nix path-info --json --json-format 2`.

target_batch_eligible() {
	local list_file="$1" min_targets="${2:-4}" count=0 target
	[[ "$min_targets" =~ ^[0-9]+$ ]] || return 1
	[ "$min_targets" -ge 2 ] || return 1
	[ -s "$list_file" ] || return 1
	while IFS= read -r target; do
		[ -n "$target" ] || continue
		case "$target" in
			.*|*.|*[!A-Za-z0-9_.-]*) return 1 ;;
			*.*) count=$((count + 1)) ;;
			*) return 1 ;;
		esac
	done < "$list_file"
	[ "$count" -ge "$min_targets" ]
}

target_batch_top_groups() {
	local list_file="$1"
	local -a batch_seen_groups=()
	local target top existing found
	while IFS= read -r target; do
		[ -n "$target" ] || continue
		top="${target%%.*}"
		found=false
		for existing in "${batch_seen_groups[@]}"; do
			if [ "$existing" = "$top" ]; then
				found=true
				break
			fi
		done
		if [ "$found" = false ]; then
			batch_seen_groups+=("$top")
			printf '%s\n' "$top"
		fi
	done < "$list_file"
}

target_batch_apply_expr() {
	local top_attr="$1" list_file="$2" entries
	entries="$(jq -R -r --arg top "$top_attr" '
		select(startswith($top + "."))
		| . as $t
		| (split(".")[1:] | map(@json) | join(" ")) as $parts
		| "  \($t | @json) = resolve [ \($parts) ];"
	' "$list_file")" || return 1
	cat <<EOF
root:
let
  resolve = parts:
    let
      step = acc: k:
        if builtins.isAttrs acc && builtins.hasAttr k acc then acc.\${k}
        else null;
      d = builtins.foldl' step root parts;
    in
    if d == null || !(builtins.isAttrs d) || !(d ? drvPath) then
      { ok = false; }
    else
      let
        rawOuts = d.meta.outputsToInstall or [ (d.outputName or "out") ];
        validOuts = builtins.filter (o: builtins.isString o && builtins.hasAttr o d && builtins.isAttrs d.\${o} && d.\${o} ? outPath) rawOuts;
      in
      if validOuts == [] then
        { ok = false; }
      else
        {
          ok = true;
          ca = (d.__contentAddressed or false) == true;
          drvPath = builtins.unsafeDiscardStringContext d.drvPath;
          outputs = map (o: {
            name = o;
            path = builtins.unsafeDiscardStringContext d.\${o}.outPath;
          }) validOuts;
        };
in
{
${entries}
}
EOF
}

target_batch_validate_resolved() {
	local resolved_file="$1"
	jq -e '
		type == "object"
		and (length > 0)
		and all(to_entries[];
			(.value | type == "object")
			and .value.ok == true
			and .value.ca == false
			and (.value.drvPath | type == "string" and startswith("/nix/store/") and endswith(".drv"))
			and (.value.outputs | type == "array" and length > 0)
			and all(.value.outputs[];
				(.name | type == "string" and length > 0)
				and (.path | type == "string" and startswith("/nix/store/"))
			)
		)
	' "$resolved_file" >/dev/null 2>&1
}

target_batch_drv_specs() {
	local resolved_file="$1"
	jq -r '
		to_entries
		| map({ drv: .value.drvPath, outs: (.value.outputs | map(.name)) })
		| group_by(.drv)
		| sort_by(.[0].drv)
		| map("\(.[0].drv)^\((map(.outs[]) | unique | join(",")))")
		| .[]
	' "$resolved_file"
}

target_batch_record_stopped() {
	local detail="$1" ordinal=0 target target_status
	while IFS= read -r target; do
		[ -n "$target" ] || continue
		ordinal=$((ordinal + 1))
		if [ "$ordinal" -eq 1 ]; then
			target_status=stopped
		else
			target_status=skipped
		fi
		jq -cn \
			--argjson ordinal "$ordinal" \
			--arg target "$target" \
			--arg status "$target_status" \
			'{ordinal:$ordinal,target:$target,status:$status,output_paths:[]}' \
			>> "$target_results_file" || return 1
	done < "$target_list"
	status="stopped"
	failure_stage="build-stopped"
	failure_detail="$detail"
	return 0
}

target_batch_run() {
	local chunk_limit="${MECHATRON_TARGET_BATCH_CHUNK_SIZE:-1000}"
	local resolved_json="$state_dir/work/$repo_name-$run_id-resolved.json"
	local realized_json="$state_dir/work/$repo_name-$run_id-realized.json"
	local group_json="$state_dir/work/$repo_name-$run_id-group-eval.json"
	local merged_tmp="$state_dir/work/$repo_name-$run_id-merge.json"
	local pi_chunk_json="$state_dir/work/$repo_name-$run_id-pathinfo.json"
	local top apply_expr eval_rc batch_rc=0 chunk_rc stopped=false
	local target_count=0 group_count=0
	local -a groups=() drv_specs=() all_outputs=() chunk=()

	mapfile -t groups < <(target_batch_top_groups "$target_list")
	target_count="$(wc -l < "$target_list" | tr -d ' ')"
	printf '{}\n' > "$resolved_json"

	for top in "${groups[@]}"; do
		group_count=$((group_count + 1))
		publish_current building "$repo" "$sha" "eval:$top" "$started_at" "$pending" || exit 1
		if ! apply_expr="$(target_batch_apply_expr "$top" "$target_list")"; then
			printf 'batch evaluation setup failed for %s; falling back to per-target builds\n' "$top" >> "$log_file"
			return 2
		fi
		{
			printf '\n=== nix eval (batched %s group %d/%d) %s#%s ===\n' "$top" "$group_count" "${#groups[@]}" "$flake" "$top"
			date -u +%Y-%m-%dT%H:%M:%SZ
		} >> "$log_file"
		eval_rc=0
		MECHATRON_CURRENT_REPO_NAME="$repo_name" job_budget_command "$job_deadline" "$runtime_limit" \
			nix eval "${nix_options[@]}" "${provenance_options[@]}" --json "$build_flake#$top" --apply "$apply_expr" \
			> "$group_json" 2>> "$log_file" {repository_lease}>&- {worker_lease}>&- || eval_rc=$?
		if [ "$eval_rc" -ne 0 ]; then
			if build_exit_was_stopped "$eval_rc"; then
				target_batch_record_stopped "evaluation stopped: $top" || exit 1
				return 0
			fi
			printf 'batch evaluation failed for %s (exit %d); falling back to per-target builds\n' "$top" "$eval_rc" >> "$log_file"
			return 2
		fi
		if ! jq -s '.[0] * .[1]' "$resolved_json" "$group_json" > "$merged_tmp" 2>> "$log_file"; then
			printf 'batch evaluation returned invalid JSON for %s; falling back to per-target builds\n' "$top" >> "$log_file"
			return 2
		fi
		mv -f "$merged_tmp" "$resolved_json"
	done

	if ! target_batch_validate_resolved "$resolved_json"; then
		printf 'batch evaluation found missing, non-derivation, or CA targets; falling back to per-target builds\n' >> "$log_file"
		return 2
	fi

	# Ensure every manifest target is present in the resolved map.
	local target
	while IFS= read -r target; do
		[ -n "$target" ] || continue
		if ! jq -e --arg t "$target" 'has($t)' "$resolved_json" >/dev/null 2>&1; then
			printf 'batch evaluation omitted target %s; falling back to per-target builds\n' "$target" >> "$log_file"
			return 2
		fi
	done < "$target_list"

	mapfile -t drv_specs < <(target_batch_drv_specs "$resolved_json")
	if [ "${#drv_specs[@]}" -eq 0 ]; then
		return 2
	fi

	publish_current building "$repo" "$sha" "batch:${#drv_specs[@]} derivations (${target_count} targets)" "$started_at" "$pending" || exit 1
	{
		printf '\n=== nix build (batched: %s targets, %d derivations) ===\n' "$target_count" "${#drv_specs[@]}"
		date -u +%Y-%m-%dT%H:%M:%SZ
	} >> "$log_file"

	local offset=0
	while [ "$offset" -lt "${#drv_specs[@]}" ]; do
		chunk=("${drv_specs[@]:$offset:$chunk_limit}")
		chunk_rc=0
		MECHATRON_CURRENT_REPO_NAME="$repo_name" job_budget_command "$job_deadline" "$runtime_limit" \
			nix build "${nix_options[@]}" --no-link --keep-going "${chunk[@]}" \
			> /dev/null 2>> "$log_file" {repository_lease}>&- {worker_lease}>&- || chunk_rc=$?
		if [ "$chunk_rc" -ne 0 ]; then
			if build_exit_was_stopped "$chunk_rc"; then
				stopped=true
				break
			fi
			[ "$batch_rc" -eq 0 ] && batch_rc="$chunk_rc"
		fi
		offset=$((offset + chunk_limit))
	done

	if [ "$stopped" = true ]; then
		target_batch_record_stopped "batched build stopped" || exit 1
		return 0
	fi

	mapfile -t all_outputs < <(jq -r '[.[].outputs[].path] | unique | .[]' "$resolved_json")
	printf '{}\n' > "$realized_json"
	offset=0
	while [ "$offset" -lt "${#all_outputs[@]}" ]; do
		chunk=("${all_outputs[@]:$offset:$chunk_limit}")
		if ! nix path-info --json --json-format 2 "${chunk[@]}" > "$pi_chunk_json" 2>> "$log_file" {repository_lease}>&- {worker_lease}>&- \
			|| ! jq -s '.[0] * (.[1].info // {})' "$realized_json" "$pi_chunk_json" > "$merged_tmp" 2>> "$log_file"; then
			local fail_ord=0
			while IFS= read -r target; do
				[ -n "$target" ] || continue
				fail_ord=$((fail_ord + 1))
				jq -cn --argjson ordinal "$fail_ord" --arg target "$target" \
					'{ordinal:$ordinal,target:$target,status:"failure",output_paths:[]}' \
					>> "$target_results_file" || exit 1
			done < "$target_list"
			status="failure"
			failure_stage="nix-build"
			failure_detail="could not verify batched build outputs"
			return 0
		fi
		mv -f "$merged_tmp" "$realized_json"
		offset=$((offset + chunk_limit))
	done

	local ordinal=0 failed_count=0 first_failed="" target_paths output_paths_json all_ok
	while IFS= read -r target; do
		[ -n "$target" ] || continue
		ordinal=$((ordinal + 1))
		all_ok="$(jq -r --arg t "$target" --slurpfile realized "$realized_json" '
			.[$t].outputs
			| all(.[]; ($realized[0][.path | sub("^/nix/store/"; "")] // null) != null)
		' "$resolved_json")" || exit 1
		if [ "$all_ok" = true ]; then
			output_paths_json="$(jq -c --arg t "$target" '[.[$t].outputs[].path]' "$resolved_json")" || exit 1
			jq -cn \
				--argjson ordinal "$ordinal" \
				--arg target "$target" \
				--argjson output_paths "$output_paths_json" \
				'{ordinal:$ordinal,target:$target,status:"success",output_paths:$output_paths}' \
				>> "$target_results_file" || exit 1
			target_paths="$state_dir/work/$repo_name-$run_id-$target.paths"
			jq -r '.[]' <<< "$output_paths_json" > "$target_paths"
			cat "$target_paths" >> "$paths_file"
			keep_target_root "$target_paths" "$repo_name" "$ref" "$target" \
				|| printf "warning: could not keep a GC root for %s\n" "$target" >> "$log_file"
		else
			failed_count=$((failed_count + 1))
			[ -z "$first_failed" ] && first_failed="$target"
			jq -cn \
				--argjson ordinal "$ordinal" \
				--arg target "$target" \
				'{ordinal:$ordinal,target:$target,status:"failure",output_paths:[]}' \
				>> "$target_results_file" || exit 1
		fi
	done < "$target_list"

	if [ "$failed_count" -gt 0 ]; then
		status="failure"
		failure_stage="nix-build"
		if [ "$failed_count" -eq 1 ]; then
			failure_detail="target failed: $first_failed"
		else
			failure_detail="target failed: $first_failed ($failed_count targets failed)"
		fi
	elif [ "$batch_rc" -ne 0 ]; then
		status="failure"
		failure_stage="nix-build"
		failure_detail="batched nix build failed (exit $batch_rc)"
	else
		status="success"
		failure_stage=""
		failure_detail=""
	fi
	return 0
}
