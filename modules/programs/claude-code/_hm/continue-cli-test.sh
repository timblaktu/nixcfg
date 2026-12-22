# Fixture test for `claude-closeout continue ...` (flake check `continue-cli`).
#   bash continue-cli-test.sh <claude-closeout>
# Drives the real CLI in a temp git repo: heading validation, cap, stamp,
# Decisions merge and trim, subagent/no-sid refusal, check exit codes, plan path.
set -u
cli="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
expect() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

export HOME="$work/home" XDG_RUNTIME_DIR="$work/run" CLAUDE_CONFIG_DIR="$work/cfg"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$CLAUDE_CONFIG_DIR/projects/k"
# The write guard scans for other claude processes: never the real /proc here.
export CONTINUE_PROC_ROOT="$work/proc-empty"; mkdir -p "$CONTINUE_PROC_ROOT"
unset CLAUDE_CODE_CHILD_SESSION
repo="$work/repo"
git init -q -b main "$repo"
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
export CLAUDE_PROJECT_DIR="$repo" CLAUDE_CODE_SESSION_ID="aaaaaaaa-1111-2222-3333-444444444444"
st="$repo/.session-state"; cf="$st/CONTINUE.md"
mkdir -p "$st" "$repo/user-plans"
plan="$repo/user-plans/001-x.md"; printf '# plan\n' >"$plan"
: >"$CLAUDE_CONFIG_DIR/projects/k/$CLAUDE_CODE_SESSION_ID.jsonl"

body() { # body NEXT [PLANLINE] [EXTRA_DECISIONS]
  printf '## Now\nworking on S3\n\n## Next\n%s\n\n## Where\n- Worktree: %s (branch main)\n%s\n' "$1" "$repo" "${2:-}"
  [ -n "${3:-}" ] && printf '\n## Decisions + why\n%s\n' "$3"
  printf '\n## Open threads\nnone\n\n## Proven vs claimed\nnothing yet\n'
}

# 1. good write: stamp fields, draft deleted, human line.
body "run the tests" "- Plan: $plan (task T5)" >"$st/CONTINUE.draft.md"
out="$("$cli" continue write 2>&1)"; rc=$?
expect "write ok" '[ $rc = 0 ] && printf "%s" "$out" | grep -q "^CONTINUE.md written: "'
expect "draft deleted" '[ ! -e "$st/CONTINUE.draft.md" ]'
l1="$(head -n1 "$cf")"
expect "stamp sid" 'printf "%s" "$l1" | grep -q "sid=$CLAUDE_CODE_SESSION_ID "'
expect "stamp head" 'printf "%s" "$l1" | grep -q "head=$(git -C "$repo" rev-parse HEAD) "'
expect "stamp branch" 'printf "%s" "$l1" | grep -q "branch=main "'
expect "stamp written+epoch" 'printf "%s" "$l1" | grep -Eq "written=[0-9T:-]+Z epoch=[0-9]+ "'
expect "stamp transcript" 'printf "%s" "$l1" | grep -q "transcript=$CLAUDE_CONFIG_DIR/projects/k/$CLAUDE_CODE_SESSION_ID.jsonl -->"'
expect "headings in order" '[ "$(grep "^## " "$cf" | tr "\n" "|")" = "## Now|## Next|## Where|## Decisions + why|## Owner said (latest)|## Open threads|## Proven vs claimed|" ]'
expect "plan path" '[ "$("$cli" continue plan)" = "$plan" ]'

# 2. validation failures leave the file untouched.
before="$(cat "$cf")"
printf '## Next\nx\n## Now\ny\n## Where\n- Worktree: w\n## Open threads\n## Proven vs claimed\n' | "$cli" continue write - >"$work/e" 2>&1
expect "out of order refused" '[ $? != 0 ] && grep -q "out of order" "$work/e"'
body "" | "$cli" continue write - >"$work/e" 2>&1
expect "empty Next refused" '[ $? != 0 ] && grep -q "Next.*empty" "$work/e"'
body "x" | sed '/## Proven/d' | "$cli" continue write - >"$work/e" 2>&1
expect "missing heading refused" '[ $? != 0 ] && grep -q "missing heading" "$work/e"'
body "x" "- Plan: $repo/nope.md" | "$cli" continue write - >"$work/e" 2>&1
expect "missing plan refused" '[ $? != 0 ] && grep -q "does not exist" "$work/e"'
body "x" "- Plan: user-plans/001-x.md" | "$cli" continue write - >"$work/e" 2>&1
expect "relative plan refused" '[ $? != 0 ] && grep -q "absolute" "$work/e"'
big="$(head -c 7000 /dev/zero | tr '\0' 'y')"
body "x" | sed "s/^nothing yet\$/$big/" | "$cli" continue write - >"$work/e" 2>&1
expect "over cap refused, section named" '[ $? != 0 ] && grep -q "largest section \"## Proven vs claimed\"" "$work/e"'
expect "file untouched after refusals" '[ "$(cat "$cf")" = "$before" ]'
expect "no temp files left" '[ -z "$(ls -A "$st" | grep -v -e "^CONTINUE.md$" -e "^CONTINUE.md.lock$")" ]'
(unset CLAUDE_CODE_SESSION_ID; body x | "$cli" continue write - >"$work/e" 2>&1)
expect "no sid refused" '[ $? != 0 ] && grep -q "CLAUDE_CODE_SESSION_ID" "$work/e"'
# CC sets CLAUDE_CODE_CHILD_SESSION=1 in the MAIN session's Bash env too, so it
# must not refuse (subagents are refused by the decision-hook guard instead).
(export CLAUDE_CODE_CHILD_SESSION=1; body x | "$cli" continue write - >"$work/e" 2>&1)
expect "CLAUDE_CODE_CHILD_SESSION does not refuse" '[ $? = 0 ] && ! grep -q "subagent" "$work/e"'
printf '%s\n' "$before" >"$cf"

# 3. decisions: captured entry survives a body without the section and a body
#    with the section that omits it; other sessions' entries are prunable.
"$cli" continue decision --question "Pick one?" --answer "A (Recommended)" --notes "fast" >/dev/null
expect "decision recorded" 'grep -q "\[aaaaaaaa\] \"Pick one?\" -> \"A (Recommended)\". Notes: fast <!-- d:manual-" "$cf"'
expect "decision keeps stamp" '[ "$(head -n1 "$cf")" = "$l1" ]'
body "next 2" | "$cli" continue write - >/dev/null 2>&1
expect "body without Decisions keeps them" 'grep -q "Pick one?" "$cf"'
body "next 3" "" "- 2026-01-01 00:00 UTC [bbbbbbbb] other session old <!-- d:old1 -->" | "$cli" continue write - >/dev/null 2>&1
expect "own decision re-added" 'grep -q "Pick one?" "$cf" && grep -q "d:old1" "$cf"'
body "next 4" "" "- pruned list only" | "$cli" continue write - >/dev/null 2>&1
expect "other session decision prunable" '! grep -q "d:old1" "$cf" && grep -q "Pick one?" "$cf"'
"$cli" continue decision --question "Pick one?" --answer "A" >/dev/null
expect "newest decision first" '[ "$(sed -n "/^## Decisions/{n;p;}" "$cf" | grep -o "\"A\"")" = "\"A\"" ]'

# 4. decisions over budget -> oldest moved to the archive.
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
  "$cli" continue decision --question "q$i $(head -c 120 /dev/zero | tr '\0' 'q')" --answer "a$i" >/dev/null
done
dec="$(sed -n '/^## Decisions/,/^## Open/p' "$cf" | wc -c)"
expect "decisions trimmed to budget" '[ "$dec" -le 3200 ] && grep -q "\"a25\"" "$cf"'
expect "archive holds the oldest" 'grep -q "\"a1\"" "$st/decisions-archive.md" && ! grep -q "\"a1\"" "$cf"'

# 5. hook-created file never counts as close-out; check exit codes.
rm -f "$cf"
"$cli" continue decision --question q --answer a >/dev/null
expect "decision creates file without close-out stamp" 'head -n1 "$cf" | grep -q "by=manual"'
"$cli" continue check --sid "$CLAUDE_CODE_SESSION_ID" >/dev/null
expect "check: by=manual is not a close-out" '[ $? = 1 ]'
body "n" | "$cli" continue write - >/dev/null 2>&1
ep="$(head -n1 "$cf" | sed 's/.* epoch=\([0-9]*\) .*/\1/')"
"$cli" continue check --sid "$CLAUDE_CODE_SESSION_ID" --since "$ep" >/dev/null
expect "check: same sid since epoch -> 0" '[ $? = 0 ]'
"$cli" continue check --sid "$CLAUDE_CODE_SESSION_ID" --since $((ep + 1)) >/dev/null
expect "check: written before ask -> 1" '[ $? = 1 ]'
"$cli" continue check --sid other --since 0 >/dev/null
expect "check: other sid -> 1" '[ $? = 1 ]'
expect "hook decisions survive into close-out" 'grep -q "\"q\" -> \"a\"" "$cf"'

# 6. show: age, commits since, branch change, stale, inject note.
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "second commit"
out="$("$cli" continue show --inject compact)"
expect "show: commits since" 'printf "%s" "$out" | grep -q "Since then: 1 commits ([0-9a-f]* second commit)"'
expect "show: compact note" 'printf "%s" "$out" | grep -q "\[compact: your conversation may be newer"'
expect "show: body without stamp" '! printf "%s" "$out" | grep -q "^<!-- continue" && printf "%s" "$out" | grep -q "^## Next"'
out="$(CONTINUE_NOW=$((ep + 4 * 86400)) "$cli" continue show)"
expect "show: stale after 3 days" 'printf "%s" "$out" | grep -q "STALE: written 4 days ago"'
git -C "$repo" checkout -q -b other
out="$("$cli" continue show)"
expect "show: branch change" 'printf "%s" "$out" | grep -q "BRANCH CHANGED: written on main, now on other"'

# 7. plan path: crossover fallback to the active-plan pointer, logged.
body "n" | "$cli" continue write - >/dev/null 2>&1
printf 'user-plans/001-x.md\n' >"$st/active-plan"
expect "plan: S-AP fallback" '[ "$("$cli" continue plan)" = "$plan" ] && grep -q " S-AP $repo " "$XDG_RUNTIME_DIR/claude-continuity-compat.log"'
rm -f "$st/active-plan"
"$cli" continue plan >/dev/null
expect "plan: none -> 1" '[ $? = 1 ]'
# A "- Plan:" naming a missing file WARNs and never falls back to the pointer.
gone="$repo/user-plans/002-gone.md"; printf '# gone\n' >"$gone"
body "n" "- Plan: $gone (task T1)" | "$cli" continue write - >/dev/null 2>&1
rm -f "$gone"; printf 'user-plans/001-x.md\n' >"$st/active-plan"
out="$("$cli" continue plan 2>"$work/e")"; rc=$?
expect "plan: missing -> WARN, no fallback" '[ $rc = 1 ] && [ -z "$out" ] && grep -q "WARN.*002-gone.md.*does not exist" "$work/e"'
rm -f "$st/active-plan"

# 8. import-handoff (S8): seeds from HANDOFF "## Next", by=import, never a close-out.
rm -f "$cf"
printf '# Handoff\n\n## Done\nold\n\n## Next\nrerun the probe\n\n## Notes\nx\n' >"$st/HANDOFF.md"
printf '%s\n' "$plan" >"$st/active-plan"
out="$("$cli" continue import-handoff 2>&1)"; rc=$?
expect "import: ok" '[ $rc = 0 ] && printf "%s" "$out" | grep -q "^CONTINUE.md imported from"'
expect "import: stamp by=import" 'head -n1 "$cf" | grep -q " by=import -->$"'
expect "import: Next + plan" 'grep -qx "rerun the probe" "$cf" && grep -qx -- "- Plan: $plan" "$cf" && ! grep -q "^## Notes" "$cf"'
"$cli" continue check --sid "$CLAUDE_CODE_SESSION_ID" >/dev/null 2>&1
expect "import: not a close-out" '[ $? = 1 ]'
expect "import: show says imported" '"$cli" continue show | grep -q "imported from an old HANDOFF.md"'
expect "import: HANDOFF kept" '[ -s "$st/HANDOFF.md" ]'
rm -f "$st/active-plan"
body "real next" | "$cli" continue write - >/dev/null 2>&1
"$cli" continue import-handoff >/dev/null 2>&1
expect "import: refused over a close-out" '[ $? = 1 ] && grep -qx "real next" "$cf"'
rm -f "$st/HANDOFF.md"
"$cli" continue import-handoff >/dev/null 2>&1
expect "import: no HANDOFF -> 1" '[ $? = 1 ]'
# resume-next (parked side work) leads Next; HANDOFF Next follows; both left in place.
rm -f "$cf"
printf '# Handoff\n\n## Next\nnothing here\n' >"$st/HANDOFF.md"
printf 'do X\n' >"$st/resume-next"
"$cli" continue import-handoff >/dev/null 2>&1
expect "import: resume-next leads Next" '[ "$(sed -n "/^## Next$/{n;n;p;q}" "$cf")" = "do X" ] && grep -q "^From resume-next" "$cf" && grep -qx "nothing here" "$cf"'
expect "import: resume-next kept" '[ -s "$st/resume-next" ]'
rm -f "$cf" "$st/HANDOFF.md"
"$cli" continue import-handoff >/dev/null 2>&1
expect "import: resume-next alone ok" '[ $? = 0 ] && grep -qx "do X" "$cf" && ! grep -q "Old handoff" "$cf"'
rm -f "$st/resume-next"

# 9. legacy (S8): moves, never deletes; keeps a fresh closesess-ran.
printf a >"$st/compact-1.md"; printf b >"$st/resume-next.done"; printf c >"$st/last-session.json"
printf sid >"$st/closesess-ran"
mkdir -p "$st/legacy"; printf old >"$st/legacy/resume-next.done"
out="$("$cli" continue legacy)"
expect "legacy: moved" '[ -f "$st/legacy/compact-1.md" ] && [ -f "$st/legacy/last-session.json" ] && [ ! -e "$st/compact-1.md" ]'
expect "legacy: no clobber" '[ "$(cat "$st/legacy/resume-next.done")" = old ] && [ "$(cat "$st/legacy/resume-next.done.1")" = b ]'
expect "legacy: fresh closesess-ran kept" '[ -f "$st/closesess-ran" ] && printf "%s" "$out" | grep -q "^kept "'
touch -d '-2 days' "$st/closesess-ran"
"$cli" continue legacy >/dev/null
expect "legacy: old closesess-ran moved" '[ ! -e "$st/closesess-ran" ] && [ -f "$st/legacy/closesess-ran" ]'
expect "legacy: CONTINUE untouched" '[ -f "$cf" ]'

# 10. Owner said (latest) is hook-owned (plan 074 review gaps 1+2): write keeps
#     the file's copy and ignores the body's, it is outside the cap, and the
#     header counts owner messages newer than the close-out.
rm -f "$cf"
body "own next" | "$cli" continue write - >/dev/null 2>&1
ep="$(head -n1 "$cf" | sed 's/.* epoch=\([0-9]*\) .*/\1/')"
ol1="- 2026-12-17 10:00 UTC [aaaaaaaa] older word <!-- o:$((ep - 10)) -->"
ol2="- 2026-12-17 10:10 UTC [aaaaaaaa] stop S7, fix binfmt first <!-- o:$((ep + 10)) -->"
ol3="- 2026-12-17 10:20 UTC [aaaaaaaa] and oversee 074 <!-- o:$((ep + 20)) -->"
gawk -v a="$ol3" -v b="$ol2" -v c="$ol1" '{ print } /^## Owner said/ { print a; print b; print c }' "$cf" >"$cf.t" && mv -f "$cf.t" "$cf"
out="$(CONTINUE_NOW=$((ep + 30)) "$cli" continue show)"
expect "owner: header says Now/Next predate 2" 'printf "%s" "$out" | grep -q "predate 2 owner message(s)"'
body "own next 2" | sed 's/^## Open threads$/## Owner said (latest)\n- forged by the model\n\n## Open threads/' | CONTINUE_NOW=$((ep + 30)) "$cli" continue write - >/dev/null 2>&1
expect "owner: write keeps file copy, ignores body" 'grep -qF -- "$ol2" "$cf" && grep -qF -- "$ol1" "$cf" && ! grep -q "forged" "$cf" && grep -qx "own next 2" "$cf"'
out="$("$cli" continue show)"
expect "owner: none newer after a fresh close-out" '! printf "%s" "$out" | grep -q "predate"'
gawk -v x="- $(head -c 280 /dev/zero | tr '\0' o) <!-- o:1 -->" '{ print } /^## Owner said/ { for (i = 0; i < 12; i++) print x }' "$cf" >"$cf.t" && mv -f "$cf.t" "$cf"
body "own next 3" | sed "s/^nothing yet\$/$(head -c 2600 /dev/zero | tr '\0' z)/" | "$cli" continue write - >"$work/e" 2>&1
expect "owner: section does not count against the cap" '[ $? = 0 ] && grep -qx "own next 3" "$cf"'

# 11. two sessions in one worktree (review gap 3): refuse over another live
#     session's close-out; --force overrides; no other process -> allowed.
fp="$work/proc"; mkdir -p "$fp/100" "$fp/200"
printf '.claude-wrapped\n' >"$fp/100/comm"; ln -s "$repo" "$fp/100/cwd"
printf '.claude-wrapped\n' >"$fp/200/comm"; ln -s "$repo" "$fp/200/cwd"
before="$(cat "$cf")"
(export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=100 CLAUDE_CODE_SESSION_ID=dddddddd-0000; body "B next" | "$cli" continue write - >"$work/e" 2>&1)
expect "guard: other session live -> refused" '[ $? = 1 ] && grep -q "another claude session runs in this worktree (pid 200)" "$work/e" && [ "$(cat "$cf")" = "$before" ]'
(export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=100; body "A again" | "$cli" continue write - >/dev/null 2>&1)
expect "guard: same session may rewrite" '[ $? = 0 ] && grep -qx "A again" "$cf"'
(export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=100 CLAUDE_CODE_SESSION_ID=dddddddd-0000; body "B forced" | "$cli" continue write --force - >/dev/null 2>&1)
expect "guard: --force overrides" '[ $? = 0 ] && grep -qx "B forced" "$cf"'
(export CLAUDE_PID=100 CLAUDE_CODE_SESSION_ID=eeeeeeee-0000; body "C alone" | "$cli" continue write - >/dev/null 2>&1)
expect "guard: no other process -> allowed" '[ $? = 0 ] && grep -qx "C alone" "$cf"'

# Close-out start marker: `snapshot` (step 1 of /closesess) records it per sid.
mkdir -p "$work/mem"; printf 'x\n' >"$work/mem/MEMORY.md"
"$cli" snapshot "$work/mem" >"$work/o" 2>&1
expect "snapshot marks the close-out start" 'grep -q "close-out started" "$work/o" && grep -qE "^[0-9]+$" "$st/closeout-started/$CLAUDE_CODE_SESSION_ID"'
# With the mark, a close-out can prune its own older decisions; answers given
# during the close-out are still re-added.
body "n5" "" "- 2020-01-01 00:00 UTC [aaaaaaaa] old own <!-- d:oldown -->" | "$cli" continue write - >/dev/null 2>&1
expect "old own decision in the file" 'grep -q "d:oldown" "$cf"'
"$cli" continue decision --question "During close-out?" --answer "yes" >/dev/null
body "n6" "" "- kept by the draft" | "$cli" continue write - >/dev/null 2>&1
expect "close-out prunes its own older decision" '! grep -q "d:oldown" "$cf"'
expect "decision from during the close-out re-added" 'grep -q "During close-out?" "$cf" && grep -q "kept by the draft" "$cf"'

# 12. CLAUDE_CODE_SESSION_ID unset (review B5): the id the SessionStart hook
#     recorded for our claude process (fake pid 300 via CLAUDE_PID; the hook
#     side is covered by continue-inject) is used.
mkdir -p "$fp/300" "$XDG_RUNTIME_DIR/claude-sid"; printf '.claude-wrapped\n' >"$fp/300/comm"
printf 'ffffffff-5555\n' >"$XDG_RUNTIME_DIR/claude-sid/300"
(unset CLAUDE_CODE_SESSION_ID; export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=300 CONTINUE_FORCE=1; body "via recorded sid" | "$cli" continue write - >"$work/e" 2>&1)
expect "sid fallback: write stamps the recorded id" '[ $? = 0 ] && head -n1 "$cf" | grep -q "sid=ffffffff-5555 "'
(unset CLAUDE_CODE_SESSION_ID; export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=301; body "no record" | "$cli" continue write - >"$work/e" 2>&1)
expect "sid fallback: no record -> still refused" '[ $? != 0 ] && grep -qx "via recorded sid" "$cf"'

# Close-out END mark: `done` (last action of /closesess) writes
# closeout-done/<sid> = epoch, by env sid or the recorded one; no sid -> refused.
# It refuses (nothing written) unless this sid's start mark exists and
# CONTINUE.md was written by this sid at or after that start.
(export CLAUDE_CODE_SESSION_ID=bbbbbbbb-9999 CONTINUE_NOW=1700000010; body "b wrote" | "$cli" continue write - >/dev/null 2>&1; "$cli" done >"$work/o" 2>&1)
expect "done: no start mark -> refused" '[ $? != 0 ] && grep -q "no close-out start mark" "$work/o" && [ ! -e "$st/closeout-done/bbbbbbbb-9999" ]'
(export CONTINUE_NOW=1700000050; body "stale own" | "$cli" continue write - >/dev/null 2>&1)
(export CONTINUE_NOW=1700000100; "$cli" snapshot "$work/mem" >/dev/null 2>&1)
(export CONTINUE_NOW=1700000105; "$cli" done >"$work/o" 2>&1)
expect "done: CONTINUE.md predates the start -> refused" '[ $? != 0 ] && grep -q "predates this close-out" "$work/o" && [ ! -e "$st/closeout-done/$CLAUDE_CODE_SESSION_ID" ]'
(export CLAUDE_CODE_SESSION_ID=bbbbbbbb-9999 CONTINUE_NOW=1700000106; body "b again" | "$cli" continue write - >/dev/null 2>&1)
(export CONTINUE_NOW=1700000107; "$cli" done >"$work/o" 2>&1)
expect "done: CONTINUE.md by another session -> refused" '[ $? != 0 ] && grep -q "written by session bbbbbbbb, not aaaaaaaa" "$work/o" && [ ! -e "$st/closeout-done/$CLAUDE_CODE_SESSION_ID" ]'
(export CONTINUE_NOW=1700000110; body "fresh own" | "$cli" continue write - >/dev/null 2>&1)
(export CONTINUE_NOW=1700000123; "$cli" done >"$work/o" 2>&1)
expect "done marks the close-out end" '[ $? = 0 ] && grep -q "close-out done" "$work/o" && [ "$(cat "$st/closeout-done/$CLAUDE_CODE_SESSION_ID")" = 1700000123 ]'
(unset CLAUDE_CODE_SESSION_ID; export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=300 CONTINUE_NOW=1700000200; "$cli" snapshot "$work/mem" >/dev/null 2>&1)
(unset CLAUDE_CODE_SESSION_ID; export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=300 CONTINUE_NOW=1700000201 CONTINUE_FORCE=1; body "via recorded sid 2" | "$cli" continue write - >/dev/null 2>&1)
(unset CLAUDE_CODE_SESSION_ID; export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=300; "$cli" done >/dev/null 2>&1)
expect "done: recorded sid fallback" '[ $? = 0 ] && grep -qE "^[0-9]+$" "$st/closeout-done/ffffffff-5555"'
(unset CLAUDE_CODE_SESSION_ID; export CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=301; "$cli" done >/dev/null 2>&1)
expect "done: no sid -> refused, nothing written" '[ $? != 0 ] && [ "$(ls -A "$st/closeout-done" | wc -l)" = 2 ]'

[ "$fails" = 0 ] || { printf '%s case(s) failed\n' "$fails"; exit 1; }
printf 'all continue-cli cases passed\n'
