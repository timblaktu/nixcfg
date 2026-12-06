# transcript-lib.jq - shared definitions for reading Claude Code transcript
# JSONL records. ONE source for "what is a human-typed message" and "what looks
# like a correction", used by session-end-hook.sh (breadcrumb candidates) and
# closeout.sh (/closesess digest + corrections), so the count the breadcrumb
# reports and the list /closesess reflects on come from the same rule.
#
# Usage: prepend this file's text to a jq program (it only defines functions):
#   jq "$(cat transcript-lib.jq)"' <main filter>'
# Inputs are single transcript records (one JSON object per JSONL line).

# Text of a message: a plain string, or the joined `text` parts of a content
# array (tool_use / tool_result / thinking parts are ignored).
def msgtext:
  if (.message.content | type) == "string" then .message.content
  else ([.message.content[]? | select(.type == "text") | .text] | join("\n"))
  end;

# A message the human actually typed: type user, not harness meta, not a
# compaction summary, not a tool result, not a harness-injected wrapper
# (command/caveat/system tags, interrupt notices, continuation preambles).
def human_text:
  select(.type == "user")
  | select((.isMeta // false) | not)
  | select((.isCompactSummary // false) | not)
  | select(.toolUseResult == null)
  | msgtext
  | select(length > 0)
  | select(test("^\\s*(<|\\[Request interrupted|Caveat:|This session is being continued)") | not);

# Assistant prose (no tool calls, no thinking).
def assistant_text:
  select(.type == "assistant") | msgtext | select(length > 0);

# Heuristic: a short human message using correction vocabulary. Has false
# positives by design; the model judges each candidate.
def correction_like:
  select(length <= 300)
  | select(test("\\b(no|wrong|don[\u2019']?t|instead|i said|actually|not what)\\b"; "i"));
