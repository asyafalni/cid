//! The browse engine (docs/dashboard.md §4.3 and "Browse API"): each version kept as a browse index — its items in path
//! order, its annotations by item, two Parquet files — and every question
//! the dashboard and the CLI ask of versions answered by one DuckDB query
//! over them:
//!
//!   page        one page of items with their annotations, the counts, the
//!               facets (each counted against every *other* filter; left
//!               out on request), a cursor
//!   size        how many items and bytes a subset (splits × classes) holds
//!   dir         one folder's subfolders (counted) and files (paged)
//!   compare     what changed between two versions: items and annotations,
//!               as a page for the dashboard or as lines for `cid diff`
//!
//! An index holds only what the sealed commit fixes: paths, hashes,
//! sizes, splits and annotations. Media metadata (an image's dimensions)
//! arrives later, when the preview worker sniffs the bytes, so it is
//! joined per page by the caller, never frozen into an index. Paths order
//! bytewise, so a cursor is a path. Every request value is a bound
//! parameter, never SQL.

const std = @import("std");
const duck = @import("../../store/duck.zig");

pub const default_limit = 60;
pub const max_limit = 200;

/// What a browse request asks; null means "not filtered by this".
pub const Query = struct {
    q: ?[]const u8 = null,
    split: ?[]const u8 = null,
    class: ?[]const u8 = null,
    type: ?[]const u8 = null,
    /// The cursor: the last path of the previous page.
    after: ?[]const u8 = null,
    limit: u32 = default_limit,
    /// Items whose annotation count falls in this bucket (`ann_buckets`).
    anns: ?[]const u8 = null,
    /// Items with an annotation carrying this attribute value, "key=value".
    attr: ?[]const u8 = null,
    /// Items with an annotation of this identity (`attrs.identity`), exactly.
    identity: ?[]const u8 = null,
    /// Items whose size falls in this bucket (`size_buckets`).
    size: ?[]const u8 = null,
    /// Items with an annotation by this author, exactly.
    author: ?[]const u8 = null,
    /// Items with an annotation made under this labelling policy version.
    policy: ?[]const u8 = null,
    /// A numeric attribute (`confidence`): its histogram is answered, and
    /// `num_from`/`num_to` keep the items with a value of it in
    /// [num_from, num_to) (either end left open when absent).
    num: ?[]const u8 = null,
    num_from: ?f64 = null,
    num_to: ?f64 = null,
    /// The open item's path, answered beside the page (it may be on no
    /// page loaded yet: a shared link opens straight onto it).
    item: ?[]const u8 = null,
    /// The counts and facets, over every item. False (`facets=0`) for a
    /// caller that already has them, or does not show them: a next page,
    /// a sample of items, an item opened from a link. The answer then
    /// carries zeros and empty lists, at half the cost at 1M items.
    facets: bool = true,
    /// Items added, modified, moved to another split or with an annotation
    /// changed since another version: that pair's diff (`DiffFiles`, the
    /// earlier version first), built once and kept, as compare reads it.
    /// Folded into the filter every facet applies, as the identity is.
    since: ?DiffFiles = null,
    /// A sample instead of a page: `limit` items spread over the version,
    /// chosen by a hash of their paths, so the same version gives the same
    /// sample every time, and a version that keeps most paths keeps most
    /// of it. No cursor (`after` is ignored, `next` is null).
    sample: bool = false,
};

pub const Ann = struct {
    id: []const u8,
    item_id: []const u8,
    kind: ?[]const u8,
    class: ?[]const u8,
    geometry: ?std.json.Value,
    attrs: ?std.json.Value,
    author: []const u8,
    policy_ver: []const u8,
};

/// An item as the dashboard holds it: the state item, plus its
/// annotations at this version.
pub const Item = struct {
    path: []const u8,
    hash: []const u8,
    size: u64,
    split: ?[]const u8,
    item_id: ?[]const u8,
    /// Filled per page from the items' metadata (see the top of the file).
    width: ?u32 = null,
    height: ?u32 = null,
    /// A PDF's page count, from the same metadata.
    pages: ?u32 = null,
    annotations: []const Ann,
};

pub const Facet = struct { value: []const u8, count: u64 };

pub const Facets = struct { split: []Facet, class: []Facet, type: []Facet, anns: []Facet = &.{}, attr: []Facet = &.{}, size: []Facet = &.{}, author: []Facet = &.{}, policy: []Facet = &.{}, nums: []NumKey = &.{}, hist: ?Hist = null };

/// A numeric attribute the version's annotations carry: its range, and
/// how many values (each item's distinct values, summed).
pub const NumKey = struct { key: []const u8, min: f64, max: f64, count: u64 };

/// One numeric attribute's values in `hist_bins` equal bins across its
/// whole range in the version, counted against the other filters (its
/// own range left out, as a facet's own value is).
pub const Hist = struct { key: []const u8, min: f64, max: f64, bins: []const u64 };
pub const hist_bins = 20;

/// The attribute, author and policy facets each offer this many values at
/// most, the most common.
pub const max_attr_values = 50;

/// An item's annotation count, as the `anns` filter and facet bucket it:
/// "0" (unannotated), "1", "2-4", "5-9", "10+".
pub const ann_buckets = [_][]const u8{ "0", "1", "2-4", "5-9", "10+" };
/// Each bucket's counts, lowest and highest (the last open-ended).
const bucket_bounds = [_][2]i64{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 4 }, .{ 5, 9 }, .{ 10, std.math.maxInt(i32) } };
/// A count's bucket, as its place in `ann_buckets`: a small integer, so
/// only the facet's own aggregate works it out, never every row of a page.
const ann_bucket_sql = "CASE WHEN ann_count = 0 THEN 0 WHEN ann_count = 1 THEN 1 WHEN ann_count <= 4 THEN 2 " ++
    "WHEN ann_count <= 9 THEN 3 ELSE 4 END";

/// An item's size, as the `size` filter and facet bucket it, in steps of
/// ten (binary units, as the dashboard prints sizes).
pub const size_buckets = [_][]const u8{ "<10KB", "10KB-100KB", "100KB-1MB", "1MB-10MB", "10MB-100MB", "100MB+" };
const kb = 1024;
const mb = 1024 * 1024;
const size_bounds = [_][2]i64{ .{ 0, 10 * kb - 1 }, .{ 10 * kb, 100 * kb - 1 }, .{ 100 * kb, mb - 1 }, .{ mb, 10 * mb - 1 }, .{ 10 * mb, 100 * mb - 1 }, .{ 100 * mb, std.math.maxInt(i64) } };
const size_bucket_sql = std.fmt.comptimePrint("CASE WHEN size < {d} THEN 0 WHEN size < {d} THEN 1 WHEN size < {d} THEN 2 " ++
    "WHEN size < {d} THEN 3 WHEN size < {d} THEN 4 ELSE 5 END", .{ 10 * kb, 100 * kb, mb, 10 * mb, 100 * mb });

pub const Answer = struct {
    total: u64,
    matched: u64,
    items: []const Item,
    next: ?[]const u8,
    open: ?Item,
    facets: Facets,
    /// Annotations per class across the whole version (the overlay chips).
    classes: []Facet,
};

pub const Error = error{ OutOfMemory, QueryFailed, OpenFailed, WriteFailed };

/// Whether nothing narrows the query: then its counts and facets are the
/// whole version's, the same on every page and for every visitor, and may
/// be kept once worked out (api.browse). The cursor, the page size, an
/// open item and a sample choose rows, never counts.
pub fn unfiltered(q: Query) bool {
    inline for (.{ "q", "split", "class", "type", "anns", "attr", "identity", "size", "author", "policy", "num", "num_from", "num_to", "since" }) |name| {
        if (@field(q, name) != null) return false;
    }
    return true;
}

/// DuckDB threads for one browse query: two halve an unfiltered page at
/// 1M items (0.48 s to 0.27 s); index builds keep to one.
pub const query_threads = 2;
/// How many browse queries run at once in the server's shared database
/// (api.browseQuery). One, with both its threads: at 1M items four at once
/// ran out of its memory ceiling, and two together took the server from
/// about 330 to 500 MB for no more pages a second.
pub const at_once = 1;

/// What one place in the dashboard calls "the answer": facets ordered,
/// active filters kept listed.
fn finish(arena: std.mem.Allocator, answer: Answer, q: Query) !Answer {
    var a = answer;
    a.facets.split = try keepActive(arena, a.facets.split, q.split);
    a.facets.class = try keepActive(arena, a.facets.class, q.class);
    a.facets.type = try keepActive(arena, a.facets.type, q.type);
    a.facets.anns = try keepActive(arena, a.facets.anns, q.anns);
    a.facets.attr = try keepActive(arena, a.facets.attr, q.attr);
    a.facets.size = try keepActive(arena, a.facets.size, q.size);
    a.facets.author = try keepActive(arena, a.facets.author, q.author);
    a.facets.policy = try keepActive(arena, a.facets.policy, q.policy);
    inline for (.{ a.facets.split, a.facets.class, a.facets.type, a.facets.attr, a.facets.author, a.facets.policy }) |list| std.mem.sort(Facet, list, {}, byCount);
    // Buckets read as a histogram: in their own order, not by count.
    std.mem.sort(Facet, a.facets.anns, {}, byRank(&ann_buckets).less);
    std.mem.sort(Facet, a.facets.size, {}, byRank(&size_buckets).less);
    std.mem.sort(Facet, a.classes, {}, byValue);
    return a;
}

/// A bucket's count as the facet query answers it: its place, not its name.
const BucketCount = struct { b: usize, count: u64 };

fn bucketFacets(arena: std.mem.Allocator, names: []const []const u8, raw: []const BucketCount) ![]Facet {
    const out = try arena.alloc(Facet, raw.len);
    for (out, raw) |*f, r| f.* = .{ .value = names[@min(r.b, names.len - 1)], .count = r.count };
    return out;
}

/// Buckets in their own order (a histogram), an unknown name last.
fn byRank(comptime names: []const []const u8) type {
    return struct {
        fn rank(v: []const u8) usize {
            for (names, 0..) |b, i| if (std.mem.eql(u8, b, v)) return i;
            return names.len;
        }
        fn less(_: void, a: Facet, b: Facet) bool {
            return rank(a.value) < rank(b.value);
        }
    };
}

/// A bucket's lowest and highest values, by name; a name no bucket has
/// matches nothing (as an unknown split does).
fn boundsOf(names: []const []const u8, bounds: []const [2]i64, name: []const u8) [2]i64 {
    for (names, bounds) |b, r| if (std.mem.eql(u8, b, name)) return r;
    return .{ -1, -1 };
}

fn keepActive(arena: std.mem.Allocator, list: []Facet, active: ?[]const u8) ![]Facet {
    const want = active orelse return list;
    for (list) |f| if (std.mem.eql(u8, f.value, want)) return list;
    const out = try arena.alloc(Facet, list.len + 1);
    @memcpy(out[0..list.len], list);
    out[list.len] = .{ .value = want, .count = 0 };
    return out;
}

fn byCount(_: void, a: Facet, b: Facet) bool {
    if (a.count != b.count) return a.count > b.count;
    return std.mem.lessThan(u8, a.value, b.value);
}

fn byValue(_: void, a: Facet, b: Facet) bool {
    return std.mem.lessThan(u8, a.value, b.value);
}

// ---------------------------------------------------------------------------
// The DuckDB engine: a Parquet index per version, one query per request.
// ---------------------------------------------------------------------------

/// The browse index's format, in its file names (locally and in storage):
/// changing the columns changes it, so an index in an older format is
/// never read, only rebuilt. v2 added `class_set`, v3 `ann_count`, v4
/// `attr_set`, v5 `ident_set`, v6 `author_set` and `policy_set`, v7 `num_set`.
pub const index_format = "v7";

/// A version's browse index: its items in path order, and its annotations
/// by item, as two Parquet files — and the JSON lines they are made from.
/// Annotations are never nested into item rows: building that nesting
/// cost Postgres 15 s at 1M items, and a page needs at most 200 items'.
pub const Files = struct {
    items_lines: []const u8,
    ann_lines: []const u8,
    items: []const u8,
    anns: []const u8,

    pub fn of(arena: std.mem.Allocator, dir: []const u8, name: []const u8) Error!Files {
        return .{
            .items_lines = try std.fmt.allocPrint(arena, "{s}/{s}.items.jsonl", .{ dir, name }),
            .ann_lines = try std.fmt.allocPrint(arena, "{s}/{s}.anns.jsonl", .{ dir, name }),
            .items = try std.fmt.allocPrint(arena, "{s}/{s}." ++ index_format ++ ".items.parquet", .{ dir, name }),
            .anns = try std.fmt.allocPrint(arena, "{s}/{s}." ++ index_format ++ ".anns.parquet", .{ dir, name }),
        };
    }

    /// The same index, with working files of this build's own: servers
    /// sharing a browse folder may build the same version at once, and
    /// only the final rename into place may be shared, never a file one is
    /// still writing (one truncating the other's lines left an empty index).
    pub fn forBuild(self: Files, arena: std.mem.Allocator, io: std.Io) error{OutOfMemory}!Files {
        var token: [8]u8 = undefined;
        io.random(&token);
        var copy = self;
        copy.items_lines = try std.fmt.allocPrint(arena, "{s}.{x}", .{ self.items_lines, &token });
        copy.ann_lines = try std.fmt.allocPrint(arena, "{s}.{x}", .{ self.ann_lines, &token });
        return copy;
    }
};

/// What makes two annotations with one id differ: kind, class, geometry
/// and attributes, as stored text (so formatting never counts), each
/// quoted or null in a JSON list so no two of them can run together.
const ann_digest = "md5_number(to_json([kind, class, geometry::VARCHAR, attrs::VARCHAR])::VARCHAR)";

/// The lines → the two Parquet files, each renamed into place when
/// complete, annotations first: an index exists once its items file does.
/// The lines are removed either way. `db` must be confined to their
/// folder; one thread keeps the conversion near 250 MB at 1M items.
pub fn convertIndex(arena: std.mem.Allocator, io: std.Io, db: *duck.Db, files: Files) Error!void {
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteFile(io, files.items_lines) catch {};
    defer cwd.deleteFile(io, files.ann_lines) catch {};
    const steps = [_]struct { lines: []const u8, out: []const u8, columns: []const u8 }{
        .{ .lines = files.ann_lines, .out = files.anns, .columns = "id: 'VARCHAR', item_id: 'VARCHAR', kind: 'VARCHAR', class: 'VARCHAR', " ++
            "geometry: 'JSON', attrs: 'JSON', author: 'VARCHAR', policy_ver: 'VARCHAR'" },
        .{ .lines = files.items_lines, .out = files.items, .columns = "path: 'VARCHAR', hash: 'VARCHAR', size: 'BIGINT', split: 'VARCHAR', " ++
            "item_id: 'VARCHAR', ext: 'VARCHAR', classes: 'VARCHAR[]', attrs: 'VARCHAR[]', idents: 'VARCHAR[]', " ++
            "authors: 'VARCHAR[]', policies: 'VARCHAR[]'" },
    };
    for (steps, 0..) |step, i| {
        // Named after this build's lines, so no other build writes it.
        const tmp = try std.fmt.allocPrint(arena, "{s}.parquet.tmp", .{step.lines});
        defer cwd.deleteFile(io, tmp) catch {};
        // Annotations carry their digest, so a compare joins two versions
        // on (id, digest) alone and reads whole rows only for what changed.
        // Items carry their distinct classes, sorted: the class filter and
        // facet read that short list, not one class per annotation
        // (de-duplicating per page cost a 1M-item page about 100 ms).
        // And their annotation count, for the `anns` filter: one class
        // per annotation, so its length.
        const extra = if (i == 0) ", " ++ ann_digest ++ " AS digest" else ", list_sort(list_distinct(classes)) AS class_set, len(classes) AS ann_count, coalesce(attrs, []) AS attr_set, coalesce(idents, []) AS ident_set, " ++
            "list_sort(list_distinct(coalesce(authors, []))) AS author_set, list_sort(list_distinct(coalesce(policies, []))) AS policy_set, " ++
            num_set_sql ++ " AS num_set";
        _ = try db.scalarText(arena, try std.fmt.allocPrint(arena, "COPY (SELECT *{s} FROM read_json('{s}', format = 'newline_delimited', columns = {{{s}}})) TO '{s}' (FORMAT parquet)", .{ extra, step.lines, step.columns, tmp }));
        std.Io.Dir.rename(cwd, tmp, cwd, step.out, io) catch return error.WriteFailed;
    }
}

/// Each item's numeric attribute values, typed once when the index is
/// built: the `key=value` texts of `attr_set` whose value is a finite
/// number (a boolean is none: its cast fails). Parsed per page instead,
/// at 1M items, a histogram cost 0.27 s and the key list 0.41 s; typed,
/// 33 and 41 ms. Building it costs a 1M release 0.86 s of one thread.
const num_set_sql = "list_filter(list_transform(coalesce(attrs, []), lambda a: {'k': a[1:strpos(a, '=') - 1], " ++
    "'v': TRY_CAST(a[strpos(a, '=') + 1:] AS DOUBLE)}), lambda e: isfinite(e.v))";

fn quote(arena: std.mem.Allocator, path: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |ch| {
        if (ch == '\'') try out.append(arena, '\'');
        try out.append(arena, ch);
    }
    return out.items;
}

/// Each filter: its flag in `m` and its condition. `fq` holds the path
/// search with every filter that has no facet (identity, changed since:
/// `{1s}` in counts_sql), so every facet applies it.
const filters = [_][2][]const u8{
    .{ "fq", "(" ++ filter_q ++ "{1s} AND " ++ filter_i ++ ")" },
    .{ "fs", filter_s },
    .{ "fc", filter_c },
    .{ "ft", filter_t },
    .{ "fa", filter_a },
    .{ "fx", filter_x },
    .{ "fz", filter_z },
    .{ "fu", filter_u },
    .{ "fp", filter_p },
    .{ "fn", filter_n },
};

/// Every flag but `skip`'s, for a facet over `m` (counted against every
/// other filter); "" for the selection, every flag.
fn flagsBut(comptime skip: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (filters) |f| {
        if (comptime std.mem.eql(u8, f[0], skip)) continue;
        out = out ++ (if (out.len == 0) "" else " AND ") ++ f[0];
    }
    return out;
}

/// Every filter but `skip`'s, written out, for a facet that reads lists in
/// a scan of its own (attributes, authors, policies), so the shared `m`
/// never carries them (materialized through `m`, under the browse
/// database's memory ceiling, the attribute lists doubled a 1M-item page:
/// 244 to 509 ms; this way 290).
fn conditionsBut(comptime skip: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (filters) |f| {
        if (comptime std.mem.eql(u8, f[0], skip)) continue;
        out = out ++ (if (out.len == 0) "" else " AND ") ++ f[1];
    }
    return out;
}

/// Every filter but `skip`'s and the numeric range's, written out: a list
/// facet's scan adds the range as `{3s}` (range_inline or range_by_row).
fn conditionsButRange(comptime skip: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (filters) |f| {
        if (comptime std.mem.eql(u8, f[0], skip) or std.mem.eql(u8, f[0], "fn")) continue;
        out = out ++ (if (out.len == 0) "" else " AND ") ++ f[1];
    }
    return out;
}

/// A facet of list values, counted in its own scan: the 50 most common.
fn listFacet(comptime name: []const u8, comptime column: []const u8, comptime flag: []const u8) []const u8 {
    return "'" ++ name ++ "', (SELECT coalesce(json_group_array(json_object('value', v, 'count', n)), '[]'::JSON)\n" ++
        "      FROM (SELECT v, count(*) AS n FROM (SELECT unnest(" ++ column ++ ") AS v FROM read_parquet('{0s}'{4s}) WHERE " ++
        conditionsButRange(flag) ++ "{3s}) GROUP BY 1 ORDER BY n DESC, v LIMIT " ++ std.fmt.comptimePrint("{d}", .{max_attr_values}) ++ ")),\n";
}

/// The numeric range in a list facet's scan, with no range asked: written
/// out, and true at once (its parameter is null).
const range_inline = " AND " ++ filter_n;
/// With a range asked: the rows `m` already found in range, by their row in
/// the file. Evaluated again in each list facet, the range's list lambda
/// over every row was most of a ranged page (1M items: 0.53 s).
const range_by_row = " AND file_row_number IN (SELECT rn FROM m WHERE fn)";

// Each filter, as `m` names it (fq, fs, …) and the attribute facet repeats it.
const filter_q = "($1::VARCHAR IS NULL OR contains(lower(path), lower($1::VARCHAR)))";
const filter_s = "($2::VARCHAR IS NULL OR coalesce(split, '') = $2::VARCHAR)";
const filter_c = "($3::VARCHAR IS NULL OR list_contains(class_set, $3::VARCHAR))";
const filter_t = "($4::VARCHAR IS NULL OR ext = $4::VARCHAR)";
const filter_a = "($8::VARCHAR IS NULL OR ann_count BETWEEN $8::BIGINT AND $9::BIGINT)";
const filter_x = "($10::VARCHAR IS NULL OR list_contains(attr_set, $10::VARCHAR))";
// Identities have no facet (a face set names thousands): an exact match,
// folded into `fq`, the one filter every facet and the selection apply.
const filter_i = "($11::VARCHAR IS NULL OR list_contains(ident_set, $11::VARCHAR))";
const filter_z = "($12::VARCHAR IS NULL OR size BETWEEN $12::BIGINT AND $13::BIGINT)";
const filter_u = "($14::VARCHAR IS NULL OR list_contains(author_set, $14::VARCHAR))";
const filter_p = "($15::VARCHAR IS NULL OR list_contains(policy_set, $15::VARCHAR))";
// A numeric attribute's range: $16 is its key only when a range is asked
// for (the histogram alone filters nothing), $17 and $18 its ends.
const filter_n = "($16::VARCHAR IS NULL OR coalesce(list_bool_or([e.v >= coalesce($17::DOUBLE, '-inf'::DOUBLE) " ++
    "AND e.v < coalesce($18::DOUBLE, 'inf'::DOUBLE) for e in num_set if e.k = $16::VARCHAR]), false))";

/// A page's counts and facets, over every item of the version (`{0s}` is
/// its items file): most of a page's cost at 1M items.
const counts_sql =
    \\'total', (SELECT count(*) FROM m),
    \\  'matched', (SELECT count(*) FROM sel),
    \\  'split', (SELECT coalesce(json_group_array(json_object('value', v, 'count', n)), '[]'::JSON)
    \\      FROM (SELECT coalesce(split, '') AS v, count(*) AS n FROM m WHERE
++ " " ++ flagsBut("fs") ++ " " ++
    \\GROUP BY 1)),
    \\  'class', (SELECT coalesce(json_group_array(json_object('value', v, 'count', n)), '[]'::JSON)
    \\      FROM (SELECT v, count(*) AS n FROM (SELECT unnest(class_set) AS v FROM m WHERE
++ " " ++ flagsBut("fc") ++ " " ++
    \\) GROUP BY 1)),
    \\  'type', (SELECT coalesce(json_group_array(json_object('value', v, 'count', n)), '[]'::JSON)
    \\      FROM (SELECT ext AS v, count(*) AS n FROM m WHERE
++ " " ++ flagsBut("ft") ++ " " ++
    \\GROUP BY 1)),
    \\
++ "  " ++ listFacet("attr", "attr_set", "fx") ++ "  " ++ listFacet("author", "author_set", "fu") ++ "  " ++ listFacet("policy", "policy_set", "fp") ++
    \\  'anns', (SELECT coalesce(json_group_array(json_object('b', v, 'count', n)), '[]'::JSON)
    \\      FROM (SELECT
++ " " ++ ann_bucket_sql ++ " " ++
    \\ AS v, count(*) AS n FROM m WHERE
++ " " ++ flagsBut("fa") ++ " " ++
    \\GROUP BY 1)),
    \\  'size', (SELECT coalesce(json_group_array(json_object('b', v, 'count', n)), '[]'::JSON)
    \\      FROM (SELECT
++ " " ++ size_bucket_sql ++ " " ++
    \\ AS v, count(*) AS n FROM m WHERE
++ " " ++ flagsBut("fz") ++ " " ++
    \\GROUP BY 1)),
    \\  'nums', (SELECT coalesce(json_group_array(json_object('key', k, 'min', lo, 'max', hi, 'count', n)), '[]'::JSON)
    \\      FROM (SELECT k, lo, hi, n FROM nk ORDER BY 1 LIMIT 50)),
    \\  {2s}
    \\  'classes', (SELECT coalesce(json_group_array(json_object('value', v, 'count', n)), '[]'::JSON)
    \\      FROM (SELECT v, count(*) AS n FROM (SELECT unnest(classes) AS v FROM read_parquet('{0s}')) GROUP BY 1))
;

/// One numeric attribute's histogram (`{0s}` the items file, `{1s}` the
/// changed-since filter, `$19` the key): its values in equal bins across
/// the version's whole range, counted against every filter but its own
/// range. Asked for only with `num=`, so no other page pays for it.
const hist_sql =
    \\'hist', (WITH r AS (SELECT max(lo) AS lo, max(hi) AS hi FROM nk WHERE k = $19::VARCHAR),
    \\      v AS (SELECT e.v AS v FROM (SELECT unnest(num_set) AS e FROM read_parquet('{0s}') WHERE
++ " " ++ conditionsBut("fn") ++ " " ++
    \\) WHERE e.k = $19::VARCHAR)
    \\    SELECT CASE WHEN r.lo IS NULL THEN NULL ELSE json_object('key', $19::VARCHAR, 'min', r.lo, 'max', r.hi, 'bins',
    \\      (SELECT to_json(list(coalesce(c.n, 0) ORDER BY g.b)) FROM range(
++ std.fmt.comptimePrint("{d}", .{hist_bins}) ++
    \\) g(b) LEFT JOIN (SELECT CASE WHEN r.hi = r.lo THEN 0 ELSE least(
++ std.fmt.comptimePrint("{d}", .{hist_bins - 1}) ++
    \\, floor((v - r.lo) / ((r.hi - r.lo) /
++ std.fmt.comptimePrint("{d}", .{hist_bins}) ++
    \\)))::BIGINT END AS b, count(*) AS n FROM v GROUP BY 1) c ON c.b = g.b)) END FROM r),
;

/// The same fields, left out (Query.facets false).
const no_counts_sql = "'total', 0, 'matched', 0, 'split', '[]'::JSON, 'class', '[]'::JSON, 'type', '[]'::JSON, 'anns', '[]'::JSON, 'attr', '[]'::JSON, 'size', '[]'::JSON, 'author', '[]'::JSON, 'policy', '[]'::JSON, 'nums', '[]'::JSON, 'hist', NULL, 'classes', '[]'::JSON";

/// The contract, answered from the index (inside the folder `db` is
/// confined to). Every request value is a bound parameter.
pub fn queryIndex(arena: std.mem.Allocator, db: *duck.Db, files: Files, q: Query) Error!Answer {
    // Paths are the server's own (a commit id under its cache folder),
    // never the request's; quoted all the same.
    const items = try quote(arena, files.items);
    const anns = try quote(arena, files.anns);
    // Filters and facets read only the light columns of every row; the
    // page's rows alone (and the open item) are read whole, with their
    // annotations. Shared CTEs are materialized, so carrying heavy
    // columns through them would cost seconds at 1M items. The page takes
    // one row more than it shows, so whether another page follows is
    // known without a second pass over the selection; with no item open,
    // nothing is scanned for one. Together a quarter of a page's CPU at
    // 1M items (2026-11-24).
    // Changed since a version: the pair's changed paths, item and
    // annotation alike, read once; with none asked, no scan for them.
    const since_cte = if (q.since) |d| try std.fmt.allocPrint(arena,
        \\since_set AS (SELECT path FROM read_parquet('{0s}') WHERE change <> 'deleted'
        \\  UNION SELECT item_path FROM read_parquet('{1s}') WHERE item_path IS NOT NULL),
    , .{ try quote(arena, d.items), try quote(arena, d.anns) }) else "";
    const since_filter: []const u8 = if (q.since != null) " AND path IN (SELECT path FROM since_set)" else "";
    // A numeric range filters (`$16` below): the list facets then take the
    // rows `m` found in it instead of working it out again.
    const ranged = q.num != null and (q.num_from != null or q.num_to != null);
    const sql = try std.fmt.allocPrint(arena,
        \\WITH {6s} {10s} m AS (SELECT path, split, ext, class_set, ann_count, size,
    ++ " " ++ "(" ++ filter_q ++ "{7s} AND " ++ filter_i ++ ") AS fq, " ++ filter_s ++ " AS fs, " ++ filter_c ++ " AS fc, " ++ filter_t ++ " AS ft, " ++
        filter_a ++ " AS fa, " ++ filter_x ++ " AS fx, " ++ filter_z ++ " AS fz, " ++ filter_u ++ " AS fu, " ++ filter_p ++ " AS fp, " ++ filter_n ++ " AS fn{8s} " ++
        \\  FROM read_parquet('{0s}'{9s})),
        \\sel AS (SELECT path FROM m WHERE
    ++ " " ++ flagsBut("") ++ "),\n" ++
        \\page1 AS (SELECT path FROM sel WHERE $5::VARCHAR IS NULL OR path > $5::VARCHAR ORDER BY {3s} LIMIT $6 + 1),
        \\page AS (SELECT path FROM page1 ORDER BY {3s} LIMIT $6),
        \\last AS (SELECT max(path) AS p, (SELECT count(*) FROM page1) AS n, $19::VARCHAR AS hist_key FROM page),
        \\whole AS (SELECT path, hash, size, split, item_id FROM read_parquet('{0s}') WHERE path IN (SELECT path FROM page)),
        \\opened AS (SELECT path, hash, size, split, item_id FROM read_parquet('{0s}') WHERE {5s} LIMIT 1),
        \\boxes AS (SELECT item_id, to_json(list(json_object('id', id, 'item_id', item_id, 'kind', kind, 'class', class,
        \\      'geometry', geometry, 'attrs', attrs, 'author', author, 'policy_ver', policy_ver) ORDER BY id)) AS j
        \\  FROM read_parquet('{1s}')
        \\  WHERE item_id IN (SELECT item_id FROM whole UNION ALL SELECT item_id FROM opened) GROUP BY item_id)
        \\SELECT json_object({2s},
        \\  'items', (SELECT coalesce(to_json(list(json_object('path', w.path, 'hash', w.hash, 'size', w.size, 'split', w.split,
        \\      'item_id', w.item_id, 'annotations', coalesce(b.j, '[]'::JSON)) ORDER BY w.path)), '[]'::JSON)
        \\      FROM whole w LEFT JOIN boxes b USING (item_id)),
        \\  'next', (SELECT CASE WHEN {4s} AND n > $6 THEN p END FROM last),
        \\  'open', (SELECT json_object('path', o.path, 'hash', o.hash, 'size', o.size, 'split', o.split,
        \\      'item_id', o.item_id, 'annotations', coalesce(b.j, '[]'::JSON)) FROM opened o LEFT JOIN boxes b USING (item_id))
        \\)::VARCHAR
    , .{
        items,
        anns,
        if (q.facets) try std.fmt.allocPrint(arena, counts_sql, .{
            items,
            since_filter,
            if (q.num != null) try std.fmt.allocPrint(arena, hist_sql, .{ items, since_filter }) else "",
            if (ranged) range_by_row else range_inline,
            if (ranged) ", file_row_number = true" else "",
        }) else no_counts_sql,
        if (q.sample) "md5(path), path" else "path",
        if (q.sample) "false" else "true",
        // No item open: no scan for one (the parameter stays bound).
        if (q.item != null) "path = $7::VARCHAR" else "false AND $7::VARCHAR IS NULL",
        since_cte,
        since_filter,
        if (ranged) ", file_row_number AS rn" else "",
        if (ranged) ", file_row_number = true" else "",
        // Each numeric key's range, read once for the key list and the
        // histogram both.
        if (q.facets) try std.fmt.allocPrint(arena,
            \\nk AS (SELECT e.k AS k, min(e.v) AS lo, max(e.v) AS hi, count(*) AS n
            \\  FROM (SELECT unnest(num_set) AS e FROM read_parquet('{0s}')) GROUP BY 1),
        , .{items}) else "",
    });
    // The bucket asked for, as the counts it spans; one no bucket names
    // matches nothing, as an unknown split does.
    const bounds: ?[2]i64 = if (q.anns) |name| boundsOf(&ann_buckets, &bucket_bounds, name) else null;
    const sizes: ?[2]i64 = if (q.size) |name| boundsOf(&size_buckets, &size_bounds, name) else null;

    const text = (try db.scalarTextArgs(arena, sql, &.{
        .{ .text = q.q },
        .{ .text = q.split },
        .{ .text = q.class },
        .{ .text = q.type },
        .{ .text = if (q.sample) null else q.after },
        .{ .int = q.limit },
        .{ .text = q.item },
        .{ .text = if (bounds) |r| try std.fmt.allocPrint(arena, "{d}", .{r[0]}) else null },
        .{ .text = if (bounds) |r| try std.fmt.allocPrint(arena, "{d}", .{r[1]}) else null },
        .{ .text = q.attr },
        .{ .text = q.identity },
        .{ .text = if (sizes) |r| try std.fmt.allocPrint(arena, "{d}", .{r[0]}) else null },
        .{ .text = if (sizes) |r| try std.fmt.allocPrint(arena, "{d}", .{r[1]}) else null },
        .{ .text = q.author },
        .{ .text = q.policy },
        // The range filters only when an end is given.
        .{ .text = if (q.num_from != null or q.num_to != null) q.num else null },
        .{ .text = if (q.num_from) |v| try std.fmt.allocPrint(arena, "{d}", .{v}) else null },
        .{ .text = if (q.num_to) |v| try std.fmt.allocPrint(arena, "{d}", .{v}) else null },
        .{ .text = q.num },
    })) orelse return error.QueryFailed;

    const Raw = struct {
        total: u64,
        matched: u64,
        items: []const Item,
        next: ?[]const u8,
        open: ?Item,
        split: []Facet,
        class: []Facet,
        type: []Facet,
        anns: []const BucketCount,
        attr: []Facet,
        size: []const BucketCount,
        author: []Facet,
        policy: []Facet,
        nums: []NumKey,
        hist: ?Hist = null,
        classes: []Facet,
    };
    const raw = std.json.parseFromSliceLeaky(Raw, arena, text, .{ .ignore_unknown_fields = true }) catch
        return error.QueryFailed;
    return finish(arena, .{
        .total = raw.total,
        .matched = raw.matched,
        .items = raw.items,
        .next = raw.next,
        .open = raw.open,
        .facets = .{ .split = raw.split, .class = raw.class, .type = raw.type, .anns = try bucketFacets(arena, &ann_buckets, raw.anns), .attr = raw.attr, .size = try bucketFacets(arena, &size_buckets, raw.size), .author = raw.author, .policy = raw.policy, .nums = raw.nums, .hist = raw.hist },
        .classes = raw.classes,
    }, q);
}

// ---------------------------------------------------------------------------
// Subset size, folder listing, compare.
// ---------------------------------------------------------------------------

/// How much of a version a clone with `--split`/`--class` would take:
/// items in any of `splits` (none given: every item, split or not) that
/// carry at least one of `classes` (none given: all), with their bytes.
pub const Size = struct { items: u64, bytes: u64, total: u64 };

pub fn subsetSize(arena: std.mem.Allocator, db: *duck.Db, files: Files, splits: []const []const u8, classes: []const []const u8) Error!Size {
    const sql = try std.fmt.allocPrint(arena,
        \\SELECT json_object('items', count(*) FILTER (WHERE kept), 'bytes', coalesce(sum(size) FILTER (WHERE kept), 0), 'total', count(*))::VARCHAR
        \\FROM (SELECT size,
        \\  (len(from_json($1::VARCHAR, '["VARCHAR"]')) = 0 OR (split IS NOT NULL AND list_contains(from_json($1::VARCHAR, '["VARCHAR"]'), split)))
        \\  AND (len(from_json($2::VARCHAR, '["VARCHAR"]')) = 0 OR list_has_any(class_set, from_json($2::VARCHAR, '["VARCHAR"]'))) AS kept
        \\  FROM read_parquet('{s}'))
    , .{try quote(arena, files.items)});
    const text = (try db.scalarTextArgs(arena, sql, &.{
        .{ .text = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(splits, .{})}) },
        .{ .text = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(classes, .{})}) },
    })) orelse return error.QueryFailed;
    return std.json.parseFromSliceLeaky(Size, arena, text, .{}) catch error.QueryFailed;
}

/// One folder of a version: its subfolders, each with the items and bytes
/// under it (at most `max_folders`, by name), and a page of the files
/// directly in it, by path. `prefix` is "" for the top, else ends in '/'.
pub const max_folders = 1000;

pub const Listing = struct {
    folders: []const struct { name: []const u8, items: u64, bytes: u64 },
    folders_total: u64,
    files: []const struct { path: []const u8, size: u64, hash: []const u8 },
    files_total: u64,
    next: ?[]const u8,
};

pub fn listDir(arena: std.mem.Allocator, db: *duck.Db, files: Files, prefix: []const u8, after: ?[]const u8, limit: u32) Error!Listing {
    const sql = try std.fmt.allocPrint(arena,
        \\WITH under AS (SELECT path, size, hash, substr(path, length($1::VARCHAR) + 1) AS rest
        \\  FROM read_parquet('{s}') WHERE starts_with(path, $1::VARCHAR)),
        \\folders AS (SELECT split_part(rest, '/', 1) AS name, count(*) AS items, sum(size) AS bytes
        \\  FROM under WHERE contains(rest, '/') GROUP BY 1),
        \\here AS (SELECT path, size, hash FROM under WHERE NOT contains(rest, '/')),
        \\page AS (SELECT * FROM here WHERE $2::VARCHAR IS NULL OR path > $2::VARCHAR ORDER BY path LIMIT $3),
        \\last AS (SELECT max(path) AS p, count(*) AS n FROM page)
        \\SELECT json_object(
        \\  'folders', (SELECT coalesce(to_json(list(json_object('name', name, 'items', items, 'bytes', bytes) ORDER BY name)), '[]'::JSON)
        \\     FROM (SELECT * FROM folders ORDER BY name LIMIT {d})),
        \\  'folders_total', (SELECT count(*) FROM folders),
        \\  'files', (SELECT coalesce(to_json(list(json_object('path', path, 'size', size, 'hash', hash) ORDER BY path)), '[]'::JSON) FROM page),
        \\  'files_total', (SELECT count(*) FROM here),
        \\  'next', (SELECT CASE WHEN n = $3 AND EXISTS (SELECT 1 FROM here WHERE here.path > last.p) THEN p END FROM last)
        \\)::VARCHAR
    , .{ try quote(arena, files.items), max_folders });
    const text = (try db.scalarTextArgs(arena, sql, &.{ .{ .text = prefix }, .{ .text = after }, .{ .int = limit } })) orelse return error.QueryFailed;
    return std.json.parseFromSliceLeaky(Listing, arena, text, .{ .ignore_unknown_fields = true }) catch error.QueryFailed;
}

/// Every file under `prefix` (any depth), a page at a time in path order:
/// the Hugging Face door's recursive tree.
pub const FilePage = struct {
    files: []const struct { path: []const u8, size: u64, hash: []const u8 },
    next: ?[]const u8,
};

pub fn filesUnder(arena: std.mem.Allocator, db: *duck.Db, files: Files, prefix: []const u8, after: ?[]const u8, limit: u32) Error!FilePage {
    const sql = try std.fmt.allocPrint(arena,
        \\WITH page AS (SELECT path, size, hash FROM read_parquet('{s}')
        \\  WHERE starts_with(path, $1::VARCHAR) AND ($2::VARCHAR IS NULL OR path > $2::VARCHAR) ORDER BY path LIMIT $3 + 1)
        \\SELECT json_object(
        \\  'files', (SELECT coalesce(to_json(list(json_object('path', path, 'size', size, 'hash', hash) ORDER BY path)), '[]'::JSON)
        \\     FROM (SELECT * FROM page ORDER BY path LIMIT $3)),
        \\  'next', (SELECT CASE WHEN count(*) > $3 THEN (SELECT max(path) FROM (SELECT path FROM page ORDER BY path LIMIT $3)) END FROM page)
        \\)::VARCHAR
    , .{try quote(arena, files.items)});
    const text = (try db.scalarTextArgs(arena, sql, &.{ .{ .text = prefix }, .{ .text = after }, .{ .int = limit } })) orelse return error.QueryFailed;
    return std.json.parseFromSliceLeaky(FilePage, arena, text, .{ .ignore_unknown_fields = true }) catch error.QueryFailed;
}

/// What one path is at a version: a file (with its size and hash), a
/// folder (some file lies under it), or nothing.
pub const PathInfo = union(enum) {
    file: struct { size: u64, hash: []const u8 },
    folder,
    none,
};

pub fn pathInfo(arena: std.mem.Allocator, db: *duck.Db, files: Files, path: []const u8) Error!PathInfo {
    const sql = try std.fmt.allocPrint(arena,
        \\SELECT json_object(
        \\  'file', (SELECT json_object('size', size, 'hash', hash) FROM read_parquet('{0s}') WHERE path = $1::VARCHAR LIMIT 1),
        \\  'folder', EXISTS (SELECT 1 FROM read_parquet('{0s}') WHERE starts_with(path, $1::VARCHAR || '/'))
        \\)::VARCHAR
    , .{try quote(arena, files.items)});
    const text = (try db.scalarTextArgs(arena, sql, &.{.{ .text = path }})) orelse return error.QueryFailed;
    const Raw = struct { file: ?struct { size: u64, hash: []const u8 }, folder: bool };
    const raw = std.json.parseFromSliceLeaky(Raw, arena, text, .{ .ignore_unknown_fields = true }) catch return error.QueryFailed;
    if (raw.file) |f| return .{ .file = .{ .size = f.size, .hash = f.hash } };
    return if (raw.folder) .folder else .none;
}

pub const DiffSummary = struct {
    added: u64 = 0,
    modified: u64 = 0,
    deleted: u64 = 0,
    ann_added: u64 = 0,
    ann_changed: u64 = 0,
    ann_removed: u64 = 0,
    /// Items whose bytes held but whose split moved (train → val).
    split: u64 = 0,
};

/// The pair-diff files' format, in their names: d2 counts a split moved
/// as a change. Diffs kept in an older format are never read, only
/// rebuilt (the server records each kept diff's format, `version_diffs`).
pub const diff_format = "d2";

/// The joins every compare shares, after WITH: `ch` (items whose bytes
/// differ, by path), `acp` (annotations added, removed, or changed in
/// kind, class, geometry or attributes, with their item's path and both
/// versions of the shape). Geometry compares as stored text, which
/// Postgres normalized from jsonb, so formatting never counts. The two
/// versions' annotations join on (id, digest) alone; only the rows that
/// differ are then read whole (at 1M items, 1.5 s down to 0.5 s).
fn compareCtes(arena: std.mem.Allocator, a: Files, b: Files) Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\ia AS (SELECT path, hash, size, item_id, split FROM read_parquet('{0s}')),
        \\ib AS (SELECT path, hash, size, item_id, split FROM read_parquet('{1s}')),
        \\ch AS (SELECT coalesce(x.path, y.path) AS path,
        \\    CASE WHEN x.path IS NULL THEN 'added' WHEN y.path IS NULL THEN 'deleted'
        \\      WHEN x.hash IS DISTINCT FROM y.hash THEN 'modified' ELSE 'split' END AS change,
        \\    x.hash AS hash_a, y.hash AS hash_b, x.size AS size_a, y.size AS size_b, x.split AS split_a, y.split AS split_b
        \\  FROM ia x FULL JOIN ib y USING (path) WHERE x.hash IS DISTINCT FROM y.hash OR x.split IS DISTINCT FROM y.split),
        \\ids AS (SELECT coalesce(x.id, y.id) AS id
        \\  FROM (SELECT id, digest FROM read_parquet('{2s}')) x FULL JOIN (SELECT id, digest FROM read_parquet('{3s}')) y USING (id)
        \\  WHERE x.id IS NULL OR y.id IS NULL OR x.digest <> y.digest),
        \\ac AS (SELECT coalesce(x.id, y.id) AS id,
        \\    CASE WHEN x.id IS NULL THEN 'added' WHEN y.id IS NULL THEN 'removed' ELSE 'changed' END AS change,
        \\    coalesce(y.kind, x.kind) AS kind, coalesce(y.class, x.class) AS class,
        \\    coalesce(y.item_id, x.item_id) AS item,
        \\    CASE WHEN x.id IS NULL THEN NULL ELSE json_object('id', x.id, 'item_id', x.item_id, 'kind', x.kind, 'class', x.class,
        \\      'geometry', x.geometry, 'attrs', x.attrs, 'author', x.author, 'policy_ver', x.policy_ver) END AS before,
        \\    CASE WHEN y.id IS NULL THEN NULL ELSE json_object('id', y.id, 'item_id', y.item_id, 'kind', y.kind, 'class', y.class,
        \\      'geometry', y.geometry, 'attrs', y.attrs, 'author', y.author, 'policy_ver', y.policy_ver) END AS after
        \\  FROM (SELECT * FROM read_parquet('{2s}') WHERE id IN (SELECT id FROM ids)) x
        \\  FULL JOIN (SELECT * FROM read_parquet('{3s}') WHERE id IN (SELECT id FROM ids)) y USING (id)),
        \\touched AS (SELECT DISTINCT item FROM ac),
        \\acp AS (SELECT ac.*, coalesce(yi.path, xi.path) AS item_path FROM ac
        \\  LEFT JOIN (SELECT item_id, path FROM ib WHERE item_id IN (SELECT item FROM touched)) yi ON yi.item_id = ac.item
        \\  LEFT JOIN (SELECT item_id, path FROM ia WHERE item_id IN (SELECT item FROM touched)) xi ON xi.item_id = ac.item)
    , .{ try quote(arena, a.items), try quote(arena, b.items), try quote(arena, a.anns), try quote(arena, b.anns) });
}

/// The dashboard's compare: the summary, a page of item changes by path,
/// and — on the first page — the visual diff: the first `visual_items`
/// items an annotation changed on, by path, each at both versions with
/// its changed shapes before and after.
pub const visual_items = 60;

pub const VisualSide = struct { path: []const u8, hash: []const u8, item_id: ?[]const u8 = null, width: ?u32 = null, height: ?u32 = null };

pub const ComparePage = struct {
    summary: DiffSummary,
    changes: []const struct { change: []const u8, path: []const u8, hash_a: ?[]const u8, hash_b: ?[]const u8, size_a: ?u64 = null, size_b: ?u64, split_a: ?[]const u8 = null, split_b: ?[]const u8 = null },
    next: ?[]const u8,
    visual: []const struct {
        path: []const u8,
        before: ?VisualSide,
        after: ?VisualSide,
        shapes_before: []const Ann,
        shapes_after: []const Ann,
    },
    /// The first annotation changes, by item path (first page only).
    ann_changes: []const struct { change: []const u8, kind: ?[]const u8, class: ?[]const u8, item_path: ?[]const u8 },
    /// The annotation changes counted per class, most changed first, at
    /// most `max_limit` classes (first page only). A changed annotation
    /// counts under its class at the later version; "" is no class.
    by_class: []const ClassChanges = &.{},
    /// The folder the change list is narrowed to ("" for all): its changed
    /// subfolders by name, at most `max_folders`, each with its changes by
    /// kind, and the changes under it in all (first page only).
    folders: []const FolderChanges = &.{},
    under: Counts = .{},
};

pub const Counts = struct { added: u64 = 0, modified: u64 = 0, deleted: u64 = 0, split: u64 = 0 };
pub const FolderChanges = struct { name: []const u8, added: u64, modified: u64, deleted: u64, split: u64 };

pub const ClassChanges = struct { class: []const u8, added: u64, changed: u64, removed: u64 };

/// A pair's diff, computed once and kept (both versions are sealed): the
/// changed items by path, and the changed annotations by item path, each
/// with its shape before and after. Every compare reads these — a page,
/// or every line for `cid diff` — so the whole-version joins run once.
pub const DiffFiles = struct {
    items: []const u8,
    anns: []const u8,

    pub fn of(arena: std.mem.Allocator, dir: []const u8, a: []const u8, b: []const u8) Error!DiffFiles {
        return .{
            .items = try std.fmt.allocPrint(arena, "{s}/{s}-{s}." ++ diff_format ++ ".diff-items.parquet", .{ dir, a, b }),
            .anns = try std.fmt.allocPrint(arena, "{s}/{s}-{s}." ++ diff_format ++ ".diff-anns.parquet", .{ dir, a, b }),
        };
    }
};

/// Joins the two versions' indexes into the pair's diff files, each
/// renamed into place when complete, annotations first: a diff exists
/// once its items file does. `db` must be confined to their folder.
pub fn buildDiff(arena: std.mem.Allocator, io: std.Io, db: *duck.Db, a: Files, b: Files, out: DiffFiles) Error!void {
    const cwd = std.Io.Dir.cwd();
    const ctes = try compareCtes(arena, a, b);
    const steps = [_]struct { out: []const u8, select: []const u8 }{
        .{ .out = out.anns, .select = "SELECT change, id, kind, class, item, item_path, before, after FROM acp ORDER BY item_path, id" },
        .{ .out = out.items, .select = "SELECT change, path, hash_a, hash_b, size_a, size_b, split_a, split_b FROM ch ORDER BY path" },
    };
    var token: [8]u8 = undefined;
    io.random(&token);
    for (steps) |step| {
        // This build's own temp name: another server may diff the same
        // pair at once, and only the rename into place is shared.
        const tmp = try std.fmt.allocPrint(arena, "{s}.{x}.tmp", .{ step.out, &token });
        defer cwd.deleteFile(io, tmp) catch {};
        _ = try db.scalarText(arena, try std.fmt.allocPrint(arena, "COPY (WITH {s} {s}) TO '{s}' (FORMAT parquet)", .{ ctes, step.select, try quote(arena, tmp) }));
        std.Io.Dir.rename(cwd, tmp, cwd, step.out, io) catch return error.WriteFailed;
    }
}

fn summaryOf(arena: std.mem.Allocator, d: DiffFiles) Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\json_object('added', (SELECT count(*) FROM read_parquet('{0s}') WHERE change = 'added'),
        \\  'modified', (SELECT count(*) FROM read_parquet('{0s}') WHERE change = 'modified'),
        \\  'deleted', (SELECT count(*) FROM read_parquet('{0s}') WHERE change = 'deleted'),
        \\  'ann_added', (SELECT count(*) FROM read_parquet('{1s}') WHERE change = 'added'),
        \\  'ann_changed', (SELECT count(*) FROM read_parquet('{1s}') WHERE change = 'changed'),
        \\  'ann_removed', (SELECT count(*) FROM read_parquet('{1s}') WHERE change = 'removed'),
        \\  'split', (SELECT count(*) FROM read_parquet('{0s}') WHERE change = 'split'))
    , .{ try quote(arena, d.items), try quote(arena, d.anns) });
}

/// `prefix` narrows the change list to one folder ("" for every path, else
/// ending in '/'), as the Files tab opens one: its changed subfolders come
/// with their counts, a folder tree walked a level at a time.
pub fn comparePage(arena: std.mem.Allocator, db: *duck.Db, a: Files, b: Files, d: DiffFiles, after: ?[]const u8, limit: u32, prefix: []const u8) Error!ComparePage {
    const sql = try std.fmt.allocPrint(arena,
        \\WITH ch AS (SELECT * FROM read_parquet('{0s}')),
        \\acp AS (SELECT * FROM read_parquet('{1s}')),
        \\inside AS (SELECT *, substr(path, length($3::VARCHAR) + 1) AS rest FROM ch WHERE starts_with(path, $3::VARCHAR)),
        \\page1 AS (SELECT * FROM inside WHERE $1::VARCHAR IS NULL OR path > $1::VARCHAR ORDER BY path LIMIT $2 + 1),
        \\page AS (SELECT * FROM page1 ORDER BY path LIMIT $2),
        \\last AS (SELECT max(path) AS p, (SELECT count(*) FROM page1) AS n FROM page),
        \\vis AS (SELECT item, min(item_path) AS item_path FROM acp WHERE $1::VARCHAR IS NULL GROUP BY item ORDER BY 2 LIMIT {4d}),
        \\sa AS (SELECT path, hash, item_id FROM read_parquet('{2s}') WHERE item_id IN (SELECT item FROM vis)),
        \\sb AS (SELECT path, hash, item_id FROM read_parquet('{3s}') WHERE item_id IN (SELECT item FROM vis))
        \\SELECT json_object(
        \\  'summary', {5s},
        \\  'changes', (SELECT coalesce(to_json(list(json_object('change', change, 'path', path, 'hash_a', hash_a, 'hash_b', hash_b, 'size_a', size_a, 'size_b', size_b, 'split_a', split_a, 'split_b', split_b) ORDER BY path)), '[]'::JSON) FROM page),
        \\  'next', (SELECT CASE WHEN n > $2 THEN p END FROM last),
        \\  'folders', (SELECT coalesce(to_json(list(json_object('name', name, 'added', ad, 'modified', mo, 'deleted', de, 'split', sp) ORDER BY name)), '[]'::JSON)
        \\    FROM (SELECT split_part(rest, '/', 1) AS name, count(*) FILTER (WHERE change = 'added') AS ad,
        \\        count(*) FILTER (WHERE change = 'modified') AS mo, count(*) FILTER (WHERE change = 'deleted') AS de,
        \\        count(*) FILTER (WHERE change = 'split') AS sp
        \\      FROM inside WHERE $1::VARCHAR IS NULL AND contains(rest, '/') GROUP BY 1 ORDER BY 1 LIMIT {7d})),
        \\  'under', (SELECT json_object('added', count(*) FILTER (WHERE change = 'added'), 'modified', count(*) FILTER (WHERE change = 'modified'),
        \\      'deleted', count(*) FILTER (WHERE change = 'deleted'), 'split', count(*) FILTER (WHERE change = 'split')) FROM inside WHERE $1::VARCHAR IS NULL),
        \\  'visual', (SELECT coalesce(to_json(list(json_object('path', v.item_path,
        \\      'before', (SELECT json_object('path', path, 'hash', hash, 'item_id', item_id) FROM sa WHERE sa.item_id = v.item LIMIT 1),
        \\      'after', (SELECT json_object('path', path, 'hash', hash, 'item_id', item_id) FROM sb WHERE sb.item_id = v.item LIMIT 1),
        \\      'shapes_before', (SELECT coalesce(to_json(list(before ORDER BY id) FILTER (WHERE before IS NOT NULL)), '[]'::JSON) FROM acp WHERE acp.item = v.item),
        \\      'shapes_after', (SELECT coalesce(to_json(list(after ORDER BY id) FILTER (WHERE after IS NOT NULL)), '[]'::JSON) FROM acp WHERE acp.item = v.item))
        \\    ORDER BY v.item_path)), '[]'::JSON) FROM vis v),
        \\  'ann_changes', (SELECT coalesce(to_json(list(json_object('change', change, 'kind', kind, 'class', class, 'item_path', item_path)
        \\      ORDER BY item_path, id)), '[]'::JSON)
        \\    FROM (SELECT * FROM acp WHERE $1::VARCHAR IS NULL ORDER BY item_path, id LIMIT {6d})),
        \\  'by_class', (SELECT coalesce(to_json(list(json_object('class', class, 'added', a, 'changed', c, 'removed', r)
        \\      ORDER BY a + c + r DESC, class)), '[]'::JSON)
        \\    FROM (SELECT coalesce(class, '') AS class, count(*) FILTER (WHERE change = 'added') AS a,
        \\        count(*) FILTER (WHERE change = 'changed') AS c, count(*) FILTER (WHERE change = 'removed') AS r
        \\      FROM acp WHERE $1::VARCHAR IS NULL GROUP BY 1 ORDER BY count(*) DESC, 1 LIMIT {6d}))
        \\)::VARCHAR
    , .{ try quote(arena, d.items), try quote(arena, d.anns), try quote(arena, a.items), try quote(arena, b.items), visual_items, try summaryOf(arena, d), max_limit, max_folders });
    const text = (try db.scalarTextArgs(arena, sql, &.{ .{ .text = after }, .{ .int = limit }, .{ .text = prefix } })) orelse return error.QueryFailed;
    return std.json.parseFromSliceLeaky(ComparePage, arena, text, .{ .ignore_unknown_fields = true }) catch error.QueryFailed;
}

/// The CLI's compare: every change, as two JSON-lines files DuckDB writes
/// in its folder (items by path; annotations by item path and id) from
/// the pair's diff, and the summary. The caller turns the files into the
/// diff `cid diff` reads.
pub const CompareFiles = struct { items: []const u8, anns: []const u8 };

pub fn compareLines(arena: std.mem.Allocator, db: *duck.Db, d: DiffFiles, out: CompareFiles) Error!DiffSummary {
    _ = try db.scalarText(arena, try std.fmt.allocPrint(arena, "COPY (SELECT change, path, hash_a, hash_b, size_a, size_b, split_a, split_b FROM read_parquet('{s}') ORDER BY path) TO '{s}' (FORMAT json)", .{ try quote(arena, d.items), try quote(arena, out.items) }));
    _ = try db.scalarText(arena, try std.fmt.allocPrint(arena, "COPY (SELECT change AS ann, id, kind, class, item_path FROM read_parquet('{s}') ORDER BY item_path, id) TO '{s}' (FORMAT json)", .{ try quote(arena, d.anns), try quote(arena, out.anns) }));
    const text = (try db.scalarText(arena, try std.fmt.allocPrint(arena, "SELECT {s}::VARCHAR", .{try summaryOf(arena, d)}))) orelse return error.QueryFailed;
    return std.json.parseFromSliceLeaky(DiffSummary, arena, text, .{}) catch error.QueryFailed;
}

// ---------------------------------------------------------------------------

/// A small annotated version, as index lines: three items in two splits,
/// one without an extension, boxes of two classes, one with no class.
const fixture_items =
    \\{"path":"README","hash":"dd","size":4,"split":null,"item_id":null,"ext":"file","classes":[]}
    \\{"path":"img/a.jpg","hash":"aa","size":1,"split":"train","item_id":"i1","ext":".jpg","classes":["person","person"],"attrs":["confidence=0.25"],"authors":["agent","agent"],"policies":["p1"]}
    \\{"path":"img/b.JPG","hash":"bb","size":2,"split":"train","item_id":"i2","ext":".jpg","classes":["car"],"attrs":["confidence=0.75","occluded=true"],"idents":["car-0042"],"authors":["agent"],"policies":["p2"]}
    \\{"path":"img/c.png","hash":"cc","size":3,"split":"val","item_id":"i3","ext":".png","classes":[""],"attrs":["confidence=0.5"],"authors":["user:r"],"policies":["p1"]}
    \\
;
const fixture_anns =
    \\{"id":"x1","item_id":"i1","kind":"box","class":"person","geometry":{"x":1,"y":2,"w":3,"h":4},"attrs":null,"author":"agent","policy_ver":"p1"}
    \\{"id":"x2","item_id":"i1","kind":"box","class":"person","geometry":{"x":0,"y":0,"w":1,"h":1},"attrs":null,"author":"agent","policy_ver":"p1"}
    \\{"id":"x3","item_id":"i2","kind":"box","class":"car","geometry":null,"attrs":{"occluded":true},"author":"agent","policy_ver":"p2"}
    \\{"id":"x4","item_id":"i3","kind":"point","class":null,"geometry":null,"attrs":null,"author":"user:r","policy_ver":"p1"}
    \\
;

fn writeFixture(arena: std.mem.Allocator, io: std.Io, db: *duck.Db, dir: []const u8, name: []const u8, items: []const u8, anns: []const u8) !Files {
    const files = try Files.of(arena, dir, name);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = files.items_lines, .data = items });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = files.ann_lines, .data = anns });
    try convertIndex(arena, io, db, files);
    return files;
}

fn countOf(list: []const Facet, value: []const u8) ?u64 {
    for (list) |f| if (std.mem.eql(u8, f.value, value)) return f.count;
    return null;
}

test "browse: pages, facets, cursor, the open item, sizes, folders and compare" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var db = try duck.Db.open(arena, .{ .allowed_dir = dir });
    defer db.close();
    const v1 = try writeFixture(arena, io, &db, dir, "v1", fixture_items, fixture_anns);

    // Everything: bytewise path order (uppercase sorts first), counts,
    // facets and the class chips.
    const all = try queryIndex(arena, &db, v1, .{});
    try std.testing.expectEqual(@as(u64, 4), all.total);
    try std.testing.expectEqualStrings("README", all.items[0].path);
    try std.testing.expectEqualStrings("img/a.jpg", all.items[1].path);
    try std.testing.expect(all.next == null);
    try std.testing.expectEqual(@as(?u64, 2), countOf(all.facets.split, "train"));
    try std.testing.expectEqual(@as(?u64, 1), countOf(all.facets.split, ""));
    try std.testing.expectEqual(@as(?u64, 2), countOf(all.facets.type, ".jpg"));
    try std.testing.expectEqual(@as(?u64, 1), countOf(all.facets.class, "person")); // items, not boxes
    try std.testing.expectEqualStrings("train", all.facets.split[0].value); // biggest first
    try std.testing.expectEqualStrings("", all.classes[0].value); // chips by name
    try std.testing.expectEqual(@as(?u64, 2), countOf(all.classes, "person")); // boxes, not items
    try std.testing.expectEqual(@as(usize, 2), all.items[1].annotations.len);
    try std.testing.expectEqual(@as(i64, 3), all.items[1].annotations[0].geometry.?.object.get("w").?.integer);

    // Each facet counts against the other filters, never its own.
    const train = try queryIndex(arena, &db, v1, .{ .split = "train" });
    try std.testing.expectEqual(@as(u64, 2), train.matched);
    try std.testing.expectEqual(@as(?u64, 1), countOf(train.facets.split, "val"));
    try std.testing.expectEqual(@as(?u64, null), countOf(train.facets.class, ""));
    const cars = try queryIndex(arena, &db, v1, .{ .class = "car", .q = "IMG/" });
    try std.testing.expectEqualStrings("img/b.JPG", cars.items[0].path);
    // An active value with no match stays listed, at zero.
    const none = try queryIndex(arena, &db, v1, .{ .type = ".wav" });
    try std.testing.expectEqual(@as(?u64, 0), countOf(none.facets.type, ".wav"));
    // The cursor walks every match exactly once.
    var seen: usize = 0;
    var after: ?[]const u8 = null;
    while (true) {
        const page = try queryIndex(arena, &db, v1, .{ .limit = 3, .after = after });
        seen += page.items.len;
        after = page.next orelse break;
    }
    try std.testing.expectEqual(@as(usize, 4), seen);
    // Without facets: the same page, items, cursor and open item, but no
    // counts (a next page, a sample, an item opened from a link).
    const lean = try queryIndex(arena, &db, v1, .{ .limit = 3, .item = "README", .facets = false });
    try std.testing.expectEqual(@as(usize, 3), lean.items.len);
    try std.testing.expectEqualStrings(all.items[0].path, lean.items[0].path);
    try std.testing.expectEqual(all.items[0].annotations.len, lean.items[0].annotations.len);
    try std.testing.expect(lean.next != null);
    try std.testing.expectEqualStrings("README", lean.open.?.path);
    try std.testing.expectEqual(@as(u64, 0), lean.total);
    try std.testing.expectEqual(@as(usize, 0), lean.facets.split.len + lean.facets.class.len + lean.facets.type.len + lean.classes.len);
    // By annotation count: unannotated, one, a few; the facet a histogram
    // in bucket order, counted against the other filters.
    const bare = try queryIndex(arena, &db, v1, .{ .anns = "0" });
    try std.testing.expectEqual(@as(u64, 1), bare.matched);
    try std.testing.expectEqualStrings("README", bare.items[0].path);
    try std.testing.expectEqual(@as(u64, 2), (try queryIndex(arena, &db, v1, .{ .anns = "1" })).matched);
    try std.testing.expectEqualStrings("img/a.jpg", (try queryIndex(arena, &db, v1, .{ .anns = "2-4" })).items[0].path);
    try std.testing.expectEqualStrings("0", all.facets.anns[0].value);
    try std.testing.expectEqual(@as(?u64, 2), countOf(all.facets.anns, "1"));
    try std.testing.expectEqual(@as(?u64, 1), countOf(train.facets.anns, "1")); // b.JPG; c.png is val
    // By attribute value: the occluded car's image, and the value counted.
    const occluded = try queryIndex(arena, &db, v1, .{ .attr = "occluded=true" });
    try std.testing.expectEqual(@as(u64, 1), occluded.matched);
    try std.testing.expectEqualStrings("img/b.JPG", occluded.items[0].path);
    try std.testing.expectEqual(@as(?u64, 1), countOf(all.facets.attr, "occluded=true"));
    try std.testing.expectEqual(@as(u64, 0), (try queryIndex(arena, &db, v1, .{ .attr = "occluded=false" })).matched);
    // By size: every fixture file is under 10 KB; the facet a histogram
    // in bucket order, an active empty bucket kept at zero.
    try std.testing.expectEqual(@as(?u64, 4), countOf(all.facets.size, "<10KB"));
    try std.testing.expectEqual(@as(u64, 4), (try queryIndex(arena, &db, v1, .{ .size = "<10KB" })).matched);
    const big = try queryIndex(arena, &db, v1, .{ .size = "1MB-10MB" });
    try std.testing.expectEqual(@as(u64, 0), big.matched);
    try std.testing.expectEqualStrings("<10KB", big.facets.size[0].value);
    try std.testing.expectEqual(@as(?u64, 0), countOf(big.facets.size, "1MB-10MB"));
    try std.testing.expectEqual(@as(u64, 0), (try queryIndex(arena, &db, v1, .{ .size = "huge" })).matched);
    try std.testing.expectEqual(@as(?u64, 2), countOf((try queryIndex(arena, &db, v1, .{ .size = "<10KB", .split = "train" })).facets.size, "<10KB"));
    // Numeric attributes: their keys and ranges (a boolean is no number),
    // and one key's histogram across its whole range when asked for.
    try std.testing.expectEqual(@as(usize, 1), all.facets.nums.len);
    try std.testing.expectEqualStrings("confidence", all.facets.nums[0].key);
    try std.testing.expectEqual(@as(f64, 0.25), all.facets.nums[0].min);
    try std.testing.expectEqual(@as(f64, 0.75), all.facets.nums[0].max);
    try std.testing.expectEqual(@as(u64, 3), all.facets.nums[0].count);
    try std.testing.expect(all.facets.hist == null); // not asked for
    const conf = try queryIndex(arena, &db, v1, .{ .num = "confidence" });
    try std.testing.expectEqual(@as(u64, 4), conf.matched); // a histogram filters nothing
    const bins = conf.facets.hist.?.bins;
    try std.testing.expectEqual(@as(usize, hist_bins), bins.len);
    try std.testing.expectEqual(@as(u64, 1), bins[0]); // 0.25, the low end
    try std.testing.expectEqual(@as(u64, 1), bins[10]); // 0.5, the middle
    try std.testing.expectEqual(@as(u64, 1), bins[hist_bins - 1]); // 0.75, the high end, in the last bin
    // A range: from included, to excluded; an open end runs to the top.
    const upper = try queryIndex(arena, &db, v1, .{ .num = "confidence", .num_from = 0.5 });
    try std.testing.expectEqual(@as(u64, 2), upper.matched);
    try std.testing.expectEqual(@as(u64, 1), upper.facets.hist.?.bins[0]); // its own range left out
    const middle = try queryIndex(arena, &db, v1, .{ .num = "confidence", .num_from = 0.5, .num_to = 0.75 });
    try std.testing.expectEqual(@as(u64, 1), middle.matched);
    try std.testing.expectEqualStrings("img/c.png", middle.items[0].path);
    // The list facets count against the range, as against any filter: the
    // same as a page of c.png alone.
    const just_c = try queryIndex(arena, &db, v1, .{ .q = "img/c.png" });
    inline for (.{ "attr", "author", "policy" }) |name| {
        const got = @field(middle.facets, name);
        const want = @field(just_c.facets, name);
        try std.testing.expectEqual(want.len, got.len);
        for (want) |f| try std.testing.expectEqual(@as(?u64, f.count), countOf(got, f.value));
    }
    // Other filters narrow the histogram, as they do every facet.
    const train_conf = try queryIndex(arena, &db, v1, .{ .num = "confidence", .split = "train" });
    try std.testing.expectEqual(@as(u64, 0), train_conf.facets.hist.?.bins[10]); // c.png is val
    try std.testing.expectEqual(@as(u64, 1), train_conf.facets.hist.?.bins[0]);
    try std.testing.expect((try queryIndex(arena, &db, v1, .{ .num = "occluded" })).facets.hist == null); // no numbers
    try std.testing.expectEqual(@as(u64, 0), (try queryIndex(arena, &db, v1, .{ .num = "confidence", .num_from = 2 })).matched);
    // By author and by labelling policy version: items with any annotation
    // of theirs, each facet counted against the other filters, an item
    // with no annotations under none.
    try std.testing.expectEqual(@as(?u64, 2), countOf(all.facets.author, "agent"));
    try std.testing.expectEqualStrings("agent", all.facets.author[0].value); // most common first
    try std.testing.expectEqual(@as(?u64, 2), countOf(all.facets.policy, "p1"));
    const by_r = try queryIndex(arena, &db, v1, .{ .author = "user:r" });
    try std.testing.expectEqual(@as(u64, 1), by_r.matched);
    try std.testing.expectEqualStrings("img/c.png", by_r.items[0].path);
    try std.testing.expectEqual(@as(?u64, 2), countOf(by_r.facets.author, "agent")); // its own filter left out
    try std.testing.expectEqual(@as(?u64, null), countOf(by_r.facets.policy, "p2")); // narrowed by the author
    const p2_train = try queryIndex(arena, &db, v1, .{ .policy = "p2", .split = "train" });
    try std.testing.expectEqual(@as(u64, 1), p2_train.matched);
    try std.testing.expectEqualStrings("img/b.JPG", p2_train.items[0].path);
    try std.testing.expectEqual(@as(?u64, 1), countOf(p2_train.facets.policy, "p1")); // a.jpg
    const nobody = try queryIndex(arena, &db, v1, .{ .author = "user:nobody" });
    try std.testing.expectEqual(@as(u64, 0), nobody.matched);
    try std.testing.expectEqual(@as(?u64, 0), countOf(nobody.facets.author, "user:nobody")); // kept, at zero
    // By identity, exactly: no facet, and it narrows every other count.
    const who = try queryIndex(arena, &db, v1, .{ .identity = "car-0042" });
    try std.testing.expectEqual(@as(u64, 1), who.matched);
    try std.testing.expectEqualStrings("img/b.JPG", who.items[0].path);
    try std.testing.expectEqual(@as(?u64, 1), countOf(who.facets.split, "train"));
    try std.testing.expectEqual(@as(u64, 0), (try queryIndex(arena, &db, v1, .{ .identity = "car-004" })).matched);
    // A sample: spread by a hash of the paths, not the first by path, the
    // same every time, in path order, with no cursor.
    for (0..2) |_| {
        const some = try queryIndex(arena, &db, v1, .{ .limit = 2, .sample = true, .after = "zzz", .facets = false });
        try std.testing.expectEqual(@as(usize, 2), some.items.len);
        try std.testing.expectEqualStrings("img/a.jpg", some.items[0].path);
        try std.testing.expectEqualStrings("img/b.JPG", some.items[1].path);
        try std.testing.expect(some.next == null);
    }
    try std.testing.expectEqual(@as(usize, 4), (try queryIndex(arena, &db, v1, .{ .limit = 10, .sample = true })).items.len);
    // Every file under a folder, a page at a time, and what a path is.
    var under_seen: usize = 0;
    var under_after: ?[]const u8 = null;
    while (true) {
        const page = try filesUnder(arena, &db, v1, "img/", under_after, 2);
        for (page.files) |f| try std.testing.expect(std.mem.startsWith(u8, f.path, "img/"));
        under_seen += page.files.len;
        under_after = page.next orelse break;
    }
    try std.testing.expectEqual(@as(usize, 3), under_seen);
    try std.testing.expectEqual(@as(usize, 4), (try filesUnder(arena, &db, v1, "", null, 10)).files.len);
    try std.testing.expectEqualStrings("aa", (try pathInfo(arena, &db, v1, "img/a.jpg")).file.hash);
    try std.testing.expect((try pathInfo(arena, &db, v1, "img")) == .folder);
    try std.testing.expect((try pathInfo(arena, &db, v1, "im")) == .none);
    // The open item comes with any page, whatever the filters.
    const open = try queryIndex(arena, &db, v1, .{ .split = "val", .item = "README" });
    try std.testing.expectEqualStrings("README", open.open.?.path);
    // A hostile filter is a value, not SQL.
    try std.testing.expectEqual(@as(u64, 0), (try queryIndex(arena, &db, v1, .{ .q = "'); DROP TABLE x; --" })).matched);

    // Subset sizes: splits × classes, as `cid clone --split --class` keeps.
    const everything = try subsetSize(arena, &db, v1, &.{}, &.{});
    try std.testing.expectEqual(Size{ .items = 4, .bytes = 10, .total = 4 }, everything);
    try std.testing.expectEqual(Size{ .items = 2, .bytes = 3, .total = 4 }, try subsetSize(arena, &db, v1, &.{"train"}, &.{}));
    try std.testing.expectEqual(Size{ .items = 1, .bytes = 2, .total = 4 }, try subsetSize(arena, &db, v1, &.{ "train", "val" }, &.{"car"}));

    // Folders: the top holds README and one folder of three.
    const top = try listDir(arena, &db, v1, "", null, 100);
    try std.testing.expectEqual(@as(usize, 1), top.folders.len);
    try std.testing.expectEqualStrings("img", top.folders[0].name);
    try std.testing.expectEqual(@as(u64, 3), top.folders[0].items);
    try std.testing.expectEqual(@as(u64, 6), top.folders[0].bytes);
    try std.testing.expectEqualStrings("README", top.files[0].path);
    const img = try listDir(arena, &db, v1, "img/", null, 2);
    try std.testing.expectEqual(@as(u64, 3), img.files_total);
    try std.testing.expectEqualStrings("img/b.JPG", img.next.?);
    const rest = try listDir(arena, &db, v1, "img/", img.next, 2);
    try std.testing.expectEqualStrings("img/c.png", rest.files[0].path);

    // Compare: README gone, a.jpg's bytes changed, d.txt new, c.png
    // moved from val to train with its bytes as they were; box x1 moved,
    // x3 removed, x5 added on b.JPG.
    const v2 = try writeFixture(arena, io, &db, dir, "v2",
        \\{"path":"d.txt","hash":"ee","size":5,"split":null,"item_id":null,"ext":".txt","classes":[]}
        \\{"path":"img/a.jpg","hash":"a2","size":1,"split":"train","item_id":"i1","ext":".jpg","classes":["person","person"]}
        \\{"path":"img/b.JPG","hash":"bb","size":2,"split":"train","item_id":"i2","ext":".jpg","classes":["car"]}
        \\{"path":"img/c.png","hash":"cc","size":3,"split":"train","item_id":"i3","ext":".png","classes":[""]}
        \\
    ,
        \\{"id":"x1","item_id":"i1","kind":"box","class":"person","geometry":{"y":2,"x":9,"h":4,"w":3},"attrs":null,"author":"user:r","policy_ver":"p1"}
        \\{"id":"x2","item_id":"i1","kind":"box","class":"person","geometry":{"x":0,"y":0,"w":1,"h":1},"attrs":null,"author":"agent","policy_ver":"p1"}
        \\{"id":"x4","item_id":"i3","kind":"point","class":null,"geometry":null,"attrs":null,"author":"user:r","policy_ver":"p1"}
        \\{"id":"x5","item_id":"i2","kind":"box","class":"car","geometry":{"x":5,"y":5,"w":5,"h":5},"attrs":null,"author":"user:r","policy_ver":"p1"}
        \\
    );
    const d12 = try DiffFiles.of(arena, dir, "v1", "v2");
    try buildDiff(arena, io, &db, v1, v2, d12);
    const cmp = try comparePage(arena, &db, v1, v2, d12, null, 2, "");
    try std.testing.expectEqual(DiffSummary{ .added = 1, .modified = 1, .deleted = 1, .ann_added = 1, .ann_changed = 1, .ann_removed = 1, .split = 1 }, cmp.summary);
    try std.testing.expectEqualStrings("README", cmp.changes[0].path);
    try std.testing.expectEqualStrings("deleted", cmp.changes[0].change);
    // Each change has its size before and after: gone, then new.
    try std.testing.expectEqual(@as(?u64, 4), cmp.changes[0].size_a);
    try std.testing.expectEqual(@as(?u64, null), cmp.changes[0].size_b);
    try std.testing.expectEqualStrings("d.txt", cmp.changes[1].path);
    try std.testing.expectEqual(@as(?u64, null), cmp.changes[1].size_a);
    try std.testing.expectEqual(@as(?u64, 5), cmp.changes[1].size_b);
    try std.testing.expectEqualStrings("d.txt", cmp.next.?);
    try std.testing.expectEqual(@as(usize, 2), cmp.visual.len); // a.jpg (moved box), b.JPG (one gone, one new)
    try std.testing.expectEqualStrings("img/a.jpg", cmp.visual[0].path);
    try std.testing.expectEqual(@as(i64, 1), cmp.visual[0].shapes_before[0].geometry.?.object.get("x").?.integer);
    try std.testing.expectEqual(@as(i64, 9), cmp.visual[0].shapes_after[0].geometry.?.object.get("x").?.integer);
    try std.testing.expectEqualStrings("aa", cmp.visual[0].before.?.hash);
    try std.testing.expectEqualStrings("a2", cmp.visual[0].after.?.hash);
    const page2 = try comparePage(arena, &db, v1, v2, d12, cmp.next, 2, "");
    try std.testing.expectEqualStrings("img/a.jpg", page2.changes[0].path);
    try std.testing.expectEqualStrings("split", page2.changes[1].change);
    try std.testing.expectEqualStrings("val", page2.changes[1].split_a.?);
    try std.testing.expectEqualStrings("train", page2.changes[1].split_b.?);
    try std.testing.expectEqual(@as(usize, 0), page2.visual.len);
    try std.testing.expect(page2.next == null); // the last page says so
    // A folder at a time: at the top, img/ holds a change of bytes and a
    // change of split; opened, its changes alone, and no folders under it.
    try std.testing.expectEqual(@as(usize, 1), cmp.folders.len);
    try std.testing.expectEqualStrings("img", cmp.folders[0].name);
    try std.testing.expectEqual(FolderChanges{ .name = cmp.folders[0].name, .added = 0, .modified = 1, .deleted = 0, .split = 1 }, cmp.folders[0]);
    try std.testing.expectEqual(Counts{ .added = 1, .modified = 1, .deleted = 1, .split = 1 }, cmp.under);
    const in_img = try comparePage(arena, &db, v1, v2, d12, null, 5, "img/");
    try std.testing.expectEqual(@as(usize, 2), in_img.changes.len);
    try std.testing.expectEqualStrings("img/a.jpg", in_img.changes[0].path);
    try std.testing.expectEqualStrings("img/c.png", in_img.changes[1].path);
    try std.testing.expectEqual(@as(usize, 0), in_img.folders.len);
    try std.testing.expectEqual(Counts{ .modified = 1, .split = 1 }, in_img.under);
    try std.testing.expect(in_img.next == null);
    // The summary stays the whole comparison's.
    try std.testing.expectEqual(cmp.summary, in_img.summary);
    try std.testing.expectEqual(@as(usize, 3), cmp.ann_changes.len);
    try std.testing.expectEqualStrings("img/a.jpg", cmp.ann_changes[0].item_path.?);
    try std.testing.expectEqual(@as(usize, 0), page2.ann_changes.len);
    // Per class: a car box replaced (one removed, one added), a person box moved.
    try std.testing.expectEqual(@as(usize, 2), cmp.by_class.len);
    try std.testing.expectEqualDeep(ClassChanges{ .class = "car", .added = 1, .changed = 0, .removed = 1 }, cmp.by_class[0]);
    try std.testing.expectEqualDeep(ClassChanges{ .class = "person", .added = 0, .changed = 1, .removed = 0 }, cmp.by_class[1]);
    try std.testing.expectEqual(@as(usize, 0), page2.by_class.len);

    // Changed since v1: every item v2 holds is, by bytes (a.jpg), by being
    // new (d.txt), by its split (c.png) or by its annotations alone
    // (b.JPG); README, deleted, is not in v2 to show. The facets count
    // the changed items only, and the other filters narrow them further.
    const since = try queryIndex(arena, &db, v2, .{ .since = d12 });
    try std.testing.expectEqual(@as(u64, 4), since.total);
    try std.testing.expectEqual(@as(u64, 4), since.matched);
    try std.testing.expectEqual(@as(?u64, 3), countOf(since.facets.split, "train"));
    const since_cars = try queryIndex(arena, &db, v2, .{ .since = d12, .class = "car" });
    try std.testing.expectEqual(@as(u64, 1), since_cars.matched);
    try std.testing.expectEqualStrings("img/b.JPG", since_cars.items[0].path);
    // Against itself nothing changed; the open item still comes.
    const d22 = try DiffFiles.of(arena, dir, "v2", "v2");
    try buildDiff(arena, io, &db, v2, v2, d22);
    const still = try queryIndex(arena, &db, v2, .{ .since = d22, .item = "d.txt" });
    try std.testing.expectEqual(@as(u64, 0), still.matched);
    try std.testing.expectEqual(@as(usize, 0), still.items.len);
    try std.testing.expectEqualStrings("d.txt", still.open.?.path);
    try std.testing.expectEqual(@as(usize, 0), (try queryIndex(arena, &db, v2, .{ .since = d22, .facets = false })).items.len);

    // The CLI's lines: the same changes, in files DuckDB writes.
    const out: CompareFiles = .{
        .items = try std.fmt.allocPrint(arena, "{s}/c.items.jsonl", .{dir}),
        .anns = try std.fmt.allocPrint(arena, "{s}/c.anns.jsonl", .{dir}),
    };
    const sum = try compareLines(arena, &db, d12, out);
    try std.testing.expectEqual(cmp.summary, sum);
    const lines = try std.Io.Dir.cwd().readFileAlloc(io, out.items, arena, .limited(1 << 20));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, lines, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, lines, "\"change\":\"split\",\"path\":\"img/c.png\"") != null);
    try std.testing.expect(std.mem.startsWith(u8, lines, "{\"change\":\"deleted\",\"path\":\"README\""));
    const ann_lines = try std.Io.Dir.cwd().readFileAlloc(io, out.anns, arena, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, ann_lines, "\"ann\":\"changed\",\"id\":\"x1\",\"kind\":\"box\",\"class\":\"person\",\"item_path\":\"img/a.jpg\"") != null);
}

/// A file found by its path, in one of the indexes searched.
pub const FoundFile = struct {
    /// Which of `items` it is in, by its position.
    index: u32,
    path: []const u8,
    size: u64,
};

/// Paths holding `q` (any case), across several versions' items indexes at
/// once: the path column alone is read, every match under a `limit`, in
/// path order within each index. Nothing but the indexes is read.
pub fn findPaths(arena: std.mem.Allocator, db: *duck.Db, items: []const []const u8, q: []const u8, limit: u32) Error![]FoundFile {
    if (items.len == 0) return &.{};
    var list: std.ArrayList(u8) = .empty;
    for (items, 0..) |p, i| try list.print(arena, "{s}'{s}'", .{ if (i == 0) "" else ", ", try quote(arena, p) });
    const sql = try std.fmt.allocPrint(arena,
        \\SELECT coalesce(to_json(list(json_object('index', i, 'path', path, 'size', size) ORDER BY i, path)), '[]'::JSON)::VARCHAR
        \\FROM (SELECT list_position([{0s}], filename) - 1 AS i, path, size
        \\  FROM read_parquet([{0s}], filename = true)
        \\  WHERE contains(lower(path), lower($1::VARCHAR))
        \\  ORDER BY i, path LIMIT {1d})
    , .{ list.items, limit });
    const text = (try db.scalarTextArgs(arena, sql, &.{.{ .text = q }})) orelse return &.{};
    return std.json.parseFromSliceLeaky([]FoundFile, arena, text, .{ .ignore_unknown_fields = true }) catch error.QueryFailed;
}
