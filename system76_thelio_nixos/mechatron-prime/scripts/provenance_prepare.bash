#!/usr/bin/env bash
# Experimental adapter. Call only with a CI-validated repository URL and a
# private per-repository records directory and per-job workspace.
set -euo pipefail
[[ $# == 8 ]] || { echo 'usage: prepare URL SHA EVENT_REF PRIMARY_REF SOURCE RECORDS WORKSPACE COLLECTOR' >&2; exit 2; }
url=$1 sha=$2 event_ref=$3 primary_ref=$4 source=$5 records=$6 workspace=$7 collector=$8
[[ $sha =~ ^[0-9a-f]{40}$ && -d $workspace && ! -L $workspace ]] || exit 1
[[ ! -e "$workspace/git" && ! -e "$workspace/input" ]] || exit 1
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SHALLOW_FILE GIT_REPLACE_REF_BASE GIT_TEMPLATE_DIR GIT_CONFIG_SYSTEM GIT_CONFIG_PARAMETERS GIT_EXEC_PATH GIT_ASKPASS SSH_ASKPASS GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND || true
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=0 GIT_TERMINAL_PROMPT=0 GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 GIT_ATTR_NOSYSTEM=1
mkdir "$workspace/template"
git init --bare -q --template="$workspace/template" "$workspace/git"
git --git-dir="$workspace/git" fetch -q --no-tags "$url" "$sha"
mkdir "$workspace/input"
bash "$collector" "$workspace/git" "$sha" "$event_ref" "$primary_ref" "$source" "$records" "$workspace" > "$workspace/input/record.json"
printf '%s\n' "$workspace/input"
