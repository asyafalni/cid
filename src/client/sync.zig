//! push, clone, pull, checkout: moving history and content between the
//! local folder and the server. Content rides presigned URLs; history
//! rides the API. Every downloaded file is hash-verified before it lands.
//!
//! Pull fast-forwards when the folder has nothing unpushed, and otherwise
//! REPLAYS the unpushed commits onto the server's new history: when both
//! sides touched different files this is automatic; when the same file
//! changed on both sides, pull lists the conflicts and a person decides
//! per path with 'cid checkout --mine|--theirs <path>' (invariant: nothing
//! is merged silently). Branches beyond the current one are untouched.

const std = @import("std");
const cache = @import("cache.zig");
const workspace = @import("workspace.zig");
const local = @import("local.zig");
const index_mod = @import("index.zig");
const scan = @import("scan.zig");
const remote_mod = @import("remote.zig");
const parallel = @import("../util/parallel.zig");
const Progress = @import("../util/progress.zig").Progress;

pub const Remote = remote_mod.Remote;

pub const Error = error{
    EmptyDataset,
    NoSuchRelease,
    ExportFailed,
    /// `--class` on a file dataset, which has no structured annotations.
    ClassOnFileDataset,
    FormatOnFileDataset,
    /// A subset that matches no item at the chosen position.
    EmptySubset,
    UnpushedCommits,
    StagedChanges,
    LocalChangesInTheWay,
    CorruptLocalState,
} || remote_mod.Error || remote_mod.TransferError || std.mem.Allocator.Error;

pub const PushOutcome = struct {
    pushed_commits: u32 = 0,
    uploaded_files: u32 = 0,
    /// Commits the server already held, from a push cut short after it
    /// was recorded there: counted as pushed now, and not sent again.
    settled: u32 = 0,
};

/// Uploads unpushed local commits: content first (only what the server
/// lacks), then the commits in one call. Re-running after any failure is
/// safe: uploads are idempotent by hash and the server records commits
/// all-or-nothing.
pub fn push(
    arena: std.mem.Allocator,
    io: std.Io,
    ws: *workspace.Workspace,
    cache_dir: std.Io.Dir,
    remote: *const Remote,
) Error!PushOutcome {
    const head = local.loadHead(arena, io, ws.cid_dir) catch return error.CorruptLocalState;
    if ((local.listUnpushed(arena, io, ws.cid_dir, local.readLastPushed(arena, io, ws.cid_dir)) catch
        return error.CorruptLocalState).len == 0) return .{};

    // The dataset may not exist on the server yet (init is local in this
    // build): create it from the folder's configuration.
    const server_head: ?[]const u8 = remote.head(arena, head.branch) catch |err| switch (err) {
        error.NoSuchDataset => made: {
            try remote.createDataset(arena, ws.config.git_url);
            break :made null;
        },
        else => return err,
    };
    // A push cut short after the server recorded it: those commits are
    // the server's already, and only the rest is sent.
    var outcome: PushOutcome = .{};
    if (server_head) |at| outcome.settled = try settle(arena, io, ws, remote, head.branch, at);
    const last_pushed = local.readLastPushed(arena, io, ws.cid_dir);
    const newest_first = local.listUnpushed(arena, io, ws.cid_dir, last_pushed) catch
        return error.CorruptLocalState;
    if (newest_first.len == 0) return outcome;
    // Oldest first for the wire.
    const unpushed = try arena.alloc(local.Commit, newest_first.len);
    for (unpushed, 0..) |*slot, i| slot.* = newest_first[newest_first.len - 1 - i];

    // Unique hashes across the unpushed adds, with their sizes (a map: a
    // push of 100k files must not compare every hash with every other).
    var sized: std.StringArrayHashMapUnmanaged(u64) = .empty;
    for (unpushed) |commit| {
        // By pointer: the key must point into the commit, not at a copy.
        for (commit.changes) |*ch| {
            if (ch.op != .add) continue;
            const slot = try sized.getOrPut(arena, &ch.hash_hex);
            if (!slot.found_existing) slot.value_ptr.* = ch.size;
        }
    }

    // Whatever the server already holds, whole files and the pieces of a
    // large one alike, is not asked for: re-running a push that stopped
    // half-way through a file carries on from there. Asked in chunks of
    // the server's limit per request.
    var missing: std.ArrayList(remote_mod.Remote.Missing) = .empty;
    var i: usize = 0;
    while (i < sized.count()) : (i += check_chunk) {
        const end = @min(i + check_chunk, sized.count());
        try missing.appendSlice(arena, try remote.checkHashes(arena, sized.keys()[i..end], sized.values()[i..end]));
    }
    var upload_bytes: u64 = 0;
    for (missing.items) |m| {
        const size = sized.get(m.hash) orelse return error.CorruptLocalState;
        upload_bytes += if (m.url != null) size else @min(size, (m.part_size orelse 0) * (if (m.parts) |ps| ps.len else 0));
    }
    if (remote.progress) |p| p.begin("Uploading", missing.items.len, upload_bytes);
    defer if (remote.progress) |p| p.end();
    // Several at once first; anything that failed (a damaged cache copy,
    // an expired URL, a dropped connection) is then dealt with alone below.
    const done = try arena.alloc(bool, missing.items.len);
    @memset(done, false);
    parallel.each(io, missing.items.len, &UploadJob{ .io = io, .cache_dir = cache_dir, .missing = missing.items, .sized = &sized, .progress = remote.progress, .done = done });
    for (missing.items, done) |first, uploaded| {
        if (uploaded) {
            outcome.uploaded_files += 1;
            continue;
        }
        const size = sized.get(first.hash) orelse return error.CorruptLocalState;
        // Presigned URLs live 15 minutes, and a long push outlives the
        // later ones: when an upload fails, the server is asked again for
        // what it still lacks of this file (fresh URLs, only the missing
        // pieces), a few times before giving up.
        var m = first;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            if (remote_mod.uploadFromCache(arena, io, cache_dir, size, m, remote.progress)) |_| {
                break;
            } else |err| switch (err) {
                // The cached copy changed after `cid add`: cache the file
                // again from the folder, if it still holds those bytes.
                error.CacheDamaged => {
                    if (attempt > 0) return err;
                    try recache(io, ws, cache_dir, unpushed, m.hash);
                },
                error.TransferFailed => if (attempt >= upload_attempts) return err,
                else => return err,
            }
            const again = try remote.checkHashes(arena, &.{m.hash}, &.{size});
            if (again.len == 0) break; // everything arrived after all
            m = again[0];
        }
        outcome.uploaded_files += 1;
    }

    try remote.push(arena, head.branch, unpushed);
    outcome.pushed_commits = @intCast(unpushed.len);
    local.writeLastPushed(io, ws.cid_dir, &unpushed[unpushed.len - 1].id.toString()) catch
        return error.CorruptLocalState;
    // Pushed, so their history is the server's now: .cid/commits/ holds
    // only what is not pushed. A file left behind would be taken for an
    // unpushed commit once the folder sits on an older commit (checkout).
    for (unpushed) |c| deleteCommitFile(io, ws, c.id);
    return outcome;
}

pub const CloneOutcome = struct {
    files: u32,
    downloaded: u32,
    head_commit: []const u8,
    /// The release the folder sits at, when one was used.
    release: ?[]const u8,
    /// Items at that position before a subset was taken; equals `files`
    /// for a full clone.
    total: u32,
};

/// Fills an empty folder and writes `.cid/`. The default is the newest
/// release ("defaults that just work"); a dataset without releases gives
/// the branch head. `want_release` pins a specific one.
pub fn clone(
    arena: std.mem.Allocator,
    io: std.Io,
    dest_dir: std.Io.Dir,
    cache_dir: std.Io.Dir,
    remote: *const Remote,
    address: []const u8,
    want_release: ?[]const u8,
    want_format: ?[]const u8,
    subset: workspace.Subset,
) Error!CloneOutcome {
    const info = try remote.info(arena);
    if (subset.class.len > 0 and !std.mem.eql(u8, info.kind, "annotated")) return error.ClassOnFileDataset;
    // A format asked of a dataset that has none was taken in silence, and
    // the folder then remembered a format it never had.
    if (want_format) |f| if (!std.mem.eql(u8, f, "files") and !std.mem.eql(u8, info.kind, "annotated")) return error.FormatOnFileDataset;
    const format: []const u8 = want_format orelse
        (if (std.mem.eql(u8, info.kind, "annotated")) info.default_format else "files");
    const head_commit = (try remote.head(arena, "main")) orelse return error.EmptyDataset;

    var at_commit: []const u8 = head_commit;
    var at_release: ?[]const u8 = null;
    const releases = try remote.releases(arena);
    if (want_release) |wanted| {
        for (releases) |r| {
            if (std.mem.eql(u8, r.name, wanted)) {
                at_commit = r.commit;
                at_release = r.name;
                break;
            }
        }
        if (at_release == null) return error.NoSuchRelease;
    } else for (releases) |r| {
        // The newest release made on main (newest first). One made on a
        // branch is a draft's: cloned by name, never by default, so nobody
        // who asked for "the dataset" is handed work in progress.
        if (!std.mem.eql(u8, r.branch, "main")) continue;
        at_commit = r.commit;
        at_release = r.name;
        break;
    }

    const position = try subsetItems(arena, remote, subset, at_commit);
    const items = position.items;
    if (items.len == 0 and subset.active()) return error.EmptySubset;

    workspace.initFull(arena, io, dest_dir, address, info.git_url, info.kind, format, subset) catch
        return error.CorruptLocalState;
    var ws = workspace.open(arena, io, dest_dir) catch return error.CorruptLocalState;

    const downloaded = (try materialize(arena, io, &ws, cache_dir, remote, items)).downloaded;
    try generateExport(arena, io, &ws, remote, at_commit);

    try setPosition(io, &ws, "main", at_commit);
    // Server history reaches the branch head even when the folder sits at
    // an older release; 'cid pull' moves up to it.
    local.writeLastPushed(io, ws.cid_dir, head_commit) catch return error.CorruptLocalState;
    return .{
        .files = @intCast(items.len),
        .total = @intCast(position.total),
        .downloaded = downloaded,
        .head_commit = at_commit,
        .release = at_release,
    };
}

pub const PullOutcome = union(enum) {
    already_up_to_date,
    fast_forwarded: struct { files_changed: u32, head_commit: []const u8 },
    replayed: struct { commits: u32, files_changed: u32, head_commit: []const u8 },
    /// Same files changed on both sides; a person decides per path.
    conflicts: []const Conflict,
};

pub const Choice = enum { undecided, mine, theirs };
pub const Conflict = struct { path: []const u8, choice: Choice };

/// Brings the folder up to the server head. With unpushed commits it
/// replays them on top; overlapping file changes become conflicts that
/// must each be decided before the pull completes.
pub fn pull(
    arena: std.mem.Allocator,
    io: std.Io,
    ws: *workspace.Workspace,
    cache_dir: std.Io.Dir,
    remote: *const Remote,
) Error!PullOutcome {
    const head = local.loadHead(arena, io, ws.cid_dir) catch return error.CorruptLocalState;
    const server_head = (try remote.head(arena, head.branch)) orelse return error.EmptyDataset;
    // Commits of this folder the server recorded in a push that was cut
    // short are its history, not something to replay on top of itself.
    _ = try settle(arena, io, ws, remote, head.branch, server_head);
    if (head.commit) |c| {
        if (std.mem.eql(u8, &c.toString(), server_head)) {
            deletePullState(io, ws);
            return .already_up_to_date;
        }
    }
    if (try stagedCount(arena, io, ws) > 0) return error.StagedChanges;

    const last_pushed = local.readLastPushed(arena, io, ws.cid_dir);
    const unpushed_newest_first = local.listUnpushed(arena, io, ws.cid_dir, last_pushed) catch
        return error.CorruptLocalState;

    if (unpushed_newest_first.len == 0) {
        const items = (try subsetItems(arena, remote, workspace.Subset.of(ws.config), server_head)).items;
        const changed = (try materialize(arena, io, ws, cache_dir, remote, items)).changed;
        try generateExport(arena, io, ws, remote, server_head);
        try setPosition(io, ws, head.branch, server_head);
        local.writeLastPushed(io, ws.cid_dir, server_head) catch return error.CorruptLocalState;
        deletePullState(io, ws);
        return .{ .fast_forwarded = .{ .files_changed = changed, .head_commit = server_head } };
    }

    // Replay. Oldest first.
    const unpushed = try arena.alloc(local.Commit, unpushed_newest_first.len);
    for (unpushed, 0..) |*slot, i| slot.* = unpushed_newest_first[unpushed_newest_first.len - 1 - i];

    const server_state = try remote.state(arena, server_head);
    const base_state: []const remote_mod.Remote.StateItem = if (last_pushed) |base|
        try remote.state(arena, base)
    else
        &.{};

    // What each side changed since the common base.
    var server_changed: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (server_state) |item| {
        const in_base = findState(base_state, item.path);
        if (in_base == null or !std.mem.eql(u8, in_base.?.hash, item.hash))
            try server_changed.put(arena, item.path, {});
    }
    for (base_state) |item| {
        if (findState(server_state, item.path) == null)
            try server_changed.put(arena, item.path, {});
    }

    const LocalChange = union(enum) { add: struct { hash_hex: [64]u8, size: u64 }, delete };
    var local_map: std.StringArrayHashMapUnmanaged(LocalChange) = .empty;
    for (unpushed) |commit| {
        for (commit.changes) |ch| {
            switch (ch.op) {
                .add => try local_map.put(arena, ch.path, .{ .add = .{ .hash_hex = ch.hash_hex, .size = ch.size } }),
                .delete => try local_map.put(arena, ch.path, .delete),
            }
        }
    }

    // Conflicts: both sides changed the path, differently. Identical
    // changes resolve themselves.
    var conflicts: std.StringArrayHashMapUnmanaged(Choice) = .empty;
    for (local_map.keys()) |path| {
        if (server_changed.get(path) == null) continue;
        const server_item = findState(server_state, path);
        const same = switch (local_map.get(path).?) {
            .add => |a| server_item != null and std.mem.eql(u8, server_item.?.hash, &a.hash_hex),
            .delete => server_item == null,
        };
        if (same) {
            _ = local_map.swapRemove(path);
        } else {
            try conflicts.put(arena, path, .undecided);
        }
    }

    // Fold in earlier decisions for paths still in conflict.
    if (loadPullState(arena, io, ws)) |prior| {
        for (prior) |c| {
            if (conflicts.getPtr(c.path)) |slot| slot.* = c.choice;
        }
    }

    var undecided: usize = 0;
    for (conflicts.values()) |choice| {
        if (choice == .undecided) undecided += 1;
    }
    if (undecided > 0) {
        try savePullState(arena, io, ws, conflicts);
        const out = try arena.alloc(Conflict, conflicts.count());
        for (out, conflicts.keys(), conflicts.values()) |*slot, path, choice| {
            slot.* = .{ .path = path, .choice = choice };
        }
        return .{ .conflicts = out };
    }

    // Decided: 'theirs' drops the local change for that path.
    for (conflicts.keys(), conflicts.values()) |path, choice| {
        if (choice == .theirs) _ = local_map.swapRemove(path);
    }

    // Target tree = server state overridden by the surviving local changes.
    var target: std.StringArrayHashMapUnmanaged(remote_mod.Remote.StateItem) = .empty;
    for (server_state) |item| try target.put(arena, item.path, item);
    for (local_map.keys(), local_map.values()) |path, change| {
        switch (change) {
            .add => |a| try target.put(arena, path, .{ .path = path, .hash = try arena.dupe(u8, &a.hash_hex), .size = a.size }),
            .delete => _ = target.swapRemove(path),
        }
    }
    // In path order, as every state is: materialize finds paths by binary
    // search, and a local file appended out of order was missed, then
    // deleted from the folder as if it had left the version.
    const SortCtx = struct {
        keys: [][]const u8,
        pub fn lessThan(c: @This(), a: usize, b: usize) bool {
            return std.mem.order(u8, c.keys[a], c.keys[b]) == .lt;
        }
    };
    target.sort(SortCtx{ .keys = target.keys() });
    const changed = (try materialize(arena, io, ws, cache_dir, remote, target.values())).changed;

    // Rewrite the unpushed commits onto the new base: strip dropped paths,
    // skip commits that became empty, remint ids strictly after the server
    // head so ordering holds.
    const Uuid = @import("../util/uuid7.zig").Uuid;
    var prev = Uuid.parse(server_head) catch return error.CorruptLocalState;
    var kept: u32 = 0;
    for (unpushed) |commit| {
        var kept_changes: std.ArrayList(local.Change) = .empty;
        for (commit.changes) |ch| {
            const still_mine = switch (local_map.get(ch.path) orelse continue) {
                .add => |a| ch.op == .add and std.mem.eql(u8, &a.hash_hex, &ch.hash_hex),
                .delete => ch.op == .delete,
            };
            // Keep only the final surviving change for each path, in the
            // commit where it was made last.
            if (still_mine) try kept_changes.append(arena, ch);
        }
        deleteCommitFile(io, ws, commit.id);
        if (kept_changes.items.len == 0) continue;
        const new_id = Uuid.nextAfter(io, prev);
        const rewritten: local.Commit = .{
            .id = new_id,
            .parent = prev,
            .branch = commit.branch,
            .author = commit.author,
            .authored_at_ms = commit.authored_at_ms,
            .message = commit.message,
            .changes = kept_changes.items,
        };
        local.saveCommit(arena, io, ws.cid_dir, rewritten) catch return error.CorruptLocalState;
        prev = new_id;
        kept += 1;
    }

    local.saveHead(io, ws.cid_dir, .{ .branch = head.branch, .commit = prev }) catch
        return error.CorruptLocalState;
    local.writeLastPushed(io, ws.cid_dir, server_head) catch return error.CorruptLocalState;

    // The replayed commits' changes are part of the folder again: tracked
    // must reflect them (materialize already wrote the merged tree).
    deletePullState(io, ws);
    return .{ .replayed = .{ .commits = kept, .files_changed = changed, .head_commit = server_head } };
}

/// 'cid checkout --mine|--theirs <path>': records one decision for a
/// conflicted pull. Returns how many paths are still undecided.
/// Records a person's decision on one listed conflict, of the pull or
/// the merge in progress (`cid checkout --mine|--theirs <path>`).
pub fn decide(
    arena: std.mem.Allocator,
    io: std.Io,
    ws: *workspace.Workspace,
    path: []const u8,
    choice: Choice,
) Error!union(enum) { remaining: usize, no_conflicts, unknown_path } {
    const kind: StateKind, const prior = if (loadPullState(arena, io, ws)) |p|
        .{ .pull, p }
    else if (loadMerge(arena, io, ws)) |m|
        .{ .merge, m.conflicts }
    else
        return .no_conflicts;
    var map: std.StringArrayHashMapUnmanaged(Choice) = .empty;
    for (prior) |c| try map.put(arena, c.path, c.choice);
    const slot = map.getPtr(path) orelse return .unknown_path;
    slot.* = choice;
    switch (kind) {
        .pull => try savePullState(arena, io, ws, map),
        .merge => try saveMerge(arena, io, ws, loadMerge(arena, io, ws).?.branch, map),
    }
    var remaining: usize = 0;
    for (map.values()) |c| {
        if (c == .undecided) remaining += 1;
    }
    return .{ .remaining = remaining };
}

const StateKind = enum { pull, merge };

/// A merge into main that stopped on conflicts, waiting for decisions:
/// mine keeps main's version, theirs takes the branch's (as in git when
/// merging into main).
pub const MergeState = struct { branch: []const u8, conflicts: []const Conflict };

/// Records the conflicts a merge stopped on; decisions already taken for
/// the same branch are kept.
pub fn startMerge(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace, branch: []const u8, paths: []const []const u8) Error!void {
    var map: std.StringArrayHashMapUnmanaged(Choice) = .empty;
    if (loadMerge(arena, io, ws)) |prior| if (std.mem.eql(u8, prior.branch, branch)) {
        for (prior.conflicts) |c| if (c.choice != .undecided) try map.put(arena, c.path, c.choice);
    };
    for (paths) |p| if (!map.contains(p)) try map.put(arena, p, .undecided);
    try saveMerge(arena, io, ws, branch, map);
}

pub fn loadMerge(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace) ?MergeState {
    const text = ws.cid_dir.readFileAlloc(io, "merge-state", arena, .limited(16 * 1024 * 1024)) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.next() orelse return null;
    if (!std.mem.startsWith(u8, header, "cid-merge 1 ")) return null;
    var out: std.ArrayList(Conflict) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return null;
        const choice = std.meta.stringToEnum(Choice, line[0..tab]) orelse return null;
        out.append(arena, .{ .path = line[tab + 1 ..], .choice = choice }) catch return null;
    }
    return .{ .branch = header["cid-merge 1 ".len..], .conflicts = out.items };
}

fn saveMerge(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace, branch: []const u8, map: std.StringArrayHashMapUnmanaged(Choice)) Error!void {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "cid-merge 1 {s}\n", .{branch});
    for (map.keys(), map.values()) |path, choice| try out.print(arena, "{t}\t{s}\n", .{ choice, path });
    local.writeFileAtomic(io, ws.cid_dir, "merge-state", out.items) catch return error.CorruptLocalState;
}

pub fn finishMerge(io: std.Io, ws: *workspace.Workspace) void {
    ws.cid_dir.deleteFile(io, "merge-state") catch {};
}

pub fn pendingConflicts(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace) ?[]const Conflict {
    return loadPullState(arena, io, ws);
}

// --- pull-state: .cid/pull-state, one conflict per line -------------------

fn loadPullState(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace) ?[]const Conflict {
    const text = ws.cid_dir.readFileAlloc(io, "pull-state", arena, .limited(16 * 1024 * 1024)) catch return null;
    var out: std.ArrayList(Conflict) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.next() orelse return null;
    if (!std.mem.eql(u8, header, "cid-pull 1")) return null;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return null;
        const choice = std.meta.stringToEnum(Choice, line[0..tab]) orelse return null;
        out.append(arena, .{ .path = line[tab + 1 ..], .choice = choice }) catch return null;
    }
    return out.items;
}

fn savePullState(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace, map: std.StringArrayHashMapUnmanaged(Choice)) Error!void {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "cid-pull 1\n");
    for (map.keys(), map.values()) |path, choice| {
        try out.print(arena, "{t}\t{s}\n", .{ choice, path });
    }
    local.writeFileAtomic(io, ws.cid_dir, "pull-state", out.items) catch return error.CorruptLocalState;
}

fn deletePullState(io: std.Io, ws: *workspace.Workspace) void {
    ws.cid_dir.deleteFile(io, "pull-state") catch {};
}

fn clearCommitFiles(io: std.Io, ws: *workspace.Workspace) void {
    var dir = ws.cid_dir.openDir(io, "commits", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind == .file) dir.deleteFile(io, entry.name) catch {};
    }
}

/// Local commits the server already holds, made the server's here too:
/// how many. A push is recorded on the server in one transaction, and only
/// then noted in `.cid/` (invariant 16): killed in between, the folder
/// still called its commits unpushed, `cid push` was refused as behind
/// ("someone pushed since you pulled"), `cid pull` found nothing new, and
/// no command got out of it. Local and server commits share their ids, so
/// a local commit at the server's head, or in its history, is one that
/// push recorded: it and everything before it are pushed.
fn settle(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace, remote: *const Remote, branch: []const u8, server_head: []const u8) Error!u32 {
    const last_pushed = local.readLastPushed(arena, io, ws.cid_dir);
    if (last_pushed) |at| if (std.mem.eql(u8, at, server_head)) return 0; // nothing recorded since
    const newest_first = local.listUnpushed(arena, io, ws.cid_dir, last_pushed) catch return error.CorruptLocalState;
    if (newest_first.len == 0) return 0;
    // The usual case costs no request: the server's head is the last
    // commit of the push that was cut short.
    var found: ?usize = null;
    for (newest_first, 0..) |c, i| if (std.mem.eql(u8, &c.id.toString(), server_head)) {
        found = i;
        break;
    };
    // Someone pushed after it: look for it in the branch's history.
    if (found == null) {
        const theirs = try remote.log(arena, branch);
        var held: std.StringHashMapUnmanaged(void) = .empty;
        for (theirs) |c| try held.put(arena, c.id, {});
        for (newest_first, 0..) |c, i| if (held.contains(&c.id.toString())) {
            found = i;
            break;
        };
    }
    const at = found orelse return 0;
    local.writeLastPushed(io, ws.cid_dir, &newest_first[at].id.toString()) catch return error.CorruptLocalState;
    for (newest_first[at..]) |c| deleteCommitFile(io, ws, c.id);
    return @intCast(newest_first.len - at);
}

fn deleteCommitFile(io: std.Io, ws: *workspace.Workspace, id: anytype) void {
    var buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "commits/{s}", .{&id.toString()}) catch return;
    ws.cid_dir.deleteFile(io, name) catch {};
}

fn stagedCount(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace) Error!usize {
    const text = ws.cid_dir.readFileAlloc(io, "index", arena, .limited(256 * 1024 * 1024)) catch
        return error.CorruptLocalState;
    const idx = index_mod.Index.parse(arena, text) catch return error.CorruptLocalState;
    return idx.len();
}

/// Switches the folder to any commit, on `branch`. The same safety rules
/// as pull; a branch switch also moves where server history is rooted.
pub fn checkout(
    arena: std.mem.Allocator,
    io: std.Io,
    ws: *workspace.Workspace,
    cache_dir: std.Io.Dir,
    remote: *const Remote,
    branch: []const u8,
    commit_id: []const u8,
    move_root: bool,
) Error!u32 {
    const last_pushed = local.readLastPushed(arena, io, ws.cid_dir);
    const unpushed = local.listUnpushed(arena, io, ws.cid_dir, last_pushed) catch
        return error.CorruptLocalState;
    if (unpushed.len > 0) return error.UnpushedCommits;
    // Nothing is unpushed, so any commit file still here was pushed (a
    // folder from before push removed them): clear them, or the commit
    // checked out would read as unpushed.
    clearCommitFiles(io, ws);

    const items = (try subsetItems(arena, remote, workspace.Subset.of(ws.config), commit_id)).items;
    const changed = (try materialize(arena, io, ws, cache_dir, remote, items)).changed;
    try generateExport(arena, io, ws, remote, commit_id);
    try setPosition(io, ws, branch, commit_id);
    if (move_root)
        local.writeLastPushed(io, ws.cid_dir, commit_id) catch return error.CorruptLocalState;
    return changed;
}

const Position = struct {
    items: []const remote_mod.Remote.StateItem,
    /// Items at the position before the subset was taken.
    total: usize,
};

/// The items a folder holds at `commit_id`: all of them, or the subset
/// its config names, chosen by the server so a subset clone fetches only
/// what it keeps.
fn subsetItems(
    arena: std.mem.Allocator,
    remote: *const Remote,
    subset: workspace.Subset,
    commit_id: []const u8,
) Error!Position {
    const v = try remote.versionOf(arena, commit_id, .{ .split = subset.split, .class = subset.class });
    return .{ .items = v.items, .total = @intCast(v.total) };
}

/// Brings the working folder and tracked tree to exactly `items` (in path
/// order, bytewise, as states are): downloads what the cache lacks, places
/// changed files, removes tracked files that no longer exist. Only touched
/// files transfer. Refuses when an affected path carries local unstaged
/// edits.
/// Files written into the folder (or removed from it), and of those
/// contents how many came over the network rather than from the cache.
const Placed = struct { changed: u32, downloaded: u32 };

fn materialize(
    arena: std.mem.Allocator,
    io: std.Io,
    ws: *workspace.Workspace,
    cache_dir: std.Io.Dir,
    remote: *const Remote,
    items: []const remote_mod.Remote.StateItem,
) Error!Placed {
    if (std.debug.runtime_safety and items.len > 1) for (items[1..], items[0 .. items.len - 1]) |b, a| {
        std.debug.assert(std.mem.order(u8, a.path, b.path) == .lt);
    };
    var tracked = loadTracked(arena, io, ws) catch return error.CorruptLocalState;
    const files = scan.scanWorkdir(arena, io, ws.items_dir) catch return error.CorruptLocalState;

    // Safety first: an affected path with local edits stops everything.
    for (items) |item| {
        if (tracked.get(item.path)) |t| {
            if (std.mem.eql(u8, &t.hash_hex, item.hash)) continue; // unchanged
            if (findFile(files, item.path)) |f| {
                if (f.size != t.size or f.mtime_ns != t.mtime_ns) return error.LocalChangesInTheWay;
            }
        }
    }
    for (tracked.items()) |t| {
        if (findState(items, t.path) == null) {
            if (findFile(files, t.path)) |f| {
                if (f.size != t.size or f.mtime_ns != t.mtime_ns) return error.LocalChangesInTheWay;
            }
        }
    }

    // Download what the cache lacks, each content once, presigned in
    // chunks of the server's limit per request.
    var need: std.StringArrayHashMapUnmanaged(u64) = .empty;
    var need_bytes: u64 = 0;
    for (items) |item| {
        if (need.contains(item.hash) or remote_mod.inCache(io, cache_dir, item.hash)) continue;
        try need.put(arena, item.hash, item.size);
        need_bytes += item.size;
    }
    if (need.count() > 0) {
        if (remote.progress) |p| p.begin("Downloading", need.count(), need_bytes);
        defer if (remote.progress) |p| p.end();
        var i: usize = 0;
        while (i < need.count()) : (i += check_chunk) {
            const urls = try remote.downloads(arena, need.keys()[i..@min(i + check_chunk, need.count())]);
            // Several at once; whatever failed is tried again alone, and
            // fails the command if it fails again.
            const done = try arena.alloc(bool, urls.len);
            @memset(done, false);
            parallel.each(io, urls.len, &DownloadJob{ .io = io, .cache_dir = cache_dir, .urls = urls, .progress = remote.progress, .done = done });
            for (urls, done) |dl, ok| {
                if (!ok) try remote_mod.downloadToCache(arena, io, cache_dir, dl.hash, dl.url, remote.progress);
            }
        }
    }

    // Before anything is touched: a new file's place may be taken by a
    // folder, or one of its folders by a file, that this move does not
    // itself remove (something untracked, or a tracked file that stays).
    // That is the person's to move, and said while the folder is whole.
    for (items) |item| {
        const unchanged = if (tracked.get(item.path)) |t| std.mem.eql(u8, &t.hash_hex, item.hash) else false;
        if (unchanged) continue;
        // Files on disk under `item.path/`: the scan is sorted, so they sit
        // together, from the first path not below `item.path/`.
        const under = try std.fmt.allocPrint(arena, "{s}/", .{item.path});
        var lo: usize = 0;
        var hi: usize = files.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, files[mid].path, under) == .lt) lo = mid + 1 else hi = mid;
        }
        while (lo < files.len and std.mem.startsWith(u8, files[lo].path, under)) : (lo += 1) {
            const leaving = tracked.get(files[lo].path) != null and findState(items, files[lo].path) == null;
            if (!leaving) return error.LocalChangesInTheWay;
        }
        // A file on disk where one of its folders must be.
        var parent: []const u8 = item.path;
        while (std.mem.lastIndexOfScalar(u8, parent, '/')) |sep| {
            parent = parent[0..sep];
            if (findFile(files, parent) == null) continue;
            const leaving = tracked.get(parent) != null and findState(items, parent) == null;
            if (!leaving) return error.LocalChangesInTheWay;
        }
    }

    // Drop vanished files first, and the folders they leave empty: a path
    // that was a file in one version and a folder in the other (`a.txt`,
    // then `a.txt/part`) can only be placed once the old shape is gone.
    // Placed first, the new file met the old folder, and a checkout
    // between such versions stopped half done, blaming a hash check.
    var changed: u32 = 0;
    for (tracked.items()) |t| {
        if (findState(items, t.path) == null) {
            ws.items_dir.deleteFile(io, t.path) catch {};
            var parent: []const u8 = t.path;
            while (std.mem.lastIndexOfScalar(u8, parent, '/')) |sep| {
                parent = parent[0..sep];
                ws.items_dir.deleteDir(io, parent) catch break;
            }
            changed += 1;
        }
    }
    // What is still in a new file's way is not cid's to remove: a folder
    // where the file goes, or a file where one of its folders goes, holding
    // or being something this folder's history never had.
    for (items) |item| {
        const unchanged = if (tracked.get(item.path)) |t| std.mem.eql(u8, &t.hash_hex, item.hash) else false;
        if (unchanged) continue;
        if (ws.items_dir.statFile(io, item.path, .{})) |st| {
            if (st.kind == .directory) return error.LocalChangesInTheWay;
        } else |_| {}
        var parent: []const u8 = item.path;
        while (std.mem.lastIndexOfScalar(u8, parent, '/')) |sep| {
            parent = parent[0..sep];
            const st = ws.items_dir.statFile(io, parent, .{}) catch continue;
            if (st.kind != .directory) return error.LocalChangesInTheWay;
            break; // a folder here means its own parents are folders too
        }
    }

    // Place changed and new files; rebuild tracked.
    var new_tracked = index_mod.Tracked.init(arena);
    for (items) |item| {
        const before = tracked.get(item.path);
        const unchanged = if (before) |t| std.mem.eql(u8, &t.hash_hex, item.hash) else false;
        if (!unchanged) {
            try remote_mod.placeFromCache(io, cache_dir, item.hash, ws.items_dir, item.path);
            changed += 1;
        }
        var entry: index_mod.TrackedEntry = .{ .path = item.path, .hash_hex = undefined, .size = 0, .mtime_ns = 0 };
        if (ws.items_dir.statFile(io, item.path, .{})) |stat| {
            entry.size = stat.size;
            entry.mtime_ns = @intCast(stat.mtime.nanoseconds);
        } else |_| {
            // Untouched by this move and deleted here by hand: it stays
            // deleted, a local change `cid status` goes on showing, not a
            // reason to call the folder's state unreadable.
            const t = before orelse return error.CorruptLocalState;
            if (!unchanged) return error.CorruptLocalState;
            entry.size = t.size;
            entry.mtime_ns = t.mtime_ns;
        }
        @memcpy(&entry.hash_hex, item.hash);
        new_tracked.put(entry) catch return error.CorruptLocalState;
    }

    saveTracked(arena, io, ws, &new_tracked) catch return error.CorruptLocalState;
    local.writeFileAtomic(io, ws.cid_dir, "index", "cid-index 1\n") catch return error.CorruptLocalState;
    return .{ .changed = changed, .downloaded = @intCast(need.count()) };
}

const DownloadJob = struct {
    io: std.Io,
    cache_dir: std.Io.Dir,
    urls: []const remote_mod.Remote.Download,
    progress: ?*Progress,
    done: []bool,

    pub fn run(self: *const DownloadJob, arena: std.mem.Allocator, i: usize) void {
        const dl = self.urls[i];
        remote_mod.downloadToCache(arena, self.io, self.cache_dir, dl.hash, dl.url, self.progress) catch return;
        self.done[i] = true;
    }
};

const UploadJob = struct {
    io: std.Io,
    cache_dir: std.Io.Dir,
    missing: []const remote_mod.Remote.Missing,
    sized: *const std.StringArrayHashMapUnmanaged(u64),
    progress: ?*Progress,
    done: []bool,

    pub fn run(self: *const UploadJob, arena: std.mem.Allocator, i: usize) void {
        const m = self.missing[i];
        const size = self.sized.get(m.hash) orelse return;
        remote_mod.uploadFromCache(arena, self.io, self.cache_dir, size, m, self.progress) catch return;
        self.done[i] = true;
    }
};

/// Annotated folders cloned with a format get their sidecar files
/// regenerated at every position change, and a .cidignore so the
/// generated files never look like local edits.
fn generateExport(
    arena: std.mem.Allocator,
    io: std.Io,
    ws: *workspace.Workspace,
    remote: *const Remote,
    commit_id: []const u8,
) Error!void {
    if (!std.mem.eql(u8, ws.config.kind, "annotated")) return;
    if (std.mem.eql(u8, ws.config.format, "files")) return;

    // Built on the server and streamed in, a file at a time: the folder
    // never holds the version's annotations in memory.
    var folder: ExportFolder = .{ .arena = arena, .io = io, .dir = ws.work_dir };
    defer folder.close();
    const subset = workspace.Subset.of(ws.config);
    remote.exportTo(arena, commit_id, ws.config.format, .{ .split = subset.split, .class = subset.class }, .{ .ctx = &folder, .write = ExportFolder.write }) catch |err| return switch (err) {
        // Written before its hash could be checked: the sidecars are void.
        error.ExportImpossible, error.Corrupt => error.ExportFailed,
        else => |e| e,
    };
    folder.close();
    if (folder.failed) return error.ExportFailed;

    var ignore: std.ArrayList(u8) = .empty;
    try ignore.appendSlice(arena, "# generated by cid; edits here are overwritten\n.cidignore\n");
    for (folder.tops.keys()) |top| try ignore.print(arena, "{s}\n", .{top});
    ws.work_dir.writeFile(io, .{ .sub_path = ".cidignore", .data = ignore.items }) catch
        return error.ExportFailed;
}

/// Writes an export's chunks into the folder: one file open at a time
/// (a file's chunks arrive together), each generated top-level name
/// noted for the .cidignore.
const ExportFolder = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    current: std.ArrayList(u8) = .empty,
    file: ?std.Io.File = null,
    fw: std.Io.File.Writer = undefined,
    buf: [64 * 1024]u8 = undefined,
    tops: std.StringArrayHashMapUnmanaged(void) = .empty,
    failed: bool = false,

    fn write(ctx: *anyopaque, path: []const u8, text: []const u8) anyerror!void {
        const self: *ExportFolder = @ptrCast(@alignCast(ctx));
        if (self.file == null or !std.mem.eql(u8, self.current.items, path)) {
            self.close();
            // Never outside the folder, whatever a path says.
            if (path.len == 0 or path[0] == '/' or std.mem.indexOf(u8, path, "..") != null) return self.fail();
            if (std.mem.lastIndexOfScalar(u8, path, '/')) |sep| self.dir.createDirPath(self.io, path[0..sep]) catch return self.fail();
            self.file = self.dir.createFile(self.io, path, .{ .truncate = true }) catch return self.fail();
            self.fw = self.file.?.writer(self.io, &self.buf);
            self.current.clearRetainingCapacity();
            try self.current.appendSlice(self.arena, path);
            const top = if (std.mem.indexOfScalar(u8, path, '/')) |i| path[0 .. i + 1] else path;
            if (!self.tops.contains(top)) try self.tops.put(self.arena, try self.arena.dupe(u8, top), {});
        }
        self.fw.interface.writeAll(text) catch return self.fail();
    }

    fn fail(self: *ExportFolder) anyerror {
        self.failed = true;
        return error.ExportFailed;
    }

    fn close(self: *ExportFolder) void {
        if (self.file) |f| {
            self.fw.interface.flush() catch {
                self.failed = true;
            };
            f.close(self.io);
            self.file = null;
        }
    }
};

// --------------------------------------------------------------------------
// Position bookkeeping: `.cid/HEAD` holds the commit this folder sits on —
// local and server commits share one id space, so after clone, pull or
// checkout it is simply the server commit. `.cid/last-pushed` marks where
// server history begins (no local files below it).
// --------------------------------------------------------------------------

fn setPosition(io: std.Io, ws: *workspace.Workspace, branch: []const u8, commit_id: []const u8) Error!void {
    const Uuid = @import("../util/uuid7.zig").Uuid;
    const id = Uuid.parse(commit_id) catch return error.CorruptLocalState;
    local.saveHead(io, ws.cid_dir, .{ .branch = branch, .commit = id }) catch
        return error.CorruptLocalState;
}

/// Copies a committed file back into the cache from the working folder,
/// when some path committed with `hash` still holds exactly those bytes.
fn recache(io: std.Io, ws: *workspace.Workspace, cache_dir: std.Io.Dir, commits: []const local.Commit, hash: []const u8) Error!void {
    for (commits) |commit| {
        for (commit.changes) |ch| {
            if (ch.op != .add or !std.mem.eql(u8, &ch.hash_hex, hash)) continue;
            const stored = cache.storeFile(io, ws.items_dir, ch.path, cache_dir, null) catch continue;
            if (std.mem.eql(u8, &stored.hash_hex, hash)) return;
        }
    }
    return error.CacheDamaged;
}

/// The server's limit on hashes per check-hashes or downloads request.
const check_chunk = 1000;

/// Uploads of one file tried before a push gives up (each with fresh URLs).
const upload_attempts = 3;

fn findFile(files: []const scan.FileInfo, path: []const u8) ?scan.FileInfo {
    return scan.findByPath(scan.FileInfo, files, path);
}

fn findState(items: []const remote_mod.Remote.StateItem, path: []const u8) ?remote_mod.Remote.StateItem {
    return scan.findByPath(remote_mod.Remote.StateItem, items, path);
}

fn loadTracked(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace) !index_mod.Tracked {
    const text = try ws.cid_dir.readFileAlloc(io, "tracked", arena, .limited(256 * 1024 * 1024));
    return index_mod.Tracked.parse(arena, text);
}

fn saveTracked(arena: std.mem.Allocator, io: std.Io, ws: *workspace.Workspace, tracked: *index_mod.Tracked) !void {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try tracked.serialize(&aw.writer);
    try local.writeFileAtomic(io, ws.cid_dir, "tracked", aw.writer.buffered());
}
