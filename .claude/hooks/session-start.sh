#!/usr/bin/env bash
# SessionStart hook: surface the vendored superpowers skills wiki to Claude.
#
# The skills are vendored under .claude/skills/ (see .claude/skills/UPSTREAM.md).
# This hook:
#   1. Sets SUPERPOWERS_SKILLS_ROOT so paths inside skills resolve.
#   2. Emits the using-skills entry point + the find-skills catalog as
#      additionalContext, so Claude knows the skills exist and what each is for.
#
# The hook is intentionally idempotent and non-interactive.

set -euo pipefail

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
SKILLS_ROOT="$PROJECT_DIR/.claude"
SKILLS_DIR="$SKILLS_ROOT/skills"
ENTRY_SKILL="$SKILLS_DIR/using-skills/SKILL.md"
FIND_SKILLS="$SKILLS_DIR/using-skills/find-skills"

# Persist SUPERPOWERS_SKILLS_ROOT for the session. Skills refer to paths like
# ${SUPERPOWERS_SKILLS_ROOT}/skills/<category>/<skill>/SKILL.md.
if [[ -n "${CLAUDE_ENV_FILE:-}" ]]; then
    echo "export SUPERPOWERS_SKILLS_ROOT=\"$SKILLS_ROOT\"" >> "$CLAUDE_ENV_FILE"
fi

if [[ ! -f "$ENTRY_SKILL" ]]; then
    echo "session-start hook: entry skill missing at $ENTRY_SKILL" >&2
    exit 0
fi

context=$(
    printf 'Superpowers skills are vendored in this repo under .claude/skills/.\n'
    printf 'SUPERPOWERS_SKILLS_ROOT=%s (paths in skill bodies resolve from here).\n\n' "$SKILLS_ROOT"
    printf -- '---- Entry point: .claude/skills/using-skills/SKILL.md ----\n'
    cat "$ENTRY_SKILL"
    printf '\n---- Available skills (run .claude/skills/using-skills/find-skills <pattern> to filter) ----\n'
    if [[ -x "$FIND_SKILLS" ]]; then
        "$FIND_SKILLS" 2>/dev/null || true
    fi
)

# Emit as SessionStart additionalContext.
jq -n --arg ctx "$context" \
    '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
