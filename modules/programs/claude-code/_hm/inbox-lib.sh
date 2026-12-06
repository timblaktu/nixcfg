# inbox-lib.sh - the ONE cross-session inbox scan, sourced by resume-hook.sh
# (SessionStart part I) and inbox-hook.sh (Stop + UserPromptSubmit), so the
# fd/exclude rules and the notice wording exist exactly once.
#
# Bus layout (per worktree, under the gitignored .session-state/):
#   .session-state/inbox/from-<sender>/<UTCstamp>-<slug>.md   unread
#   .session-state/inbox/from-<sender>/archive/*.md           read (excluded)
#   .session-state/inbox/README.md                            excluded
#
# "Surfaced" bookkeeping: each session records the unread files it has already
# been told about in .session-state/inbox-surfaced/<session id> (one path per
# line), so a hook announces/blocks for a given message once per session, not
# on every stop. Lists older than 7 days are pruned.
#
# Needs on PATH: fd, gawk (awk), coreutils (sort, comm, paste, mkdir, find).

# inbox_unread STATE_DIR -> unread message paths, sorted (oldest stamp first
# within a sender). -I/-H: .session-state is gitignored and may hold dotfiles.
inbox_unread() {
  local root="$1/inbox"
  [ -d "$root" ] || return 0
  fd -I -H -t f -e md . "$root" --exclude archive --exclude 'README.md' 2>/dev/null | LC_ALL=C sort
}

# inbox_senders (paths on stdin) -> comma-separated sender handles.
inbox_senders() {
  awk -F/ '{for(i=1;i<=NF;i++) if($i ~ /^from-/){s=$i; sub(/^from-/,"",s); print s; break}}' \
    | sort -u | paste -sd, - 2>/dev/null
}

# inbox_count (paths on stdin) -> number of non-empty lines.
inbox_count() { grep -c . 2>/dev/null || true; }

# inbox_new STATE_DIR SID -> unread paths NOT yet surfaced in session SID.
inbox_new() {
  local state="$1" sid="$2" list
  list="$state/inbox-surfaced/$sid"
  if [ -n "$sid" ] && [ -f "$list" ]; then
    inbox_unread "$state" | LC_ALL=C comm -23 - <(LC_ALL=C sort -u "$list")
  else
    inbox_unread "$state"
  fi
}

# inbox_mark_surfaced STATE_DIR SID (paths on stdin): record them for SID and
# prune lists older than 7 days. Best effort; never fails the caller.
inbox_mark_surfaced() {
  local state="$1" sid="$2" dir
  [ -n "$sid" ] || { cat >/dev/null; return 0; }
  dir="$state/inbox-surfaced"
  mkdir -p "$dir" 2>/dev/null || { cat >/dev/null; return 0; }
  cat >>"$dir/$sid" 2>/dev/null || true
  find "$dir" -type f -mtime +7 -delete 2>/dev/null || true
}

# inbox_protocol -> the one-sentence processing instruction.
inbox_protocol() {
  printf '%s' 'Run "read your inbox" to process them per the Cross-Session Inbox Bus protocol in your global CLAUDE.md (also .session-state/inbox/README.md if present): read oldest-first per sender, act, archive each to from-<sender>/archive/, and reply into the sender'"'"'s inbox if asked.'
}
