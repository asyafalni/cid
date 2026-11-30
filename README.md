# cid · Controlled Iterative Datasets

**DVC lives inside git. Git lives inside cid.**

`cid` gives datasets what git gives code: history, releases, diffs and one-command
downloads — for any kind of data (images, video, audio, text, documents, tables, point
clouds) and the annotations on them. Where DVC bolts data onto git with pointer files
you must commit yourself, cid runs data natively and **writes git for you**: every
release lands in a paired git repository as one small, readable commit — dataset card,
release notes, stats — so the people who live in GitLab see every dataset release next
to their code, without git ever carrying the data.

```bash
cid clone cid@cidhub.com:your-org/datasets/speech-id   # no login: your SSH key
cd speech-id
cid checkout v1.3.0        # switch release; only changed files download
cid diff v1.2.0 v1.3.0     # what changed
```

And for people who produce data:

```bash
cid init cid@cidhub.com:your-org/datasets/calls --git git@gitlab.com:your-org/datasets/calls.git
cid add .
cid commit -m "Add March calls"    # instant, works offline
cid push
cid tag v1.0.0
```

Creating a dataset over SSH takes the Maintainer role on its git repository's project
on the server's GitLab (see [`docs/access.md`](docs/access.md)). Scripts and CI use a personal
token from the dashboard, in an https address: `cid clone https://ci:TOKEN@host/<dataset>`.

If you know git, you already know cid: `add`, `commit`, `push`, `pull`, `checkout`,
`status`, `log`, `diff` — same verbs, same meaning.

Programs and AI coding agents get the same commands as data: `--json` on any command,
`cid help --json` for all of them, and a one-page guide every server hands out at
`/llms.txt` ([`web/public/llms.txt`](web/public/llms.txt)). An agent's client can
also read datasets directly, through a read-only MCP door at `/mcp`
([`docs/access.md`](docs/access.md), "The MCP door").

Already versioning data with DVC, Git LFS or Hugging Face? What each habit becomes,
and how to bring a dataset in with its releases: [`docs/coming-from.md`](docs/coming-from.md).

## Install

The `cid` command, for Linux and macOS (x86-64 and arm64), with no root and no build:

```bash
curl -fsSL https://github.com/asyafalni/cid/releases/latest/download/install.sh | sh
```

It checks the download against the release's checksums, unpacks it under
`~/.local/share/cid` and links `~/.local/bin/cid`; running it again upgrades.
`CID_VERSION=v1.2.0` picks a release. (To run a build of your own instead,
build it as below.)

## Try it

One command runs a whole cid on your machine (the server with its dashboard, the
database and the file store), and a short walkthrough takes you from an empty folder
to two releases, a clone and the git record cid wrote:
[`deploy/compose/`](deploy/compose/README.md).

```bash
docker compose -f deploy/compose/docker-compose.yml up --build -d
```

## The dashboard

The cid server also serves a web dashboard for browsing, comparing and downloading
datasets. It shows media as media and every change between two versions, and every view
is a link. It changes no data. Two themes, Night flight and Daybreak, follow the system
or the switch in the top bar. Design: [`docs/dashboard.md`](docs/dashboard.md).

The screenshots are of the demo that [`deploy/compose/demo.sh`](deploy/compose/README.md#5-fill-it-with-the-demo)
loads into a fresh server: run it and you are looking at the same pages. Its street
photos are from Open Images, CC BY 2.0; [the credits](deploy/compose/demo/CREDITS.md)
name each author.

**Every dataset on the server**, led by its own previews (type tiles for data that is not visual),
with filters by kind, modality, file type and health beside them, and a search in the top bar
that narrows the cards as you type.

| Night flight | Daybreak |
|---|---|
| ![The datasets home in the dark theme: the search in the top bar, filters down the side, dataset cards](docs/screenshots/home-night.png) | ![The datasets home in the light theme](docs/screenshots/home-daybreak.png) |

**A dataset:** its owners and releases in the header, a look inside, and the exact `cid clone`
command for any format or subset.

![A dataset's overview: the release tape, eight of its photos with their boxes, the card with the release's notes, and the clone command](docs/screenshots/overview.png)

**Compare two releases of an annotated dataset:** a review pass, photo by photo, each
saying what changed. One opened: the boxes as the detector left them in v1.0 (dashed)
beside the reviewer's in v1.1, and every box's change in words.

![Comparing two releases: a photo of a bus opened large, its v1.0 boxes 40 pixels left of their objects beside v1.1's, and a table naming each box's change: a truck renamed car, every box moved 40 px right, by the reviewer](docs/screenshots/compare-annotations.png)

**Compare a table:** the rows added, removed and changed, cell by cell, computed on the
server.

![Comparing two releases of a CSV file: one row added, and one changed from 77 to 79 in its noise_db column](docs/screenshots/compare-table-rows.png)

**Browse a release**, with an item open: its boxes, each one's class, author and
labelling policy, then its size, dimensions, hash and history.

| Night flight | Daybreak |
|---|---|
| ![Browsing an annotated dataset in the dark theme, a photo of a bus open with its boxes](docs/screenshots/browse-night.png) | ![The same in the light theme](docs/screenshots/browse-daybreak.png) |

**Sign-in** with GitLab, or with the server's token when GitLab sign-in is not set up;
and where an unknown address lands.

| Sign-in | Lost in the clouds |
|---|---|
| ![The sign-in page](docs/screenshots/signin.png) | ![The 404 page: Lost in the clouds](docs/screenshots/lost-in-the-clouds.png) |

## Status

**Pre-release.** The schema and protocols still change freely; the repo goes public at
the first usable release. What it will hold: [`CHANGELOG.md`](CHANGELOG.md). Design docs: [`CLAUDE.md`](CLAUDE.md) (rules and invariants),
[`docs/data-model.md`](docs/data-model.md), [`docs/access.md`](docs/access.md),
[`docs/git-repository.md`](docs/git-repository.md),
[`docs/dashboard.md`](docs/dashboard.md).

Stack: CLI and server in Zig; history in TimescaleDB; files in SeaweedFS (S3 API);
dashboard in React + TypeScript, embedded in the server binary.

## Build

```bash
pnpm --dir web install
pnpm --dir web build                          # the dashboard, embedded by zig build
zig build                                     # the cid binary, libduckdb beside it
zig build test                                # unit tests, no services
docker compose -f docker-compose.test.yml up -d
zig build integration                         # against TimescaleDB + SeaweedFS
```

More in [`CLAUDE.md`](CLAUDE.md), "Build and test", and [`web/README.md`](web/README.md).

## Name

A tribute to the engineer who builds the airship in every classic JRPG — the tinkerer
who keeps the machine running. Always lower case `cid`. It is not an IPFS "CID"
(content identifier), though both deal in content hashes. Depending on the day, it may
also stand for *Clean, Inspected Datasets* (a release passed validation) or
*Corrupted Items Detected* (the validator found broken files) — officially, always
**Controlled Iterative Datasets**.

## License

[GPL-2.0-only](LICENSE) — exactly like git.
