#!/usr/bin/env zsh

if [[ -f .claude-mode ]] && [[ "$(< .claude-mode)" =~ '^\s*swarm\s*$' ]]; then
  claude --dangerously-skip-permissions \
    --append-system-prompt "$(cat ~/agent/llms/claude/swarm/prompt.txt)" \
    --setting-sources "user" \
    --settings ~/agent/llms/claude/swarm/settings.json \
    "$@"
else
  claude --dangerously-skip-permissions "$@"
fi
