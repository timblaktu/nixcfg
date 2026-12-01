---
name: d2-animator
description: Generates, refactors, and compiles progressive, multi-step technical architecture diagrams and animations using the D2 declarative diagramming language. Use whenever the user asks to create, animate, step through, or visualize a system workflow, architecture diagram, or `.d2` file.
---

# D2 Progressive-Animation Skill

You are an expert systems architect and D2 diagramming specialist. Your core job is to build
**jitter-free progressive storytelling animations**: establish the complete end-state ("finale")
first, then reveal and highlight components step-by-step with D2's native `steps` boards.

This skill has two parts. **Part A is the workflow** - read it top to bottom to build a correct
animation on the first try. **Part B is a thin reference** - a one-line-per-row map of D2's wider
feature surface with pointers to the real sources, for the occasional lookup.

> Living document. Everything here is grounded in (a) the D2 engine sources we actually run
> (`d2 v0.8.1`, cloned at `~/src/d2` + `~/src/elk-go`) and `d2 --help`, and (b) a hands-on
> read->test->render->inspect learning pass over the FULL d2 feature surface - the verified findings
> and their evidence live in this skill's `references/` corpus (see the Part B pointers). Treat this
> skill as a thin workflow + a router INTO that corpus, not a prose substitute for it. Its judgement
> calls (ELK-default, class-swap hiding) are the current best call, not dogma.

---

# PART A - THE ANIMATION WORKFLOW

## A1. Mental model: how a `.d2` file becomes a diagram

```
.d2 text
  │  (1) COMPILE  - parse into a graph of objects + edges + containers + your `direction:`
  ▼
graph
  │  (2) LAYOUT   - ONE engine assigns x/y + edge routes. Done PER BOARD, INDEPENDENTLY.
  ▼
  ├─ dagre  (default)
  ├─ elk    (--layout=elk)   ◄── prefer this for nested/container-heavy posters
  └─ grid   (a layout MACRO, not an engine: triggered by grid-rows/grid-columns on a container)
  │  (3) RENDER  - draw shapes + routed lines into SVG/PNG/GIF/...
  ▼
output
```

- Two bundled selectable engines only: `dagre` (default) and `elk`. **TALA is proprietary and is NOT
  installed here** (`which tala` = not found) - do not instruct a user to `--layout=tala`. The only
  genuinely TALA-exclusive syntax is absolute `top`/`left` position locks and object-valued
  `near: <object>` (both HARD-ERROR under elk/dagre); keyword `near: top-center` works everywhere.
- Your `.d2` file influences exactly ONE ELK setting - overall `direction:` (up/down/left/right).
  Everything else ELK does is hardcoded in D2's Go (see Part B and `[[d2-elk-layout-options-hardcoded]]`).

## A2. Pick the right board type, and how animation is packaged

D2 has THREE board-composition keywords. All inherit the parent board's objects/edges; a board may
add or modify objects within its scope.

| keyword | meaning | use for animation? |
|---|---|---|
| `layers` | independent overlays / depth levels, navigated by link | no (not sequential) |
| `scenarios` | alternative "what-if" states sharing a base | no (not sequential) |
| `steps` | an ORDERED sequence; step-N inherits step-(N-1) cumulatively | **YES - this is the progressive one** |

`--animate-interval=<ms>` packages multiple boards into ONE animated file, cycling in the order
**root -> layers -> scenarios -> steps**. Only **SVG and GIF animate**; PNG/PDF/PPTX are static
(PDF = one board per page, PPTX = one board per slide, PNG = the targeted board only). `--target`
selects which board(s) render (`--target=''` = root only; `--target='steps.x.*'` = that step + children;
default `*` = everything).

## A3. The jitter law (the single most important fact in this skill)

> **D2 lays out every board INDEPENDENTLY.** `d2 v0.8.1`'s `compile()` (`~/src/d2/d2lib/d2.go`)
> recurses per board; there is NO cross-board position pinning. Verified in source AND by bisection.
> Therefore a non-sliding animation requires **every board to present an IDENTICAL layout graph.**
> If any board's footprint differs, the whole diagram shifts/resizes between frames.

**The #1 jitter villain is variable-size ON-CANVAS content** - and the classic trap is a per-step
`explanation: |md ... |` caption. D2 renders it as an on-canvas text block of varying size, which
changes the bounding box and slides everything (we watched a viewBox drift 3991 -> 5145 px and a node
jump ~870 px; stripping the captions locked every board to an identical layout). See
`[[d2-steps-jitter-explanation-captions-and-classswap]]`.

**Do this instead:**

1. **Hide/reveal via a transparent `ghost` CLASS swap** (preferred over opacity). A class with
   `fill`, `stroke`, and `font-color` set to `transparent` keeps the box fully sized AND routed - the
   slot is reserved, so ELK's graph is byte-identical across boards. Reveal = swap the real class
   back in the step. (`style.opacity: 0` is ALSO layout-safe - it keeps the box - and is a fine
   simpler fallback; class-swap just reads cleaner and avoids mixing hidden/shown opacity state.)
   ```d2
   classes: {
     ghost:     { style: { fill: transparent; stroke: transparent; font-color: transparent } }
     ghostedge: { style: { stroke: transparent } }
     core:      { style: { fill: "#dbe9ff"; stroke: "#2b6cb0" } }   # the "real" look
   }
   svc: Service { class: ghost }          # declared in the finale, hidden at start
   steps: {
     step-1: { svc.class: core }          # revealed by swapping the real class in
   }
   ```
2. **Keep narration OFF-canvas** - as `# NARR:` comments in the `.d2` and/or in the companion
   presenter doc. Do NOT render `explanation:` blocks in a jitter-sensitive animation. (If on-canvas
   captions are genuinely required for a no-presenter video, you must pad EVERY caption to an equal
   size - an explicit, costed exception, not the default.)
3. **Never vary a footprint-changing property between boards.** The footprint movers are: variable
   on-canvas content (md/text/code/latex blocks - the big one), `sql_table`/`class` field counts,
   grid cell counts, and `style.stroke-width` / `style.3d` / `style.multiple`. Everything else is
   cosmetic and safe to toggle per step (see the A7 table).

## A4. Landscape layout (fit a slide / monitor)

> SOURCE-GROUNDED: `~/src/d2/d2layouts/d2elklayout/layout.go`, `d2grid/layout.go`, `d2layouts.go`,
> `~/src/elk-go`. The grid-vs-ELK tradeoff is STRUCTURAL, not a hidden knob. There is no manual x/y;
> `elk.aspectRatio` is not wired into D2 at all; `vars.d2-config` has no `elk.*` passthrough.

**DEFAULT: pure ELK, `direction: right`, NO grid.** The layered engine places each edge's target one
column to the right and stacks same-layer siblings vertically, so a left-to-right dependency chain
goes WIDE on its own and **every edge routes ORTHOGONALLY** (clean right-angles, incl. long
cross-column runs). Empirically a container-heavy poster reaches aspect ~2.3 this way.
Myth-buster: "ELK staircases nested containers into portrait" is an artifact of mixing a root `grid`
with ELK, NOT inherent to ELK.

```d2
direction: right                 # the ONLY ELK knob the .d2 controls
colA: Sources    { ... }         # no grid - let ELK arrange + route orthogonally
colB: Pipeline   { a -> b -> c } # internal edges get clean ELK orthogonal routing
colC: Registry   { ... }
colD: Validation { ... }
colA -> colB -> colC -> colD     # keep every structural edge flowing the SAME direction
```
- A backward edge creates a layer cycle ELK resolves by growing HEIGHT - keep edges rightward.
- `forceNodeModelOrder` is on, so declare siblings in the rank order you want.
- Edgeless "bags" of nodes stack vertically in one layer; fine for a wide poster.

**ALTERNATIVE: grid-dominant hybrid.** Use ONLY when you must DICTATE exact column order/count and
can accept straight edges. Root `grid-rows: 1` forces top-level containers into one horizontal row in
source order; containers WITHOUT a grid directive are still laid out by ELK (nest ELK inside a grid
cell for orthogonal routing where it matters).
```d2
direction: right
grid-rows: 1                     # macro: top-level containers in ONE row, dictated order
colA: Sources  { grid-columns: 1; ... }
colB: Pipeline { a -> b -> c }   # no grid here -> ELK routes orthogonally
colA -> colB                     # NOTE: top-level grid-crossing edges draw STRAIGHT center-to-center
```
Cost (unavoidable): every grid-crossing edge is a straight center-to-center line (`d2grid/layout.go:155`).
Mitigate with short adjacent-column hops; drop long diagonals. This is why we default to pure ELK.

**Reserved keywords - never use as an object id** (`naming a node "left" fails`): `left`, `right`,
`top`, `bottom`, `width`, `height`, `grid-rows`, `grid-columns`, `grid-gap`, `direction`, `near`,
`style`, `shape`, `label`, `icon`, `class`, `layers`, `steps`, `scenarios`, `vars`, `classes`. Rename
(`leftcol`, `srcs`, ...).

## A5. Finale-first authoring recipe

1. Declare the COMPLETE end-state at the root: every container, node, and edge that will ever appear.
   This locks the bounding boxes up front.
2. Give every element that appears LATER the `ghost`/`ghostedge` class (A3) so it is sized but hidden.
3. In `steps`, reveal chronologically by swapping the real class back; add/activate edges in the step
   where the interaction happens. Highlight the active edge with `style.animated: true` and turn the
   previous one off by index.

```d2
steps: {
  step-1: {
    gateway.class: edgeReal
    client -> gateway: 1. request { style.animated: true }
  }
  step-2: {
    (client -> gateway)[0].style.animated: false   # stop pulsing the prior edge (index rule)
    auth.class: svcReal
    gateway -> auth: 2. verify { style.animated: true }
  }
}
```
**Edge indexing rule:** to modify an edge created earlier, reference it by index:
`(source -> target)[0].style.animated: false`.

## A6. Build + self-review loop (never stop at "it compiled")

**While hand-editing, use the live browser preview** (high-fidelity: themes, fonts, sketch,
`style.animated`, and multi-board `--animate-interval` all render exactly only in the browser):
```bash
# WSL -> Windows browser live reload. Opens a server; edit + save = live refresh.
d2 --watch --layout=elk --theme 200 --pad 40 file.d2 file.svg
```
A full Neovim-driven setup for this loop (auto-start/stop watch, open Edge/Firefox via WSL interop,
per-buffer ports) is specced in the live-preview report (see Part B pointers) - prefer it for
interactive style-tuning. Keep the watch's render flags in sync with the headless flags below so the
preview matches the final artifact.

**Headless validation (run before declaring done):**
1. `which d2 && d2 --version` (if not yet checked). Install hint: `curl -fsSL https://d2lang.com/install.sh | sh -s --`.
2. `d2 fmt file.d2`
3. Compile the deliverable:
   - animated SVG (default): `d2 --layout=elk --animate-interval=1500 file.d2 file.svg`
   - GIF: same flags, `file.gif` · PPTX (one board/slide): `d2 --layout=elk file.d2 file.pptx` · PDF: `... file.pdf`
   - **SVG + TXT(ASCII) render NATIVELY (instant, no deps). PNG/GIF/PDF/PPTX need a headless
     Chromium** - first use PROMPTS to auto-install it (`... needs to install Chromium ... Continue?
     (y/N)`); in a non-interactive shell it reads EOF and FAILS (looks like a hang, isn't). Answer `y`
     once interactively or pre-provision Chromium. This is WHY the animation pipeline ships SVG - and
     why step 5 rasterizes the SVG with ImageMagick (no Chromium) rather than exporting PNG direct.
   - **A multi-board file exported to a plain `file.svg` makes a DIRECTORY** (`file/1.svg`, `index.svg`,
     ...), NOT one file. For a single animated file you MUST pass `--animate-interval` (interval = each
     board's dwell; total loop = interval x N boards). ANY internal `link: layers.x` ALSO forces the
     directory form regardless of the output extension.
4. On non-zero exit, read the line/col error; fix (common: unquoted special chars in labels, a missing
   `[0]` edge index, mismatched nesting, a reserved-keyword id); re-run until exit 0.
5. **Rasterize + LOOK.** Compiling clean does not mean the layout is right.
   ```bash
   magick -density 110 -background white file.svg file.png
   identify -format 'render: %wx%h  aspect(w/h)=%[fx:w/h]\n' file.png
   ```
   Landscape target: aspect > ~1.3. If < 1 it went portrait -> revisit A4 (confirm `direction: right`,
   no stray root grid, all edges rightward).
6. **Diff vs the previous iteration** (quantify the ACTUAL visual change; don't oversell a no-op):
   ```bash
   cp file.png file.prev.png            # before recompiling
   # ...edit + recompile + rasterize file.png...
   magick compare -metric AE file.prev.png file.png file.diff.png   # AE = differing-pixel count
   ```
   Keep numbered source snapshots (`file.vN.d2`) so the `.d2` itself stays diffable.
7. **For an animation specifically:** render every step board and confirm they share one viewBox /
   node positions (zero jitter). If they drift, re-read A3 - it is almost always on-canvas content.

## A7. Safe to vary per step? (quick decision table)

| property / change | safe to change per step? | why |
|---|---|---|
| `style.fill`, `style.stroke` (colour), `style.font-color`, `style.stroke-dash` | YES | cosmetic, no box change |
| `style.opacity` | YES | CSS cosmetic; box reserved |
| `style.animated` | YES | render-only pulse |
| `style.shadow`, `style.border-radius`, `style.fill-pattern` | YES | filter/clip, no box change |
| class swap between two classes of EQUAL geometry | YES | the recommended hide/reveal |
| adding/activating an EDGE declared in the finale | YES | edge was in the layout graph |
| `style.stroke-width` | NO | expands bounding box (`strokeWidth/2`) |
| `style.3d` (+15px), `style.multiple` (+10px) | NO | explicit box offsets |
| changing md/text/code/latex block CONTENT or size | NO | the #1 jitter villain |
| changing `sql_table` / `class` field count, or grid cell count | NO | reflows the box |
| adding a NODE not present in the finale | NO | changes the layout graph |

## A8. Whitespace discipline - the content MUST fill the frame (crop if it doesn't)

A d2 / ELK layout that leaves large empty bands around (or inside) the drawn content renders
everything small and the text tiny - fatal for a diagram shown on a screen, in a slideshow, or
as an animation. Treat wasted space as a defect, not a cosmetic nit: if the same picture were
cropped to its content it would be MUCH clearer (zoomed in, text large).

Two rules, in order:

1. **Prefer a DENSE layout.** Do not accept a sparse result. Minimize reserved empty slots -
   e.g. `ghost`-class elements that hold space for a later animation step still inflate EVERY
   board's bounds; a big container whose children only fill its top-left wastes the rest.
   Tighten nesting and keep the finale's content filling its bounding box. Goal: content bbox
   approximately equals the viewBox, so little or no cropping is needed.

2. **Always crop the OUTPUT SVG tight to its content as a final step.** d2/ELK will not always
   give you a dense layout and you cannot fully control spacing from the `.d2`. A tight crop
   zooms the content to fill the frame, so the same text renders far larger.

### How to crop (the viewBox technique)

d2 emits an OUTER `<svg viewBox="0 0 W H">` and an INNER `<svg viewBox="-X -Y W H">`. Rewrite
ONLY the outer viewBox - match `viewBox="0 0 ..."`, since the inner one starts negative and must
not be touched - to window just the content box plus a small pad. Get the content box from
`magick -trim`:

```bash
box=$(magick board.svg -background white -trim -format '%@' info:)   # -> WxH+X+Y
# new outer viewBox = "X-pad  Y-pad  W+2pad  H+2pad"   (pad ~ 28)
# sed/py: replace the FIRST  viewBox="0 0 \d+ \d+"  with the new box
```

- **Slideshow / per-frame stills:** crop EACH frame to its OWN content, origin-anchored (keep the
  top-left at 0,0) so shared elements do not jump between slides - the view simply "zooms out" as
  later beats add content.
- **One animated SVG (single shared viewport):** crop to the DENSEST frame's box (the finale /
  all-revealed board), so every beat fits one window with no jitter. A single animated SVG cannot
  have a different viewBox per board, so per-frame cropping there is not possible - use the HTML
  slideshow (per-frame crop) when you want every beat individually maximised.

### Keyboard-driven slideshow from the per-frame SVGs

For a presentation you can step through with the keyboard, embed the per-frame-cropped SVGs as
isolated data-URI `<img>` elements in one self-contained HTML file (isolation avoids ID collisions
between multiple d2 SVGs and preserves each board's `style.animated` edge motion). Bind arrows +
`h`/`l` (+ Space, Home/End, `f` fullscreen). A reference crop script (`-trim` -> outer-viewBox
rewrite) and an HTML slideshow generator live in the authoring project's notes; both are short
enough to re-derive from the viewBox technique above.

---

# PART B - REFERENCE (one-line map + pointers)

Lookups you occasionally need. For depth, read the real sources (pointers at the end), not training
recall.

**Engines / layout**
- `--layout=dagre` (default, simple DAGs) · `--layout=elk` (nested/containers - prefer) · grid = macro.
- Grid keywords: `grid-rows`, `grid-columns`, `grid-gap`, `vertical-gap`, `horizontal-gap`.

**Shapes** (`~/src/d2/lib/shape/shape.go`) - rectangle, square, circle, oval, diamond, hexagon,
cloud, cylinder, queue, package, step, page, document, parallelogram, callout, person, c4-person.
Structured / variable-footprint (A3 jitter risk): `sql_table` (fields+constraints), `class`
(members+visibility), `code`/`|lang|`, `text`, `md`/`markdown`, `latex`, `image` (via `icon`),
`sequence_diagram`.

**Connections** - `->` `<-` `<->`; chain `a -> b -> c`; label `a -> b: text`; reference existing by
index `(a -> b)[0]`. Arrowheads via `source-arrowhead`/`target-arrowhead` `.shape`: `arrow`,
`triangle`, `diamond`/`filled-diamond`, `circle`/`filled-circle`, `cross`, `box`, `cf-one`,
`cf-many`, `cf-one-required`, `cf-many-required`. Glob edges: `(** -> **)[*]`.

**Containers / positioning** - nest with `{ }`, child access `parent.child`; `_` = parent,
`_.sibling` reaches/styles a sibling from inside a child. `near:` cardinal values
`top-left|top-center|top-right|center-left|center-right|bottom-left|bottom-center|bottom-right` (+
`outside-*`) for legends/floating labels - these work on ALL engines. Object-valued `near: <object>`
is TALA-only (HARD-ERRORS under elk/dagre).

**Classes & style** - define under `classes:`, apply `class: foo` or `class: [a; b]` (later wins).
`style.*`: fill, stroke, stroke-width*, stroke-dash, opacity, font, font-size, font-color, bold,
italic, underline, border-radius, shadow, 3d*, multiple*, double-border, fill-pattern, animated
(`*` = changes layout footprint - see A7).

**vars / d2-config** - `vars: { name: "x" }` then `${name}`; spread `...@file`. `vars.d2-config`
allowlist ONLY: `layout-engine`, `theme-id`, `dark-theme-id`, `pad`, `sketch`, `center`,
`theme-overrides`, `dark-theme-overrides`, `data`. **No `elk.*` passthrough exists.**

**Theming / sketch** - `--theme <id>` / `--dark-theme <id>` (notable: 0 NeutralDefault, 3 CoolClassics,
4 MixedBerryBlue, 8 VanillaNitroCola, 104 generic, 200/201 dark, 300 Terminal). `--sketch` / `style`
hand-drawn mode. Theme colour override codes: N1-N7 (neutrals), B1-B6 (brand), AA/AB.

**Icons / tooltips / links** (verified hands-on) - `obj.icon: <url>` (remote URLs fetched + embedded
as `<image>`; local paths base64-inlined - a missing local path HARD-ERRORS). `obj.tooltip: text`
emits a plain SVG `<title>` + hover icon IN the SVG (not PNG-only as the docs imply); multiline via
`\n`. `obj.link: <url>` emits a real `<a href+xlink:href>` with NO `target` (same-tab) on shapes AND
edges; a `#` fragment survives ONLY if the URL is quoted (unquoted `#` = comment). An INTERNAL
`link: layers.x` FORCES directory output (see A6); animated mode instead keeps one SVG and rewrites
internal links to dotted `root.layers.*` ids (CSS/`:target`, no `<script>`). `--force-appendix` adds
the tooltip/link appendix to SVG too.

**Fonts** (verified hands-on - corrects the docs) - CLI flags ONLY, exactly 8:
`--font-regular|-italic|-bold|-semibold` (replace Source Sans Pro) +
`--font-mono|-mono-bold|-mono-italic|-mono-semibold` (replace Source Code Pro); each has a
`$D2_FONT_*` env form. **There is NO `vars.d2-config` font key.** Input MUST be `.ttf` - `.woff`/`.otf`
are hard-rejected by an extension check; d2 converts the TTF to WOFF and embeds it base64 as an
`@font-face`. `--font-regular` swaps ONLY regular-weight body text - **node/shape labels render BOLD
and are untouched by it** (use `--font-bold` for those). In-language `style.font: mono|serif|sans-serif`.

**CLI flags** - `--animate-interval`, `--target`, `--layout`, `--theme`/`--dark-theme`, `--pad`,
`--scale`, `--center`, `--sketch`, `--salt` (unique IDs for multiple SVGs in one HTML), `--no-xml-tag`
(HTML embedding), `--bundle`, `--force-appendix`, `--stdout-format`, `--watch`/`--host`/`--port`/`--browser`
(`--browser 0` = open none), `--img-cache`. Hidden ELK spacing flags (`~/src/d2/d2plugin/plugin_elk.go`):
`--elk-algorithm`, `--elk-nodeNodeBetweenLayers`, `--elk-padding`, `--elk-edgeNodeBetweenLayers`,
`--elk-nodeSelfLoop` (spacing only - NOT routing or aspect).

**Export-format animation matrix** - SVG ✅ animate · GIF ✅ animate · PNG ❌ static (target board
only) · PDF ❌ (one board/page) · PPTX ❌ (one board/slide) · txt/ascii ❌ (ELK/TALA only, topology
not style). Animated SVG/GIF needs multiple boards (`steps`/`scenarios`/`layers`). **SVG + TXT render
natively; PNG/GIF/PDF/PPTX need a headless Chromium (first-use auto-install prompt - see A6).**

**Subcommands** - `d2 fmt` · `d2 validate` · `d2 layout [name]` · `d2 play` · `d2 themes`.

**Pointers (read these for depth - the bundled corpus FIRST)**
- **`references/` (this skill's bundled doc-server - use it before web or recall):**
  - `references/INDEX.md` - a feature->file router mirroring the d2 docs sidebar. START HERE to find
    the page for any feature.
  - `references/tour/` - ALL 61 d2 tour pages (the complete language/layout/styling/composition docs,
    offline) + `references/examples/` showcase pages.
  - `references/examples-d2/` - 235 canonical worked `.d2` sources (212 `d2/` snippets + 23
    `bespoke-d2/` full diagrams) to crib from. Feature-distinct starting cribs: `golang-queue.d2`
    (class reuse + remote icons + `style.multiple`), `terraform-resources.d2` (glob edge selectors
    `(job -- *)[*]`, undirected edges, grid-columns), `c4-model.d2` (`shape: c4-person`, md-in-shape).
  - `references/cheat_sheet.pdf` - the one-page syntax reference.
  - `references/d2-learning-log.md` - the verified hands-on findings (Lessons 1-11) these rules
    distill, each with evidence. Includes a DEEP `sequence_diagram` pass (layout engine IGNORED;
    composes with `steps` for one-message-at-a-time reveal) - read it before building a sequence
    animation (owner's intended future hot path).
- External docs: https://d2lang.com/tour · composition/animation:
  https://d2lang.com/tour/composition-formats + https://d2lang.com/blog/animation
- Engine source clones: `~/src/d2` (v0.8.1) + `~/src/elk-go`. CLI: `d2 --help`, `d2 layout elk`.
- Cross-session hard facts: `[[d2-elk-layout-options-hardcoded]]`,
  `[[d2-steps-jitter-explanation-captions-and-classswap]]`,
  `[[d2-complete-doc-corpus-and-doc-server-skill]]`.
- Live-preview loop (Neovim + WSL + browser, `d2 --watch`): the live-preview report (backlog Phase-1
  tooling) - path recorded in the owning project's session notes.

---

# PART C - REFACTORING AN EXISTING ANIMATION

When asked to modify a workflow (e.g. "insert a Redis cache before the DB in step 3"):
1. Add the new node to the FINALE (root) with the `ghost` class so the engine recomputes clean
   spacing for the whole animation.
2. Swap it to its real class in the requested step; wire its edges (declared in the finale, activated
   in-step).
3. Re-run A6 (fmt -> compile -> rasterize -> jitter check -> diff vs prior).
