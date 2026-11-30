//! Folder scan: every regular file under the working folder, with size and
//! mtime, sorted by path. `.cid/` is never scanned. `.cidignore` (same
//! spirit as .gitignore, deliberately smaller) excludes files: one pattern
//! per line — an exact path, a `dir/` prefix, or a `*.ext` suffix;
//! comments with #. Generated export sidecars ride on this.

const std = @import("std");
const pathpattern = @import("../util/pathpattern.zig");
const index_mod = @import("index.zig");

pub const FileInfo = struct {
    path: []const u8,
    size: u64,
    mtime_ns: i64,
};

pub const Error = error{BadPath} || std.mem.Allocator.Error ||
    std.Io.Dir.SelectiveWalker.Error || std.Io.Dir.StatFileError;

pub fn scanWorkdir(arena: std.mem.Allocator, io: std.Io, work_dir: std.Io.Dir) Error![]FileInfo {
    return scanWorkdirAside(arena, io, work_dir, null);
}

/// What a scan sets aside instead of listing as files, each sorted: said
/// by `cid add` and `cid status`, never dropped in silence and never an
/// error of the whole folder.
pub const Aside = struct {
    /// Symbolic links (cid stores files, never links).
    links: std.ArrayList([]const u8) = .empty,
    /// Files whose names cid cannot store: a tab, a line break or another
    /// control character in the path (its own lists are lines of
    /// tab-separated fields, and such a name is nearly always a mistake).
    /// Each is spelled so it can be printed (`printable`).
    unnamed: std.ArrayList([]const u8) = .empty,
    /// Lines of `.cidignore` that are none of its three forms
    /// (`pathpattern.known`): they leave nothing out, and are said.
    unknown_rules: std.ArrayList([]const u8) = .empty,
};

/// A path with its control characters spelled out (`\t`, `\n`, `\x1b`),
/// so a name that cannot be stored can still be shown, on one line.
pub fn printable(arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |ch| switch (ch) {
        '\t' => try out.appendSlice(arena, "\\t"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        else => if (ch < 0x20 or ch == 0x7f) try out.print(arena, "\\x{x:0>2}", .{ch}) else try out.append(arena, ch),
    };
    return out.items;
}

/// The same scan, also naming in `aside` what it met and does not list
/// (and `.cidignore` does not leave out). cid stores files, never links,
/// and a link is not followed: what it points at may be another tool's
/// read-only store, or a folder that leads back here. So a link is never
/// a file to this scan; it is said, by `cid add` and `cid status`, never
/// dropped in silence (a DVC folder checked out as links once imported as
/// an empty dataset). A file whose name holds a control character is set
/// aside the same way: one such file anywhere in the folder used to fail
/// every scan, and `cid status` then called `.cid/` unreadable.
pub fn scanWorkdirAside(arena: std.mem.Allocator, io: std.Io, work_dir: std.Io.Dir, aside: ?*Aside) Error![]FileInfo {
    var out: std.ArrayList(FileInfo) = .empty;
    const ignore = loadIgnore(arena, io, work_dir);
    if (aside) |a| for (ignore) |line| {
        if (!pathpattern.known(line)) try a.unknown_rules.append(arena, try printable(arena, line));
    };

    var walker = try work_dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                // Never descend into cid's own state, nor ignored trees.
                if (entry.depth() == 1 and std.mem.eql(u8, entry.basename, ".cid")) continue;
                if (ignoredDir(ignore, entry.path)) continue;
                try walker.enter(io, entry);
            },
            .file => {
                if (ignored(ignore, entry.path)) continue;
                if (!index_mod.validPath(entry.path)) {
                    if (aside) |a| try a.unnamed.append(arena, try printable(arena, entry.path));
                    continue;
                }
                const stat = try entry.dir.statFile(io, entry.basename, .{});
                try out.append(arena, .{
                    .path = try arena.dupe(u8, entry.path),
                    .size = stat.size,
                    .mtime_ns = @intCast(stat.mtime.nanoseconds),
                });
            },
            .sym_link => if (aside) |a| {
                if (ignored(ignore, entry.path) or ignoredDir(ignore, entry.path)) continue;
                try a.links.append(arena, try arena.dupe(u8, entry.path));
            },
            else => {}, // sockets, devices and the like are no dataset's files
        }
    }

    if (aside) |a| inline for (.{ &a.links, &a.unnamed }) |list| std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    std.mem.sort(FileInfo, out.items, {}, lessThan);
    return out.items;
}

fn lessThan(_: void, a: FileInfo, b: FileInfo) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

/// The element of `items` (sorted bytewise by `.path`, as scans, states
/// and the index all are) at `path`, by binary search: lookups inside a
/// loop over every file stay O(n log n), never O(n²).
pub fn findByPath(comptime T: type, items: []const T, path: []const u8) ?T {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, items[mid].path, path)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return items[mid],
        }
    }
    return null;
}

test "findByPath: bytewise order, hits and misses" {
    const Item = struct { path: []const u8 };
    const items = [_]Item{ .{ .path = "B" }, .{ .path = "a" }, .{ .path = "a/b" }, .{ .path = "c" } };
    try std.testing.expectEqualStrings("a/b", findByPath(Item, &items, "a/b").?.path);
    try std.testing.expectEqualStrings("B", findByPath(Item, &items, "B").?.path);
    try std.testing.expect(findByPath(Item, &items, "b") == null);
    try std.testing.expect(findByPath(Item, items[0..0], "a") == null);
}

fn loadIgnore(arena: std.mem.Allocator, io: std.Io, work_dir: std.Io.Dir) []const []const u8 {
    const text = work_dir.readFileAlloc(io, ".cidignore", arena, .limited(1024 * 1024)) catch
        return &.{};
    var patterns: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0 or line[0] == '#') continue;
        patterns.append(arena, line) catch return patterns.items;
    }
    return patterns.items;
}

fn ignored(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |p| if (pathpattern.matches(p, path)) return true;
    return false;
}

fn ignoredDir(patterns: []const []const u8, dir_path: []const u8) bool {
    for (patterns) |p| {
        if (std.mem.endsWith(u8, p, "/") and std.mem.eql(u8, p[0 .. p.len - 1], dir_path)) return true;
    }
    return false;
}

test ".cidignore: exact, directory and extension patterns" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "labels/img");
    try tmp.dir.writeFile(io, .{ .sub_path = ".cidignore", .data = "# generated\nannotations.jsonl\nlabels/\n*.tmp\n.cidignore\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "annotations.jsonl", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "labels/img/a.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scratch.tmp", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.jpg", .data = "x" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const files = try scanWorkdir(arena_state.allocator(), io, tmp.dir);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("keep.jpg", files[0].path);
}

test ".cidignore: a line of gitignore's wider language is named, and leaves nothing out" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".cidignore", .data = "# ours\n*.tmp\n**/cache\n!keep.tmp\n/build/\n.cidignore\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.tmp", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.tmp", .data = "x" });
    try tmp.dir.createDirPath(io, "build");
    try tmp.dir.writeFile(io, .{ .sub_path = "build/out.bin", .data = "x" });

    var aside: Aside = .{};
    const files = try scanWorkdirAside(arena, io, tmp.dir, &aside);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("build/out.bin", files[0].path);
    try std.testing.expectEqual(@as(usize, 3), aside.unknown_rules.items.len);
    try std.testing.expectEqualStrings("**/cache", aside.unknown_rules.items[0]);
    try std.testing.expectEqualStrings("!keep.tmp", aside.unknown_rules.items[1]);
    try std.testing.expectEqualStrings("/build/", aside.unknown_rules.items[2]);
}

test "scan names symbolic links, to a file or a folder, and never follows one; .cidignore leaves them out" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/a.bin", .data = "aaaa" });
    try tmp.dir.symLink(io, "real/a.bin", "a-link.bin", .{});
    try tmp.dir.symLink(io, "real", "folder-link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "nowhere", "dangling", .{});
    try tmp.dir.symLink(io, "real/a.bin", "skipped.tmp", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = ".cidignore", .data = "*.tmp\n.cidignore\n" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aside: Aside = .{};
    const files = try scanWorkdirAside(arena_state.allocator(), io, tmp.dir, &aside);
    // The one real file, once: not again through either link.
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("real/a.bin", files[0].path);
    const links = aside.links;
    try std.testing.expectEqual(@as(usize, 3), links.items.len);
    try std.testing.expectEqualStrings("a-link.bin", links.items[0]);
    try std.testing.expectEqualStrings("dangling", links.items[1]);
    try std.testing.expectEqualStrings("folder-link", links.items[2]);
    try std.testing.expectEqual(@as(usize, 0), aside.unnamed.items.len);
}

test "a file whose name holds a control character is set aside, by a printable name, and the scan goes on" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "good.txt", .data = "g" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tab\there.txt", .data = "t" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/new\nline.txt", .data = "n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bell\x07.txt", .data = "b" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var aside: Aside = .{};
    const files = try scanWorkdirAside(arena_state.allocator(), io, tmp.dir, &aside);
    // One such file used to fail the whole scan (and every command with it).
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("good.txt", files[0].path);
    try std.testing.expectEqual(@as(usize, 3), aside.unnamed.items.len);
    try std.testing.expectEqualStrings("bell\\x07.txt", aside.unnamed.items[0]);
    try std.testing.expectEqualStrings("sub/new\\nline.txt", aside.unnamed.items[1]);
    try std.testing.expectEqualStrings("tab\\there.txt", aside.unnamed.items[2]);
    // Without anyone to tell, they are simply not files (a pull's scan).
    try std.testing.expectEqual(@as(usize, 1), (try scanWorkdir(arena_state.allocator(), io, tmp.dir)).len);
}

test "scan finds nested files, skips .cid, sorts by path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "audio/march");
    try tmp.dir.createDirPath(io, ".cid/commits");
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "audio/march/a.wav", .data = "aaaa" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".cid/index", .data = "cid-index 1\n" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const files = try scanWorkdir(arena_state.allocator(), io, tmp.dir);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("audio/march/a.wav", files[0].path);
    try std.testing.expectEqual(@as(u64, 4), files[0].size);
    try std.testing.expectEqualStrings("b.txt", files[1].path);
}
