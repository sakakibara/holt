//! The base of a kept path held as a copy: what the working tree and the
//! kept copy both held at the last exchange, per file, with the stat each
//! side had then. Bases live in the clone's state directory, one per
//! working tree and path (`kept-bases/<id(tree)>/<id(rel)>.json`), and are
//! tied to the working tree by a random id in its git directory
//! (`holt-tree-id`), so a working tree made again at the same place never
//! inherits one.

const std = @import("std");
const builtin = @import("builtin");
const json = @import("json");
const fsutil = @import("../fsutil.zig");
const paths = @import("paths.zig");
const content = @import("content.zig");
const clone = @import("clone.zig");
const testing = std.testing;

const io = fsutil.io;

pub const version = 1;
const dir_name = "kept-bases";
const tree_id_name = "holt-tree-id";

/// What a stat said about one side of a file at the last exchange.
pub const Stat = struct {
    size: u64,
    mtime_ns: i96,
    /// Zero where the filesystem keeps no change time.
    ctime_ns: i96,
    ino: u128,

    pub fn eql(a: Stat, b: Stat) bool {
        return a.size == b.size and a.mtime_ns == b.mtime_ns and a.ctime_ns == b.ctime_ns and a.ino == b.ino;
    }
};

/// One file of the path: the path itself (`path` "") for a kept file, or
/// a member, `/`-joined under the kept directory.
pub const File = struct {
    path: []const u8,
    sha256: [64]u8,
    exec: bool,
    local: ?Stat = null,
    kept: ?Stat = null,
    /// Whether this working tree's own push left the file as recorded.
    pushed: bool = false,
};

pub const Base = struct {
    rel: []const u8,
    tree: []const u8,
    nonce: []const u8,
    /// The kept directory's identity (`content.identity`) at the last
    /// exchange; null for a kept file.
    kept_dir_id: ?[]const u8 = null,
    /// While the kept directory is changing: its identity and content as
    /// the last exchange found them, so the next can tell it has settled.
    seen_dir_id: ?[]const u8 = null,
    seen_dir_sha256: ?[64]u8 = null,
    files: []const File,
    recorded_ns: i96,
    /// Whether an executable bit pushed to the kept copy did not read back
    /// there, so exec is not compared for this path.
    exec_ignored: bool = false,

    pub fn file(b: Base, p: []const u8) ?File {
        for (b.files) |f| if (std.mem.eql(u8, f.path, p)) return f;
        return null;
    }
};

pub const Read = union(enum) {
    /// No base, or one this working tree did not write: missing,
    /// malformed, or for another working tree or nonce.
    absent,
    base: Base,
    /// A base of a version this holt does not know.
    newer,
    /// A base file is there but cannot be read.
    unreadable,
};

/// The stat of the file at `path`, not followed if it is a link; null when
/// absent.
pub fn statOf(path: []const u8) !?Stat {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return .{ .size = st.size, .mtime_ns = st.mtime.nanoseconds, .ctime_ns = st.ctime.nanoseconds, .ino = @intCast(st.inode) };
}

/// The coarsest timestamp granularity holt allows for (FAT's two seconds):
/// a write after a stat may still carry a time this much older.
pub const granularity_ns: i96 = 2 * std.time.ns_per_s;

/// Whether a side whose stat is now `now` may be taken to hold what was
/// recorded without reading it: the stat is unchanged, and its times are
/// older than the record by more than the filesystem's granularity, so no
/// write after the record can hide behind them. A filesystem without a
/// change time is always read. `recorded_ns` is the clock before the
/// recorded stats were taken.
pub fn fresh(now: Stat, recorded: ?Stat, recorded_ns: i96) bool {
    const r = recorded orelse return false;
    if (!now.eql(r) or now.ctime_ns == 0) return false;
    return now.mtime_ns + granularity_ns < recorded_ns and now.ctime_ns + granularity_ns < recorded_ns;
}

fn treeIdPath(alloc: std.mem.Allocator, git_dir: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ git_dir, tree_id_name });
}

/// The random id of the working tree whose git directory is `git_dir`,
/// made when it has none and `create` is set; null otherwise.
pub fn treeId(alloc: std.mem.Allocator, git_dir: []const u8, create: bool) !?[]const u8 {
    const p = try treeIdPath(alloc, git_dir);
    if (content.readSmall(alloc, p)) |bytes| {
        const id = std.mem.trim(u8, bytes, " \t\r\n");
        if (id.len > 0) return id;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    if (!create) return null;
    const suffix = content.randomSuffix();
    const second = content.randomSuffix();
    const id = try std.mem.concat(alloc, u8, &.{ &suffix, &second });
    try fsutil.writeFileAtomic(alloc, p, try std.mem.concat(alloc, u8, &.{ id, "\n" }));
    return id;
}

fn treeDir(alloc: std.mem.Allocator, common_dir: []const u8, tree: []const u8) ![]u8 {
    const tid = paths.id(tree);
    return std.Io.Dir.path.join(alloc, &.{ try clone.stateDir(alloc, common_dir), dir_name, &tid });
}

fn basePath(alloc: std.mem.Allocator, common_dir: []const u8, tree: []const u8, rel: []const u8) ![]u8 {
    const rid = paths.id(rel);
    return std.Io.Dir.path.join(alloc, &.{ try treeDir(alloc, common_dir, tree), try std.mem.concat(alloc, u8, &.{ &rid, ".json" }) });
}

fn statValue(alloc: std.mem.Allocator, s: ?Stat) !json.Value {
    const st = s orelse return .null;
    var o: json.ObjectMap = .empty;
    try o.put(alloc, "size", .{ .integer = st.size });
    try o.put(alloc, "mtime_ns", .{ .integer = st.mtime_ns });
    try o.put(alloc, "ctime_ns", .{ .integer = st.ctime_ns });
    try o.put(alloc, "ino", .{ .string = try alloc.print("{d}", .{st.ino}) });
    return .{ .object = o };
}

fn parseStat(v: ?json.Value) error{Malformed}!?Stat {
    const val = v orelse return error.Malformed;
    if (val == .null) return null;
    if (val != .object) return error.Malformed;
    const o = val.object;
    const size = try int(o.get("size"));
    const ino_v = o.get("ino") orelse return error.Malformed;
    if (ino_v != .string) return error.Malformed;
    return .{
        .size = std.math.cast(u64, size) orelse return error.Malformed,
        .mtime_ns = std.math.cast(i96, try int(o.get("mtime_ns"))) orelse return error.Malformed,
        .ctime_ns = std.math.cast(i96, try int(o.get("ctime_ns"))) orelse return error.Malformed,
        .ino = std.fmt.parseInt(u128, ino_v.string, 10) catch return error.Malformed,
    };
}

fn int(v: ?json.Value) error{Malformed}!i128 {
    const val = v orelse return error.Malformed;
    if (val != .integer) return error.Malformed;
    return val.integer;
}

fn str(v: ?json.Value) error{Malformed}![]const u8 {
    const val = v orelse return error.Malformed;
    if (val != .string) return error.Malformed;
    return val.string;
}

fn boolean(v: ?json.Value) error{Malformed}!bool {
    const val = v orelse return error.Malformed;
    if (val != .bool) return error.Malformed;
    return val.bool;
}

/// Writes `b` as the base of its working tree and path.
pub fn write(alloc: std.mem.Allocator, common_dir: []const u8, b: Base) !void {
    var files: std.ArrayList(json.Value) = .empty;
    for (b.files) |f| {
        var o: json.ObjectMap = .empty;
        try o.put(alloc, "path", .{ .string = f.path });
        try o.put(alloc, "sha256", .{ .string = try alloc.dupe(u8, &f.sha256) });
        try o.put(alloc, "exec", .{ .bool = f.exec });
        try o.put(alloc, "local", try statValue(alloc, f.local));
        try o.put(alloc, "kept", try statValue(alloc, f.kept));
        try o.put(alloc, "pushed", .{ .bool = f.pushed });
        try files.append(alloc, .{ .object = o });
    }
    var obj: json.ObjectMap = .empty;
    try obj.put(alloc, "version", .{ .integer = version });
    try obj.put(alloc, "rel", .{ .string = b.rel });
    try obj.put(alloc, "tree", .{ .string = b.tree });
    try obj.put(alloc, "nonce", .{ .string = b.nonce });
    try obj.put(alloc, "kept_dir_id", if (b.kept_dir_id) |k| .{ .string = k } else .null);
    try obj.put(alloc, "seen_dir_id", if (b.seen_dir_id) |k| .{ .string = k } else .null);
    try obj.put(alloc, "seen_dir_sha256", if (b.seen_dir_sha256) |h| .{ .string = try alloc.dupe(u8, &h) } else .null);
    try obj.put(alloc, "files", .{ .array = files.items });
    try obj.put(alloc, "recorded_ns", .{ .integer = b.recorded_ns });
    try obj.put(alloc, "exec_ignored", .{ .bool = b.exec_ignored });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    try json.encode(&aw.writer, .{ .object = obj }, .{ .indent = 2, .sort_keys = true });
    try aw.writer.writeByte('\n');
    const p = try basePath(alloc, common_dir, b.tree, b.rel);
    try fsutil.ensureDir(std.Io.Dir.path.dirname(p).?);
    try fsutil.writeFileAtomic(alloc, p, aw.written());
}

/// The base of `rel` in the working tree at `tree` whose id is `nonce`.
pub fn read(alloc: std.mem.Allocator, common_dir: []const u8, tree: []const u8, rel: []const u8, nonce: ?[]const u8) !Read {
    const bytes = content.readLarge(alloc, try basePath(alloc, common_dir, tree, rel)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.FileNotFound => return .absent,
        else => return .unreadable,
    };
    return parse(alloc, bytes, tree, rel, nonce) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => .absent,
    };
}

fn parse(alloc: std.mem.Allocator, bytes: []const u8, tree: []const u8, rel: []const u8, nonce: ?[]const u8) error{ OutOfMemory, Malformed }!Read {
    const v = json.parse(alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    if (v != .object) return error.Malformed;
    const o = v.object;
    const ver = try int(o.get("version"));
    if (ver > version) return .newer;
    if (ver != version) return error.Malformed;
    const want = nonce orelse return .absent;
    if (!std.mem.eql(u8, try str(o.get("rel")), rel) or !std.mem.eql(u8, try str(o.get("tree")), tree)) return .absent;
    if (!std.mem.eql(u8, try str(o.get("nonce")), want)) return .absent;
    const kd = o.get("kept_dir_id") orelse return error.Malformed;
    const sd = o.get("seen_dir_id") orelse return error.Malformed;
    const ss = o.get("seen_dir_sha256") orelse return error.Malformed;
    const seen_sha: ?[64]u8 = switch (ss) {
        .null => null,
        .string => |h| if (h.len == 64) h[0..64].* else return error.Malformed,
        else => return error.Malformed,
    };
    const files_v = o.get("files") orelse return error.Malformed;
    if (files_v != .array) return error.Malformed;
    var files: std.ArrayList(File) = .empty;
    for (files_v.array) |fv| {
        if (fv != .object) return error.Malformed;
        const fo = fv.object;
        const sha = try str(fo.get("sha256"));
        if (sha.len != 64) return error.Malformed;
        try files.append(alloc, .{
            .path = try str(fo.get("path")),
            .sha256 = sha[0..64].*,
            .exec = try boolean(fo.get("exec")),
            .local = try parseStat(fo.get("local")),
            .kept = try parseStat(fo.get("kept")),
            .pushed = try boolean(fo.get("pushed")),
        });
    }
    return .{ .base = .{
        .rel = rel,
        .tree = tree,
        .nonce = want,
        .kept_dir_id = if (kd == .null) null else if (kd == .string) kd.string else return error.Malformed,
        .seen_dir_id = if (sd == .null) null else if (sd == .string) sd.string else return error.Malformed,
        .seen_dir_sha256 = seen_sha,
        .files = files.items,
        .recorded_ns = std.math.cast(i96, try int(o.get("recorded_ns"))) orelse return error.Malformed,
        .exec_ignored = try boolean(o.get("exec_ignored")),
    } };
}

/// The git directory of the working tree at `tree`: `<tree>/.git` when it
/// is a directory, or where a `.git` file's `gitdir:` line points; null
/// when neither can be read.
pub fn gitDirOf(alloc: std.mem.Allocator, tree: []const u8) !?[]const u8 {
    const dot = try std.Io.Dir.path.join(alloc, &.{ tree, ".git" });
    switch (try content.entryAt(dot)) {
        .dir => return dot,
        .file => {},
        else => return null,
    }
    const bytes = content.readSmall(alloc, dot) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    const line = std.mem.trim(u8, bytes, " \t\r\n");
    if (!std.mem.startsWith(u8, line, "gitdir:")) return null;
    const raw = std.mem.trim(u8, line["gitdir:".len..], " \t");
    if (std.Io.Dir.path.isAbsolute(raw)) return raw;
    return try std.Io.Dir.path.join(alloc, &.{ tree, raw });
}

/// Whether the content at `path`, the kept path `rel` of the working tree
/// at `tree`, holds exactly what that working tree's base records: the
/// same regular files with the same bytes, beside any links, which a copy
/// leaves where they are. Such content is what the copy
/// last exchanged with the kept copy, and its next exchange settles it.
pub fn holds(alloc: std.mem.Allocator, common_dir: []const u8, tree: []const u8, rel: []const u8, path: []const u8) !bool {
    const git_dir = (try gitDirOf(alloc, tree)) orelse return false;
    const nonce = (try treeId(alloc, git_dir, false)) orelse return false;
    const b = switch (try read(alloc, common_dir, tree, rel, nonce)) {
        .base => |b| b,
        else => return false,
    };
    switch (try content.entryAt(path)) {
        .file => {
            const f = b.file("") orelse return false;
            if (b.files.len != 1) return false;
            const hex = content.hashFile(alloc, path) catch return false;
            return std.mem.eql(u8, &hex, &f.sha256);
        },
        .dir => {
            const part = content.treeFilesPartial(alloc, path, false, false) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return false,
            };
            for (part.skipped) |sk| if (sk.why != .symlink) return false;
            if (part.files.len != b.files.len) return false;
            var by_path: std.StringHashMapUnmanaged(File) = .empty;
            for (b.files) |f| try by_path.put(alloc, f.path, f);
            for (part.files) |f| {
                const want = by_path.get(f.path) orelse return false;
                if (!std.mem.eql(u8, &want.sha256, &f.hex)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// Removes the base of `rel` in the working tree at `tree`, if any.
pub fn remove(alloc: std.mem.Allocator, common_dir: []const u8, tree: []const u8, rel: []const u8) !void {
    try fsutil.removePath(try basePath(alloc, common_dir, tree, rel));
}

/// Drops what no working tree can use: the bases of every working tree
/// not in `live` (`tree` itself always counts as live), a directory whose
/// bases name no working tree, and the bases of `tree` for a path not in
/// `kept`.
pub fn prune(alloc: std.mem.Allocator, common_dir: []const u8, live: []const []const u8, tree: []const u8, kept: []const []const u8) !void {
    const root = try std.Io.Dir.path.join(alloc, &.{ try clone.stateDir(alloc, common_dir), dir_name });
    var d = std.Io.Dir.cwd().openDir(io(), root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer d.close(io());
    var dirs: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io())) |e| if (e.kind == .directory) try dirs.append(alloc, try alloc.dupe(u8, e.name));
    const own_id = paths.id(tree);
    for (dirs.items) |name| {
        const dir = try std.Io.Dir.path.join(alloc, &.{ root, name });
        if (std.mem.eql(u8, name, &own_id)) {
            try pruneRels(alloc, dir, kept);
            continue;
        }
        const named = try treeNamed(alloc, root, name);
        if (named) |t| {
            if (paths.contains(live, t)) continue;
            if (try ownedBy(alloc, dir, t)) continue;
        }
        try std.Io.Dir.cwd().deleteTree(io(), dir);
    }
}

/// Whether the bases in `dir` were written by the working tree at `tree`
/// as it is now: their nonce is that working tree's id, whatever path
/// form another working tree lists it under.
fn ownedBy(alloc: std.mem.Allocator, dir: []const u8, tree: []const u8) !bool {
    const git_dir = (try gitDirOf(alloc, tree)) orelse return false;
    const id = (try treeId(alloc, git_dir, false)) orelse return false;
    var d = std.Io.Dir.cwd().openDir(io(), dir, .{ .iterate = true }) catch return false;
    defer d.close(io());
    var it = d.iterate();
    while (try it.next(io())) |e| {
        if (e.kind != .file) continue;
        const bytes = content.readLarge(alloc, try std.Io.Dir.path.join(alloc, &.{ dir, e.name })) catch continue;
        const v = json.parse(alloc, bytes, .{}) catch continue;
        if (v != .object) continue;
        const n = v.object.get("nonce") orelse continue;
        if (n == .string and std.mem.eql(u8, n.string, id)) return true;
    }
    return false;
}

fn pruneRels(alloc: std.mem.Allocator, dir: []const u8, kept: []const []const u8) !void {
    var d = std.Io.Dir.cwd().openDir(io(), dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer d.close(io());
    var stale: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io())) |e| {
        if (e.kind != .file) continue;
        const p = try std.Io.Dir.path.join(alloc, &.{ dir, e.name });
        const bytes = content.readLarge(alloc, p) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        const v = json.parse(alloc, bytes, .{}) catch continue;
        if (v != .object) continue;
        const ver = v.object.get("version") orelse continue;
        if (ver != .integer or ver.integer != version) continue;
        const rel = v.object.get("rel") orelse continue;
        if (rel != .string or paths.contains(kept, rel.string)) continue;
        try stale.append(alloc, p);
    }
    for (stale.items) |p| try fsutil.removePath(p);
}

fn treeNamed(alloc: std.mem.Allocator, root: []const u8, id: []const u8) !?[]const u8 {
    const dir = try std.Io.Dir.path.join(alloc, &.{ root, id });
    var d = std.Io.Dir.cwd().openDir(io(), dir, .{ .iterate = true }) catch return null;
    defer d.close(io());
    var it = d.iterate();
    while (try it.next(io())) |e| {
        if (e.kind != .file) continue;
        const bytes = content.readLarge(alloc, try std.Io.Dir.path.join(alloc, &.{ dir, e.name })) catch continue;
        const v = json.parse(alloc, bytes, .{}) catch continue;
        if (v != .object) continue;
        const t = v.object.get("tree") orelse continue;
        if (t != .string) continue;
        const tid = paths.id(t.string);
        if (std.mem.eql(u8, &tid, id)) return t.string;
    }
    return null;
}

fn tmpPath(a: std.mem.Allocator, tmp: *testing.TmpDir) ![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return a.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
}

fn sample(nonce: []const u8) Base {
    return .{
        .rel = ".claude",
        .tree = "/w/tree",
        .nonce = nonce,
        .kept_dir_id = "unix:1:2",
        .files = &.{
            .{ .path = "settings.local.json", .sha256 = @splat('a'), .exec = false, .local = .{ .size = 3, .mtime_ns = 10, .ctime_ns = 11, .ino = 1 << 70 }, .kept = null },
            .{ .path = "run.sh", .sha256 = @splat('b'), .exec = true, .pushed = true },
        },
        .recorded_ns = 1234,
    };
}

test "base: round-trips, and reads as absent for another nonce, tree, or path, or when malformed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(a, &tmp);

    try testing.expect(try read(a, dir, "/w/tree", ".claude", "n1") == .absent);
    try write(a, dir, sample("n1"));
    const got = (try read(a, dir, "/w/tree", ".claude", "n1")).base;
    try testing.expectEqualStrings("unix:1:2", got.kept_dir_id.?);
    try testing.expect(!got.exec_ignored);
    try testing.expect(!got.file("settings.local.json").?.pushed);
    try testing.expectEqual(@as(i96, 1234), got.recorded_ns);
    const f = got.file("settings.local.json").?;
    try testing.expect(f.local.?.eql(.{ .size = 3, .mtime_ns = 10, .ctime_ns = 11, .ino = 1 << 70 }));
    try testing.expectEqual(@as(?Stat, null), f.kept);
    try testing.expect(got.file("run.sh").?.exec and got.file("run.sh").?.pushed);

    try testing.expect(try read(a, dir, "/w/tree", ".claude", "n2") == .absent);
    try testing.expect(try read(a, dir, "/w/tree", ".claude", null) == .absent);
    try testing.expect(try read(a, dir, "/w/other", ".claude", "n1") == .absent);
    try testing.expect(try read(a, dir, "/w/tree", ".envrc", "n1") == .absent);

    const p = try basePath(a, dir, "/w/tree", ".claude");
    try fsutil.writeFileAtomic(a, p, "{\"version\":1}");
    try testing.expect(try read(a, dir, "/w/tree", ".claude", "n1") == .absent);
    try fsutil.writeFileAtomic(a, p, "{\"version\":2}");
    try testing.expect(try read(a, dir, "/w/tree", ".claude", "n1") == .newer);
}

test "base: treeId is made once and then read back; without create, none is made" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(a, &tmp);

    try testing.expectEqual(@as(?[]const u8, null), try treeId(a, dir, false));
    const made = (try treeId(a, dir, true)).?;
    try testing.expectEqual(@as(usize, 32), made.len);
    try testing.expectEqualStrings(made, (try treeId(a, dir, false)).?);
    try testing.expectEqualStrings(made, (try treeId(a, dir, true)).?);
}

test "base: fresh needs an equal stat whose times are older than the record by the granularity, and a change time" {
    const s: Stat = .{ .size = 1, .mtime_ns = 100, .ctime_ns = 100, .ino = 7 };
    const after = 101 + granularity_ns;
    try testing.expect(fresh(s, s, after));
    try testing.expect(!fresh(s, null, after));
    try testing.expect(!fresh(s, s, after - 1));
    try testing.expect(!fresh(s, s, 101));
    var changed = s;
    changed.size = 2;
    try testing.expect(!fresh(changed, s, after));
    var moved = s;
    moved.ino = 8;
    try testing.expect(!fresh(moved, s, after));
    var no_ctime = s;
    no_ctime.ctime_ns = 0;
    try testing.expect(!fresh(no_ctime, no_ctime, after));
}

test "base: statOf reads a file's stat and null when absent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(a, &tmp);
    const p = try std.Io.Dir.path.join(a, &.{ dir, "f" });
    try testing.expectEqual(@as(?Stat, null), try statOf(p));
    try fsutil.writeFileAtomic(a, p, "abc");
    const st = (try statOf(p)).?;
    try testing.expectEqual(@as(u64, 3), st.size);
    if (builtin.os.tag != .windows) try testing.expect(st.ino != 0);
}

test "base: prune drops the bases of trees no longer live and of paths no longer kept, and leaves the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(a, &tmp);

    var here = sample("n1");
    try write(a, dir, here);
    here.rel = ".envrc";
    try write(a, dir, here);
    var gone = sample("n1");
    gone.tree = "/w/gone";
    try write(a, dir, gone);
    var other = sample("n1");
    other.tree = "/w/other";
    try write(a, dir, other);

    try prune(a, dir, &.{"/w/other"}, "/w/tree", &.{".claude"});
    try testing.expect(try read(a, dir, "/w/tree", ".claude", "n1") == .base);
    try testing.expect(try read(a, dir, "/w/tree", ".envrc", "n1") == .absent);
    try testing.expect(try read(a, dir, "/w/gone", ".claude", "n1") == .absent);
    try testing.expect(try read(a, dir, "/w/other", ".claude", "n1") == .base);
}
