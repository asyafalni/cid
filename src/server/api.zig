//! The cid server API, v0: pure request handlers, HTTP-free so the
//! integration tests exercise them directly. serve.zig maps HTTP onto
//! `handle`. All responses are JSON (the same shapes `--json` prints).
//!
//! Routes (dataset names contain '/', so actions sit behind '/-/'):
//!   GET  /v0/ping
//!   POST /v0/datasets                         {name, kind, git_url}
//!   GET  /v0/datasets/<name>/-/head?branch=main
//!   GET  /v0/datasets/<name>/-/log?branch=main
//!   POST /v0/datasets/<name>/-/check-hashes   {hashes:[hex]}
//!   POST /v0/datasets/<name>/-/push           {branch, commits:[…]}
//!   GET  /v0/datasets/<name>/-/version/<commit>   presigned version file
//!   GET  /v0/datasets/<name>/-/compare/<a>/<b>    presigned diff file
//!   GET  /v0/datasets/<name>/-/browse[/size|/dir|/compare]?commit=…
//!   POST /v0/datasets/<name>/-/downloads      {hashes:[hex]}
//!
//! v0 auth is one bearer token for everything; the SSH front door and
//! per-dataset scoping replace it (docs/access.md). Not for production.
//!
//! Database access is nilo_sql: a pooled Db shared across nilo's threads,
//! each query under the caller's Scope (the request's Ctx in serve.zig, a
//! Run in tests and admin commands).

const std = @import("std");
const repeat = @import("../util/repeat.zig").repeat;
const dbx = @import("../store/db.zig");
const parallel = @import("../util/parallel.zig");
const blob = @import("../store/blob.zig");
const card_mod = @import("../core/card.zig");
const release_mod = @import("../core/release.zig");
const git_writer = @import("../gitrepo/writer.zig");
const auth = @import("../access/auth.zig");
const host_mod = @import("../access/host.zig");
const keys_mod = @import("../access/keys.zig");
const preview_worker = @import("../preview/worker.zig");
const duck = @import("../store/duck.zig");
const table_stats = @import("../tabular/stats.zig");
const rowdiff_mod = @import("../tabular/rowdiff.zig");
const table_keys = @import("../tabular/keys.zig");
const table_rows = @import("../tabular/rows.zig");
const hf = @import("hf.zig");
const browse_mod = @import("browse/browse.zig");
const console_mod = @import("browse/console.zig");
const bundle_mod = @import("../export/bundle.zig");
const versions = @import("../core/version.zig");
const health_mod = @import("../core/health.zig");
const derived = @import("../core/derived.zig");
const nilo = @import("nilo_http");
const token_mod = @import("../access/token.zig");
const Uuid = @import("../util/uuid7.zig").Uuid;
const content_hash = @import("../util/hash.zig");

pub const Deps = struct {
    db: *dbx.sql.Db,
    s3: *blob.Client,
    io: std.Io,
    /// The static full-access token (CI fallback; empty disables it).
    token: []const u8,
    /// Verifies SSH-issued scoped tokens when set (CID_TOKEN_SECRET).
    token_secret: ?[]const u8 = null,
    /// When set, releases are written to the dataset repository right
    /// after tagging; otherwise git_writes rows wait for
    /// 'cid admin git <dataset> --resync'.
    git: ?git_writer.Config = null,
    /// The host the dashboard signs people in with, when configured (the
    /// sign-in page asks): "Sign in with GitLab" or "with GitHub".
    signin: ?host_mod.Kind = null,
    /// The Content-Security-Policy of an embed page (`/embed/…`): the
    /// dashboard itself and the origins CID_EMBED_ORIGINS names may frame
    /// it. Null: no other site may frame any page (the default).
    embed_csp: ?[]const u8 = null,
    /// The host the server takes access from (CID_GITLAB_* or
    /// CID_GITHUB_*; docs/access.md): members synced from it, and asked
    /// at creation whether the creator owns the dataset's repository.
    host: ?host_mod.Config = null,
    /// The server's one DuckDB database for browse queries,
    /// confined to browse_dir, opened by `cid admin serve`: every query
    /// takes a connection, so one memory ceiling covers them all at once.
    /// Index builds and row diffs, one at a time each, use a one-thread
    /// database of their own. Null in tests and admin commands.
    duck: ?*duck.Db = null,
    /// Lets `browse.at_once` queries into `duck` at a time (browseQuery);
    /// set with it by `cid admin serve`, null where queries run in place.
    browse_gate: ?*nilo.Gate = null,
    /// Lets `landings_at_once` large uploads land at a time (admit).
    landing_gate: ?*nilo.Gate = null,
    /// Lets `small_landings_at_once` small uploads land at a time (admit).
    small_landing_gate: ?*nilo.Gate = null,
    /// Files in flight: a release's manifest on its way to storage, the two
    /// tables a row diff compares (DuckDB is confined to it then).
    work_dir: []const u8 = "/tmp/cid-work",
    /// Files larger than this go up in pieces of this size, each its own
    /// presigned PUT, so no file is too large and a push that stops picks
    /// up at the first missing piece (tests lower it).
    piece_bytes: u64 = 64 * 1024 * 1024,
    /// The waits between tries at landing an upload (admit); tests shorten
    /// them.
    landing_waits_ms: []const u32 = &landing_waits_ms,
    /// One row diff at a time, server-wide: DuckDB work never scales with
    /// requests (each answer is cached, so this is rarely contended).
    rowdiff_busy: std.atomic.Value(bool) = .init(false),
    /// A table being converted for its rows view (one at a time).
    table_busy: std.atomic.Value(bool) = .init(false),
    /// A SQL console query running (one at a time, beside Browse's).
    console_busy: std.atomic.Value(bool) = .init(false),
    /// The server's browse indexes, two Parquet files per version
    /// (named by commit id), kept here and in storage for releases.
    browse_dir: []const u8 = "/tmp/cid-browse",
    /// How many indexes the folder keeps; the least recently built go.
    browse_cache_max: u32 = 32,
    /// One index build at a time, server-wide; a request waits its turn
    /// (takeSlot).
    browse_building: std.atomic.Value(bool) = .init(false),
    /// The version files being built right now (ensureVersionFile), by
    /// commit, kind and subset: a second request for one waits for it
    /// instead of building it again. Keys are `gpa`'s.
    version_building: std.StringArrayHashMapUnmanaged(void) = .empty,
    version_building_lock: nilo.Mutex = .init,
    /// For memory that outlives no single step but must not grow with a
    /// dataset: each batch of a streamed index build.
    gpa: std.mem.Allocator,
    /// Set by `cid admin serve`: DuckDB work goes to nilo's thread pool
    /// (nilo ADR 013) so the fiber's thread keeps serving meanwhile. Tests
    /// and admin commands, which have no engine, run it in place.
    offload: bool = false,
};

/// A DuckDB connection for one browse query: to the server's shared
/// database when there is one, else to a database of its own.
pub fn duckFor(arena: std.mem.Allocator, deps: *Deps, dir: []const u8) HandleError!duck.Db {
    if (deps.duck) |shared| return shared.connect() catch error.Storage;
    return duck.Db.open(arena, .{ .allowed_dir = dir, .threads = browse_mod.query_threads }) catch error.Storage;
}

/// A query on the server's shared browse database, `browse.at_once` at a
/// time: the rest wait their turn, in order. A query at 1M items takes a
/// good part of the database's one memory ceiling, so four at once ran out
/// of it and answered 500; each already has both of DuckDB's threads, so
/// running them together is never faster.
pub fn browseQuery(deps: *Deps, comptime func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) HandleError!@typeInfo(@typeInfo(@TypeOf(func)).@"fn".return_type.?).error_union.payload {
    if (deps.browse_gate) |gate| gate.enter() catch return error.Storage; // the request went away
    defer if (deps.browse_gate) |gate| gate.leave();
    return offload(deps, func, args) catch |err| duckErr(err);
}

/// Runs `func` on the server's blocking pool when serving, in place
/// otherwise.
fn offload(deps: *const Deps, comptime func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) @typeInfo(@TypeOf(func)).@"fn".return_type.? {
    if (deps.offload) return nilo.blocking(func, args);
    return @call(.auto, func, args);
}

/// Who owns a dataset, in the words of the host the server takes access
/// from: "the Maintainer role on GitLab", "Admin or Maintain on GitHub", or
/// cid's own level on a server that grants access by hand.
fn ownerRole(deps: *const Deps) []const u8 {
    const h = deps.host orelse return "maintain access, granted by the administrator";
    return switch (h.kind()) {
        .gitlab => "the Maintainer role on GitLab",
        .github => "Admin or Maintain on GitHub",
    };
}

/// The dashboard's sign-in, as its button says.
fn signInWords(deps: *const Deps) []const u8 {
    const kind = deps.signin orelse return "the sign-in";
    return switch (kind) {
        .gitlab => "'Sign in with GitLab'",
        .github => "'Sign in with GitHub'",
    };
}

pub const Response = struct {
    status: std.http.Status,
    /// JSON, arena-owned.
    body: []const u8,
};

pub const presign_secs = 15 * 60;

pub fn handle(
    arena: std.mem.Allocator,
    deps: *Deps,
    scope: anytype,
    method: []const u8,
    target: []const u8,
    auth_header: ?[]const u8,
    body: []const u8,
) Response {
    return handleAs(arena, deps, scope, method, target, .{ .header = auth_header }, body);
}

/// Who is asking: a bearer token (static, or SSH-issued and scoped), or a
/// dashboard session's account (`gitlab:<id>`). A session carries identity
/// only; what it may read or write comes from the `access` table on every
/// request, the same table an SSH token is minted from.
pub const Caller = struct {
    header: ?[]const u8 = null,
    account: ?[]const u8 = null,
    /// The account came from a personal token, not a dashboard session:
    /// it may do what the person may, except manage their tokens.
    personal: bool = false,
};

pub fn handleAs(
    arena: std.mem.Allocator,
    deps: *Deps,
    scope: anytype,
    method: []const u8,
    target: []const u8,
    caller: Caller,
    body: []const u8,
) Response {
    return handleInner(arena, deps, scope, method, target, caller, body) catch |err| switch (err) {
        error.OutOfMemory => errorResponse(arena, .internal_server_error, "out of memory", "Try again."),
        error.Db => errorResponse(arena, .internal_server_error, "database error", "Check the server logs, then try again."),
        error.Storage => errorResponse(arena, .internal_server_error, "storage error", "Check the server logs, then try again."),
        error.BadRequest => errorResponse(arena, .bad_request, "the request body is not what this route expects", "Update cid and try again."),
        error.Collected => errorResponse(arena, .unprocessable_entity, "a file was cleaned up from storage while this ran", "Run the same command again; it uploads the file again."),
    };
}

/// `Collected`: cleanup (`cid admin gc`) took a file this request was
/// recording; nothing was recorded, and a retry uploads it again.
pub const HandleError = error{ OutOfMemory, Db, Storage, BadRequest, Collected };

fn handleInner(
    arena: std.mem.Allocator,
    deps: *Deps,
    scope: anytype,
    method: []const u8,
    target: []const u8,
    given: Caller,
    body: []const u8,
) HandleError!Response {
    // A personal token (Bearer, or the password of git-style Basic
    // credentials) becomes its maker's account here, before anything else
    // looks: from then on it is that person, as a session would be.
    const caller = switch (try resolveCaller(arena, deps, scope, given)) {
        .caller => |c| c,
        .refused => |r| return r,
    };
    const auth_header = caller.header;
    if (eql(method, "GET") and eql(target, "/v0/ping"))
        return json(arena, .ok, .{ .ok = true });
    // Public: the sign-in page asks which ways in this server offers.
    if (eql(method, "GET") and eql(target, "/v0/auth/config"))
        return json(arena, .ok, .{ .gitlab = deps.signin == .gitlab, .github = deps.signin == .github, .embed = deps.embed_csp != null });
    if (eql(method, "GET") and eql(target, "/v0/me")) return me(arena, deps, scope, caller);
    if (std.mem.startsWith(u8, target, "/v0/me/keys")) return myKeys(arena, deps, scope, caller, method, target, body);
    if (std.mem.startsWith(u8, target, "/v0/me/tokens")) return myTokens(arena, deps, scope, caller, method, target, body);

    if (eql(method, "POST") and eql(target, "/v0/datasets")) {
        if (caller.personal)
            return errorResponse(arena, .forbidden, "a personal token cannot create a dataset", try std.fmt.allocPrint(arena, "Run 'cid init' with your SSH key (an owner of its repository may: {s}), or ask the administrator.", .{ownerRole(deps)}));
        // The dataset's name is in the body; createDataset checks scope.
        return createDataset(arena, deps, scope, auth_header, body);
    }
    // The listing, whole or lean (`?mosaic=0`: no thumbnail links, which
    // are most of its bytes; the home page asks for those of the cards it
    // draws, below), and the cards' thumbnails for a page of names.
    const lean = eql(target, "/v0/datasets?mosaic=0");
    // The dashboard's listing: lean, and without the words search reads
    // (a card's purpose, release notes, commit messages), which are most
    // of what is left; a search box asks for those when it is first used
    // (`?words=only`), and the cards drawn get theirs with their pictures.
    const bare = eql(target, "/v0/datasets?mosaic=0&words=0");
    const words_only = eql(target, "/v0/datasets?words=only");
    const mosaics = eql(method, "POST") and eql(target, "/v0/mosaics");
    if ((eql(method, "GET") and (eql(target, "/v0/datasets") or lean or bare or words_only)) or mosaics) {
        var only: []const []const u8 = &.{};
        if (mosaics) {
            const req = parseBody(struct { names: []const []const u8 }, arena, body) orelse return error.BadRequest;
            if (req.names.len == 0 or req.names.len > mosaic_names) return error.BadRequest;
            only = req.names;
        }
        // Listing crosses datasets, so a per-dataset token cannot do it:
        // the static token only, until OAuth brings account-level views.
        const opts: Listing = .{ .links = !(lean or bare or words_only), .words = !bare, .words_only = words_only, .only = only };
        if (tokenOk(deps.token, auth_header)) return listDatasets(arena, deps, scope, null, opts);
        if (caller.account) |account| return listDatasets(arena, deps, scope, account, opts);
        return errorResponse(arena, .unauthorized, "listing needs you signed in", try std.fmt.allocPrint(arena, "Run the sign-in again: {s} on the dashboard, or the server token.", .{signInWords(deps)}));
    }

    // A file by its path, across the datasets the caller may read.
    if (eql(method, "GET") and std.mem.startsWith(u8, target, "/v0/files?")) {
        const files_route: DatasetRoute = .{ .name = "", .action = "files", .query = target["/v0/files?".len..] };
        // A form's '+' is a space, before the percent signs are undone.
        const q = if (files_route.queryParam("q")) |raw| blk: {
            const copy = try arena.dupe(u8, raw);
            std.mem.replaceScalar(u8, copy, '+', ' ');
            break :blk std.Uri.percentDecodeInPlace(copy);
        } else "";
        if (tokenOk(deps.token, auth_header)) return findFiles(arena, deps, scope, null, q);
        if (caller.account) |account| return findFiles(arena, deps, scope, account, q);
        return errorResponse(arena, .unauthorized, "finding files needs you signed in", try std.fmt.allocPrint(arena, "Run the sign-in again: {s} on the dashboard, or the server token.", .{signInWords(deps)}));
    }

    const route = parseDatasetRoute(target) orelse
        return errorResponse(arena, .not_found, "no such route", "Update cid and try again.");

    // Owners' actions need a maintain-scoped token (Maintainer), writes a
    // write one (Developer), reads a read one (Reporter).
    const needed: token_mod.Level = if (eql(route.action, "tag") or
        eql(route.action, "branch") or eql(route.action, "merge") or eql(route.action, "deploy-keys") or
        (eql(method, "PUT") and eql(route.action, "card")))
        .maintain
    else if (eql(route.action, "push") or eql(route.action, "check-hashes") or
        eql(route.action, "commit") or eql(route.action, "register-items") or
        eql(route.action, "policy"))
        .write
    else
        .read;
    if (!authorized(arena, deps, scope, caller, route.name, needed)) {
        if (needed == .maintain and authorized(arena, deps, scope, caller, route.name, .write))
            return errorResponse(arena, .forbidden, try std.fmt.allocPrint(arena, "only the dataset's owners ({s} on its repository) tag, branch, merge, edit the card and manage deploy keys", .{ownerRole(deps)}), "Ask an owner of the dataset's repository to do it, or for that role.");
        return errorResponse(arena, .unauthorized, "missing, wrong or expired token for this dataset", "Run the command again; cid fetches a fresh token over SSH. CI: check CID_TOKEN.");
    }

    const ds = lookupDataset(arena, deps, scope, route.name) orelse
        return errorResponse(arena, .not_found, "no such dataset", "Run 'cid init' to create it, or check the address.");

    // A restricted dataset's annotations and listings are its content too,
    // like its clear bytes (which `downloads` logs): reading them is
    // logged, before anything is served (invariants 11 and 20).
    if (ds.restricted and eql(method, "GET")) if (try restrictedRead(arena, route)) |read|
        try logActivity(arena, deps, scope, ds, try actorOf(arena, deps, caller), read.action, read.ref, null);

    if (eql(method, "GET") and eql(route.action, "text"))
        return textHead(arena, deps, scope, ds, route.queryParam("hash") orelse "", route.queryParam("bytes"));
    if (eql(method, "GET") and eql(route.action, "pages"))
        return pdfPages(arena, deps, scope, ds, route.queryParam("hash") orelse "");
    if (eql(method, "GET") and eql(route.action, "table"))
        return tableStats(arena, deps, scope, ds, route.queryParam("hash") orelse "");
    if (eql(method, "GET") and eql(route.action, "rows"))
        return tableRows(arena, deps, scope, ds, route);
    if (eql(route.action, "deploy-keys"))
        return deployKeys(arena, deps, scope, caller, ds, method, route, body);
    if (eql(method, "GET") and eql(route.action, "health"))
        return health(arena, deps, scope, ds, route);
    if (eql(method, "GET") and eql(route.action, "pending"))
        return pending(arena, deps, scope, ds, route);
    if (eql(method, "POST") and eql(route.action, "sql"))
        return sqlConsole(arena, deps, scope, ds, body);
    if (eql(method, "GET") and eql(route.action, "browse"))
        return browse(arena, deps, scope, ds, route);
    if (eql(method, "GET") and eql(route.action, "browse/size"))
        return browseSize(arena, deps, scope, ds, route);
    if (eql(method, "GET") and eql(route.action, "browse/dir"))
        return browseDir(arena, deps, scope, ds, route);
    if (eql(method, "GET") and eql(route.action, "browse/compare"))
        return browseCompare(arena, deps, scope, ds, route);
    if (eql(method, "POST") and eql(route.action, "rowdiff"))
        return rowDiff(arena, deps, scope, ds, body);
    if (eql(method, "POST") and eql(route.action, "last-change"))
        return lastChange(arena, deps, scope, ds, body);
    if (eql(method, "GET") and eql(route.action, "history"))
        return history(arena, deps, scope, ds, route.queryParam("path") orelse "");
    if (eql(method, "POST") and eql(route.action, "reveal"))
        return reveal(arena, deps, scope, caller, ds, body);
    if (eql(method, "GET") and eql(route.action, "activity"))
        return activity(arena, deps, scope, caller, ds, route);
    if (eql(route.action, "star") and (eql(method, "PUT") or eql(method, "DELETE")))
        return star(arena, deps, scope, caller, ds, eql(method, "PUT"));
    if (eql(method, "GET") and eql(route.action, "info"))
        return datasetInfo(arena, deps, scope, ds);
    if (eql(method, "GET") and eql(route.action, "overview"))
        return overview(arena, deps, scope, caller, ds, try param(arena, route, "release"), try param(arena, route, "commit"), (try param(arena, route, "branch")) orelse "main");
    if (eql(method, "GET") and eql(route.action, "head"))
        return head(arena, deps, scope, ds, route.queryParam("branch") orelse "main");
    if (eql(method, "GET") and eql(route.action, "log"))
        return log(arena, deps, scope, ds, route.queryParam("branch") orelse "main");
    if (eql(method, "POST") and eql(route.action, "check-hashes"))
        return checkHashes(arena, deps, scope, ds, body);
    if (eql(method, "POST") and eql(route.action, "push"))
        return push(arena, deps, scope, caller, ds, body);
    if (eql(method, "GET") and std.mem.startsWith(u8, route.action, "compare/"))
        return compare(arena, deps, scope, ds, route.action["compare/".len..]);
    if (eql(method, "GET") and std.mem.startsWith(u8, route.action, "version/"))
        return versionFile(arena, deps, scope, ds, route.action["version/".len..], route);
    if (eql(method, "POST") and eql(route.action, "downloads"))
        return downloads(arena, deps, scope, caller, ds, body);
    if (eql(method, "POST") and eql(route.action, "thumbs"))
        return thumbs(arena, deps, scope, ds, body);
    if (eql(method, "POST") and eql(route.action, "tag"))
        return tag(arena, deps, scope, caller, ds, body);
    if (eql(method, "GET") and eql(route.action, "releases"))
        return releases(arena, deps, scope, ds);
    if (eql(method, "GET") and eql(route.action, "resolve"))
        return resolveVersion(arena, deps, scope, ds, try param(arena, route, "rev"));
    if (eql(method, "POST") and eql(route.action, "branch"))
        return branchCreate(arena, deps, scope, caller, ds, body);
    if (eql(method, "GET") and eql(route.action, "branches"))
        return branches(arena, deps, scope, ds);
    if (eql(method, "POST") and eql(route.action, "merge"))
        return merge(arena, deps, scope, caller, ds, body);
    if (eql(method, "POST") and eql(route.action, "commit"))
        return serverCommit(arena, deps, scope, caller, ds, body);
    if (eql(method, "POST") and eql(route.action, "register-items"))
        return registerItems(arena, deps, scope, ds, body);
    if (eql(method, "POST") and eql(route.action, "policy"))
        return policyCreate(arena, deps, scope, ds, body);
    if (eql(method, "GET") and eql(route.action, "policies"))
        return policies(arena, deps, scope, ds);
    if (eql(method, "GET") and eql(route.action, "card"))
        return cardGet(arena, deps, scope, ds);
    if (eql(method, "PUT") and eql(route.action, "card"))
        return cardPut(arena, deps, scope, caller, ds, body);

    return errorResponse(arena, .not_found, "no such route", "Update cid and try again.");
}

// ---------------------------------------------------------------------------
// Routing helpers
// ---------------------------------------------------------------------------

const DatasetRoute = struct {
    name: []const u8,
    action: []const u8, // "push", "version/<id>", …
    query: []const u8, // raw query string, no '?'

    fn queryParam(self: *const DatasetRoute, key: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, self.query, '&');
        while (it.next()) |pair| {
            const q = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, pair[0..q], key)) return pair[q + 1 ..];
        }
        return null;
    }
};

fn parseDatasetRoute(target: []const u8) ?DatasetRoute {
    const prefix = "/v0/datasets/";
    if (!std.mem.startsWith(u8, target, prefix)) return null;
    const rest = target[prefix.len..];
    const sep = std.mem.indexOf(u8, rest, "/-/") orelse return null;
    const after = rest[sep + 3 ..];
    const q = std.mem.indexOfScalar(u8, after, '?') orelse after.len;
    return .{
        .name = rest[0..sep],
        .action = after[0..q],
        .query = if (q < after.len) after[q + 1 ..] else "",
    };
}

fn tokenOk(expected: []const u8, auth_header: ?[]const u8) bool {
    if (expected.len == 0) return false;
    const h = auth_header orelse return false;
    if (!std.mem.startsWith(u8, h, "Bearer ")) return false;
    const got = h["Bearer ".len..];
    if (got.len != expected.len) return false;
    var diff: u8 = 0;
    for (got, expected) |a, b| diff |= a ^ b;
    return diff == 0;
}

/// The account a scoped token was minted for, if the header holds a valid
/// one (never for the static token, which names nobody).
fn tokenAccount(arena: std.mem.Allocator, deps: *Deps, auth_header: ?[]const u8) ?[]const u8 {
    const secret = deps.token_secret orelse return null;
    const h = auth_header orelse return null;
    if (!std.mem.startsWith(u8, h, "Bearer ") or tokenOk(deps.token, h)) return null;
    const now: u64 = @intCast(@max(0, std.Io.Timestamp.now(deps.io, .real).toSeconds()));
    const claims = token_mod.verify(arena, secret, h["Bearer ".len..], now) catch return null;
    return claims.account;
}

/// Static token: everything. Scoped token: this dataset, this level or
/// higher, not expired.
pub fn authorized(
    arena: std.mem.Allocator,
    deps: *Deps,
    scope: anytype,
    caller: Caller,
    dataset: []const u8,
    needed: token_mod.Level,
) bool {
    const auth_header = caller.header;
    if (tokenOk(deps.token, auth_header)) return true;
    if (caller.account) |account| {
        const level = deps.db.rawOne([]const u8, scope, "SELECT a.level FROM access a JOIN datasets d USING (dataset_id) WHERE d.name = $1 AND a.account_id = $2", .{ dataset, account }) catch return false;
        const have = level orelse return false;
        const as = std.meta.stringToEnum(token_mod.Level, have) orelse return false;
        return as.covers(needed);
    }
    const secret = deps.token_secret orelse return false;
    const h = auth_header orelse return false;
    if (!std.mem.startsWith(u8, h, "Bearer ")) return false;
    const now: u64 = @intCast(@max(0, std.Io.Timestamp.now(deps.io, .real).toSeconds()));
    const claims = token_mod.verify(arena, secret, h["Bearer ".len..], now) catch return false;
    return std.mem.eql(u8, claims.dataset, dataset) and claims.level.covers(needed);
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

pub const Dataset = struct {
    id: []const u8, // uuid text
    name: []const u8,
    kind: []const u8, // 'files' | 'annotated' | 'model'
    /// Previews blurred until a logged reveal; every clear URL logged.
    restricted: bool = false,
};

const DatasetRow = struct {
    pub const nilo_table = .projection;
    dataset_id: []const u8,
    kind: []const u8,
    restricted: bool,
};

// ---------------------------------------------------------------------------
// Preparing versions ahead of their first visitor
// ---------------------------------------------------------------------------

/// Queues a new branch head or release for the background worker. Best
/// effort: a version nobody prepared is prepared by its first visit.
fn queueVersion(deps: *Deps, scope: anytype, ds: Dataset, commit_id: []const u8) void {
    _ = deps.db.exec(scope, "INSERT INTO version_jobs (commit_id, dataset_id) VALUES ($1::uuid, $2::uuid) ON CONFLICT DO NOTHING", .{ commit_id, ds.id }) catch {};
}

/// A new release: queued again even when its commit was prepared as a
/// branch head, since a release has work of its own (its diff with the
/// release before, and an annotated release's Hugging Face split files);
/// every step already done is kept and costs nothing the second time. A
/// job building at that moment is left to finish.
fn queueRelease(deps: *Deps, scope: anytype, ds: Dataset, commit_id: []const u8) void {
    _ = deps.db.exec(scope, "INSERT INTO version_jobs (commit_id, dataset_id) VALUES ($1::uuid, $2::uuid) ON CONFLICT (commit_id) DO UPDATE " ++
        "SET status = 'pending', reason = NULL, queued_at = now(), updated_at = now() WHERE version_jobs.status <> 'building'", .{ commit_id, ds.id }) catch {};
}

/// Prepares the next queued version: its statistics, its browse index,
/// its items file, for a release its diff with the release before, and
/// for an annotated dataset its default export —
/// the work its first visit would otherwise wait for (8–30 s at 1M
/// items). The same code paths a request takes, so a version is never
/// prepared two ways. A commit that is no longer a branch head or a
/// release by its turn is skipped. Answers whether there was a job.
pub fn prepareNext(arena: std.mem.Allocator, deps: *Deps, scope: anytype) HandleError!bool {
    const Job = struct {
        pub const nilo_table = .projection;
        commit_id: []const u8,
        dataset_id: []const u8,
    };
    const job = (deps.db.rawOne(Job, scope, "UPDATE version_jobs SET status = 'building', updated_at = now() WHERE commit_id = (" ++
        "  SELECT commit_id FROM version_jobs WHERE status = 'pending' OR (status = 'building' AND updated_at < now() - interval '10 minutes') " ++
        "  ORDER BY queued_at LIMIT 1 FOR UPDATE SKIP LOCKED) " ++
        "RETURNING commit_id::text AS commit_id, dataset_id::text AS dataset_id", .{}) catch return error.Db) orelse return false;
    const Row = struct {
        pub const nilo_table = .projection;
        name: []const u8,
        kind: []const u8,
        restricted: bool,
        default_format: []const u8,
    };
    const row = (deps.db.rawOne(Row, scope, "SELECT name, kind, restricted, default_format FROM datasets WHERE dataset_id = $1::uuid", .{job.dataset_id}) catch return error.Db) orelse return error.Db;
    const ds: Dataset = .{ .id = job.dataset_id, .name = row.name, .kind = row.kind, .restricted = row.restricted };

    const live = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM refs WHERE dataset_id = $1::uuid AND commit_id = $2::uuid LIMIT 1", .{ ds.id, job.commit_id }) catch return error.Db;
    if (live == null) {
        finishJob(deps, scope, job.commit_id, "skipped", "no longer a branch head or a release");
        return true;
    }
    prepare(arena, deps, scope, ds, job.commit_id, row.default_format) catch |err| {
        finishJob(deps, scope, job.commit_id, "failed", @errorName(err));
        return true;
    };
    finishJob(deps, scope, job.commit_id, "done", null);
    std.log.scoped(.prepare).debug("{s}: done", .{job.commit_id});
    return true;
}

fn prepare(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, commit_id: []const u8, default_format: []const u8) HandleError!void {
    // Each step said as it starts, so a stuck one names itself.
    std.log.scoped(.prepare).debug("{s}: statistics", .{commit_id});
    _ = versions.stats(arena, deps.db, scope, ds.id, commit_id) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Db,
    };
    std.log.scoped(.prepare).debug("{s}: health", .{commit_id});
    _ = health_mod.of(arena, deps.db, scope, ds.id, commit_id) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Db,
    };
    // The browse index; another build holding the slot means it is busy
    // with some version's index, and this one is built by its first view.
    std.log.scoped(.prepare).debug("{s}: browse index", .{commit_id});
    _ = try browseIndex(arena, deps, scope, ds, commit_id);
    std.log.scoped(.prepare).debug("{s}: items file", .{commit_id});
    _ = try ensureVersionFile(arena, deps, scope, ds, commit_id, .state, .{});
    // A release: its diff with the release before it, which Compare opens
    // on by default.
    const previous = deps.db.rawOne([]const u8, scope, "SELECT p.commit_id::text FROM refs r JOIN refs p ON p.dataset_id = r.dataset_id " ++
        "AND p.kind = 'release' AND p.commit_id < r.commit_id WHERE r.dataset_id = $1::uuid AND r.commit_id = $2::uuid AND r.kind = 'release' " ++
        "ORDER BY p.commit_id DESC LIMIT 1", .{ ds.id, commit_id }) catch return error.Db;
    if (previous) |prev| {
        std.log.scoped(.prepare).debug("{s}: diff with {s}", .{ commit_id, prev });
        if (try browseIndex(arena, deps, scope, ds, prev)) |ia| if (try browseIndex(arena, deps, scope, ds, commit_id)) |ib| {
            _ = try diffIndex(arena, deps, scope, ds, prev, commit_id, ia, ib);
        };
    }
    if (eql(ds.kind, "annotated")) {
        if (std.meta.stringToEnum(bundle_mod.Kind, default_format)) |kind| if (kind != .state) {
            // An impossible export is an answer too; the clone says why.
            std.log.scoped(.prepare).debug("{s}: {s} export", .{ commit_id, default_format });
            _ = try ensureVersionFile(arena, deps, scope, ds, commit_id, kind, .{});
        };
        // A release's split files for the Hugging Face door, which its
        // clients pin by release; built on a first request they can take
        // longer than a client waits (hf.prepareSplits).
        const released = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM refs WHERE dataset_id = $1::uuid AND commit_id = $2::uuid AND kind = 'release'", .{ ds.id, commit_id }) catch return error.Db;
        if (released != null) {
            std.log.scoped(.prepare).debug("{s}: Hugging Face split files", .{commit_id});
            try hf.prepareSplits(arena, deps, scope, ds, commit_id);
        }
    }
}

fn finishJob(deps: *Deps, scope: anytype, commit_id: []const u8, status: []const u8, reason: ?[]const u8) void {
    _ = deps.db.exec(scope, "UPDATE version_jobs SET status = $2, reason = $3, updated_at = now() WHERE commit_id = $1::uuid", .{ commit_id, status, reason }) catch {};
}

pub fn lookupDataset(arena: std.mem.Allocator, deps: *Deps, scope: anytype, name: []const u8) ?Dataset {
    _ = arena;
    const row = (deps.db.rawOne(DatasetRow, scope, "SELECT dataset_id::text AS dataset_id, kind, restricted FROM datasets WHERE name = $1", .{name}) catch return null) orelse return null;
    return .{ .id = row.dataset_id, .name = name, .kind = row.kind, .restricted = row.restricted };
}

/// The names one request for cards' thumbnails may carry.
const mosaic_names = 120;

const Listing = struct {
    /// Sign the cards' thumbnails. Off, a card still says how many it has
    /// (`pictures`), so the page keeps their room.
    links: bool = true,
    /// Only these datasets (of those the caller may read); empty for all.
    only: []const []const u8 = &.{},
    /// Carry the words search reads (`about`, `notes`, `messages`).
    words: bool = true,
    /// Those words alone, by name: what a search box fetches once.
    words_only: bool = false,
};

/// How much of a release's notes and of each commit message the listing
/// carries, in characters, and how many messages: enough to be searched
/// for, short enough for a listing of a thousand datasets.
const listing_notes = "240";
const listing_message = "100";
const listing_messages = "3";

/// The embed pages' CSP from CID_EMBED_ORIGINS: origins (scheme, host and
/// an optional port, nothing else) separated by spaces or commas. Null
/// when it names none; an error, naming it, for anything that is not an
/// origin, since it goes into a header as it is.
pub fn embedCsp(arena: std.mem.Allocator, origins: []const u8) error{ OutOfMemory, NotAnOrigin }!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "frame-ancestors 'self'");
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, origins, " ,\t");
    while (it.next()) |o| {
        const rest = if (std.mem.startsWith(u8, o, "https://")) o[8..] else if (std.mem.startsWith(u8, o, "http://")) o[7..] else return error.NotAnOrigin;
        if (rest.len == 0) return error.NotAnOrigin;
        for (rest) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == ':')) return error.NotAnOrigin;
        try out.print(arena, " {s}", .{o});
        n += 1;
    }
    return if (n == 0) null else out.items;
}

test "embed origins: origins only, into one frame-ancestors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("frame-ancestors 'self' https://wiki.example.com http://docs.local:8080", (try embedCsp(a, "https://wiki.example.com, http://docs.local:8080")).?);
    try std.testing.expect((try embedCsp(a, "  ")) == null);
    try std.testing.expectError(error.NotAnOrigin, embedCsp(a, "https://wiki.example.com/page"));
    try std.testing.expectError(error.NotAnOrigin, embedCsp(a, "wiki.example.com"));
    try std.testing.expectError(error.NotAnOrigin, embedCsp(a, "https://x.com;script-src *"));
}

/// Datasets a file search reads at most, newest push first.
const find_datasets_max = 200;
/// Files a file search answers with at most.
const find_files_max = 50;

/// A file by its path, across datasets (docs/roadmap.md, U17's last part):
/// the path column of each readable dataset's newest version, from the
/// browse index the server already keeps for it. Light by design (the
/// owner's rule, 2026-11-28): no index of every path and no table of its
/// own; an index not on this server's disk is never built or fetched for
/// it, and the answer says how many datasets were not searched. Restricted
/// datasets are left out: a path can be content (invariant 11).
fn findFiles(arena: std.mem.Allocator, deps: *Deps, scope: anytype, account: ?[]const u8, raw_q: []const u8) HandleError!Response {
    const q = std.mem.trim(u8, raw_q, " \t");
    if (q.len < 3 or q.len > 200)
        return errorResponse(arena, .bad_request, "a file is found by three characters of its path or more", "Type more of the file's name.");
    const Row = struct {
        pub const nilo_table = .projection;
        name: []const u8,
        head: []const u8,
    };
    const rows = deps.db.raw(Row, scope, "SELECT d.name, h.commit_id::text AS head FROM datasets d " ++
        "JOIN refs h ON h.dataset_id = d.dataset_id AND h.name = 'main' AND h.kind = 'branch' " ++
        "WHERE NOT d.restricted AND ($1::text IS NULL OR EXISTS (SELECT 1 FROM access a WHERE a.dataset_id = d.dataset_id AND a.account_id = $1)) " ++
        "ORDER BY (SELECT max(c.recorded_at) FROM commits c WHERE c.dataset_id = d.dataset_id) DESC NULLS LAST, d.name " ++
        "LIMIT " ++ std.fmt.comptimePrint("{d}", .{find_datasets_max + 1}), .{account}) catch return error.Db;
    const capped = rows.len > find_datasets_max;
    const considered = rows[0..@min(rows.len, find_datasets_max)];
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(deps.io, deps.browse_dir) catch return error.Storage;
    const dir = cwd.realPathFileAlloc(deps.io, deps.browse_dir, arena) catch return error.Storage;
    var items: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (considered) |r| {
        const files = browse_mod.Files.of(arena, dir, r.head) catch return error.OutOfMemory;
        if (cwd.statFile(deps.io, files.items, .{})) |_| {
            try items.append(arena, files.items);
            try names.append(arena, r.name);
        } else |_| {}
    }
    var found: []browse_mod.FoundFile = &.{};
    if (items.items.len > 0) {
        var db = try duckFor(arena, deps, dir);
        defer db.close();
        found = try browseQuery(deps, browse_mod.findPaths, .{ arena, &db, items.items, q, find_files_max + 1 });
    }
    const Hit = struct { dataset: []const u8, path: []const u8, size: u64 };
    const shown = found[0..@min(found.len, find_files_max)];
    const hits = try arena.alloc(Hit, shown.len);
    for (hits, shown) |*h, f| h.* = .{ .dataset = names.items[f.index], .path = f.path, .size = f.size };
    return json(arena, .ok, .{
        .files = hits,
        .more = found.len > find_files_max,
        .searched = items.items.len,
        // Readable, but their newest version's index is not on this
        // server's disk yet: their own Files tab finds a file there.
        .not_searched = considered.len - items.items.len + (if (capped) @as(usize, 1) else 0),
        .capped = capped,
    });
}

fn listDatasets(arena: std.mem.Allocator, deps: *Deps, scope: anytype, account: ?[]const u8, opts: Listing) HandleError!Response {
    const Row = struct {
        pub const nilo_table = .projection;
        dataset_id: []const u8,
        name: []const u8,
        kind: []const u8,
        restricted: bool,
        default_format: []const u8,
        starred: bool,
        owners: ?[]const u8,
        latest_release: ?[]const u8,
        about: ?[]const u8,
        notes: ?[]const u8,
        messages: ?[]const u8,
        last_push: ?[]const u8,
        reads_30d: i64,
        head: ?[]const u8,
        stats: ?[]const u8,
        health: ?[]const u8,
        license: ?[]const u8,
        task: ?[]const u8,
    };
    const rows = deps.db.raw(Row, scope, "SELECT d.dataset_id::text AS dataset_id, d.name, d.kind, d.restricted, d.default_format, " ++
        "  EXISTS (SELECT 1 FROM stars s WHERE s.dataset_id = d.dataset_id AND s.account_id = $1) AS starred, " ++
        // Owners are Maintainers (CLAUDE.md, words), by display name.
        "  (SELECT string_agg(ac.display_name, '\n' ORDER BY ac.display_name) FROM access o " ++
        "   JOIN accounts ac ON ac.account_id = o.account_id " ++
        "   WHERE o.dataset_id = d.dataset_id AND o.level = 'maintain') AS owners, " ++
        // Main's newest release: a branch's is a draft's, not the card's.
        "  (SELECT r.name FROM refs r WHERE r.dataset_id = d.dataset_id AND r.kind = 'release' " ++
        "   AND EXISTS (SELECT 1 FROM commits mc WHERE mc.commit_id = r.commit_id AND mc.branch = 'main') " ++
        "   ORDER BY r.commit_id DESC LIMIT 1) AS latest_release, " ++
        // For search (roadmap U17): the newest release's notes and main's
        // newest commit messages, each cut short, since the listing goes to
        // every page. Never a restricted dataset's: its words are content.
        // What the dataset is for, in its owners' words: the card's purpose
        // (or its description), cut short. A dataset's title and this are
        // what search reads of it; never its files.
        "  CASE WHEN d.restricted OR NOT $3 THEN NULL ELSE (SELECT left(coalesce(nullif(k.body->>'purpose', ''), nullif(k.body->>'description', '')), " ++ listing_notes ++ ") " ++
        "   FROM dataset_cards k WHERE k.dataset_id = d.dataset_id) END AS about, " ++
        "  CASE WHEN d.restricted OR NOT $3 THEN NULL ELSE (SELECT left(r.notes, " ++ listing_notes ++ ") FROM refs r " ++
        "   WHERE r.dataset_id = d.dataset_id AND r.kind = 'release' AND r.notes IS NOT NULL " ++
        "   ORDER BY r.commit_id DESC LIMIT 1) END AS notes, " ++
        "  CASE WHEN d.restricted OR NOT $3 THEN NULL ELSE (SELECT string_agg(left(split_part(m.message, E'\n', 1), " ++ listing_message ++ "), E'\n' ORDER BY m.commit_id DESC) " ++
        "   FROM (SELECT x.commit_id, x.message FROM commits x WHERE x.dataset_id = d.dataset_id AND x.branch = 'main' " ++
        "   ORDER BY x.commit_id DESC LIMIT " ++ listing_messages ++ ") m) END AS messages, " ++
        "  (SELECT to_char(max(c.recorded_at) AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') " ++
        "   FROM commits c WHERE c.dataset_id = d.dataset_id) AS last_push, " ++
        // Clones, pulls and checkouts over the last 30 days (dataset_reads).
        "  (SELECT coalesce(sum(x.reads), 0)::bigint FROM dataset_reads x WHERE x.dataset_id = d.dataset_id " ++
        "   AND x.day > (now() AT TIME ZONE 'UTC')::date - 30) AS reads_30d, " ++
        "  h.commit_id::text AS head, c.stats::text AS stats, c.health::text AS health, " ++
        // The card's licence and task, for the home's filters: its owners'
        // words, so never a restricted dataset's (as `about`).
        "  CASE WHEN d.restricted THEN NULL ELSE (SELECT k.body->>'license' FROM dataset_cards k WHERE k.dataset_id = d.dataset_id) END AS license, " ++
        "  CASE WHEN d.restricted THEN NULL ELSE (SELECT k.body->>'task' FROM dataset_cards k WHERE k.dataset_id = d.dataset_id) END AS task " ++
        "FROM datasets d " ++
        "LEFT JOIN refs h ON h.dataset_id = d.dataset_id AND h.name = 'main' AND h.kind = 'branch' " ++
        "LEFT JOIN commits c ON c.commit_id = h.commit_id " ++
        // A signed-in person sees the datasets they may read; the static
        // token (NULL here) sees every one.
        "WHERE ($1::text IS NULL OR EXISTS (SELECT 1 FROM access a WHERE a.dataset_id = d.dataset_id AND a.account_id = $1)) " ++
        "AND (cardinality($2::text[]) = 0 OR d.name = ANY($2::text[])) " ++
        "ORDER BY d.name", .{ account, opts.only, opts.words }) catch return error.Db;

    // The words alone, by name: nothing else to read or sign.
    if (opts.words_only) {
        const Words = struct { name: []const u8, about: ?[]const u8, notes: ?[]const u8, messages: []const []const u8 };
        const words = try arena.alloc(Words, rows.len);
        for (words, rows) |*w, row| w.* = .{ .name = row.name, .about = row.about, .notes = row.notes, .messages = try splitLines(arena, row.messages orelse "") };
        return json(arena, .ok, .{ .datasets = words });
    }

    const Thumb = struct { hash: []const u8, url: []const u8 };
    const Type = struct { ext: []const u8, count: u64 };
    const Marks = struct { fail: u32 = 0, warn: u32 = 0 };
    const Entry = struct {
        name: []const u8,
        kind: []const u8,
        restricted: bool,
        default_format: []const u8,
        latest_release: ?[]const u8,
        /// What it is for: the card's purpose, cut short (none for a
        /// restricted dataset, or one whose owners wrote none).
        about: ?[]const u8,
        /// The newest release's notes, cut short (none for a restricted dataset).
        notes: ?[]const u8,
        /// Main's newest commit messages, newest first, each its first line
        /// cut short (none for a restricted dataset).
        messages: []const []const u8,
        last_push: ?[]const u8,
        /// Times a clone, pull or checkout fetched a version, last 30 days.
        reads_30d: u64,
        items: u64,
        bytes: u64,
        types: []const Type,
        classes: []const []const u8,
        mosaic: []const Thumb,
        /// How many thumbnails the card has, links or not.
        pictures: usize,
        starred: bool,
        owners: []const []const u8,
        /// The head's checks, only when already kept (prepared in the
        /// background); never computed for a listing.
        health: ?Marks,
        /// The licences and tasks its card names (card.licenses, card.tasks).
        licenses: []const []const u8,
        tasks: []const []const u8,
    };
    // Every dataset's statistics first (kept on its head commit; aggregated
    // only the first time anyone asks), so the previews of all their
    // pictures can be looked up in one query below, not one a picture: at
    // 1,000 datasets that was 4,000 queries a listing.
    const stats = try arena.alloc(versions.Stats, rows.len);
    var wanted: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (stats, rows) |*st, row| {
        st.* = if (row.head) |head_commit|
            versions.kept(arena, row.stats) orelse versions.stats(arena, deps.db, scope, row.dataset_id, head_commit) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Db,
            }
        else
            .{};
        for (st.visual) |hash| try wanted.put(arena, hash, {});
    }
    // Only previews that already exist are handed out (the structural
    // ffmpeg guarantee): which of the wanted ones are done, and blurred.
    const Drawn = struct {
        pub const nilo_table = .projection;
        hash: []const u8,
        blurred: bool,
    };
    var drawn: std.StringHashMapUnmanaged(bool) = .empty;
    if (wanted.count() > 0) {
        const done = deps.db.raw(Drawn, scope, "SELECT encode(p.item_hash, 'hex') AS hash, p.blurred FROM previews p " ++
            "WHERE p.status = 'done' AND p.item_hash IN (SELECT decode(h, 'hex') FROM unnest($1::text[]) AS h)", .{wanted.keys()}) catch return error.Db;
        for (done) |d| try drawn.put(arena, d.hash, d.blurred);
    }
    // A picture many datasets hold is signed once.
    var signed: std.StringHashMapUnmanaged([]const u8) = .empty;

    const list = try arena.alloc(Entry, rows.len);
    for (list, rows, stats) |*e, row, st| {
        const types = try arena.alloc(Type, @min(st.types.len, 8));
        for (types, st.types[0..types.len]) |*t, c| t.* = .{ .ext = c.name, .count = c.count };
        const class_names = try arena.alloc([]const u8, @min(st.classes.len, 50));
        for (class_names, st.classes[0..class_names.len]) |*n, c| n.* = c.name;
        // A restricted dataset's card shows the blurred renditions, and
        // none where a blur does not exist yet: never a clear thumbnail
        // (invariant 20).
        var mosaic: std.ArrayList(Thumb) = .empty;
        var pictures: usize = 0;
        for (st.visual) |hash| {
            const blurred = drawn.get(hash) orelse continue;
            if (row.restricted and !blurred) continue;
            pictures += 1;
            if (!opts.links) continue;
            const key = (if (row.restricted) preview_worker.blurKey(arena, hash) else preview_worker.thumbKey(arena, hash)) catch return error.OutOfMemory;
            const url = signed.get(key) orelse url: {
                const fresh = deps.s3.presignGet(scope, key, presign_secs) catch return error.Storage;
                try signed.put(arena, key, fresh);
                break :url fresh;
            };
            try mosaic.append(arena, .{ .hash = hash, .url = url });
        }
        e.* = .{
            .name = row.name,
            .kind = row.kind,
            .restricted = row.restricted,
            .default_format = row.default_format,
            .latest_release = row.latest_release,
            .about = row.about,
            .notes = row.notes,
            .messages = try splitLines(arena, row.messages orelse ""),
            .last_push = row.last_push,
            .reads_30d = @intCast(@max(row.reads_30d, 0)),
            .items = st.items,
            .bytes = st.bytes,
            .types = types,
            .classes = if (row.restricted) &.{} else class_names,
            .mosaic = mosaic.items,
            .pictures = pictures,
            .starred = row.starred,
            .owners = try splitLines(arena, row.owners orelse ""),
            .licenses = try card_mod.licenses(arena, row.license orelse ""),
            .tasks = try card_mod.tasks(arena, row.task orelse ""),
            .health = health: {
                const text = row.health orelse break :health null;
                const raw = std.json.parseFromSliceLeaky(health_mod.Raw, arena, text, .{ .ignore_unknown_fields = true }) catch break :health null;
                if (raw.v != health_mod.health_version) break :health null;
                var marks: Marks = .{};
                for (try health_mod.checks(arena, raw, eql(row.kind, "annotated"))) |c| switch (c.status) {
                    .fail => marks.fail += 1,
                    .warn => marks.warn += 1,
                    .pass, .info => {},
                };
                break :health marks;
            },
        };
    }
    return json(arena, .ok, .{ .datasets = list });
}

/// One item's history (docs/dashboard.md §4.3, the drawer): every change
/// to its path and every change to its annotations, newest first, each
/// with the commit that sealed it and that commit's release — or none,
/// when the platform wrote it and nobody has committed since. The client
/// pairs consecutive versions into before/after.
const LastChangeBody = struct { commit: []const u8, paths: []const []const u8 };

/// When each of these paths last changed at a version, and by whom: the
/// revision that put its content there. A page of the Files tab at a
/// time (at most `browse_mod.max_limit` paths), asked for after the page
/// itself, so the listing never waits on history. A path the version
/// does not hold is simply absent.
fn lastChange(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(LastChangeBody, arena, body) orelse return error.BadRequest;
    if (req.paths.len > browse_mod.max_limit) return error.BadRequest;
    if (Uuid.parse(req.commit) == error.InvalidUuid) return error.BadRequest;
    const where = versions.at(deps.db, scope, ds.id, req.commit) catch |err| switch (err) {
        error.NoSuchCommit => return errorResponse(arena, .not_found, "no such version in this dataset", "Pick a version from the version picker."),
        else => return error.Db,
    };
    const Changed = struct {
        pub const nilo_table = .projection;
        path: []const u8,
        at_ms: i64,
        author: []const u8,
    };
    const rows = deps.db.raw(Changed, scope, "SELECT path, at_ms, author FROM (" ++
        "SELECT DISTINCT ON (r.path) r.path, r.op, (extract(epoch from r.ts) * 1000)::bigint AS at_ms, r.author " ++
        "FROM item_revisions r WHERE r.dataset_id = $1::uuid AND r.path = ANY($2::text[]) " ++
        "AND ((r.branch = 'main' AND r.rev_id <= $5::uuid) OR (r.branch = $3 AND r.rev_id <= $4::uuid)) " ++
        "ORDER BY r.path, r.rev_id DESC) s WHERE op <> 'delete' ORDER BY path", .{ ds.id, req.paths, where.branch, where.cutoff, where.main_cutoff }) catch return error.Db;
    return json(arena, .ok, .{ .changes = rows });
}

fn history(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, raw_path: []const u8) HandleError!Response {
    // The client sends encodeURIComponent's spelling: %XX, and `+` stays
    // a plus (a path may hold one), so std's decoder, not a form's.
    const path = std.Uri.percentDecodeInPlace(try arena.dupe(u8, raw_path));
    if (path.len == 0) return error.BadRequest;

    // The commit a revision landed in: the first one on its branch whose
    // cutoff reaches it (cutoffs only move forward, invariant 3).
    const sealed_by =
        "(SELECT c.commit_id FROM commits c WHERE c.dataset_id = r.dataset_id AND c.branch = r.branch " ++
        " AND c.cutoff_rev >= r.rev_id ORDER BY c.cutoff_rev LIMIT 1)";
    const Change = struct {
        pub const nilo_table = .projection;
        at: []const u8,
        branch: []const u8,
        op: []const u8,
        hash: ?[]const u8,
        author: []const u8,
        commit: ?[]const u8,
        message: ?[]const u8,
        release: ?[]const u8,
    };
    const changes = deps.db.raw(Change, scope, "SELECT to_char(r.ts AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"') AS at, " ++
        "r.branch, r.op, encode(r.item_hash, 'hex') AS hash, r.author, sc.commit_id::text AS commit, sc.message, " ++
        "(SELECT f.name FROM refs f WHERE f.commit_id = sc.commit_id AND f.kind = 'release' ORDER BY f.name LIMIT 1) AS release " ++
        "FROM item_revisions r LEFT JOIN commits sc ON sc.commit_id = " ++ sealed_by ++ " " ++
        "WHERE r.dataset_id = $1::uuid AND r.path = $2 ORDER BY r.rev_id DESC LIMIT 200", .{ ds.id, path }) catch return error.Db;

    const AnnChange = struct {
        pub const nilo_table = .projection;
        at: []const u8,
        branch: []const u8,
        annotation_id: []const u8,
        op: []const u8,
        kind: ?[]const u8,
        class: ?[]const u8,
        geometry: ?[]const u8,
        author: []const u8,
        policy_ver: []const u8,
        commit: ?[]const u8,
        release: ?[]const u8,
    };
    // Annotations attach to item identity (invariant 4): every item_id
    // this path has held.
    const ann_changes = deps.db.raw(AnnChange, scope, "SELECT to_char(r.ts AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"') AS at, " ++
        "r.branch, r.annotation_id::text AS annotation_id, r.op, r.kind, r.class, r.geometry::text AS geometry, r.author, r.policy_ver, " ++
        "sc.commit_id::text AS commit, " ++
        "(SELECT f.name FROM refs f WHERE f.commit_id = sc.commit_id AND f.kind = 'release' ORDER BY f.name LIMIT 1) AS release " ++
        "FROM annotation_revisions r LEFT JOIN commits sc ON sc.commit_id = " ++ sealed_by ++ " " ++
        "WHERE r.dataset_id = $1::uuid AND r.item_id IN (SELECT DISTINCT item_id FROM item_revisions " ++
        "  WHERE dataset_id = $1::uuid AND path = $2 AND item_id IS NOT NULL) " ++
        "ORDER BY r.rev_id DESC LIMIT 200", .{ ds.id, path }) catch return error.Db;

    const WireAnn = struct {
        at: []const u8,
        branch: []const u8,
        annotation_id: []const u8,
        op: []const u8,
        kind: ?[]const u8,
        class: ?[]const u8,
        geometry: ?std.json.Value,
        author: []const u8,
        policy_ver: []const u8,
        commit: ?[]const u8,
        release: ?[]const u8,
    };
    const wire = try arena.alloc(WireAnn, ann_changes.len);
    for (wire, ann_changes) |*w, a| w.* = .{
        .at = a.at,
        .branch = a.branch,
        .annotation_id = a.annotation_id,
        .op = a.op,
        .kind = a.kind,
        .class = a.class,
        .geometry = jsonValue(arena, a.geometry),
        .author = a.author,
        .policy_ver = a.policy_ver,
        .commit = a.commit,
        .release = a.release,
    };
    return json(arena, .ok, .{ .path = path, .changes = changes, .annotations = wire });
}

/// A table item's statistics (docs/dashboard.md, Phase 2), built once by
/// the preview worker; never computed here. When there are none, the
/// answer says why in words, so the drawer never shows a blank.
/// A restricted dataset is answered with its shape only — rows, column
/// names, types and nulls — because ranges and sample rows are content;
/// those come with a logged reveal (invariant 20).
fn tableStats(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, hash: []const u8) HandleError!Response {
    if (!validHashHex(hash)) return error.BadRequest;
    const here = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM dataset_hashes WHERE dataset_id = $1::uuid AND item_hash = decode($2, 'hex')", .{ ds.id, hash }) catch return error.Db;
    if (here == null) return errorResponse(arena, .not_found, "no such item in this dataset", "Pick the item from this dataset's Browse view.");

    const Row = struct {
        pub const nilo_table = .projection;
        status: []const u8,
        reason: ?[]const u8,
        stats: ?[]const u8,
    };
    const row = deps.db.rawOne(Row, scope, "SELECT status, reason, table_stats::text AS stats FROM previews WHERE item_hash = decode($1, 'hex')", .{hash}) catch return error.Db;
    const r = row orelse return json(arena, .ok, .{ .status = "pending", .reason = @as(?[]const u8, null) });
    const text = r.stats orelse return json(arena, .ok, .{ .status = r.status, .reason = r.reason });
    const stats = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch
        return json(arena, .ok, .{ .status = "skipped", .reason = @as(?[]const u8, "the stored statistics could not be read") });
    if (!ds.restricted) return json(arena, .ok, .{ .status = "done", .stats = stats, .withheld = false });
    return json(arena, .ok, .{ .status = "done", .stats = try shapeOnly(arena, stats), .withheld = true });
}

const SqlBody = struct { commit: []const u8, sql: []const u8 };

/// The SQL console (browse/console.zig): one SELECT over a version's
/// items and annotations, in a sandbox of its own, one query at a time.
/// No console on a restricted dataset (docs/dashboard.md, 4.3): its
/// annotations and paths are content, and a query could read them all.
fn sqlConsole(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(SqlBody, arena, body) orelse return error.BadRequest;
    if (ds.restricted)
        return errorResponse(arena, .forbidden, "this dataset is restricted: it has no SQL console", "Browse it instead; its views and reveals are logged.");
    const index = switch (try indexFor(arena, deps, scope, ds, req.commit)) {
        .ready => |ix| ix,
        .refused => |res| return res,
    };
    if (deps.console_busy.swap(true, .acquire))
        return errorResponse(arena, .service_unavailable, "another SQL query is running", "Run yours again in a moment.");
    defer deps.console_busy.store(false, .release);
    // A scratch folder of its own, where only this query may spill.
    var token: [8]u8 = undefined;
    deps.io.random(&token);
    const scratch = try std.fmt.allocPrint(arena, "{s}/.console/{x}", .{ index.dir, &token });
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(deps.io, scratch) catch return error.Storage;
    defer cwd.deleteTree(deps.io, scratch) catch {};
    const answer = offload(deps, console_mod.run, .{ arena, deps.io, scratch, index.files, req.sql }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Storage,
    };
    return switch (answer) {
        .result => |text| .{ .status = .ok, .body = text },
        .refused => |why| errorResponse(arena, .unprocessable_entity, why, "Change the query, then run it again."),
    };
}

/// A version's health (core/health.zig): its checks, marked by the fixed
/// rules, and the distributions the Health tab draws. Kept on the commit,
/// so asking twice costs one lookup; prepared ahead for releases and heads.
/// What the server is still doing for a dataset (docs/dashboard.md, the
/// header): whether a version is being prepared (its statistics, browse
/// index, items file and default export, `version_jobs`), and how many of
/// its files still wait for a preview (the `previews` queue). Both are
/// cheap: one row by key, and the queue's pending rows (a partial index)
/// matched against this dataset's hashes, so a finished dataset costs
/// nothing however large. The git copy's state is on the overview already.
fn pending(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, route: DatasetRoute) HandleError!Response {
    const commit = route.queryParam("commit");
    if (commit) |c| if (Uuid.parse(c) == error.InvalidUuid)
        return errorResponse(arena, .bad_request, "that is not a commit id", "Pick a version from the version picker.");
    const preparing = if (commit) |c|
        (deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM version_jobs WHERE commit_id = $1::uuid AND dataset_id = $2::uuid " ++
            "AND status IN ('pending', 'building')", .{ c, ds.id }) catch return error.Db) != null
    else
        false;
    const previews = (deps.db.rawOne(i64, scope, "SELECT count(*)::bigint FROM previews p WHERE p.status = 'pending' AND EXISTS " ++
        "(SELECT 1 FROM dataset_hashes h WHERE h.dataset_id = $1::uuid AND h.item_hash = p.item_hash)", .{ds.id}) catch return error.Db) orelse 0;
    return json(arena, .ok, .{ .preparing = preparing, .previews = previews });
}

fn health(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, route: DatasetRoute) HandleError!Response {
    const commit = route.queryParam("commit") orelse
        return errorResponse(arena, .bad_request, "this needs a version", "Pick a version from the version picker.");
    if (Uuid.parse(commit) == error.InvalidUuid)
        return errorResponse(arena, .bad_request, "that is not a commit id", "Pick a version from the version picker.");
    const mine = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM commits WHERE commit_id = $1::uuid AND dataset_id = $2::uuid", .{ commit, ds.id }) catch return error.Db;
    if (mine == null) return errorResponse(arena, .not_found, "no such version in this dataset", "Pick a version from the version picker.");
    const raw = health_mod.of(arena, deps.db, scope, ds.id, commit) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Db,
    };
    const annotated = eql(ds.kind, "annotated");
    return json(arena, .ok, .{
        .checks = try health_mod.checks(arena, raw, annotated),
        .items = raw.items,
        .images = raw.images,
        .annotations = raw.annotations,
        .class_split = raw.class_split,
        .objects_per_item = raw.objects_per_item,
        .box_sizes = raw.box_sizes,
        .aspect = raw.aspect,
        .heat = raw.heat,
    });
}

/// A table item's rows, a page at a time, narrowed by its columns, with
/// each column's distribution (tabular/rows.zig). The table is converted
/// to Parquet once, into the browse folder, and kept with the indexes. A
/// restricted dataset's rows are its content: withheld (invariant 11).
fn tableRows(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, route: DatasetRoute) HandleError!Response {
    const hash = route.queryParam("hash") orelse "";
    if (!validHashHex(hash)) return error.BadRequest;
    const kind = table_stats.kindOf((try param(arena, route, "path")) orelse "") orelse
        return json(arena, .ok, .{ .status = "not_a_table", .reason = @as(?[]const u8, "only CSV, Parquet and JSONL files have rows") });
    const Here = struct {
        pub const nilo_table = .projection;
        size_bytes: i64,
    };
    const here = (deps.db.rawOne(Here, scope, "SELECT i.size_bytes FROM items i JOIN dataset_hashes h USING (item_hash) " ++
        "WHERE h.dataset_id = $1::uuid AND h.item_hash = decode($2, 'hex')", .{ ds.id, hash }) catch return error.Db) orelse
        return errorResponse(arena, .not_found, "no such item in this dataset", "Pick the item from this dataset's Browse view.");
    if (ds.restricted) return json(arena, .ok, .{ .status = "withheld", .reason = @as(?[]const u8, "this dataset is restricted: its rows are not shown") });
    if (here.size_bytes > rowdiff_max_bytes)
        return json(arena, .ok, .{ .status = "too_large", .reason = @as(?[]const u8, "over 128 MB; split large tables into partitioned files to browse their rows") });

    const filters: []const table_rows.Filter = if (try param(arena, route, "where")) |w|
        std.json.parseFromSliceLeaky([]const table_rows.Filter, arena, w, .{}) catch return error.BadRequest
    else
        &.{};
    const offset = if (route.queryParam("offset")) |o| std.fmt.parseInt(u64, o, 10) catch return error.BadRequest else 0;
    const limit: u32 = if (route.queryParam("limit")) |l| std.math.clamp(std.fmt.parseInt(u32, l, 10) catch return error.BadRequest, 1, table_rows.max_limit) else 50;
    // A link to one row: the page that holds it.
    const at: ?u64 = if (route.queryParam("at")) |r| std.fmt.parseInt(u64, r, 10) catch return error.BadRequest else null;

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(deps.io, deps.browse_dir) catch return error.Storage;
    const dir = cwd.realPathFileAlloc(deps.io, deps.browse_dir, arena) catch return error.Storage;
    const parquet = try std.fmt.allocPrint(arena, "{s}/{s}.{t}.table.parquet", .{ dir, hash, kind });
    if (cwd.statFile(deps.io, parquet, .{})) |_| {} else |_| {
        if (deps.table_busy.swap(true, .acquire))
            return errorResponse(arena, .service_unavailable, "the server is reading another table", "Reload in a moment.");
        defer deps.table_busy.store(false, .release);
        const src = try uniqueTmp(arena, deps, try std.fmt.allocPrint(arena, "{s}/{s}.src.{t}", .{ dir, hash, kind }));
        defer cwd.deleteFile(deps.io, src) catch {};
        if (!(try downloadTo(deps, scope, try itemKey(arena, hash), src))) return error.Storage;
        const tmp = try uniqueTmp(arena, deps, parquet);
        var db = duck.Db.open(arena, .{ .allowed_dir = dir, .threads = 1 }) catch return error.Storage;
        defer db.close();
        offload(deps, table_rows.convert, .{ arena, &db, src, kind, tmp }) catch |err| {
            cwd.deleteFile(deps.io, tmp) catch {};
            return switch (err) {
                error.QueryFailed => json(arena, .ok, .{ .status = "unreadable", .reason = @as(?[]const u8, "not a readable table: DuckDB could not read it as its file name says") }),
                error.OutOfMemory => error.OutOfMemory,
                else => error.Storage,
            };
        };
        std.Io.Dir.rename(cwd, tmp, cwd, parquet, deps.io) catch return error.Storage;
        pruneKind(arena, deps, dir, ".table.parquet", ".table.none");
    }

    var db = try duckFor(arena, deps, dir);
    defer db.close();
    return switch (try browseQuery(deps, table_rows.page, .{ arena, &db, parquet, filters, offset, limit, at })) {
        .page => |text| .{ .status = .ok, .body = try std.fmt.allocPrint(arena, "{{\"status\":\"done\",\"page\":{s}}}", .{text}) },
        .refused => |column| errorResponse(arena, .bad_request, try std.fmt.allocPrint(arena, "the table has no column '{s}' to filter that way", .{column}), "Pick a value from the column's distribution."),
    };
}

/// A version's browse index, ready to query, or the answer that says why
/// not: a bad or foreign commit, or another build holding the slot.
const Indexed = union(enum) { ready: BrowseIndex, refused: Response };

fn indexFor(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, commit: ?[]const u8) HandleError!Indexed {
    const c = commit orelse
        return .{ .refused = errorResponse(arena, .bad_request, "this needs a version", "Pick a version from the version picker.") };
    if (Uuid.parse(c) == error.InvalidUuid)
        return .{ .refused = errorResponse(arena, .bad_request, "that is not a commit id", "Pick a version from the version picker.") };
    // Indexes are cached by commit alone, so the commit is checked to be
    // this dataset's before any cache is consulted.
    const mine = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM commits WHERE commit_id = $1::uuid AND dataset_id = $2::uuid", .{ c, ds.id }) catch return error.Db;
    if (mine == null) return .{ .refused = errorResponse(arena, .not_found, "no such version in this dataset", "Pick a version from the version picker.") };
    const index = (try browseIndex(arena, deps, scope, ds, c)) orelse
        return .{ .refused = errorResponse(arena, .service_unavailable, "the server is indexing another version", "Reload in a moment.") };
    return .{ .ready = index };
}

fn limitOf(route: DatasetRoute, default: u32) HandleError!u32 {
    const raw = route.queryParam("limit") orelse return default;
    const n = std.fmt.parseInt(u32, raw, 10) catch return error.BadRequest;
    return std.math.clamp(n, 1, browse_mod.max_limit);
}

/// Maps a DuckDB failure to the API's errors.
fn duckErr(err: browse_mod.Error) HandleError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Storage;
}

/// One page of a version, filtered, with facets and a cursor
/// (browse/browse.zig has the contract), from the version's index.
fn browse(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, route: DatasetRoute) HandleError!Response {
    const index = switch (try indexFor(arena, deps, scope, ds, route.queryParam("commit"))) {
        .ready => |ix| ix,
        .refused => |res| return res,
    };
    var q: browse_mod.Query = .{
        .q = try param(arena, route, "q"),
        .split = try param(arena, route, "split"),
        .class = try param(arena, route, "class"),
        .type = try param(arena, route, "type"),
        .after = try param(arena, route, "after"),
        .item = try param(arena, route, "item"),
        .anns = try param(arena, route, "anns"),
        .attr = try param(arena, route, "attr"),
        .identity = try param(arena, route, "identity"),
        .size = try param(arena, route, "size"),
        .author = try param(arena, route, "author"),
        .policy = try param(arena, route, "policy"),
        .num = try param(arena, route, "num"),
        .limit = try limitOf(route, browse_mod.default_limit),
        .facets = !std.mem.eql(u8, (try param(arena, route, "facets")) orelse "1", "0"),
        .sample = std.mem.eql(u8, (try param(arena, route, "sample")) orelse "0", "1"),
    };
    // A numeric attribute's range, its ends as numbers (either may be open).
    inline for (.{ "num_from", "num_to" }) |name| if (try param(arena, route, name)) |text| {
        const v = std.fmt.parseFloat(f64, text) catch
            return errorResponse(arena, .bad_request, name ++ " is not a number", "Pick a bar of the attribute's histogram, or write a number.");
        if (!std.math.isFinite(v))
            return errorResponse(arena, .bad_request, name ++ " is not a number", "Pick a bar of the attribute's histogram, or write a number.");
        @field(q, name) = v;
    };
    if (q.q) |text| if (text.len == 0) {
        q.q = null;
    };
    // Changed since a release (`since=v1.0.0`, by name, so a link reads as
    // it is meant): the pair's diff, the one compare keeps, earlier first.
    if (try param(arena, route, "since")) |name| {
        const at = deps.db.rawOne([]const u8, scope, "SELECT commit_id::text FROM refs WHERE dataset_id = $1::uuid AND name = $2 AND kind = 'release'", .{ ds.id, name }) catch return error.Db;
        const since_commit = at orelse
            return errorResponse(arena, .not_found, try std.fmt.allocPrint(arena, "no release is named {s}", .{name}), "Pick a release from the \"Changed since\" list.");
        const earlier = switch (try indexFor(arena, deps, scope, ds, since_commit)) {
            .ready => |ix| ix,
            .refused => |res| return res,
        };
        q.since = (try diffIndex(arena, deps, scope, ds, since_commit, route.queryParam("commit").?, earlier, index)) orelse
            return errorResponse(arena, .service_unavailable, "the server is indexing another version", "Reload in a moment.");
    }
    var db = try duckFor(arena, deps, index.dir);
    defer db.close();
    // The counts and facets of a page nothing narrows are the version's
    // own: the same for every visitor, on every page of it. Worked out
    // once and kept beside the index, they are most of such a page's cost
    // at 1M items (0.28 of 0.39 s, 2026-11-30), and it is the page every
    // visit to a dataset opens on.
    const kept_path: ?[]const u8 = if (q.facets and browse_mod.unfiltered(q)) try countsPath(arena, index.files) else null;
    if (kept_path) |path| if (readCounts(arena, deps, path)) |kept| {
        q.facets = false;
        var answer = try browseQuery(deps, browse_mod.queryIndex, .{ arena, &db, index.files, q });
        answer.total = kept.total;
        answer.matched = kept.matched;
        answer.facets = kept.facets;
        answer.classes = kept.classes;
        return json(arena, .ok, try withMedia(arena, deps, scope, answer));
    };
    const answer = try browseQuery(deps, browse_mod.queryIndex, .{ arena, &db, index.files, q });
    if (kept_path) |path| writeCounts(arena, deps, path, .{ .total = answer.total, .matched = answer.matched, .facets = answer.facets, .classes = answer.classes });
    return json(arena, .ok, try withMedia(arena, deps, scope, answer));
}

/// What an unfiltered page says of its whole version, as kept on disk.
const KeptCounts = struct {
    total: u64,
    matched: u64,
    facets: browse_mod.Facets,
    classes: []browse_mod.Facet,
};

/// The kept counts' file: beside the index, under its name, so it is the
/// index format's and goes when the index is pruned (`pruneKind`).
const counts_suffix = ".counts.json";

fn countsPath(arena: std.mem.Allocator, files: browse_mod.Files) error{OutOfMemory}![]const u8 {
    const main = ".items.parquet";
    const stem = if (std.mem.endsWith(u8, files.items, main)) files.items[0 .. files.items.len - main.len] else files.items;
    return std.fmt.allocPrint(arena, "{s}" ++ counts_suffix, .{stem});
}

/// The kept counts, or null: none kept yet, or a file that does not read
/// as one (then they are worked out again and written over it).
fn readCounts(arena: std.mem.Allocator, deps: *Deps, path: []const u8) ?KeptCounts {
    const text = std.Io.Dir.cwd().readFileAlloc(deps.io, path, arena, .limited(4 * 1024 * 1024)) catch return null;
    return std.json.parseFromSliceLeaky(KeptCounts, arena, text, .{ .ignore_unknown_fields = true }) catch null;
}

/// Kept for the next visitor; failing to keep them costs only their time.
/// Written whole under a name of its own, then renamed into place: two
/// requests may work the same counts out at once.
fn writeCounts(arena: std.mem.Allocator, deps: *Deps, path: []const u8, counts: KeptCounts) void {
    const text = std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(counts, .{})}) catch return;
    const tmp = uniqueTmp(arena, deps, path) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.writeFile(deps.io, .{ .sub_path = tmp, .data = text }) catch return;
    std.Io.Dir.rename(cwd, tmp, cwd, path, deps.io) catch cwd.deleteFile(deps.io, tmp) catch {};
}

/// How much a subset would take (`split=` and `class=`, each repeatable):
/// the overview's "use this dataset" size line.
fn browseSize(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, route: DatasetRoute) HandleError!Response {
    const index = switch (try indexFor(arena, deps, scope, ds, route.queryParam("commit"))) {
        .ready => |ix| ix,
        .refused => |res| return res,
    };
    const splits = try paramAll(arena, route, "split");
    const classes = try paramAll(arena, route, "class");
    var db = try duckFor(arena, deps, index.dir);
    defer db.close();
    const size = try browseQuery(deps, browse_mod.subsetSize, .{ arena, &db, index.files, splits, classes });
    return json(arena, .ok, size);
}

/// One folder of a version (`prefix=`, "" for the top): subfolders with
/// their counts, and a page of the files in it.
fn browseDir(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, route: DatasetRoute) HandleError!Response {
    const index = switch (try indexFor(arena, deps, scope, ds, route.queryParam("commit"))) {
        .ready => |ix| ix,
        .refused => |res| return res,
    };
    const prefix = (try param(arena, route, "prefix")) orelse "";
    if (prefix.len > 0 and prefix[prefix.len - 1] != '/') return error.BadRequest;
    var db = try duckFor(arena, deps, index.dir);
    defer db.close();
    const listing = try browseQuery(deps, browse_mod.listDir, .{ arena, &db, index.files, prefix, try param(arena, route, "after"), try limitOf(route, browse_mod.max_limit) });
    return json(arena, .ok, listing);
}

/// The dashboard's compare of two versions (`a=`, `b=`): the summary, a
/// page of item changes, and on the first page the visual diff.
fn browseCompare(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, route: DatasetRoute) HandleError!Response {
    const a = switch (try indexFor(arena, deps, scope, ds, route.queryParam("a"))) {
        .ready => |ix| ix,
        .refused => |res| return res,
    };
    const b = switch (try indexFor(arena, deps, scope, ds, route.queryParam("b"))) {
        .ready => |ix| ix,
        .refused => |res| return res,
    };
    const pair = (try diffIndex(arena, deps, scope, ds, route.queryParam("a").?, route.queryParam("b").?, a, b)) orelse
        return errorResponse(arena, .service_unavailable, "the server is indexing another version", "Reload in a moment.");
    var db = try duckFor(arena, deps, a.dir);
    defer db.close();
    const prefix = (try param(arena, route, "prefix")) orelse "";
    if (prefix.len > 0 and prefix[prefix.len - 1] != '/') return error.BadRequest;
    var page = try browseQuery(deps, browse_mod.comparePage, .{ arena, &db, a.files, b.files, pair, try param(arena, route, "after"), try limitOf(route, browse_mod.max_limit), prefix });
    // Dimensions, as everywhere: read now, never frozen into an index.
    var hashes: std.ArrayList([]const u8) = .empty;
    for (page.visual) |v| {
        if (v.before) |x| try hashes.append(arena, x.hash);
        if (v.after) |x| try hashes.append(arena, x.hash);
    }
    const dims = try dimsOf(arena, deps, scope, hashes.items);
    const visual = try arena.dupe(@TypeOf(page.visual[0]), page.visual);
    for (visual) |*v| {
        inline for (.{ &v.before, &v.after }) |side| if (side.*) |*x| if (dims.get(x.hash)) |d| {
            x.width = d.width;
            x.height = d.height;
        };
    }
    page.visual = visual;
    return json(arena, .ok, page);
}

const Dims = struct { width: ?u32, height: ?u32, pages: ?u32 = null };

/// Image dimensions by content hash, from the items' media metadata.
fn dimsOf(arena: std.mem.Allocator, deps: *Deps, scope: anytype, hashes: []const []const u8) HandleError!std.StringHashMapUnmanaged(Dims) {
    var out: std.StringHashMapUnmanaged(Dims) = .empty;
    if (hashes.len == 0) return out;
    var joined: std.ArrayList(u8) = .empty;
    for (hashes, 0..) |h, i| {
        if (i > 0) try joined.append(arena, ',');
        try joined.appendSlice(arena, h);
    }
    const Meta = struct {
        pub const nilo_table = .projection;
        hash: []const u8,
        width: ?i32,
        height: ?i32,
        pages: ?i32,
    };
    const metas = deps.db.raw(Meta, scope, "SELECT encode(item_hash, 'hex') AS hash, (meta->>'width')::int AS width, (meta->>'height')::int AS height, (meta->>'pages')::int AS pages " ++
        "FROM items WHERE item_hash IN (SELECT decode(h, 'hex') FROM unnest(string_to_array($1, ',')) h)", .{joined.items}) catch return error.Db;
    for (metas) |m| try out.put(arena, try arena.dupe(u8, m.hash), .{
        .width = if (m.width) |w| (if (w > 0) @intCast(w) else null) else null,
        .height = if (m.height) |h| (if (h > 0) @intCast(h) else null) else null,
        .pages = if (m.pages) |n| (if (n > 0) @intCast(n) else null) else null,
    });
    return out;
}

/// The page's media metadata (an image's dimensions), read now: the
/// worker fills it in after ingest, so it is never part of an index.
fn withMedia(arena: std.mem.Allocator, deps: *Deps, scope: anytype, answer: browse_mod.Answer) HandleError!browse_mod.Answer {
    var out = answer;
    var hashes: std.ArrayList([]const u8) = .empty;
    for (answer.items) |item| try hashes.append(arena, item.hash);
    if (answer.open) |item| try hashes.append(arena, item.hash);
    const dims = try dimsOf(arena, deps, scope, hashes.items);
    const items = try arena.dupe(browse_mod.Item, answer.items);
    for (items) |*item| if (dims.get(item.hash)) |d| {
        item.width = d.width;
        item.height = d.height;
        item.pages = d.pages;
    };
    out.items = items;
    if (out.open) |*item| if (dims.get(item.hash)) |d| {
        item.width = d.width;
        item.height = d.height;
        item.pages = d.pages;
    };
    return out;
}

/// A query parameter, percent-decoded; present-but-empty is "" (the
/// "no split" value), absent is null.
fn param(arena: std.mem.Allocator, route: DatasetRoute, key: []const u8) HandleError!?[]const u8 {
    const raw = route.queryParam(key) orelse return null;
    return std.Uri.percentDecodeInPlace(try arena.dupe(u8, raw));
}

/// Every value of a repeated query parameter, percent-decoded.
fn paramAll(arena: std.mem.Allocator, route: DatasetRoute, key: []const u8) HandleError![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, route.query, '&');
    while (it.next()) |pair| {
        const eq_at = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq_at], key)) continue;
        try out.append(arena, std.Uri.percentDecodeInPlace(try arena.dupe(u8, pair[eq_at + 1 ..])));
    }
    return out.items;
}

pub const BrowseIndex = struct { dir: []const u8, files: browse_mod.Files };

fn releaseSlot(deps: *Deps) void {
    deps.browse_building.store(false, .release);
}

/// How long a request waits for the one build slot, or for the build of
/// the very version it asked for (a 1M-item index takes about 25 s).
const browse_wait_ms = 90_000;

const Slot = enum { taken, ready, busy };

/// The one build slot, taken in turn: in a server a request that finds it
/// held waits its turn (the builds stay one at a time, which is what keeps
/// memory bounded) instead of answering 503 at once; under a load test with
/// four writers' new versions being prepared, a compare was refused. While
/// it waits, `ready` (the file the build would write) may appear, built by
/// whoever held the slot: then nothing is built at all. Outside a server
/// (tests, admin commands) it never waits.
fn takeSlot(deps: *Deps, ready: []const u8) Slot {
    const cwd = std.Io.Dir.cwd();
    var waited: u32 = 0;
    while (true) {
        if (cwd.statFile(deps.io, ready, .{})) |_| return .ready else |_| {}
        if (!deps.browse_building.swap(true, .acquire)) return .taken;
        if (!deps.offload or waited >= browse_wait_ms) return .busy;
        nilo.sleep(250) catch return .busy; // the server is stopping
        waited += 250;
    }
}

/// The version's browse index on local disk, fetched from storage (kept
/// there for every version once built) or built from history the first
/// time; null while another build holds the one build slot. Commits are sealed, so an index never
/// goes stale; the folder keeps the most recent `browse_cache_max`.
pub fn browseIndex(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, commit: []const u8) HandleError!?BrowseIndex {
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(deps.io, deps.browse_dir) catch return error.Storage;
    const dir = cwd.realPathFileAlloc(deps.io, deps.browse_dir, arena) catch return error.Storage;
    const index: BrowseIndex = .{ .dir = dir, .files = browse_mod.Files.of(arena, dir, commit) catch return error.OutOfMemory };
    if (cwd.statFile(deps.io, index.files.items, .{})) |_| return index else |_| {}

    _ = Uuid.parse(commit) catch return error.BadRequest;
    // Its turn at the slot; or the index appears while it waits, built by
    // the build ahead of it (the background worker, after a push).
    switch (takeSlot(deps, index.files.items)) {
        .ready => return index,
        .busy => return null,
        .taken => {},
    }
    defer releaseSlot(deps);
    if (cwd.statFile(deps.io, index.files.items, .{})) |_| return index else |_| {}

    // Built before, here or by another server: storage keeps every index.
    fetched: {
        const keys = try browseKeys(arena, ds.id, commit);
        // Annotations first: an index exists once its items file does.
        for ([_][2][]const u8{ .{ keys.anns, index.files.anns }, .{ keys.items, index.files.items } }) |pair| {
            const tmp = try uniqueTmp(arena, deps, pair[1]);
            if (!(try downloadTo(deps, scope, pair[0], tmp))) break :fetched;
            std.Io.Dir.rename(cwd, tmp, cwd, pair[1], deps.io) catch return error.Storage;
        }
        pruneBrowse(arena, deps, dir);
        return index;
    }

    // One pass over history (core/version.zig), then DuckDB's conversion,
    // in working files of this build's own.
    const build = index.files.forBuild(arena, deps.io) catch return error.OutOfMemory;
    const lines = try openLines(deps, build);
    defer deps.gpa.destroy(lines);
    _ = versions.pass(deps.gpa, deps.db, scope, ds.id, commit, .{ .items = lines.items(), .annotations = lines.anns(), .fan_io = if (deps.offload) nilo.io() else null }) catch |err| {
        lines.discard(deps, build);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => error.Storage,
            else => error.Db,
        };
    };
    lines.close(deps);
    try convertLines(arena, deps, build);
    storeBrowseIndex(arena, deps, scope, ds, commit, index.files);
    pruneBrowse(arena, deps, dir);
    return index;
}

/// A temp name beside `path` that no other server sharing the folder will
/// write: downloads land there, then rename into place.
fn uniqueTmp(arena: std.mem.Allocator, deps: *Deps, path: []const u8) error{OutOfMemory}![]const u8 {
    var token: [8]u8 = undefined;
    deps.io.random(&token);
    return std.fmt.allocPrint(arena, "{s}.{x}.tmp", .{ path, &token });
}

/// The two line files a pass writes, open, with their writers.
const Lines = struct {
    items_file: std.Io.File,
    anns_file: std.Io.File,
    items_w: std.Io.File.Writer,
    anns_w: std.Io.File.Writer,
    items_buf: [64 * 1024]u8,
    anns_buf: [64 * 1024]u8,

    fn items(self: *Lines) *std.Io.Writer {
        return &self.items_w.interface;
    }
    fn anns(self: *Lines) *std.Io.Writer {
        return &self.anns_w.interface;
    }
    fn close(self: *Lines, deps: *Deps) void {
        self.items_file.close(deps.io);
        self.anns_file.close(deps.io);
    }
    fn discard(self: *Lines, deps: *Deps, files: browse_mod.Files) void {
        self.close(deps);
        std.Io.Dir.cwd().deleteFile(deps.io, files.items_lines) catch {};
        std.Io.Dir.cwd().deleteFile(deps.io, files.ann_lines) catch {};
    }
};

fn openLines(deps: *Deps, files: browse_mod.Files) HandleError!*Lines {
    const lines = deps.gpa.create(Lines) catch return error.OutOfMemory;
    errdefer deps.gpa.destroy(lines);
    const cwd = std.Io.Dir.cwd();
    lines.items_file = cwd.createFile(deps.io, files.items_lines, .{ .truncate = true }) catch return error.Storage;
    lines.anns_file = cwd.createFile(deps.io, files.ann_lines, .{ .truncate = true }) catch {
        lines.items_file.close(deps.io);
        return error.Storage;
    };
    lines.items_w = lines.items_file.writer(deps.io, &lines.items_buf);
    lines.anns_w = lines.anns_file.writer(deps.io, &lines.anns_buf);
    return lines;
}

/// The lines → Parquet, in a database of its own with one thread: index
/// builds run one at a time, and one thread keeps the conversion near
/// 250 MB at 1M items where two take near 600 MB.
fn convertLines(arena: std.mem.Allocator, deps: *Deps, files: browse_mod.Files) HandleError!void {
    const dir = std.fs.path.dirname(files.items) orelse return error.Storage;
    var db = duck.Db.open(arena, .{ .allowed_dir = dir, .threads = 1 }) catch return error.Storage;
    defer db.close();
    offload(deps, browse_mod.convertIndex, .{ arena, deps.io, &db, files }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Storage,
    };
}

/// Streams the object at `key` into the file at `path`, holding none of
/// it; false when storage does not have it (the partial file is removed).
fn downloadTo(deps: *Deps, scope: anytype, key: []const u8, path: []const u8) HandleError!bool {
    const cwd = std.Io.Dir.cwd();
    var file = cwd.createFile(deps.io, path, .{ .truncate = true }) catch return error.Storage;
    var buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(deps.io, &buf);
    const ok = if (deps.s3.streamTo(scope, key, &fw.interface)) |_| (if (fw.interface.flush()) |_| true else |_| false) else |_| false;
    file.close(deps.io);
    if (!ok) cwd.deleteFile(deps.io, path) catch {};
    return ok;
}

/// manifests/<dataset_id>/<commit_id>.<format>.{items,anns}.parquet, beside the
/// release's canonical manifest (CLAUDE.md, storage layout). Derived and
/// rebuildable: the release's hash is over the canonical stream.
fn browseKeys(arena: std.mem.Allocator, dataset_id: []const u8, commit: []const u8) HandleError!struct { items: []const u8, anns: []const u8 } {
    return .{
        .items = try std.fmt.allocPrint(arena, "manifests/{s}/{s}." ++ browse_mod.index_format ++ ".items.parquet", .{ dataset_id, commit }),
        .anns = try std.fmt.allocPrint(arena, "manifests/{s}/{s}." ++ browse_mod.index_format ++ ".anns.parquet", .{ dataset_id, commit }),
    };
}

/// Keeps a version's index in storage, so another server (or this one,
/// after a restart) fetches it instead of rebuilding. Best-effort: the
/// index can always be built again from history.
fn storeBrowseIndex(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, commit: []const u8, files: browse_mod.Files) void {
    const keys = browseKeys(arena, ds.id, commit) catch return;
    for ([_][2][]const u8{ .{ keys.anns, files.anns }, .{ keys.items, files.items } }) |pair| {
        deps.s3.putFile(scope, deps.io, pair[0], pair[1]) catch {
            std.log.warn("browse: could not store the index of a release; it will be rebuilt when needed", .{});
            return;
        };
    }
}

/// A pair's diff (browse.DiffFiles) on local disk: kept, fetched from
/// storage, or built now under the one build slot, in a one-thread
/// database of its own (the whole-version joins spill past its ceiling
/// rather than fail); null while another build holds the slot. Both
/// versions are sealed, so a diff never goes stale.
fn diffIndex(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, a: []const u8, b: []const u8, ia: BrowseIndex, ib: BrowseIndex) HandleError!?browse_mod.DiffFiles {
    const cwd = std.Io.Dir.cwd();
    const d = browse_mod.DiffFiles.of(arena, ia.dir, a, b) catch return error.OutOfMemory;
    switch (takeSlot(deps, d.items)) {
        .ready => return d,
        .busy => return null,
        .taken => {},
    }
    defer releaseSlot(deps);
    if (cwd.statFile(deps.io, d.items, .{})) |_| return d else |_| {}

    const keys = [_][]const u8{
        try std.fmt.allocPrint(arena, "diffs/{s}/{s}-{s}." ++ browse_mod.diff_format ++ ".anns.parquet", .{ ds.id, a, b }),
        try std.fmt.allocPrint(arena, "diffs/{s}/{s}-{s}." ++ browse_mod.diff_format ++ ".items.parquet", .{ ds.id, a, b }),
    };
    const local = [_][]const u8{ d.anns, d.items };
    fetched: {
        for (keys, local) |key, path| {
            const tmp = try uniqueTmp(arena, deps, path);
            if (!(try downloadTo(deps, scope, key, tmp))) break :fetched;
            std.Io.Dir.rename(cwd, tmp, cwd, path, deps.io) catch return error.Storage;
        }
        return d;
    }
    {
        var db = duck.Db.open(arena, .{ .allowed_dir = ia.dir }) catch return error.Storage;
        defer db.close();
        offload(deps, browse_mod.buildDiff, .{ arena, deps.io, &db, ia.files, ib.files, d }) catch |err| return duckErr(err);
    }
    for (keys, local) |key, path| deps.s3.putFile(scope, deps.io, key, path) catch {
        std.log.warn("browse: could not store a diff; it will be rebuilt when needed", .{});
        break;
    };
    pruneBrowse(arena, deps, ia.dir);
    return d;
}

fn pruneBrowse(arena: std.mem.Allocator, deps: *Deps, dir_path: []const u8) void {
    // Versions' indexes and pairs' diffs, each kept to the most recent few.
    pruneKind(arena, deps, dir_path, ".diff-items.parquet", ".diff-anns.parquet");
    pruneKind(arena, deps, dir_path, ".items.parquet", ".anns.parquet");
}

fn pruneKind(arena: std.mem.Allocator, deps: *Deps, dir_path: []const u8, comptime main: []const u8, comptime partner: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(deps.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(deps.io);
    const Entry = struct { name: []const u8, mtime: i96 };
    var entries: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (it.next(deps.io) catch return) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, main)) continue;
        // ".items.parquet" must not count a diff's ".diff-items.parquet".
        if (comptime std.mem.eql(u8, main, ".items.parquet")) if (std.mem.endsWith(u8, entry.name, ".diff-items.parquet")) continue;
        const stat = dir.statFile(deps.io, entry.name, .{}) catch continue;
        entries.append(arena, .{ .name = arena.dupe(u8, entry.name) catch return, .mtime = stat.mtime.nanoseconds }) catch return;
    }
    if (entries.items.len <= deps.browse_cache_max) return;
    std.mem.sort(Entry, entries.items, {}, struct {
        fn newer(_: void, a: Entry, b: Entry) bool {
            return a.mtime > b.mtime;
        }
    }.newer);
    for (entries.items[deps.browse_cache_max..]) |old| {
        dir.deleteFile(deps.io, old.name) catch {};
        const stem = old.name[0 .. old.name.len - main.len];
        const anns = std.fmt.allocPrint(arena, "{s}" ++ partner, .{stem}) catch continue;
        dir.deleteFile(deps.io, anns) catch {};
        // An index's kept counts go with it.
        const counts = std.fmt.allocPrint(arena, "{s}" ++ counts_suffix, .{stem}) catch continue;
        dir.deleteFile(deps.io, counts) catch {};
    }
}

const RowDiffBody = struct {
    a: []const u8,
    b: []const u8,
    path_a: []const u8,
    path_b: []const u8,
    /// The version `b` is from: its `.cidkeys` names the table's key.
    /// Without it (an older client) rows are compared whole.
    commit_b: ?[]const u8 = null,
};

/// The key columns `.cidkeys` declares for `path` at a version, or none:
/// the file as that version holds it, read whole (it is small; one over
/// 64 KB declares nothing).
fn tableKey(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, commit: []const u8, path: []const u8) HandleError![]const []const u8 {
    if (Uuid.parse(commit) == error.InvalidUuid) return error.BadRequest;
    const where = versions.at(deps.db, scope, ds.id, commit) catch |err| switch (err) {
        error.NoSuchCommit => return &.{},
        else => return error.Db,
    };
    const Row = struct {
        pub const nilo_table = .projection;
        op: []const u8,
        hash: []const u8,
    };
    const row = (deps.db.rawOne(Row, scope, "SELECT op, encode(item_hash, 'hex') AS hash FROM item_revisions " ++
        "WHERE dataset_id = $1::uuid AND path = '.cidkeys' " ++
        "AND ((branch = 'main' AND rev_id <= $4::uuid) OR (branch = $2 AND rev_id <= $3::uuid)) ORDER BY rev_id DESC LIMIT 1", .{ ds.id, where.branch, where.cutoff, where.main_cutoff }) catch return error.Db) orelse return &.{};
    if (eql(row.op, "delete")) return &.{};
    const text = deps.s3.getHead(scope, itemKey(arena, row.hash) catch return error.OutOfMemory, 64 * 1024) catch return &.{};
    const rules = try table_keys.parse(arena, text);
    return table_keys.keyFor(rules, path) orelse &.{};
}

/// The largest table file a row diff reads. Larger tables belong in
/// partitioned files (CLAUDE.md, non-goals), which diff one by one.
pub const rowdiff_max_bytes: u64 = 128 * 1024 * 1024;

/// Row-level diff of two contents of a table file (CLAUDE.md, Formats):
/// rows added and removed, or the column change. Computed in the server
/// build the first time anyone asks, then answered from `row_diffs`.
/// Both contents must belong to this dataset (invariant 12). A restricted
/// dataset is answered with counts and columns only: rows are content.
fn rowDiff(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(RowDiffBody, arena, body) orelse return error.BadRequest;
    if (!validHashHex(req.a) or !validHashHex(req.b)) return error.BadRequest;
    const kind_a = table_stats.kindOf(req.path_a) orelse
        return json(arena, .ok, .{ .status = "not_a_table", .reason = @as(?[]const u8, "only CSV, Parquet and JSONL files are compared by rows") });
    const kind_b = table_stats.kindOf(req.path_b) orelse
        return json(arena, .ok, .{ .status = "not_a_table", .reason = @as(?[]const u8, "only CSV, Parquet and JSONL files are compared by rows") });
    for ([_][]const u8{ req.a, req.b }) |hash| {
        const here = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM dataset_hashes WHERE dataset_id = $1::uuid AND item_hash = decode($2, 'hex')", .{ ds.id, hash }) catch return error.Db;
        if (here == null) return errorResponse(arena, .not_found, "no such item in this dataset", "Run 'cid diff <a> <b>' with two versions of this dataset.");
    }
    const ka = @tagName(kind_a);
    const kb = @tagName(kind_b);
    const key: []const []const u8 = if (req.commit_b) |c| try tableKey(arena, deps, scope, ds, c, req.path_b) else &.{};
    const key_text = try std.mem.join(arena, ",", key);

    const Cached = struct {
        pub const nilo_table = .projection;
        status: []const u8,
        result: ?[]const u8,
        reason: ?[]const u8,
    };
    const lookup = "SELECT status, result::text AS result, reason FROM row_diffs WHERE hash_a = decode($1, 'hex') AND hash_b = decode($2, 'hex') AND kind_a = $3 AND kind_b = $4 AND key = $5";
    var cached = deps.db.rawOne(Cached, scope, lookup, .{ req.a, req.b, ka, kb, key_text }) catch return error.Db;

    if (cached == null) {
        const Size = struct {
            pub const nilo_table = .projection;
            size_bytes: i64,
        };
        for ([_][]const u8{ req.a, req.b }) |hash| {
            const size = deps.db.rawOne(Size, scope, "SELECT size_bytes FROM items WHERE item_hash = decode($1, 'hex')", .{hash}) catch return error.Db;
            if (size) |sz| if (sz.size_bytes > rowdiff_max_bytes)
                return json(arena, .ok, .{ .status = "too_large", .reason = @as(?[]const u8, "over 128 MB; split large tables into partitioned files to compare them by rows") });
        }
        if (deps.rowdiff_busy.swap(true, .acquire))
            return errorResponse(arena, .service_unavailable, "the server is comparing another table", "Run the command again in a moment.");
        defer deps.rowdiff_busy.store(false, .release);

        const outcome = try computeRowDiff(arena, deps, scope, req, kind_a, kind_b, key);
        _ = deps.db.exec(scope, "INSERT INTO row_diffs (hash_a, hash_b, kind_a, kind_b, key, status, result, reason) " ++
            "VALUES (decode($1, 'hex'), decode($2, 'hex'), $3, $4, $5, $6, $7::jsonb, $8) ON CONFLICT DO NOTHING", .{ req.a, req.b, ka, kb, key_text, outcome.status, outcome.result, outcome.reason }) catch return error.Db;
        cached = .{ .status = outcome.status, .result = outcome.result, .reason = outcome.reason };
    }

    const c = cached.?;
    const diff: ?std.json.Value = jsonValue(arena, c.result);
    if (diff == null or !ds.restricted)
        return json(arena, .ok, .{ .status = c.status, .reason = c.reason, .diff = diff, .withheld = false });
    var kept = diff.?;
    if (kept == .object) {
        _ = kept.object.orderedRemove("added_sample");
        _ = kept.object.orderedRemove("removed_sample");
        _ = kept.object.orderedRemove("changed_sample");
    }
    return json(arena, .ok, .{ .status = c.status, .reason = c.reason, .diff = kept, .withheld = true });
}

const RowDiffOutcome = struct { status: []const u8, result: ?[]const u8 = null, reason: ?[]const u8 = null };

/// Fetches both contents into the scratch folder and has DuckDB compare
/// them there. Storage trouble is an error (asked again, computed again);
/// a file DuckDB cannot read is an answer, kept like any other.
fn computeRowDiff(arena: std.mem.Allocator, deps: *Deps, scope: anytype, req: RowDiffBody, kind_a: table_stats.Kind, kind_b: table_stats.Kind, key: []const []const u8) HandleError!RowDiffOutcome {
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(deps.io, deps.work_dir) catch return error.Storage;
    const dir = cwd.realPathFileAlloc(deps.io, deps.work_dir, arena) catch return error.Storage;
    const path_a = try std.fmt.allocPrint(arena, "{s}/{s}.a.{t}", .{ dir, req.a, kind_a });
    const path_b = try std.fmt.allocPrint(arena, "{s}/{s}.b.{t}", .{ dir, req.b, kind_b });
    defer cwd.deleteFile(deps.io, path_a) catch {};
    defer cwd.deleteFile(deps.io, path_b) catch {};
    for ([_][2][]const u8{ .{ req.a, path_a }, .{ req.b, path_b } }) |pair| {
        if (!(try downloadTo(deps, scope, itemKey(arena, pair[0]) catch return error.OutOfMemory, pair[1]))) return error.Storage;
    }

    var db = duck.Db.open(arena, .{ .allowed_dir = dir, .threads = 1 }) catch return error.Storage;
    defer db.close();
    const text = offload(deps, rowdiff_mod.compute, .{ arena, &db, path_a, kind_a, path_b, kind_b, key }) catch |err| switch (err) {
        error.QueryFailed => return .{ .status = "unreadable", .reason = "not a readable table: DuckDB could not read one of the two versions as its file name says" },
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Storage,
    };
    return .{ .status = "done", .result = text };
}

/// How much of a text item the drawer shows.
const text_head_bytes = 64 * 1024;

/// The opening of a text item, for the drawer (media-native: a text file
/// reads as text, never "no preview"): its first 64 KB, cut back to a
/// whole character, read with a ranged GET so a large file is never held.
/// Shown, never interpreted (invariant 15). A restricted dataset's text is
/// content: withheld, and handed out by a logged reveal (invariant 20).
/// `bytes` asks for less than the drawer's 64 KB: a gallery tile shows a
/// few lines, and reads only those from storage.
fn textHead(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, hash: []const u8, bytes: ?[]const u8) HandleError!Response {
    if (!validHashHex(hash)) return error.BadRequest;
    const most: u64 = if (bytes) |b| std.math.clamp(std.fmt.parseInt(u64, b, 10) catch return error.BadRequest, 1, text_head_bytes) else text_head_bytes;
    const Here = struct {
        pub const nilo_table = .projection;
        size_bytes: i64,
    };
    const here = (deps.db.rawOne(Here, scope, "SELECT i.size_bytes FROM items i WHERE i.item_hash = decode($1, 'hex') AND EXISTS " ++
        "(SELECT 1 FROM item_revisions r WHERE r.dataset_id = $2::uuid AND r.item_hash = i.item_hash)", .{ hash, ds.id }) catch return error.Db) orelse
        return errorResponse(arena, .not_found, "no such item in this dataset", "Pick the item from this dataset's Browse view.");
    if (ds.restricted) return json(arena, .ok, .{ .withheld = true, .size = here.size_bytes });
    return json(arena, .ok, try readTextHead(arena, deps, scope, hash, @intCast(here.size_bytes), most));
}

/// A PDF's pages the worker drew (at most `max_pages`), as presigned
/// URLs, with its page count. Only pages that already exist: nothing is
/// drawn on request. Never for a restricted dataset: its pages are its
/// text, withheld as the drawer's text is.
fn pdfPages(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, hash: []const u8) HandleError!Response {
    if (!validHashHex(hash)) return error.BadRequest;
    const Here = struct {
        pub const nilo_table = .projection;
        pages: ?i32,
        drawn: ?i32,
    };
    const here = (deps.db.rawOne(Here, scope, "SELECT (i.meta->>'pages')::int AS pages, (i.meta->>'page_images')::int AS drawn FROM items i " ++
        "WHERE i.item_hash = decode($1, 'hex') AND EXISTS " ++
        "(SELECT 1 FROM item_revisions r WHERE r.dataset_id = $2::uuid AND r.item_hash = i.item_hash)", .{ hash, ds.id }) catch return error.Db) orelse
        return errorResponse(arena, .not_found, "no such item in this dataset", "Pick the item from this dataset's Browse view.");
    const total: u32 = if (here.pages) |n| (if (n > 0) @intCast(n) else 0) else 0;
    if (ds.restricted) return json(arena, .ok, .{ .pages = total, .urls = &[_][]const u8{}, .withheld = true });
    const drawn: u32 = if (here.drawn) |n| @min(@as(u32, @intCast(@max(n, 0))), preview_worker.max_pages) else 0;
    const urls = try arena.alloc([]const u8, drawn);
    for (urls, 0..) |*u, i|
        u.* = deps.s3.presignGet(scope, preview_worker.pageKey(arena, hash, @intCast(i)) catch return error.OutOfMemory, presign_secs) catch return error.Storage;
    return json(arena, .ok, .{ .pages = total, .urls = urls, .withheld = false });
}

fn isPictureOrSound(media_type: []const u8) bool {
    inline for (.{ "image/", "video/", "audio/" }) |p| if (std.mem.startsWith(u8, media_type, p)) return true;
    return false;
}

const TextHead = struct { text: ?[]const u8, truncated: bool, binary: bool, size: u64, withheld: bool = false };

fn readTextHead(arena: std.mem.Allocator, deps: *Deps, scope: anytype, hash: []const u8, size: u64, most: u64) HandleError!TextHead {
    if (size == 0) return .{ .text = "", .truncated = false, .binary = false, .size = 0 };
    const bytes = deps.s3.getHead(scope, itemKey(arena, hash) catch return error.OutOfMemory, @min(size, most)) catch return error.Storage;
    // Cut back to a whole character; a NUL or broken UTF-8 is not text.
    var end = bytes.len;
    if (size > bytes.len) {
        var back: usize = 0;
        while (back < 3 and end > 0 and (bytes[end - 1] & 0xc0) == 0x80) : (back += 1) end -= 1;
        if (end > 0 and bytes[end - 1] >= 0xc0) end -= 1;
    }
    const text = bytes[0..end];
    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text))
        return .{ .text = null, .truncated = false, .binary = true, .size = size };
    return .{ .text = text, .truncated = size > bytes.len, .binary = false, .size = size };
}

/// A table's statistics without its content: rows, and per column only
/// name, type and the share of nulls.
fn shapeOnly(arena: std.mem.Allocator, stats: std.json.Value) HandleError!std.json.Value {
    if (stats != .object) return .null;
    var out: std.json.ObjectMap = .empty;
    if (stats.object.get("rows")) |rows| try out.put(arena, "rows", rows);
    var cols = std.json.Array.init(arena);
    if (stats.object.get("columns")) |columns| if (columns == .array) for (columns.array.items) |col| {
        if (col != .object) continue;
        var kept: std.json.ObjectMap = .empty;
        inline for (.{ "name", "type", "null_percent" }) |k| if (col.object.get(k)) |v| try kept.put(arena, k, v);
        try cols.append(.{ .object = kept });
    };
    try out.put(arena, "columns", .{ .array = cols });
    try out.put(arena, "sample", .{ .array = std.json.Array.init(arena) });
    return .{ .object = out };
}

const RevealBody = struct { hash: []const u8 };

/// The one way to a clear preview of a restricted item (invariant 20):
/// the reveal is written to the activity log first, then the clear
/// thumbnail and a download link are handed back. The item must belong to
/// this dataset — reading one dataset never reveals another's bytes
/// (invariant 12). An open dataset answers with the same shape, unlogged.
fn reveal(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(RevealBody, arena, body) orelse return error.BadRequest;
    if (!validHashHex(req.hash)) return error.BadRequest;
    const here = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM item_revisions WHERE dataset_id = $1::uuid AND item_hash = decode($2, 'hex') LIMIT 1", .{ ds.id, req.hash }) catch return error.Db;
    if (here == null) return errorResponse(arena, .not_found, "no such item in this dataset", "Pick the item from this dataset's Browse view, then reveal it again.");

    if (ds.restricted) try logActivity(arena, deps, scope, ds, try actorOf(arena, deps, caller), "reveal", req.hash, null);

    const built = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM previews WHERE item_hash = decode($1, 'hex') AND status = 'done'", .{req.hash}) catch return error.Db;
    const thumb: ?[]const u8 = if (built != null)
        deps.s3.presignGet(scope, preview_worker.thumbKey(arena, req.hash) catch return error.OutOfMemory, presign_secs) catch return error.Storage
    else
        null;
    const download = deps.s3.presignGet(scope, itemKey(arena, req.hash) catch return error.OutOfMemory, presign_secs) catch return error.Storage;
    // A revealed table shows its rows: the same record covers them.
    const table_text = deps.db.rawOne([]const u8, scope, "SELECT table_stats::text FROM previews WHERE item_hash = decode($1, 'hex') AND table_stats IS NOT NULL", .{req.hash}) catch return error.Db;
    const table: ?std.json.Value = if (table_text) |t| jsonValue(arena, t) else null;
    // …and a text item its opening, on the same record.
    const Media = struct {
        pub const nilo_table = .projection;
        size_bytes: i64,
        media_type: []const u8,
    };
    const media = deps.db.rawOne(Media, scope, "SELECT size_bytes, media_type FROM items WHERE item_hash = decode($1, 'hex')", .{req.hash}) catch return error.Db;
    const text: ?TextHead = if (media) |m| (if (isPictureOrSound(m.media_type)) null else readTextHead(arena, deps, scope, req.hash, @intCast(@max(m.size_bytes, 0)), text_head_bytes) catch null) else null;
    return json(arena, .ok, .{ .hash = req.hash, .thumb = thumb, .download = download, .table = table, .text = text, .logged = ds.restricted });
}

/// The dataset's activity log (docs/dashboard.md §4.7). It names who
/// revealed what, so it is the owners' to read: Maintainers, and the
/// server token, which administers everything.
///
/// 200 events a page, newest first, narrowed on the server (`what=`, an
/// action; `who=`, an account), so a filter reaches the whole log, not
/// only the newest page. Events have no id of their own, so a page ends
/// in a cursor (`before=`): the last event's time and how many events at
/// exactly that time were already shown, in a fixed order (who, what,
/// which, detail). The first page also lists every action and person the
/// log holds, for the filters.
pub const activity_page = 200;

fn activity(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, route: DatasetRoute) HandleError!Response {
    if (!(try isOwner(deps, scope, caller, ds)))
        return errorResponse(arena, .forbidden, "the activity log is for the dataset's owners", try std.fmt.allocPrint(arena, "Ask an owner ({s} on the dataset's repository) if you need to see it.", .{ownerRole(deps)}));
    const what = try param(arena, route, "what");
    const who = try param(arena, route, "who");
    // `before=<time>|<shown at that time>`, as the page before handed out
    // (the time ISO-written, with no space for a form encoder to mangle).
    var at: ?[]const u8 = null;
    var skip: i64 = 0;
    if (try param(arena, route, "before")) |cursor| {
        const bar = std.mem.lastIndexOfScalar(u8, cursor, '|') orelse return error.BadRequest;
        at = cursor[0..bar];
        skip = std.fmt.parseInt(i64, cursor[bar + 1 ..], 10) catch return error.BadRequest;
        if (at.?.len == 0 or skip < 0) return error.BadRequest;
        // A time Postgres cannot read is the caller's mistake, not the database's.
        _ = deps.db.rawOne([]const u8, scope, "SELECT $1::timestamptz::text", .{at}) catch return error.BadRequest;
    }
    const Event = struct {
        pub const nilo_table = .projection;
        ts: []const u8,
        at: []const u8,
        account_id: []const u8,
        display_name: ?[]const u8,
        action: []const u8,
        ref: ?[]const u8,
        detail: ?[]const u8,
    };
    const rows = deps.db.raw(Event, scope, "SELECT replace(e.ts::text, ' ', 'T') AS ts, to_char(e.ts AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS at, e.account_id, " ++
        "a.display_name, e.action, e.ref, e.detail::text AS detail " ++
        "FROM activity_events e LEFT JOIN accounts a ON a.account_id = e.account_id " ++
        "WHERE e.dataset_id = $1::uuid AND ($2::timestamptz IS NULL OR e.ts <= $2::timestamptz) " ++
        "AND ($3::text IS NULL OR e.action = $3) AND ($4::text IS NULL OR e.account_id = $4) " ++
        "ORDER BY e.ts DESC, e.account_id, e.action, coalesce(e.ref, ''), coalesce(e.detail::text, '') " ++
        "OFFSET $5::bigint LIMIT $6::bigint", .{ ds.id, at, what, who, skip, @as(i64, activity_page + 1) }) catch return error.Db;
    const shown = rows[0..@min(rows.len, activity_page)];
    const next: ?[]const u8 = if (rows.len > activity_page) blk: {
        const last = shown[shown.len - 1].ts;
        var same: i64 = 0;
        for (shown) |e| {
            if (eql(e.ts, last)) same += 1;
        }
        // Still at the time the page began: those shown before count too.
        if (at) |t| if (eql(t, last)) {
            same += skip;
        };
        break :blk try std.fmt.allocPrint(arena, "{s}|{d}", .{ last, same });
    } else null;

    const Shown = struct { at: []const u8, account_id: []const u8, display_name: ?[]const u8, action: []const u8, ref: ?[]const u8, detail: ?[]const u8 };
    const events = try arena.alloc(Shown, shown.len);
    for (shown, events) |e, *out| out.* = .{ .at = e.at, .account_id = e.account_id, .display_name = e.display_name, .action = e.action, .ref = e.ref, .detail = e.detail };
    if (at != null) return json(arena, .ok, .{ .events = events, .next = next });

    const Person = struct {
        pub const nilo_table = .projection;
        account_id: []const u8,
        display_name: ?[]const u8,
    };
    const actions = deps.db.raw([]const u8, scope, "SELECT DISTINCT action FROM activity_events WHERE dataset_id = $1::uuid ORDER BY 1", .{ds.id}) catch return error.Db;
    const people = deps.db.raw(Person, scope, "SELECT p.account_id, a.display_name FROM (SELECT DISTINCT account_id FROM activity_events WHERE dataset_id = $1::uuid) p " ++
        "LEFT JOIN accounts a ON a.account_id = p.account_id ORDER BY coalesce(a.display_name, p.account_id) LIMIT 500", .{ds.id}) catch return error.Db;
    return json(arena, .ok, .{ .events = events, .next = next, .actions = actions, .people = people });
}

fn isOwner(deps: *Deps, scope: anytype, caller: Caller, ds: Dataset) HandleError!bool {
    if (tokenOk(deps.token, caller.header)) return true;
    const account = caller.account orelse return false;
    const level = deps.db.rawOne([]const u8, scope, "SELECT level FROM access WHERE dataset_id = $1::uuid AND account_id = $2", .{ ds.id, account }) catch return error.Db;
    return if (level) |l| eql(l, "maintain") else false;
}

/// Who did it, for the record: a dashboard session's account, an
/// SSH-issued token's account, or the server token, which is nobody's.
pub fn actorOf(arena: std.mem.Allocator, deps: *Deps, caller: Caller) HandleError![]const u8 {
    if (caller.account) |account| return account;
    if (deps.token_secret) |secret| if (caller.header) |h| if (std.mem.startsWith(u8, h, "Bearer ")) {
        const now: u64 = @intCast(@max(0, std.Io.Timestamp.now(deps.io, .real).toSeconds()));
        if (token_mod.verify(arena, secret, h["Bearer ".len..], now)) |claims| return claims.account else |_| {}
    };
    return "server-token";
}

const RestrictedRead = struct { action: []const u8, ref: []const u8 };

/// Which reads of a restricted dataset are logged, and as what: opening a
/// browse view or a compare (their first page; scrolling on is the same
/// look), comparing two versions for `cid diff`, and the item list or
/// export a clone, pull or checkout reads.
fn restrictedRead(arena: std.mem.Allocator, route: DatasetRoute) HandleError!?RestrictedRead {
    const first_page = route.queryParam("after") == null;
    if (eql(route.action, "browse") and first_page)
        return .{ .action = "browse", .ref = route.queryParam("commit") orelse "head" };
    if (eql(route.action, "browse/compare") and first_page)
        return .{ .action = "compare", .ref = try std.fmt.allocPrint(arena, "{s}..{s}", .{ route.queryParam("a") orelse "", route.queryParam("b") orelse "" }) };
    if (std.mem.startsWith(u8, route.action, "compare/")) {
        const pair = route.action["compare/".len..];
        const slash = std.mem.indexOfScalar(u8, pair, '/') orelse return null;
        return .{ .action = "compare", .ref = try std.fmt.allocPrint(arena, "{s}..{s}", .{ pair[0..slash], pair[slash + 1 ..] }) };
    }
    if (std.mem.startsWith(u8, route.action, "version/"))
        return .{ .action = "export", .ref = try std.fmt.allocPrint(arena, "{s} {s}", .{ route.action["version/".len..], route.queryParam("kind") orelse "state" }) };
    return null;
}

/// The record of something that already happened (a push, a release):
/// best effort, after the fact. Failing to note a push must not turn a
/// recorded push into a 500 — the client would retry into "someone pushed
/// since you pulled". A reveal is the opposite case; it uses logActivity.
fn noteActivity(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, action: []const u8, ref: ?[]const u8, detail: anytype) void {
    const actor = actorOf(arena, deps, caller) catch "server-token";
    logActivity(arena, deps, scope, ds, actor, action, ref, detail) catch
        std.log.warn("could not note a {s} in the activity log; the {s} itself stands", .{ action, action });
}

/// An audit record, written before the thing it records happens: if it
/// cannot be written, the clear URL is not handed out either.
pub fn logActivity(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, actor: []const u8, action: []const u8, ref: ?[]const u8, detail: anytype) HandleError!void {
    const detail_text: ?[]const u8 = if (@TypeOf(detail) == @TypeOf(null)) null else try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(detail, .{})});
    _ = deps.db.exec(scope, "INSERT INTO activity_events (ts, dataset_id, account_id, action, ref, detail) VALUES (now(), $1::uuid, $2, $3, $4, $5::jsonb)", .{ ds.id, actor, action, ref, detail_text }) catch return error.Db;
}

/// A star is one person's bookmark — their preference, not the dataset's
/// data (invariant 17 is about the latter) — so it needs a person: a
/// dashboard session. The shared server token has no account to star from.
fn star(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, on: bool) HandleError!Response {
    const account = caller.account orelse
        return errorResponse(arena, .unprocessable_entity, "a star belongs to a person, and the server token is not one", try std.fmt.allocPrint(arena, "Use {s} on the dashboard, then star it again.", .{signInWords(deps)}));
    if (on) {
        _ = deps.db.exec(scope, "INSERT INTO stars (account_id, dataset_id) VALUES ($1, $2::uuid) ON CONFLICT DO NOTHING", .{ account, ds.id }) catch return error.Db;
    } else {
        _ = deps.db.exec(scope, "DELETE FROM stars WHERE account_id = $1 AND dataset_id = $2::uuid", .{ account, ds.id }) catch return error.Db;
    }
    return json(arena, .ok, .{ .starred = on });
}

fn splitLines(arena: std.mem.Allocator, text: []const u8) HandleError![]const []const u8 {
    if (text.len == 0) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try out.append(arena, line);
    return out.items;
}

/// Who the dashboard is talking to. A session answers with its account;
/// the shared server token answers as itself, with no account behind it.
fn me(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller) HandleError!Response {
    if (caller.account) |account| {
        const name = deps.db.rawOne([]const u8, scope, "SELECT display_name FROM accounts WHERE account_id = $1", .{account}) catch return error.Db;
        // A person's session: signed in with their host.
        const via: []const u8 = if (host_mod.userId(.github, account) != null) "github" else "gitlab";
        return json(arena, .ok, .{ .via = via, .account = account, .display_name = name orelse account });
    }
    if (tokenOk(deps.token, caller.header))
        return json(arena, .ok, .{ .via = "token", .account = @as(?[]const u8, null), .display_name = "server token" });
    return errorResponse(arena, .unauthorized, "not signed in", "Run the sign-in again from the dashboard.");
}

/// What `resolveCaller` makes of the authorization header.
const Resolved = union(enum) { caller: Caller, refused: Response };

/// Basic credentials (`https://user:token@host/…`, as git sends them)
/// carry their token as the password, so they become a Bearer header; the
/// name is not read. A personal token (`cidp_…`) is looked up by its hash
/// and, if live, becomes its maker's account; any other bearer token
/// (the server's, or one minted over SSH) passes on unchanged.
pub fn resolveCaller(arena: std.mem.Allocator, deps: *Deps, scope: anytype, given: Caller) HandleError!Resolved {
    var caller = given;
    const h = caller.header orelse return .{ .caller = caller };
    if (std.mem.startsWith(u8, h, "Basic ")) {
        const decoder = std.base64.standard.Decoder;
        const raw = std.mem.trim(u8, h["Basic ".len..], " ");
        const plain = try arena.alloc(u8, decoder.calcSizeForSlice(raw) catch return .{ .refused = badCredentials(arena) });
        decoder.decode(plain, raw) catch return .{ .refused = badCredentials(arena) };
        const colon = std.mem.indexOfScalar(u8, plain, ':') orelse return .{ .refused = badCredentials(arena) };
        caller.header = try std.fmt.allocPrint(arena, "Bearer {s}", .{plain[colon + 1 ..]});
    }
    const bearer = caller.header.?;
    if (!std.mem.startsWith(u8, bearer, "Bearer " ++ personal_prefix)) return .{ .caller = caller };
    const hash_hex = content_hash.hex(bearer["Bearer ".len..]);
    const account = deps.db.rawOne([]const u8, scope, "UPDATE personal_tokens SET last_used_at = now() " ++
        "WHERE token_hash = decode($1, 'hex') AND expires_at > now() RETURNING account_id", .{@as([]const u8, &hash_hex)}) catch return error.Db;
    const who = account orelse return .{ .refused = errorResponse(arena, .unauthorized, "that personal token is expired, revoked or unknown", "Make a new one on the dashboard's Tokens page, then run the command again with it.") };
    return .{ .caller = .{ .account = who, .personal = true } };
}

fn badCredentials(arena: std.mem.Allocator) Response {
    return errorResponse(arena, .unauthorized, "the credentials are not 'name:token'", "Put the token in the address as https://you:TOKEN@host/<dataset>, then run the command again.");
}

/// Personal tokens start with this, so a leaked one is easy to recognise
/// and the server knows which lookup it needs.
pub const personal_prefix = "cidp_";
const token_days_default = 90;
const token_days_max = 365;
const tokens_per_account_max = 50;

const NewTokenBody = struct { name: []const u8, days: u32 = token_days_default };

/// A signed-in person's personal tokens, for scripts and CI: each acts as
/// them until it expires or is revoked. Made and revoked from a dashboard
/// session only, never by a token. `GET` lists, `POST {name, days}` makes
/// one (shown this once), `DELETE ?id=` revokes.
fn myTokens(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, method: []const u8, target: []const u8, body: []const u8) HandleError!Response {
    const account = caller.account orelse
        return errorResponse(arena, .unprocessable_entity, "tokens belong to a person, and the server token is not one", try std.fmt.allocPrint(arena, "Use {s} on the dashboard, then open your tokens again.", .{signInWords(deps)}));
    if (caller.personal)
        return errorResponse(arena, .forbidden, "a token cannot manage tokens", try std.fmt.allocPrint(arena, "Open the dashboard's Tokens page, signed in ({s}), to do this.", .{signInWords(deps)}));
    const Row = struct {
        pub const nilo_table = .projection;
        id: []const u8,
        name: []const u8,
        prefix: []const u8,
        created_at: []const u8,
        expires_at: []const u8,
        expired: bool,
        last_used_at: ?[]const u8,
    };
    const iso = "'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"'";
    const list_sql = "SELECT token_id::text AS id, name, prefix, to_char(created_at AT TIME ZONE 'UTC', " ++ iso ++ ") AS created_at, " ++
        "to_char(expires_at AT TIME ZONE 'UTC', " ++ iso ++ ") AS expires_at, expires_at <= now() AS expired, to_char(last_used_at AT TIME ZONE 'UTC', " ++ iso ++ ") AS last_used_at " ++
        "FROM personal_tokens WHERE account_id = $1 ORDER BY created_at DESC";

    if (eql(method, "GET") and eql(target, "/v0/me/tokens")) {
        const rows = deps.db.raw(Row, scope, list_sql, .{account}) catch return error.Db;
        return json(arena, .ok, .{ .tokens = rows });
    }
    if (eql(method, "POST") and eql(target, "/v0/me/tokens")) {
        const req = parseBody(NewTokenBody, arena, body) orelse return error.BadRequest;
        const name = std.mem.trim(u8, req.name, " \t\r\n");
        if (name.len == 0 or name.len > 100 or std.mem.indexOfAny(u8, name, "\r\n\t") != null)
            return errorResponse(arena, .unprocessable_entity, "a token needs a name of up to 100 characters on one line", "Name it after what will use it, such as 'nightly CI', then make it again.");
        if (req.days < 1 or req.days > token_days_max)
            return errorResponse(arena, .unprocessable_entity, "a token lives between 1 and 365 days", "Choose a lifetime in that range, then make it again.");
        const count = (deps.db.rawOne(i64, scope, "SELECT count(*)::bigint FROM personal_tokens WHERE account_id = $1", .{account}) catch return error.Db) orelse 0;
        if (count >= tokens_per_account_max)
            return errorResponse(arena, .unprocessable_entity, "you have 50 tokens already", "Revoke the ones nothing uses any more, then make this one again.");

        var secret: [32]u8 = undefined;
        deps.io.random(&secret);
        const b64 = std.base64.url_safe_no_pad.Encoder;
        const token = try arena.alloc(u8, personal_prefix.len + b64.calcSize(secret.len));
        @memcpy(token[0..personal_prefix.len], personal_prefix);
        _ = b64.encode(token[personal_prefix.len..], &secret);
        const hash_hex = content_hash.hex(token);
        const id = Uuid.now(deps.io).toString();
        _ = deps.db.exec(scope, "INSERT INTO personal_tokens (token_id, account_id, name, token_hash, prefix, expires_at) " ++
            "VALUES ($1::uuid, $2, $3, decode($4, 'hex'), $5, now() + $6::bigint * interval '1 day')", .{
            @as([]const u8, &id), account, name, @as([]const u8, &hash_hex), token[0 .. personal_prefix.len + 6], @as(i64, req.days),
        }) catch return error.Db;
        const rows = deps.db.raw(Row, scope, list_sql, .{account}) catch return error.Db;
        return json(arena, .created, .{ .id = @as([]const u8, &id), .token = token, .tokens = rows });
    }
    if (eql(method, "DELETE") and std.mem.startsWith(u8, target, "/v0/me/tokens?id=")) {
        const id = target["/v0/me/tokens?id=".len..];
        if (Uuid.parse(id) == error.InvalidUuid) return errorResponse(arena, .not_found, "you have no token with that id", "Reload your tokens and try again.");
        const gone = deps.db.exec(scope, "DELETE FROM personal_tokens WHERE token_id = $1::uuid AND account_id = $2", .{ id, account }) catch return error.Db;
        if (gone == 0) return errorResponse(arena, .not_found, "you have no token with that id", "Reload your tokens and try again.");
        const rows = deps.db.raw(Row, scope, list_sql, .{account}) catch return error.Db;
        return json(arena, .ok, .{ .tokens = rows });
    }
    return errorResponse(arena, .not_found, "no such route", "Update cid and try again.");
}

const AddKeyBody = struct { title: []const u8 = "", key: []const u8 };

const AddDeployKeyBody = struct { name: []const u8, key: []const u8, write: bool = false };

/// A dataset's deploy keys (docs/access.md): SSH keys its owners register
/// so a machine reaches it as itself, never as a person. Each key is an
/// account of its own ('deploy:<fingerprint>') with access rows at read or
/// write, source 'deploy', which the GitLab sync leaves alone; one key may
/// serve several datasets, named per dataset. Never maintain: releases,
/// branches and merges stay with people. Owners only (the route needs a
/// maintain token); listed, added and removed here, by `cid deploy-key`.
fn deployKeys(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, method: []const u8, route: DatasetRoute, body: []const u8) HandleError!Response {
    const Row = struct {
        pub const nilo_table = .projection;
        name: []const u8,
        fingerprint: []const u8,
        level: []const u8,
        added_by: []const u8,
        added_at: []const u8,
        last_used_at: ?[]const u8,
    };
    const list_sql = "SELECT k.name, s.fingerprint, a.level, k.added_by, " ++
        "to_char(k.added_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS added_at, " ++
        "to_char(s.last_used_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS last_used_at " ++
        "FROM deploy_keys k JOIN ssh_keys s USING (account_id) JOIN access a ON a.dataset_id = k.dataset_id AND a.account_id = k.account_id " ++
        "WHERE k.dataset_id = $1::uuid ORDER BY k.name";
    if (eql(method, "GET")) {
        const rows = deps.db.raw(Row, scope, list_sql, .{ds.id}) catch return error.Db;
        return json(arena, .ok, .{ .keys = rows });
    }
    const actor = try actorOf(arena, deps, caller);
    if (eql(method, "POST")) {
        const req = parseBody(AddDeployKeyBody, arena, body) orelse return error.BadRequest;
        if (!validDeployKeyName(req.name))
            return errorResponse(arena, .unprocessable_entity, "a deploy key's name is letters, digits, dot, dash and underscore, up to 64", "Name it after what uses it, e.g. cid deploy-key add ci-runner <key>.");
        const key = keys_mod.parse(arena, req.key) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnsupportedType => errorResponse(arena, .unprocessable_entity, "cid does not accept that key type", "Make one with 'ssh-keygen -t ed25519 -f ci_key' and add ci_key.pub."),
            error.WeakKey => errorResponse(arena, .unprocessable_entity, "that RSA key is shorter than 2048 bits", "Make one with 'ssh-keygen -t ed25519 -f ci_key' and add ci_key.pub."),
            error.NotAKey, error.TypeMismatch => errorResponse(arena, .unprocessable_entity, "that is not an OpenSSH public key", "Give the .pub file (or its one line, starting 'ssh-'), e.g. cid deploy-key add ci-runner ci_key.pub."),
        };
        const account = try std.fmt.allocPrint(arena, "deploy:{s}", .{key.fingerprint});
        const level: []const u8 = if (req.write) "write" else "read";
        var tx = deps.db.begin(scope, .{}) catch return error.Db;
        defer tx.deinit();
        // A person's key, here or from GitLab, is that person: a machine
        // needs a key of its own.
        const owner = tx.rawOne([]const u8, scope, "SELECT account_id FROM ssh_keys WHERE fingerprint = $1", .{key.fingerprint}) catch return error.Db;
        if (owner) |o| if (!eql(o, account))
            return errorResponse(arena, .conflict, "that key is already a person's SSH key on this server; a deploy key needs a key of its own", "Make one with 'ssh-keygen -t ed25519 -f ci_key' and add ci_key.pub.");
        _ = tx.exec(scope, "INSERT INTO accounts (account_id, display_name, source) VALUES ($1, $2, 'deploy') ON CONFLICT (account_id) DO NOTHING", .{ account, try std.fmt.allocPrint(arena, "deploy key {s}", .{req.name}) }) catch return error.Db;
        _ = tx.exec(scope, "INSERT INTO ssh_keys (fingerprint, account_id, public_key, title, source) VALUES ($1, $2, $3, $4, 'deploy') ON CONFLICT (fingerprint) DO NOTHING", .{ key.fingerprint, account, key.line, req.name }) catch return error.Db;
        const named = tx.rawOne([]const u8, scope, "SELECT name FROM deploy_keys WHERE dataset_id = $1::uuid AND (name = $2 OR account_id = $3)", .{ ds.id, req.name, account }) catch return error.Db;
        if (named) |n| return if (eql(n, req.name))
            errorResponse(arena, .conflict, try std.fmt.allocPrint(arena, "this dataset already has a deploy key named '{s}'", .{n}), try std.fmt.allocPrint(arena, "Run 'cid deploy-key remove {s}' first, or pick another name.", .{n}))
        else
            errorResponse(arena, .conflict, try std.fmt.allocPrint(arena, "that key is already this dataset's deploy key '{s}'", .{n}), try std.fmt.allocPrint(arena, "Run 'cid deploy-key remove {s}', then add it again to change its name or access.", .{n}));
        _ = tx.exec(scope, "INSERT INTO deploy_keys (dataset_id, name, account_id, added_by) VALUES ($1::uuid, $2, $3, $4)", .{ ds.id, req.name, account, actor }) catch return error.Db;
        _ = tx.exec(scope, "INSERT INTO access (dataset_id, account_id, level, source) VALUES ($1::uuid, $2, $3, 'deploy')", .{ ds.id, account, level }) catch return error.Db;
        tx.commit() catch return error.Db;
        noteActivity(arena, deps, scope, caller, ds, "deploy-key-add", req.name, .{ .level = level, .fingerprint = key.fingerprint });
        const rows = deps.db.raw(Row, scope, list_sql, .{ds.id}) catch return error.Db;
        return json(arena, .created, .{ .fingerprint = key.fingerprint, .level = level, .keys = rows });
    }
    if (eql(method, "DELETE")) {
        const name = (try param(arena, route, "name")) orelse return error.BadRequest;
        var tx = deps.db.begin(scope, .{}) catch return error.Db;
        defer tx.deinit();
        const account = (tx.rawOne([]const u8, scope, "DELETE FROM deploy_keys WHERE dataset_id = $1::uuid AND name = $2 RETURNING account_id", .{ ds.id, name }) catch return error.Db) orelse
            return errorResponse(arena, .not_found, try std.fmt.allocPrint(arena, "this dataset has no deploy key named '{s}'", .{name}), "Run 'cid deploy-key list' to see its keys.");
        _ = tx.exec(scope, "DELETE FROM access WHERE dataset_id = $1::uuid AND account_id = $2 AND source = 'deploy'", .{ ds.id, account }) catch return error.Db;
        // A key no dataset uses any more no longer authenticates at all.
        _ = tx.exec(scope, "DELETE FROM ssh_keys WHERE account_id = $1 AND source = 'deploy' AND NOT EXISTS (SELECT 1 FROM deploy_keys WHERE account_id = $1)", .{account}) catch return error.Db;
        tx.commit() catch return error.Db;
        noteActivity(arena, deps, scope, caller, ds, "deploy-key-remove", name, null);
        const rows = deps.db.raw(Row, scope, list_sql, .{ds.id}) catch return error.Db;
        return json(arena, .ok, .{ .keys = rows });
    }
    return errorResponse(arena, .not_found, "no such route", "Update cid and try again.");
}

fn validDeployKeyName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_')) return false;
    return true;
}

/// A signed-in person's own SSH keys, the identity `cid clone` and the rest
/// use (invariant 17 allows the dashboard to change these). Listed with
/// where each came from; a key added here is removed here, a GitLab key in
/// GitLab. `GET` lists, `POST {title, key}` adds, `DELETE ?fingerprint=`
/// removes.
fn myKeys(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, method: []const u8, target: []const u8, body: []const u8) HandleError!Response {
    const account = caller.account orelse
        return errorResponse(arena, .unprocessable_entity, "SSH keys belong to a person, and the server token is not one", try std.fmt.allocPrint(arena, "Use {s} on the dashboard, then open your keys again.", .{signInWords(deps)}));
    // A key outlives any token, so a token, which can leak, may not add one.
    if (caller.personal)
        return errorResponse(arena, .forbidden, "a token cannot manage SSH keys", try std.fmt.allocPrint(arena, "Open the dashboard's SSH keys page, signed in ({s}), to do this.", .{signInWords(deps)}));
    const Row = struct {
        pub const nilo_table = .projection;
        fingerprint: []const u8,
        title: []const u8,
        key_type: []const u8,
        source: []const u8,
        added_at: []const u8,
    };
    const list_sql = "SELECT fingerprint, title, split_part(public_key, ' ', 1) AS key_type, source, " ++
        "to_char(added_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS added_at " ++
        "FROM ssh_keys WHERE account_id = $1 ORDER BY added_at, fingerprint";

    if (eql(method, "GET") and eql(target, "/v0/me/keys")) {
        const rows = deps.db.raw(Row, scope, list_sql, .{account}) catch return error.Db;
        return json(arena, .ok, .{ .keys = rows });
    }
    if (eql(method, "POST") and eql(target, "/v0/me/keys")) {
        const req = parseBody(AddKeyBody, arena, body) orelse return error.BadRequest;
        const key = keys_mod.parse(arena, req.key) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnsupportedType => errorResponse(arena, .unprocessable_entity, "cid does not accept that key type", "Paste an ed25519 key (make one with 'ssh-keygen -t ed25519'), or ECDSA, or RSA of 2048 bits or more."),
            error.WeakKey => errorResponse(arena, .unprocessable_entity, "that RSA key is shorter than 2048 bits", "Make a new key with 'ssh-keygen -t ed25519' and paste its .pub file."),
            error.NotAKey, error.TypeMismatch => errorResponse(arena, .unprocessable_entity, "that is not an OpenSSH public key", "Paste the one line of your .pub file (for example ~/.ssh/id_ed25519.pub), which starts with 'ssh-'."),
        };
        const title = std.mem.trim(u8, req.title, " \t\r\n");
        if (title.len > 100 or std.mem.indexOfAny(u8, title, "\r\n\t") != null)
            return errorResponse(arena, .unprocessable_entity, "the title is longer than 100 characters or has line breaks", "Use a short name, such as the machine the key is on, then add it again.");
        // One key, one account: a key someone already registered (here,
        // in GitLab, or by an administrator) is refused, so nobody can
        // claim another person's public key.
        const added = deps.db.rawOne([]const u8, scope, "INSERT INTO ssh_keys (fingerprint, account_id, public_key, title, source) " ++
            "VALUES ($1, $2, $3, $4, 'dashboard') ON CONFLICT (fingerprint) DO NOTHING RETURNING fingerprint", .{ key.fingerprint, account, key.line, if (title.len > 0) title else key.comment }) catch return error.Db;
        if (added == null) {
            const mine = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM ssh_keys WHERE fingerprint = $1 AND account_id = $2", .{ key.fingerprint, account }) catch return error.Db;
            return if (mine != null)
                errorResponse(arena, .conflict, "that key is already one of yours", "Use it as it is: run 'cid clone' with it.")
            else
                errorResponse(arena, .conflict, "that key is already registered to another account", "Make a new key with 'ssh-keygen -t ed25519' and add its .pub file.");
        }
        const rows = deps.db.raw(Row, scope, list_sql, .{account}) catch return error.Db;
        return json(arena, .created, .{ .fingerprint = key.fingerprint, .keys = rows });
    }
    if (eql(method, "DELETE") and std.mem.startsWith(u8, target, "/v0/me/keys?fingerprint=")) {
        const fp = std.Uri.percentDecodeInPlace(try arena.dupe(u8, target["/v0/me/keys?fingerprint=".len..]));
        const source = deps.db.rawOne([]const u8, scope, "SELECT source FROM ssh_keys WHERE fingerprint = $1 AND account_id = $2", .{ fp, account }) catch return error.Db;
        const from = source orelse return errorResponse(arena, .not_found, "you have no key with that fingerprint", "Reload your keys and try again.");
        if (!eql(from, "dashboard"))
            return if (eql(from, "gitlab"))
                errorResponse(arena, .conflict, "that key comes from your GitLab account", "Remove it in GitLab (Preferences > SSH Keys); cid drops it at the next sync.")
            else if (eql(from, "github"))
                errorResponse(arena, .conflict, "that key comes from your GitHub account", "Remove it in GitHub (Settings > SSH and GPG keys); cid drops it at the next sync.")
            else
                errorResponse(arena, .conflict, "an administrator registered that key", "Ask the administrator to remove it.");
        _ = deps.db.exec(scope, "DELETE FROM ssh_keys WHERE fingerprint = $1 AND account_id = $2 AND source = 'dashboard'", .{ fp, account }) catch return error.Db;
        const rows = deps.db.raw(Row, scope, list_sql, .{account}) catch return error.Db;
        return json(arena, .ok, .{ .keys = rows });
    }
    return errorResponse(arena, .not_found, "no such route", "Update cid and try again.");
}

/// What a dataset card needs about a commit, cached in `commits.stats`.
/// A commit never changes, so this is computed once — the first time a
/// page needs it — and stored with `WHERE stats IS NULL`: the work scales
/// with commits, never with visitors, the rule the preview queue follows.
/// It is a derived cache of an immutable row, not history; a version it
/// cannot read is recomputed and simply not stored.
/// A dataset path as GitLab spells project paths: `/`-joined segments of
/// letters, digits, `.`, `_` and `-`, none empty, none `-` alone (the
/// API's `/-/` separator), none ending in `.git` or `.cid`. And no `__`
/// inside a segment: the Hugging Face door writes a path's inner slashes
/// as `__` (`org/datasets__x`), so a segment holding one would read back
/// as two (docs/roadmap.md, decision 9).
pub fn validDatasetPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 255) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or eql(seg, "-") or eql(seg, ".") or eql(seg, "..")) return false;
        if (std.mem.indexOf(u8, seg, "__") != null) return false;
        for (seg) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    }
    return !std.mem.endsWith(u8, path, ".git") and !std.mem.endsWith(u8, path, ".cid");
}

test "a dataset path is checked the way GitLab spells project paths, without __" {
    try std.testing.expect(validDatasetPath("org/datasets/speech-id"));
    try std.testing.expect(validDatasetPath("org/v1.2_data"));
    try std.testing.expect(validDatasetPath("org/a-b-c"));
    try std.testing.expect(validDatasetPath("org/a--b_c"));
    for ([_][]const u8{ "", "/org/x", "org/x/", "org//x", "org/-/x", "org/x y", "org/x.git", "org/x.cid", "org/../x", "org/speech__id", "org__x/y" }) |bad|
        try std.testing.expect(!validDatasetPath(bad));
}

const CreateDatasetBody = struct {
    name: []const u8,
    kind: []const u8 = "files",
    git_url: []const u8,
};

fn createDataset(arena: std.mem.Allocator, deps: *Deps, scope: anytype, auth_header: ?[]const u8, body: []const u8) HandleError!Response {
    const req = parseBody(CreateDatasetBody, arena, body) orelse return error.BadRequest;
    if (req.name.len == 0 or req.git_url.len == 0) return error.BadRequest;
    if (!validDatasetPath(req.name))
        return errorResponse(arena, .unprocessable_entity, "that is not a dataset path: segments of letters, digits, '.', '_' and '-' (never '__'), joined by '/'", "Pick another path for the dataset, then run 'cid init' again.");
    if (!authorized(arena, deps, scope, .{ .header = auth_header }, req.name, .write))
        return errorResponse(arena, .unauthorized, "missing, wrong or expired token for this dataset", "Run the command again; cid fetches a fresh token over SSH. CI: check CID_TOKEN.");
    // A model is a file dataset by another name: only its label differs.
    if (!eql(req.kind, "files") and !eql(req.kind, "annotated") and !eql(req.kind, "model")) return error.BadRequest;

    if (lookupDataset(arena, deps, scope, req.name) != null)
        return errorResponse(arena, .conflict, "the dataset already exists", "Run 'cid clone' to work with it.");

    // A server that takes access from a host takes it from the repository
    // the git URL names: that repository must be there, and a person
    // creating the dataset must own it (docs/access.md).
    if (deps.host) |cfg| {
        if (try offload(deps, auth.checkCreate, .{ arena, deps.io, cfg, req.name, req.git_url, tokenAccount(arena, deps, auth_header) })) |refused| {
            const status: std.http.Status = switch (refused.why) {
                .other_host => .unprocessable_entity,
                .not_an_account, .not_maintainer => .forbidden,
                .no_answer => .service_unavailable,
            };
            return errorResponse(arena, status, refused.what, refused.next);
        }
    }

    // Every dataset has a git repository cid writes (invariant 21): with the
    // writer configured, find out now, not at the first release, whether
    // it can. A server without one queues the writes for --resync instead.
    if (deps.git) |git_config| {
        const checked = offload(deps, git_writer.probe, .{ arena, deps.io, git_config, req.git_url }) catch return error.Storage;
        switch (checked) {
            .ok => {},
            .unreachable_repo => |why| return errorResponse(arena, .unprocessable_entity, try std.fmt.allocPrint(arena, "the git repository {s} cannot be reached ({s})", .{ req.git_url, why }), "Check the URL (create the repository first if it does not exist), then run 'cid init' again."),
            .not_writable => |why| return errorResponse(arena, .unprocessable_entity, try std.fmt.allocPrint(arena, "the cid server cannot push to {s} ({s})", .{ req.git_url, why }), "Give the cid server's key write access to that repository (a deploy key with write access), then run 'cid init' again."),
        }
    }

    const id = Uuid.now(deps.io).toString();
    _ = deps.db.exec(
        scope,
        "INSERT INTO datasets (dataset_id, name, kind, git_url) VALUES ($1::uuid, $2, $3, $4)",
        .{ @as([]const u8, &id), req.name, req.kind, req.git_url },
    ) catch return error.Db;
    // Made with a token the SSH front door minted for an owner of the
    // repository (cid-auth <dataset> create): its creator owns it from now,
    // not from the next sync, which will find the same role and keeps the
    // row as its own (source: the account's host).
    if (tokenAccount(arena, deps, auth_header)) |account| {
        const source: []const u8 = if (host_mod.userId(.gitlab, account) != null) "gitlab" else if (host_mod.userId(.github, account) != null) "github" else "dashboard";
        _ = deps.db.exec(scope, "INSERT INTO access (dataset_id, account_id, level, source) " ++
            "SELECT $1::uuid, $2, 'maintain', $3 WHERE EXISTS (SELECT 1 FROM accounts WHERE account_id = $2) " ++
            "ON CONFLICT (dataset_id, account_id) DO UPDATE SET level = 'maintain'", .{ @as([]const u8, &id), account, source }) catch return error.Db;
    }
    return json(arena, .created, .{ .name = req.name, .dataset_id = &id, .git_checked = deps.git != null });
}

const InfoRow = struct {
    pub const nilo_table = .projection;
    kind: []const u8,
    git_url: []const u8,
    default_format: []const u8,
};

fn datasetInfo(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset) HandleError!Response {
    const info = (deps.db.rawOne(InfoRow, scope, "SELECT kind, git_url, default_format FROM datasets WHERE dataset_id = $1::uuid", .{ds.id}) catch return error.Db) orelse return error.Db;
    return json(arena, .ok, .{
        .name = ds.name,
        .kind = info.kind,
        .git_url = info.git_url,
        .default_format = info.default_format,
    });
}

/// Everything the dashboard's Overview needs in one call: identity, the
/// commit tape (newest first, releases attached), and the counts of the
/// version the page is pinned to: the release asked for, else the newest
/// release on the tape, else main's head (also when no release has the
/// name asked for). The tape is main's; branch views arrive later.
fn overview(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, release: ?[]const u8, asked_commit: ?[]const u8, branch: []const u8) HandleError!Response {
    // The branches, main first: the tape shows one of them (`?branch=`).
    const branch_names = deps.db.raw([]const u8, scope, "SELECT name FROM refs WHERE dataset_id = $1::uuid AND kind = 'branch' " ++
        "ORDER BY name <> 'main', name", .{ds.id}) catch return error.Db;
    if (!eql(branch, "main")) {
        for (branch_names) |b| {
            if (eql(b, branch)) break;
        } else return errorResponse(arena, .not_found, "no such branch in this dataset", "Pick a branch from the branch picker.");
    }
    const info = (deps.db.rawOne(InfoRow, scope, "SELECT kind, git_url, default_format FROM datasets WHERE dataset_id = $1::uuid", .{ds.id}) catch return error.Db) orelse return error.Db;

    const TapeEntry = struct {
        pub const nilo_table = .projection;
        id: []const u8,
        message: []const u8,
        author: []const u8,
        at_ms: i64,
        release: ?[]const u8,
        /// The release is not in the dataset repository yet.
        git_pending: bool,
        /// A release's item count, from the statistics kept on its commit.
        items: ?i64,
        /// What a release changed since the one before it (`refs.changes`,
        /// counted when it was made); all null for a first release.
        changes_from: ?[]const u8,
        added: ?i64,
        modified: ?i64,
        deleted: ?i64,
        ann_added: ?i64,
        ann_changed: ?i64,
        ann_removed: ?i64,
        /// Absent from releases made before it was counted.
        split: ?i64,
        /// The release's own words (`cid tag -m`), when it has any.
        notes: ?[]const u8,
    };
    const tape = deps.db.raw(TapeEntry, scope, "SELECT c.commit_id::text AS id, c.message, c.author, " ++
        "(extract(epoch from c.recorded_at) * 1000)::bigint AS at_ms, rel.name AS release, coalesce(rel.pending, false) AS git_pending, " ++
        "CASE WHEN rel.name IS NOT NULL THEN (c.stats->>'items')::bigint END AS items, rel.changes_from, " ++
        "(rel.changes->>'added')::bigint AS added, (rel.changes->>'modified')::bigint AS modified, " ++
        "(rel.changes->>'deleted')::bigint AS deleted, (rel.changes->>'ann_added')::bigint AS ann_added, " ++
        "(rel.changes->>'ann_changed')::bigint AS ann_changed, (rel.changes->>'ann_removed')::bigint AS ann_removed, " ++
        "(rel.changes->>'split')::bigint AS split, rel.notes " ++
        "FROM commits c LEFT JOIN LATERAL (" ++
        "  SELECT name, changes_from, changes, notes, " ++ git_pending_sql ++ " AS pending FROM refs r WHERE r.dataset_id = c.dataset_id " ++
        "  AND r.commit_id = c.commit_id AND r.kind = 'release' ORDER BY name LIMIT 1) rel ON true " ++
        "WHERE c.dataset_id = $1::uuid AND c.branch = $2 " ++
        "ORDER BY c.commit_id DESC LIMIT 100", .{ ds.id, branch }) catch return error.Db;

    // A release is found by name, not on the tape: the tape is the newest
    // 100 commits, and a release older than that still pins.
    var pinned: ?[]const u8 = null;
    var pinned_release: ?[]const u8 = null;
    if (asked_commit) |id| {
        // A commit pins the page too (principle 3: a release or a commit),
        // with the release made at it, if any, named.
        if (Uuid.parse(id) == error.InvalidUuid) return errorResponse(arena, .bad_request, "that is not a commit id", "Pick a version from the tape or the history.");
        const Row = struct {
            pub const nilo_table = .projection;
            id: []const u8,
            release: ?[]const u8,
        };
        const row = (deps.db.rawOne(Row, scope, "SELECT c.commit_id::text AS id, (SELECT min(r.name) FROM refs r WHERE r.commit_id = c.commit_id AND r.kind = 'release') AS release " ++
            "FROM commits c WHERE c.commit_id = $1::uuid AND c.dataset_id = $2::uuid", .{ id, ds.id }) catch return error.Db) orelse
            return errorResponse(arena, .not_found, "no such commit in this dataset", "Pick a version from the tape or the history.");
        pinned = row.id;
        pinned_release = row.release;
    } else if (release) |name| {
        pinned = deps.db.rawOne([]const u8, scope, "SELECT commit_id::text FROM refs " ++
            "WHERE dataset_id = $1::uuid AND name = $2 AND kind = 'release'", .{ ds.id, name }) catch return error.Db;
        if (pinned != null) pinned_release = name;
    } else if (eql(branch, "main")) for (tape) |entry| if (entry.release) |name| {
        pinned = entry.id;
        pinned_release = name;
        break;
    };
    // Another branch is a draft: its head, unless a version was asked for.
    if (pinned == null and tape.len > 0) pinned = tape[0].id;

    // Counts at the pinned version, kept on the commit (versions.stats).
    const pinned_stats: versions.Stats = if (pinned) |commit|
        versions.stats(arena, deps.db, scope, ds.id, commit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Db,
        }
    else
        .{};

    // Releases on the tape that hold purged content say so, as a count
    // (invariant 19); only a dataset holding some pays for the counting.
    const PurgedRelease = struct { release: []const u8, items: u64 };
    var purged: std.ArrayList(PurgedRelease) = .empty;
    if (versions.holdsPurged(deps.db, scope, ds.id) catch return error.Db) {
        for (tape) |entry| if (entry.release) |name| {
            const n = versions.purgedItems(deps.db, scope, ds.id, entry.id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Db,
            };
            if (n > 0) try purged.append(arena, .{ .release = name, .items = n });
        };
    }

    // Lineage at the pinned release (docs/roadmap.md, C3): what a model
    // release was trained on, or which models a dataset release fed. Only
    // what the viewer can read is named; the rest is a count, so a name is
    // never learnt this way.
    const Linked = struct { dataset: []const u8, release: []const u8 };
    var trained_on: std.ArrayList(Linked) = .empty;
    var trained_models: std.ArrayList(Linked) = .empty;
    var unseen: u64 = 0;
    if (pinned_release) |rel| {
        const Row = struct {
            pub const nilo_table = .projection;
            name: []const u8,
            release: []const u8,
        };
        const rows = if (eql(ds.kind, "model"))
            deps.db.raw(Row, scope, "SELECT d.name, s.source_release AS release FROM release_sources s JOIN datasets d ON d.dataset_id = s.source_dataset_id " ++
                "WHERE s.dataset_id = $1::uuid AND s.release = $2 ORDER BY d.name, s.source_release", .{ ds.id, rel }) catch return error.Db
        else
            deps.db.raw(Row, scope, "SELECT d.name, s.release FROM release_sources s JOIN datasets d ON d.dataset_id = s.dataset_id " ++
                "WHERE s.source_dataset_id = $1::uuid AND s.source_release = $2 ORDER BY d.name, s.release", .{ ds.id, rel }) catch return error.Db;
        for (rows) |r| {
            if (!canRead(arena, deps, scope, caller, r.name)) {
                unseen += 1;
                continue;
            }
            try (if (eql(ds.kind, "model")) &trained_on else &trained_models).append(arena, .{ .dataset = r.name, .release = r.release });
        }
    }

    // Owners are Maintainers (CLAUDE.md, words), by display name, as the
    // listing names them.
    const owners = (deps.db.rawOne([]const u8, scope, "SELECT coalesce(string_agg(ac.display_name, '\n' ORDER BY ac.display_name), '') " ++
        "FROM access o JOIN accounts ac ON ac.account_id = o.account_id " ++
        "WHERE o.dataset_id = $1::uuid AND o.level = 'maintain'", .{ds.id}) catch return error.Db) orelse "";

    return json(arena, .ok, .{
        .name = ds.name,
        .kind = ds.kind,
        .restricted = ds.restricted,
        .owners = try splitLines(arena, owners),
        .git_url = info.git_url,
        .default_format = info.default_format,
        .commits = tape,
        .purged = purged.items,
        .pinned_commit = pinned,
        .pinned_release = pinned_release,
        .branch = branch,
        .branches = branch_names,
        .trained_on = trained_on.items,
        .trained_models = trained_models.items,
        .lineage_unseen = unseen,
        .items = pinned_stats.items,
        .bytes = pinned_stats.bytes,
        .types = pinned_stats.types,
        // The labelling policy the pinned version's annotations were made
        // under, newest first. A restricted dataset's policy is its
        // content, as in git (invariant 21): never shown.
        .policy = if (eql(ds.kind, "annotated") and !ds.restricted) pinned_stats.policy else null,
        .classes = pinned_stats.classes,
        .splits = pinned_stats.splits,
        // How many people or things the annotations name: whether Browse
        // offers the identity filter. A count, never the names.
        .identities = pinned_stats.identities,
    });
}

fn head(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, branch: []const u8) HandleError!Response {
    const commit = deps.db.rawOne([]const u8, scope, "SELECT commit_id::text FROM refs WHERE dataset_id = $1::uuid AND name = $2 AND kind = 'branch'", .{ ds.id, branch }) catch return error.Db;
    return json(arena, .ok, .{ .commit = commit });
}

/// A release `r` whose git copy is not in the dataset repository yet:
/// queued, failing and retried, or waiting for `cid admin git --resync`
/// (docs/git-repository.md). A git delay never holds a release back, so
/// readers are told rather than left looking at an older one in git.
const git_pending_sql = "NOT EXISTS (SELECT 1 FROM git_writes g WHERE g.dataset_id = r.dataset_id AND g.release = r.name AND g.status = 'done')";

fn log(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, branch: []const u8) HandleError!Response {
    const Entry = struct {
        pub const nilo_table = .projection;
        id: []const u8,
        parent: ?[]const u8,
        message: []const u8,
        author: []const u8,
        authored_at_ms: i64,
        /// The releases made at this commit, comma-separated (most have none).
        releases: ?[]const u8,
        /// Those of them not yet written to the dataset repository.
        git_pending: ?[]const u8,
    };
    const list = deps.db.raw(Entry, scope, "SELECT c.commit_id::text AS id, c.parent_id::text AS parent, c.message, c.author, " ++
        "(extract(epoch from c.authored_at) * 1000)::bigint AS authored_at_ms, " ++
        "(SELECT string_agg(r.name, ', ' ORDER BY r.name) FROM refs r WHERE r.dataset_id = c.dataset_id AND r.commit_id = c.commit_id AND r.kind = 'release') AS releases, " ++
        "(SELECT string_agg(r.name, ', ' ORDER BY r.name) FROM refs r WHERE r.dataset_id = c.dataset_id AND r.commit_id = c.commit_id AND r.kind = 'release' " ++
        "  AND " ++ git_pending_sql ++ ") AS git_pending " ++
        "FROM commits c WHERE c.dataset_id = $1::uuid AND c.branch = $2 " ++
        "ORDER BY c.commit_id DESC LIMIT 200", .{ ds.id, branch }) catch return error.Db;
    return json(arena, .ok, .{ .commits = list });
}

/// `sizes`, when sent, runs alongside `hashes`: a file larger than a piece
/// is asked for in pieces.
const HashesBody = struct { hashes: []const []const u8, sizes: []const u64 = &.{} };

/// Which of these hashes must be uploaded, with presigned PUT URLs for them
/// (into this dataset's staging area). Only bytes this dataset already
/// holds count as present (invariant 12: a hash learned elsewhere opens
/// nothing).
fn checkHashes(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(HashesBody, arena, body) orelse return error.BadRequest;
    if (req.hashes.len > 1000) return error.BadRequest;

    if (req.sizes.len != 0 and req.sizes.len != req.hashes.len) return error.BadRequest;
    const Piece = struct { n: u32, url: []const u8 };
    const Upload = struct {
        hash: []const u8,
        /// The whole file, one PUT…
        url: ?[]const u8 = null,
        /// …or the pieces still missing, each `part_size` bytes (the last
        /// one shorter), numbered from 1.
        part_size: ?u64 = null,
        parts: ?[]const Piece = null,
    };
    var missing: std.ArrayList(Upload) = .empty;
    for (req.hashes, 0..) |hash, i| {
        if (!validHashHex(hash)) return error.BadRequest;
        if (try isPurged(deps.db, scope, hash))
            return errorResponse(arena, .unprocessable_entity, "that content was purged and cannot come back", "Remove or replace the file, then run 'cid push' again.");
        if (try heldHere(arena, deps, scope, ds, hash)) {
            // Told "the server has it": cleanup must not take it now.
            _ = deps.db.exec(scope, "UPDATE items SET touched_at = now() WHERE item_hash = decode($1, 'hex')", .{hash}) catch return error.Db;
            continue;
        }
        // Uploads land in this dataset's staging area, never on the
        // stored key: the server verifies them when they are recorded. One
        // already staged (a push that stopped before recording) is not
        // asked for again.
        const staged = try stagedKey(arena, ds.id, hash);
        if ((deps.s3.headObject(scope, staged) catch return error.Storage) != null) continue;
        const size = if (req.sizes.len > 0) req.sizes[i] else 0;
        if (size <= deps.piece_bytes) {
            const url = deps.s3.presignPut(scope, staged, presign_secs) catch return error.Storage;
            try missing.append(arena, .{ .hash = hash, .url = url });
            continue;
        }
        // In pieces: those already staged (an earlier push that stopped)
        // are not asked for again.
        const count: u32 = @intCast((size + deps.piece_bytes - 1) / deps.piece_bytes);
        const have = try stagedPieces(arena, deps, scope, ds.id, hash, count);
        var pieces: std.ArrayList(Piece) = .empty;
        for (have, 1..) |there, n| {
            if (there) continue;
            const url = deps.s3.presignPut(scope, try pieceKey(arena, ds.id, hash, @intCast(n)), presign_secs) catch return error.Storage;
            try pieces.append(arena, .{ .n = @intCast(n), .url = url });
        }
        if (pieces.items.len == 0) continue;
        try missing.append(arena, .{ .hash = hash, .part_size = deps.piece_bytes, .parts = pieces.items });
    }
    return json(arena, .ok, .{ .missing = missing.items });
}

const PushChange = struct {
    op: []const u8, // "add" | "delete"
    path: []const u8,
    hash: []const u8 = "",
    size: u64 = 0,
};
const PushCommit = struct {
    id: []const u8,
    parent: ?[]const u8 = null,
    message: []const u8,
    author: []const u8,
    authored_at_ms: u64,
    changes: []const PushChange,
};
const PushBody = struct {
    branch: []const u8 = "main",
    commits: []const PushCommit,
};

/// All-or-nothing (invariant 7 of the push rules): verify every file first,
/// then record revisions, commits and the branch head in one transaction,
/// under the per-(dataset, branch) advisory lock (invariant 3).
fn push(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(PushBody, arena, body) orelse return error.BadRequest;
    if (req.commits.len == 0) return error.BadRequest;

    // 1. Every new file is admitted: held here already, or uploaded and
    // its bytes hashed by the server now (invariant 2); once per content.
    const started = std.Io.Timestamp.now(deps.io, .awake);
    var admitted: std.StringArrayHashMapUnmanaged(?u64) = .empty;
    for (req.commits) |commit| {
        for (commit.changes) |ch| {
            if (eql(ch.op, "add")) {
                if (!validHashHex(ch.hash)) return error.BadRequest;
                const slot = try admitted.getOrPut(arena, ch.hash);
                if (!slot.found_existing) slot.value_ptr.* = ch.size;
            } else if (!eql(ch.op, "delete")) return error.BadRequest;
        }
    }
    // Several at once, each with a scope of its own (the request's arena
    // is one fiber's): a push of 100k small files spent most of its time
    // here, one storage round trip after another. Anything that did not
    // come out admitted is asked again below, in order, so the answer is
    // the same as one at a time.
    const outcomes = try arena.alloc(?PushCheck, admitted.count());
    @memset(outcomes, null);
    // Fibers of the server's own loop when serving (its S3 and database
    // clients run on them); the given Io in tests, where no loop runs.
    const fan_io = if (deps.offload) nilo.io() else deps.io;
    // What the database knows of each content (purged? this dataset's
    // already?) is asked for all of them at once: asked per file, it was
    // two round trips of the seven a new file cost.
    const known = try knownContents(arena, deps, scope, ds, admitted.keys());
    parallel.each(fan_io, admitted.count(), &AdmitJob{ .deps = deps, .ds = ds, .hashes = admitted.keys(), .sizes = admitted.values(), .known = known, .outcomes = outcomes });
    for (admitted.keys(), admitted.values(), outcomes) |hash, size, done| {
        const outcome = if (done) |o| o else if (try isPurged(deps.db, scope, hash)) PushCheck.purged else switch (try admit(arena, deps, scope, ds, hash, size)) {
            .admitted => PushCheck.admitted,
            .missing => PushCheck.missing,
            .mismatch => PushCheck.mismatch,
        };
        switch (outcome) {
            .admitted => {},
            .purged => return errorResponse(arena, .unprocessable_entity, "that content was purged and cannot come back", "Remove or replace the file, then run 'cid push' again."),
            .missing => return errorResponse(arena, .unprocessable_entity, "a file is missing from storage", "Run 'cid push' again; it re-uploads what is missing."),
            .mismatch => return errorResponse(arena, .unprocessable_entity, "an uploaded file does not match its hash", "Run 'cid push' again; it re-uploads it. If it persists, check the file is not changing while you push."),
        }
    }

    const admitted_at = std.Io.Timestamp.now(deps.io, .awake);

    var tx = deps.db.begin(scope, .{}) catch return error.Db;
    defer tx.deinit(); // rolls back unless committed

    // 2. The commit lock: writers shared, commits exclusive (docs/data-model.md).
    _ = tx.exec(
        scope,
        "SELECT pg_advisory_xact_lock(hashtextextended($1 || '/' || $2, 0))",
        .{ ds.id, req.branch },
    ) catch return error.Db;

    // 3. Forward-only: the first commit's parent must be the branch head.
    const server_head = tx.rawOne([]const u8, scope, "SELECT commit_id::text FROM refs WHERE dataset_id = $1::uuid AND name = $2 AND kind = 'branch'", .{ ds.id, req.branch }) catch return error.Db;
    const claimed_parent = req.commits[0].parent;
    const matches = (server_head == null and claimed_parent == null) or
        (server_head != null and claimed_parent != null and eql(server_head.?, claimed_parent.?));
    if (!matches) {
        return errorResponse(arena, .conflict, "someone pushed since you pulled", "Run 'cid pull', then 'cid push' again.");
    }

    // 4. Record: items, revisions, commits; branch head last. Revision ids
    // come from the database clock, each strictly above the one before and
    // above the current head's cutoff (invariant 3).
    if (try sealBroken(arena, &tx, scope, ds, server_head)) |res| return res;
    var rev_floor: ?[]const u8 = null;
    if (server_head) |h| {
        rev_floor = tx.rawOne([]const u8, scope, "SELECT cutoff_rev::text FROM commits WHERE commit_id = $1::uuid", .{h}) catch return error.Db;
    }

    // Every content once, then every path.
    const size_texts = try arena.alloc([]const u8, admitted.count());
    for (admitted.values(), size_texts) |size, *text| text.* = try std.fmt.allocPrint(arena, "{d}", .{size orelse 0});
    try landContents(&tx, scope, ds, admitted.keys(), size_texts);

    var last_commit_id: []const u8 = undefined;
    for (req.commits) |commit| {
        if (Uuid.parse(commit.id) == error.InvalidUuid) return error.BadRequest;
        if (commit.changes.len == 0) return error.BadRequest;
        const last_rev = try recordChanges(arena, &tx, scope, deps.io, ds, req.branch, rev_floor, commit.changes, commit.author);
        rev_floor = last_rev;

        _ = tx.exec(
            scope,
            "INSERT INTO commits (commit_id, dataset_id, branch, parent_id, cutoff_rev, message, author, authored_at) " ++
                "VALUES ($1::uuid, $2::uuid, $3, $4::uuid, $5::uuid, $6, $7, to_timestamp($8::bigint / 1000.0))",
            .{
                commit.id,
                ds.id,
                req.branch,
                commit.parent,
                last_rev,
                commit.message,
                commit.author,
                @as(i64, @intCast(commit.authored_at_ms)),
            },
        ) catch return error.Db;
        last_commit_id = commit.id;
    }

    _ = tx.exec(
        scope,
        "INSERT INTO refs (dataset_id, name, kind, commit_id) VALUES ($1::uuid, $2, 'branch', $3::uuid) " ++
            "ON CONFLICT (dataset_id, name) DO UPDATE SET commit_id = excluded.commit_id",
        .{ ds.id, req.branch, last_commit_id },
    ) catch return error.Db;
    tx.commit() catch return error.Db;
    const recorded_at = std.Io.Timestamp.now(deps.io, .awake);
    std.log.scoped(.push).info("{d} files admitted in {d} ms, recorded in {d} ms", .{
        admitted.count(),
        @divTrunc(started.durationTo(admitted_at).nanoseconds, std.time.ns_per_ms),
        @divTrunc(admitted_at.durationTo(recorded_at).nanoseconds, std.time.ns_per_ms),
    });

    queueVersion(deps, scope, ds, last_commit_id);
    noteActivity(arena, deps, scope, caller, ds, "push", last_commit_id, .{ .branch = req.branch, .commits = req.commits.len });
    if (eql(req.branch, "main")) card_file: {
        for (req.commits) |commit| for (commit.changes) |ch| if (eql(ch.path, card_mod.path)) {
            cardFromFile(arena, deps, scope, caller, ds, req.commits[req.commits.len - 1].author);
            break :card_file;
        };
    }
    return json(arena, .ok, .{ .head = last_commit_id, .commits_recorded = req.commits.len });
}

/// How long a provisional state file (some item still waiting for its
/// media metadata) is handed out before it is written again.
const state_provisional_secs = 10 * 60;

/// A version as the CLI downloads it: a gzip file of JSON lines in
/// storage, written by one streamed pass (core/version.zig) and handed
/// out as a presigned URL with its hash, which the client checks as it
/// reads (invariant 14). Written once per version and kept; a version
/// whose media metadata is still arriving gets a provisional file,
/// written again after a while, so dimensions are never frozen blank.
/// The server's memory stays one batch deep at any size.
fn versionFile(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, commit_id: []const u8, route: DatasetRoute) HandleError!Response {
    if (Uuid.parse(commit_id) == error.InvalidUuid)
        return errorResponse(arena, .bad_request, "that is not a commit id", "Run 'cid log' to list commits.");
    const kind = std.meta.stringToEnum(bundle_mod.Kind, (try param(arena, route, "kind")) orelse "state") orelse
        return errorResponse(arena, .bad_request, "no such export format", "Use one of: files, jsonl, yolo, coco, voc.");
    if (kind != .state and !eql(ds.kind, "annotated"))
        return errorResponse(arena, .bad_request, "only annotated datasets have exports", "Clone it as files.");
    // The door's export is the door's (src/server/hf.zig), not a clone format.
    if (kind == .hf) return errorResponse(arena, .bad_request, "no such export format", "Use one of: files, jsonl, yolo, coco, voc.");
    // The subset, canonical: sorted lists, so the same subset is one file.
    const splits = try sortedCopy(arena, try paramAll(arena, route, "split"));
    const classes = try sortedCopy(arena, try paramAll(arena, route, "class"));
    const mine = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM commits WHERE commit_id = $1::uuid AND dataset_id = $2::uuid", .{ commit_id, ds.id }) catch return error.Db;
    if (mine == null) return errorResponse(arena, .not_found, "no such commit in this dataset", "Run 'cid log' to list commits.");

    // How many items the version holds before any subset (clone says "N of M").
    const total = (versions.stats(arena, deps.db, scope, ds.id, commit_id) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Db,
    }).items;
    const file = switch (try ensureVersionFile(arena, deps, scope, ds, commit_id, kind, .{ .splits = splits, .classes = classes })) {
        .ready => |f| f,
        .failed => |f| return json(arena, .unprocessable_entity, .{
            .@"error" = try std.fmt.allocPrint(arena, "the {t} export is impossible: {s}: {s}", .{ kind, f.path, f.why }),
            .next = "Fix that item in the annotation platform, commit, then run the command again; or clone with --format jsonl.",
            .path = f.path,
        }),
    };
    const url = deps.s3.presignGet(scope, file.key, presign_secs) catch return error.Storage;
    // One read of the dataset: a clone, pull or checkout fetches a version's
    // items once (an export's sidecars come with a second request, not
    // counted again). A count for the listing; failing to keep it never
    // fails the read.
    if (kind == .state) _ = deps.db.exec(scope, "INSERT INTO dataset_reads (dataset_id, day, reads) VALUES ($1::uuid, (now() AT TIME ZONE 'UTC')::date, 1) " ++
        "ON CONFLICT (dataset_id, day) DO UPDATE SET reads = dataset_reads.reads + 1", .{ds.id}) catch {};
    return json(arena, .ok, .{ .commit = commit_id, .url = url, .hash = file.file_hash, .final = file.final, .total = total });
}

pub const VersionFile = union(enum) {
    ready: struct { key: []const u8, file_hash: []const u8, final: bool },
    failed: bundle_mod.Failure,
};

/// A version file in storage, kept or written now: one streamed pass →
/// gzip → hashed → a file in the work folder → storage, named by its own
/// hash (the same content is the same object). What a request asks
/// for, and what the background worker prepares before anyone asks.
/// How long a request waits for another's build of the same version file
/// before building it itself (a 1M-item export takes a minute or two).
const version_wait_ms = 300_000;

/// Claims the build of a version file: false when another request is
/// building it. Outside a server nothing runs at once, and it always claims.
fn claimVersionBuild(deps: *Deps, flight: []const u8) HandleError!bool {
    deps.version_building_lock.lockUncancelable();
    defer deps.version_building_lock.unlock();
    if (deps.version_building.contains(flight)) return false;
    const key = try deps.gpa.dupe(u8, flight);
    errdefer deps.gpa.free(key);
    try deps.version_building.put(deps.gpa, key, {});
    return true;
}

fn versionBuilding(deps: *Deps, flight: []const u8) bool {
    deps.version_building_lock.lockUncancelable();
    defer deps.version_building_lock.unlock();
    return deps.version_building.contains(flight);
}

/// Releases a claim; the set gives its memory back once empty, so nothing
/// outlives the builds (and a test's allocator sees no leak).
fn releaseVersionBuild(deps: *Deps, flight: []const u8) void {
    deps.version_building_lock.lockUncancelable();
    defer deps.version_building_lock.unlock();
    if (deps.version_building.fetchSwapRemove(flight)) |kv| deps.gpa.free(kv.key);
    if (deps.version_building.count() == 0) {
        deps.version_building.deinit(deps.gpa);
        deps.version_building = .empty;
    }
}

pub fn ensureVersionFile(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, commit_id: []const u8, kind: bundle_mod.Kind, subset: bundle_mod.Subset) HandleError!VersionFile {
    return buildVersionFile(arena, deps, scope, ds, commit_id, kind, subset, true);
}

/// `wait`: when another request is building the same file, wait for it
/// rather than build it too. After the wait, called again without: kept
/// by then, it is read; not (the build failed), it is built here, so a
/// failing build is retried by the waiters at once, not one at a time.
fn buildVersionFile(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, commit_id: []const u8, kind: bundle_mod.Kind, subset: bundle_mod.Subset, wait: bool) HandleError!VersionFile {
    const subset_key = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .splits = subset.splits, .classes = subset.classes }, .{})});
    const Kept = struct {
        pub const nilo_table = .projection;
        file_hash: []const u8,
        final: bool,
        fresh: bool,
    };
    const kept = deps.db.rawOne(Kept, scope, "SELECT file_hash, final, " ++
        "built_at > now() - interval '" ++ std.fmt.comptimePrint("{d}", .{state_provisional_secs}) ++ " seconds' AS fresh " ++
        "FROM version_files WHERE commit_id = $1::uuid AND kind = $2 AND subset = $3", .{ commit_id, @tagName(kind), subset_key }) catch return error.Db;
    if (kept) |k| if (k.final or k.fresh)
        return .{ .ready = .{ .key = try fileKey(arena, ds.id, commit_id, kind, subset_key, k.file_hash), .file_hash = k.file_hash, .final = k.final } };

    // One build of a file at a time: twenty-four clones of a version whose
    // file was not built yet each built it, a pass over its history apiece
    // (a load test took the server past 600 MB). The first builds; the
    // others wait for it, then read what it kept.
    const flight = try std.fmt.allocPrint(arena, "{s}|{t}|{s}", .{ commit_id, kind, subset_key });
    const claimed = wait and try claimVersionBuild(deps, flight);
    if (wait and !claimed) {
        var waited: u32 = 0;
        while (waited < version_wait_ms and versionBuilding(deps, flight)) : (waited += 200)
            // The request went away (or the server is stopping): no build.
            nilo.sleep(200) catch return error.Storage;
        if (!versionBuilding(deps, flight)) return buildVersionFile(arena, deps, scope, ds, commit_id, kind, subset, false);
        // Still going after all this time: build it here too, as before,
        // leaving the other's claim alone.
    }
    defer if (claimed) releaseVersionBuild(deps, flight);

    const path = try std.fmt.allocPrint(arena, "{s}/{s}-{t}-{s}.gz", .{ deps.work_dir, commit_id, kind, (try subsetHash(arena, subset_key))[0..16] });
    const gz = try GzFile.open(arena, deps, path);
    defer gz.close(deps);
    const outcome = bundle_mod.build(deps.gpa, deps.db, scope, ds.id, commit_id, kind, subset, gz.writer()) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => error.Storage,
        else => error.Db,
    };
    const written = switch (outcome) {
        .written => |w| w,
        .failed => |f| {
            defer deps.gpa.free(f.path);
            return .{ .failed = .{ .path = try arena.dupe(u8, f.path), .why = f.why } };
        },
    };
    const file_hash = try arena.dupe(u8, &(try gz.finish()));
    const final = !written.media_pending;
    const key = try fileKey(arena, ds.id, commit_id, kind, subset_key, file_hash);
    if (!(kept != null and eql(kept.?.file_hash, file_hash)))
        deps.s3.putFile(scope, deps.io, key, gz.path) catch return error.Storage;
    _ = deps.db.exec(scope, "INSERT INTO version_files (commit_id, kind, subset, file_hash, final) VALUES ($1::uuid, $2, $3, $4, $5) " ++
        "ON CONFLICT (commit_id, kind, subset) DO UPDATE SET file_hash = excluded.file_hash, final = excluded.final, built_at = now()", .{ commit_id, @tagName(kind), subset_key, file_hash, final }) catch return error.Db;
    return .{ .ready = .{ .key = key, .file_hash = file_hash, .final = final } };
}

fn sortedCopy(arena: std.mem.Allocator, list: []const []const u8) HandleError![]const []const u8 {
    const out = try arena.dupe([]const u8, list);
    std.mem.sort([]const u8, out, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return out;
}

fn subsetHash(arena: std.mem.Allocator, subset_key: []const u8) HandleError![]const u8 {
    return arena.dupe(u8, &content_hash.hex(subset_key));
}

/// states/… for a version's items, exports/… for an export
/// (CLAUDE.md, storage layout); subset and content named by hash.
fn fileKey(arena: std.mem.Allocator, dataset_id: []const u8, commit_id: []const u8, kind: bundle_mod.Kind, subset_key: []const u8, file_hash: []const u8) HandleError![]const u8 {
    return derived.fileKey(arena, dataset_id, commit_id, @tagName(kind), subset_key, file_hash);
}

/// A gzip file of JSON lines being written in the work folder, its hash
/// taken over the compressed bytes as they go out: the shape of every
/// large answer the CLI downloads (a version, a diff).
const GzFile = struct {
    path: []const u8,
    file: std.Io.File,
    fw: std.Io.File.Writer,
    hashed: std.Io.Writer.Hashed(content_hash.Hasher),
    gz: std.compress.flate.Compress,
    file_buf: [64 * 1024]u8,
    hash_buf: [64 * 1024]u8,
    window: [std.compress.flate.max_window_len]u8,

    /// At a name of this build's own beside `path`: the background worker
    /// and a request (or two requests) may build the same file at once,
    /// and one must never truncate, or delete, what the other is writing.
    fn open(arena: std.mem.Allocator, deps: *Deps, path: []const u8) HandleError!*GzFile {
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(deps.io, deps.work_dir) catch return error.Storage;
        const self = deps.gpa.create(GzFile) catch return error.OutOfMemory;
        errdefer deps.gpa.destroy(self);
        self.path = try uniqueTmp(arena, deps, path);
        self.file = cwd.createFile(deps.io, self.path, .{ .truncate = true }) catch return error.Storage;
        self.fw = self.file.writer(deps.io, &self.file_buf);
        self.hashed = self.fw.interface.hashed(content_hash.init(), &self.hash_buf);
        self.gz = std.compress.flate.Compress.init(&self.hashed.writer, &self.window, .gzip, .level_1) catch {
            self.file.close(deps.io);
            return error.Storage;
        };
        return self;
    }

    fn writer(self: *GzFile) *std.Io.Writer {
        return &self.gz.writer;
    }

    fn finish(self: *GzFile) HandleError![64]u8 {
        self.gz.finish() catch return error.Storage;
        self.hashed.writer.flush() catch return error.Storage;
        self.fw.interface.flush() catch return error.Storage;
        return content_hash.hexOf(&self.hashed.hasher);
    }

    /// Closes and removes the file (it has gone to storage, or failed).
    fn close(self: *GzFile, deps: *Deps) void {
        self.file.close(deps.io);
        std.Io.Dir.cwd().deleteFile(deps.io, self.path) catch {};
        deps.gpa.destroy(self);
    }
};

/// What changed from one version to another, as the CLI reads it (`cid
/// diff`): DuckDB joins the two versions' browse indexes (0.5 s at 1M
/// items), the change lines are kept in storage as a gzip file with its
/// hash, and handed out presigned with the summary counts. Both
/// versions are sealed, so a diff is written once and kept.
fn compare(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, pair: []const u8) HandleError!Response {
    const slash = std.mem.indexOfScalar(u8, pair, '/') orelse return error.BadRequest;
    const a = pair[0..slash];
    const b = pair[slash + 1 ..];
    if (Uuid.parse(a) == error.InvalidUuid or Uuid.parse(b) == error.InvalidUuid)
        return errorResponse(arena, .bad_request, "those are not commit ids", "Run 'cid log' to list commits.");
    const Kept = struct {
        pub const nilo_table = .projection;
        file_hash: []const u8,
        summary: []const u8,
    };
    if (deps.db.rawOne(Kept, scope, "SELECT file_hash, summary::text AS summary FROM version_diffs WHERE commit_a = $1::uuid AND commit_b = $2::uuid AND dataset_id = $3::uuid AND format = $4", .{ a, b, ds.id, browse_mod.diff_format }) catch return error.Db) |kept| {
        const url = deps.s3.presignGet(scope, try diffKey(arena, ds.id, a, b, kept.file_hash), presign_secs) catch return error.Storage;
        return json(arena, .ok, .{ .url = url, .hash = kept.file_hash, .summary = jsonValue(arena, kept.summary) });
    }

    // Both versions' indexes, joined by DuckDB into change lines (items by
    // path, annotations by item path), then gzipped into one file here.
    const ia = switch (try indexFor(arena, deps, scope, ds, a)) {
        .ready => |ix| ix,
        .refused => |res| return res,
    };
    const ib = switch (try indexFor(arena, deps, scope, ds, b)) {
        .ready => |ix| ix,
        .refused => |res| return res,
    };
    // This request's own names: two diffs of one pair may run at once.
    const lines: browse_mod.CompareFiles = .{
        .items = try uniqueTmp(arena, deps, try std.fmt.allocPrint(arena, "{s}/{s}-{s}.changes.jsonl", .{ ia.dir, a, b })),
        .anns = try uniqueTmp(arena, deps, try std.fmt.allocPrint(arena, "{s}/{s}-{s}.annchanges.jsonl", .{ ia.dir, a, b })),
    };
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteFile(deps.io, lines.items) catch {};
    defer cwd.deleteFile(deps.io, lines.anns) catch {};
    const d = (try diffIndex(arena, deps, scope, ds, a, b, ia, ib)) orelse
        return errorResponse(arena, .service_unavailable, "the server is indexing another version", "Run 'cid diff' again in a moment.");
    const summary = blk: {
        var db = try duckFor(arena, deps, ia.dir);
        defer db.close();
        break :blk try browseQuery(deps, browse_mod.compareLines, .{ arena, &db, d, lines });
    };
    const path = try std.fmt.allocPrint(arena, "{s}/{s}-{s}.diff.gz", .{ deps.work_dir, a, b });
    const gz = try GzFile.open(arena, deps, path);
    defer gz.close(deps);
    gz.writer().print("{{\"cid\":\"diff\",\"v\":1,\"a\":\"{s}\",\"b\":\"{s}\"}}\n", .{ a, b }) catch return error.Storage;
    for ([_][]const u8{ lines.items, lines.anns }) |part| {
        var file = cwd.openFile(deps.io, part, .{}) catch return error.Storage;
        defer file.close(deps.io);
        var buf: [64 * 1024]u8 = undefined;
        var fr = file.reader(deps.io, &buf);
        _ = fr.interface.streamRemaining(gz.writer()) catch return error.Storage;
    }
    const file_hash = try gz.finish();
    deps.s3.putFile(scope, deps.io, try diffKey(arena, ds.id, a, b, &file_hash), gz.path) catch return error.Storage;
    const summary_text = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(summary, .{})});
    // A diff kept in an older format is replaced.
    _ = deps.db.exec(scope, "INSERT INTO version_diffs (dataset_id, commit_a, commit_b, file_hash, summary, format) VALUES ($1::uuid, $2::uuid, $3::uuid, $4, $5::jsonb, $6) " ++
        "ON CONFLICT (commit_a, commit_b) DO UPDATE SET file_hash = excluded.file_hash, summary = excluded.summary, format = excluded.format, created_at = now() " ++
        "WHERE version_diffs.format <> excluded.format", .{ ds.id, a, b, @as([]const u8, &file_hash), summary_text, browse_mod.diff_format }) catch return error.Db;
    const url = deps.s3.presignGet(scope, try diffKey(arena, ds.id, a, b, &file_hash), presign_secs) catch return error.Storage;
    return json(arena, .ok, .{ .url = url, .hash = @as([]const u8, &file_hash), .summary = summary });
}

fn diffKey(arena: std.mem.Allocator, dataset_id: []const u8, a: []const u8, b: []const u8, file_hash: []const u8) HandleError![]const u8 {
    return derived.diffKey(arena, dataset_id, a, b, file_hash);
}

/// Stored jsonb text → a JSON value for the response (never re-encoded as
/// a string). Unparseable content degrades to null rather than breaking
/// the whole view (one bad record never breaks a view).
fn jsonValue(arena: std.mem.Allocator, text: ?[]const u8) ?std.json.Value {
    const t = text orelse return null;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, t, .{}) catch null;
}

const TagBody = struct {
    name: []const u8,
    /// Defaults to the branch head.
    commit: ?[]const u8 = null,
    branch: []const u8 = "main",
    /// A model release: the dataset releases it was trained on.
    trained_on: []const Source = &.{},
    /// The release's own words (`cid tag -m`): what it is and why, kept
    /// with it and never changed.
    notes: ?[]const u8 = null,
};

/// A release's notes hold this many bytes at most: a few paragraphs, small
/// enough for every release's to sit in the dataset repository's changelog.
pub const max_release_notes = 4000;

pub const Source = struct { dataset: []const u8, release: []const u8 };

/// Whether the person behind `caller` may read a dataset: what the caller
/// itself may, or, for a token scoped to one dataset (the SSH front
/// door's), what its account may (`cid tag --trained-on` names datasets
/// other than the one the token is for).
fn canRead(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, dataset: []const u8) bool {
    if (authorized(arena, deps, scope, caller, dataset, .read)) return true;
    const account = actorOf(arena, deps, caller) catch return false;
    if (eql(account, "server-token")) return false;
    return authorized(arena, deps, scope, .{ .account = account }, dataset, .read);
}

/// A source as recorded: which dataset (by id: renames keep it), which
/// release, and what that release was.
const SourceRow = struct { dataset_id: []const u8, name: []const u8, release: []const u8, commit_id: []const u8, manifest_hex: []const u8 };

/// A refusal of `--trained-on`, told apart from the other 422s so `cid tag`
/// prints the server's words.
fn refusedSources(arena: std.mem.Allocator, what: []const u8, next: []const u8) HandleError!Response {
    return json(arena, .unprocessable_entity, .{ .@"error" = what, .next = next, .trained_on = true, .said = true });
}

/// `cid tag`: a release never moves once this returns (invariant 5).
fn tag(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(TagBody, arena, body) orelse return error.BadRequest;

    // The release's own words, checked before anything is made: text a
    // changelog can hold. Blank is none.
    const notes: ?[]const u8 = if (req.notes) |raw| blk: {
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len == 0) break :blk null;
        if (text.len > max_release_notes)
            return json(arena, .unprocessable_entity, .{ .@"error" = "the release notes are longer than 4,000 bytes", .next = "Shorten them (the card holds longer text), then run 'cid tag' again.", .said = true });
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null)
            return json(arena, .unprocessable_entity, .{ .@"error" = "the release notes are not text", .next = "Give plain text with -m, then run 'cid tag' again.", .said = true });
        break :blk text;
    } else null;

    // What a model release was trained on, checked before anything is made:
    // a model's only, each a release the person tagging can read. One
    // answer for "no such" and "not yours", so nothing is learnt about a
    // dataset one cannot read.
    var sources: std.ArrayList(SourceRow) = .empty;
    if (req.trained_on.len > 0 and !eql(ds.kind, "model"))
        return refusedSources(arena, "only a model's release records what it was trained on", "Run 'cid tag <name>' without --trained-on here; a model (made with 'cid init --model') takes it.");
    if (req.trained_on.len > 50) return error.BadRequest;
    for (req.trained_on) |src| {
        const Row = struct {
            pub const nilo_table = .projection;
            dataset_id: []const u8,
            commit_id: []const u8,
            manifest_hex: []const u8,
        };
        const found: ?Row = if (canRead(arena, deps, scope, caller, src.dataset))
            deps.db.rawOne(Row, scope, "SELECT d.dataset_id::text AS dataset_id, r.commit_id::text AS commit_id, encode(r.manifest_hash, 'hex') AS manifest_hex " ++
                "FROM refs r JOIN datasets d USING (dataset_id) WHERE d.name = $1 AND r.name = $2 AND r.kind = 'release'", .{ src.dataset, src.release }) catch return error.Db
        else
            null;
        const row = found orelse return refusedSources(
            arena,
            try std.fmt.allocPrint(arena, "no release '{s}' of a dataset '{s}' that you can read", .{ src.release, src.dataset }),
            "Check the dataset's path and release name (its history on the dashboard), then run 'cid tag' again.",
        );
        if (eql(row.dataset_id, ds.id)) return refusedSources(arena, "a model cannot be trained on itself", "Name the dataset releases it was trained on, then run 'cid tag' again.");
        try sources.append(arena, .{ .dataset_id = row.dataset_id, .name = src.dataset, .release = src.release, .commit_id = row.commit_id, .manifest_hex = row.manifest_hex });
    }

    const commit_id: []const u8 = blk: {
        if (req.commit) |c| {
            if (Uuid.parse(c) == error.InvalidUuid) return error.BadRequest;
            break :blk c;
        }
        const head_commit = deps.db.rawOne([]const u8, scope, "SELECT commit_id::text FROM refs WHERE dataset_id = $1::uuid AND name = $2 AND kind = 'branch'", .{ ds.id, req.branch }) catch return error.Db;
        break :blk head_commit orelse
            return errorResponse(arena, .unprocessable_entity, "nothing to tag: the branch has no commits", "Run 'cid push' first, then 'cid tag' again.");
    };

    // The server writes the release's browse index lines in the same
    // pass as its manifest: the version is read from history once.
    var work: release_mod.Work = .{ .gpa = deps.gpa, .io = deps.io, .dir = deps.work_dir, .fan_io = if (deps.offload) nilo.io() else null };
    var index_files: ?browse_mod.Files = null;
    var lines: ?*Lines = null;
    // Already built (someone browsed the commit before it was released):
    // only its copy in storage is missing.
    var cached: ?browse_mod.Files = null;
    defer if (lines) |l| deps.gpa.destroy(l);
    prepared: {
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(deps.io, deps.browse_dir) catch break :prepared;
        const dir = cwd.realPathFileAlloc(deps.io, deps.browse_dir, arena) catch break :prepared;
        const files = browse_mod.Files.of(arena, dir, commit_id) catch return error.OutOfMemory;
        if (cwd.statFile(deps.io, files.items, .{})) |_| {
            cached = files;
            break :prepared;
        } else |_| {}
        // The one build slot, as every index build takes it: a build of
        // this very commit may be under way (the worker started on it
        // after the push), and then it finishes the index instead.
        if (deps.browse_building.swap(true, .acquire)) break :prepared;
        const build = files.forBuild(arena, deps.io) catch {
            releaseSlot(deps);
            return error.OutOfMemory;
        };
        lines = openLines(deps, build) catch {
            releaseSlot(deps);
            break :prepared;
        };
        index_files = build;
        work.items = lines.?.items();
        work.annotations = lines.?.anns();
    }
    const t_start = std.Io.Timestamp.now(deps.io, .awake);
    const created = release_mod.create(arena, work, deps.db, scope, deps.s3, ds.id, req.name, commit_id, notes) catch |err| {
        if (lines) |l| {
            l.discard(deps, index_files.?);
            releaseSlot(deps);
        }
        return switch (err) {
            error.BadName => errorResponse(arena, .bad_request, "that is not a release name (letters, digits, dot, dash, underscore, starting with a letter or digit)", "Pick a name like v1.0.0 and run 'cid tag' again."),
            error.ReleaseExists => errorResponse(arena, .conflict, "that release already exists and releases never move", "Pick a new name, e.g. the next version number."),
            error.NoSuchCommit => errorResponse(arena, .not_found, "no such commit in this dataset", "Run 'cid log' to list commits."),
            error.BadAnnotationText => errorResponse(arena, .unprocessable_entity, "an annotation carries text or JSON the manifest cannot hold", "Fix the offending annotation in the platform, commit, then tag again."),
            error.Storage => error.Storage,
            error.OutOfMemory => error.OutOfMemory,
            error.Db => error.Db,
        };
    };
    // The release's browse index: its lines came with the manifest's pass;
    // converted now, so the first visitor does not wait, and kept in
    // storage beside the manifest. Derived data: a failure here
    // never fails the release, and browsing rebuilds it. First of what
    // follows the release, and with nothing before it that can return:
    // the one build slot is given back before anything else is tried (a
    // failed insert below once kept it for the life of the server) and
    // before the git push, which may take a while.
    const t_made = std.Io.Timestamp.now(deps.io, .awake);
    var t_converted = t_made;
    if (lines) |l| {
        defer releaseSlot(deps);
        l.close(deps);
        if (convertLines(arena, deps, index_files.?)) |_| {
            t_converted = std.Io.Timestamp.now(deps.io, .awake);
            storeBrowseIndex(arena, deps, scope, ds, created.commit_id, index_files.?);
            pruneBrowse(arena, deps, std.fs.path.dirname(index_files.?.items) orelse deps.browse_dir);
        } else |_| std.log.warn("browse: the new release's index was not built; browsing will build it", .{});
    }
    const t_stored = std.Io.Timestamp.now(deps.io, .awake);
    // Where a release's time goes: the pass over history (manifest, its
    // change counts, the index's lines), the index's conversion, storing it.
    // (Converting it while the manifest uploads was tried, 2026-11-30: each
    // slowed the other by about 3 s, and the release took as long.)
    std.log.scoped(.release).info("{d} items: manifest pass {d} ms, index converted {d} ms, stored {d} ms", .{
        created.items,
        msBetween(t_start, t_made),
        msBetween(t_made, t_converted),
        msBetween(t_converted, t_stored),
    });
    // What it was trained on, before its git copy is rendered (which names
    // them). Checked above; a duplicate named twice is recorded once.
    for (sources.items) |src| {
        _ = deps.db.exec(scope, "INSERT INTO release_sources (dataset_id, release, source_dataset_id, source_release, source_commit_id, manifest_hash) " ++
            "VALUES ($1::uuid, $2, $3::uuid, $4, $5::uuid, decode($6, 'hex')) ON CONFLICT DO NOTHING", .{ ds.id, created.name, src.dataset_id, src.release, src.commit_id, src.manifest_hex }) catch return error.Db;
    }
    // The release stands; its git copy is queued and attempted right away
    // when configured. A git failure never blocks the release (invariant 21).
    _ = deps.db.exec(
        scope,
        "INSERT INTO git_writes (dataset_id, release, status) VALUES ($1::uuid, $2, 'pending') " ++
            "ON CONFLICT (dataset_id, release) DO NOTHING",
        .{ ds.id, created.name },
    ) catch return error.Db;
    var git_status: []const u8 = "pending";
    if (deps.git) |git_config| {
        const outcome = git_writer.processDataset(arena, deps.io, deps.db, scope, git_config, ds.name) catch
            git_writer.Outcome{ .failed = 1 };
        git_status = if (outcome.failed == 0) "done" else "failed";
    }

    if (cached) |files| storeBrowseIndex(arena, deps, scope, ds, created.commit_id, files);
    queueRelease(deps, scope, ds, created.commit_id);
    noteActivity(arena, deps, scope, caller, ds, "tag", created.name, .{ .items = created.items });
    return json(arena, .created, .{
        .release = created.name,
        .commit = @as([]const u8, created.commit_id),
        .manifest_hash = &created.manifest_hash,
        .items = created.items,
        .git = git_status,
        .trained_on = try sourcesOut(arena, sources.items),
        .notes = notes,
    });
}

fn msBetween(a: std.Io.Timestamp, b: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(a.durationTo(b).nanoseconds, std.time.ns_per_ms));
}

fn sourcesOut(arena: std.mem.Allocator, rows: []const SourceRow) HandleError![]const Source {
    const out = try arena.alloc(Source, rows.len);
    for (out, rows) |*o, r| o.* = .{ .dataset = r.name, .release = r.release };
    return out;
}

fn releases(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset) HandleError!Response {
    const Entry = struct {
        pub const nilo_table = .projection;
        name: []const u8,
        commit: []const u8,
        manifest_hash: []const u8,
        /// The branch its commit was made on. A release is of the commit
        /// its maker was at, as a git tag is; only main's are a default.
        branch: []const u8,
    };
    const list = deps.db.raw(Entry, scope, "SELECT r.name, r.commit_id::text AS commit, encode(r.manifest_hash, 'hex') AS manifest_hash, c.branch " ++
        "FROM refs r JOIN commits c ON c.commit_id = r.commit_id " ++
        "WHERE r.dataset_id = $1::uuid AND r.kind = 'release' ORDER BY r.commit_id DESC", .{ds.id}) catch return error.Db;
    return json(arena, .ok, .{ .releases = list });
}

/// A version as a person names it, as the commit it is: a release, a
/// branch or a commit id; none given, the latest release, or main's head
/// when there is no release yet. A release wins over a branch of the same
/// name, as it never moves. For callers that hold a name and need the
/// commit every version route takes (the MCP door, server/mcp.zig).
fn resolveVersion(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, rev: ?[]const u8) HandleError!Response {
    const Found = struct {
        pub const nilo_table = .projection;
        commit: []const u8,
        name: []const u8,
        kind: []const u8,
    };
    const found: ?Found = if (rev) |r| blk: {
        if (Uuid.parse(r) != error.InvalidUuid)
            break :blk deps.db.rawOne(Found, scope, "SELECT commit_id::text AS commit, commit_id::text AS name, 'commit' AS kind FROM commits " ++
                "WHERE commit_id = $1::uuid AND dataset_id = $2::uuid", .{ r, ds.id }) catch return error.Db;
        break :blk deps.db.rawOne(Found, scope, "SELECT commit_id::text AS commit, name, kind FROM refs " ++
            "WHERE dataset_id = $1::uuid AND name = $2 ORDER BY (kind = 'release') DESC LIMIT 1", .{ ds.id, r }) catch return error.Db;
    } else deps.db.rawOne(Found, scope, "SELECT r.commit_id::text AS commit, r.name, r.kind FROM refs r " ++
        // The default is the newest release made on main: one made on a
        // branch is a draft's, reached by its name, never handed out unasked.
        "WHERE r.dataset_id = $1::uuid AND ((r.kind = 'release' AND EXISTS (SELECT 1 FROM commits mc WHERE mc.commit_id = r.commit_id AND mc.branch = 'main')) OR r.name = 'main') " ++
        "ORDER BY (r.kind = 'release') DESC, r.commit_id DESC LIMIT 1", .{ds.id}) catch return error.Db;
    const v = found orelse return errorResponse(arena, .not_found, if (rev) |r|
        try std.fmt.allocPrint(arena, "{s} has no release, branch or commit '{s}'", .{ ds.name, r })
    else
        try std.fmt.allocPrint(arena, "{s} has no commit yet", .{ds.name}), "List its releases and pick one, or leave the version out for the latest.");
    return json(arena, .ok, v);
}

/// Presigned URLs for thumbnails that already exist. Never a trigger:
/// a hash with no finished preview is simply absent from the answer and
/// the page shows a placeholder (the structural ffmpeg guarantee). A
/// video's short clip comes beside its poster, when the worker made one.
fn thumbs(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(HashesBody, arena, body) orelse return error.BadRequest;
    if (req.hashes.len > 1000) return error.BadRequest;
    const Thumb = struct { hash: []const u8, url: []const u8, clip: ?[]const u8 = null };
    const Done = struct {
        pub const nilo_table = .projection;
        clip: bool,
    };
    var list: std.ArrayList(Thumb) = .empty;
    for (req.hashes) |hash| {
        if (!validHashHex(hash)) return error.BadRequest;
        // A restricted dataset is answered with the blurred rendition and
        // nothing else (invariant 20): a missing blur is an absent preview,
        // never the clear one in its place. The clear one is /reveal's.
        // Only content this dataset holds: a hash learned elsewhere opens
        // nothing (invariant 12), so it is absent, as a missing preview is.
        const done = deps.db.rawOne(Done, scope, "SELECT coalesce((i.meta->>'clip')::boolean, false) AS clip FROM previews p JOIN items i USING (item_hash) " ++
            "JOIN dataset_hashes h ON h.item_hash = p.item_hash AND h.dataset_id = $3::uuid " ++
            "WHERE p.item_hash = decode($1, 'hex') AND p.status = 'done' AND (p.blurred OR NOT $2)", .{ hash, ds.restricted, ds.id }) catch return error.Db;
        const found = done orelse continue;
        const key = (if (ds.restricted) preview_worker.blurKey(arena, hash) else preview_worker.thumbKey(arena, hash)) catch return error.OutOfMemory;
        const url = deps.s3.presignGet(scope, key, presign_secs) catch return error.Storage;
        // Never a clip for a restricted dataset: its frames are clear.
        const clip = if (found.clip and !ds.restricted)
            deps.s3.presignGet(scope, preview_worker.clipKey(arena, hash) catch return error.OutOfMemory, presign_secs) catch return error.Storage
        else
            null;
        try list.append(arena, .{ .hash = hash, .url = url, .clip = clip });
    }
    return json(arena, .ok, .{ .thumbs = list.items });
}

fn downloads(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(HashesBody, arena, body) orelse return error.BadRequest;
    if (req.hashes.len > 1000) return error.BadRequest;
    // Clear bytes of a restricted dataset are content too: every batch
    // handed out — a CLI clone, a reveal's download — is on the record
    // before the URLs exist (invariant 20).
    if (ds.restricted) try logActivity(arena, deps, scope, ds, try actorOf(arena, deps, caller), "download", null, .{ .items = req.hashes.len });
    var set: std.ArrayList(u8) = .empty;
    try set.append(arena, '{');
    for (req.hashes, 0..) |hash, i| {
        if (!validHashHex(hash)) return error.BadRequest;
        if (i > 0) try set.append(arena, ',');
        try set.appendSlice(arena, hash);
    }
    try set.append(arena, '}');
    // Only content this dataset holds: a hash learned elsewhere opens
    // nothing (invariant 12). Every hash a version of it lists is held, so
    // a clone never meets this; one that is not is refused whole, unnamed.
    const foreign = deps.db.rawOne(i64, scope, "SELECT count(*)::bigint FROM unnest($1::text[]) h " ++
        "WHERE NOT EXISTS (SELECT 1 FROM dataset_hashes d WHERE d.dataset_id = $2::uuid AND d.item_hash = decode(h, 'hex'))", .{ set.items, ds.id }) catch return error.Db;
    if (foreign.? > 0) return errorResponse(arena, .not_found, try std.fmt.allocPrint(arena, "{d} of the files asked for {s} not in {s}", .{
        foreign.?, if (foreign.? == 1) "is" else "are", ds.name,
    }), "Run 'cid pull' to list this dataset's files again, then retry.");
    // Bytes cleanup took (not in any release or branch head) are said so,
    // not handed out as links that answer 404.
    const collected = deps.db.rawOne(i64, scope, "SELECT count(*)::bigint FROM collected_items " ++
        "WHERE item_hash IN (SELECT decode(h, 'hex') FROM unnest($1::text[]) h)", .{set.items}) catch return error.Db;
    if (collected.? > 0) return errorResponse(arena, .gone, try std.fmt.allocPrint(arena, "{d} file{s} of this version {s} cleaned up from storage: it is in no release and no branch head", .{
        collected.?, if (collected.? == 1) "" else "s", if (collected.? == 1) "was" else "were",
    }), "Run 'cid log' and check out a release or a branch instead.");
    const Download = struct { hash: []const u8, url: []const u8 };
    const list = try arena.alloc(Download, req.hashes.len);
    for (req.hashes, 0..) |hash, i| {
        const key = itemKey(arena, hash) catch return error.OutOfMemory;
        const url = deps.s3.presignGet(scope, key, presign_secs) catch return error.Storage;
        list[i] = .{ .hash = hash, .url = url };
    }
    return json(arena, .ok, .{ .downloads = list });
}

fn insertAddRevision(
    tx: anytype,
    scope: anytype,
    io: std.Io,
    ds: Dataset,
    branch: []const u8,
    floor: ?[]const u8,
    path: []const u8,
    hash: []const u8,
    size: u64,
    author: []const u8,
) HandleError![]const u8 {
    var size_text: [20]u8 = undefined;
    const sizes = [_][]const u8{std.fmt.bufPrint(&size_text, "{d}", .{size}) catch unreachable};
    try landContents(tx, scope, ds, &.{hash}, &sizes);
    return insertPathRevision(tx, scope, io, ds, branch, floor, path, hash, author);
}

/// What every content a commit adds needs once, whichever paths it lands
/// at: its `items` row (made or touched), held by this dataset, queued for
/// its preview. One statement each for all of them: a push of 100k files
/// made each of these 100k round trips.
fn landContents(tx: anytype, scope: anytype, ds: Dataset, hashes: []const []const u8, sizes: []const []const u8) HandleError!void {
    if (hashes.len == 0) return;
    _ = tx.exec(
        scope,
        "INSERT INTO items (item_hash, size_bytes, media_type) " ++
            "SELECT decode(h, 'hex'), s::bigint, 'application/octet-stream' FROM unnest($1::text[], $2::text[]) AS t(h, s) " ++
            "ON CONFLICT (item_hash) DO UPDATE SET touched_at = now()",
        .{ hashes, sizes },
    ) catch return error.Db;
    // The upsert holds the rows cleanup locks (core/gc.zig): collected now
    // means the bytes went after this push admitted them.
    if ((tx.rawOne(i64, scope, "SELECT 1::bigint FROM collected_items WHERE item_hash IN (SELECT decode(h, 'hex') FROM unnest($1::text[]) h) LIMIT 1", .{hashes}) catch return error.Db) != null)
        return error.Collected;
    _ = tx.exec(scope, "INSERT INTO dataset_hashes (dataset_id, item_hash) SELECT $1::uuid, decode(h, 'hex') FROM unnest($2::text[]) h ON CONFLICT DO NOTHING", .{ ds.id, hashes }) catch return error.Db;
    _ = tx.exec(scope, "INSERT INTO previews (item_hash) SELECT decode(h, 'hex') FROM unnest($1::text[]) h ON CONFLICT (item_hash) DO NOTHING", .{hashes}) catch return error.Db;
}

/// How many of a commit's changes one statement records (CLAUDE.md,
/// batch DB work).
const record_batch = 5_000;

/// A pushed commit's changes as revisions, in their order; the last one's
/// id, which is the commit's cutoff. A batch at a time, one statement
/// each: one statement a file, a push of 100k files spent 70 s here in
/// round trips. The database mints every id (invariant 3), as before:
/// a batch's first by `cid_rev_after`, above `floor`, the rest by
/// `cid_rev_step` from it, one per row, so they keep the changes' order
/// and every id of a later batch or writer is above them. A path's identity is looked up among the rows
/// already there, so a commit that names a path twice (a CLI's never
/// does) goes a row at a time, each seeing the one before.
fn recordChanges(
    arena: std.mem.Allocator,
    tx: anytype,
    scope: anytype,
    io: std.Io,
    ds: Dataset,
    branch: []const u8,
    floor: ?[]const u8,
    changes: []const PushChange,
    author: []const u8,
) HandleError![]const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.ensureTotalCapacity(arena, @intCast(changes.len));
    var twice = false;
    for (changes) |ch| {
        if (seen.fetchPutAssumeCapacity(ch.path, {}) != null) twice = true;
    }
    var last: ?[]const u8 = floor;
    if (twice) {
        for (changes) |ch| {
            last = if (eql(ch.op, "add"))
                try insertPathRevision(tx, scope, io, ds, branch, last, ch.path, ch.hash, author)
            else
                try insertDeleteRevision(tx, scope, ds, branch, last, ch.path, author);
        }
        return last.?;
    }
    var at: usize = 0;
    while (at < changes.len) {
        const batch = changes[at..@min(changes.len, at + record_batch)];
        at += batch.len;
        const ops = try arena.alloc([]const u8, batch.len);
        const paths = try arena.alloc([]const u8, batch.len);
        const hashes = try arena.alloc([]const u8, batch.len);
        const ids = try arena.alloc([]const u8, batch.len);
        for (batch, ops, paths, hashes, ids) |ch, *op, *path, *hash, *id| {
            const add = eql(ch.op, "add");
            op.* = if (add) "add" else "delete";
            path.* = ch.path;
            hash.* = if (add) ch.hash else "";
            id.* = if (add) try arena.dupe(u8, &Uuid.now(io).toString()) else "";
        }
        last = (tx.rawOne(
            []const u8,
            scope,
            "WITH base AS (SELECT cid_rev_after($1::uuid) AS b), " ++
                "ch AS (SELECT * FROM unnest($4::text[], $5::text[], $6::text[], $7::text[]) WITH ORDINALITY AS t(op, path, hash, new_id, n)), " ++
                "r AS (" ++
                "INSERT INTO item_revisions (rev_id, dataset_id, branch, path, op, item_id, item_hash, split, author) " ++
                "SELECT cid_rev_step(b, ch.n - 1), " ++
                "  $2::uuid, $3, ch.path, " ++
                "  CASE WHEN ch.op = 'delete' THEN 'delete' WHEN prev.item_id IS NULL THEN 'add' ELSE 'update' END, " ++
                "  CASE WHEN ch.op = 'delete' THEN NULL ELSE COALESCE(prev.item_id, ch.new_id::uuid) END, " ++
                "  CASE WHEN ch.op = 'delete' THEN NULL ELSE decode(ch.hash, 'hex') END, NULL, $8 " ++
                "FROM ch CROSS JOIN base LEFT JOIN LATERAL (" ++
                "  SELECT item_id FROM item_revisions " ++
                "  WHERE dataset_id = $2::uuid AND branch IN ('main', $3) AND path = ch.path AND op <> 'delete' " ++
                "  ORDER BY rev_id DESC LIMIT 1) prev ON ch.op <> 'delete' " ++
                "RETURNING rev_id, item_id), " ++
                "d AS (INSERT INTO dataset_items (item_id, dataset_id) SELECT item_id, $2::uuid FROM r WHERE item_id IS NOT NULL ON CONFLICT (item_id) DO NOTHING) " ++
                "SELECT rev_id::text FROM r ORDER BY rev_id DESC LIMIT 1",
            .{ last, ds.id, branch, ops, paths, hashes, ids, author },
        ) catch return error.Db) orelse return error.Db;
    }
    return last orelse error.BadRequest;
}

/// One path's add revision, its content already landed (`landContents`).
/// Item identity: a new path is a new item_id; an existing path keeps its
/// id (on a branch, the path may live on main as of the branch start).
fn insertPathRevision(
    tx: anytype,
    scope: anytype,
    io: std.Io,
    ds: Dataset,
    branch: []const u8,
    floor: ?[]const u8,
    path: []const u8,
    hash: []const u8,
    author: []const u8,
) HandleError![]const u8 {
    return (tx.rawOne(
        []const u8,
        scope,
        "WITH r AS (" ++
            "INSERT INTO item_revisions (rev_id, dataset_id, branch, path, op, item_id, item_hash, split, author) " ++
            "SELECT cid_rev_after($1::uuid), $2::uuid, $3, $4, " ++
            "  CASE WHEN prev.item_id IS NULL THEN 'add' ELSE 'update' END, " ++
            "  COALESCE(prev.item_id, $5::uuid), decode($6, 'hex'), NULL, $7 " ++
            "FROM (SELECT 1) one LEFT JOIN LATERAL (" ++
            "  SELECT item_id FROM item_revisions " ++
            "  WHERE dataset_id = $2::uuid AND branch IN ('main', $3) AND path = $4 AND op <> 'delete' " ++
            "  ORDER BY rev_id DESC LIMIT 1) prev ON true " ++
            "RETURNING rev_id, item_id), " ++
            "d AS (INSERT INTO dataset_items (item_id, dataset_id) SELECT item_id, $2::uuid FROM r ON CONFLICT (item_id) DO NOTHING) " ++
            "SELECT rev_id::text FROM r",
        .{ floor, ds.id, branch, path, @as([]const u8, &Uuid.now(io).toString()), hash, author },
    ) catch return error.Db) orelse error.Db;
}

fn insertDeleteRevision(
    tx: anytype,
    scope: anytype,
    ds: Dataset,
    branch: []const u8,
    floor: ?[]const u8,
    path: []const u8,
    author: []const u8,
) HandleError![]const u8 {
    return (tx.rawOne(
        []const u8,
        scope,
        "INSERT INTO item_revisions (rev_id, dataset_id, branch, path, op, item_id, item_hash, split, author) " ++
            "VALUES (cid_rev_after($1::uuid), $2::uuid, $3, $4, 'delete', NULL, NULL, NULL, $5) RETURNING rev_id::text",
        .{ floor, ds.id, branch, path, author },
    ) catch return error.Db) orelse error.Db;
}

/// Invariant 3's backstop, checked as a commit is about to be recorded
/// (under the branch's exclusive lock): no revision landed at or under
/// the head commit's cutoff after that commit was sealed. Revision times
/// are set by the database (writers cannot), so this is exact for every
/// writer; it answers the refusal to send, or null.
fn sealBroken(arena: std.mem.Allocator, tx: anytype, scope: anytype, ds: Dataset, head_commit: ?[]const u8) HandleError!?Response {
    const sealed = head_commit orelse return null;
    const late = (tx.rawOne(i64, scope, "SELECT (SELECT count(*) FROM item_revisions r WHERE r.dataset_id = c.dataset_id AND r.branch = c.branch " ++
        "  AND r.ts > c.recorded_at AND r.rev_id <= c.cutoff_rev) + " ++
        "(SELECT count(*) FROM annotation_revisions a WHERE a.dataset_id = c.dataset_id AND a.branch = c.branch " ++
        "  AND a.ts > c.recorded_at AND a.rev_id <= c.cutoff_rev) FROM commits c WHERE c.commit_id = $1::uuid", .{sealed}) catch return error.Db) orelse 0;
    if (late == 0) return null;
    // Warn, not err: the refusal itself carries it to the caller, and the
    // test that provokes it must not read as a failure.
    std.log.warn("dataset {s}: {d} revision(s) landed under the sealed cutoff of commit {s} (invariant 3); nothing more is recorded on the branch", .{ ds.name, late, sealed });
    return errorResponse(arena, .internal_server_error, try std.fmt.allocPrint(arena, "{d} revision(s) landed under commit {s} after it was sealed; history would change, so nothing more is recorded on this branch", .{ late, sealed }), "Tell the administrator: run 'cid admin verify' on this dataset's releases and find the writer that set its own revision ids.");
}

const BranchBody = struct { name: []const u8 };

/// `cid branch <name>`: a draft line of work, always starting from main
/// (invariant 8), recording where it started.
fn branchCreate(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(BranchBody, arena, body) orelse return error.BadRequest;
    if (!release_mod.validName(req.name) or eql(req.name, "main"))
        return errorResponse(arena, .bad_request, "that is not a branch name (letters, digits, dot, dash, underscore, starting with a letter or digit; not 'main')", "Pick a name like cleanup and run 'cid branch' again.");

    const existing = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM refs WHERE dataset_id = $1::uuid AND name = $2", .{ ds.id, req.name }) catch return error.Db;
    if (existing != null)
        return errorResponse(arena, .conflict, "that name is taken", "Run 'cid checkout' to work on it, or pick another name.");

    const main_head = (deps.db.rawOne([]const u8, scope, "SELECT commit_id::text FROM refs WHERE dataset_id = $1::uuid AND name = 'main' AND kind = 'branch'", .{ds.id}) catch return error.Db) orelse
        return errorResponse(arena, .unprocessable_entity, "main has no commits yet", "Run 'cid push' first, then 'cid branch' again.");

    _ = deps.db.exec(
        scope,
        "INSERT INTO refs (dataset_id, name, kind, commit_id, start_commit_id) " ++
            "VALUES ($1::uuid, $2, 'branch', $3::uuid, $3::uuid)",
        .{ ds.id, req.name, main_head },
    ) catch return error.Db;
    noteActivity(arena, deps, scope, caller, ds, "branch", req.name, null);
    return json(arena, .created, .{ .branch = req.name, .start = main_head });
}

fn branches(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset) HandleError!Response {
    const Entry = struct {
        pub const nilo_table = .projection;
        name: []const u8,
        commit: []const u8,
    };
    const list = deps.db.raw(Entry, scope, "SELECT name, commit_id::text AS commit FROM refs WHERE dataset_id = $1::uuid AND kind = 'branch' ORDER BY name", .{ds.id}) catch return error.Db;
    return json(arena, .ok, .{ .branches = list });
}

/// `resolve`: a person's decision for paths the merge listed as conflicts
/// — "main" keeps main's version, "branch" takes the branch's. A conflict
/// without one is still listed (invariant 9: nothing is decided silently).
const MergeBody = struct {
    name: []const u8,
    author: []const u8 = "user:unknown",
    resolve: []const struct { path: []const u8, take: []const u8 } = &.{},
};

/// `cid merge <name>` into main. Overlapping changes stop the merge and
/// are listed; nothing is resolved silently (invariant 9).
fn merge(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(MergeBody, arena, body) orelse return error.BadRequest;

    const BranchRef = struct {
        pub const nilo_table = .projection;
        commit_id: []const u8,
        start_commit_id: []const u8,
    };
    const branch_ref = deps.db.rawOne(BranchRef, scope, "SELECT commit_id::text AS commit_id, start_commit_id::text AS start_commit_id FROM refs " ++
        "WHERE dataset_id = $1::uuid AND name = $2 AND kind = 'branch'", .{ ds.id, req.name }) catch return error.Db;
    if (branch_ref == null or eql(req.name, "main"))
        return errorResponse(arena, .not_found, "no such branch", "Run 'cid branch <name>' to create one.");
    const branch_head = branch_ref.?.commit_id;
    const branch_start = branch_ref.?.start_commit_id;
    if (eql(branch_head, branch_start))
        return errorResponse(arena, .unprocessable_entity, "the branch has no commits of its own", "Push commits on the branch first, then merge.");

    const main_head = (deps.db.rawOne([]const u8, scope, "SELECT commit_id::text FROM refs WHERE dataset_id = $1::uuid AND name = 'main' AND kind = 'branch'", .{ds.id}) catch return error.Db) orelse return error.Db;

    // Only the paths the branch touched can differ from the base; the
    // three sides of each come from one query (core/version.zig).
    const Cutoff = struct {
        pub const nilo_table = .projection;
        branch: []const u8,
        start: []const u8,
        main: []const u8,
    };
    const cut = (deps.db.rawOne(Cutoff, scope, "SELECT (SELECT cutoff_rev::text FROM commits WHERE commit_id = $1::uuid) AS branch, " ++
        "(SELECT cutoff_rev::text FROM commits WHERE commit_id = $2::uuid) AS start, " ++
        "(SELECT cutoff_rev::text FROM commits WHERE commit_id = $3::uuid) AS main", .{ branch_head, branch_start, main_head }) catch return error.Db) orelse return error.Db;
    const touched = versions.branchPaths(deps.db, scope, ds.id, req.name, cut.branch, cut.start, cut.main) catch return error.Db;

    const BranchChange = union(enum) { add: struct { hash: []const u8, size: u64 }, delete };
    var branch_changes: std.StringArrayHashMapUnmanaged(BranchChange) = .empty;
    var conflicts: std.ArrayList([]const u8) = .empty;
    for (touched) |p| {
        if (optEql(p.theirs, p.base)) continue; // touched, but back where it started
        const main_changed = !optEql(p.ours, p.base);
        if (main_changed) {
            if (optEql(p.theirs, p.ours)) continue; // both sides made the same change
            const decided = for (req.resolve) |r| {
                if (eql(r.path, p.path)) break r.take;
            } else null;
            const take = decided orelse {
                try conflicts.append(arena, p.path);
                continue;
            };
            if (eql(take, "main")) continue; // main's version stays
            if (!eql(take, "branch")) return error.BadRequest;
        }
        try branch_changes.put(arena, p.path, if (p.theirs) |h|
            .{ .add = .{ .hash = h, .size = @intCast(p.theirs_size orelse 0) } }
        else
            .delete);
    }
    if (conflicts.items.len > 0)
        return json(arena, .conflict, .{ .conflicts = conflicts.items });
    if (branch_changes.count() == 0)
        return errorResponse(arena, .unprocessable_entity, "main already has everything from the branch", "Nothing to merge; run 'cid pull' to update your folder.");

    var tx = deps.db.begin(scope, .{}) catch return error.Db;
    defer tx.deinit();
    _ = tx.exec(
        scope,
        "SELECT pg_advisory_xact_lock(hashtextextended($1 || '/main', 0))",
        .{ds.id},
    ) catch return error.Db;

    if (try sealBroken(arena, &tx, scope, ds, main_head)) |res| return res;
    var rev_floor: ?[]const u8 = tx.rawOne([]const u8, scope, "SELECT cutoff_rev::text FROM commits WHERE commit_id = $1::uuid", .{main_head}) catch return error.Db;
    for (branch_changes.keys(), branch_changes.values()) |path, change| {
        rev_floor = switch (change) {
            .add => |a| try insertAddRevision(&tx, scope, deps.io, ds, "main", rev_floor, path, a.hash, a.size, req.author),
            .delete => try insertDeleteRevision(&tx, scope, ds, "main", rev_floor, path, req.author),
        };
    }
    const last_rev = rev_floor.?;

    const merge_id = Uuid.nextAfter(deps.io, Uuid.parse(main_head) catch null);
    const message = try std.fmt.allocPrint(arena, "Merge branch '{s}'", .{req.name});
    _ = tx.exec(
        scope,
        "INSERT INTO commits (commit_id, dataset_id, branch, parent_id, merge_parent_id, cutoff_rev, message, author, authored_at) " ++
            "VALUES ($1::uuid, $2::uuid, 'main', $3::uuid, $4::uuid, $5::uuid, $6, $7, now())",
        .{
            @as([]const u8, &merge_id.toString()),
            ds.id,
            main_head,
            branch_head,
            last_rev,
            message,
            req.author,
        },
    ) catch return error.Db;
    _ = tx.exec(
        scope,
        "UPDATE refs SET commit_id = $2::uuid WHERE dataset_id = $1::uuid AND name = 'main' AND kind = 'branch'",
        .{ ds.id, @as([]const u8, &merge_id.toString()) },
    ) catch return error.Db;
    tx.commit() catch return error.Db;

    queueVersion(deps, scope, ds, &merge_id.toString());
    noteActivity(arena, deps, scope, caller, ds, "merge", req.name, .{ .changes = branch_changes.count() });
    if (branch_changes.contains(card_mod.path)) cardFromFile(arena, deps, scope, caller, ds, actorOf(arena, deps, caller) catch "server-token");
    return json(arena, .ok, .{ .merge_commit = &merge_id.toString(), .changes = branch_changes.count() });
}

const RegisterItemsBody = struct {
    items: []const struct {
        hash: []const u8,
        size: u64,
        media_type: []const u8 = "application/octet-stream",
        width: ?u32 = null,
        height: ?u32 = null,
    },
};

/// The platform's item registration: after uploading through the
/// presigned URLs from check-hashes, this verifies each object is really
/// in storage with the right size, then records the items row (invariant
/// 2 keeps one enforcement point: bytes always enter through the server's
/// upload flow).
fn registerItems(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(RegisterItemsBody, arena, body) orelse return error.BadRequest;
    if (req.items.len > 1000) return error.BadRequest;
    var admitted: std.StringHashMapUnmanaged(void) = .empty;
    for (req.items) |item| {
        if (!validHashHex(item.hash)) return error.BadRequest;
        if (try isPurged(deps.db, scope, item.hash))
            return errorResponse(arena, .unprocessable_entity, "that content was purged and cannot come back", "Remove or replace the file, then register again.");
        if (!admitted.contains(item.hash)) switch (try admit(arena, deps, scope, ds, item.hash, item.size)) {
            .admitted => try admitted.put(arena, item.hash, {}),
            .missing => return errorResponse(arena, .unprocessable_entity, "an item is missing from storage", "Upload it through the check-hashes URLs first, then register again."),
            .mismatch => return errorResponse(arena, .unprocessable_entity, "an uploaded item does not match its hash or size", "Re-upload the file, then register again."),
        };
        const meta = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{
            .width = item.width,
            .height = item.height,
        }, .{ .emit_null_optional_fields = false })});
        _ = deps.db.exec(
            scope,
            "INSERT INTO items (item_hash, size_bytes, media_type, meta) VALUES (decode($1, 'hex'), $2::bigint, $3, $4::jsonb) " ++
                "ON CONFLICT (item_hash) DO UPDATE SET meta = items.meta || excluded.meta, touched_at = now()",
            .{ item.hash, @as(i64, @intCast(item.size)), item.media_type, meta },
        ) catch return error.Db;
        if ((deps.db.rawOne(i64, scope, collected_sql, .{item.hash}) catch return error.Db) != null) return error.Collected;
        _ = deps.db.exec(scope, held_sql, .{ ds.id, item.hash }) catch return error.Db;
        try enqueuePreview(deps.db, scope, item.hash);
    }
    return json(arena, .ok, .{ .registered = req.items.len });
}

const PolicyBody = struct {
    version: []const u8,
    body: std.json.Value,
};

/// Annotated datasets: the platform records each labelling-policy version
/// here; annotation revisions reference it by name. Versions never change
/// once written (the policy a box was made under is history).
fn policyCreate(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(PolicyBody, arena, body) orelse return error.BadRequest;
    if (req.version.len == 0 or req.version.len > 100) return error.BadRequest;
    const existing = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM policy_versions WHERE dataset_id = $1::uuid AND version = $2", .{ ds.id, req.version }) catch return error.Db;
    if (existing != null)
        return errorResponse(arena, .conflict, "that policy version already exists and never changes", "Record a new version instead.");
    const body_json = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(req.body, .{})});
    _ = deps.db.exec(
        scope,
        "INSERT INTO policy_versions (dataset_id, version, body) VALUES ($1::uuid, $2, $3::jsonb)",
        .{ ds.id, req.version, body_json },
    ) catch return error.Db;
    return json(arena, .created, .{ .version = req.version });
}

/// The dataset card: the human-written fields (an object of text). Each
/// release keeps a snapshot (`refs.card`), so editing never changes what
/// an earlier release renders.
fn cardGet(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset) HandleError!Response {
    const body = deps.db.rawOne([]const u8, scope, "SELECT body::text FROM dataset_cards WHERE dataset_id = $1::uuid", .{ds.id}) catch return error.Db;
    return json(arena, .ok, .{ .card = if (body) |b| jsonValue(arena, b) else null });
}

const card_max_bytes = 64 * 1024;

/// The hash of main's `CARD.md`, when main has one.
fn cardFileHash(deps: *Deps, scope: anytype, ds: Dataset) HandleError!?[]const u8 {
    const Row = struct {
        pub const nilo_table = .projection;
        op: []const u8,
        hash: ?[]const u8,
    };
    const row = deps.db.rawOne(Row, scope, "SELECT op, encode(item_hash, 'hex') AS hash FROM item_revisions " ++
        "WHERE dataset_id = $1::uuid AND branch = 'main' AND path = $2 ORDER BY rev_id DESC LIMIT 1", .{ ds.id, card_mod.path }) catch return error.Db;
    const r = row orelse return null;
    if (eql(r.op, "delete")) return null;
    return r.hash;
}

/// Main's `CARD.md` changed (a push or a merge recorded it): it becomes the
/// card, written by whoever committed it. A file that is not a card (too
/// large, nothing in it) leaves the card as it was and says so in the log;
/// so does a removed one. Never fails what recorded it: the commit stands.
fn cardFromFile(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, author: []const u8) void {
    const hash = (cardFileHash(deps, scope, ds) catch return) orelse return;
    const key = itemKey(arena, hash) catch return;
    const bytes = deps.s3.getHead(scope, key, card_mod.max_bytes + 1) catch return;
    const fields = card_mod.parse(arena, bytes) catch {
        std.log.warn("{s}: CARD.md is over 64 KB; the card stays as it was", .{ds.name});
        return;
    };
    if (fields.len == 0) return;
    const text = card_mod.toJson(arena, fields) catch return;
    _ = deps.db.exec(scope, "INSERT INTO dataset_cards (dataset_id, body, updated_by) VALUES ($1::uuid, $2::jsonb, $3) " ++
        "ON CONFLICT (dataset_id) DO UPDATE SET body = excluded.body, updated_by = excluded.updated_by, updated_at = now()", .{ ds.id, text, author }) catch return;
    noteActivity(arena, deps, scope, caller, ds, "card-edit", card_mod.path, null);
}

/// Owners only (invariant 17): the route needs the maintain level. A
/// dataset with a `CARD.md` on main takes its card from that file alone.
fn cardPut(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, body: []const u8) HandleError!Response {
    if ((try cardFileHash(deps, scope, ds)) != null)
        return errorResponse(arena, .conflict, "this dataset's card is its CARD.md", "Edit CARD.md, then 'cid commit' and 'cid push' it to main.");
    if (body.len > card_max_bytes)
        return errorResponse(arena, .payload_too_large, "a card is at most 64 KB", "Shorten the card, then save it again.");
    const Body = struct { card: std.json.Value };
    const req = parseBody(Body, arena, body) orelse return error.BadRequest;
    if (req.card != .object) return error.BadRequest;
    var it = req.card.object.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.len == 0 or e.key_ptr.len > 64 or e.value_ptr.* != .string)
            return errorResponse(arena, .bad_request, "a card is fields of text: names up to 64 characters, text values", "Fix the card, then save it again.");
    }
    const text = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(req.card, .{})});
    const actor = actorOf(arena, deps, caller) catch "server-token";
    _ = deps.db.exec(scope, "INSERT INTO dataset_cards (dataset_id, body, updated_by) VALUES ($1::uuid, $2::jsonb, $3) " ++
        "ON CONFLICT (dataset_id) DO UPDATE SET body = excluded.body, updated_by = excluded.updated_by, updated_at = now()", .{ ds.id, text, actor }) catch return error.Db;
    noteActivity(arena, deps, scope, caller, ds, "card-edit", null, null);
    return json(arena, .ok, .{ .card = req.card });
}

fn policies(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset) HandleError!Response {
    const Row = struct {
        pub const nilo_table = .projection;
        version: []const u8,
        body: []const u8,
    };
    const rows = deps.db.raw(Row, scope, "SELECT version, body::text AS body FROM policy_versions WHERE dataset_id = $1::uuid ORDER BY created_at", .{ds.id}) catch return error.Db;
    const Entry = struct { version: []const u8, body: ?std.json.Value };
    const list = try arena.alloc(Entry, rows.len);
    for (list, rows) |*e, row| {
        e.* = .{ .version = row.version, .body = jsonValue(arena, row.body) };
    }
    return json(arena, .ok, .{ .policies = list });
}

const ServerCommitBody = struct {
    branch: []const u8 = "main",
    message: []const u8,
    author: []const u8,
};

/// The annotation platform's commit: it has already INSERTed revisions
/// (items and annotations) with the cid_writer role under the shared
/// write lock; this seals them — "all changes up to here" — under the
/// exclusive lock, so no in-flight write can land beneath the cutoff
/// (invariant 3).
fn serverCommit(arena: std.mem.Allocator, deps: *Deps, scope: anytype, caller: Caller, ds: Dataset, body: []const u8) HandleError!Response {
    const req = parseBody(ServerCommitBody, arena, body) orelse return error.BadRequest;
    if (req.message.len == 0 or req.author.len == 0) return error.BadRequest;

    var tx = deps.db.begin(scope, .{}) catch return error.Db;
    defer tx.deinit();
    _ = tx.exec(
        scope,
        "SELECT pg_advisory_xact_lock(hashtextextended($1 || '/' || $2, 0))",
        .{ ds.id, req.branch },
    ) catch return error.Db;

    const parent = tx.rawOne([]const u8, scope, "SELECT commit_id::text FROM refs WHERE dataset_id = $1::uuid AND name = $2 AND kind = 'branch'", .{ ds.id, req.branch }) catch return error.Db;
    if (try sealBroken(arena, &tx, scope, ds, parent)) |res| return res;
    const parent_cutoff: ?[]const u8 = blk: {
        const p = parent orelse break :blk null;
        break :blk tx.rawOne([]const u8, scope, "SELECT cutoff_rev::text FROM commits WHERE commit_id = $1::uuid", .{p}) catch return error.Db;
    };

    // The cutoff: the newest revision on this branch, item or annotation.
    // The database mints each row's id and time from one clock, microseconds
    // apart, so the newest id is among the rows written in the last second
    // before the newest time: two index lookups, however much was written
    // since the parent (a pipeline stage can be millions of rows).
    const floor = parent_cutoff orelse "00000000-0000-0000-0000-000000000000";
    const newer = "rev_id > $3::uuid AND ts >= cid_rev_time($3::uuid) - interval '1 second'";
    // max() answers one row, NULL when nothing is new.
    const latest: ?[]const u8 = (tx.rawOne(?[]const u8, scope, "SELECT max(t)::text FROM (" ++
        "  (SELECT ts AS t FROM item_revisions WHERE dataset_id = $1::uuid AND branch = $2 AND " ++ newer ++ " ORDER BY ts DESC LIMIT 1) " ++
        "  UNION ALL " ++
        "  (SELECT ts FROM annotation_revisions WHERE dataset_id = $1::uuid AND branch = $2 AND " ++ newer ++ " ORDER BY ts DESC LIMIT 1)) x", .{ ds.id, req.branch, floor }) catch return error.Db) orelse null;
    // A separate statement, so the time bound is a constant the planner
    // can take the time index with (passed in one query, it walks the
    // dataset's whole path index instead: 730 ms against 8 at 10M rows).
    const cutoff: ?[]const u8 = if (latest) |t| tx.rawOne([]const u8, scope, "SELECT rev_id::text FROM (" ++
        "  SELECT rev_id FROM item_revisions WHERE dataset_id = $1::uuid AND branch = $2 AND rev_id > $3::uuid AND ts >= $4::timestamptz - interval '1 second' " ++
        "  UNION ALL " ++
        "  SELECT rev_id FROM annotation_revisions WHERE dataset_id = $1::uuid AND branch = $2 AND rev_id > $3::uuid AND ts >= $4::timestamptz - interval '1 second') u " ++
        "ORDER BY rev_id DESC LIMIT 1", .{ ds.id, req.branch, floor, t }) catch return error.Db else null;
    if (cutoff == null) {
        return errorResponse(arena, .unprocessable_entity, "nothing new to commit on this branch", "Write revisions first, then commit again.");
    }

    const commit_id = Uuid.nextAfter(deps.io, if (parent) |p| (Uuid.parse(p) catch null) else null);
    _ = tx.exec(
        scope,
        "INSERT INTO commits (commit_id, dataset_id, branch, parent_id, cutoff_rev, message, author, authored_at) " ++
            "VALUES ($1::uuid, $2::uuid, $3, $4::uuid, $5::uuid, $6, $7, now())",
        .{ @as([]const u8, &commit_id.toString()), ds.id, req.branch, parent, cutoff.?, req.message, req.author },
    ) catch return error.Db;
    _ = tx.exec(
        scope,
        "INSERT INTO refs (dataset_id, name, kind, commit_id) VALUES ($1::uuid, $2, 'branch', $3::uuid) " ++
            "ON CONFLICT (dataset_id, name) DO UPDATE SET commit_id = excluded.commit_id",
        .{ ds.id, req.branch, @as([]const u8, &commit_id.toString()) },
    ) catch return error.Db;
    tx.commit() catch return error.Db;

    queueVersion(deps, scope, ds, &commit_id.toString());
    noteActivity(arena, deps, scope, caller, ds, "commit", req.message, null);
    return json(arena, .created, .{ .commit = &commit_id.toString() });
}

/// One queue row per content hash, ever (ON CONFLICT DO NOTHING): the
/// structural guarantee that preview work scales with ingested content
/// and never with dashboard traffic. No request path builds previews.
/// `q` is the Db, or the enclosing transaction.
fn enqueuePreview(q: anytype, scope: anytype, hash: []const u8) HandleError!void {
    _ = q.exec(
        scope,
        "INSERT INTO previews (item_hash) VALUES (decode($1, 'hex')) ON CONFLICT (item_hash) DO NOTHING",
        .{hash},
    ) catch return error.Db;
}

/// One piece of a large upload, numbered from 1 (zero-padded, so a listing
/// of a file's pieces is in order).
pub fn pieceKey(arena: std.mem.Allocator, dataset_id: []const u8, hash: []const u8, n: u32) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "uploads/{s}/{s}.part-{d:0>6}", .{ dataset_id, hash, n });
}

/// Which of a file's `count` pieces are staged already: one listing (a page
/// per 1,000 pieces), not a request per piece.
fn stagedPieces(arena: std.mem.Allocator, deps: *Deps, scope: anytype, dataset_id: []const u8, hash: []const u8, count: u32) HandleError![]bool {
    const have = try arena.alloc(bool, count);
    @memset(have, false);
    const prefix = try std.fmt.allocPrint(arena, "uploads/{s}/{s}.part-", .{ dataset_id, hash });
    var cursor: ?[]const u8 = null;
    while (true) {
        const page = deps.s3.list(scope, prefix, cursor) catch return error.Storage;
        for (page.objects) |object| {
            const n = std.fmt.parseInt(u32, object.key.view()[prefix.len..], 10) catch continue;
            if (n >= 1 and n <= count) have[n - 1] = true;
        }
        cursor = if (page.next) |next| try arena.dupe(u8, next.view()) else return have;
    }
}

/// Where a dataset's uploads land before the server verifies them.
pub fn stagedKey(arena: std.mem.Allocator, dataset_id: []const u8, hash: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "uploads/{s}/{s}", .{ dataset_id, hash });
}

/// The hash is this dataset's already and its bytes are stored. Only then
/// is "the server has it" said (invariant 12): content held only by other
/// datasets must be uploaded again — proof of possession — so a hash
/// learned elsewhere opens nothing.
/// Records that this dataset holds these (admitted) bytes.
const held_sql = "INSERT INTO dataset_hashes (dataset_id, item_hash) VALUES ($1::uuid, decode($2, 'hex')) ON CONFLICT DO NOTHING";

fn heldHere(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, hash: []const u8) HandleError!bool {
    const here = deps.db.rawOne(i64, scope, "SELECT 1::bigint FROM dataset_hashes WHERE dataset_id = $1::uuid AND item_hash = decode($2, 'hex')", .{ ds.id, hash }) catch return error.Db;
    if (here == null) return false;
    const collected = deps.db.rawOne(i64, scope, collected_sql, .{hash}) catch return error.Db;
    if (collected != null) return false;
    return bytesStored(arena, deps, scope, hash);
}

/// Whether the store has the item's bytes at its key.
fn bytesStored(arena: std.mem.Allocator, deps: *Deps, scope: anytype, hash: []const u8) HandleError!bool {
    return (deps.s3.headObject(scope, itemKey(arena, hash) catch return error.OutOfMemory) catch return error.Storage) != null;
}

/// What the database says of one pushed content, before storage is asked.
const Known = struct {
    pub const nilo_table = .projection;
    /// Purged: it can never come back (invariant 19).
    purged: bool,
    /// This dataset holds it, and cleanup has not collected it
    /// (invariant 12: another dataset's holding it opens nothing).
    held: bool,
};

/// `Known` for every hash, in their order, a batch a query.
fn knownContents(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, hashes: []const []const u8) HandleError![]const Known {
    const out = try arena.alloc(Known, hashes.len);
    var at: usize = 0;
    while (at < hashes.len) {
        const batch = hashes[at..@min(hashes.len, at + record_batch)];
        const rows = deps.db.raw(Known, scope, "SELECT " ++
            "EXISTS (SELECT 1 FROM purged_items p WHERE p.item_hash = decode(t.h, 'hex')) AS purged, " ++
            "(EXISTS (SELECT 1 FROM dataset_hashes d WHERE d.dataset_id = $1::uuid AND d.item_hash = decode(t.h, 'hex')) " ++
            " AND NOT EXISTS (SELECT 1 FROM collected_items c WHERE c.item_hash = decode(t.h, 'hex'))) AS held " ++
            "FROM unnest($2::text[]) WITH ORDINALITY AS t(h, n) ORDER BY t.n", .{ ds.id, batch }) catch return error.Db;
        if (rows.len != batch.len) return error.Db;
        @memcpy(out[at..][0..batch.len], rows);
        at += batch.len;
    }
    return out;
}

const Admit = enum { admitted, missing, mismatch };

const PushCheck = enum { admitted, purged, missing, mismatch };

/// One pushed content's check (purged? held here, or uploaded and
/// hashed?) on a task of its own, with a scope of its own. A database or
/// storage error leaves its outcome empty: the request asks again.
const AdmitJob = struct {
    deps: *Deps,
    ds: Dataset,
    hashes: []const []const u8,
    sizes: []const ?u64,
    known: []const Known,
    outcomes: []?PushCheck,

    pub fn run(self: *const AdmitJob, arena: std.mem.Allocator, i: usize) void {
        var scope = dbx.Run.init(arena);
        const hash = self.hashes[i];
        if (self.known[i].purged) {
            self.outcomes[i] = .purged;
            return;
        }
        // Held already, and the bytes still there: nothing to land.
        if (self.known[i].held and (bytesStored(arena, self.deps, &scope, hash) catch return)) {
            self.outcomes[i] = .admitted;
            return;
        }
        self.outcomes[i] = switch (land(arena, self.deps, &scope, self.ds, hash, self.sizes[i]) catch return) {
            .admitted => .admitted,
            .missing => .missing,
            .mismatch => .mismatch,
        };
    }
};

/// An upload's staged pieces, read in order as one stream through the
/// content hash, a ranged read at a time. Its last read fails unless the
/// bytes are the ones claimed (the hash, and the size when one is), so
/// whatever is written from it is sealed only when they are.
fn Staged(comptime Scope: type) type {
    return struct {
        const Self = @This();

        s3: *blob.Client,
        scope: Scope,
        pieces: []const []const u8,
        sizes: []const u64,
        hash: []const u8,
        hasher: content_hash.Hasher,
        piece: usize = 0,
        offset: u64 = 0,
        outcome: enum { reading, verified, mismatch, failed } = .reading,
        /// What the hash is fed through: the store's read needs room to
        /// write into (with none it never moves).
        hash_buf: [64 * 1024]u8 = undefined,
        reader: std.Io.Reader,

        fn init(s3: *blob.Client, scope: Scope, pieces: []const []const u8, sizes: []const u64, hash: []const u8) Self {
            return .{
                .s3 = s3,
                .scope = scope,
                .pieces = pieces,
                .sizes = sizes,
                .hash = hash,
                .hasher = content_hash.init(),
                .reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },
            };
        }

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Self = @alignCast(@fieldParentPtr("reader", r));
            while (self.piece < self.pieces.len and self.offset == self.sizes[self.piece]) {
                self.piece += 1;
                self.offset = 0;
            }
            if (self.piece == self.pieces.len) {
                if (self.outcome == .reading)
                    self.outcome = if (eql(&content_hash.hexOf(&self.hasher), self.hash)) .verified else .mismatch;
                return if (self.outcome == .verified) error.EndOfStream else error.ReadFailed;
            }
            const n: u64 = limit.minInt64(@min(self.sizes[self.piece] - self.offset, staged_read_bytes));
            if (n == 0) return 0;
            // Through the hash into `w`.
            var hashing = w.hashed(self.hasher, &self.hash_buf);
            const wrote = self.s3.streamRangeTo(self.scope, self.pieces[self.piece], self.offset, self.offset + n - 1, &hashing.writer) catch {
                self.outcome = .failed;
                return error.ReadFailed;
            };
            hashing.writer.flush() catch return error.WriteFailed;
            self.hasher = hashing.hasher;
            if (wrote != n) {
                self.outcome = .failed;
                return error.ReadFailed;
            }
            self.offset += n;
            return @intCast(n);
        }
    };
}

/// How long to wait before each further try at landing a file whose read
/// or write the store failed.
const landing_waits_ms = [_]u32{ 2_000, 5_000, 15_000 };

/// One ranged read of a staged piece, at most: also the memory an upload's
/// landing holds, per file being admitted (eight at a time).
const staged_read_bytes = 16 * 1024 * 1024;

/// Files under this are landed whole, in a buffer their own size (S3's
/// smallest multipart part is 5 MiB).
const small_landing_bytes = 5 * 1024 * 1024;

/// Large files landing at once, server-wide, each with a part's buffer
/// (`staged_read_bytes`): 4 holds them to 64 MB.
pub const landings_at_once = 4;

/// Small files landing at once, server-wide, each in a buffer its own size
/// (under `small_landing_bytes`): 32 holds them to 160 MB, and small files
/// land in milliseconds, so a push of many waits little.
pub const small_landings_at_once = 32;

/// Admits an item's bytes (invariant 2): held here already, or uploaded to
/// this dataset's staging area — then streamed through the content hash,
/// and only if they match (and the size, when one is claimed) stored
/// under the item's key, if absent. The staged copy goes once there is a
/// verdict, admitted or not; while the store is failing it stays, so
/// running the push again sends nothing twice.
fn admit(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, hash: []const u8, size: ?u64) HandleError!Admit {
    if (try heldHere(arena, deps, scope, ds, hash)) return .admitted;
    return land(arena, deps, scope, ds, hash, size);
}

/// The second half of `admit`: a content this dataset does not hold (or
/// whose bytes are gone), from its staged upload into place.
fn land(arena: std.mem.Allocator, deps: *Deps, scope: anytype, ds: Dataset, hash: []const u8, size: ?u64) HandleError!Admit {
    const staged = try stagedKey(arena, ds.id, hash);
    // Whole, or in pieces when the file is larger than one (and was not
    // sent whole): the pieces stream through the hash in order, as one.
    // A file no larger than a piece always comes whole: no need to ask.
    const small = size == null or size.? <= deps.piece_bytes;
    const whole = small or (deps.s3.headObject(scope, staged) catch return error.Storage) != null;
    const count: u32 = if (whole) 1 else @intCast((size.? + deps.piece_bytes - 1) / deps.piece_bytes);
    const pieces = try arena.alloc([]const u8, count);
    if (count == 1) pieces[0] = staged else for (pieces, 1..) |*key, n| key.* = try pieceKey(arena, ds.id, hash, @intCast(n));
    var verdict = false;
    defer if (verdict) for (pieces) |key| deps.s3.deleteObject(scope, key) catch {};

    const sizes = try arena.alloc(u64, count);
    var got: u64 = 0;
    for (pieces, sizes) |key, *len| {
        len.* = (deps.s3.headObject(scope, key) catch return error.Storage) orelse return .missing;
        got += len.*;
    }
    if (size != null and size.? != got) {
        verdict = true;
        return .mismatch;
    }

    // Read once (invariant 2), through BLAKE3, and written as it is read
    // into the item's key: a multipart upload the store keeps out of
    // sight until it is completed, which happens only if the hash
    // matched. One read and one write, in memory a part at a time, never
    // on the server's disk. A copy inside the store looked cheaper and
    // was not: SeaweedFS copies by rewriting, at a quarter of the speed
    // it takes a write (1 GB: 34-48 s against 0.7 s to read and about
    // 8 s to write, 2026-11-26).
    // Stored only if absent, never overwritten (invariant 2), except bytes
    // that cannot be these: a stored object of another size is damage, and
    // the verified upload repairs it. Already there: read for the hash alone.
    const key = itemKey(arena, hash) catch return error.OutOfMemory;
    // A store that fails part-way is asked again, a little later each
    // time: a busy or briefly absent share (a NAS under a large import)
    // stalls its storage process for a second or two, and one stall must
    // not fail a push of a thousand files. A failed try leaves nothing at
    // the key (the upload is aborted), so trying again is safe.
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        const stored = deps.s3.headObject(scope, key) catch return error.Storage;
        var source = Staged(@TypeOf(scope)).init(deps.s3, scope, pieces, sizes, hash);
        var put_failed = false;
        if (stored != null and stored.? == got) {
            var sink: std.Io.Writer.Discarding = .init(&.{});
            _ = source.reader.streamRemaining(&sink.writer) catch {};
        } else if (got < small_landing_bytes) {
            // A small file is read whole, in a buffer of its own size, and
            // put only once its hash is checked. A multipart upload's part
            // buffer is 16 MB whatever the file: four people pushing 4 KB
            // files, eight a push at once, took the server to 600 MB.
            // A few at a time server-wide, as large ones are: at 5 MiB each,
            // twenty-five pushes eight files at a time would hold 1 GB.
            if (deps.small_landing_gate) |gate| gate.enter() catch return error.Storage; // the push went away
            defer if (deps.small_landing_gate) |gate| gate.leave();
            // From the allocator that gives it back at once: the job's arena
            // would keep every file of the push until the push is done.
            const buf = try deps.gpa.alloc(u8, @intCast(got + 1));
            defer deps.gpa.free(buf);
            const n = source.reader.readSliceShort(buf) catch 0;
            if (source.outcome == .verified and n == got)
                deps.s3.putObject(scope, key, buf[0..n]) catch {
                    put_failed = true;
                };
        } else {
            // A large one goes up in parts, a few at a time server-wide:
            // each holds a part's buffer for as long as it lands.
            if (deps.landing_gate) |gate| gate.enter() catch return error.Storage; // the push went away
            defer if (deps.landing_gate) |gate| gate.leave();
            // Parts large enough that S3's 10,000 hold the file.
            const part: usize = @intCast(@max(staged_read_bytes, got / 9_000 + 1));
            deps.s3.putFrom(scope, key, &source.reader, part) catch {
                put_failed = true;
            };
        }
        switch (source.outcome) {
            .mismatch => {
                verdict = true;
                return .mismatch;
            },
            .verified => if (!put_failed) break,
            .failed, .reading => {},
        }
        if (tries == deps.landing_waits_ms.len) {
            // The staged bytes themselves would not read back, every try:
            // the store lists them but lost them (a share gone in the
            // middle of the push took the volume they were on). They are
            // dropped, so the client's next check finds them missing and
            // sends them again; nothing else would ever finish this push.
            if (source.outcome == .failed) {
                std.log.scoped(.push).warn("the upload of {s} would not read back from the store; dropped, to be sent again", .{hash[0..12]});
                for (pieces) |k| deps.s3.deleteObject(scope, k) catch {};
                return .missing;
            }
            return error.Storage;
        }
        std.log.scoped(.push).warn("the store failed while landing {s}; trying again in {d} s", .{ hash[0..12], deps.landing_waits_ms[tries] / 1000 });
        std.Io.sleep(deps.io, .fromMilliseconds(deps.landing_waits_ms[tries]), .awake) catch {};
    }
    verdict = true;
    // Verified bytes are back in storage: whatever cleanup took returns.
    _ = deps.db.exec(scope, "DELETE FROM collected_items WHERE item_hash = decode($1, 'hex')", .{hash}) catch return error.Db;
    return .admitted;
}

const collected_sql = "SELECT 1::bigint FROM collected_items WHERE item_hash = decode($1, 'hex')";

fn isPurged(db: *dbx.sql.Db, scope: anytype, hash: []const u8) HandleError!bool {
    const row = db.rawOne(i64, scope, "SELECT 1::bigint FROM purged_items WHERE item_hash = decode($1, 'hex')", .{hash}) catch return error.Db;
    return row != null;
}

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

/// Storage layout: items/blake3/<aa>/<bb>/<hex>.
pub fn itemKey(arena: std.mem.Allocator, hash_hex: []const u8) ![]const u8 {
    return content_hash.itemKey(arena, hash_hex);
}

pub fn validHashHex(hash: []const u8) bool {
    if (hash.len != 64) return false;
    for (hash) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn parseBody(T: type, arena: std.mem.Allocator, body: []const u8) ?T {
    return std.json.parseFromSliceLeaky(T, arena, body, .{ .ignore_unknown_fields = true }) catch null;
}

fn json(arena: std.mem.Allocator, status: std.http.Status, value: anytype) HandleError!Response {
    const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(value, .{})});
    return .{ .status = status, .body = body };
}

fn errorResponse(arena: std.mem.Allocator, status: std.http.Status, what: []const u8, next: []const u8) Response {
    const body = std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .@"error" = what, .next = next }, .{})}) catch
        "{\"error\":\"out of memory\"}";
    return .{ .status = status, .body = body };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "route parsing finds names with slashes and actions with arguments" {
    const r = parseDatasetRoute("/v0/datasets/org/datasets/calls/-/version/0192-abc?x=1").?;
    try std.testing.expectEqualStrings("org/datasets/calls", r.name);
    try std.testing.expectEqualStrings("version/0192-abc", r.action);
    try std.testing.expectEqualStrings("x=1", r.query);
    try std.testing.expectEqualStrings("1", r.queryParam("x").?);
    try std.testing.expect(parseDatasetRoute("/v0/other") == null);
    try std.testing.expect(parseDatasetRoute("/v0/datasets/no-action") == null);
}

test "token comparison is exact" {
    try std.testing.expect(tokenOk("secret", "Bearer secret"));
    try std.testing.expect(!tokenOk("secret", "Bearer secret2"));
    try std.testing.expect(!tokenOk("secret", "Bearer secre"));
    try std.testing.expect(!tokenOk("secret", "secret"));
    try std.testing.expect(!tokenOk("secret", null));
}

test "hash and key helpers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const h = "ab" ++ (repeat("cd", 31));
    try std.testing.expect(validHashHex(h));
    try std.testing.expect(!validHashHex("xyz"));
    try std.testing.expectEqualStrings(
        "items/blake3/ab/cd/" ++ h,
        try itemKey(arena_state.allocator(), h),
    );
}
