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
#
# Two record shapes carry human text. (1) A prompt typed while the session is
# idle: a `user` record. (2) A prompt typed WHILE A TURN IS RUNNING: it is
# queued and delivered mid-turn as an `attachment` record of type
# `queued_command` with origin.kind "human" (peer-session messages and task
# notifications use the same record with other origin kinds). In long, busy
# sessions much of what the human types is shape (2); missing it hid real
# corrections from /closesess. (3) A free-text ("Other") answer to an
# AskUserQuestion: a `user` tool-result record whose toolUseResult.answers
# maps question -> answer; an answer that is not one of the offered option
# labels was typed by the human and often IS the correction.
def human_text:
  if .type == "user" and (.toolUseResult | type) == "object" and (.toolUseResult.answers | type) == "object" then
    ([.toolUseResult.questions[]?.options[]?.label] ) as $labels
    | .toolUseResult.answers | to_entries[]
    | select((.value | type) == "string" and (.value as $v | $labels | index($v) | not))
    | "(answer to: " + (.key | .[0:120]) + ") " + .value
  elif .type == "attachment" then
    select(.attachment.type == "queued_command")
    | select((.attachment.origin.kind // "") == "human")
    | (.attachment.prompt // "")
    | if type == "string" then . else ([.[]? | select(.type == "text") | .text] | join("\n")) end
    | select(length > 0)
  else
    select(.type == "user")
    | select((.isMeta // false) | not)
    | select((.isCompactSummary // false) | not)
    | select(.toolUseResult == null)
    | msgtext
    | select(length > 0)
    | select(test("^\\s*(<|\\[Request interrupted|Caveat:|This session is being continued)") | not)
  end;

# Assistant prose (no tool calls, no thinking).
def assistant_text:
  select(.type == "assistant") | msgtext | select(length > 0);

# Heuristic: a human message (up to ~a paragraph) using correction or
# prescriptive vocabulary. Has false positives by design; the model judges
# each candidate. Prescriptive phrasing ("should be X and not Y", "you need
# to", "remember to") counts: the owner often corrects by restating the rule.
def correction_like:
  select(length <= 1200)
  | select(test("\\b(no|wrong|don[\u2019']?t|instead|i said|actually|not what|should(n[\u2019']?t| not| be)|and not|you need to|you must|remember to|forget|again)\\b"; "i"));
