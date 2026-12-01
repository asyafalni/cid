//! A dataset's card from its `CARD.md`: plain Markdown, committed and pushed
//! with the data like any other file, read by the server when main's copy
//! changes. Each `## Heading` starts a field, named as the dashboard and the
//! dataset repository name the known ones ("How it was collected" is
//! `collection`) and any other by its words ("Intended use" is
//! `intended_use`); the text before the first heading is the description.
//! A `# Title` line at the top is the file's own and is left out. Values are
//! kept as written, Markdown and all; nothing is guessed.

const std = @import("std");

/// The path a dataset's card file has, at the top of its folder.
pub const path = "CARD.md";

/// Larger than this is not a card (a card is at most 64 KB as a whole).
pub const max_bytes = 64 * 1024;

/// The known fields, by the words a heading gives them.
const known = [_][2][]const u8{
    .{ "purpose", "purpose" },
    .{ "description", "description" },
    .{ "how it was collected", "collection" },
    .{ "collection", "collection" },
    .{ "license", "license" },
    .{ "licence", "license" },
    .{ "provenance", "provenance" },
    .{ "known gaps", "known_gaps" },
};

pub const Field = struct { name: []const u8, text: []const u8 };

pub const Error = error{ OutOfMemory, TooLarge };

/// The card's fields, in the file's order; a field named twice keeps its
/// last text. Empty fields are left out.
pub fn parse(arena: std.mem.Allocator, text: []const u8) Error![]const Field {
    if (text.len > max_bytes) return error.TooLarge;
    var fields: std.ArrayList(Field) = .empty;
    var name: []const u8 = "description";
    var start: usize = 0;
    var seen_text = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var at: usize = 0;
    while (lines.next()) |raw| {
        const line_start = at;
        at += raw.len + 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "## ")) {
            try add(arena, &fields, name, text[start..line_start]);
            name = try fieldName(arena, line[3..]);
            start = @min(at, text.len);
            seen_text = true;
        } else if (!seen_text and std.mem.startsWith(u8, line, "# ")) {
            // The title: the file's own heading, not a field.
            start = @min(at, text.len);
        } else if (std.mem.trim(u8, line, " \t").len > 0) {
            seen_text = true;
        }
    }
    try add(arena, &fields, name, text[start..]);
    return fields.items;
}

fn add(arena: std.mem.Allocator, fields: *std.ArrayList(Field), name: []const u8, raw: []const u8) Error!void {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0 or name.len == 0) return;
    for (fields.items) |*f| if (std.mem.eql(u8, f.name, name)) {
        f.text = value;
        return;
    };
    try fields.append(arena, .{ .name = name, .text = value });
}

/// A heading's words as a field name: a known one's own name, any other
/// lower case with every run of other characters one underscore, at most
/// 64 bytes (the card's limit on a name).
fn fieldName(arena: std.mem.Allocator, heading: []const u8) Error![]const u8 {
    const words = std.mem.trim(u8, heading, " \t#");
    var lower: std.ArrayList(u8) = .empty;
    for (words) |c| try lower.append(arena, std.ascii.toLower(c));
    for (known) |k| if (std.mem.eql(u8, lower.items, k[0])) return k[1];
    var out: std.ArrayList(u8) = .empty;
    var gap = false;
    for (lower.items) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (gap and out.items.len > 0) try out.append(arena, '_');
            try out.append(arena, c);
            gap = false;
        } else gap = true;
        if (out.items.len >= 64) break;
    }
    return out.items[0..@min(out.items.len, 64)];
}

/// The fields as the card's JSON body: an object of text.
pub fn toJson(arena: std.mem.Allocator, fields: []const Field) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var w: std.json.Stringify = .{ .writer = &out.writer };
    w.beginObject() catch return error.OutOfMemory;
    for (fields) |f| {
        w.objectField(f.name) catch return error.OutOfMemory;
        w.write(f.text) catch return error.OutOfMemory;
    }
    w.endObject() catch return error.OutOfMemory;
    return out.written();
}

test "a card file: its headings are fields, the known ones by their names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fields = try parse(arena,
        \\# street-scenes
        \\
        \\Street photos, boxed.
        \\
        \\## Purpose
        \\For training the street detector.
        \\
        \\## How it was collected
        \\Fifty photos from an open collection,
        \\boxed by *detector-v2*.
        \\
        \\## License
        \\CC BY 2.0
        \\
        \\## Intended use & limits
        \\Daytime only.
        \\
        \\## Empty
        \\
    );
    try std.testing.expectEqual(@as(usize, 5), fields.len);
    try std.testing.expectEqualStrings("description", fields[0].name);
    try std.testing.expectEqualStrings("Street photos, boxed.", fields[0].text);
    try std.testing.expectEqualStrings("purpose", fields[1].name);
    try std.testing.expectEqualStrings("collection", fields[2].name);
    try std.testing.expectEqualStrings("Fifty photos from an open collection,\nboxed by *detector-v2*.", fields[2].text);
    try std.testing.expectEqualStrings("license", fields[3].name);
    try std.testing.expectEqualStrings("intended_use_limits", fields[4].name);
    try std.testing.expectEqualStrings(
        \\{"description":"Street photos, boxed.","purpose":"For training the street detector.","collection":"Fifty photos from an open collection,\nboxed by *detector-v2*.","license":"CC BY 2.0","intended_use_limits":"Daytime only."}
    , try toJson(arena, fields));
}

test "a card file with no headings is a description; a field named twice keeps its last text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try parse(arena, "Just a few words.\r\n");
    try std.testing.expectEqual(@as(usize, 1), plain.len);
    try std.testing.expectEqualStrings("Just a few words.", plain[0].text);
    const twice = try parse(arena, "## Licence\nold\n## License\nnew\n");
    try std.testing.expectEqual(@as(usize, 1), twice.len);
    try std.testing.expectEqualStrings("new", twice[0].text);
    try std.testing.expectEqual(@as(usize, 0), (try parse(arena, "# Title only\n\n")).len);
    const big = try arena.alloc(u8, max_bytes + 1);
    @memset(big, 'a');
    try std.testing.expectError(error.TooLarge, parse(arena, big));
}

/// The licences a card's `license` text names, as short labels a filter
/// can offer ("CC BY 4.0", "MIT"): the common ones recognised wherever
/// they stand ("Photos CC BY 2.0; boxes CC BY 4.0" names two). A short
/// text naming none is its own label; a long one is "other".
pub fn licenses(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    // Lower case, and - _ / as spaces, so "CC-BY-SA-4.0" reads as "cc by sa 4.0".
    const flat = try arena.alloc(u8, text.len);
    for (flat, text) |*o, c| o.* = switch (c) {
        '-', '_', '/', ',', ';', '(', ')' => ' ',
        else => std.ascii.toLower(c),
    };
    const Known = struct { words: []const u8, label: []const u8, versioned: bool };
    const known_licenses = [_]Known{
        .{ .words = "cc by nc sa", .label = "CC BY-NC-SA", .versioned = true },
        .{ .words = "cc by nc nd", .label = "CC BY-NC-ND", .versioned = true },
        .{ .words = "cc by nc", .label = "CC BY-NC", .versioned = true },
        .{ .words = "cc by sa", .label = "CC BY-SA", .versioned = true },
        .{ .words = "cc by nd", .label = "CC BY-ND", .versioned = true },
        .{ .words = "cc by", .label = "CC BY", .versioned = true },
        .{ .words = "cc0", .label = "CC0", .versioned = false },
        .{ .words = "cc 0", .label = "CC0", .versioned = false },
        .{ .words = "public domain", .label = "public domain", .versioned = false },
        .{ .words = "apache", .label = "Apache-2.0", .versioned = false },
        .{ .words = "mit", .label = "MIT", .versioned = false },
        .{ .words = "bsd 3", .label = "BSD-3-Clause", .versioned = false },
        .{ .words = "bsd 2", .label = "BSD-2-Clause", .versioned = false },
        .{ .words = "lgpl", .label = "LGPL", .versioned = false },
        .{ .words = "agpl", .label = "AGPL", .versioned = false },
        .{ .words = "gpl", .label = "GPL", .versioned = true },
        .{ .words = "odbl", .label = "ODbL", .versioned = false },
        .{ .words = "proprietary", .label = "proprietary", .versioned = false },
    };
    var found: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    scan: while (i < flat.len) {
        // Only where a word starts: "submit" holds no MIT.
        if (i > 0 and std.ascii.isAlphanumeric(flat[i - 1])) {
            i += 1;
            continue;
        }
        for (known_licenses) |k| {
            if (!std.mem.startsWith(u8, flat[i..], k.words)) continue;
            var end = i + k.words.len;
            if (end < flat.len and std.ascii.isAlphabetic(flat[end])) continue; // "mitre" is no MIT
            var label: []const u8 = k.label;
            if (k.versioned) {
                var v = end;
                while (v < flat.len and flat[v] == ' ') v += 1;
                var w = v;
                while (w < flat.len and (std.ascii.isDigit(flat[w]) or flat[w] == '.')) w += 1;
                const version = std.mem.trimEnd(u8, flat[v..w], ".");
                if (version.len > 0) {
                    label = try std.fmt.allocPrint(arena, "{s} {s}", .{ k.label, version });
                    end = w;
                }
            }
            var seen = false;
            for (found.items) |f| seen = seen or std.mem.eql(u8, f, label);
            if (!seen) try found.append(arena, label);
            i = end;
            continue :scan;
        }
        i += 1;
    }
    if (found.items.len > 0) return found.items;
    const plain = std.mem.trim(u8, text, " \t\r\n");
    if (plain.len == 0) return &.{};
    if (plain.len <= 40 and std.mem.indexOfScalar(u8, plain, '\n') == null) {
        const one = try arena.alloc([]const u8, 1);
        one[0] = plain;
        return one;
    }
    return &.{"other"};
}

/// The tasks a card's `task` text names: comma or line separated, each
/// as written, at most five of up to 40 bytes.
pub fn tasks(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, text, ",\n");
    while (parts.next()) |p| {
        const t = std.mem.trim(u8, p, " \t\r-*");
        if (t.len == 0 or t.len > 40) continue;
        try out.append(arena, t);
        if (out.items.len == 5) break;
    }
    return out.items;
}

test "licences named in a card's text, as labels a filter offers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { text: []const u8, want: []const []const u8 };
    const cases = [_]Case{
        .{ .text = "Photos CC BY 2.0, each author named in CREDITS.md; boxes CC BY 4.0, Google LLC", .want = &.{ "CC BY 2.0", "CC BY 4.0" } },
        .{ .text = "cc-by-sa-4.0", .want = &.{"CC BY-SA 4.0"} },
        .{ .text = "CC0", .want = &.{"CC0"} },
        .{ .text = "MIT", .want = &.{"MIT"} },
        .{ .text = "Apache License 2.0", .want = &.{"Apache-2.0"} },
        .{ .text = "Submitted by the team", .want = &.{"Submitted by the team"} },
        .{ .text = "Internal use only", .want = &.{"Internal use only"} },
        .{ .text = "Use it for research, but ask the owners first before anything you publish from it, please.", .want = &.{"other"} },
        .{ .text = "", .want = &.{} },
    };
    for (cases) |c| {
        const got = try licenses(arena, c.text);
        try std.testing.expectEqual(c.want.len, got.len);
        for (c.want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    }
    const t = try tasks(arena, "object detection, image classification\n- tracking\n");
    try std.testing.expectEqual(@as(usize, 3), t.len);
    try std.testing.expectEqualStrings("tracking", t[2]);
}
