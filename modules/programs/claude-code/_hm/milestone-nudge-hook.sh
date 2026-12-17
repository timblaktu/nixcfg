# Claude Code PostToolUse milestone nudge (plan 072 T3).
#
# Fires after Edit|MultiEdit|Write on */user-plans/*.md when the edit adds a
# net-new TASK:COMPLETE on a progress-table row (line starting with `|`) or a
# `###` task heading. Emits PostToolUse additionalContext asking the model to
# update CONTINUE.md and note lessons while the context is fresh. Prose that
# merely mentions the token does not fire.
#
# Line-context rule: an Edit's new_string may start mid-line, so only its FIRST
# line is resolved against the post-edit file on disk (some file line that
# contains it and starts with `|` or `###`); every later line of the new text
# starts at a real line start and is judged as-is. "Net-new" = qualifying new
# lines > old lines carrying the token (re-stamping an already complete row
# does not fire). Write: old = tool_response.originalFile; a brand-new file
# (type "create") never fires.
#
# Never blocks: always exits 0. PATH (jq, coreutils, gnugrep, gawk) is
# prepended by the Nix writeShellScript wrapper.

set -u

input="$(cat 2>/dev/null)" || exit 0
[ "${CLAUDE_BURNDOWN:-}" = "1" ] && exit 0

fp="$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty' 2>/dev/null)"
case "$fp" in */user-plans/*.md) ;; *) exit 0 ;; esac

tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)"
rtype="$(printf '%s' "$input" | jq -r '(.tool_response | objects | .type) // empty' 2>/dev/null)"
[ "$tool" = "Write" ] && [ "$rtype" = "create" ] && exit 0

# Each new/old text fragment as a JSON string per line of output (NUL-free).
new_frags="$(printf '%s' "$input" | jq -c '[.tool_input.new_string // empty, .tool_input.content // empty, (.tool_input.edits[]?.new_string // empty)] | .[]' 2>/dev/null)"
old_text="$(printf '%s' "$input" | jq -r '[.tool_input.old_string // empty, (.tool_input.edits[]?.old_string // empty), (if .tool_name == "Write" then ((.tool_response | objects | .originalFile) // "") else empty end)] | join("\n")' 2>/dev/null)"

old_n="$(printf '%s\n' "$old_text" | grep -c 'TASK:COMPLETE')"

is_marker_line() { printf '%s' "$1" | grep -qE '^[[:space:]]*(\||###)'; }

new_n=0
while IFS= read -r frag_json; do
  [ -n "$frag_json" ] || continue
  frag="$(printf '%s' "$frag_json" | jq -r '.' 2>/dev/null)"
  first=1
  while IFS= read -r line; do
    if printf '%s' "$line" | grep -q 'TASK:COMPLETE'; then
      if is_marker_line "$line"; then
        new_n=$((new_n + 1))
      elif [ "$first" = 1 ] && [ "$tool" != "Write" ] && [ -f "$fp" ]; then
        # Possibly mid-line: find the full line on disk.
        if grep -F -- "$line" "$fp" 2>/dev/null | grep -qE '^[[:space:]]*(\||###)'; then
          new_n=$((new_n + 1))
        fi
      fi
    fi
    first=0
  done <<EOF
$frag
EOF
done <<EOF
$new_frags
EOF

[ "$new_n" -gt "$old_n" ] || exit 0

jq -n '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:"Milestone: a plan task was just completed. Update .session-state/CONTINUE.md (Now/Next) and note lessons now (/closesess)."}}'
exit 0
