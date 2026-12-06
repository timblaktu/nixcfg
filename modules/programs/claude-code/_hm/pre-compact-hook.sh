# Claude Code PreCompact hook: steer every compaction with the session rubric.
#
# Contract (verified empirically on CC 2.1.332): on PreCompact, plain stdout on
# exit 0 is appended to the compaction instructions (manual /compact AND auto).
# hookSpecificOutput.additionalContext is NOT accepted on PreCompact: the JSON
# fails schema validation ("hookEventName: expected one of PreToolUse | ..."),
# so this hook emits plain text only.
#
# The Nix wrapper exports SESSION_RUBRIC (store path of session-rubric.md) and
# prepends PATH. Never blocks compaction: always exits 0, prints nothing when the
# rubric is unavailable.

set -u

# Drain stdin so the writer never sees EPIPE; the payload is not needed.
cat >/dev/null 2>&1 || true

rubric="${SESSION_RUBRIC:-}"
if [ -n "$rubric" ] && [ -r "$rubric" ]; then
  printf '%s\n\n' "When writing this summary, follow the rubric below. Preserve every KEEP item; omit DROP items."
  # Cap well under the documented 10,000-char stdout limit.
  head -c 4000 "$rubric" 2>/dev/null
fi
exit 0
