# d2 learning log (verified, hands-on)

Method per lesson: read the real doc page (`.session-state/d2-skill-references/tour/<page>.md`) ->
write a minimal `.d2` that TESTS a claim -> render -> inspect the output -> record what was
CONFIRMED or CORRECTED. Evidence (the exercise `.d2` + render) lives in `.session-state/d2-learning/`.
This log is the raw learning; the interpretive `d2-animator` SKILL.md rewrite is DEFERRED per owner.

Scope target: the full d2 feature surface (the ~60 tour pages). Status = IN PROGRESS, multi-session.

---

## Tooling facts confirmed this session (CLI / render behavior)

- **PNG/GIF export requires Chromium; D2 prompts to auto-install it on first use** (corrected after
  a bounded re-test). `d2 --layout=elk tiny.d2 tiny.png` prints `D2 needs to install Chromium
  v149.0.7827.55 to render non-SVG images. Continue? (y/N)`; in a NON-INTERACTIVE shell it reads EOF
  and FAILS (exit 1, no PNG) - which earlier LOOKED like a hang because a backgrounded render sat at
  the prompt. It is NOT an infinite hang. To enable PNG/GIF, install Chromium once (answer `y`
  interactively, or pre-provision it). **SVG is native + instant** (561ms, no browser) - which is WHY
  our animation pipeline renders SVG. To inspect: render SVG + open in a browser, or parse SVG text.
- **Multi-board composition exported to a plain `.svg` path produces a DIRECTORY, not a file.**
  `d2 --layout=elk steps-test.d2 steps-test.svg` created `steps-test/1.svg`, `2.svg`, `3.svg`,
  `index.svg` (one SVG per board + an index). There is NO `steps-test.svg`. For a single animated
  SVG instead, use `--animate-interval=<ms>` (what our animation uses).
- Default layout is `dagre`; we pass `--layout=elk` explicitly.

---

## Lesson 1 - Board types: layers vs scenarios vs steps  [VERIFIED]

Docs (`tour/layers.md`, `scenarios.md`, `steps.md`):
- **Layer** = a layer of abstraction; each layer starts as a **blank** board (inherits nothing).
- **Scenario** = a different **view of the base layer**; inherits ALL base-layer objects; you add or
  modify. (Doc example `bespoke-d2/animated.d2`.)
- **Step** = a step in a sequence; **each step inherits from the step BEFORE it** (cumulative); the
  first step inherits from its parent (layer/scenario). (Doc example `bespoke-d2/chicken.d2` - step 3
  references "Cross road" defined in step 2.)

The distinction I had CONFLATED: scenario siblings are independent (each = base + its own changes);
step siblings accumulate (step N = step N-1 + its own changes).

Test (`d2-learning/steps-test.d2`, `scenarios-test.d2`), rendered with `--layout=elk`, labels counted
per board SVG:

```
STEPS      board 1: A      board 2: A B    board 3: A B C     <- cumulative, CONFIRMED
SCENARIOS  board s1: A B    board s2: A C                     <- s2 has NO B, base-only, CONFIRMED
```

Consequence for our animation: using `steps` is correct - the finale-first reveal depends on each
board being the previous board plus the current step's class-swaps. (It also explains the jitter law
[[d2-steps-jitter-explanation-captions-and-classswap]]: each board is laid out INDEPENDENTLY, so the
set of visible/sized elements must be identical across boards or ELK repacks -> the ghost-class trick.)

---

## Lesson 2 - Core syntax: shapes, connections, containers  [VERIFIED]
Docs: `tour/shapes.md`, `connections.md`, `containers.md`, `text.md`, `icons.md`. Evidence: `d2-learning/c1-core-syntax/`.

- **Shape catalog (23 keywords all render distinctly):** rectangle, square, page, parallelogram,
  document, cylinder, queue, package, step, callout, stored_data, person, diamond, oval, circle,
  hexagon, cloud, c4-person, text, code, class, sql_table, image. `c4-person` is hyphenated (distinct
  from `person`). `class`/`code`/`sql_table` with an EMPTY body still render their special form, NOT a
  bare rect.
- **Connection operators:** `->` (target arrow), `<-` (source arrow, genuinely reverses), `<->` (both),
  `--` (none). Chaining `a->b->c` labels each hop. Repeated identical edges are KEPT (not merged);
  address the nth with `(a -> b)[0]` (0-based) for per-edge styling.
- **Arrowheads:** `source-arrowhead`/`target-arrowhead` are special shapes (diamond, cross, cf-many,
  cf-one-required, ...), stylable via `style.filled`, can carry labels. A `source-arrowhead` on a
  one-sided `->` is SILENTLY ignored (compiles, emits nothing).
- **Containers:** `a.b.c` materializes the whole chain; `_` = parent, and `_.sibling` can reach AND
  style a sibling container from inside a child. Cross-container edges via dot-path work.
- **Text/code:** `|md ... |` markdown -> HTML `<foreignObject>`; `|<lang> ...|` code -> chroma-highlighted
  native SVG tspans; `shape: text` -> plain `<text>`; custom delimiter `` |`ts ... `| `` escapes a `|` clash.
- **Icons:** any URL or local path; local images are embedded INLINE as base64 (output self-contained).
  Two HARD compile errors (exit 1, no SVG): a missing local icon path, and `shape: image` with no `icon`.
- Keys are case-insensitive (`postgreSQL`==`postgresql` -> one node). A single hyphen `a-shape` is a
  name; only `--` (even without spaces) is a connection.

## Lesson 3 - Styling, classes, themes, sketch  [VERIFIED]
Docs: `tour/style.md`, `classes.md`, `themes.md`, `sketch.md`, `fonts.md`. Evidence: `d2-learning/c2-styling/`.

- **style.* -> SVG attrs:** `opacity`->`opacity=`, `fill`/`stroke`/`font-color`->literal hex,
  `stroke-width`->`stroke-width:`. `stroke-dash: N` -> `stroke-dasharray:N.0,<computed-gap>` (gap is NOT N).
  `shadow`->`<filter>`+`feGaussianBlur`; `fill-pattern: dots|lines`->`<pattern>` def; `double-border`->TWO
  stacked rects; `border-radius`->`rx=` (pill/999 clamps to half-height); `3d`/`multiple`->extra offset shapes.
  Text decorations -> CSS classes `text-bold`/`text-italic`/`text-underline` (combinable). Root-level
  `style.fill` paints the diagram background rect.
- **`style.animated: true` is CSS `@keyframes`, NOT SMIL** (`<animate>` count = 0). A CONNECTION gets
  `class="... animated-connection"` + `@keyframes dashdraw` (marching dashes). A NODE gets
  `class="animated-shape"` + `@keyframes shapeappear` (pulsing). [verified: both markers present in SVG]
- **Classes:** applied class names are written VERBATIM into the SVG `class` attr (after d2's per-node
  base64 id), e.g. `class="Yg== hot big"` - multiple classes compose left-to-right. **Precedence:
  node-local style > class** (whether the class is applied directly or via a `*` glob). This confirms the
  animation hide approach: the ghost CLASS renders literal `fill="transparent" stroke="transparent"`,
  and across `steps` a later board's per-node class fully REPLACES the earlier one (steps are cumulative
  but each board is laid out independently -> identical visible/sized set is what prevents repack/jitter).
- **Themes:** `vars.d2-config.theme-id: N` (or `--theme N`) swaps the palette (theme 0 blue; 200 dark
  `#1E1E2E`; 300 Terminal). System dark-mode theme set separately via `--dark-theme N`.
- **Sketch:** `--sketch`/`style.sketch` adds roughjs overlay paths (`class="sketch-overlay-*"`) + a
  hand-drawn font; additive geometry over the base shape.

## Lesson 4 - Programmability: vars, globs, spreads, imports, overrides, models  [VERIFIED]
Docs: `tour/vars.md`, `globs.md`, `imports.md`, `modular-classes.md`, `overrides.md`, `models.md`. Evidence: `d2-learning/c3-programmability/`.

- **vars:** `vars: { x: v }`, substitute `${x}` in labels AND style values; nested `${a.b}`; inner scope
  shadows outer; single-quoting `'${x}'` renders the literal.
- **vars.d2-config** (layout-engine/theme-id/sketch/pad/center) DOES take effect in-file - but **any CLI
  flag overrides it** (proven: d2-config `layout-engine:dagre` gave dagre dims with no flag, but
  `--layout=elk` won). NOTE this is the GENUINE config path; see Lesson 7 for the elk-option sub-path that
  does NOT work.
- **globs:** `*` = one level, `**` = recursive. Globs are **STICKY** - they re-apply to nodes declared
  AFTER the glob, not just existing ones. Attribute filters `&shape: person` select by attribute; `!&`
  inverts.
- **spreads/imports:** `a: @file` imports the whole file as a map into `a`; `...@file` spreads file
  contents into the current map (spread only valid inside `{}`); `...@file.sub` imports a specific
  sub-object; `...${var}` spreads a var array (into `[...]`) or map (into `{...}`). Modular-classes
  pattern: spread-import a classes file, then `node.class: [a; b]`.
- **overrides:** redeclaring merges; last explicit label wins; `x: null` deletes the shape (and its
  connections - but a separately-declared opposite endpoint SURVIVES); `x.style.attr: null` deletes just
  that attribute.
- **models (suspend/unsuspend):** define the full model once, `**: suspend` + `(** -> **)[*]: suspend` to
  hide everything, then `node: unsuspend` to reveal a subset - a pure VIEW mechanism over one model.

## Lesson 5 - Special objects: sql, uml, SEQUENCE DIAGRAMS, text, interactive  [VERIFIED]
Docs: `tour/sql-tables.md`, `uml-classes.md`, `sequence-diagrams.md`, `text.md`, `interactive.md`. Evidence: `d2-learning/c4-special-objects/`.

- **sql_table:** key=row, `: type`, `{constraint: ...}`. `primary_key`->PK, `foreign_key`->FK,
  `unique`->UNQ (unknown constraints pass through verbatim). FK edge `t1.col -> t2.col` targets the exact
  ROW **under elk or TALA** (dagre points at the table box) - a concrete reason to keep elk for ERDs.
- **uml class:** `shape: class`; key w/o `(` = field, key w/ `(` = method; visibility `+`/`-`/`#`
  (no prefix => implicit `+`; `#` must be escaped `\#` or it's a comment).
- **sequence_diagram (owner hot path - learned deeply):**
  - Actors = top-level children, laid out left->right in **declaration order** (pre-declare `a;b;c` to pin).
  - Messages = plain connections; **definition order = vertical top->bottom** (the one place declaration
    order is semantically load-bearing in D2).
  - Scope is FLAT: `alice` inside a group == top-level `alice` (unlike normal containers).
  - Spans (activation bars) = nested object on an actor; self-message `a.t -> a.t`; note = nested quoted
    label with no connections; group/fragment = named child container of messages.
  - **Layout engine is IGNORED for a sequence_diagram** - `--layout=elk` vs `dagre` produced
    BYTE-IDENTICAL geometry (dedicated internal engine). Safe to keep the repo-wide `--layout=elk` default.
  - **Sequence diagrams COMPOSE with `steps`** -> cumulative multi-board reveal (index->step2->step3, each
    adding one message): the natural way to animate a sequence one message at a time.
- **text:** markdown->foreignObject; code->chroma tspans; latex `|latex|`->MathJax SVG paths (font-size
  ignored, use `\tiny..\huge`; no linebreaks without `\displaylines`).
- **interactive:** `link:` emits real `<a href xlink:href>` (on nodes AND edges; `#`-URLs must be quoted);
  `tooltip:` emits a `<title>` child + hover marker.

## Lesson 6 - Layout: grids, dimensions, positions, engines  [VERIFIED]
Docs: `tour/grid-diagrams.md`, `dimensions.md`, `positions.md`, `layouts.md`, `elk.md`. Evidence: `d2-learning/c5-layout/`.

- **grids are engine-independent:** grid-rows/grid-columns cell placement is byte-identical under elk and
  dagre; the layout engine only affects EDGE routing, never grid cell placement.
- When only ONE of rows/cols is set, cells **expand to fill** the implied track. First-declared of
  rows/cols = fill (dominant) direction; `grid-gap`/`horizontal-gap`/`vertical-gap` (per-axis overrides
  grid-gap). Grids nest within grids.
- **Edges inside a grid are hardcoded straight center-to-center** (no path-finding, no orthogonal bends) -
  confirms [[d2-elk-layout-options-hardcoded]].
- **dimensions:** `width`/`height` honored EXACTLY on non-container shapes under BOTH engines. On
  CONTAINERS: elk honors; **dagre HARD-ERRORS** ("layout engine dagre does not support dimensions set on
  containers").
- **positions / near:** constant keywords (`near: top-center`/`bottom-center`) pin a title/legend band and
  work on all engines. `near: <object>` is **TALA-only** - a HARD compile error under elk AND dagre.
- **engines:** exactly two bundled - `dagre` (DEFAULT) and `elk`; TALA referenced but not installed here.

## Lesson 7 - The `--elk-*` flags + the broken `vars.d2-config.data` path  [VERIFIED, corrects official docs]
Docs: `tour/elk.md` (marked AI-generated), `d2 layout elk`. Evidence: `d2-learning/c5-layout/elk-*`.

- **EXACTLY 5 `--elk-*` CLI flags exist in v0.8.1** (not the ~15 the elk.md table implies). Re-verified
  this session against `d2 layout elk`:
  ```
  --elk-algorithm string            (default "layered")   e.g. radial/stress change the whole layout
  --elk-nodeNodeBetweenLayers int   (default 70)           layer gap = the flow-axis stretch lever
  --elk-padding string              (default "[top=50,left=50,bottom=50,right=50]")
  --elk-edgeNodeBetweenLayers int   (default 40)
  --elk-nodeSelfLoop int            (default 50)
  ```
  Empirically: `--elk-algorithm=radial/stress` relocates all nodes; `--elk-nodeNodeBetweenLayers` and
  `--elk-padding` stretch one axis. Any other `--elk-*` name is rejected ("unknown flag").
- **CORRECTION of the elk.md doc:** its instruction to set `elk-algorithm`/`elk-nodeNode`/etc. inside
  `vars: { d2-config: { data: {...} } }` is **SILENTLY IGNORED** in v0.8.1 (byte-identical to default
  layout). elk tuning is CLI-flag-only, limited to the 5 flags above. `elk.aspectRatio` is wired in
  NOWHERE (not a flag, not author-settable) - confirms the standing finding.
- **Aspect-ratio levers that actually work:** `direction:` (the only author-set elk knob), the root
  `grid-rows:1` + per-column `grid-columns:1` macro for a landscape/column layout, grid counts+gaps, and
  the CLI `--elk-nodeNodeBetweenLayers`/`--elk-padding` axis stretch.

## Lesson 8 - Composition export, animated-SVG mechanism, API, legend, fmt  [VERIFIED]
Docs: `tour/composition.md`, `linking.md`, `composition-formats.md`, `exports.md`, `api.md`, `legend.md`, `auto-formatter.md`. Evidence: `d2-learning/c6-composition-export/`.

- **Multi-board export to a plain `.svg` path strips the extension and makes a DIRECTORY** mirroring the
  board tree: `out/index.svg`, `out/layers/<name>/index.svg`, `out/scenarios/<name>.svg`,
  `out/steps/<name>.svg`.
- **Linking** (`link: layers.x`, `_` = parent BOARD) works in both export forms: directory export rewrites
  links to relative file paths (`../../index.svg` for `_._`); animated SVG emits board-path hrefs.
- **Animated-SVG mechanism (`--animate-interval=<ms>`):** ONE file, all N boards embedded as sibling
  `<svg>`s; gated by CSS `@keyframes d2Transition-<hash>-<i>`, NOT display:none, NOT SMIL. `interval` is
  **per-board dwell**; total loop = interval x N. Each board i is `opacity:1` only in its `[i/N,(i+1)/N]`
  window (re-verified: `d2Transition-...-0 5000ms infinite` for 5 boards @ 1000ms).
- **Export matrix / Chromium:** SVG + TXT(ASCII) render NATIVELY (no deps; ASCII needs elk/TALA, has
  `--ascii-mode=standard|extended`). PNG/PDF/PPTX/GIF all need a headless Chromium -> first use prompts to
  auto-install; non-interactively it reads EOF and fails/"hangs". PDF/PPTX are multi-board-aware
  (page/slide per board) but PDF has NO animation. Env mirrors of flags: `D2_ANIMATE_INTERVAL`,
  `D2_ASCII_MODE`, `D2_STDOUT_FORMAT`.
- **D2 Oracle API** = a Go package `d2/d2oracle` (programmatic AST editing: Create/Set/Delete/Rename/Move,
  all PURE - return a new graph), NOT a CLI. `boardPath []string` targets a board (nil = root).
- **Legend** = the reserved var `vars: { d2-legend: { ... } }` holding sample shapes/edges -> a titled
  "Legend" panel (dedicated mechanism, not a `near:`-placed box); `style.opacity: 0` drops a shape to show
  only its connection.
- **`d2 fmt file.d2`** normalizes in place (brace spacing, collapses `---->` to `->`, indentation).

## Lesson 9 - Custom fonts [VERIFIED, corrects docs]
Docs: `tour/fonts.md`. Evidence: `d2-learning/c7-fonts/`.

- **Mechanism is CLI flags ONLY; there is NO `vars: { d2-config: {...} }` key for fonts.** `d2 --help`
  confirms exactly 8: `--font-regular/-italic/-bold/-semibold` (replace Source Sans Pro) +
  `--font-mono/-mono-bold/-mono-italic/-mono-semibold` (replace Source Code Pro). Each has an env-var
  form (`$D2_FONT_REGULAR`, etc.). No sketch-font flag exists despite the doc's "Sketch font" section.
- **Input MUST be `.ttf`; `.woff`/`.otf` are rejected by a hard extension check.** `--font-regular=x.woff`
  -> `err: ... expected .ttf file but x.woff has extension .woff`. **Doc correction:** `.woff` is NOT
  accepted - only `.ttf`. Evidence: `c7-fonts/bogus.woff` (no SVG produced).
- **The custom font IS genuinely embedded** as base64 inside an SVG `<style>` `@font-face`
  (`font-family:d2-<hash>-font-<style>;src:url("data:application/font-woff;base64,...")`), text uses it
  via CSS classes `.text-bold/.text-italic/.text-mono`. d2 **converts the supplied TTF to WOFF at embed
  time** (source magic `\x00\x01\x00\x00` -> embedded `wOFF`). Evidence: `c7-fonts/{default,custom,md-*}.svg`.
- **Custom font swaps exactly the targeted style; unsupplied styles keep the built-in default** (verified
  by byte-identical `font-semibold` payload when only `--font-regular` supplied). `--font-regular` affects
  only genuinely regular-weight body text - **node/shape labels render BOLD and are untouched by it** (a
  labels-only diagram is byte-identical with vs without `--font-regular`). Evidence: `c7-fonts/reg-*.svg`.
- **The `@font-face` set emitted is diagram-content-driven, not fixed** (bold+italic -> {bold,italic,mono};
  markdown body -> {regular,semibold}; plain labels -> {bold} only). The `d2-<digits>` family id is a
  content hash - a quick diff signal. Per-font load logs to stderr: `info: font <name> loaded`.

## Lesson 10 - Interactive: tooltips + links [VERIFIED, corrects docs]
Docs: `tour/interactive.md`, `tour/linking.md`. Evidence: `d2-learning/c8-interactive/`.

- **Tooltip = plain SVG `<title>` element, no `<a>`, no JS** (`x: {tooltip: ...}` -> `<g class="appendix-icon"><title>...</title>`
  inside the shape `<g>`). The hover-icon markup ships in the SVG, not only on PNG/PDF export as the doc
  implies. Multiline via `\n`. Evidence: `c8-interactive/a-tooltip.svg`.
- **External `link:` = real `<a>` carrying BOTH `href` and `xlink:href`, with NO `target`** -> clicks
  navigate in the SAME tab (browser default). Works on shapes AND edges. A `#` fragment survives only if
  the URL is QUOTED (unquoted `#` = comment). Tooltip + link coexist (anchor wraps the shape, `<title>`
  nested inside). Evidence: `c8-interactive/b-extlink.svg`, `d-tooltip-plus-link.svg`.
- **Any internal (`link: layers.x`) link FORCES directory output, overriding a `.svg` filename arg** (one
  "success" line per board). So single-vs-directory is driven by presence of internal links, not the
  output extension. A purely-external-link file stays a single SVG. Evidence: `c8-interactive/c-boardlink/`.
- **Directory export rewrites internal board links to RELATIVE FILE paths** mirroring the board tree
  (`layers.cat` -> `href="cat.svg"`; nested tree -> real dirs). **`_` deep cases:** `_` = parent BOARD;
  `rivendell.home.link: _` -> `../index.svg`; `moria.home.link: _._` (two up) also -> `../index.svg` (climbs
  moria->rivendell->root, resolving to root index). Evidence: `c8-interactive/e-lotr-parent/`.
- **Animated multi-board (`--animate-interval`) stays ONE `.svg` and rewrites internal links to dotted
  board-path IDs** (`href="root.layers.rivendell"`), all boards embedded, navigation via CSS keyframes /
  `:target` - there is NO `<script>`. So: external links render identically in both modes; internal links
  diverge (directory => relative `*.svg` files; animated => dotted `root.layers.*` ids in one file). The
  `linking.md` "navigation bar / backlinks" refers to docs-site PDF chrome, not emitted SVG classes.
  Evidence: `c8-interactive/e-lotr-anim.svg`.

## Lesson 11 - Examples gallery + Extensions + TALA [VERIFIED / doc-only where noted]
Docs: `examples/{overview,dagre,elk,tala}.md`, `tour/{extensions,tala}.md`. Evidence: `d2-learning/c9-gallery/`.

- **Gallery (hands-on, 3 rendered):** the `examples/*.md` pages are autogenerated single-file showcases
  carrying the `.d2` inline as a JSON-escaped `code:` string (the SAME diagram set re-laid per engine).
  The corpus `examples-d2/` (212 `d2/` + 23 `bespoke-d2/`) holds the DOC-SNIPPET sources, not the gallery
  full-diagrams. Three feature-distinct cribs rendered valid:
  * `golang-queue.d2` - `classes:{}` block + multi-class `class: [base; person; multiple]`, `style.multiple`,
    `shape: person/cylinder`, **remote `icon:` URLs** (fetched + embedded as `<image>`), per-container
    `direction`, `style.animated`. Best crib for class-based style reuse + icons.
  * `terraform-resources.d2` - `grid-columns`, **undirected `--` edges**, **glob edge selectors**
    `(job -- *)[*].style...`, wildcard property sets `*.style...`, `|md` title `{near: top-center}`,
    `{tooltip:}`, `fill-pattern: dots`, dashed edges. Best crib for ERD/resource maps + bulk edge styling.
  * `c4-model.d2` - `shape: c4-person`, multiple `|md|` bodies (rendered as `foreignObject`),
    `label.near`, `vars.d2-config.theme-id`, nested containers. Best crib for C4 + markdown-in-shape.
- **Extensions [DOC-ONLY - editor tooling, not language]:** official Terrastruct VSCode/Vim/Obsidian
  plugins (per-feature detail defers to per-tool sub-pages); ~35 community items (tree-sitter grammars,
  Emacs `d2-mode`, Zed, static-site plugins Goldmark/MkDocs/MdBook/remark/Hexo/Pandoc, DB->D2 importers,
  language SDKs py-d2/d2lang-js/-cs, `d2-live` image service). Editor UX (preview/highlight/format) lives
  in these plugins, independent of the CLI/language. Nothing to render.
- **TALA [DOC-ONLY / NOT INSTALLED]:** `which tala` = not found -> cannot render under tala on this host.
  TALA is Terrastruct's proprietary layout engine; claims over dagre/elk: general orthogonal (non-
  hierarchical) layout, **TALA-only `top`/`left` absolute-position locks**, symmetry preference, first-class
  containers, per-container direction, **object-valued `near: <object>`** (confirmed TALA-only; keyword
  `near: top-center` works everywhere), sql_table row-exact routing, dynamic label placement, TALA-routed
  grid-cell connections. Documented con: non-determinism (a small label change can cascade the whole
  layout). The gallery `tala.md` sources are the same set re-laid (several even set `layout-engine: elk`),
  so only the `top`/`left` locks and object-valued `near:` are genuinely TALA-exclusive syntax.

---

## Remaining surface to work through (next sessions)
The full feature surface is now covered hands-on (Lessons 1-11): core language, layout, styling,
composition, special objects, fonts, interactive/linking, and the examples gallery. The only items NOT
exercised with a live render are intrinsically un-renderable on this host and are recorded doc-only:
the **Extensions** editor plugins (tooling, not the d2 language) and the **TALA** engine (proprietary,
not installed - `which tala` = not found; its `top`/`left` locks and object-valued `near:` are the only
TALA-exclusive syntax, noted in Lesson 11). If TALA is ever installed, re-run the loop on its positioning
features. The interpretive `d2-animator` SKILL.md rewrite remains DEFERRED per owner (owner experiments
with the nvim live-preview first); the OWNER places this corpus + learning log into the skill
`references/` via the nixcfg-d2 session / PR #40 (nixcfg is user-owned - do NOT double-edit).
