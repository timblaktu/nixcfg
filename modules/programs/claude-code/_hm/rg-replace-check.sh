# rg-replace-check: read a shell command line on stdin; exit 0 when an rg
# invocation in it carries a bundled short-flag group containing r
# (-rn/-rln/-nr...), which ripgrep reads as --replace. Exit 1 otherwise.
#
# Scope: only the arguments that follow the rg word in its OWN command segment
# count. Quoted strings are blanked first (so a pattern like 'a|b' or prose in
# a quoted string cannot split or trigger), then the line is cut into segments
# at | || && ; & ( ) ` and newlines. Flags of other commands in the pipeline
# (jq -r, sort -rn) and heredoc text on other lines are therefore ignored.
# Option parsing stops at "--". A lone -r TEXT and --replace=TEXT pass.

sed -E "s/'[^']*'/Q/g; s/\"([^\"\\\\]|\\\\.)*\"/Q/g" |
  awk '
    BEGIN { RS = "\\|\\||&&|[;|&()`\n]"; hit = 0 }
    {
      seen = 0
      for (i = 1; i <= NF; i++) {
        w = $i
        if (!seen) { if (w ~ /(^|\/)rg$/) seen = 1; continue }
        if (w == "--") break
        if (w ~ /^-([a-zA-Z]*r[a-zA-Z]+|[a-zA-Z]+r[a-zA-Z]*)(=.*)?$/) { hit = 1; exit }
      }
    }
    END { exit hit ? 0 : 1 }
  '
