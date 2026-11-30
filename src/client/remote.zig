//! The client's view of a cid server: a typed API over a pluggable
//! transport. The real CLI speaks HTTP; integration tests plug the server's
//! handlers in directly, so sync logic is tested without sockets.
//! File bytes never ride the API: uploads and downloads go straight to
//! storage through presigned URLs (free functions at the bottom).

const std = @import("std");
const cache_mod = @import("cache.zig");
const Progress = @import("../util/progress.zig").Progress;
const hash = @import("../util/hash.zig");
const local = @import("local.zig");
const index_mod = @import("index.zig");

/// What the SSH front door is asked for: a token at a level, or `create`,
/// a maintain token for a dataset that does not exist yet.
pub const TokenLevel = enum { read, write, maintain, create };

pub const Response = struct {
    status: std.http.Status,
    body: []const u8,
};

pub const Transport = struct {
    ctx: *anyopaque,
    call_fn: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        method: []const u8,
        target: []const u8,
        body: []const u8,
    ) anyerror!Response,
    /// GETs a presigned storage URL and hands its body, as a stream, to
    /// `reader`: what large answers (a version's state) ride on.
    get_url_fn: *const fn (ctx: *anyopaque, url: []const u8, reader: BodyReader) anyerror!void,

    pub fn getUrl(self: Transport, url: []const u8, reader: BodyReader) anyerror!void {
        return self.get_url_fn(self.ctx, url, reader);
    }

    pub fn call(
        self: Transport,
        arena: std.mem.Allocator,
        method: []const u8,
        target: []const u8,
        body: []const u8,
    ) anyerror!Response {
        return self.call_fn(self.ctx, arena, method, target, body);
    }
};

/// Something that reads a response body as it arrives.
pub const BodyReader = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, body: *std.Io.Reader) anyerror!void,
};

/// A plain GET of `url` (a presigned storage URL: no token), the body
/// handed to `reader` as a stream. Any client that can reach storage.
pub fn readUrl(client: *std.http.Client, url: []const u8, reader: BodyReader) anyerror!void {
    var req = try client.request(.GET, try std.Uri.parse(url), .{ .keep_alive = false, .redirect_behavior = .unhandled });
    defer req.deinit();
    try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    if (response.head.status != .ok) return error.StorageRefused;
    var transfer: [64 * 1024]u8 = undefined;
    try reader.read(reader.ctx, response.reader(&transfer));
}

/// HTTP transport: bearer token, one connection per request.
pub const HttpTransport = struct {
    http: std.http.Client,
    base_url: []const u8, // no trailing '/'
    token: []const u8,
    /// Asks for a fresh token (the SSH front door again) when the server
    /// says the current one is no good: tokens live 15 minutes, a large
    /// push longer. Null for a fixed token (CID_TOKEN, an https address).
    renew: ?Renew = null,

    pub const Renew = struct {
        ctx: *anyopaque,
        token: *const fn (ctx: *anyopaque) ?[]const u8,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, base_url: []const u8, token: []const u8) HttpTransport {
        var base = base_url;
        while (base.len > 0 and base[base.len - 1] == '/') base = base[0 .. base.len - 1];
        return .{ .http = .{ .allocator = allocator, .io = io }, .base_url = base, .token = token };
    }

    pub fn deinit(self: *HttpTransport) void {
        self.http.deinit();
    }

    pub fn transport(self: *HttpTransport) Transport {
        return .{ .ctx = self, .call_fn = call, .get_url_fn = getUrl };
    }

    fn getUrl(ctx: *anyopaque, url: []const u8, reader: BodyReader) anyerror!void {
        const self: *HttpTransport = @ptrCast(@alignCast(ctx));
        return readUrl(&self.http, url, reader);
    }

    fn call(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        method: []const u8,
        target: []const u8,
        body: []const u8,
    ) anyerror!Response {
        const self: *HttpTransport = @ptrCast(@alignCast(ctx));
        const first = try self.send(arena, method, target, body);
        if (first.status != .unauthorized) return first;
        const renew = self.renew orelse return first;
        // Expired (or otherwise refused): one fresh token, one more try.
        self.token = renew.token(renew.ctx) orelse return first;
        return self.send(arena, method, target, body);
    }

    fn send(self: *HttpTransport, arena: std.mem.Allocator, method: []const u8, target: []const u8, body: []const u8) !Response {
        const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ self.base_url, target });
        const auth = try std.fmt.allocPrint(arena, "Bearer {s}", .{self.token});
        var aw: std.Io.Writer.Allocating = .init(arena);
        const result = try self.http.fetch(.{
            .location = .{ .url = url },
            .method = std.meta.stringToEnum(std.http.Method, method).?,
            .payload = if (body.len > 0) body else null,
            .raw_uri = true,
            .keep_alive = false,
            .response_writer = &aw.writer,
            .extra_headers = &.{.{ .name = "authorization", .value = auth }},
        });
        return .{ .status = result.status, .body = aw.writer.buffered() };
    }
};

pub const Error = error{
    ServerUnreachable,
    ServerRefused, // unexpected status; message in logs
    AccessDenied, // 401/403: this key or token may not do this here
    NoSuchDataset,
    Stale, // someone pushed since you pulled
    MissingContent, // a file was not in storage; re-run push
    ExportImpossible, // the server says why in the log (an item it cannot export)
    Corrupt, // a downloaded file failed its hash check (invariant 14)
    Collected, // cleanup took bytes this version needs (in no release or branch head)
    ReleaseExists,
    BranchExists,
    NoSuchBranch,
    BadReleaseName,
    NothingToTag,
    Busy, // 503: the server is building something this needs; ask again shortly
    OutOfMemory,
};

pub const Remote = struct {
    t: Transport,
    /// Dataset path, e.g. "org/datasets/calls".
    name: []const u8,
    /// Line buffers and per-file scratch while a version streams in:
    /// reused and freed as it goes, so not an arena.
    gpa: std.mem.Allocator,
    /// Where transfers report their bytes (the CLI sets it; tests leave it).
    progress: ?*Progress = null,

    fn target(self: *const Remote, arena: std.mem.Allocator, comptime action_fmt: []const u8, args: anytype) ![]u8 {
        return std.fmt.allocPrint(arena, "/v0/datasets/{s}/-/" ++ action_fmt, .{self.name} ++ args);
    }

    /// Every API call: a transport failure is the server unreachable, and a
    /// refused identity (401) or permission (403) is access denied (exit 5).
    fn send(self: *const Remote, arena: std.mem.Allocator, method: []const u8, path: []const u8, body: []const u8) Error!Response {
        const res = self.t.call(arena, method, path, body) catch return error.ServerUnreachable;
        if (res.status == .unauthorized or res.status == .forbidden) return error.AccessDenied;
        return res;
    }

    pub fn createDataset(self: *const Remote, arena: std.mem.Allocator, git_url: []const u8) Error!void {
        switch (try self.create(arena, git_url, "files")) {
            .created, .exists => {},
            .refused => return error.ServerRefused,
        }
    }

    /// The server's answer to creating this dataset: refused carries its
    /// words (an unreachable or read-only git repository, say).
    pub const Created = union(enum) {
        created: Made,
        exists,
        /// The server's reason, and what kind of refusal: no role for it
        /// (access), something to fix first (usage), or try again (network).
        refused: struct { what: []const u8, next: []const u8, kind: enum { usage, access, network } = .usage },
    };

    /// A new dataset: whether the server proved it can push to the git
    /// repository.
    pub const Made = struct { git_checked: bool = false };

    /// `kind` is "files" or "model": what a folder can be created as
    /// (annotated datasets are created by the annotation platform).
    pub fn create(self: *const Remote, arena: std.mem.Allocator, git_url: []const u8, dataset_kind: []const u8) Error!Created {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{
            .name = self.name,
            .kind = dataset_kind,
            .git_url = git_url,
        }, .{})});
        // Not `send`: a refusal here says why (the role it needs, the host
        // its repository must be on), and that is what the person reads.
        const res = self.t.call(arena, "POST", "/v0/datasets", body) catch return error.ServerUnreachable;
        if (res.status == .created) {
            return .{ .created = parse(Made, arena, res.body) orelse Made{} };
        }
        if (res.status == .conflict) return .exists;
        if (res.status == .unauthorized) return error.AccessDenied;
        const kind: @FieldType(@FieldType(Created, "refused"), "kind") = switch (res.status) {
            .unprocessable_entity => .usage,
            .forbidden => .access,
            .service_unavailable => .network,
            else => return error.ServerRefused,
        };
        const Refusal = struct { @"error": []const u8, next: []const u8 = "" };
        const r = parse(Refusal, arena, res.body) orelse return if (kind == .access) error.AccessDenied else error.ServerRefused;
        return .{ .refused = .{ .what = r.@"error", .next = r.next, .kind = kind } };
    }

    pub const Info = struct { name: []const u8, kind: []const u8, git_url: []const u8, default_format: []const u8 };

    pub fn info(self: *const Remote, arena: std.mem.Allocator) Error!Info {
        const res = try self.send(arena, "GET", try self.target(arena, "info", .{}), "");
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .ok) return error.ServerRefused;
        return parse(Info, arena, res.body) orelse error.ServerRefused;
    }

    pub fn head(self: *const Remote, arena: std.mem.Allocator, branch: []const u8) Error!?[]const u8 {
        const res = try self.send(arena, "GET", try self.target(arena, "head?branch={s}", .{branch}), "");
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .ok) return error.ServerRefused;
        const Head = struct { commit: ?[]const u8 };
        const parsed = parse(Head, arena, res.body) orelse return error.ServerRefused;
        return parsed.commit;
    }

    pub const LogEntry = struct {
        id: []const u8,
        parent: ?[]const u8,
        message: []const u8,
        author: []const u8,
        authored_at_ms: u64,
        /// Release names made at this commit, comma-separated.
        releases: ?[]const u8 = null,
        /// Those not yet in the dataset repository.
        git_pending: ?[]const u8 = null,
    };

    pub fn log(self: *const Remote, arena: std.mem.Allocator, branch: []const u8) Error![]const LogEntry {
        const res = try self.send(arena, "GET", try self.target(arena, "log?branch={s}", .{branch}), "");
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .ok) return error.ServerRefused;
        const Log = struct { commits: []const LogEntry };
        const parsed = parse(Log, arena, res.body) orelse return error.ServerRefused;
        return parsed.commits;
    }

    /// What the server still needs of one file: the whole of it (`url`),
    /// or the pieces it has not got yet, each `part_size` bytes from the
    /// start of the file at (n - 1) × part_size (the last one shorter).
    pub const Missing = struct {
        hash: []const u8,
        url: ?[]const u8 = null,
        part_size: ?u64 = null,
        parts: ?[]const Piece = null,
    };
    pub const Piece = struct { n: u32, url: []const u8 };

    /// `sizes` runs alongside `hashes` (or is empty): files larger than
    /// the server's piece size are asked for in pieces.
    pub fn checkHashes(self: *const Remote, arena: std.mem.Allocator, hashes: []const []const u8, sizes: []const u64) Error![]const Missing {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .hashes = hashes, .sizes = sizes }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "check-hashes", .{}), body);
        if (res.status != .ok) return error.ServerRefused;
        const Check = struct { missing: []const Missing };
        const parsed = parse(Check, arena, res.body) orelse return error.ServerRefused;
        return parsed.missing;
    }

    pub fn push(self: *const Remote, arena: std.mem.Allocator, branch: []const u8, commits: []const local.Commit) Error!void {
        // Wire shape: ops as strings, hashes hex, adds only carry hashes.
        const WireChange = struct { op: []const u8, path: []const u8, hash: []const u8 = "", size: u64 = 0 };
        const WireCommit = struct {
            id: []const u8,
            parent: ?[]const u8,
            message: []const u8,
            author: []const u8,
            authored_at_ms: u64,
            changes: []const WireChange,
        };
        const wire = try arena.alloc(WireCommit, commits.len);
        for (commits, 0..) |commit, i| {
            const changes = try arena.alloc(WireChange, commit.changes.len);
            for (commit.changes, 0..) |ch, j| {
                changes[j] = switch (ch.op) {
                    .add => .{ .op = "add", .path = ch.path, .hash = try arena.dupe(u8, &ch.hash_hex), .size = ch.size },
                    .delete => .{ .op = "delete", .path = ch.path },
                };
            }
            wire[i] = .{
                .id = try arena.dupe(u8, &commit.id.toString()),
                .parent = if (commit.parent) |p| try arena.dupe(u8, &p.toString()) else null,
                .message = commit.message,
                .author = commit.author,
                .authored_at_ms = commit.authored_at_ms,
                .changes = changes,
            };
        }
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .branch = branch, .commits = wire }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "push", .{}), body);
        if (res.status == .conflict) return error.Stale;
        if (res.status == .unprocessable_entity) return error.MissingContent;
        if (res.status != .ok) return error.ServerRefused;
    }

    pub const StateItem = struct { path: []const u8, hash: []const u8, size: u64, split: ?[]const u8 = null, item_id: ?[]const u8 = null, width: ?u32 = null, height: ?u32 = null };

    pub fn state(self: *const Remote, arena: std.mem.Allocator, commit_id: []const u8) Error![]const StateItem {
        return (try self.versionOf(arena, commit_id, .{})).items;
    }

    /// `--split` and `--class`, as the server narrows a version or export.
    pub const Subset = struct { split: []const []const u8 = &.{}, class: []const []const u8 = &.{} };

    fn fileTarget(self: *const Remote, arena: std.mem.Allocator, commit_id: []const u8, kind: []const u8, subset: Subset) ![]u8 {
        var q: std.ArrayList(u8) = .empty;
        try q.print(arena, "version/{s}?kind={s}", .{ commit_id, kind });
        inline for (.{ .{ "split", subset.split }, .{ "class", subset.class } }) |pair| {
            for (pair[1]) |v| {
                try q.print(arena, "&{s}=", .{pair[0]});
                for (v) |ch| {
                    if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~')
                        try q.append(arena, ch)
                    else
                        try q.print(arena, "%{X:0>2}", .{ch});
                }
            }
        }
        return self.target(arena, "{s}", .{q.items});
    }

    /// Asks for a version file (items, or an export) and where to get it.
    fn whereIs(self: *const Remote, arena: std.mem.Allocator, commit_id: []const u8, kind: []const u8, subset: Subset) Error!struct { url: []const u8, hash: []const u8, total: u64 } {
        const res = try self.send(arena, "GET", try self.fileTarget(arena, commit_id, kind, subset), "");
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status == .unprocessable_entity) {
            const Why = struct { @"error": []const u8 = "the export is impossible" };
            const why = parse(Why, arena, res.body) orelse Why{};
            std.log.warn("{s}", .{why.@"error"});
            return error.ExportImpossible;
        }
        if (res.status != .ok) return error.ServerRefused;
        const Where = struct { url: []const u8, hash: []const u8, total: u64 = 0 };
        const where = parse(Where, arena, res.body) orelse return error.ServerRefused;
        return .{ .url = where.url, .hash = where.hash, .total = where.total };
    }

    pub const Version = struct {
        items: []const StateItem,
        /// Items in the version before the subset was taken.
        total: u64,
    };

    /// A version's items (or a subset of them, chosen on the server),
    /// downloaded as the file the server wrote and read as it arrives,
    /// hash-checked over every byte (invariant 14).
    pub fn versionOf(self: *const Remote, arena: std.mem.Allocator, commit_id: []const u8, subset: Subset) Error!Version {
        const where = try self.whereIs(arena, commit_id, "state", subset);
        var reading: StateReading = .{ .arena = arena, .gpa = self.gpa };
        self.t.getUrl(where.url, .{ .ctx = &reading, .read = StateReading.read }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadState => error.Corrupt,
            else => error.ServerUnreachable,
        };
        if (!std.mem.eql(u8, &reading.hash_hex, where.hash)) return error.Corrupt;
        return .{ .items = reading.items.items, .total = where.total };
    }

    /// Where an export's files go: `write` is called with each chunk; a
    /// file's chunks arrive together and in order.
    pub const FileSink = struct {
        ctx: *anyopaque,
        write: *const fn (ctx: *anyopaque, path: []const u8, text: []const u8) anyerror!void,
    };

    /// An export (`jsonl`, `yolo`) of a version, built on the server and
    /// streamed into `sink` a chunk at a time, hash-checked; on a
    /// mismatch the error comes after the writes, so the caller must treat
    /// what was written as void.
    pub fn exportTo(self: *const Remote, arena: std.mem.Allocator, commit_id: []const u8, format: []const u8, subset: Subset, sink: FileSink) Error!void {
        const where = try self.whereIs(arena, commit_id, format, subset);
        var reading: BundleReading = .{ .sink = sink, .scratch = .init(self.gpa) };
        defer reading.scratch.deinit();
        self.t.getUrl(where.url, .{ .ctx = &reading, .read = BundleReading.read }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadState => error.Corrupt,
            else => error.ServerUnreachable,
        };
        if (!std.mem.eql(u8, &reading.hash_hex, where.hash)) return error.Corrupt;
    }

    pub const Source = struct { dataset: []const u8, release: []const u8 };

    pub const TagResult = struct {
        release: []const u8,
        commit: []const u8,
        manifest_hash: []const u8,
        items: u64,
        trained_on: []const Source = &.{},
        /// The release's own words, as the server kept them.
        notes: ?[]const u8 = null,
    };

    pub fn tag(self: *const Remote, arena: std.mem.Allocator, name: []const u8) Error!TagResult {
        return switch (try self.tagWith(arena, name, &.{}, null)) {
            .made => |r| r,
            .refused => error.ServerRefused,
        };
    }

    /// A release, with its own words if any; a model's may name the dataset
    /// releases it was trained on. The server's refusal of the notes or of
    /// one of those comes back in its words.
    pub const Tagged = union(enum) {
        made: TagResult,
        refused: struct { what: []const u8, next: []const u8 },
    };

    pub fn tagWith(self: *const Remote, arena: std.mem.Allocator, name: []const u8, trained_on: []const Source, notes: ?[]const u8) Error!Tagged {
        return self.tagOn(arena, "main", name, trained_on, notes);
    }

    /// The same, of a branch's head: `cid tag` releases the branch the
    /// folder is on, as git tags the commit one is at. (It named none, so
    /// a release made on a branch was silently one of main's head.)
    pub fn tagOn(self: *const Remote, arena: std.mem.Allocator, branch: []const u8, name: []const u8, trained_on: []const Source, notes: ?[]const u8) Error!Tagged {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .name = name, .branch = branch, .trained_on = trained_on, .notes = notes }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "tag", .{}), body);
        if (res.status == .unprocessable_entity) {
            const Refusal = struct { @"error": []const u8, next: []const u8 = "", said: bool = false };
            if (parse(Refusal, arena, res.body)) |r| if (r.said) return .{ .refused = .{ .what = r.@"error", .next = r.next } };
        }
        if (res.status == .conflict) return error.ReleaseExists;
        if (res.status == .bad_request) return error.BadReleaseName;
        if (res.status == .unprocessable_entity) return error.NothingToTag;
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .created) return error.ServerRefused;
        return .{ .made = parse(TagResult, arena, res.body) orelse return error.ServerRefused };
    }

    /// A dataset's deploy key, as its owners list it.
    pub const DeployKey = struct {
        name: []const u8,
        fingerprint: []const u8,
        level: []const u8,
        added_by: []const u8,
        added_at: []const u8,
        last_used_at: ?[]const u8 = null,
    };

    /// The dataset's deploy keys after a change, or the server's refusal in
    /// its own words (a name taken, a person's key, a bad key).
    pub const DeployKeys = union(enum) {
        keys: struct { keys: []const DeployKey, fingerprint: ?[]const u8 = null, level: ?[]const u8 = null },
        refused: struct { what: []const u8, next: []const u8 },
    };

    pub fn deployKeys(self: *const Remote, arena: std.mem.Allocator, method: []const u8, name: ?[]const u8, add: ?struct { key: []const u8, write: bool }) Error!DeployKeys {
        const path = if (name != null and add == null)
            try self.target(arena, "deploy-keys?name={s}", .{try escapeQuery(arena, name.?)})
        else
            try self.target(arena, "deploy-keys", .{});
        const body = if (add) |a| try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .name = name.?, .key = a.key, .write = a.write }, .{})}) else "";
        const res = try self.send(arena, method, path, body);
        if (res.status == .not_found and std.mem.indexOf(u8, res.body, "no such dataset") != null) return error.NoSuchDataset;
        if (res.status == .ok or res.status == .created) {
            const Keys = @FieldType(DeployKeys, "keys");
            return .{ .keys = parse(Keys, arena, res.body) orelse return error.ServerRefused };
        }
        const Refusal = struct { @"error": []const u8, next: []const u8 = "" };
        const r = parse(Refusal, arena, res.body) orelse return error.ServerRefused;
        return .{ .refused = .{ .what = r.@"error", .next = r.next } };
    }

    /// `branch` is the branch the release's commit was made on ("main"
    /// when a server from before branches were named says nothing).
    pub const Release = struct { name: []const u8, commit: []const u8, manifest_hash: []const u8, branch: []const u8 = "main" };

    pub fn releases(self: *const Remote, arena: std.mem.Allocator) Error![]const Release {
        const res = try self.send(arena, "GET", try self.target(arena, "releases", .{}), "");
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .ok) return error.ServerRefused;
        const List = struct { releases: []const Release };
        const parsed = parse(List, arena, res.body) orelse return error.ServerRefused;
        return parsed.releases;
    }

    pub fn branchCreate(self: *const Remote, arena: std.mem.Allocator, name: []const u8) Error![]const u8 {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .name = name }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "branch", .{}), body);
        if (res.status == .conflict) return error.BranchExists;
        if (res.status == .bad_request) return error.BadReleaseName;
        if (res.status == .unprocessable_entity) return error.NothingToTag;
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .created) return error.ServerRefused;
        const BranchCreated = struct { branch: []const u8, start: []const u8 };
        const parsed = parse(BranchCreated, arena, res.body) orelse return error.ServerRefused;
        return parsed.start;
    }

    pub const Branch = struct { name: []const u8, commit: []const u8 };

    pub fn branches(self: *const Remote, arena: std.mem.Allocator) Error![]const Branch {
        const res = try self.send(arena, "GET", try self.target(arena, "branches", .{}), "");
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .ok) return error.ServerRefused;
        const List = struct { branches: []const Branch };
        const parsed = parse(List, arena, res.body) orelse return error.ServerRefused;
        return parsed.branches;
    }

    pub const MergeResult = union(enum) {
        merged: struct { commit: []const u8, changes: u64 },
        conflicts: []const []const u8,
        nothing_to_merge,
    };

    /// A person's decision on one conflicted path: keep main's version, or
    /// take the branch's.
    pub const Resolution = struct { path: []const u8, take: []const u8 };

    pub fn merge(self: *const Remote, arena: std.mem.Allocator, name: []const u8, author: []const u8, resolve: []const Resolution) Error!MergeResult {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .name = name, .author = author, .resolve = resolve }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "merge", .{}), body);
        if (res.status == .conflict) {
            const C = struct { conflicts: []const []const u8 };
            const parsed = parse(C, arena, res.body) orelse return error.ServerRefused;
            return .{ .conflicts = parsed.conflicts };
        }
        if (res.status == .unprocessable_entity) return .nothing_to_merge;
        if (res.status == .not_found) return error.NoSuchBranch;
        if (res.status != .ok) return error.ServerRefused;
        const M = struct { merge_commit: []const u8, changes: u64 };
        const parsed = parse(M, arena, res.body) orelse return error.ServerRefused;
        return .{ .merged = .{ .commit = parsed.merge_commit, .changes = parsed.changes } };
    }

    /// The platform-style server commit over directly written revisions.
    pub fn commitServer(self: *const Remote, arena: std.mem.Allocator, branch: []const u8, message: []const u8, author: []const u8) Error![]const u8 {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .branch = branch, .message = message, .author = author }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "commit", .{}), body);
        if (res.status == .unprocessable_entity) return error.NothingToTag;
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .created) return error.ServerRefused;
        const C = struct { commit: []const u8 };
        const parsed = parse(C, arena, res.body) orelse return error.ServerRefused;
        return parsed.commit;
    }

    pub const RegisterItem = struct { hash: []const u8, size: u64, media_type: []const u8 = "application/octet-stream", width: ?u32 = null, height: ?u32 = null };

    pub fn registerItems(self: *const Remote, arena: std.mem.Allocator, items: []const RegisterItem) Error!void {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .items = items }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "register-items", .{}), body);
        if (res.status == .unprocessable_entity) return error.MissingContent;
        if (res.status != .ok) return error.ServerRefused;
    }

    pub const DiffSummary = struct { added: u64 = 0, modified: u64 = 0, deleted: u64 = 0, ann_added: u64 = 0, ann_changed: u64 = 0, ann_removed: u64 = 0, split: u64 = 0 };

    /// One change in a diff: an item (`change` set) or an annotation
    /// (`ann` set). Strings are valid only during the visit.
    pub const DiffLine = struct {
        change: ?[]const u8 = null,
        path: ?[]const u8 = null,
        hash_a: ?[]const u8 = null,
        hash_b: ?[]const u8 = null,
        size_a: ?u64 = null,
        size_b: ?u64 = null,
        /// The item's split at each version (a `split` change moves it).
        split_a: ?[]const u8 = null,
        split_b: ?[]const u8 = null,
        ann: ?[]const u8 = null,
        kind: ?[]const u8 = null,
        class: ?[]const u8 = null,
        item_path: ?[]const u8 = null,
    };

    pub const DiffVisitor = struct {
        ctx: *anyopaque,
        visit: *const fn (ctx: *anyopaque, line: DiffLine) anyerror!void,
    };

    /// What changed from `a` to `b`, computed by the server and read as it
    /// streams: each change goes to `visitor` and is gone, so a diff of two
    /// million-item versions holds one line at a time. The hash is
    /// checked over every byte; on a mismatch the error comes after the
    /// visits, so a caller that printed them must say the output is void.
    pub fn compare(self: *const Remote, arena: std.mem.Allocator, a: []const u8, b: []const u8, visitor: DiffVisitor) Error!DiffSummary {
        const res = try self.send(arena, "GET", try self.target(arena, "compare/{s}/{s}", .{ a, b }), "");
        if (res.status == .not_found) return error.NoSuchDataset;
        // Indexing another version (a new release is prepared right after
        // it is made): nothing streamed yet, so asking again is safe.
        if (res.status == .service_unavailable) return error.Busy;
        if (res.status != .ok) return error.ServerRefused;
        const Where = struct { url: []const u8, hash: []const u8, summary: DiffSummary };
        const where = parse(Where, arena, res.body) orelse return error.ServerRefused;
        var reading: DiffReading = .{ .visitor = visitor, .scratch = .init(self.gpa) };
        defer reading.scratch.deinit();
        self.t.getUrl(where.url, .{ .ctx = &reading, .read = DiffReading.read }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadState => error.Corrupt,
            else => error.ServerUnreachable,
        };
        if (!std.mem.eql(u8, &reading.hash_hex, where.hash)) return error.Corrupt;
        return where.summary;
    }

    pub const Download = struct { hash: []const u8, url: []const u8 };

    pub fn downloads(self: *const Remote, arena: std.mem.Allocator, hashes: []const []const u8) Error![]const Download {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .hashes = hashes }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "downloads", .{}), body);
        if (res.status == .gone) return error.Collected;
        if (res.status != .ok) return error.ServerRefused;
        const Dl = struct { downloads: []const Download };
        const parsed = parse(Dl, arena, res.body) orelse return error.ServerRefused;
        return parsed.downloads;
    }

    pub const RowDiff = struct {
        /// done | unreadable | too_large | not_a_table | busy
        status: []const u8,
        reason: ?[]const u8 = null,
        diff: ?struct {
            rows_a: u64,
            rows_b: u64,
            columns_a: []const []const u8 = &.{},
            columns_b: []const []const u8 = &.{},
            columns_changed: bool,
            added: u64 = 0,
            removed: u64 = 0,
            changed: u64 = 0,
            /// The key rows were paired by (`.cidkeys`), or null for whole rows.
            key: ?[]const []const u8 = null,
            /// Why a declared key was not used.
            key_note: ?[]const u8 = null,
            changed_sample: []const struct {
                key: std.json.Value,
                cells: []const struct { column: []const u8, before: ?[]const u8 = null, after: ?[]const u8 = null },
            } = &.{},
        } = null,
        withheld: bool = false,
    };

    /// Row-level diff of two contents of a table file, by the server.
    pub fn rowDiff(self: *const Remote, arena: std.mem.Allocator, a: []const u8, path_a: []const u8, b: []const u8, path_b: []const u8, commit_b: ?[]const u8) Error!RowDiff {
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .a = a, .b = b, .path_a = path_a, .path_b = path_b, .commit_b = commit_b }, .{})});
        const res = try self.send(arena, "POST", try self.target(arena, "rowdiff", .{}), body);
        if (res.status == .service_unavailable) return .{ .status = "busy" };
        if (res.status == .not_found) return error.NoSuchDataset;
        if (res.status != .ok) return error.ServerRefused;
        return parse(RowDiff, arena, res.body) orelse error.ServerRefused;
    }
};

/// Reads a gzip stream of JSON lines as it arrives: every compressed byte
/// hashed, the first line checked against `header`, each further line
/// handed to `line` (valid only for that call). Answers the hash.
fn readGzLines(gpa: std.mem.Allocator, body: *std.Io.Reader, header: []const u8, ctx: anytype, comptime line: fn (@TypeOf(ctx), []const u8) anyerror!void) anyerror![64]u8 {
    var hash_buf: [64 * 1024]u8 = undefined;
    var hashed = body.hashed(hash.init(), &hash_buf);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gz: std.compress.flate.Decompress = .init(&hashed.reader, .gzip, &window);
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    var first = true;
    while (true) {
        text.clearRetainingCapacity();
        _ = gz.reader.streamDelimiter(&text.writer, '\n') catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.BadState,
        };
        gz.reader.toss(1);
        if (first) {
            first = false;
            if (!std.mem.startsWith(u8, text.written(), header)) return error.BadState;
            continue;
        }
        try line(ctx, text.written());
    }
    // Whatever follows the compressed stream is hashed too.
    _ = hashed.reader.discardRemaining() catch return error.BadState;
    return hash.hexOf(&hashed.hasher);
}

/// A `cid-state 1` stream, into the arena: items, then (when asked)
/// annotations.
const StateReading = struct {
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    items: std.ArrayList(Remote.StateItem) = .empty,
    hash_hex: [64]u8 = @splat('0'),

    fn read(ctx: *anyopaque, body: *std.Io.Reader) anyerror!void {
        const self: *StateReading = @ptrCast(@alignCast(ctx));
        self.hash_hex = try readGzLines(self.gpa, body, "{\"cid\":\"state\",\"v\":1,", self, line);
    }

    fn line(self: *StateReading, text: []const u8) anyerror!void {
        const opts: std.json.ParseOptions = .{ .allocate = .alloc_always, .ignore_unknown_fields = true };
        try self.items.append(self.arena, std.json.parseFromSliceLeaky(Remote.StateItem, self.arena, text, opts) catch return error.BadState);
    }
};

/// An export bundle: `{"path":…,"text":…}` lines into a FileSink; each
/// line's strings live in a scratch arena reset for the next.
const BundleReading = struct {
    sink: Remote.FileSink,
    scratch: std.heap.ArenaAllocator,
    hash_hex: [64]u8 = @splat('0'),

    fn read(ctx: *anyopaque, body: *std.Io.Reader) anyerror!void {
        const self: *BundleReading = @ptrCast(@alignCast(ctx));
        self.hash_hex = try readGzLines(self.scratch.child_allocator, body, "{\"cid\":\"bundle\",\"v\":1,", self, line);
    }

    fn line(self: *BundleReading, text: []const u8) anyerror!void {
        _ = self.scratch.reset(.retain_capacity);
        const Chunk = struct { path: []const u8, text: []const u8 };
        const chunk = std.json.parseFromSliceLeaky(Chunk, self.scratch.allocator(), text, .{ .allocate = .alloc_always }) catch return error.BadState;
        try self.sink.write(self.sink.ctx, chunk.path, chunk.text);
    }
};

/// A `cid-diff 1` stream, a line at a time to a visitor; each line's
/// strings live in a scratch arena reset for the next.
const DiffReading = struct {
    visitor: Remote.DiffVisitor,
    scratch: std.heap.ArenaAllocator,
    hash_hex: [64]u8 = @splat('0'),

    fn read(ctx: *anyopaque, body: *std.Io.Reader) anyerror!void {
        const self: *DiffReading = @ptrCast(@alignCast(ctx));
        self.hash_hex = try readGzLines(self.scratch.child_allocator, body, "{\"cid\":\"diff\",\"v\":1,", self, line);
    }

    fn line(self: *DiffReading, text: []const u8) anyerror!void {
        _ = self.scratch.reset(.retain_capacity);
        const parsed = std.json.parseFromSliceLeaky(Remote.DiffLine, self.scratch.allocator(), text, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch
            return error.BadState;
        try self.visitor.visit(self.visitor.ctx, parsed);
    }
};

fn parse(T: type, arena: std.mem.Allocator, body: []const u8) ?T {
    return std.json.parseFromSliceLeaky(T, arena, body, .{ .ignore_unknown_fields = true }) catch null;
}

// ---------------------------------------------------------------------------
// Presigned transfers: bytes move between the local cache and storage,
// streamed with bounded buffers, never through the API.
// ---------------------------------------------------------------------------

pub const TransferError = error{ TransferFailed, CacheDamaged, OutOfMemory };

/// Sends one cached item where the server asked for it: whole, or each
/// missing piece as its byte range of the file. The cached copy is checked
/// against its hash first: a damaged one is removed and answers
/// `error.CacheDamaged` (the server would refuse it anyway).
pub fn uploadFromCache(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_dir: std.Io.Dir,
    size: u64,
    missing: Remote.Missing,
    progress: ?*Progress,
) TransferError!void {
    var path_buf: [96]u8 = undefined;
    const hash_hex = missing.hash;
    const cache_path = std.fmt.bufPrint(&path_buf, "items/{s}/{s}", .{ hash_hex[0..2], hash_hex }) catch unreachable;
    const cached = cache_mod.hashFile(io, cache_dir, cache_path) catch return error.CacheDamaged;
    if (cached.size != size or !std.mem.eql(u8, &cached.hash_hex, hash_hex)) {
        cache_dir.deleteFile(io, cache_path) catch {};
        return error.CacheDamaged;
    }
    var file = cache_dir.openFile(io, cache_path, .{}) catch return error.CacheDamaged;
    defer file.close(io);

    var http: std.http.Client = .{ .allocator = allocator, .io = io };
    defer http.deinit();
    defer if (progress) |p| p.fileDone();
    if (missing.url) |url| return putRange(&http, io, file, 0, size, url, progress);
    const part_size = missing.part_size orelse return error.TransferFailed;
    for (missing.parts orelse &.{}) |piece| {
        if (piece.n == 0 or part_size == 0) return error.TransferFailed;
        const from = (@as(u64, piece.n) - 1) * part_size;
        if (from >= size) return error.TransferFailed;
        try putRange(&http, io, file, from, @min(part_size, size - from), piece.url, progress);
    }
}

/// PUTs `len` bytes of `file` from `from` to a presigned URL, streamed.
fn putRange(http: *std.http.Client, io: std.Io, file: std.Io.File, from: u64, len: u64, url: []const u8, progress: ?*Progress) TransferError!void {
    const uri = std.Uri.parse(url) catch return error.TransferFailed;
    var req = http.request(.PUT, uri, .{ .keep_alive = false }) catch return error.TransferFailed;
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = len };

    var send_buf: [64 * 1024]u8 = undefined;
    var body = req.sendBody(&send_buf) catch return error.TransferFailed;
    var read_buf: [64 * 1024]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    fr.seekTo(from) catch return error.TransferFailed;
    var left = len;
    while (left > 0) {
        const n = fr.interface.stream(&body.writer, .limited64(@min(left, read_buf.len))) catch return error.TransferFailed;
        left -= n;
        if (progress) |p| p.addBytes(n);
    }
    body.end() catch return error.TransferFailed;

    var redirect_buf: [1024]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch return error.TransferFailed;
    if (response.head.status != .ok) return error.TransferFailed;
    const reader = response.reader(&.{});
    _ = reader.discardRemaining() catch return error.TransferFailed;
}

/// Downloads a presigned GET URL into the cache, verifying the hash
/// before the item becomes visible (invariant: downloads verify everything).
pub fn downloadToCache(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_dir: std.Io.Dir,
    expected_hash_hex: []const u8,
    url: []const u8,
    progress: ?*Progress,
) TransferError!void {
    defer if (progress) |p| p.fileDone();
    var tmp_random: [8]u8 = undefined;
    io.random(&tmp_random);
    var tmp_buf: [64]u8 = undefined;
    const tmp_name = std.fmt.bufPrint(&tmp_buf, "tmp-dl-{x}", .{&tmp_random}) catch unreachable;
    var ok = false;
    defer if (!ok) cache_dir.deleteFile(io, tmp_name) catch {};

    {
        var tmp_file = cache_dir.createFile(io, tmp_name, .{ .truncate = true }) catch return error.TransferFailed;
        defer tmp_file.close(io);
        var wbuf: [64 * 1024]u8 = undefined;
        var fw = tmp_file.writer(io, &wbuf);
        var http: std.http.Client = .{ .allocator = allocator, .io = io };
        defer http.deinit();
        const uri = std.Uri.parse(url) catch return error.TransferFailed;
        var req = http.request(.GET, uri, .{ .keep_alive = false }) catch return error.TransferFailed;
        defer req.deinit();
        req.sendBodiless() catch return error.TransferFailed;
        var redirect_buf: [1024]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch return error.TransferFailed;
        if (response.head.status != .ok) return error.TransferFailed;
        // Streamed into the temp file a buffer at a time, so a large file
        // shows its progress as it comes.
        var transfer_buf: [64 * 1024]u8 = undefined;
        const body = response.reader(&transfer_buf);
        while (true) {
            const n = body.stream(&fw.interface, .limited(transfer_buf.len)) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return error.TransferFailed,
            };
            if (progress) |p| p.addBytes(n);
        }
        fw.interface.flush() catch return error.TransferFailed;
    }

    // Verify, then move into place by hash. A mismatch never lands.
    const hashed = cache_mod.hashFile(io, cache_dir, tmp_name) catch return error.TransferFailed;
    if (!std.mem.eql(u8, &hashed.hash_hex, expected_hash_hex)) return error.TransferFailed;

    var dir_buf: [16]u8 = undefined;
    const sub = std.fmt.bufPrint(&dir_buf, "items/{s}", .{expected_hash_hex[0..2]}) catch unreachable;
    cache_dir.createDirPath(io, sub) catch return error.TransferFailed;
    var final_buf: [96]u8 = undefined;
    const final_path = std.fmt.bufPrint(&final_buf, "items/{s}/{s}", .{ expected_hash_hex[0..2], expected_hash_hex }) catch unreachable;
    std.Io.Dir.rename(cache_dir, tmp_name, cache_dir, final_path, io) catch return error.TransferFailed;
    ok = true;
}

/// True if the cache already holds this hash.
pub fn inCache(io: std.Io, cache_dir: std.Io.Dir, hash_hex: []const u8) bool {
    var buf: [96]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "items/{s}/{s}", .{ hash_hex[0..2], hash_hex }) catch unreachable;
    cache_dir.access(io, path, .{}) catch return false;
    return true;
}

/// Copies a cached item into the working folder: a copy-on-write clone
/// where the filesystem has them (copy_file_range), an in-kernel copy
/// elsewhere, written atomically. Never a hard link: editing a working file
/// in place (`>>`, `sed -i`) would rewrite the cached bytes under their hash.
pub fn placeFromCache(
    io: std.Io,
    cache_dir: std.Io.Dir,
    hash_hex: []const u8,
    work_dir: std.Io.Dir,
    rel_path: []const u8,
) TransferError!void {
    var buf: [96]u8 = undefined;
    const cache_path = std.fmt.bufPrint(&buf, "items/{s}/{s}", .{ hash_hex[0..2], hash_hex }) catch unreachable;
    if (std.mem.lastIndexOfScalar(u8, rel_path, '/')) |sep| {
        work_dir.createDirPath(io, rel_path[0..sep]) catch return error.TransferFailed;
    }
    std.Io.Dir.copyFile(cache_dir, cache_path, work_dir, rel_path, io, .{ .permissions = .default_file }) catch
        return error.TransferFailed;
}

test {
    _ = Transport;
    _ = index_mod;
}

test "compare: a busy server is Busy, not refused, so the caller can ask again" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Busy503 = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8) anyerror!Response {
            return .{ .status = .service_unavailable, .body = "{\"error\":\"the server is indexing another version\"}" };
        }
        fn getUrl(_: *anyopaque, _: []const u8, _: BodyReader) anyerror!void {
            return error.Unexpected;
        }
    };
    var unused: u8 = 0;
    const remote: Remote = .{
        .t = .{ .ctx = &unused, .call_fn = Busy503.call, .get_url_fn = Busy503.getUrl },
        .name = "org/datasets/calls",
        .gpa = std.testing.allocator,
    };
    const Ignore = struct {
        fn visit(_: *anyopaque, _: Remote.DiffLine) anyerror!void {}
    };
    try std.testing.expectError(error.Busy, remote.compare(arena_state.allocator(), "a", "b", .{ .ctx = &unused, .visit = Ignore.visit }));
}

/// A query value, percent-encoded (letters, digits and -._~ pass as they are).
fn escapeQuery(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(arena, c);
        } else try out.print(arena, "%{X:0>2}", .{c});
    }
    return out.items;
}
