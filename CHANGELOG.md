# Changes

What each release of cid brings, newest first. A release is a tag `vX.Y.Z` on
this repository; its binaries, for Linux and macOS on x86-64 and arm64, are on
the release's page, and `install.sh` installs them (see the README).

## v0.1.1 (not tagged yet)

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
