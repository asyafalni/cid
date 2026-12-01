//! HTTP front of the API, on Nilo (pinned commit; CLAUDE.md, Zig
//! conventions): two catch-all routes per method keep api.handle the one
//! dispatcher, so the framework owns connections and parsing while the
//! API surface stays HTTP-free and directly testable. TLS remains the
//! reverse proxy's job (docs/access.md).

const std = @import("std");
const nilo = @import("nilo_http");
const api = @import("api.zig");
const hf = @import("hf.zig");
const mcp = @import("mcp.zig");
const version = @import("../cli/version.zig");
const duck = @import("../store/duck.zig");
const browse = @import("browse/browse.zig");
const fetch = @import("nilo_fetch");
const signin = @import("signin.zig");
const blob = @import("../store/blob.zig");
const assets = @import("web_assets");

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    port: u16,
    /// Seals dashboard sessions; exactly 32 bytes (nilo's rule).
    session_secret: []const u8,
    /// "Sign in with GitLab" or "with GitHub", when configured.
    signin: ?signin.Config = null,
};

const max_body = 64 * 1024 * 1024;

pub fn serve(gpa: std.mem.Allocator, deps: *api.Deps, options: Options) !void {
    var app = nilo.App.init(gpa);
    defer app.deinit();
    // Versions are prepared ahead of their first visitor, in the background.
    try app.spawn(prepareVersions, .{deps});

    // Served by nilo now: long DuckDB calls go to its blocking pool.
    deps.offload = true;
    deps.gpa = gpa;

    // The server's one DuckDB database for browse queries: each takes
    // a connection, under one memory ceiling and two threads.
    var duck_arena = std.heap.ArenaAllocator.init(gpa);
    defer duck_arena.deinit();
    var shared: duck.Db = undefined;
    var browse_gate = nilo.Gate.open(browse.at_once);
    var landing_gate = nilo.Gate.open(api.landings_at_once);
    deps.landing_gate = &landing_gate;
    defer deps.landing_gate = null;
    var small_landing_gate = nilo.Gate.open(api.small_landings_at_once);
    deps.small_landing_gate = &small_landing_gate;
    defer deps.small_landing_gate = null;
    {
        const io = deps.io;
        const cwd = std.Io.Dir.cwd();
        const da = duck_arena.allocator();
        cwd.createDirPath(io, deps.browse_dir) catch return error.BrowseDirUnusable;
        cwd.createDirPath(io, deps.work_dir) catch return error.WorkDirUnusable;
        deps.browse_dir = cwd.realPathFileAlloc(io, deps.browse_dir, da) catch return error.BrowseDirUnusable;
        deps.work_dir = cwd.realPathFileAlloc(io, deps.work_dir, da) catch return error.WorkDirUnusable;
        shared = try duck.Db.open(da, .{ .allowed_dir = deps.browse_dir, .threads = browse.query_threads });
        deps.duck = &shared;
        deps.browse_gate = &browse_gate;
    }
    defer {
        deps.duck = null;
        deps.browse_gate = null;
        shared.close();
    }

    // The Db, the S3 Store and its Bucket are nilo Services: provided
    // here, started by listen() on the server's own loop, shared by
    // every worker thread.
    try app.provide(deps.db);
    try app.provide(&deps.s3.store);
    try app.provide(&deps.s3.items);
    if (deps.s3.public) |signer| try app.provide(signer);
    try app.provide(deps);
    // One outbound client for the whole server (nilo_fetch): the host's
    // OAuth calls ride it, under a deadline, never blocking a thread.
    var client: fetch.Client = .init(gpa, .{});
    defer client.deinit();
    try app.provide(&client);
    if (options.signin) |*cfg| {
        try app.provide(cfg);
        switch (cfg.kind) {
            .gitlab => {
                try app.get("/auth/gitlab", signin.start);
                try app.get("/auth/gitlab/callback", signin.callback);
            },
            .github => {
                try app.get("/auth/github", signin.start);
                try app.get("/auth/github/callback", signin.callback);
            },
        }
    }
    try app.post("/auth/signout", signin.signout);
    // Refuse to start without the 'cid' bucket, with the fix named,
    // instead of every upload failing later.
    try app.before(checkBucket, .{deps.s3});
    try app.get("/v0/ping", dispatch);
    try app.get("/v0/*", dispatch);
    try app.post("/v0/datasets", dispatch);
    try app.post("/v0/*", dispatch);
    try app.put("/v0/*", dispatch);
    try app.delete("/v0/*", dispatch);
    // The Hugging Face door (src/server/hf.zig): the Hub's routes, read
    // only, for HF_ENDPOINT=<this server>. HEAD is answered by the GET
    // routes. The dashboard has no page under /api or /datasets.
    try app.get("/api/*", hfDispatch);
    try app.post("/api/*", hfDispatch);
    try app.get("/datasets/*", hfDispatch);
    // The MCP door (src/server/mcp.zig): an agent's client reading
    // datasets, one JSON-RPC message a POST. It opens no stream, so a GET
    // is told so rather than handed the dashboard.
    try app.post("/mcp", mcpDispatch);
    try app.get("/mcp", mcpNoStream);
    // The dashboard, embedded at build time: /v0/* wins over these by
    // specificity, and every non-API path falls back to the app shell so
    // deep links (/d/org/datasets/x) open where they point.
    try app.get("/", serveIndex);
    try app.get("/*", serveAsset);

    std.log.info("cid server listening on {s}:{d}", .{ options.host, options.port });
    try app.listen(.{
        .session_secret = options.session_secret,
        .address = options.host,
        .port = options.port,
        .max_body = max_body,
    });
    std.log.info("requests and background work finished; closing", .{});
}

fn checkBucket(run: *nilo.Run, blobs: *blob.Client) !void {
    if (!blobs.bucketReady(run)) {
        std.log.err(
            "the 'cid' bucket does not exist on the S3 store. Create it (docker-compose.test.yml shows how), then run 'cid admin serve' again.",
            .{},
        );
        return error.NoBucket;
    }
}

fn serveIndex(c: *nilo.Ctx) !void {
    try sendAsset(c, "index.html");
}

fn serveAsset(deps: *api.Deps, c: *nilo.Ctx) !void {
    const path = c.path().view();
    // A model's file (`/{ns}/{name}/resolve/…`) is the Hugging Face
    // door's, at the root as on the Hub; dashboard pages start /d/.
    if (hf.isModelFile(path)) return hfDispatch(deps, c);
    const rel = if (path.len > 0 and path[0] == '/') path[1..] else path;
    // An embed page may be framed by the origins the server names; every
    // other page, never by another site.
    if (std.mem.startsWith(u8, path, "/embed/")) {
        if (deps.embed_csp) |csp| {
            c.setStaticHeader("Content-Security-Policy", csp) catch {};
            return sendIndex(c);
        }
    }
    noFraming(c);
    inline for (assets.files) |f| {
        if (std.mem.eql(u8, f.path, rel)) {
            // Hashed asset names never change content: cache hard.
            if (std.mem.startsWith(u8, rel, "assets/") or std.mem.startsWith(u8, rel, "fonts/"))
                c.setStaticHeader("Cache-Control", "public, max-age=31536000, immutable") catch {};
            try c.send(200, f.mime, f.bytes);
            return;
        }
    }
    // Not a file: it is a route of the app shell.
    try sendAsset(c, "index.html");
}

/// The dashboard is never framed by another site: a framed page could be
/// clicked through by a page laid over it (clickjacking), the Tokens and
/// SSH keys pages included. Both the CSP directive and the older header,
/// for browsers that know only one.
fn noFraming(c: *nilo.Ctx) void {
    c.setStaticHeader("Content-Security-Policy", "frame-ancestors 'self'") catch {};
    c.setStaticHeader("X-Frame-Options", "SAMEORIGIN") catch {};
}

/// The app shell, headers already set (an embed page's own).
fn sendIndex(c: *nilo.Ctx) !void {
    inline for (assets.files) |f| {
        if (std.mem.eql(u8, f.path, "index.html")) return c.send(200, f.mime, f.bytes);
    }
    try c.send(200, "text/plain; charset=utf-8", "The dashboard is not built into this binary.\n");
}

fn sendAsset(c: *nilo.Ctx, name: []const u8) !void {
    noFraming(c);
    inline for (assets.files) |f| {
        if (std.mem.eql(u8, f.path, name)) {
            try c.send(200, f.mime, f.bytes);
            return;
        }
    }
    try c.send(200, "text/plain; charset=utf-8", "The dashboard is not built into this binary. Run 'pnpm --dir web build', then 'zig build', and serve again.\n");
}

/// One door for every /v0 route: rebuild the target exactly as
/// api.handle has always read it (path plus query), hand over the raw
/// body and the authorization header, send back status and JSON.
fn dispatch(deps: *api.Deps, s: signin.Session, c: *nilo.Ctx) !void {
    const arena = c.arena();
    const qs = c.queryString();
    const target = if (qs.len() == 0)
        c.path().view()
    else
        try std.fmt.allocPrint(arena, "{s}?{s}", .{ c.path().view(), qs.view() });

    const auth: ?[]const u8 = if (c.header("authorization")) |h| h.view() else null;
    // POST and PUT carry a body (a card is written with PUT): it was read
    // for POST alone, so over real HTTP a card could never be saved.
    const body: []const u8 = if (c.method == .POST or c.method == .PUT) (try c.body()).view() else "";

    // The Ctx is the Scope every query runs under; the pool underneath
    // makes requests genuinely concurrent (the old single-connection
    // mutex is gone).
    // A session names its account; the access table decides the rest.
    const account: ?[]const u8 = if (s.get()) |signed|
        (if (signed.user != 0) if (deps.signin) |kind| try signin.accountOf(kind, signed.user, arena) else null else null)
    else
        null;
    const response = api.handleAs(arena, deps, c, @tagName(c.method), target, .{ .header = auth, .account = account }, body);
    try sendJson(c, @backingInt(response.status), response.body);
}

/// Answers smaller than this go as they are: a gzip header and its
/// trailer would cost more than they save.
const gzip_from = 1024;

/// Sends JSON the server built, gzipped when the client says it takes
/// gzip and the answer is large enough to gain. Only the server's own
/// JSON: item bytes never pass here (they go from the store, through a
/// presigned URL, hash-checked as they stream, and are never encoded). A
/// proxy that compresses (deploy/proxy/) sees the Content-Encoding and
/// leaves the answer alone; with no Accept-Encoding it goes plain.
/// The listing of a thousand datasets is 912 KB plain.
fn sendJson(c: *nilo.Ctx, status: u16, body: []const u8) !void {
    const accepts = if (c.header("accept-encoding")) |h| takesGzip(h.view()) else false;
    if (!accepts or body.len < gzip_from) return c.send(status, "application/json", body);
    const packed_body = gzip(c.arena(), body) catch return c.send(status, "application/json", body);
    c.setStaticHeader("Content-Encoding", "gzip") catch return c.send(status, "application/json", body);
    c.setStaticHeader("Vary", "Accept-Encoding") catch {};
    try c.send(status, "application/json", packed_body);
}

/// Whether an Accept-Encoding header lists gzip (not refused with q=0).
fn takesGzip(header: []const u8) bool {
    var it = std.mem.splitScalar(u8, header, ',');
    while (it.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        const name_end = std.mem.indexOfScalar(u8, part, ';') orelse part.len;
        const name = std.mem.trim(u8, part[0..name_end], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "gzip") and !std.mem.eql(u8, name, "*")) continue;
        const params = part[name_end..];
        // `gzip;q=0` refuses it; any other weight takes it.
        if (std.mem.indexOf(u8, params, "q=0")) |at| {
            const rest = params[at + 3 ..];
            if (rest.len == 0 or rest[0] != '.' or std.mem.trimEnd(u8, rest[1..], "0 \t").len == 0) return false;
        }
        return true;
    }
    return false;
}

/// A body gzipped into the request's arena, at the fastest level: on a
/// listing this is about a fifth of the size for a few milliseconds.
fn gzip(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(arena, body.len / 4 + 64);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var gz = try std.compress.flate.Compress.init(&out.writer, window, .gzip, .level_1);
    try gz.writer.writeAll(body);
    try gz.finish();
    return out.written();
}

test "gzip is taken when listed, refused at q=0" {
    try std.testing.expect(takesGzip("gzip, deflate, br, zstd"));
    try std.testing.expect(takesGzip("br;q=1.0, gzip;q=0.8"));
    try std.testing.expect(takesGzip("*"));
    try std.testing.expect(!takesGzip("identity"));
    try std.testing.expect(!takesGzip("gzip;q=0"));
    try std.testing.expect(!takesGzip("gzip;q=0.000"));
    try std.testing.expect(takesGzip("gzip;q=0.5"));
    try std.testing.expect(!takesGzip(""));
}

test "a gzipped body reads back as itself" {
    const repeat = @import("../util/repeat.zig").repeat;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry = "{\"name\":\"org/datasets/a\",\"kind\":\"files\"},";
    const body = "{\"datasets\":[" ++ repeat(entry, 200) ++ "{}]}";
    const packed_body = try gzip(arena, body);
    try std.testing.expect(packed_body.len < body.len / 4);
    var in: std.Io.Reader = .fixed(packed_body);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec: std.compress.flate.Decompress = .init(&in, .gzip, &window);
    const back = try dec.reader.allocRemaining(arena, .unlimited);
    try std.testing.expectEqualStrings(body, back);
}

/// The Hugging Face door: the same target, token and body as `dispatch`
/// reads, and an answer with headers and, for a file, its redirect.
fn hfDispatch(deps: *api.Deps, c: *nilo.Ctx) !void {
    const arena = c.arena();
    const qs = c.queryString();
    const target = if (qs.len() == 0)
        c.path().view()
    else
        try std.fmt.allocPrint(arena, "{s}?{s}", .{ c.path().view(), qs.view() });
    const auth: ?[]const u8 = if (c.header("authorization")) |h| h.view() else null;
    const body: []const u8 = if (c.method == .POST) (try c.body()).view() else "";
    // Where the client reached us, for the absolute next-page links of a
    // tree: the host it asked for, https when the proxy says so.
    const host = if (c.header("host")) |h| h.view() else "127.0.0.1";
    const proto = if (c.header("x-forwarded-proto")) |p| p.view() else "http";
    const base = try std.fmt.allocPrint(arena, "{s}://{s}", .{ if (std.mem.eql(u8, proto, "https")) "https" else "http", host });
    const method = if (c.method == .HEAD) "HEAD" else @tagName(c.method);
    const answer = hf.handle(arena, deps, c, method, target, .{ .header = auth }, body, base);
    for (answer.headers) |h| c.setHeader(h.name, h.value) catch {};
    if (answer.location) |url| return c.redirect(@backingInt(answer.status), url);
    try c.send(@backingInt(answer.status), answer.content_type, answer.body);
}

/// The MCP door. A token in the Authorization header and nothing else: a
/// dashboard session's cookie is never read here, so no page in a browser
/// can make this door act as the person signed in.
fn mcpDispatch(deps: *api.Deps, c: *nilo.Ctx) !void {
    const arena = c.arena();
    const auth: ?[]const u8 = if (c.header("authorization")) |h| h.view() else null;
    if (auth == null) {
        c.setStaticHeader("WWW-Authenticate", "Bearer") catch {};
        return c.send(401, "application/json", "{\"error\":\"this door needs a token\",\"next\":\"Make a personal token on the dashboard's Tokens page and send it as 'Authorization: Bearer <token>'.\"}");
    }
    const answer = mcp.handle(arena, deps, c, auth, (try c.body()).view(), version.text) catch |err| {
        std.log.warn("mcp: {t}", .{err});
        return c.send(500, "application/json", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"the server could not answer; call again\"}}");
    };
    try sendJson(c, @backingInt(answer.status), answer.body);
}

fn mcpNoStream(c: *nilo.Ctx) !void {
    c.setStaticHeader("Allow", "POST") catch {};
    try c.send(405, "application/json", "{\"error\":\"the MCP door answers POST only; it opens no stream\"}");
}

/// The background worker: every couple of seconds, prepares whatever
/// versions are queued (api.prepareNext), one at a time.
fn prepareVersions(deps: *api.Deps) void {
    // Said on the way out: a stop that never finishes is then plainly
    // waiting on a version being prepared, if this line is missing.
    defer std.log.info("version worker stopped", .{});
    while (true) {
        nilo.sleep(2_000) catch return; // the server is going
        while (true) {
            // Between jobs too: a job can spend the stop's one cancel and
            // carry on (a cancelled S3 call reads as a storage error), and
            // in spawned work a sleep refuses for as long as the server is
            // stopping (nilo ADR 028), so this is where the worker hears it.
            nilo.sleep(0) catch return;
            var run = nilo.Run.initIo(deps.gpa, deps.io);
            defer run.deinit();
            const more = api.prepareNext(run.arena(), deps, &run) catch |err| {
                std.log.warn("preparing a version: {t}", .{err});
                break;
            };
            if (!more) break;
        }
    }
}
