#!/usr/bin/env bash
# Print each live coding agent's project directory once, for UPS outage notes. Agents may
# run under the Herdr TUI server, herdr-core, or both; either may be absent or slow, so
# each lookup has a strict timeout and a failure only drops that server's agents.
# Dependencies and the owner's home are explicit arguments from the Nix wrapper.
set -u
herdr="$1"; hc="$2"; jq="$3"; timeout="$4"; home="$5"
{
  "$timeout" 5 "$herdr" agent list 2>/dev/null |
    "$jq" -r '.result.agents[]? | .cwd // empty' 2>/dev/null
  # herdr-core lists shells too; only live agent terminals count.
  "$timeout" 5 "$hc" ls --json 2>/dev/null |
    "$jq" -r '.terminals[]? | select(.state == "live")
      | select(.agent != null and (.agent | IN("bash", "zsh", "sh", "fish", "dash", "nu") | not))
      | .cwd // empty' 2>/dev/null
} | LC_ALL=C sort -u | while IFS= read -r project; do
  case "$project" in "$home" | "$home"/*) ;; *) continue ;; esac
  [ -d "$project" ] && printf '%s\n' "$project"
done
exit 0
