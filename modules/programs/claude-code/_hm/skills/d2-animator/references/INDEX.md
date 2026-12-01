# d2 documentation reference corpus - INDEX

This directory is the **complete d2 documentation**, captured verbatim so the `d2-animator`
skill can call on the authoritative source on demand (a lightweight local doc-server) instead of
relying on summarized prose. Every page from the d2lang.com tour is present. See `PROVENANCE.md`
for source + commit + the completeness proof.

**How to use (skill routing):** when a task touches a d2 feature, open the matching
`tour/<page>.md` below and read the real spec + examples BEFORE writing `.d2`. The pages contain
the canonical d2 code blocks; render them yourself to confirm behavior (see the learning log).

`[HOT]` marks pages on the progressive-animation hot path (board composition, styling, layout,
export) - the features the animator skill leans on most.

## Introduction
- `tour/intro.md` - D2 Tour (entry point)
- `tour/experience.md` - A diagramming dev tool (philosophy)
- `tour/design.md` - Design decisions
- `tour/community.md` - Getting help & community
- `tour/future.md` - Roadmap

## Getting Started
- `tour/install.md` - Install
- `tour/hello-world.md` - Hello World (minimal diagram)
- `tour/shapes.md` - Shapes (the full shape catalog + nodes/keywords)
- `tour/connections.md` - Connections (edges, arrowheads, chaining, index refs)
- `tour/containers.md` - Containers (nesting, `_` parent refs)

## Special Objects
- `tour/text.md` - Text (markdown / latex / code blocks as shapes)
- `tour/icons.md` - Icons (images on shapes)
- `tour/sql-tables.md` - SQL Tables
- `tour/uml-classes.md` - UML Classes (`class` shape, fields/methods)
- `tour/sequence-diagrams.md` - Sequence Diagrams
- `tour/grid-diagrams.md` - Grid Diagrams `[HOT]` (grid-rows/grid-columns/grid-gap)

## Customization
- `tour/themes.md` - Themes `[HOT]`
- `tour/style.md` - Styles `[HOT]` (the full `style.*` keyword set incl. `animated`)
- `tour/classes.md` - Classes `[HOT]` (reusable style/shape sets)
- `tour/dimensions.md` - Dimensions (width/height)
- `tour/positions.md` - Positions `[HOT]` (`near`, keyword + absolute)
- `tour/sketch.md` - Sketch (hand-drawn)
- `tour/interactive.md` - Interactive (tooltips, links)
- `tour/fonts.md` - Fonts

## Layouts
- `tour/layouts.md` - Overview `[HOT]`
- `tour/dagre.md` - Dagre engine (default)
- `tour/elk.md` - ELK engine `[HOT]` (what we standardized on)
- `tour/tala.md` - TALA engine

## In Depth
- `tour/strings.md` - Strings (quoting, multiline, escaping)
- `tour/vars.md` - Variables & Substitutions `[HOT]` (`vars`, `${...}`, spreads, `d2-config`)
- `tour/globs.md` - Globs `[HOT]` (`*`, `**`, `&`-filters)
- `tour/comments.md` - Comments
- `tour/overrides.md` - Overrides
- `tour/models.md` - Models
- `tour/legend.md` - Legend
- `tour/auto-formatter.md` - Autoformat (`d2 fmt`)

## Composition `[HOT]`
- `tour/composition.md` - Intro to Composition `[HOT]`
- `tour/layers.md` - Layers `[HOT]` (board type)
- `tour/scenarios.md` - Scenarios `[HOT]` (board type - inherits base)
- `tour/steps.md` - Steps `[HOT]` (board type - cumulative; our animation mechanism)
- `tour/linking.md` - Linking between boards
- `tour/composition-formats.md` - Export formats for compositions `[HOT]`

## Imports
- `tour/imports.md` - Syntax (`@file`, spread `...@file`)
- `tour/imports-use-cases.md` - Overview
- `tour/model-view.md` - Model-view pattern
- `tour/modular-classes.md` - Modular classes pattern
- `tour/nested-composition.md` - Nested composition pattern
- `tour/version-visualization.md` - Version visualization (example)
- `tour/imported-template.md` - Template (example)

## Extensions
- `tour/extensions.md` - Overview
- `tour/vscode.md` - VSCode extension
- `tour/vim.md` - Vim plugin
- `tour/obsidian.md` - Obsidian plugin

## API / CLI / Export
- `tour/api.md` - D2 Oracle (programmatic API)
- `tour/man.md` - CLI manual (all flags)
- `tour/exports.md` - Exports `[HOT]` (SVG/PNG/GIF/PPTX/PDF + `--animate-interval`)
- `tour/composition-formats.md` - (cross-ref) export formats for multi-board
- `tour/cheat-sheet.md` - Cheat Sheet (+ `cheat_sheet.pdf`)

## Help / Meta
- `tour/faq.md` - FAQ
- `tour/troubleshoot.md` - Troubleshooting
- `tour/help.md` - Contributing
- `tour/editor-support.md` - Editor Support (not in sidebar; captured for completeness)
- `tour/legend.md` - (cross-ref, under In Depth)

## Examples (full worked diagrams)
- `examples/overview.md` - Examples overview
- `examples/dagre.md` - Dagre example
- `examples/elk.md` - ELK example
- `examples/tala.md` - TALA example

## Canonical worked `.d2` sources (renderable)
- `examples-d2/d2/*.d2` (212) - the exact source files the tour pages embed/render. When a tour
  page says `import X from '@site/static/d2/foo.d2'`, the real source is `examples-d2/d2/foo.d2`.
- `examples-d2/bespoke-d2/*.d2` (23) - bespoke feature demos (animated, grid variants, themes).
  Render any with `d2 --layout=elk <file>.d2 out.svg` to see the live behavior.

## Assets
- `cheat_sheet.pdf` - printable quick reference (from the d2 main repo `docs/assets/`)

---

**Not captured here (by design):** per-release changelogs (`releases/*.md`, 30+ files) are
version-history, not language reference - available in the source clone `~/src/d2-docs/docs/releases/`
if needed. Rendered illustration images/SVGs that the markdown references live in
`~/src/d2-docs/static/`; the d2 code blocks (the learning-critical part) are inline in these pages.
