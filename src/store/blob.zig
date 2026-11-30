//! Object storage via nilo_s3 (CLAUDE.md, Zig conventions): SigV4, the
//! pool, presigning and multipart all live upstream; this file is cid's
//! shape over one Bucket — the storage rules (path style, real payload
//! hash, multipart over 64 MB) and the method names the call sites grew
//! up with.
//!
//! **The bucket is named `cid`, at comptime.** nilo's ADR 059 makes a
//! bucket a type with its name compiled in, and cid ships one static
//! binary, so the name cannot come from the environment. Fixed names are
//! what git does with `.git`; deployments create a bucket called `cid`
//! (docker-compose.test.yml shows how) and CID_S3_BUCKET is gone.
//!
//! Every call takes a Scope — the request's Ctx in the server, a Run in
//! admin commands and tests — the same rule the database follows.

const std = @import("std");
pub const s3 = @import("nilo_s3");

/// One Bucket type for all of cid's objects. The 1 GiB ceiling is the
/// largest thing a bounded read will ever hold (a manifest under
/// `cid admin verify`); item fetches are size-checked against their own
/// recorded size before a byte moves, so the ceiling is protection, not
/// an allocation.
pub const Items = s3.Bucket("cid", .{ .style = .path, .max_bytes = 1 << 30 });

pub const Config = struct {
    /// e.g. "http://127.0.0.1:8333"
    endpoint: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
    region: []const u8 = "us-east-1",
    /// The name clients reach the store at, when it is not the one the
    /// server uses (CID_S3_PUBLIC_ENDPOINT, deploy/proxy/README.md):
    /// presigned URLs are signed for it, everything else goes to
    /// `endpoint`. Null signs for `endpoint` too.
    public_endpoint: ?[]const u8 = null,
    /// Objects above this go up in parts (storage rules: multipart over
    /// 64 MB). Tests lower it; S3 parts must be at least 5 MB.
    multipart_threshold: u64 = 64 * 1024 * 1024,
};

pub const Error = Items.Error;

/// Signs URLs for the public name and nothing else: it never sends a
/// request. Its own type, because nilo keeps one service per type and
/// the server's own Store is already one; started the same way.
pub const Signer = struct {
    store: s3.Store,
    items: Items,

    /// nilo's Limits, as the Store's own start hook takes them.
    const Limits = @typeInfo(@TypeOf(s3.Store.nilo_start)).@"fn".param_types[2].?;

    pub fn nilo_start(self: *Signer, io: std.Io, limits: Limits) !void {
        try self.store.nilo_start(io, limits);
        try self.items.nilo_start(io, limits);
    }
};

pub const Client = struct {
    store: s3.Store,
    items: Items,
    /// Set when clients reach the store at another name (Config).
    public: ?*Signer = null,
    multipart_threshold: u64,
    /// Holds a file below the multipart threshold while it goes up.
    gpa: std.mem.Allocator,
    /// Tests only: ranged reads of keys under this prefix fail as a store
    /// that lists an object but lost its bytes does (a 5xx), which nothing
    /// else reproduces on demand. Never set outside a test.
    fail_reads_under: ?[]const u8 = null,

    /// Out-pointer init, because `items` keeps a pointer to `store`:
    /// a Client that moved after `open` would dangle.
    pub fn open(self: *Client, gpa: std.mem.Allocator, config: Config) !void {
        self.multipart_threshold = config.multipart_threshold;
        self.gpa = gpa;
        self.store = try s3.open(gpa, .{
            .endpoint = config.endpoint,
            .region = config.region,
            .credentials = .{ .static = .{
                .access_key_id = config.access_key,
                .secret_access_key = config.secret_key,
            } },
        });
        errdefer self.store.deinit();
        self.items = try Items.open(&self.store);
        errdefer self.items.deinit();
        self.public = null;
        if (config.public_endpoint) |public| {
            const signer = try gpa.create(Signer);
            errdefer gpa.destroy(signer);
            signer.store = try s3.open(gpa, .{
                .endpoint = public,
                .region = config.region,
                .credentials = .{ .static = .{
                    .access_key_id = config.access_key,
                    .secret_access_key = config.secret_key,
                } },
            });
            errdefer signer.store.deinit();
            signer.items = try Items.open(&signer.store);
            self.public = signer;
        }
    }

    /// For a program that never calls `listen()`: admin commands, the
    /// background loop, tests. The server instead provides `store` and
    /// `items` to its App, and `listen()` starts them on its own loop.
    pub fn start(self: *Client, io: std.Io) !void {
        try self.store.nilo_start(io, .off);
        try self.items.nilo_start(io, .off);
        if (self.public) |p| try p.nilo_start(io, .off);
    }

    pub fn deinit(self: *Client) void {
        if (self.public) |p| {
            p.items.deinit();
            p.store.deinit();
            self.gpa.destroy(p);
        }
        self.items.deinit();
        self.store.deinit();
    }

    /// Whether the `cid` bucket exists, asked with one bounded list.
    /// Creation is the deployment's job (nilo_s3 has no CreateBucket,
    /// on purpose); this check is what lets `cid admin serve` fail with
    /// the fix named instead of every upload failing later.
    pub fn bucketReady(self: *Client, scope: anytype) bool {
        _ = self.items.list(scope, .{ .max_keys = 1 }) catch return false;
        return true;
    }

    pub fn putObject(self: *Client, scope: anytype, key: []const u8, bytes: []const u8) Error!void {
        if (bytes.len > self.multipart_threshold) {
            var reader = std.Io.Reader.fixed(bytes);
            return self.items.putMultipart(scope, key, .{
                .reader = &reader,
                .content_type = "application/octet-stream",
            });
        }
        return self.items.put(scope, key, .{
            .bytes = bytes,
            .content_type = "application/octet-stream",
        });
    }

    /// A file on disk to `key`, read as it goes up: in parts over the
    /// multipart threshold, whole below it. Nothing large is ever held.
    pub fn putFile(self: *Client, scope: anytype, io: std.Io, key: []const u8, path: []const u8) (Error || error{FileUnreadable})!void {
        var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.FileUnreadable;
        defer file.close(io);
        const size = (file.stat(io) catch return error.FileUnreadable).size;
        var buf: [64 * 1024]u8 = undefined;
        var fr = file.reader(io, &buf);
        if (size > self.multipart_threshold) {
            return self.items.putMultipart(scope, key, .{
                .reader = &fr.interface,
                .content_type = "application/octet-stream",
            });
        }
        const bytes = self.gpa.alloc(u8, @intCast(size)) catch return error.FileUnreadable;
        defer self.gpa.free(bytes);
        fr.interface.readSliceAll(bytes) catch return error.FileUnreadable;
        return self.items.put(scope, key, .{ .bytes = bytes, .content_type = "application/octet-stream" });
    }

    /// The object at `key`, streamed into `w`; how many bytes. Nothing of
    /// it is held: it goes from the connection's buffer to the writer.
    pub fn streamTo(self: *Client, scope: anytype, key: []const u8, w: *std.Io.Writer) Error!u64 {
        var reading: Items.Reading = .idle;
        try self.items.stream(scope, key, &reading);
        defer reading.close();
        return reading.pipe(w);
    }

    /// Bytes `from` to `to` (inclusive) of an object into `w`, and how many.
    pub fn streamRangeTo(self: *Client, scope: anytype, key: []const u8, from: u64, to: u64, w: *std.Io.Writer) Error!u64 {
        if (self.fail_reads_under) |prefix| if (std.mem.startsWith(u8, key, prefix)) return error.Unavailable;
        var reading: Items.Reading = .{ .range = .{ .from = from, .to = to } };
        try self.items.stream(scope, key, &reading);
        defer reading.close();
        return reading.pipe(w);
    }

    /// An object written from `reader`, read to its end, `part_bytes` in
    /// memory at a time (a multipart upload when it is longer than that).
    /// Nothing is at `key` unless the reader ended without failing: a
    /// reader that fails, even on its last read, leaves `key` as it was.
    /// Its type is octet-stream: what an item really is gets sniffed later.
    pub fn putFrom(self: *Client, scope: anytype, key: []const u8, reader: *std.Io.Reader, part_bytes: usize) Error!void {
        return self.items.putMultipart(scope, key, .{ .reader = reader, .content_type = "application/octet-stream", .part_bytes = part_bytes });
    }

    /// The whole object in the Scope. `error.NotFound` when it is not
    /// there; the comptime 1 GiB ceiling refuses anything larger before
    /// a byte of it is read.
    pub fn getObjectAlloc(self: *Client, scope: anytype, key: []const u8) Error![]const u8 {
        const object = try self.items.get(scope, key);
        return object.bytes.view();
    }

    /// The first `max` bytes of an object (fewer if it is shorter), held:
    /// a peek, never the whole of something large.
    pub fn getHead(self: *Client, scope: anytype, key: []const u8, max: u64) Error![]const u8 {
        const object = try self.items.getRange(scope, key, .{ .from = 0, .to = max - 1 });
        return object.bytes.view();
    }

    /// The object's size, or null when storage does not have it — the
    /// shape the dedup check and the upload verifier both want.
    pub fn headObject(self: *Client, scope: anytype, key: []const u8) Error!?u64 {
        const meta = self.items.head(scope, key) catch |err| switch (err) {
            error.NotFound => return null,
            else => return err,
        };
        return meta.len;
    }

    /// One page (up to 1,000 keys) under `prefix`; `cursor` is the
    /// previous page's `next`. The loop over pages is the caller's.
    pub fn list(self: *Client, scope: anytype, prefix: []const u8, cursor: ?[]const u8) Error!s3.Page {
        return self.items.list(scope, .{ .prefix = prefix, .cursor = cursor });
    }

    pub fn deleteObject(self: *Client, scope: anytype, key: []const u8) Error!void {
        return self.items.delete(scope, key);
    }

    pub fn presignGet(self: *Client, scope: anytype, key: []const u8, seconds: u32) Error![]const u8 {
        const items = if (self.public) |p| &p.items else &self.items;
        const link = try items.presign(scope, key, seconds);
        return link.url.view();
    }

    pub fn presignPut(self: *Client, scope: anytype, key: []const u8, seconds: u32) Error![]const u8 {
        const items = if (self.public) |p| &p.items else &self.items;
        const link = try items.presignPut(scope, key, seconds);
        return link.url.view();
    }
};
