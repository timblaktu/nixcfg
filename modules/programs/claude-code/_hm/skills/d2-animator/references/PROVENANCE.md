# d2 doc corpus - provenance & completeness proof

## Source
- **Repo:** `terrastruct/d2-docs` (the Docusaurus source for https://d2lang.com)
- **Commit:** `ee4e9dd` (shallow clone, captured 2026-11-20)
- **Local clone:** `~/src/d2-docs`
- **d2 CLI learned against:** `v0.8.1-HEAD` (source clone `~/src/d2`, tag v0.8.1)
- **Cheat sheet PDF:** from `~/src/d2` (terrastruct/d2 @ tag v0.8.1) `docs/assets/cheat_sheet.pdf`

## What was captured
- **All 61 tour pages** (`docs/tour/*.md`) - the complete language reference.
- **All 4 example pages** (`docs/examples/*.md`).
- **All 235 canonical worked `.d2` sources** (`static/d2/` 212 + `static/bespoke-d2/` 23) - the
  exact source files the tour pages render (`examples-d2/d2/`, `examples-d2/bespoke-d2/`). Preserved
  in two subdirs because one name (`grid-nested-grid.d2`) exists in both.
- The printable cheat sheet PDF.

## Completeness proof (verbatim, re-runnable)
```
tour:          61 captured  /  61 in source   (0 missing)
examples:       4 captured  /   4 in source   (0 missing)
examples-d2:  235 captured  / 235 in source   (212 d2 + 23 bespoke; 0 missing)
```
Check command (empty output = nothing missing):
```
comm -23 <(cd ~/src/d2-docs/docs/tour && fd -e md | sort) \
         <(cd .session-state/d2-skill-references/tour && fd -e md | sort)
```

## Fidelity note
Pages are captured **verbatim** (Docusaurus `.md`, originally `.mdx`-style). They contain:
- the canonical d2 code blocks (the learning-critical content) - intact;
- some Docusaurus JSX (`import`, `<Image>`, `<CodeBlock>`) referencing images under
  `~/src/d2-docs/static/` - left as-is for fidelity. The prose + d2 source is fully readable.

## Not captured (deliberately)
- `releases/*.md` version changelogs (history, not reference) - in the source clone if needed.
- Rendered illustration SVG/PNG assets - in `~/src/d2-docs/static/`.
- `static/blog/**/*.d2` (24 files: dark_mode, sketch, tala-layouts) - BLOG-POST diagram sources, not
  tour-doc examples. VERIFIED: no tour page imports from `static/blog/`. Tour pages import `.d2` ONLY
  from `static/d2/` (157 import refs) and `static/bespoke-d2/` (12 refs), and BOTH dirs are captured
  in full (212 + 23). So every example a tour page renders is present; the blog sources are a
  separate asset set (available in `~/src/d2-docs/static/blog/` for extra tala/positioning study).

## Intended placement
This bundle is the handover artifact. It belongs in the skill as a `references/` subdir:
`modules/programs/claude-code/_hm/skills/d2-animator/references/` (nixcfg, user-owned). The owner
places/commits it via the `nixcfg-d2` (branch `d2`, PR #40) session - NOT double-edited from here.
