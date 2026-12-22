# Registry adapter. The packaged CLI selects the host registry; tests use a
# disposable path passed directly to these functions.
runtime_approval_json() {
	jq -ces '
		if length == 1 and (.[0] | type) == "object"
			and .[0].schema == "mechatron-runtime-approvals/v1"
			and (.[0].approvals | type) == "object"
		then .[0] else error("invalid runtime approval registry") end' "$1"
}

runtime_approval_set() (
	local registry="$1" key="$2" seconds="$3" reason="$4"
	local directory="${registry%/*}" lock snapshot updated backup
	umask 077
	if [[ ! $key =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
		printf 'runtime approval key must have the form owner/repository or local/project\n' >&2
		return 1
	fi
	if [[ ! $seconds =~ ^[1-9][0-9]{0,4}$ ]] || ((seconds > 86400)); then
		printf 'runtime limit must be an integer from 1 to 86400 seconds\n' >&2
		return 1
	fi
	if [[ ! $reason =~ [^[:space:]] ]]; then
		printf 'a nonempty approval reason is required\n' >&2
		return 1
	fi
	# Lock the stable directory inode, not the registry inode replaced by mv.
	exec {lock}<"$directory" || return 1
	flock -x -w 10 "$lock" || { printf 'runtime registry is busy\n' >&2; return 1; }
	if [[ ! -f $registry || -L $registry ]]; then
		printf 'runtime approval registry must be an existing regular file\n' >&2
		return 1
	fi
	snapshot=$(runtime_approval_json "$registry") || return 1
	updated=$(jq -ce --arg key "$key" --argjson seconds "$seconds" --arg reason "$reason" '
		.approvals[$key] as $entry
		| if ($entry | type) != "object" or $entry.approved_by != "mechatron-prime"
		  then error("no existing Mechatron Prime approval for the requested key")
		  else .approvals[$key] |= (.seconds = $seconds | .reason = $reason) end' <<< "$snapshot") || return 1
	if [[ $snapshot == "$updated" ]]; then
		jq -nc --arg key "$key" --argjson seconds "$seconds" '{key:$key,seconds:$seconds,changed:false,backup:null}'
		return
	fi

	backup=$(mktemp -d "$directory/.runtime-approvals.backup.XXXXXXXX") || return 1
	cp -a -- "$registry" "$backup/before" || return 1
	if [[ $(runtime_approval_json "$backup/before") != "$snapshot" ]]; then
		printf 'runtime registry changed during edit; no replacement made\n' >&2
		return 1
	fi
	cp -a -- "$backup/before" "$backup/after" || return 1
	jq . <<< "$updated" > "$backup/after" || return 1
	if ! cmp -s -- "$registry" "$backup/before"; then
		printf 'runtime registry changed during edit; no replacement made\n' >&2
		return 1
	fi
	mv -T -- "$backup/after" "$registry" || return 1
	jq -nc --arg key "$key" --argjson seconds "$seconds" --arg backup "$backup/before" \
		'{key:$key,seconds:$seconds,changed:true,backup:$backup}'
)
