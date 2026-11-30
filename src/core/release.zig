//! Releases: tagging a commit with a manifest, and verifying that a
//! release can be rebuilt exactly (invariants 5 and 6). Used by the
//! server's tag route and by `cid admin verify`.
//!
//! The manifest is stored as the canonical text stream itself
//! (manifests/<dataset_id>/<commit_id>.manifest), which is what the hash
//! covers, written in one streamed pass over history (version.zig) at any
//! size. The release's browse index (.v5.items.parquet, .v5.anns.parquet) sits
//! beside it, written in the same pass by the server: derived,
//! rebuildable, never hashed, so it cannot break a release.

const std = @import("std");
const dbx = @import("../store/db.zig");
const blob = @import("../store/blob.zig");
const version = @import("version.zig");
const Uuid = @import("../util/uuid7.zig").Uuid;
const hash = @import("../util/hash.zig");

pub const Error = error{
    NoSuchCommit,
    ReleaseExists,
    BadName,
    BadAnnotationText,
    Db,
    Storage,
    OutOfMemory,
};

/// Release names: what you would tag in git. No slashes, no control
/// characters, never shaped like a commit id, and starting with a letter
/// or digit: "-l" or "--list" is an option someone typed, and a release
/// never moves, so it must never become one.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 100) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |ch| switch (ch) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    if (Uuid.parse(name)) |_| return false else |_| {}
    return true;
}

fn mapVersion(err: version.Error) Error {
    return switch (err) {
        error.NoSuchCommit => error.NoSuchCommit,
        error.BadAnnotationText => error.BadAnnotationText,
        error.OutOfMemory => error.OutOfMemory,
        error.Db => error.Db,
        error.WriteFailed => error.Storage,
    };
}

pub fn manifestKey(arena: std.mem.Allocator, dataset_id: []const u8, commit_id: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(arena, "manifests/{s}/{s}.manifest", .{ dataset_id, commit_id }) catch
        error.OutOfMemory;
}

pub const Created = struct {
    name: []const u8,
    commit_id: []const u8,
    manifest_hash: [64]u8,
    items: u64,
};

/// Where a release's work happens: the allocator each streamed batch
/// takes and gives back, and a folder for the manifest on its way to
/// storage.
pub const Work = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    /// The browse index lines, written in the same pass when given (the
    /// server turns them into the release's Parquet index).
    items: ?*std.Io.Writer = null,
    annotations: ?*std.Io.Writer = null,
    /// Where the pass processes a batch while the next is fetched
    /// (version.Outputs.fan_io); null, one after the other.
    fan_io: ?std.Io = null,
};

/// Tags `commit_id` as release `name`: streams the manifest to a file
/// while hashing it, uploads the file, then inserts the release ref
/// (which can never move again). Memory stays one batch deep at any size.
pub fn create(
    arena: std.mem.Allocator,
    work: Work,
    db: *dbx.sql.Db,
    scope: anytype,
    s3: *blob.Client,
    dataset_id: []const u8,
    name: []const u8,
    commit_id: []const u8,
    /// The release's own words, or null: kept with it, never changed.
    notes: ?[]const u8,
) Error!Created {
    if (!validName(name)) return error.BadName;
    const existing = db.rawOne(i64, scope, "SELECT 1::bigint FROM refs WHERE dataset_id = $1::uuid AND name = $2", .{ dataset_id, name }) catch return error.Db;
    if (existing != null) return error.ReleaseExists;

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(work.io, work.dir) catch return error.Storage;
    const path = std.fmt.allocPrint(arena, "{s}/{s}.manifest", .{ work.dir, commit_id }) catch return error.OutOfMemory;
    defer cwd.deleteFile(work.io, path) catch {};
    const t0 = std.Io.Timestamp.now(work.io, .awake);
    const written = blk: {
        var file = cwd.createFile(work.io, path, .{ .truncate = true }) catch return error.Storage;
        defer file.close(work.io);
        var buf: [64 * 1024]u8 = undefined;
        var fw = file.writer(work.io, &buf);
        break :blk version.pass(work.gpa, db, scope, dataset_id, commit_id, .{
            .manifest = &fw.interface,
            .items = work.items,
            .annotations = work.annotations,
            .fan_io = work.fan_io,
            .stats = true,
        }) catch |err| return mapVersion(err);
    };

    const t1 = std.Io.Timestamp.now(work.io, .awake);
    const key = try manifestKey(arena, dataset_id, commit_id);
    s3.putFile(scope, work.io, key, path) catch return error.Storage;
    const t2 = std.Io.Timestamp.now(work.io, .awake);

    // What changed since the release before it, kept with the release so
    // the dataset repository can say so: the newest release whose commit
    // is older, as the background worker's prepared diff takes it. The
    // first release has none and keeps no counts.
    const Previous = struct {
        pub const nilo_table = .projection;
        name: []const u8,
        commit_id: []const u8,
    };
    const previous = db.rawOne(Previous, scope, "SELECT name, commit_id::text AS commit_id FROM refs " ++
        "WHERE dataset_id = $1::uuid AND kind = 'release' AND commit_id < $2::uuid ORDER BY commit_id DESC LIMIT 1", .{ dataset_id, commit_id }) catch return error.Db;
    const changes: ?[]const u8 = if (previous) |p|
        version.changes(db, scope, dataset_id, p.commit_id, commit_id) catch |err| return mapVersion(err)
    else
        null;
    const t3 = std.Io.Timestamp.now(work.io, .awake);
    std.log.scoped(.release).info("{s}: history pass {d} ms, manifest stored {d} ms, changes since the release before {d} ms", .{
        name, ms(t0, t1), ms(t1, t2), ms(t2, t3),
    });

    _ = db.exec(
        scope,
        // The card as it is now, kept with the release: re-rendering this
        // release later cannot pick up an edited card.
        "INSERT INTO refs (dataset_id, name, kind, commit_id, manifest_path, manifest_hash, card, changes_from, changes, notes) " ++
            "VALUES ($1::uuid, $2, 'release', $3::uuid, $4, decode($5, 'hex'), " ++
            "(SELECT body FROM dataset_cards WHERE dataset_id = $1::uuid), $6, $7::jsonb, $8)",
        .{ dataset_id, name, commit_id, key, @as([]const u8, &written.hash_hex.?), if (previous) |p| @as(?[]const u8, p.name) else null, changes, notes },
    ) catch return error.Db;
    return .{ .name = name, .commit_id = commit_id, .manifest_hash = written.hash_hex.?, .items = written.items };
}

fn ms(a: std.Io.Timestamp, b: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(a.durationTo(b).nanoseconds, std.time.ns_per_ms));
}

pub const VerifyProblem = enum {
    recomputed_hash_differs, // history under the cutoff changed: corruption
    stored_manifest_differs, // the stored manifest object was tampered with
    stored_manifest_missing,
    item_missing_from_storage,
};

pub const VerifyResult = struct {
    ok: bool,
    items: u64,
    /// Items whose bytes were purged (docs/data-model.md): the release is
    /// "intact except N purged items", which is not a verification failure.
    purged: usize = 0,
    problems: []const VerifyProblem,
};

const RefRow = struct {
    pub const nilo_table = .projection;
    commit_id: []const u8,
    manifest_path: []const u8,
    manifest_hash: []const u8,
};

/// Rebuilds the release from history and checks everything that must
/// still match: the recomputed canonical hash against the recorded one,
/// the stored manifest's bytes (hashed as they stream in), and every
/// referenced item's presence, a batch at a time.
pub fn verify(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    db: *dbx.sql.Db,
    scope: anytype,
    s3: *blob.Client,
    dataset_id: []const u8,
    release_name: []const u8,
) Error!VerifyResult {
    const ref = (db.rawOne(
        RefRow,
        scope,
        "SELECT commit_id::text AS commit_id, manifest_path, " ++
            "encode(manifest_hash, 'hex') AS manifest_hash FROM refs " ++
            "WHERE dataset_id = $1::uuid AND name = $2 AND kind = 'release'",
        .{ dataset_id, release_name },
    ) catch return error.Db) orelse return error.NoSuchCommit;
    var problems: std.ArrayList(VerifyProblem) = .empty;

    const Presence = struct {
        arena: std.mem.Allocator,
        db: *dbx.sql.Db,
        s3: *blob.Client,
        scope: @TypeOf(scope),
        purged: usize = 0,
        missing: bool = false,
        failed: ?Error = null,

        fn visit(ctx: *anyopaque, hashes: []const []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.missing) return true; // one is enough; the hash still needs the rest
            for (hashes) |h| {
                var key_buf: [96]u8 = undefined;
                const key = std.fmt.bufPrint(&key_buf, "items/" ++ hash.name ++ "/{s}/{s}/{s}", .{ h[0..2], h[2..4], h }) catch {
                    self.failed = error.Storage;
                    return false;
                };
                const present = self.s3.headObject(self.scope, key) catch {
                    self.failed = error.Storage;
                    return false;
                };
                if (present != null) continue;
                const tomb = self.db.rawOne(i64, self.scope, "SELECT 1::bigint FROM purged_items WHERE item_hash = decode($1, 'hex')", .{h}) catch {
                    self.failed = error.Db;
                    return false;
                };
                if (tomb == null) {
                    self.missing = true;
                    return true;
                }
                self.purged += 1;
            }
            return true;
        }
    };
    var presence: Presence = .{ .arena = arena, .db = db, .s3 = s3, .scope = scope };

    // One pass: the manifest rebuilt (hashed, then discarded) and every
    // item's presence checked as its batch goes by, up to the first one
    // missing (one is enough to fail; the hash still needs every row).
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const rebuilt = version.pass(gpa, db, scope, dataset_id, ref.commit_id, .{
        .manifest = &discard.writer,
        .hashes = .{ .ctx = &presence, .visit = Presence.visit },
    }) catch |err| return mapVersion(err);
    if (presence.failed) |err| return err;
    if (!std.mem.eql(u8, &rebuilt.hash_hex.?, ref.manifest_hash))
        problems.append(arena, .recomputed_hash_differs) catch return error.OutOfMemory;
    if (presence.missing) problems.append(arena, .item_missing_from_storage) catch return error.OutOfMemory;

    var buf: [64 * 1024]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(hash.Hasher) = .initHasher(hash.init(), &buf);
    if (s3.streamTo(scope, ref.manifest_path, &hashing.writer)) |_| {
        hashing.writer.flush() catch return error.Storage;
        if (!std.mem.eql(u8, &hash.hexOf(&hashing.hasher), ref.manifest_hash))
            problems.append(arena, .stored_manifest_differs) catch return error.OutOfMemory;
    } else |_| {
        problems.append(arena, .stored_manifest_missing) catch return error.OutOfMemory;
    }

    return .{ .ok = problems.items.len == 0, .items = rebuilt.items, .purged = presence.purged, .problems = problems.items };
}

test "release names" {
    try std.testing.expect(validName("v1.0.0"));
    try std.testing.expect(validName("2026-10-01_nightly"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("v1/0"));
    try std.testing.expect(!validName("has space"));
    try std.testing.expect(!validName("01a0f5e3-49a3-7ae3-a919-41a8a5666c35")); // commit-shaped
    try std.testing.expect(!validName("-l")); // an option, not a name
    try std.testing.expect(!validName("--list"));
    try std.testing.expect(!validName(".hidden"));
}
