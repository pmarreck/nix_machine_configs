#!/usr/bin/env bash
# UPS outage notes reach every live agent's project, whether it runs under the Herdr TUI
# server or herdr-core, and a missing or failing server drops only its own agents.
set -u
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
script="$root/system76_thelio_nixos/ups/agent-projects.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/ups-agents.XXXXXX")" || exit 1
trap 'command rm -rf -- "$work"' EXIT
home="$work/home"
mkdir -p "$home/Code/tui-proj" "$home/Code/core-proj" "$home/Code/both" "$work/elsewhere" "$work/bin"
bash_path="$(command -v bash)"
failures=0 total=0
check() { total=$((total + 1)); if [ "$2" = "$3" ]; then printf 'ok - %s\n' "$1"; else failures=$((failures + 1)); printf 'not ok - %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >&2; fi; }

# Fakes answer from files; a missing file makes that server fail.
printf '#!%s\n[ "$1 $2" = "agent list" ] && cat "%s/tui.json"\n' "$bash_path" "$work" >"$work/bin/herdr"
printf '#!%s\n[ "$1 $2" = "ls --json" ] && cat "%s/core.json"\n' "$bash_path" "$work" >"$work/bin/hc"
chmod +x "$work/bin/herdr" "$work/bin/hc"
jq -n --arg h "$home" --arg e "$work/elsewhere" '{result:{agents:[{cwd:($h+"/Code/tui-proj")},{cwd:($h+"/Code/both")},{cwd:$e},{cwd:($h+"/Code/gone")}]}}' >"$work/tui.json"
jq -n --arg h "$home" '{terminals:[
  {state:"live", agent:"claude-code", cwd:($h+"/Code/core-proj")},
  {state:"live", agent:"codex", cwd:($h+"/Code/both")},
  {state:"live", agent:"bash", cwd:($h+"/Code/tui-proj/sub")},
  {state:"finished", agent:"claude-code", cwd:($h+"/Code/old")}]}' >"$work/core.json"
mkdir -p "$home/Code/tui-proj/sub" "$home/Code/old"
run() { bash "$script" "$work/bin/herdr" "$work/bin/hc" "$(command -v jq)" "$(command -v timeout)" "$home"; }

check 'agents from both servers, once each, only existing dirs under home' \
  "$home/Code/both $home/Code/core-proj $home/Code/tui-proj" "$(run | tr '\n' ' ' | sed 's/ $//')"
mv "$work/tui.json" "$work/tui.off"
check 'without the TUI server, herdr-core agents still count' \
  "$home/Code/both $home/Code/core-proj" "$(run | tr '\n' ' ' | sed 's/ $//')"
mv "$work/tui.off" "$work/tui.json"; mv "$work/core.json" "$work/core.off"
check 'without herdr-core, TUI agents still count' \
  "$home/Code/both $home/Code/tui-proj" "$(run | tr '\n' ' ' | sed 's/ $//')"
mv "$work/tui.json" "$work/tui.off"
run >/dev/null; check 'no server at all is not an error' 0 "$?"

# The module wires this script, with herdr-core, into the notice that writes the notes.
if rg -Fq 'ups/agent-projects.sh' "$root/system76_thelio_nixos/everamp-ups.nix" &&
  rg -Fq 'herdrCore}/bin/hc' "$root/system76_thelio_nixos/everamp-ups.nix" &&
  ! rg -Fq 'herdr agent list |' "$root/system76_thelio_nixos/everamp-ups.nix"; then
  check 'the UPS notice finds projects through this script, with herdr-core' yes yes
else
  check 'the UPS notice finds projects through this script, with herdr-core' yes no
fi
printf '%s/%s assertions passed\n' "$((total - failures))" "$total"
exit "$failures"
