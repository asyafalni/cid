# Changes

What each release of cid brings, newest first. A release is a tag `vX.Y.Z` on
this repository; its binaries, for Linux and macOS on x86-64 and arm64, are on
the release's page, and `install.sh` installs them (see the README).

## v0.2.1 (2026-12-01)

No schema change: a v0.1 server takes this binary as it is (`cid admin
migrate` has nothing to do).

The tag v0.2.0 exists, on the commit before this one, with no release: it was
pushed before its last check finished, and that check found the fault below.
Releases never move, so the fix is v0.2.1.

- **Fixed: a push cut off by a lost share could never finish.** When the file
  store came back listing a large file's uploaded pieces but had lost them with
  the share, every `cid push` after it failed. Now, once those pieces have
  failed to read back on every try (about 20 s), the server drops them and the
  next `cid push` sends them again. A store that is down longer than that
  costs a re-upload, never data.

### Changed

- **`cid tag` on a branch releases that branch**, as git tags what you have
  checked out. Before, a folder on a branch released main's head without a
  word. It now releases the branch's commit and says so. The default release
  (what `cid clone` gets, the card, the MCP door) is still the newest made on
  main, so a release made on a branch is cloned only by its name.
- **The datasets home leads with the list.** The search moved into the top bar,
  where every other page has it, and still narrows the cards as you type (on a
  phone, a row of its own under the bar). The sky sits at the foot of the
  screen and draws you into its clouds as the page scrolls; with reduced motion
  it holds still.

### Fixed

- **One server under many people at once.** A load test (`tests/bench/load.sh`:
  clones, pulls, pushes and dashboard pages, all at once, every clone checked)
  found three faults, all fixed. A page could answer 503 while another
  version's index was being built. Many clones of a version not yet prepared
  each built its download file. Pushes of small files took the server past its
  512 MB budget. Under the same load the server now peaks at 156-181 MB, 242 MB
  at three times that.
- **A failed release could leave the server unable to build any browse index**
  (each then waited 90 s and answered 503) until it restarted.
- **A file with a tab or a line break in its name** made `cid status` and `cid
  add` call `.cid/` unreadable. `add` now refuses it by name and `status` lists
  it.
- **`cid checkout` or `cid pull` between versions where a path is a file in one
  and a folder in the other** stopped halfway, blaming a hash check. The old
  shape now goes first, and a file of your own in the way is refused before
  anything is touched.
- **A push cut off after the server recorded it** left the folder stuck: `push`
  said it was behind and `pull` found nothing. Such a commit now counts as
  pushed.
- **`cid clone` into an existing empty folder** is accepted, and `--format` on a
  file dataset is refused instead of ignored.
- **The server image's build** no longer fails now and then on a dependency
  fetch, and the stack starts again after a restart when the store answers
  late.

### Faster

- **A browse page with no filter at 1M items: 0.39 s to 0.14 s.** Its counts
  are worked out once per version and kept.
- **A page filtered to a numeric range: 0.64 s to 0.52 s.**
- Releases are built ReleaseSafe (bounds and overflow checked; a crash names
  the request it was handling). Measured at 1M items it costs a release about
  15% more server CPU and nothing a person sees.

## v0.1.1 (2026-11-30)

- **Fixed: v0.1.0's binaries could crash** ("Illegal instruction", exit 132)
  on any processor but the one GitHub built them on: they were built for that
  machine's own processor, an AMD Zen 4, and `cid clone` stopped at its first
  file on an Intel one. Releases are now built for the oldest processor of
  their kind (any x86-64 of the last fifteen years, any arm64), and each Linux
  build is run on an emulated old processor before anything is published. The
  server image is built the same way. Hashing is a little slower than a build
  for one's own processor (about 0.6 s a gigabyte instead of 0.4), still faster
  than disks read. If v0.1.0 crashed for you, install again.

## v0.1.0 (2026-11-30)

The first release: everything below is new.

Before 1.0 the database schema, the wire protocol and the storage layout may
still change between releases. `cid admin migrate` moves a server's database
forward; nothing moves backward.

### Versioning any data, the way git versions code

- **The everyday commands are git's, with git's meanings**: `clone`, `pull`,
  `checkout`, `status`, `log`, `diff`, and for people who produce data `add`,
  `commit`, `push`. A staging area like git's; `commit -a`; `restore`
  and `restore --staged`; `commit` works offline and takes about 100 ms for
  100,000 changes.
- **No login: your SSH key is your identity**, as for git. If you can open the
  dataset's GitLab (or GitHub) project, you can clone the dataset. Scripts and
  CI use a personal token in an https address; a machine can have a deploy key
  of its own on one dataset.
- **Releases** (`cid tag v1.0.0 -m "what it is"`) never move, and each can be
  rebuilt from history exactly: `cid admin verify` checks its manifest's hash.
- **Branches and merges** (`cid branch`, `cid merge`), and `pull` putting your
  unpushed commits on top of someone else's when you changed different files.
  When you both changed the same file, it lists the conflicts and stops; you
  decide each with `--mine` or `--theirs`. Nothing is merged silently.
- **Every file is hash-checked** (BLAKE3) on its way into a folder, stored once,
  and uploaded only if the server lacks it. A push or a clone that is cut off
  finishes when run again; files over 64 MB go up in pieces.
- **Two kinds of dataset and a model**: a file dataset is any files in folders;
  an annotated dataset holds items and their annotations (boxes, polygons,
  points, masks, transcripts, time segments, text spans), written by an
  annotation platform through the server's API; a model is a training run's
  files, and its releases can say which dataset release they were trained on.
- **Exports of an annotated dataset**: `cid clone --format yolo|coco|voc|jsonl`,
  narrowed with `--split` and `--class`. YOLO folders load as they are in
  Ultralytics and FiftyOne; COCO and VOC folders load in FiftyOne (checked on
  every push against the real FiftyOne).
- **Row-level diffs** of CSV, Parquet and JSONL tables: rows added and removed,
  and rows changed cell by cell when a table's key is named in `.cidkeys`.
- **Git writes itself**: every dataset is paired with a git repository, and each
  release lands there as one small commit and tag (dataset card, release notes,
  statistics), so the people who live in GitLab see it next to their code.
  Git never carries the data.
- **Programs and AI coding agents**: `--json` on every command, `cid help
  --json`, exit codes with one meaning each, and a one-page guide at `/llms.txt`.
- **Coming from DVC or Git LFS**: `deploy/import-tags.sh` brings a repository in
  with every git tag as a release (checked against the real tools).

### A dashboard better than a hub's dataset page

- **Every dataset on the server**: cards led by their own pictures (or a drawing
  of each file type), a sidebar of filters as chips with their counts (kind,
  modality, file type, size, releases, access, health, and the path as a tree),
  starred and recently viewed, sorted by newest push, name, size, items or
  how much each is read.
- **Search, on every page** (`/` or Ctrl K): ranked, a typo forgiven, saying why
  each result matched; it finds names, descriptions, classes, file types,
  owners, release notes and commit messages, takes filter words such as
  `kind:model` or `modality:audio`, and jumps into a dataset's releases, tabs and
  files.
- **Browse a version** as a gallery, table or list, with annotations drawn over
  pictures, audio and video played, PDFs paged, tables' rows filtered and charted
  by column, and filters for split, class, type, annotation count, attribute,
  identity, size, author, policy and number ranges. A SQL console reads a version.
- **Compare any two versions**: files, rows and annotations added, changed and
  removed, pictures side by side, and every box's change in words.
- **Health**: cid's own checks of a version (splits kept apart, duplicates,
  empty files, class balance, boxes inside their images), and the
  distributions behind them.
- **Use this dataset**: the exact `cid clone` command for any format or subset,
  its size summed exactly, and tabs for Hugging Face libraries, FiftyOne and an
  AI agent.
- **Restricted datasets**: previews blurred on the server until a logged reveal,
  table rows and text withheld, every read of their content logged.
- Two themes, keyboard shortcuts on every tab, every view a link, and an
  accessibility check (axe) of every page in both themes.

### Reading cid from other tools

- **Hugging Face clients, unchanged**: `HF_ENDPOINT` and `HF_TOKEN` set, and
  `load_dataset`, `snapshot_download` or `from_pretrained` read a cid dataset or
  model at any release (read only; checked against the real libraries).
- **An MCP door** at `/mcp`: nine read-only tools for an agent's client, under
  the caller's own access.

### Running a server

- One binary for the CLI and the server, with DuckDB beside it; TimescaleDB for
  history, SeaweedFS (S3) for files, an OpenSSH front door that only
  authenticates.
- `deploy/compose/` runs all of it on one machine, with a walkthrough and a demo;
  `deploy/nas/` keeps the files on a network share; `deploy/proxy/` has Caddy and
  nginx configs. `cid admin gc` cleans up unreferenced files, `cid admin purge`
  erases one content, logged.
- Measured at a million items: a release in under a minute, a browse page in
  0.2 to 0.4 s, a compare in about 1 s; at a thousand datasets, the home page's
  listing in 0.05 s and about 51 KB over the wire.

### Security

- Fixed before release, on 2026-11-27: a hash learned elsewhere could fetch a
  file, or its thumbnail, through a dataset that did not hold it (downloads and
  thumbnails were not scoped to the dataset). Any server built from a commit
  before `e3831ca` should be rebuilt.
- The tokens and keys written in `deploy/compose/` and the tests
  (`cid-local-token`, `e2e-dashboard-token`, `cid-test-secret` and the like)
  are public defaults for a machine that only listens to itself. Set your own
  before anyone else can reach a server.
