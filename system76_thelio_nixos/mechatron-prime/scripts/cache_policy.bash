#!/usr/bin/env bash
# A host-managed approval covers one repository revision, never future commits.
cache_revision_approved() {
	local file=$1 repository=$2 commit=$3
	[ -r "$file" ] || return 1
	jq -e -s --arg repository "$repository" --arg commit "$commit" '
		length == 1 and (.[0] |
		.schema == "mechatron-cache-approvals/v1" and
		(.approvals | type == "array") and
		any(.approvals[]; .repository == $repository and .commit == $commit and
			(.commit | type == "string" and test("^[0-9a-f]{40}$")) and
			(.approved_by | type == "string" and length > 0) and
			(.evidence | type == "string" and length > 0)))
	' "$file" >/dev/null 2>&1 || return 1
}
