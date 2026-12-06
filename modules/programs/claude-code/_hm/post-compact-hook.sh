# Claude Code PostCompact hook: persist the compaction summary to disk.
#
# Contract (verified empirically on CC 2.1.332): PostCompact stdin carries
# `compact_summary` (the full summary text), `trigger` (manual|auto),
# `session_id`, `transcript_path`, `cwd`. Output is not model-facing.
#
# Writes <project>/.session-state/compact-<UTC stamp>.md where project is
# $CLAUDE_PROJECT_DIR, else the git toplevel of stdin .cwd, else .cwd, else $PWD.
# Never fails loudly: every error path exits 0 with no output.
#
# PATH (jq, coreutils, git) is prepended by the Nix writeShellScript wrapper.

set -u

input="$(cat 2>/dev/null)" || exit 0

summary="$(printf '%s' "$input" | jq -r '.compact_summary // empty' 2>/dev/null)" || exit 0
[ -n "$summary" ] || exit 0

cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
proj="${CLAUDE_PROJECT_DIR:-}"
if [ -z "$proj" ]; then
  base="${cwd:-$PWD}"
  proj="$(git -C "$base" rev-parse --show-toplevel 2>/dev/null)" || proj=""
  [ -n "$proj" ] || proj="$base"
fi
[ -d "$proj" ] || exit 0

state_dir="$proj/.session-state"
mkdir -p "$state_dir" 2>/dev/null || exit 0

trigger="$(printf '%s' "$input" | jq -r '.trigger // "unknown"' 2>/dev/null)"
sid="$(printf '%s' "$input" | jq -r '.session_id // "unknown"' 2>/dev/null)"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
out="$state_dir/compact-$stamp.md"

{
  printf '<!-- compaction summary: session=%s trigger=%s saved=%s -->\n\n' "$sid" "$trigger" "$stamp"
  printf '%s\n' "$summary"
} >"$out" 2>/dev/null || true

exit 0
