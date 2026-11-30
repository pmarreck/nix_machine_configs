#!/usr/bin/env bash
# Experimental worker helper. The caller supplies a trusted repository-specific
# records directory and a private disposable scratch root.
set -euo pipefail
[[ $# == 7 ]] || { echo 'usage: provenance REPO SHA EVENT_REF PRIMARY_REF SOURCE RECORDS SCRATCH' >&2; exit 2; }
repo=$1 sha=$2 event_ref=$3 primary_ref=$4 source=$5 records=$6 scratch=$7
[[ $sha =~ ^[0-9a-f]{40}$ && $primary_ref =~ ^refs/heads/[A-Za-z0-9._/-]+$ ]] || exit 1
[[ -d $repo && -d $source && -d $records && -d $scratch && ! -L $records && ! -L $scratch ]] || exit 1
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SHALLOW_FILE GIT_REPLACE_REF_BASE GIT_CONFIG_SYSTEM GIT_CONFIG_PARAMETERS GIT_EXEC_PATH GIT_ASKPASS SSH_ASKPASS GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND || true
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=0 GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 GIT_ATTR_NOSYSTEM=1
[[ $(git -C "$repo" rev-parse --is-shallow-repository) == false ]] || exit 1
[[ $(git -C "$repo" rev-parse --verify "$sha^{commit}") == "$sha" ]] || exit 1
# Git archive does not materialize submodules. Refuse rather than attest one.
if git -C "$repo" ls-tree -r "$sha" | grep '^160000 ' >/dev/null; then exit 1; fi
tmp=$(mktemp -d "$scratch/provenance.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
mkdir "$tmp/export"
git -C "$repo" archive --format=tar "$sha" | tar -xf - -C "$tmp/export"
export_hash=$(nix --extra-experimental-features nix-command hash path "$tmp/export")
source_hash=$(nix --extra-experimental-features nix-command hash path "$source")
[[ $export_hash == "$source_hash" ]] || { echo 'source NAR mismatch' >&2; exit 1; }
count=$(git -C "$repo" rev-list --count "$sha")
[[ $count =~ ^[1-9][0-9]*$ ]] || exit 1
record="$records/$sha.json"
if [[ -e $record || -L $record ]]; then
  [[ -f $record && ! -L $record ]] || exit 1
  jq -e --arg sha "$sha" --arg ref "$primary_ref" --arg hash "$source_hash" --argjson count "$count" '.schema == "build-provenance/v1" and .available == true and .source_commit == $sha and .primary_ref == $ref and .primary_tip == $sha and .primary_base == $sha and .source_nar_hash == $hash and .dirty == false and .primary_count == $count and .revision == ("r" + ($count|tostring) + "-" + $sha[0:6])' "$record" >/dev/null || exit 1
  cat "$record"
  exit 0
fi
[[ $event_ref == "$primary_ref" ]] || { echo 'no captured primary tip' >&2; exit 1; }
jq -cn --arg sha "$sha" --arg ref "$primary_ref" --arg hash "$source_hash" --argjson count "$count" '{schema:"build-provenance/v1",available:true,source_commit:$sha,primary_ref:$ref,primary_tip:$sha,primary_base:$sha,primary_count:$count,source_nar_hash:$hash,dirty:false,revision:("r"+($count|tostring)+"-"+$sha[0:6])}' > "$tmp/record"
# Hard-link creation is atomic and refuses an existing record. A concurrent
# first capture retries through the validation branch rather than overwriting.
candidate=$(mktemp "$records/.provenance.XXXXXXXX")
trap 'rm -rf -- "$tmp"; rm -f -- "$candidate"' EXIT
cp "$tmp/record" "$candidate"
if ! ln --no-target-directory "$candidate" "$record" 2>/dev/null; then
  [[ -e $record && ! -L $record ]] || exit 1
  bash "$0" "$repo" "$sha" "$event_ref" "$primary_ref" "$source" "$records" "$scratch"
  exit $?
fi
cat "$record"
