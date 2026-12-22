# Entrypoint composed into the packaged command with its registry adapter.
runtime_usage() {
	printf '%s\n' 'Usage: mechatron-runtime show KEY' \
		'       sudo mechatron-runtime set KEY SECONDS REASON' \
		'KEY is owner/repository or local/project. Only existing approvals can be changed.'
}

registry=/etc/mechatron-prime/runtime-approvals.json
case "$#:${1-}" in
	0:|1:--help|1:-h) runtime_usage ;;
	1:--about) printf '%s\n' 'mechatron-runtime: manage the host runtime approval registry' ;;
	2:show)
		runtime_approval_json "$registry" | jq -e --arg key "$2" '
			.approvals[$key] // error("no runtime approval for the requested key")'
		;;
	4:set)
		if ((EUID != 0)); then
			printf 'mechatron-runtime: set requires root\n' >&2
			exit 1
		fi
		directory="${registry%/*}"
		if [[ ! -d $directory || -L $directory || ! -f $registry || -L $registry ]] ||
			! read -r directory_owner directory_mode < <(stat -c '%u %a' -- "$directory") ||
			! read -r file_owner file_mode < <(stat -c '%u %a' -- "$registry") ||
			[[ $directory_owner != 0 || $file_owner != 0 ]] || (( (8#$directory_mode | 8#$file_mode) & 022 )); then
			printf 'mechatron-runtime: registry and its directory must be root-owned, not symlinks or writable by others\n' >&2
			exit 1
		fi
		runtime_approval_set "$registry" "$2" "$3" "$4"
		;;
	*) runtime_usage >&2; exit 2 ;;
esac
