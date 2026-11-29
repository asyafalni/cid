# cid dashboard — product spec

**cid · Controlled Iterative Datasets**

The cid dashboard is the web face of cid: browse any dataset, see exactly what is in a
release, compare releases, check quality, and get the data. It must be a better
experience than Hugging Face dataset pages for the people who use our datasets.

Read with `CLAUDE.md` (rules, architecture, invariants). This file is the scope: the
principles and design language are the bar, the page sections are the spec, and each
section says what is built and what is not yet. "Owner" on any page means the GitLab
**Maintainer** role (see `docs/access.md`); "version" means a release or commit, as
shown in the release tape.

Keep cid's core idea visible in the product: **DVC lives inside git; git lives inside
cid.** The dashboard is where datasets live; each dataset's git repository is an
automatic, readable record of its releases, and every dataset page links to it with
"view in git".

**The dashboard is view-only.** It changes no data. Stars are per-person bookmarks, not
data, and a person's SSH keys and tokens are their own identity, not data (invariant
17). Editing the dataset card and making releases from the dashboard are parked
decisions: the server has `GET`/`PUT …/-/card` (owners only for `PUT`), but the
dashboard has no UI for it.

## Status at a glance

**Built:** sign-in (GitLab OAuth or the server token); Datasets home (rows, search,
filters, stars, recently viewed); the dataset page with five tabs (Overview, Browse,
Releases, Files, Activity) and the release tape; the auto card's counts, class table
and split sizes; "Use this dataset" (formats `files`, `jsonl`, `yolo`; split/class
subset; exact size; Python snippet); Browse gallery and table, virtualised, with
path/split/class/type filters in the URL, SVG overlays for box, polygon and points,
masks painted to a canvas, the item drawer with history, table statistics, text,
audio and video; Compare (totals, change list, visual before/after, row-level table
diff); Files tab (folder tree, sizes, download); Activity (owners only); restricted
blur and logged reveal; your SSH keys and personal tokens; the preview worker (ffmpeg
only).

**Not built yet** (the spec below says so where it applies): the Validator's tiles (the
Health tab's own checks, and each card's marks, are built); card completeness; charts and
gauges; semantic search.

**Parked, needs a decision first:** editing the card and making releases from the
dashboard.

---

## 1. What we learned from existing tools

### Hugging Face dataset pages (the bar to beat)

What they do well, and we must match:
- A viewer on every dataset page, with column histograms, click-to-filter, and text
  search across string columns. [1]
- A SQL console (DuckDB in the browser) and shareable links to individual rows. [1][2]
- Automatic Parquet conversion so data can be queried with pandas, Polars or DuckDB. [1]
- An embeddable viewer (iframe) with filters and selection in the URL. [1]

Where they fall short (our opportunities):

| Gap | Evidence |
|---|---|
| **The viewer often isn't available.** Full sorting/filtering/search only on the first 5 GB; bigger non-Parquet datasets show only 100 preview rows. | [1] |
| **One bad file breaks the whole viewer.** A CSV with a different number of columns, even in another folder, disabled the full viewer, with no clear error; the user had to guess which upload caused it. | [3] |
| **Large datasets crash the conversion job** ("Job manager crashed … missing heartbeats"), leaving an 11.7 GB dataset without a viewer. | [4] |
| **Datasets that need loading code get no viewer at all** ("requires arbitrary Python code execution"). | [5] |
| **Annotations are raw numbers, not pictures.** On WIDER FACE, boxes appear as `'bbox': [[178.0, 238.0, 55.0, 73.0], …]`; users must download and draw them locally. | [5] |
| **Table-first for everything.** Images, audio and text all live in 100-row table pages; there is no gallery, timeline or waveform view. | [1] |
| **No way to see what changed between versions.** History is git commits on files; comparing the data in two versions needs code. | [1] (viewer shows one revision) |
| **Private datasets need a paid plan to get a viewer.** | [1] |
| **Dataset cards are free-form Markdown**, often empty or out of date. | observed |

### Other tools worth borrowing from

| Tool | Idea to borrow |
|---|---|
| **Roboflow Health Check** | Image and annotation counts, missing/null annotations, class balance per split, image size and aspect-ratio chart, **annotation heat map** (where boxes sit in frames), objects-per-image histogram. [6] |
| **Kaggle Datasets** | A **usability score** that rewards complete metadata (description, file and column descriptions, license, provenance, cover image, examples), shown to the owner with what's missing. [7] |
| **DoltHub / Dolt Workbench** | Commit log, table browser, **cell-level diffs** between commits, pull requests with diff comments. [8][9] |
| **FiftyOne / Nomic Atlas** | Embedding maps: similar items cluster together; lasso a region to filter; find near-duplicates and outliers visually. [10][11] |

---

## 2. Principles (each one is testable)

These are the bar every page is held to. Where a page does not meet one yet, its
section in §4 says so.

1. **Never "viewer not available".** Every release has a browse view, whatever its
   size or format. A file cid can't preview shows as a file row with its size and type;
   one broken file affects only that file, and says why in plain words.
2. **Media-native, not table-first.** Images show as a gallery with annotations drawn
   on them. Audio shows a waveform with transcript segments. Video shows a player with a
   timeline of segments and tracks. Text shows spans highlighted. Tables show a real
   table with column statistics. PDFs show page thumbnails.
3. **Always pinned to a version.** Every page shows which release or commit you are
   looking at, with a picker like GitHub's branch picker. Nothing is "latest-ish".
   *Built:* the release tape pins a release, and the header, the card and every tab
   show that release.
4. **Every view is a link.** Release, filters, search, sort, selected item and zoom are
   in the URL. Pasting the link shows exactly the same thing. *Built:* tab, release,
   filters, path search, open item, open folder, compare pair and table mode. Sort and
   zoom do not exist yet; when they do, they go in the URL too.
5. **Fast at any size.** Browse data comes from the release manifest (Parquet, queried
   by DuckDB on the server) and pre-built thumbnails, never from scanning raw files.
6. **Changes are visible.** Any two versions can be compared, with before/after pictures
   for annotations and row-level diffs for tables.
7. **Getting the data is one copy-paste.** Every dataset and release shows the exact
   `cid clone` command, plus a Python snippet, with format and subset choices applied.
8. **Cards write themselves.** Counts, classes, splits, sizes, changes and quality
   numbers are filled from the manifest; people add only what a machine can't know
   (purpose, collection method, known gaps, license). *Built so far:* counts, file
   types, the class table, split sizes and the labelling policy version.
9. **Private by default, private for free.** Restricted datasets show blurred previews
   until the viewer chooses to reveal, and every reveal is logged. No paid tier for
   private viewing.
10. **Keyboard first, mouse friendly.** `j`/`k` or arrows move between items, `/`
    searches, `f` filters, `c` compares, `?` lists shortcuts. *Built so far,* in
    Browse: `j`/`k` (and the arrows while an item is open, so they still scroll the
    page otherwise) move between items and keep the open one in view, across pages;
    `/` searches paths; `f` the filters; `g` gallery, `t` table, `l` list; `Esc` closes
    the item. On every tab of a dataset (2026-11-24): `1`–`6` switch tabs, in the order
    drawn; `c` compares the release on screen with the one before it (Releases' newest
    two when there is none before); `?` (or Browse's `?` button) lists the tab's keys and
    every tab's. A key typed into a field, or held with ⌘/Ctrl/Alt, is never a shortcut.
    Every control is reachable by Tab.

---

## 3. Design language: "the engineer's airship"

**Mood in one line:** a master engineer's workshop aboard a beautiful airship at dusk.
Every instrument is precise and readable, every surface is crafted, and the sky beyond
is breathtaking. Techy and nerdy up close; beautiful from a distance.

All of it is original. Nothing from Final Fantasy or Square Enix (see the name rule in
`CLAUDE.md`): no logos, characters, fonts, menu windows, cursors, crystals, airship
designs, sounds or music.

This section is the design target. Built so far: the tokens, the three self-hosted
fonts, instrument readouts with copyable hash chips, the blueprint grid on empty
states, the sky band on dataset headers and the sign-in page, the brass release tape,
the tagline in its three places, and the reduced-motion switch. Items marked
*Planned* are not built.

### 3.1 The workshop (techy and nerdy)

- **Instrument readouts.** Numbers, sizes, hashes, IDs and timestamps are in monospace,
  always with units. Hashes appear as short chips (`a3f9c1`) that copy the full hash on
  click.
- **Blueprint layer.** A faint technical grid behind empty canvases (built: empty
  states and the empty tape). *Planned:* the grid behind the Overview header,
  blueprint-style corner marks on hero cards, schematic line icons (1.5 px stroke,
  square caps).
- *Planned:* **Gauges for quality.** Accuracy as an arc gauge, missed objects as a
  meter with a target line. The number is always printed; the gauge only supports it.
  Arrives with the Health tab.
- **Every view shows its command** (built). "Show command", at the end of the tab
  bar, reveals the `cid` command that reaches the view on screen, ready to copy: the
  clone at the pinned version (a release, or a commit or branch with its
  `cid checkout`), Browse's split and class filters as `--split`/`--class`, a
  compare as `cid diff A B`, an open folder as `ls`. What has no command says so (the
  path search, the activity log). It teaches the CLI and makes the dashboard
  scriptable.
- **Search dialog** (`/` or `Ctrl K` anywhere; the palette and the top bar's list
  were merged into it on 2026-11-28): datasets, models and groups by typing, and
  on a dataset page its releases, tabs (at the version on screen) and items by
  path, and actions beside places: pin the page to the version on screen (when it
  follows the newest), compare the release on screen with the one before it, copy
  the command for the view or a link to it; a copy says so for a moment before the
  dialog closes. Section 4.1, "Search", has the whole of it.
- **Ship's log.** The Activity page reads like telemetry: monospace timestamps, one
  event per line, narrowed by action or person.
- **Two small easter eggs, no more:** `cid --version` prints a small original ASCII
  airship, and the 404 page is "Lost in the clouds": cid's airship over the sky, what
  went wrong in plain words, a search box and the way home. An unknown address and a
  dataset the server does not know (or will not show) both land there.
- **The logo is the airship** (decided with the owner 2026-11-27). The top bar
  carries it small beside the name (`AirshipMark`, a few heavy lines that hold at
  24 px), the favicon draws it in pixels, and the home page flies it large.
- **Pixel touches, small and few:** the favicon is a pixel airship, and each release
  badge carries a 6 × 4 pixel gem in brass. Nowhere else.
- **Tagline.** In the product UI, "cid · Controlled Iterative Datasets" appears in
  exactly three places: the sign-in page under the wordmark, the footer (next to the
  version), and the line under the ASCII airship in `cid --version`. (The README and
  docs home also carry it, as text; this rule is about the product.) The wordmark itself is always lower case `cid`,
  set in Fraunces; the tagline is IBM Plex Sans in the muted text color.

### 3.2 The sky (beautiful)

- **Themes:** "Night flight" (dark) and "Daybreak" (light). The theme follows the
  system's colour-scheme preference, and is Night flight when there is none. The top
  bar's switch (System, Night flight, Daybreak) pins one for this browser
  (`localStorage`, applied by `index.html` before the first paint); System lets go.
- **Sky gradients only where there is no data:** page headers, the release hero, empty
  states, the sign-in page. Never behind images, tables or charts.
- **Glass over sky:** header panels over the sky are slightly translucent with a thin
  luminous top edge; every other panel is solid.
- **Two accents with jobs:** *aether* (cool cyan) for anything interactive and for focus;
  *brass* (warm gold) for releases, badges and crafted details. Neither is ever the only
  carrier of meaning.
- **Type:** a characterful serif for large headings only (Fraunces), a calm sans for UI
  (IBM Plex Sans), monospace for data (JetBrains Mono). Headings are rare and large; UI
  text stays quiet.
- **Motion, airship-smooth:** 180–240 ms ease-out for transitions; focus glow fades in.
  With `prefers-reduced-motion`, all of it is off (built: a global switch that stops
  every animation and transition). The home's cloud bank drifts very slowly, and
  fainter and lower behind a dataset's release tape. A "launch" animation for publishing a release waits on the parked decision to
  make releases from the dashboard.
- **Illustrations** (airships, gears, clouds, blueprints) are original, made in-house or
  commissioned.

### 3.3 Tokens

The shipped values, from `web/src/theme/tokens.css`. Change values there and here
together; keep the roles. Contrast is checked by the axe run in the e2e suite (see
§3.4 for which theme).

| Token | Night flight | Daybreak |
|---|---|---|
| `bg` | `#0B1020` | `#F4F7FB` |
| `panel` | `#121A30` | `#FFFFFF` |
| `panel-raised` | `#19233F` | `#F8FAFD` |
| `line` | `#26314F` | `#D6DDE8` |
| `text` | `#E8ECF6` | `#1A2033` |
| `text-muted` | `#A2ACC6` | `#545B70` |
| `aether` (interactive, focus) | `#5BD8E0` | `#0C717A` (5.3:1 on `bg`) |
| `brass` (releases, craft) | `#D9A845` | `#875D0F` (5.4:1 on `bg`) |
| `sky-1 → sky-2 → sky-3` (gradient) | `#1B2A5A → #6B4E8C → #E08A5B` | `#BFD9F2 → #DCD2E4 → #F6E3C8` |
| `pass` / `warn` / `fail` | `#4CC38A` / `#F2B84B` / `#FF7A66` | `#1E7F52` / `#8A5A00` / `#B3261E` |
| `data` / `data-soft` (chart marks: bars; after / before) | `#8EB2EC` / `#3D5A8C` | `#2F5E9E` / `#9DB7DE` |
| `ann-1` … `ann-8` (overlay classes) | `#5BD8E0` `#FFB454` `#8BE28B` `#FF8FB2` `#B7A5FF` `#FFE066` `#7FB8FF` `#FF9D7A` | `#0C717A` `#A35B00` `#1E7F52` `#B03060` `#5F4BB6` `#8A6D00` `#205FA8` `#B34A22` |

Charts (`web/src/Bars.tsx`) draw magnitude in the one `data` hue, never a class colour:
a class keeps its `ann-*` colour as a dot beside its name, in the card's bars as in the
overlays and the filters, so identity and magnitude never share a colour. "Before" and
"after" are `data-soft` and `data` (a dumbbell), passed by the dataviz validator as an
ordinal pair against each theme's panel. Every chart is a table with bars in it: the
numbers stay readable as text, and each row's title gives them in full.

Status colours always come with an icon and a word. Overlay classes map onto the eight
`ann-*` hues deterministically by class name, and the class is always named in a chip
and tooltip, never by colour alone. *Planned:* share one categorical class palette
with the annotation platform, validated with the dataviz validator; the `ann-*` hues
are cid's own for now.

### 3.5 Icons

cid's own set (`web/src/icons.tsx`, roadmap U16, first drawn 2026-11-27): line
drawings in the airship's hand. A 20 px grid, 1.5 px strokes in the text's colour,
square caps and mitred corners; a filled dot or square where a rivet or a handle
would be. Inline SVG: no icon font, no dependency. `<Icon name="…" />` draws one at
the text's size.

- **What a thing is:** the three kinds (files, annotated, model) on cards and in a
  dataset's header; a file's kind on its type tile (picture, table, text, sound,
  video, document, weights, or a plain file), over its type in words (`TypeTile`).
- **Where you are:** the six tabs; the sidebar's headings; a folder in Files.
- **From the engineer's workshop** (the owner's direction, 2026-11-27): where a
  thing has an object there, the icon is that object. A blueprint for Overview,
  goggles for Browse (and for revealing), a pennant for Releases, a pressure gauge
  for Health, a cargo crate for Files, the logbook for Activity, a gear for a
  model. Marks that must be read at once (tick, cross, warning, copy, download,
  search) stay the plain ones. All our own drawings (the name rule, `CLAUDE.md`).
- **How it is:** pass, warning, fail and note in Health and on a card.
- **What you can do:** copy (a tick once copied), download, star (filled when on),
  close, the chip's ×, "View in git", "Show command", "Filters".
- **What changed:** added, removed and changed beside the word, in a compare.

Rules: an icon is decoration beside its words (`aria-hidden`), and where it stands
alone the control carries the name; never colour alone; none in a table's cells of
data or over a picture (3.4).

### 3.4 Rules that keep beauty from hurting use

- Data areas are calm: solid panels, no gradients, glow or texture behind images,
  tables or charts.
- At most one decorative element per screen region.
- Decoration never delays content: if an effect adds more than 100 ms to first paint
  or drops scrolling below 60 fps, it goes.
- Both themes pass WCAG 2.2 AA and the axe checks: the axe test in
  `web/e2e/dashboard.spec.ts` runs every main page once per colour scheme. There is
  no CI yet; the e2e suite runs by hand.

---

## 4. Pages

### 4.1 Datasets (home)
- Cards: thumbnail mosaic (or a type tile for non-visual data), name, kind (file or
  annotated), file types, item and class counts, size, owners, restricted badge, star,
  latest release, date of the last push, and the head's health (its checks' marks as an
  icon and words, e.g. "! 1 warning", a link to the Health tab; shown only once the
  checks are kept, never computed for the listing). A grid of cards, each led by its mosaic edge
  to edge; **List** (`?layout=list`) shows the same as compact rows.
- The page opens on the sky: "Datasets" in Fraunces, the count, the search as the one
  glass panel, cid's own airship line drawing, and a cloud bank that drifts one tile
  in three minutes (still with reduced motion).
  The counts come from the head commit's `stats`: one SQL aggregate (items, bytes,
  types, splits, classes, newest policy), computed once per commit and kept on it, so
  the page costs one query however many people open it, at any dataset size. The
  overview and the dataset repository read the same statistics. A restricted
  dataset shows type tiles, never a clear thumbnail.
- **Search, the front door** (roadmap U17; the first part built 2026-11-28). One
  engine (`web/src/search.ts`) behind two doors: the search dialog on every page
  and the home page's own box, so a thing found in one is found in the other, in
  the same order. It works on the listing the browser holds: no
  request per keystroke.
  - Words in any order, every one found somewhere: in the name, a class, an
    owner, a file type, the newest release. A name's start beats its middle, the
    last part of a path beats a folder above it, a name beats a class beats an
    owner; equal matches go to the one read more. One mistyped letter still finds
    a name (words of four letters or more).
  - It says why: the matched part of the name is marked, and a match elsewhere is
    named ("class person", "owner Olu", "3 .wav files").
  - **One search dialog** (2026-11-28, after Hugging Face's): the top bar's
    search (an icon on a phone), `/` and `Ctrl K` open it over any page; the home
    page keeps its own large box, which filters the cards in place. A modal
    dialog: the page behind is inert, Escape closes it and focus goes back to
    what opened it. Its head is the field; empty, quick actions follow (copy the
    command or the link of the page on screen, all datasets, SSH keys, tokens),
    then the actions on the page on screen, starred and recently viewed, and the
    pages. With words: on a dataset's page what is in it first (its releases,
    tabs and items by path), then the actions, datasets and models (eight at
    most, each with its kind's icon, the matched part marked, why it matched,
    size and newest release, and a mouse's copy mark for its clone command),
    groups (the folders of the paths) and pages. The first row is chosen; the
    arrows move, Enter opens, and the foot opens every result on the home page,
    where the order is "best match" unless a sort is chosen. On a phone it takes
    the whole screen.
  - **Filter words**, in any of the three: `kind:model`, `type:.wav`,
    `class:person`, `owner:olu`, `group:org/speech`, `health:fail`,
    `is:restricted`, `has:release`, `no:release`. The dialog offers them
    as they are typed (`ki` offers `kind:`; `kind:` offers its values, each with
    how many datasets it would leave), and taking one keeps the box open. On the
    home page a filter word the sidebar has a control for becomes that filter,
    with its chip; `class:` and `owner:` stay in the search.
  - A mistyped word is forgiven only when no dataset holds it as typed, so one
    more letter never finds more.
  - **What it reads of a dataset is its title and its description, never its
    files** (the owner's words, 2026-11-28): the name, and what its owners wrote
    it is for (the card's `purpose`, or `description`, its first 240 characters
    in the listing). A description found is quoted as the reason ("about: …").
    Beside those, only what the listing already had: classes, owners, file
    types, the newest release's notes and three commit messages. The description
    is on the home page's card (two lines) and whole on the dataset's own page,
    with the card's other fields.
  - **It guesses who is asking.** Among matches as good as each other, the
    datasets this person starred or opened lately come first, then the one read
    more. It never lifts a worse match over a better one.
  - **It stays light, by the owner's rule (2026-11-28):** smart and predictive
    over the small listing the browser already holds, never an index of
    everything. No search index on the server, no request per keystroke; search
    gets better by ranking and guessing better, not by storing more. Anything
    that would need a table or an index kept only for search is the owner's
    decision first (the per-file path index is parked on exactly this,
    `docs/roadmap.md`, U17).
  - The home page draws 60 cards and more as the end nears ("Show more" does it
    by hand), so a server with a thousand datasets opens as fast as one with ten.
    Measured at 1,001 datasets (`tests/bench/listing_1k.sh`, 2026-11-28): the
    listing 0.04 s, the first card 0.24 s after sign-in, a keystroke to its
    results 21 to 31 ms.
  - The listing the dashboard reads carries no thumbnail links (they were five
    sixths of its bytes): `GET /v0/datasets?mosaic=0` says how many pictures a
    card has, and `POST /v0/mosaics` hands out the links for the cards drawn, a
    page of names a request. A card keeps its pictures' room while they come.
  - What people wrote is searched too, behind the name, a class and an owner:
    the newest release's notes (its first 240 characters) and main's three newest
    commit messages (first lines, 100 characters each), the reason quoting a few
    words either side ("v1.1 notes: “…the person box was redrawn…”"). Never a
    restricted dataset's: its words are content (invariant 11).
  - The listing a page loads is bare: no thumbnail links (the cards drawn get
    theirs, and their purpose, a page of names a request) and none of the words
    search reads, which a search box fetches once, when first used; until they
    come, search finds by name, class, type and owner. The server gzips its own
    JSON. At 1,001 datasets a page load is about 51 KB over the wire, the first
    search adds about 221 KB once (estimates with varied text; 2026-11-28).
  - Not yet: a file by its path across datasets.
- **The sidebar** (roadmap U12, built 2026-11-27), left of the cards, in place of a
  row of dropdowns. Top to bottom: **Starred** and **Recently viewed** as links
  (recently viewed lives in the viewer's browser; a star is a per-person bookmark kept
  on the server for the signed-in person (`stars`), so the server token, which is
  nobody, cannot star); **Groups**, the dataset paths as a tree (`group=`); then
  **Kind**, **Modality** (image, video, audio, tabular, text, document, model
  weights, other: from the file types a dataset holds), **File type**, **Size** (by
  items: under 1K, to 100K, to 1M, to 10M, more), **Releases**, **Access**
  (restricted or open) and **Health** (failing, warnings, passing, from the head's
  kept checks). Since 2026-11-28 every group but the path tree is chips, after
  Hugging Face's: each value's drawing in a small square (a modality and its file
  types share a hue; the icon and the word say it too), its word and its count,
  as many to a row as fit; the value in use filled, with a brass edge and a ×.
  `modality:video` is a filter word too. A group is
  drawn only when it offers a choice.
  - Every value is a button with its count, **counted against the other filters**,
    so a count is what a click gives. A value that would give nothing stays in its
    place, dimmed and not offered; the values of the filter in use stay too, so it
    can be switched in one click. Their order never changes under a filter (file
    types by how common they are over everything; the eight commonest, then
    "Show all N").
  - The listing is already in the browser: a click filters with no request. One
    history entry a click, everything in the URL (`group`, `kind`, `type`,
    `released`, `restricted`, `health`, `sort`), the links from before it still good.
  - Above the cards: each filter in use as a chip with its own ×, "Clear filters",
    the sort (newest push, the default; name; size; items; most read) and cards or
    list.
  - `f` puts the cursor on the first filter, as in Browse.
  - It is sticky under the top bar and scrolls by itself when taller than the
    window; it has no panel or decoration of its own (3.4). Below 900 px it folds
    under a "Filters (2 on)" button and opens in place, above the cards.
  - Not on a dataset's own page, by decision: its tabs keep the full width.
  Owners are the Maintainers, shown and searchable by name.
- **How much it is read** (roadmap U15, built 2026-11-28): a card says how many
  times a clone, pull or checkout fetched one of the dataset's versions in the last
  30 days, and the sort can put the most read first. One row per dataset and day
  (`dataset_reads`), counted where the server hands the CLI a version's items; a
  count, never who. Reads through the Hugging Face and MCP doors are not counted.
- *Built (2026-11-23):* each card's health marks (the Health tab's own checks).
  Descriptions are searched since 2026-11-28 (a card's purpose, written through the
  API).

- **An empty server** (built 2026-11-28) shows a welcome instead of an empty grid:
  five steps from nothing to a first release (get the command, `cid init`, add,
  commit and push, `cid tag`, then `cid clone` for anyone with access), each with a
  command that works as pasted and a Copy button. The dataset's path and its git
  repository are typed once and every command follows, with this server's own
  name in the address; a path cid would refuse is said before anyone pastes it.

### 4.2 Dataset › Overview

Every dataset page (all five tabs) shares one header and the release tape.

- **Header** (built): the sky band, with the path's owner part in monospace above the
  name in Fraunces (the heading reads the full path), then the kind, the restricted
  badge, the pinned release's item count and size, the owners (Maintainers, by name, as on the home
  card) and a plain **"View in git"** link to the dataset repository; the release tape
  rides the bottom of the sky, over a faint drifting cloud bank. The `cid clone`
  command lives in "Use this dataset". Beside the link, the repository's status: "up to
  date", or the releases made but not written there yet. *Built (2026-11-27, U14):*
  then, only while the server is still at work on the dataset, one quiet line of what
  it is doing: "preparing this version" (its statistics, browse index and files, from
  `version_jobs`) and "previews: 1,240 to go" (its files in the `previews` queue).
  Asked again every five seconds while either holds, gone when both are done; one
  read route (`pending`), costing nothing for a dataset with nothing pending.
- **Release tape** (built): the history of `main`, newest 100 commits, oldest on the
  left. Each release is a button that pins the page to it (`?release=` in the URL);
  with none chosen, the newest release is pinned. Commits are ticks that show their
  message and author on hover, and a tick pins the page to that commit (`?commit=`,
  which every tab, link and command then follows: "Use this dataset" adds
  `cid checkout <commit>`, the Hugging Face snippet its 40-digit id). By keyboard,
  the history's "view" link per entry does the same, so the tape is no hundred tab
  stops. With commits but no release, the tape is only its facts ("1 commit, no
  releases yet"). With more than `main`, a branch picker beside the tape shows another
  branch (`?branch=`): its own commits on the tape, its head pinned, the branch kept on
  every link, and the commands checking it out (`cid checkout <branch>`, revision
  `<branch>`).
- The auto card here and the dataset repository's `README.md` are separate renderers
  that read the same commit statistics (`stats`), so their numbers agree. Every link
  in the git README lands on the dashboard pinned to that release.
- **Auto dataset card.** *Built:* item count and size, class count, the class table
  (with index), split sizes, and items by file type with their size (the eight
  commonest, each a link into Browse filtered to it), all of the pinned release, as the header's count and
  size are (`overview?release=`; a release is found by name, so one older than the
  tape's 100 commits pins too). An annotated dataset's card also names the newest
  labelling policy its annotations were made under (not for a restricted one, as in
  git). *Built (2026-11-26):* the pinned release's notes, when it was made with any
  (`cid tag <name> -m "..."`; a release older than the tape's 100 commits shows them
  in its git changelog only). *Planned:* the owners' own words
  (purpose, collection method, known gaps), which wait on card editing, a parked
  decision.
- *Planned:* **Card completeness** (owner-only): a checklist like Kaggle's usability
  score: purpose, collection method, license, provenance, known gaps, cover image,
  column descriptions. Depends on card editing.
- **A look inside** (built): eight of the pinned version's items, spread over it and
  the same eight on every visit (chosen by a hash of their paths, so a release that
  keeps most paths keeps most of its sample), as Browse shows them (previews with annotations drawn, type tiles for the rest),
  each opening in Browse; one sample request and one thumbnail request. The eight come
  from a sample of 24: those with a preview first, a settings file (a name starting
  with a dot, such as `.cidkeys`) last, so a dataset with waveforms never opens on a
  tile that says "file".
- **Use this dataset** (built; "Use this model" on a model): one tab per way in
  (roadmap U13), the arrows moving along them. `cid` is open first, described next.
  `datasets` (`transformers` on a model) reads the pinned release with Hugging Face
  libraries and no clone (`load_dataset`, or `AutoModel.from_pretrained`) through the
  server's Hugging Face door, with the two environment variables it needs;
  `huggingface_hub` takes the version's files the same way (`snapshot_download`);
  `FiftyOne` (annotated datasets) is the yolo clone and the lines that open it there,
  a split at a time; `AI agent` is the line that gives an agent's client the MCP
  door. A tab exists only for what a test drives for real (`tests/hf_client.sh`,
  `tests/fiftyone_client.sh`, `tests/mcp_client.sh`).
  The `cid` tab: the format picker (`files`, `jsonl`, `yolo`, `coco`, `voc`
  for annotated datasets, `files` only for file datasets), split/class subset picker (the same
  `--split`/`--class` flags `cid clone` takes, so the subset is real), and the resulting
  `cid clone …` command; the download size, summed exactly from the pinned release's
  items rather than estimated; and a Python snippet that loads the folder the command
  writes (ultralytics for yolo, which needs a `train` and a `val` split in the dataset, `json` for jsonl, `pathlib` for files). cid ships no
  Python package; the snippet is documentation shaped as code. The command uses
  the SSH address, e.g.
  `cid clone cid@cidhub.com:your-org/datasets/person-vehicle --release v5.0.0 --format yolo`,
  so it works as pasted with no login.

### 4.3 Dataset › Browse (the viewer)
- **Views.** *Built:* Gallery (every item: a thumbnail where the worker built one —
  images, video posters, audio waveforms; a text file, a CSV or JSON lines its first
  lines, the first 2 KB read only for the tiles on screen, never on a restricted
  dataset; else a type tile) and Table (any dataset as
  rows), and List (a row per item for audio and text: the waveform, path, size,
  split, an annotated item's classes, a text file's opening line read for the rows on
  screen only, and audio that plays in place, its bytes fetched only on a click and
  never for a restricted item, whose sound comes with the drawer's logged reveal),
  toggled with `g` / `t` / `l`; the view is in the URL.
- **Annotation overlays.** *Built:* boxes, polygons and points drawn as SVG over the
  media, masks (including COCO RLE) painted once into a canvas in the class colour;
  toggle per class; opacity slider; labels on hover. A shape that does not parse loses
  only itself. A label names the annotation's identity (`attrs.identity`) beside its
  class.
- **Filters.** *Built:* path contains, split, class, file type and (annotated datasets)
  annotation count in buckets (none, 1, 2–4, 5–9, 10+: "none" finds what is left to
  label; the counts read as a histogram, in bucket order), each a facet counted
  against the other filters, all in the URL. A version none of whose items has a
  split shows no split filter, and the table view no split column. The count is a column of the browse
  index (format v3, `ann_count`); measured at 1M items against the build before it,
  same data, back to back: 5–8% more server CPU for a page with its facets, medians
  0–10% slower (unfiltered about 360 to 390 ms). And by attribute value
  (`attr=occluded=true`): each item keeps the distinct scalar values its
  annotations' attributes carry, as `key=value` (index format v4, `attr_set`); the
  facet offers the 50 most common, counted against the other filters, and appears
  only when the version has any. Measured at 1M items with two attributes on every
  box (`tests/bench/browse_1m.sh` now seeds them), against the build before, same
  data, back to back (2026-11-21): a release 32.0 to 36.6 s, background preparation
  57 to 64 s, 18–26% more server CPU for a page with its facets, pages 0.30–0.38 s,
  peak memory 388 to 411 MB. The facet reads the attribute lists in a scan of its
  own: through the shared, materialized filter table, under the browse database's
  memory ceiling, they doubled a page. And by identity (`identity=person-0042`), an
  exact match on what the annotations' `attrs.identity` name (docs/data-model.md):
  typed, with no list, since a face set names thousands; offered only when the
  version names any (its statistics count them); index format v5, `ident_set`. On data
  naming none, at 1M items against the build before, back to back (2026-11-21): a
  release 39.4 against 39.1 s, server CPU for 25 pages 13.7–14.1 against 13.5–14.2 s.
  Identities are read in a pass of their own over one key: folded into the
  attributes' pass they cost a 1M release 1.2 s more.
  *Built (2026-11-25):* changed since a release (`since=v1.0.0`, by name): the items
  added, rewritten, moved to another split or with an annotation changed since it,
  read from the pair's diff that Compare keeps (built once, then reused), and folded
  into the filter every facet applies, so the counts are the changed items' counts.
  Deleted items are not in the version to show; Compare lists them. Show command
  gives `cid diff <release> <version>`; a name no release has is said, with the way
  back. At 1M items (ReleaseFast, 2026-11-25), once the pair's diff is kept (1.1 s
  the first time, as Compare): a page 0.14–0.15 s, with a split filter too; server
  memory at most 365 MB.
  *Built (2026-11-25):* by size (`size=1MB-10MB`), in steps of ten from under 10 KB
  to 100 MB or more, the facet a histogram in bucket order like the annotation
  count's; read from the index's size column, so no index format change. At 1M
  items (ReleaseFast, 2026-11-25) a page with the size facet counted costs what one
  did without it (0.36 against 0.37 s unfiltered); a size filter matching every
  item 0.31–0.32 s, beside a split 0.23 s.
  *Built (2026-11-25):* by who made an annotation (`author=agent:sam2`, exactly: an
  agent or a person) and by labelling policy version (`policy=p3`): the items with any
  annotation of theirs, each facet listing the 50 most common, counted against the
  other filters, so "what did this agent label in val" and "what is still labelled
  under the old policy" are one choice each. Index format v6 keeps each item's
  authors and policy versions as short sorted lists (`author_set`, `policy_set`, also
  the SQL console's `authors` and `policies`), gathered in the walk that already
  groups annotations by item for their classes; joining the annotations instead cost
  each 1M-item page 0.32 s and 320 MB. At 1M items (ReleaseFast, 2026-11-25): a
  release 49.7 s, its history pass 36.5 s (the lists cost it 0.85 s; made distinct
  in Postgres they cost 2.0 s, so DuckDB does that when it builds the index); a page
  0.38–0.44 s unfiltered, 0.42–0.44 s filtered by an author every item has, 0.25 s
  by a policy and a split; server memory at most 400 MB.
  *Built (2026-11-26):* numeric attributes as histograms (`num=confidence`): when a
  version's annotations carry numbers (a confidence, an area, a count), a "numbers"
  panel offers each such attribute, and picked, its values in 20 equal bins across the
  version's whole range, counted against the other filters, drawn as a table column's
  histogram is; each bar narrows Browse to its range (`num_from` included, `num_to`
  excluded, the top bar open-ended so the highest value is in it) and lets go when
  pressed again. Booleans are no numbers. Index format v7 keeps each item's numbers
  typed (`num_set`, the SQL console's `numbers`), parsed from the attribute texts
  when the index is built: parsed per page instead, at 1M items, the histogram cost
  0.27 s and the key list 0.41 s; typed, 33 and 41 ms. Building it costs 0.86 s of one
  thread per 1M items, paid where an index is built (a release of a commit the server
  already prepared reuses that index: at 1M items with a confidence on every box,
  main's build and this one released in 32.3 against 33.6 s, and 59.5 against
  59.1 s under load). Pages at 1M (ReleaseFast, 2026-11-26, a loaded machine): 0.38 s
  unfiltered, 0.52 s with the histogram, 0.59 s with a range and its histogram;
  server memory at most 401 MB. Table columns had theirs already, in the drawer.
  *Planned:* source (camera, video, feed).
- **Search.** *Built:* file paths ("path contains"), and the rows of a table: the
  words in any of its text columns, ignoring case, in the rows view (`rows=` holds it
  as `{"column": "*", "contains": …}`); the matching rows are found once a page, so
  the counts join on them (1M rows: 0.14–0.27 s a page, 210 MB). Text files are not
  searched across a version, by decision (2026-11-21): that would mean reading and
  indexing their contents, which invariant 15 forbids; a drawer shows a text file's
  opening, and the browser finds within it. *Planned:* semantic search ("forklift at night", or "more like this item") when an
  embedding service is configured (Phase 3).
- **Item drawer.** *Built:* large media with annotations (or the audio player beside
  its waveform, the video player with its poster, a table's statistics and first rows,
  a text file's first 64 KB, or "binary" in words); size, split, dimensions and the
  hash as a copyable chip; the annotation list; and the item's **history** (every
  change to the file and its annotations, by whom, in which release). In a restricted
  dataset the clear media, table rows and text come only after a logged reveal.
  A table's rows are all browsable, 50 at a time, each column's distribution above it
  (20 equal bins across a number column's range; any other column's 10 most common
  values, with "other" and empty), counted against the other columns' filters as
  Browse's facets are; a click on a bar or a value narrows the rows, and the filters
  are in the URL (`rows=`). A link to one row (`row=4`, from 1) opens the rows at the
  page holding it, under the filters, marked and scrolled to; each row's number makes
  that link, and a filter that leaves the row out says so. Read on request (`GET /-/rows`, `src/tabular/rows.zig`),
  from the table converted to Parquet once into the browse folder and pruned with the
  indexes; files up to 128 MB, as row diffs; never a restricted dataset's rows.
  Measured on a 66 MB CSV of 1M rows and 8 columns (ReleaseFast, 2026-11-21): the
  first request, download and conversion included, 0.86 s; a page after 0.14–0.47 s,
  three filters at once or 900,000 rows in; server memory at most 330 MB.
  *Built (2026-11-24):* each annotation's attributes, as the attribute filter words
  them (`occluded=true`), each narrowing Browse to the items carrying it (an
  `identity` to the identity filter); and where it came from: its author (an agent or
  a person) and labelling policy version. *Planned:* the item's own source (video,
  camera, feed alert), which needs a place in the data model first.
- **Virtualised infinite scroll** (built): the next page loads as its button scrolls
  into view; no 100-row pages.
- *Built (2026-11-23):* **SQL console**, Browse's fourth view (`mode=sql`, the query in
  the URL as `sql=`, so a query is a link and opens already run): one `SELECT` over the
  version on screen, as two views, `items` (path, hash, size, split, type, item_id,
  annotations, classes, attributes, identities, authors, policies, numbers) and `annotations` (id, item_id, kind,
  class, geometry, attributes, author, policy_ver); results as a table, and as tiles
  when they name items (a `path` and a `hash`), each opening its item. Run on the
  server (decided 2026-11-23: nothing to download, works at 1M items), sandboxed,
  non-negotiably (`src/server/browse/console.zig`): a fresh in-memory DuckDB per query
  that may read exactly the version's two index files (`allowed_paths`) and write only
  in a scratch folder of its own, external access off and the configuration locked;
  exactly one statement, and that a SELECT, parsed before it is bound
  (`json_serialize_sql`) and checked again by DuckDB's statement type; one thread,
  256 MB, stopped at 10 s; at most 1,000 rows and about 2 MB back, said when cut; one
  console query at a time, beside Browse's queue, never in it. A query's errors are
  answered to its writer, never logged. Restricted datasets have no console. Measured
  at 1M items and 1.5M boxes (2026-11-23): counts by split or class 62–66 ms, the
  annotations joined to their items 0.47 s, a runaway cross join stopped at 10.0 s,
  server memory at most 186 MB.

### 4.4 Dataset › Releases & history
- **Timeline.** *Built:* the same `main` commits as the tape, newest first, each with
  its release tag (if any), message, date, author and commit id; a release also says
  how many items it holds and what it changed since the release before (the counts
  kept when it was made, as in its git release notes), linking to that comparison.
  A release in the dataset repository links to its tag there, where the host's URL
  form is known (GitLab, GitHub); one not there yet says "not in git yet".
  A release touched by `cid admin purge` says "intact except N purged items": a
  count, never the paths (`docs/data-model.md`), counted only for a dataset that holds
  purged content. *Built (2026-11-26):* release notes: a release's own words, given
  once with `cid tag <name> -m "..."` (or `notes` in the tag API, as the annotation
  platform gives them), at most 4,000 bytes of plain text, kept with the release and
  never changed, as the release is not (invariant 5; `refs.notes`). Shown under the
  release in the timeline with their line breaks, on the Overview card for the
  pinned release, and in the dataset repository's `CHANGELOG.md` above the commit's
  message (never for a restricted dataset). A release made without has none, and
  renders in git exactly as before. *Planned:* quality numbers per release.
- **Compare** any two versions (releases or commits, picked as A and B; the pair is in
  the URL; by default the two newest releases). On a branch, main's versions are on
  offer too, grouped by branch, and "Compare with main" sets main's head against the
  branch's:
  - Summary (built): items added/modified/deleted and moved to another split (the
    same bytes, train → val, listed with both splits) and, for annotated datasets,
    annotations added/changed/removed, as totals, and the same per class (a changed
    annotation counts under its class at the later version).
  - Change list (built): a flat list of changed paths with their sizes, small
    before/after thumbnails for modified pictures, a page at a time, and each one's
    size before and after; the first annotation changes, one line per item (its
    counts added, changed and removed, and the shapes by label, "box person ×2";
    its path opens the item's pair when it has one), with `cid diff` named for the
    rest (2026-11-27: one line per shape made a review pass of forty photos 72 lines
    long, below a grid that already showed them). *Built (2026-11-24):* the
    folder tree, a level at a time as the Files tab walks it: the changed folders
    with their changes in signs and words (`+2 ~1 −1`, "2 added, 1 modified, 1
    deleted"); a folder opens to the changes under it alone and its own changed
    folders, a path leading back up, the folder in the URL (`dir=`). The summary
    stays the whole comparison's.
  - Visual diff (built): changed items with before (dashed) and after (solid)
    overlays side by side. *Built (2026-11-27), as a review:* the changed items are
    a grid of pairs, twelve first and all of the first page's sixty on request,
    each saying in words what changed, its annotations matched by id
    (`truck → car · 5 moved · 1 removed`, `new item`, `file changed`). A pair opens
    large over the page, as a link (`pair=<path>`): the two pictures at full size
    (the original bytes; for a restricted dataset its blurred preview, since clear
    bytes come only with a logged reveal), and a table of every annotation that
    changed: its class (renames struck through), what changed (`moved 40 px right`,
    `reshaped`, `attributes`, `added`, `removed`) and who made it. ← and → step
    through the pairs; Escape closes. It replaced one full-width pair after
    another, which was 14,000 pixels tall for 21 photos and unreadable for a real
    review pass.
  - Table diff (built): under each modified CSV, Parquet or JSONL file, rows added and
    removed, with the first 20 each way one click away; the same answer `cid diff`
    prints. With the table's key in `.cidkeys`, rows changed too, cell by cell, old
    and new (like Dolt's cell diffs); without one, the page says how to declare it.
    A restricted dataset gets counts and columns, never rows or cells.

### 4.5 Dataset › Health

*Built (2026-11-22): cid's own checks.* The Health tab checks the version on screen:
one SQL aggregate over its live items and annotations (`src/core/health.zig`), kept on
the commit (`commits.health`, migration 0010) and prepared in the background with its
statistics; never computed on page load. Each check is a mark (✓ pass, ! warning,
✕ fail, i note: an icon and a word, never colour alone), what it found in words, and up
to 20 of the paths, each a link into Browse at the same version. Failures come first,
then warnings and notes, each in its own box; the checks that passed follow, a line
each, so the one thing to look at is never under seven that are fine. The rules are fixed
and conservative (decided 2026-11-22): **fail** only for the same content in two splits
(leakage); **warning** for duplicate content within a split, empty files, tables the
preview worker could not read, and, in annotated datasets, items with no annotation,
pictures with no recorded size (the image exports fail on them), boxes a pixel thin or
outside their image, and a class under a tenth of the most common. Then, for annotated
datasets: annotations by class and by class and split, items by objects held, boxes by
their share of the image, images by shape, and a 10×10 heat map of box centres (a
table with its counts, one hue light to dark). The raw counts are kept, the marks
judged when read, so a rule can change without recomputing. Health is kept only once
no table of the version waits for the preview worker; until then the table check is a
note ("not read yet") and the rest is computed afresh. Measured at 1M items and 1.5M
boxes (2026-11-23): 14.9 s the first time, inside Postgres (server at 45 MB), 0.7 ms
after; background preparation of a head about 15 s longer. Show command says no
command shows it.

*Planned* (the rest of the list first written here was built on 2026-11-22, above):

- Annotated datasets: near-duplicates across splits (by look, not only by identical
  bytes, which the leakage check already finds), split leakage by source (the same
  video or camera in two splits, once an item's source is recorded), estimated miss
  rate and audited accuracy, and label-error candidates linked to the item drawer
  (these three from the Validator, the annotation platform's quality-audit service;
  when no Validator reports exist, those tiles are absent, not broken).
- File datasets: schema changes between releases (a table's columns added, dropped
  or retyped).

### 4.6 Dataset › Files
- *Built:* shown for every dataset, file or annotated. The folder tree exactly as
  committed, one folder at a time: subfolders with their counts, then the folder's
  files a page at a time, each with its type, its size and a download link. The open
  folder is part of the URL.
- *Built (2026-11-26):* a preview panel inside the tab: a file's name opens it beside
  the listing in the same drawer Browse uses (its preview as itself: picture with its
  annotations, sound, video, PDF pages, a table's rows, text; its facts and history;
  a restricted item blurred until a logged reveal), at the same release, the open file
  in the URL (`view=files&item=…`), Escape to close, and "Open in Browse" to step
  through items or filter from there. One lean query per file opened (the item, no
  counts or facets), as Browse asks for an item opened from a link.
- *Built:* each file's last change: the date and author of the revision that put
  its content there, asked for a page at a time after the page is listed, so the
  listing never waits on history. At 1M items (`bench/datasets/items-1000000`,
  ReleaseFast, 2026-11-20) a 120-file page answers in 1–7 ms, and in 130–150 ms
  (one run 0.6 s) once history is compressed: a path lookup there decompresses its
  dataset's segment.

### 4.7 Activity
- *Built:* the dataset's log, newest first, the last 200 events: when (UTC), who, what
  and which. It records push, commit (server-side, from the annotation platform), tag,
  branch, merge, card-edit (through the API), reveal and purge, and in a restricted
  dataset every read of its content: download, browse (a view opened), compare and
  export (the item list or an export a clone reads). It names who read restricted
  content, so only owners can read it; anyone else is told so in words.
- *Built:* narrowing the log by what was done and by whom (`what=`, `who=` in the
  URL), answered by the server over the whole log, the choices naming everyone and
  everything in it; and the log as far back as it goes, 200 events at a time ("Show
  older events"; 2026-11-24). Events have no id of their own, so a page's cursor is
  its last event's time and how many at exactly that time were shown, in a fixed
  order; checked with 450 events at one instant.

### 4.8 Your SSH keys

- *Built:* `/keys`, in the account menu under your name in the top bar. Your keys, one row each: the
  title, the type, the fingerprint as a chip that copies it whole, when it was added,
  and where it came from. A key added here has Remove; a key from GitLab says so and is
  removed in GitLab. Below, the add form: a title and the one line of a `.pub` file,
  with the `ssh-keygen` command for someone who has no key yet. A refused key says why
  and what to paste instead. Signed in with the server token, the page says that token
  has no keys and how to sign in as yourself. See "Your own keys" in `docs/access.md`.

### 4.9 Your tokens

- *Built:* `/tokens`, under SSH keys in the account menu: personal tokens for scripts and CI.
  Each row is a token's name, its first characters, when it was last used and when it
  expires (in the warning colour once expired), and Revoke. The form takes a name and
  a lifetime (30, 90, 180 or 365 days; 90 by default). A new token is shown once, in
  one panel with three lines to copy: the token, a `cid clone https://you:<token>@…`
  address for this server, and `export CID_TOKEN=…`. See "CI, scripts and machines"
  in `docs/access.md`.

---

## 5. Out of scope

- Editing annotations in the dashboard (that is the annotation platform's job).
- Changing any data: the dashboard is view-only. Editing the dataset card and making
  releases from the dashboard (owners) are parked decisions, not plans; until they are
  decided, the card is written through `PUT …/-/card` and releases with `cid tag`.
- Social features: likes, trending, follower counts, public community discussions.
- Notebooks, model hosting, training.
- A public hub for other organisations.

---

## 6. Architecture

- **Frontend:** React + Vite + TypeScript, built to static files and **embedded in the
  cid server binary** (`@embedFile`), so deployment stays one binary. TanStack Router
  (URL state) and TanStack Query; TanStack Virtual for the gallery and tables.
  Annotation overlays are SVG over the media, with masks painted once into a canvas;
  no WebGL library. The three fonts are **self-hosted** (Latin subsets, served with
  the dashboard), never fetched from Google Fonts. There are no charts yet; when they
  come, they follow the dataviz rules (one axis, fixed class colours, text never in
  series colour, legend for 2+ series).
- **Design:** tokens and rules from section 3, kept in `web/src/theme/`. The annotation
  platform can adopt the same tokens so both feel like one product. WCAG 2.2 AA.
- **Browse API** (in `cid admin serve`, `GET …/-/browse?commit=…`): one page of a
  version — items with their annotations, total and matched counts, the
  split/class/type facets (each counted against the other filters), the class counts,
  a cursor, and the open item. `facets=0` leaves out the counts and facets, about
  half the work at 1M items: the dashboard asks for them with a filter's first page
  only, not for its next pages, "A look inside" or an item opened from a link.
  `author=` and `policy=` keep the items with an annotation by that author or under
  that labelling policy version, each with its facet; `size=` a size bucket;
  `num=<attribute>` answers that numeric attribute's histogram (`nums` lists them),
  and `num_from`/`num_to` keep the items with a value of it in that range.
  `since=<release>` narrows every count and the page to what changed since that
  release, from the pair's kept diff (`…/browse/compare` builds the same one). The
  server runs these queries one at a time, the rest waiting their turn in order, so
  people browsing at once wait rather than fail. The server answers with DuckDB from the version's
  browse index, two Parquet files (items in path order; annotations by item, never
  nested into item rows). A release's index is written in the same pass as its
  manifest. A new branch head or release is prepared ahead of its first visitor by
  the server's background worker (`version_jobs`); any other commit's index is built
  from TimescaleDB state-at-commit on first view. Every index, once built, is kept in
  storage and cached on the server's disk by commit id (commits are sealed, so an
  index never goes stale). Media metadata is joined per page, because the worker fills
  it in after ingest. The same index answers `…/browse/size` (the overview's subset
  size), `…/browse/dir` (the Files tab, one folder at a time) and `…/browse/compare`
  (Compare: the summary, item changes a page at a time, the visual diff).
  Thumbnails are asked for per page, `POST …/-/thumbs` with that page's hashes, and
  come back as presigned URLs; the gallery loads the next page as the end scrolls into
  view.
- **Endpoints the dashboard calls** (all under `/v0/datasets/<dataset path>/-/` unless
  shown whole; `web/src/api.ts`):

  | Call | Used for |
  |---|---|
  | `GET …/overview` | header, tape, card counts, "Use this dataset" |
  | `GET …/browse`, `…/browse/size`, `…/browse/dir`, `…/browse/compare` | Browse, subset size, Files, Compare |
  | `POST …/thumbs` | presigned thumbnail URLs for a page |
  | `GET …/history?path=` | the drawer's item history |
  | `GET …/table?hash=`, `GET …/text?hash=` | a table's statistics, a text file's first 64 KB |
  | `POST …/rowdiff` | a modified table's rows in Compare |
  | `POST …/reveal` | logged reveal of a restricted item |
  | `POST …/downloads` | presigned download URLs (logged in a restricted dataset) |
  | `GET …/activity` | Activity (owners) |
  | `PUT` / `DELETE …/star` | the signed-in person's bookmark |
  | `GET /v0/datasets` | home |
  | `GET /v0/me`, `GET /v0/auth/config`, `GET /v0/ping` | who is signed in, sign-in options, server up |
  | `GET`/`POST /v0/me/keys`, `DELETE /v0/me/keys?fingerprint=` | your SSH keys |
  | `GET`/`POST /v0/me/tokens`, `DELETE /v0/me/tokens?id=` | your personal tokens |

  The server also answers `GET …/info`, `GET …/releases` and `GET`/`PUT …/card`; the
  dashboard does not call them.
- **Preview worker** (`cid admin previews`). *Built:* thumbnails (WebP), audio
  waveforms drawn as pictures, video poster frames, blurred renditions for restricted
  items, and per-file table statistics, when items are pushed or registered. It calls
  **ffmpeg** as an external program, so the cid binary itself gains no new C
  libraries. A PDF's first page is drawn by **vips** (`vips thumbnail`, the same
  discipline: nice, a timeout, output limits, no shell) and thumbnailed like a picture;
  its page count is kept in the item's metadata, never a width or height, so no export
  takes it for an image. A server without vips leaves PDFs as type tiles, the reason in
  words. The worker also draws a PDF's first ten pages at 640 px
  (`previews/<aa>/<hex>/page-NN.webp`), which the drawer shows one under another,
  each named "page 3 of 12", saying when a longer document has more ("the first 10
  of 12 pages; download the file for the rest"). Never for a restricted dataset: a
  document's pages are its text, withheld as its text is. Purge and cleanup delete
  them with the thumbnail. *Built (2026-11-26):* short video previews. After a
  video's poster the worker makes `previews/<aa>/<hex>/clip.webm`: its first 4 s,
  silent, 320 px wide at 12 frames a second, VP9 (royalty-free, and played by every
  current browser, open-source Chromium included, which H.264 is not); only those
  seconds are read. Best effort: a clip ffmpeg cannot make leaves the poster as it
  is. A gallery tile plays it, muted and looping, while it is pointed at or has the
  keyboard's focus, and fetches nothing before; never for someone who asked for
  reduced motion, and never for a restricted dataset (its frames are clear content,
  as a PDF's pages are). A 30 s 1080p video: 0.9 s of one thread, 110 MB, a 36 KB
  clip. Purge and cleanup delete it with the thumbnail.
  **Generation is ingest-driven, never request-driven**: a page view can only read
  previews that exist (or show a placeholder), so a thousand concurrent viewers cost
  object reads, not ffmpeg runs. The queue is keyed by content hash — one build per
  item ever, bounded retries, broken files skipped with the reason on record.
  Previews are stored in SeaweedFS by item hash and never re-built. For restricted
  items the worker **also stores a blurred rendition**, and that is the only preview
  the browse API will presign until the viewer hits the reveal endpoint — which logs
  the reveal (`activity_events`) and only then returns the clear URL. Client-side
  blur is forbidden: a presigned URL to the clear image *is* the content.
- **Sign-in:** "Sign in with GitLab" (OAuth, scope `read_user`, PKCE), the same
  `gitlab:<id>` account and roles the SSH front door uses, so the dashboard and the CLI
  always agree on who may see what. The session holds identity only; every request is
  checked against the `access` table, so a person sees exactly the datasets their
  GitLab role lets them read. Session cookie: nilo's sealed `__Host-session`, HttpOnly,
  Secure, SameSite=Lax, 12-hour expiry sealed inside it, nothing stored on the server.
  No other site may frame the dashboard (`Content-Security-Policy: frame-ancestors
  'self'` and `X-Frame-Options: SAMEORIGIN` on every page), so no page laid over it
  can click through it, the Tokens and SSH keys pages included.
  Configure with `CID_GITLAB_OAUTH_ID`, `CID_GITLAB_OAUTH_SECRET`, `CID_PUBLIC_URL`
  (the GitLab application's redirect URI is `<it>/auth/gitlab/callback`) and
  `CID_SESSION_SECRET` (32 bytes, base64). Where there is no GitLab, the server token
  signs in (email one-time links are "not now", `docs/access.md`).
- *Phase 2, not built:* **Health data** comes from the Validator's reports and from the manifest; the
  dashboard never recomputes heavy statistics on page load.
- *Phase 3, not built:* **Semantic search** calls an external embedding service over HTTP (e.g.
  the annotation platform's embedder); vectors stored with pgvector in TimescaleDB.
  If no service is configured, the feature is hidden, not broken. **Restricted
  datasets are excluded by default**: their items go to no external embedder and
  their vectors are never stored unless an owner explicitly enables it per dataset —
  an embedding of a face is biometric data.

---

## 7. Performance and quality budgets

| Measure | Budget | Measured by |
|---|---|---|
| Overview page, first meaningful paint (p75, office network) | < 1.0 s | `web/e2e/bench.spec.ts`, opt-in (`BENCH_DATASET`, a dataset seeded by `tests/bench/browse_1m.sh`; `CID_BIN` for a ReleaseFast build): fresh load to the card, p75 42 ms quiet, 78 ms under load (local network) |
| Browse: first 60 thumbnails visible after filter change | < 700 ms at 1M items | `web/e2e/bench.spec.ts`, opt-in (`BENCH_DATASET`, a dataset seeded by `tests/bench/browse_1m.sh`; `CID_BIN` for a ReleaseFast build): timed in the page, frame by frame, four changes back to back: 0.39–0.59 s with the machine under load (2026-10-12). Earlier figures of about 0.84 s were partly Playwright's own polling (it looks at 0, 20, 70, 170, 270 ms and then every 500 ms) |
| Gallery scrolling | 60 fps, no blank tiles after 200 ms | `web/e2e/bench.spec.ts`, opt-in (`BENCH_DATASET`, a dataset seeded by `tests/bench/browse_1m.sh`; `CID_BIN` for a ReleaseFast build): 60 fps, no blank step, under load as well since a next page leaves out the counts (2026-10-12; the next page is fetched two screens ahead) |
| Item drawer open | < 300 ms | `web/e2e/bench.spec.ts`, opt-in (`BENCH_DATASET`, a dataset seeded by `tests/bench/browse_1m.sh`; `CID_BIN` for a ReleaseFast build): p75 37 ms quiet, 100 ms under load |
| Compare two releases, summary visible | < 2 s at 1M annotations | server side only, in `tests/bench/browse_1m.sh`: about 1.0 s the first time a pair is compared, 51 ms after; not yet measured in the browser |
| JS bundle, first load | < 300 KB gzipped | `web/e2e/dashboard.spec.ts`, every e2e run |
| Accessibility | WCAG 2.2 AA; full keyboard navigation | axe (serious and critical findings) on the main pages in `web/e2e/dashboard.spec.ts`, in both themes; full keyboard use not yet tested |

There is no CI yet: the e2e suite and the benches run by hand (`CLAUDE.md`, "Build and
test").

---

## 8. Delivery phases

**Phase 1 — useful on day one**
Datasets home · Overview with auto card and "Use this dataset" · Browse for images and
tables (gallery + table, overlays for box/polygon/points/mask, filters, item drawer
with history) · Releases timeline and compare (summary + visual diff) · Files tab ·
shareable URLs · restricted blur and reveal log · preview worker for images and tables.

*Status:* built, except: the auto card is partial (counts, file types, class table,
split sizes and labelling policy only); Browse has no filter by an item's source
(camera, video, feed) yet; the Releases timeline is partial (message, date, author,
id, each release's item count and changes since the one before, and "not in git
yet" on a release the server has not written to the dataset repository, else a
link to its tag on GitLab or GitHub, a purged-items count, and its notes; no
quality numbers) and covers `main`
or the branch picked (any commit on it can be pinned).

*Delivered ahead of Phase 2:* table statistics. A CSV, Parquet or JSONL item opens as a
table in the drawer: rows, per-column type, range, distinct count and nulls, and its
first rows, built once per content hash by the preview worker.
A restricted dataset shows the shape only (rows, names, types, nulls) until a logged
reveal.

**Phase 2 — every media type**
Audio (waveform + transcript segments), video (player + segment/track timeline), text
(span highlights), PDFs · Health tab · row-level table diff · SQL console · card
completeness checklist · keyboard shortcuts everywhere.

*Built:* media-native items. Audio is sniffed (WAV, MP3, FLAC, Ogg, M4A) and its
waveform, drawn by ffmpeg, is its thumbnail, so tiles, mosaics and the blur rules treat
it like a picture; the drawer plays it beside the waveform, and plays video with its
poster. Anything else that is text opens as text: its first 64 KB, read with a ranged
GET (withheld in a restricted dataset until a logged reveal); a binary file says so in
words.

*Built (2026-11-24):* annotations on time and text (geometry in
`docs/data-model.md`). Under an audio or video item's player, each class's segments
lie on a lane of their own and the transcript reads as lines; a segment or a line
plays from where it starts, and the line being heard is marked. A text item's spans
are marked in their class's colour, counted in code points; a span past the first
64 KB shown is counted, a range that cannot be read is said, and the rest still show.

*Not built yet in Phase 2:* tracks drawn across a video's frames (boxes sharing
`attrs.track`), the Validator's health tiles (they wait on its report format), and the card completeness
checklist (it also needs card editing, a parked decision). The Health tab's own checks and the SQL console are built (§4.5, §4.3).

*Built:* the row-level table diff. Compare shows, under each modified CSV, Parquet or
JSONL file, its rows added and removed, with the rows themselves one click away (the
first 20 each way), or already open when ten rows or fewer changed; a table gets no
before/after picture, since it has none; it is the same answer `cid diff` prints. A table keyed in
`.cidkeys` also shows rows changed, cell by cell.

**Phase 3 — find anything**
Semantic search and "more like this" · embedding map with lasso filter · near-duplicate
and outlier explorer · saved views. None of it is built.

*Phase 3 maybe, decided then, not now:* advisory AI judgments (an AI judgment service) for
card-quality scoring or ranking label-error candidates — hidden when unconfigured,
advisory only, and never fed restricted content. Nothing in cid's core ever calls an
AI service (see non-goals in `CLAUDE.md`).

---

## 9. Acceptance tests (UX)

Each one is a test in `web/e2e/dashboard.spec.ts` unless marked otherwise.

- A dataset with one malformed CSV: browse works; the bad file shows its own error,
  in words, and can still be downloaded; nothing else is affected. (Automated on a
  small dataset; the 50 GB size is not.)
- A detection dataset: boxes are drawn on images in the gallery and drawer.
- Any view's URL, opened in a new browser, shows the same release, filters and item.
- Compare two releases: a changed box shows before and after on the same image.
- The `cid clone` command copied from "Use this dataset" works as pasted.
- For every action, "Show command" gives a `cid` command that does the same thing when
  run in a terminal. (Automated: a filtered Browse, a compare and a pinned commit,
  each command run and its folder or output checked.)
- With reduced motion on, no animation or transition runs on any page; both themes
  pass contrast checks (axe, in both themes).
- A restricted dataset: previews blurred until revealed; the reveal appears in Activity.
- Every page passes automated accessibility checks (axe) and full keyboard use. The
  axe part is automated for the main pages (serious and critical findings); full
  keyboard use is *not yet automated* (one test checks the tape by keyboard).

---

## Sources

Competitor claims (the 5 GB viewer limit, 100-row previews, paid private viewers) were
checked in 2025–2026 and move over time — **re-verify against the live products before
using any of them in marketing or docs.**

1. Hugging Face, Data Studio / Dataset Viewer docs — https://huggingface.co/docs/hub/data-studio ,
   https://huggingface.co/docs/hub/datasets-viewer
2. Hugging Face, SQL Console — https://huggingface.co/docs/hub/datasets-viewer-sql-console
3. HF forum: "The full dataset viewer is not available … only showing a preview" —
   https://discuss.huggingface.co/t/the-full-dataset-viewer-is-not-available-click-to-read-why-only-showing-a-preview-of-the-rows/153590
4. huggingface/datasets issue #8178 — https://github.com/huggingface/datasets/issues/8178
5. CUHK-CSE/wider_face on the Hub — https://huggingface.co/datasets/CUHK-CSE/wider_face
6. Roboflow, Dataset Health Check — https://docs.roboflow.com/datasets/versions/dataset-health-check
7. Kaggle, Usability Rating — https://www.kaggle.com/product-feedback/93922 ,
   https://www.kaggle.com/product-feedback/372061
8. DoltHub, Pull Requests — https://docs.dolthub.com/concepts/dolthub/prs
9. DoltHub, Dolt Workbench — https://www.dolthub.com/blog/2023-11-29-dolt-workbench/
10. Voxel51, FiftyOne App — https://docs.voxel51.com/user_guide/app.html
11. Nomic Atlas, visualizing embeddings —
    https://docs.nomic.ai/atlas/embeddings-and-retrieval/guides/how-to-visualize-embeddings
