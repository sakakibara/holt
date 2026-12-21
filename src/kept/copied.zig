//! Exchanges a kept path held as a copy with its kept copy: reads each file
//! of both sides against the path's base, decides with `copy.decide`, and
//! carries out the decision, setting aside whatever it replaces or removes
//! first. Local writes go through the path's temporary under a `release`
//! pending record, so an interrupted one is settled as a release's is; kept
//! writes stage in the key's staging area. The base is rewritten last.

const std = @import("std");
const builtin = @import("builtin");
const fsutil = @import("../fsutil.zig");
const paths = @import("paths.zig");
const content = @import("content.zig");
const store = @import("store.zig");
const aside = @import("aside.zig");
const clone = @import("clone.zig");
const link = @import("link.zig");
const place = @import("place.zig");
const copy = @import("copy.zig");
const base_mod = @import("base.zig");
const ctx_mod = @import("ctx.zig");
const interrupt = @import("interrupt.zig");
const harness = @import("harness.zig");
const testing = std.testing;

const io = fsutil.io;
const Ctx = ctx_mod.Ctx;

/// How far an exchange may go: `plan` writes nothing; `fix` makes and
/// restores copies and records bases, but moves no content between sides;
/// `apply` does everything.
pub const Level = enum { plan, fix, apply };

/// What the local side of the path is when the exchange starts.
pub const Local = union(enum) {
    absent,
    /// holt's link, by its raw target.
    link: []const u8,
    /// A regular file or directory.
    content: content.Kind,
};

pub const Job = struct {
    ctx: Ctx,
    tree: place.Tree,
    rel: []const u8,
    /// The kept copy's kind.
    kind: content.Kind,
    local: Local,
    level: Level,
    /// The working tree's id (`base.treeId`); null when it has none yet,
    /// which outside `plan` cannot happen.
    nonce: ?[]const u8,
    /// How the working tree's filesystem compares names.
    fold: paths.Folding,
    ignore_case: bool,
    /// The live facts of the path, whose content a kept directory that
    /// changed identity must equal before anything is deleted or pushed.
    facts: []const store.Fact = &.{},
    /// A member of a kept directory whose `side` wins, as a take names it;
    /// every other member is then only decided, as at `plan`, and a take
    /// that does not settle its member writes no base.
    take: ?Take = null,
};

pub const Take = struct { member: []const u8, side: copy.Side };

pub const Member = struct {
    /// `/`-joined under the kept path; "" for the kept file itself.
    path: []const u8,
    outcome: copy.Outcome,
    unsettled: bool,
    done: bool = false,
    entry: ?[]const u8 = null,
    detail: ?[]const u8 = null,
};

pub const Result = struct {
    outcome: copy.Outcome,
    unsettled: bool,
    done: bool,
    detail: ?[]const u8 = null,
    members: []const Member = &.{},
    /// The member `Job.take` named, as it was decided and done; null when
    /// the exchange decided no such member.
    taken: ?Member = null,
};

fn whole(outcome: copy.Outcome, unsettled: bool, done: bool, detail: ?[]const u8) Result {
    return .{ .outcome = outcome, .unsettled = unsettled, .done = done, .detail = detail };
}

const exec_bits = builtin.os.tag != .windows;

fn isExec(path: []const u8) bool {
    if (!exec_bits) return false;
    return (content.modeOf(path) catch return false) & 0o111 != 0;
}

/// One side of one file as found by the walk or a direct look.
const Found = enum { missing, file, dir, link, other, placeholder, unreadable };

fn foundAt(alloc: std.mem.Allocator, path: []const u8) !Found {
    return switch (content.entryAt(path) catch return .unreadable) {
        .absent => if (fsutil.hasIcloudPlaceholder(alloc, path)) .placeholder else .missing,
        .file => .file,
        .dir => .dir,
        .symlink => .link,
        .other => .other,
    };
}

/// Reads one side of a file. A file whose stat matches the base's record
/// for that side (`base.fresh`) is taken to hold the base's content
/// without reading it; one that changes while it is read is unreadable.
fn see(alloc: std.mem.Allocator, path: []const u8, found: Found, recorded: ?base_mod.Stat, b: ?base_mod.File, recorded_ns: i96, exec_fallback: bool) !copy.Seen {
    return switch (found) {
        .missing => .missing,
        .dir => .dir,
        .link, .other => .not_regular,
        .placeholder => .online_only,
        .unreadable => .unreadable,
        .file => {
            const before = (base_mod.statOf(path) catch return .unreadable) orelse return .missing;
            const exec = if (exec_bits) isExec(path) else exec_fallback;
            if (b) |bf| if (base_mod.fresh(before, recorded, recorded_ns)) return .{ .file = .{ .sha256 = bf.sha256, .exec = exec } };
            if (builtin.is_test) hashed_for_test += 1;
            const hex = content.hashFile(alloc, path) catch |err| switch (err) {
                error.OnlineOnly => return .online_only,
                else => return .unreadable,
            };
            const after = (base_mod.statOf(path) catch return .unreadable) orelse return .unreadable;
            if (!before.eql(after)) return .unreadable;
            return .{ .file = .{ .sha256 = hex, .exec = exec } };
        },
    };
}

/// An entry of a walked directory, `/`-joined under its root.
const Entry = struct { path: []const u8, found: Found };

/// The entries under `root` that can be members: every file, link, special
/// file, iCloud placeholder (by the name it stands for), and unreadable
/// directory, plus every directory (`dirs`), leaving out names holt
/// reserves (temporaries among them) and nested repositories whole.
/// `blocked` lists every path the walk could not see below: an unreadable
/// directory, a nested repository, a link, or a special file.
const Walk = struct { entries: []const Entry, dirs: []const []const u8, blocked: []const []const u8 };

fn walk(alloc: std.mem.Allocator, root: []const u8, ignore_case: bool) !Walk {
    var entries: std.ArrayList(Entry) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    var blocked: std.ArrayList([]const u8) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    try pending.append(alloc, "");
    outer: while (pending.pop()) |sub| {
        const here = if (sub.len == 0) root else try fsutil.joinSlashy(alloc, root, sub);
        var dir = std.Io.Dir.cwd().openDir(io(), here, .{ .iterate = true }) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (sub.len == 0) return err;
            try entries.append(alloc, .{ .path = sub, .found = .unreadable });
            try blocked.append(alloc, sub);
            continue;
        };
        defer dir.close(io());
        var names: std.ArrayList(struct { name: []const u8, kind: std.Io.File.Kind }) = .empty;
        var it = dir.iterate();
        while (it.next(io()) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (sub.len == 0) return err;
            try entries.append(alloc, .{ .path = sub, .found = .unreadable });
            try blocked.append(alloc, sub);
            continue :outer;
        }) |e| try names.append(alloc, .{ .name = try alloc.dupe(u8, e.name), .kind = e.kind });
        const nested = for (names.items) |n| {
            if (paths.isWalkDotGit(n.name, ignore_case)) break true;
        } else content.dotGitResolves(alloc, here) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => true,
        };
        if (nested) {
            if (sub.len == 0) return error.NestedRepository;
            try blocked.append(alloc, sub);
            continue;
        }
        if (sub.len != 0) try dirs.append(alloc, sub);
        for (names.items) |n| {
            if (paths.isReserved(n.name)) continue;
            const placeholder = n.kind == .file and n.name.len > ".icloud".len + 1 and n.name[0] == '.' and std.mem.endsWith(u8, n.name, ".icloud");
            const name = if (placeholder) n.name[1 .. n.name.len - ".icloud".len] else n.name;
            const rel = if (sub.len == 0) name else try alloc.print("{s}/{s}", .{ sub, name });
            const found: Found = switch (n.kind) {
                .directory => {
                    try pending.append(alloc, rel);
                    continue;
                },
                .file => if (placeholder) .placeholder else .file,
                .sym_link => .link,
                else => .other,
            };
            if (found == .link or found == .other) try blocked.append(alloc, rel);
            try entries.append(alloc, .{ .path = rel, .found = found });
        }
    }
    return .{ .entries = entries.items, .dirs = dirs.items, .blocked = blocked.items };
}

/// One member as both sides hold it, matched by the folded name.
const Pair = struct {
    key: []const u8,
    local: ?[]const u8 = null,
    kept: ?[]const u8 = null,
    local_found: Found = .missing,
    kept_found: Found = .missing,
    /// Two names on one side fold to this one.
    ambiguous: bool = false,
};

const PairIndex = std.StringHashMapUnmanaged(usize);

fn pairOf(alloc: std.mem.Allocator, list: *std.ArrayList(Pair), at: *PairIndex, fold: paths.Folding, path: []const u8) !*Pair {
    const k = try fold.key(alloc, path);
    const got = try at.getOrPut(alloc, k);
    if (!got.found_existing) {
        got.value_ptr.* = list.items.len;
        try list.append(alloc, .{ .key = k });
    }
    return &list.items[got.value_ptr.*];
}

fn foldedSet(alloc: std.mem.Allocator, fold: paths.Folding, names: []const []const u8) !std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    for (names) |n| try set.put(alloc, try fold.key(alloc, n), {});
    return set;
}

/// Whether the folded path `key` is one of `blocked`, or lies below one.
fn under(alloc: std.mem.Allocator, fold: paths.Folding, blocked: []const []const u8, key: []const u8) !bool {
    for (blocked) |b| {
        const bk = try fold.key(alloc, b);
        if (std.mem.eql(u8, bk, key)) return true;
        if (key.len > bk.len and std.mem.startsWith(u8, key, bk) and key[bk.len] == '/') return true;
    }
    return false;
}

fn pairs(alloc: std.mem.Allocator, fold: paths.Folding, local: Walk, kept: Walk) ![]Pair {
    var list: std.ArrayList(Pair) = .empty;
    var at: PairIndex = .empty;
    for (local.entries) |e| {
        const p = try pairOf(alloc, &list, &at, fold, e.path);
        if (p.local != null) p.ambiguous = true;
        p.local = e.path;
        p.local_found = e.found;
    }
    for (kept.entries) |e| {
        const p = try pairOf(alloc, &list, &at, fold, e.path);
        if (p.kept != null) p.ambiguous = true;
        p.kept = e.path;
        p.kept_found = e.found;
    }
    const local_dirs = try foldedSet(alloc, fold, local.dirs);
    const kept_dirs = try foldedSet(alloc, fold, kept.dirs);
    for (list.items) |*p| {
        if (p.local == null) {
            if (local_dirs.contains(p.key)) p.local_found = .dir;
            if (try under(alloc, fold, local.blocked, p.key)) p.local_found = .unreadable;
        }
        if (p.kept == null) {
            if (kept_dirs.contains(p.key)) p.kept_found = .dir;
            if (try under(alloc, fold, kept.blocked, p.key)) p.kept_found = .unreadable;
        }
    }
    std.mem.sort(Pair, list.items, {}, struct {
        fn less(_: void, x: Pair, y: Pair) bool {
            return std.mem.order(u8, x.key, y.key) == .lt;
        }
    }.less);
    return list.items;
}

fn identityOrNull(a: std.mem.Allocator, path: []const u8) !?[]const u8 {
    return content.identity(a, path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
}

/// Whether the recorded stat `s` is old enough at `recorded_ns` that a file
/// still showing it holds what was read then.
fn settledBy(s: ?base_mod.Stat, recorded_ns: i96) bool {
    const st = s orelse return false;
    return st.ctime_ns != 0 and st.mtime_ns + base_mod.granularity_ns < recorded_ns and st.ctime_ns + base_mod.granularity_ns < recorded_ns;
}

/// Under test: how far ahead of the real clock an exchange records its
/// time, so files written just before read as settled, and how many files
/// exchanges have hashed.
pub var clock_ahead_for_test: i96 = 0;
pub var hashed_for_test: usize = 0;

fn now() i96 {
    const real = std.Io.Clock.real.now(io()).nanoseconds;
    return if (builtin.is_test) real + clock_ahead_for_test else real;
}

/// Whether another machine's staging area holds a write to the key: that
/// machine may be swapping the kept directory.
fn stagingVisible(alloc: std.mem.Allocator, layout: store.Layout, machine_id: []const u8, key: []const u8) !bool {
    const tmp_root = try std.Io.Dir.path.join(alloc, &.{ try layout.keptDir(alloc), ".holt-tmp" });
    var d = std.Io.Dir.cwd().openDir(io(), tmp_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    defer d.close(io());
    const kid = paths.id(key);
    var it = d.iterate();
    while (it.next(io()) catch return true) |e| {
        if (e.kind != .directory or std.mem.eql(u8, e.name, machine_id)) continue;
        const slot = try std.Io.Dir.path.join(alloc, &.{ tmp_root, e.name, &kid });
        if (try content.entryAt(slot) == .absent) continue;
        if (content.holdsAnything(alloc, slot) catch true) return true;
    }
    return false;
}

const Ex = struct {
    job: Job,
    a: std.mem.Allocator,
    lp: []const u8,
    kp: []const u8,
    old: ?base_mod.Base,
    files: std.ArrayList(base_mod.File) = .empty,
    members: std.ArrayList(Member) = .empty,
    exec_ignored: bool,
    /// The clock before any stat this exchange records was taken.
    recorded_ns: i96,
    /// What `keptChanging` found of the kept directory at the start.
    dir: DirState = .{},
    taken: ?Member = null,
    /// The kept directory's identity read before a conversion or restore
    /// copied it.
    copied_id: ?[]const u8 = null,
    /// The base's entries by path.
    old_files: std.StringHashMapUnmanaged(base_mod.File) = .empty,

    fn oldFile(x: *const Ex, member: []const u8) ?base_mod.File {
        return x.old_files.get(member);
    }

    fn full(x: *const Ex, member: []const u8) ![]const u8 {
        return if (member.len == 0) x.job.rel else x.a.print("{s}/{s}", .{ x.job.rel, member });
    }

    fn localPath(x: *const Ex, member: []const u8) ![]const u8 {
        return if (member.len == 0) x.lp else fsutil.joinSlashy(x.a, x.lp, member);
    }

    fn keptPath(x: *const Ex, member: []const u8) ![]const u8 {
        return if (member.len == 0) x.kp else fsutil.joinSlashy(x.a, x.kp, member);
    }

    fn setAside(x: *Ex, member: []const u8, path: []const u8) ![]const u8 {
        const e = try aside.setAside(x.a, x.job.ctx.layout, x.job.ctx.machine_id, x.job.tree.key, try x.full(member), path, .replaced);
        return e.stamp;
    }

    /// Records `member` in the new base as both sides now hold it, by this
    /// working tree's push when `pushed`, with the stat each side had when
    /// it was read or written; a null stat makes the next exchange read
    /// that side.
    fn record(x: *Ex, member: []const u8, c: copy.Content, pushed: bool, local: ?base_mod.Stat, kept: ?base_mod.Stat) !void {
        try x.files.append(x.a, .{ .path = member, .sha256 = c.sha256, .exec = c.exec, .local = local, .kept = kept, .pushed = pushed });
    }

    /// Carries the base's entry for `member` over unchanged, but for a
    /// stat too recent for the base's record time to vouch for (git's racy
    /// rule): it is dropped, so the next exchange reads that side.
    fn keepOld(x: *Ex, member: []const u8) !void {
        const o = x.old orelse return;
        if (x.oldFile(member)) |f| {
            var kept_entry = f;
            if (!settledBy(f.local, o.recorded_ns)) kept_entry.local = null;
            if (!settledBy(f.kept, o.recorded_ns)) kept_entry.kept = null;
            try x.files.append(x.a, kept_entry);
        }
    }

    /// Writes the kept file `member` over the local one through the path's
    /// temporary, which a `release` pending record covers. The local file,
    /// when there is one, was set aside by the caller; it must still have
    /// the stat it was read with.
    fn pull(x: *Ex, member: []const u8, want: copy.Content, local_stat: ?base_mod.Stat) !void {
        const a = x.a;
        const t = x.job.tree;
        const full_rel = try x.full(member);
        const dst = try x.localPath(member);
        const src = try x.keptPath(member);
        if (!try link.parentsReal(a, x.lp, member)) return error.ParentNotDir;
        try fsutil.ensureDir(std.Io.Dir.path.dirname(dst).?);
        const tmp = try t.tempPath(full_rel);
        try clone.addPending(a, t.c.common_dir, .{ .tree = t.c.tree, .rel = full_rel, .op = .release, .worktree = t.c.worktree });
        try content.copyRegular(a, src, tmp);
        const got = try content.hashFile(a, tmp);
        if (!std.mem.eql(u8, &got, &want.sha256)) return error.CopyVerifyFailed;
        try interrupt.check(.copy_pull_temp);
        const st = try base_mod.statOf(dst);
        if (st == null and local_stat != null) return error.LocalChanged;
        if (st) |s| if (local_stat == null or !s.eql(local_stat.?)) return error.LocalChanged;
        try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), dst, io());
        try clone.clearPending(a, t.c.common_dir, t.c.tree, full_rel);
    }

    /// Writes the local file `member` over the kept one through the key's
    /// staging area. The kept file, when there is one, was set aside by the
    /// caller; it must still have the stat it was read with.
    fn push(x: *Ex, member: []const u8, want: copy.Content, kept_stat: ?base_mod.Stat) !void {
        const a = x.a;
        const ctx = x.job.ctx;
        const dst = try x.keptPath(member);
        const src = try x.localPath(member);
        if (!try link.parentsReal(a, x.kp, member)) return error.ParentNotDir;
        const staged = try place.stage(a, ctx.layout, ctx.machine_id, x.job.tree.key, src);
        if (!std.mem.eql(u8, &staged.hash.hex, &want.sha256)) return error.LocalChanged;
        try interrupt.check(.copy_push_staged);
        try fsutil.ensureDir(std.Io.Dir.path.dirname(dst).?);
        const st = try base_mod.statOf(dst);
        if (st == null and kept_stat != null) return error.KeptChanged;
        if (st) |s| if (kept_stat == null or !s.eql(kept_stat.?)) return error.KeptChanged;
        try std.Io.Dir.cwd().rename(staged.path, std.Io.Dir.cwd(), dst, io());
        std.Io.Dir.cwd().deleteDir(io(), std.Io.Dir.path.dirname(staged.path).?) catch {};
        if (exec_bits and want.exec and !isExec(dst)) x.exec_ignored = true;
    }

    fn add(x: *Ex, m: Member) !void {
        if (x.job.take) |tk| if (std.mem.eql(u8, try x.job.fold.key(x.a, m.path), try x.job.fold.key(x.a, tk.member))) {
            x.taken = m;
        };
        try x.members.append(x.a, m);
    }

    /// Decides and carries out one file.
    fn one(x: *Ex, member: []const u8, lf: Found, kf: Found, facts: copy.Facts, ambiguous: bool) !void {
        const a = x.a;
        const bf: ?base_mod.File = x.oldFile(member);
        const ns: i96 = if (x.old) |o| o.recorded_ns else 0;
        const lpath = try x.localPath(member);
        const kpath = try x.keptPath(member);
        const lst = if (lf == .file) base_mod.statOf(lpath) catch null else null;
        const kst = if (kf == .file) base_mod.statOf(kpath) catch null else null;
        const exec_fallback = if (bf) |f| f.exec else false;
        const l = try see(a, lpath, lf, if (bf) |f| f.local else null, bf, ns, exec_fallback);
        const k = try see(a, kpath, kf, if (bf) |f| f.kept else null, bf, ns, exec_fallback);
        const b: ?copy.Content = if (bf) |f| .{ .sha256 = f.sha256, .exec = f.exec } else null;
        var per = facts;
        per.pushed = if (bf) |f| f.pushed else false;
        var dec = copy.decide(b, l, k, per);
        if (ambiguous) dec = .{ .action = .none, .outcome = .copy_conflict, .unsettled = true };
        var m: Member = .{ .path = member, .outcome = dec.outcome, .unsettled = dec.unsettled };
        if (ambiguous) {
            m.detail = fold_detail;
        } else if (dec.outcome == .copy_conflict and (unlike(l) or unlike(k))) m.detail = unlike_detail;

        const others_plan = x.job.take != null and facts.take == null;
        const allowed = if (others_plan) false else switch (x.job.level) {
            .plan => false,
            .fix => switch (dec.action) {
                .none, .record, .drop => true,
                .pull => dec.outcome == .copy_restored,
                .push, .delete_kept, .delete_local => false,
            },
            .apply => true,
        };
        if (!allowed) {
            if (dec.action != .drop) try x.keepOld(member);
            return x.add(m);
        }
        switch (dec.action) {
            .none => try x.keepOld(member),
            .drop => {},
            .record => try x.record(member, l.file, false, lst, kst),
            .pull => {
                if (l == .file) m.entry = try x.setAside(member, lpath);
                x.pull(member, k.file, if (l == .file) lst else null) catch |err| return x.failed(member, m, err);
                try x.record(member, k.file, false, try base_mod.statOf(lpath), kst);
                m.done = true;
            },
            .push => {
                if (k == .file) m.entry = try x.setAside(member, kpath);
                x.push(member, l.file, if (k == .file) kst else null) catch |err| return x.failed(member, m, err);
                try x.record(member, l.file, true, lst, try base_mod.statOf(kpath));
                m.done = true;
            },
            .delete_kept => {
                m.entry = try x.setAside(member, kpath);
                if (!try place.deleteIfHash(a, kpath, .{ .kind = .file, .hex = k.file.sha256 })) return x.failed(member, m, error.KeptChanged);
                m.done = true;
            },
            .delete_local => {
                m.entry = try x.setAside(member, lpath);
                if (!try place.deleteIfHash(a, lpath, .{ .kind = .file, .hex = l.file.sha256 })) return x.failed(member, m, error.LocalChanged);
                m.done = true;
            },
        }
        try x.add(m);
    }

    fn failed(x: *Ex, member: []const u8, m: Member, err: anyerror) !void {
        if (err == error.OutOfMemory or err == error.Interrupted) return err;
        try x.keepOld(member);
        var f = m;
        f.outcome = .copy_conflict;
        f.unsettled = true;
        f.done = false;
        f.detail = @errorName(err);
        try x.add(f);
    }
};

pub const fold_detail = "two names on one side fold to one";
pub const unlike_detail = "a directory, link or unreadable entry on one side";

fn unlike(s: copy.Seen) bool {
    return switch (s) {
        .dir, .not_regular, .unreadable, .online_only => true,
        .missing, .file => false,
    };
}

/// The most telling outcome of `members` for the path as a whole: the
/// first unsettled one by severity, else the first action by weight, else
/// `ok`.
fn summary(members: []const Member) struct { outcome: copy.Outcome, unsettled: bool, done: bool } {
    const order = [_]copy.Outcome{
        .copy_conflict, .copy_kept_changing, .copy_member_refused, .online_only,
        .copy_made,     .copy_restored,      .copy_push_replaced,  .copy_pulled,
        .copy_pushed,   .copy_deleted_kept,  .copy_deleted_local,  .copy_member_skipped,
    };
    var unsettled = false;
    var done = false;
    for (members) |m| {
        unsettled = unsettled or m.unsettled;
        done = done or m.done;
    }
    for (order) |o| for (members) |m| if (m.outcome == o and m.unsettled == unsettled) return .{ .outcome = o, .unsettled = unsettled, .done = done };
    return .{ .outcome = .ok, .unsettled = unsettled, .done = done };
}

/// Settles the temporaries interrupted pulls into the path's members left:
/// each, which may be cut short, is set aside and removed, never put in
/// place, and the exchange decides the member afresh. The file it was to
/// replace was set aside before the pull began. Returns false when one
/// cannot be removed.
fn settleMembers(job: Job) !bool {
    const a = job.ctx.alloc;
    const t = job.tree;
    const prefix = try std.mem.concat(a, u8, &.{ job.rel, "/" });
    for (try clone.readPending(a, t.c.common_dir)) |p| {
        if (!std.mem.eql(u8, p.tree, t.c.tree) or p.op != .release or !std.mem.startsWith(u8, p.rel, prefix)) continue;
        const tmp = try t.tempPath(p.rel);
        switch (try content.entryAt(tmp)) {
            .absent => {},
            .file => {
                const e = try aside.ensureAside(a, job.ctx.layout, t.c.common_dir, job.ctx.machine_id, t.key, p.rel, tmp, .interrupted, .whole);
                if (!try place.deleteIfHash(a, tmp, e.hash)) return false;
            },
            else => return false,
        }
        try clone.clearPending(a, t.c.common_dir, t.c.tree, p.rel);
    }
    return true;
}

/// Brings the local copy and the kept copy of `job.rel` in line, as far as
/// `job.level` allows, and returns what was found and done.
pub fn exchange(job: Job) !Result {
    const a = job.ctx.alloc;
    const t = job.tree;
    const lp = try fsutil.joinSlashy(a, t.c.worktree, job.rel);
    const kp = try job.ctx.layout.copyPath(a, t.key, job.rel);
    const old: ?base_mod.Base = switch (try base_mod.read(a, t.c.common_dir, t.c.worktree, job.rel, job.nonce)) {
        .absent => null,
        .base => |b| b,
        .newer => return whole(.copy_conflict, true, false, "base written by a newer holt"),
        .unreadable => return whole(.copy_conflict, true, false, "base cannot be read"),
    };
    var x: Ex = .{ .job = job, .a = a, .lp = lp, .kp = kp, .old = old, .exec_ignored = if (old) |o| o.exec_ignored else false, .recorded_ns = now() };
    if (old) |o| for (o.files) |f| try x.old_files.put(a, f.path, f);

    if (job.level != .plan and job.kind == .dir and !try settleMembers(job)) {
        return whole(.copy_conflict, true, false, "an interrupted write into the copy cannot be settled");
    }

    switch (job.local) {
        .link => |raw| {
            if (job.level == .plan) return whole(.copy_made, false, false, null);
            if (job.kind == .dir) x.copied_id = try identityOrNull(a, kp);
            const h = content.hashPath(a, kp) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.OnlineOnly => return whole(.online_only, true, false, null),
                else => return whole(.copy_conflict, true, false, @errorName(err)),
            };
            place.convertLink(t, job.rel, raw, kp, h) catch |err| switch (err) {
                error.OutOfMemory, error.Interrupted => return err,
                else => return whole(.copy_conflict, true, false, @errorName(err)),
            };
            try recordAll(&x);
            return whole(.copy_made, false, true, null);
        },
        .absent => {
            if (job.level == .plan) return whole(.copy_restored, false, false, null);
            if (job.kind == .dir) x.copied_id = try identityOrNull(a, kp);
            const h = content.hashPath(a, kp) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.OnlineOnly => return whole(.online_only, true, false, null),
                else => return whole(.copy_conflict, true, false, @errorName(err)),
            };
            restore(t, job.rel, kp, h) catch |err| switch (err) {
                error.OutOfMemory, error.Interrupted => return err,
                else => return whole(.copy_conflict, true, false, @errorName(err)),
            };
            try recordAll(&x);
            return whole(.copy_restored, false, true, null);
        },
        .content => |lk| if (lk != job.kind) return whole(.copy_conflict, true, false, "a file on one side and a directory on the other"),
    }

    if (job.kind == .file) {
        try x.one("", .file, try foundAt(a, kp), .{ .member = false, .exec_compared = !x.exec_ignored }, false);
    } else {
        const lw = walk(a, lp, job.ignore_case) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return whole(.copy_conflict, true, false, @errorName(err)),
        };
        const kw = walk(a, kp, job.ignore_case) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return whole(.copy_conflict, true, false, @errorName(err)),
        };
        x.dir = try keptChanging(job, kp, old);
        const changing = x.dir.changing;
        const take_key: ?[]const u8 = if (job.take) |tk| try job.fold.key(a, tk.member) else null;
        for (try pairs(a, job.fold, lw, kw)) |p| {
            const member = p.local orelse p.kept.?;
            const keepable = paths.check(try x.full(member)) == null;
            try x.one(member, p.local_found, p.kept_found, .{
                .member = true,
                .kept_changing = changing,
                .exec_compared = !x.exec_ignored,
                .keepable = keepable,
                .take = if (take_key != null and std.mem.eql(u8, p.key, take_key.?)) job.take.?.side else null,
            }, p.ambiguous);
        }
    }

    const refused_take = job.take != null and (x.taken == null or x.taken.?.unsettled);
    if (job.level != .plan and !refused_take) try writeBase(&x);
    const s = summary(x.members.items);
    return .{ .outcome = s.outcome, .unsettled = s.unsettled, .done = s.done, .members = x.members.items, .taken = x.taken };
}

/// What an exchange found of the kept directory at its start.
const DirState = struct {
    /// Nothing may be deleted or pushed (`keptChanging`).
    changing: bool = false,
    /// Its identity then, recorded as the base's once it is settled.
    id: ?[]const u8 = null,
    /// While changing: its identity and content then, recorded so the next
    /// exchange can tell whether it has stopped changing.
    seen_id: ?[]const u8 = null,
    seen_sha256: ?[64]u8 = null,
};

/// Whether the kept directory may be in the middle of being replaced:
/// another machine's staging area holds a write to the key, or its identity
/// cannot be read, or differs from the base's (or the base has none) and it
/// has not settled. It has settled once it holds what a live fact names,
/// or once two exchanges in a row found the same identity and content.
fn keptChanging(job: Job, kp: []const u8, old: ?base_mod.Base) !DirState {
    const a = job.ctx.alloc;
    const id = content.identity(a, kp) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    if (id == null) return .{ .changing = true };
    if (try stagingVisible(a, job.ctx.layout, job.ctx.machine_id, job.tree.key)) return .{ .changing = true, .id = id };
    const o = old orelse return .{ .id = id };
    if (o.kept_dir_id) |was| if (std.mem.eql(u8, was, id.?)) return .{ .id = id };
    const h = content.hashPath(a, kp) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .changing = true, .id = id },
    };
    for (job.facts) |f| if (f.kind == .dir and std.mem.eql(u8, f.sha256, &h.hex)) return .{ .id = id };
    if (o.seen_dir_id) |sid| if (o.seen_dir_sha256) |ssha| {
        if (std.mem.eql(u8, sid, id.?) and std.mem.eql(u8, &ssha, &h.hex)) return .{ .id = id };
    };
    return .{ .changing = true, .id = id, .seen_id = id, .seen_sha256 = h.hex };
}

/// Starts the base of `rel` afresh once a keep or take left its local copy
/// and its kept copy equal: the two are compared file by file as an
/// exchange compares them, so a difference is reported, never recorded,
/// and a file only the kept copy holds is brought in.
pub fn settle(t: place.Tree, rel: []const u8, kind: content.Kind) !Result {
    const a = t.ctx.alloc;
    try base_mod.remove(a, t.c.common_dir, t.c.worktree, rel);
    return exchange(.{
        .ctx = t.ctx,
        .tree = t,
        .rel = rel,
        .kind = kind,
        .local = .{ .content = kind },
        .level = .apply,
        .nonce = try base_mod.treeId(a, t.c.git_dir, true),
        .fold = (try clone.folding(a, t.c, true)).fold,
        .ignore_case = try clone.ignoresCase(a, t.c.worktree),
    });
}

/// Writes the kept copy at `kp`, hashing to `want`, to the absent local
/// path through its temporary, under a `release` pending record.
pub fn restore(t: place.Tree, rel: []const u8, kp: []const u8, want: content.Hash) !void {
    const a = t.ctx.alloc;
    const tmp = try t.tempPath(rel);
    try clone.addPending(a, t.c.common_dir, .{ .tree = t.c.tree, .rel = rel, .op = .release, .worktree = t.c.worktree });
    try content.copyRegular(a, kp, tmp);
    const got = try content.hashPath(a, tmp);
    if (!place.equalHash(got, want)) return error.CopyVerifyFailed;
    try interrupt.check(.copy_pull_temp);
    try content.renameNoReplace(a, tmp, try fsutil.joinSlashy(a, t.c.worktree, rel));
    try clone.clearPending(a, t.c.common_dir, t.c.tree, rel);
}

/// Records every file of the path as the copy just made or restored holds
/// it, which is what the kept copy held when it was copied. No kept stat
/// is recorded, so the next exchange reads the kept side, and a change
/// that reached it meanwhile is pulled, never pushed over. A kept
/// directory's identity is recorded only when it was the same before and
/// after the copy and no other machine's write to it is visible.
fn recordAll(x: *Ex) !void {
    const a = x.a;
    if (x.job.kind == .dir) if (x.copied_id) |before| {
        const after = try identityOrNull(a, x.kp);
        const still = after != null and std.mem.eql(u8, before, after.?);
        if (still and !try stagingVisible(a, x.job.ctx.layout, x.job.ctx.machine_id, x.job.tree.key)) x.dir.id = after;
    };
    if (x.job.kind == .file) {
        try recordLocal(x, "");
    } else {
        const lw = try walk(a, x.lp, x.job.ignore_case);
        for (lw.entries) |e| if (e.found == .file) try recordLocal(x, e.path);
    }
    try writeBase(x);
}

fn recordLocal(x: *Ex, member: []const u8) !void {
    const p = try x.localPath(member);
    switch (try see(x.a, p, .file, null, null, 0, false)) {
        .file => |c| try x.record(member, c, false, try base_mod.statOf(p), null),
        else => {},
    }
}

fn writeBase(x: *Ex) !void {
    const a = x.a;
    const nonce = x.job.nonce orelse return error.NoTreeId;
    const kept_dir_id: ?[]const u8 = if (x.job.kind != .dir)
        null
    else if (x.dir.changing)
        if (x.old) |o| o.kept_dir_id else null
    else
        x.dir.id;
    try base_mod.write(a, x.job.tree.c.common_dir, .{
        .rel = x.job.rel,
        .tree = x.job.tree.c.worktree,
        .nonce = nonce,
        .kept_dir_id = kept_dir_id,
        .seen_dir_id = x.dir.seen_id,
        .seen_dir_sha256 = x.dir.seen_sha256,
        .files = x.files.items,
        .recorded_ns = x.recorded_ns,
        .exec_ignored = x.exec_ignored,
    });
}

const test_mid = "0123456789abcdef";
const test_key = "github.com/acme/widget";
const Fixture = harness.Fixture;

fn testTree(f: *Fixture) !place.Tree {
    const a = f.alloc();
    const worktree = try f.path("clone");
    const common = try f.path("clone/.git");
    try fsutil.ensureDir(common);
    const map = try a.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(a);
    try map.put("HOME", f.root);
    try map.put("XDG_STATE_HOME", try f.path("state"));
    return .{
        .ctx = .{ .alloc = a, .env = .{ .map = map }, .layout = .{ .synced_root = try f.path("synced") }, .code_root = f.root, .machine_id = test_mid, .kept_form = .link },
        .c = .{ .worktree = worktree, .git_dir = common, .common_dir = common, .tree = ".", .main = worktree, .main_toplevel = worktree, .key = test_key },
        .key = test_key,
        .chain = &.{test_key},
        .roots = &.{try f.path("synced")},
    };
}

const Bed = struct {
    f: *Fixture,
    t: place.Tree,
    rel: []const u8,
    kind: content.Kind,

    fn init(f: *Fixture, rel: []const u8, kind: content.Kind) !Bed {
        return .{ .f = f, .t = try testTree(f), .rel = rel, .kind = kind };
    }

    fn local(b: Bed, sub: []const u8) ![]u8 {
        return b.f.path(try std.mem.concat(b.f.alloc(), u8, &.{ "clone/", b.rel, if (sub.len > 0) "/" else "", sub }));
    }

    fn kept(b: Bed, sub: []const u8) ![]u8 {
        return b.f.path(try std.mem.concat(b.f.alloc(), u8, &.{ "synced/kept/", test_key, "/", b.rel, if (sub.len > 0) "/" else "", sub }));
    }

    fn writeLocal(b: Bed, sub: []const u8, data: []const u8) !void {
        const p = try b.local(sub);
        try fsutil.ensureDir(std.Io.Dir.path.dirname(p).?);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = p, .data = data });
    }

    fn writeKept(b: Bed, sub: []const u8, data: []const u8) !void {
        const p = try b.kept(sub);
        try fsutil.ensureDir(std.Io.Dir.path.dirname(p).?);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = p, .data = data });
    }

    fn readLocal(b: Bed, sub: []const u8) ![]u8 {
        return content.readSmall(b.f.alloc(), try b.local(sub));
    }

    fn readKept(b: Bed, sub: []const u8) ![]u8 {
        return content.readSmall(b.f.alloc(), try b.kept(sub));
    }

    fn run(b: Bed, level: Level) !Result {
        const a = b.f.alloc();
        const lp = try b.local("");
        const local_side: Local = switch (try content.entryAt(lp)) {
            .absent => .absent,
            .symlink => .{ .link = (try content.readLink(a, lp)).? },
            .file => .{ .content = .file },
            .dir => .{ .content = .dir },
            .other => unreachable,
        };
        if (level != .plan and b.kind == .file) try @import("block.zig").add(a, b.t.c.common_dir, &.{try paths.tempRel(a, b.rel)});
        return exchange(.{
            .ctx = b.t.ctx,
            .tree = b.t,
            .rel = b.rel,
            .kind = b.kind,
            .local = local_side,
            .level = level,
            .nonce = try base_mod.treeId(a, b.t.c.git_dir, level != .plan),
            .fold = .{ .case = false, .norm = false },
            .ignore_case = false,
        });
    }

    fn member(r: Result, path: []const u8) ?Member {
        for (r.members) |m| if (std.mem.eql(u8, m.path, path)) return m;
        return null;
    }
};

fn expectOutcome(r: Result, want: copy.Outcome, unsettled: bool) !void {
    if (r.outcome != want or r.unsettled != unsettled) {
        std.debug.print("want {s} unsettled={}, got {s} unsettled={} ({?s})\n", .{ @tagName(want), unsettled, @tagName(r.outcome), r.unsettled, r.detail });
        for (r.members) |m| std.debug.print("  {s}: {s} unsettled={} {?s}\n", .{ m.path, @tagName(m.outcome), m.unsettled, m.detail });
        return error.TestUnexpectedResult;
    }
}

test "copied: a kept file - equal sides record a base, then a local edit is pushed and a kept edit pulled, each replaced side set aside" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude/settings.local.json", .file);
    try b.writeLocal("", "v1");
    try b.writeKept("", "v1");
    try expectOutcome(try b.run(.apply), .ok, false);

    try b.writeLocal("", "v2-local");
    const pushed = try b.run(.apply);
    try expectOutcome(pushed, .copy_pushed, false);
    try testing.expectEqualStrings("v2-local", try b.readKept(""));
    try testing.expect(Bed.member(pushed, "").?.entry != null);

    try b.writeKept("", "v3-kept");
    try expectOutcome(try b.run(.apply), .copy_push_replaced, false);
    try testing.expectEqualStrings("v3-kept", try b.readLocal(""));

    try b.writeKept("", "v4-kept");
    try expectOutcome(try b.run(.apply), .copy_pulled, false);
    try testing.expectEqualStrings("v4-kept", try b.readLocal(""));
    try expectOutcome(try b.run(.apply), .ok, false);
}

test "copied: both sides changed, or no base and different, moves nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".envrc", .file);
    try b.writeLocal("", "local");
    try b.writeKept("", "kept");
    try expectOutcome(try b.run(.apply), .copy_conflict, true);
    try testing.expectEqualStrings("local", try b.readLocal(""));
    try testing.expectEqualStrings("kept", try b.readKept(""));

    try b.writeLocal("", "same");
    try b.writeKept("", "same");
    try expectOutcome(try b.run(.apply), .ok, false);
    try b.writeLocal("", "l2");
    try b.writeKept("", "k2");
    try expectOutcome(try b.run(.apply), .copy_conflict, true);
    try testing.expectEqualStrings("l2", try b.readLocal(""));
    try testing.expectEqualStrings("k2", try b.readKept(""));
}

test "copied: a link is replaced by a copy, and a missing local copy is restored; plan writes nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeKept("settings.local.json", "{}");
    try b.writeKept("hooks/run.sh", "echo");
    try fsutil.ensureDir(std.Io.Dir.path.dirname(try b.local("")).?);
    try content.createLink(try b.kept(""), try b.local(""), .dir);

    try expectOutcome(try b.run(.plan), .copy_made, false);
    try testing.expectEqual(content.Entry.symlink, try content.entryAt(try b.local("")));
    try testing.expectEqual(@as(?[]const u8, null), try base_mod.treeId(f.alloc(), b.t.c.git_dir, false));

    try expectOutcome(try b.run(.apply), .copy_made, false);
    try testing.expectEqual(content.Entry.dir, try content.entryAt(try b.local("")));
    try testing.expectEqualStrings("echo", try b.readLocal("hooks/run.sh"));
    try expectOutcome(try b.run(.apply), .ok, false);

    try std.Io.Dir.cwd().deleteTree(io(), try b.local(""));
    try expectOutcome(try b.run(.fix), .copy_restored, false);
    try testing.expectEqualStrings("{}", try b.readLocal("settings.local.json"));
}

test "copied: directory members - new ones cross, deletions cross while the kept side equals the base, and fix moves no content" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try b.writeKept("gone-local", "x");
    try b.writeLocal("gone-local", "x");
    try b.writeKept("gone-kept", "y");
    try b.writeLocal("gone-kept", "y");
    try expectOutcome(try b.run(.apply), .ok, false);

    try b.writeLocal("new-local", "n");
    try b.writeKept("sub/new-kept", "m");
    try std.Io.Dir.cwd().deleteFile(io(), try b.local("gone-local"));
    try std.Io.Dir.cwd().deleteFile(io(), try b.kept("gone-kept"));

    const fixed = try b.run(.fix);
    try testing.expect(!fixed.done);
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.kept("new-local")));

    const r = try b.run(.apply);
    try testing.expectEqual(copy.Outcome.copy_pushed, Bed.member(r, "new-local").?.outcome);
    try testing.expectEqual(copy.Outcome.copy_pulled, Bed.member(r, "sub/new-kept").?.outcome);
    try testing.expectEqual(copy.Outcome.copy_deleted_kept, Bed.member(r, "gone-local").?.outcome);
    try testing.expectEqual(copy.Outcome.copy_deleted_local, Bed.member(r, "gone-kept").?.outcome);
    try testing.expectEqualStrings("n", try b.readKept("new-local"));
    try testing.expectEqualStrings("m", try b.readLocal("sub/new-kept"));
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.kept("gone-local")));
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.local("gone-kept")));
    try testing.expect(Bed.member(r, "gone-local").?.entry != null);
}

test "copied: a member this tree pushed last that goes missing from the kept copy is a conflict; another member is deleted locally" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try b.writeLocal("b", "b");
    try b.writeKept("b", "b");
    try expectOutcome(try b.run(.apply), .ok, false);
    try b.writeLocal("a", "a2");
    try expectOutcome(try b.run(.apply), .copy_pushed, false);
    try std.Io.Dir.cwd().deleteFile(io(), try b.kept("a"));
    try std.Io.Dir.cwd().deleteFile(io(), try b.kept("b"));
    const r = try b.run(.apply);
    try testing.expectEqual(copy.Outcome.copy_conflict, Bed.member(r, "a").?.outcome);
    try testing.expectEqualStrings("a2", try b.readLocal("a"));
    try testing.expectEqual(copy.Outcome.copy_deleted_local, Bed.member(r, "b").?.outcome);
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.local("b")));
}

test "copied: a kept directory deleted and created again in place pushes and deletes nothing while it fills, where the filesystem tells the two apart" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.alloc();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try b.writeLocal("b", "b");
    try b.writeKept("b", "b");
    try expectOutcome(try b.run(.apply), .ok, false);
    if (!try content.recreationVisible(a, try b.kept(""))) return error.SkipZigTest;

    try std.Io.Dir.cwd().deleteTree(io(), try b.kept(""));
    try b.writeKept("a", "a");
    try b.writeLocal("c", "local-new");
    try expectOutcome(try b.run(.apply), .copy_kept_changing, true);
    try testing.expectEqualStrings("b", try b.readLocal("b"));
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.kept("c")));
}

/// Replaces the kept directory of `b` as a swap does: the new one is built
/// beside it and renamed into place while the old one still exists, so the
/// two are different directories.
fn swapKept(b: Bed, files: []const [2][]const u8) !void {
    const a = b.f.alloc();
    const dir = try b.kept("");
    const next = try std.mem.concat(a, u8, &.{ dir, ".next" });
    for (files) |f| {
        const p = try fsutil.joinSlashy(a, next, f[0]);
        try fsutil.ensureDir(std.Io.Dir.path.dirname(p).?);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = p, .data = f[1] });
    }
    const old = try std.mem.concat(a, u8, &.{ dir, ".old" });
    try std.Io.Dir.cwd().rename(dir, std.Io.Dir.cwd(), old, io());
    try std.Io.Dir.cwd().rename(next, std.Io.Dir.cwd(), dir, io());
    try std.Io.Dir.cwd().deleteTree(io(), old);
}

test "copied: a kept directory replaced since the base deletes and pushes nothing while it keeps changing, and settles once it holds still or holds what a fact names" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.alloc();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try b.writeLocal("b", "b");
    try b.writeKept("b", "b");
    try expectOutcome(try b.run(.apply), .ok, false);

    try swapKept(b, &.{.{ "a", "a" }});
    try b.writeLocal("c", "local-new");
    try expectOutcome(try b.run(.apply), .copy_kept_changing, true);
    try testing.expectEqualStrings("b", try b.readLocal("b"));
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.kept("c")));

    try b.writeKept("d", "arriving");
    const arriving = try b.run(.apply);
    try expectOutcome(arriving, .copy_kept_changing, true);
    try testing.expectEqualStrings("b", try b.readLocal("b"));
    try testing.expectEqualStrings("arriving", try b.readLocal("d"));

    const still = try b.run(.apply);
    try testing.expectEqual(copy.Outcome.copy_deleted_local, Bed.member(still, "b").?.outcome);
    try testing.expectEqual(copy.Outcome.copy_pushed, Bed.member(still, "c").?.outcome);

    try swapKept(b, &.{ .{ "a", "a" }, .{ "c", "local-new" }, .{ "d", "arriving" }, .{ "e", "from a swap" } });
    const whole_hash = try content.hashPath(a, try b.kept(""));
    var job_facts = [_]store.Fact{.{ .rel = ".claude", .kind = .dir, .sha256 = &whole_hash.hex, .machine = "ffffffffffffffff", .file_sha256 = @splat('0') }};
    try std.Io.Dir.cwd().deleteFile(io(), try b.local("d"));
    const settled = try exchange(.{
        .ctx = b.t.ctx,
        .tree = b.t,
        .rel = b.rel,
        .kind = .dir,
        .local = .{ .content = .dir },
        .level = .apply,
        .nonce = try base_mod.treeId(a, b.t.c.git_dir, true),
        .fold = .{ .case = false, .norm = false },
        .ignore_case = false,
        .facts = &job_facts,
    });
    try testing.expectEqual(copy.Outcome.copy_pulled, Bed.member(settled, "e").?.outcome);
    try testing.expectEqual(copy.Outcome.copy_deleted_kept, Bed.member(settled, "d").?.outcome);
}

test "copied: a base from a newer holt, or another tree id, is never used" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.alloc();
    const b = try Bed.init(&f, ".envrc", .file);
    try b.writeLocal("", "same");
    try b.writeKept("", "same");
    try expectOutcome(try b.run(.apply), .ok, false);

    const tid = try base_mod.treeId(a, b.t.c.git_dir, false);
    try testing.expect(tid != null);
    try fsutil.writeFileAtomic(a, try std.Io.Dir.path.join(a, &.{ b.t.c.git_dir, "holt-tree-id" }), "another-tree\n");
    try b.writeLocal("", "local");
    try expectOutcome(try b.run(.apply), .copy_conflict, true);
    try testing.expectEqualStrings("same", try b.readKept(""));

    const newer_path = try std.Io.Dir.path.join(a, &.{ b.t.c.common_dir, "holt", "kept-bases", &paths.id(b.t.c.worktree), try std.mem.concat(a, u8, &.{ &paths.id(b.rel), ".json" }) });
    try fsutil.writeFileAtomic(a, newer_path, "{\"version\":2}");
    const r = try b.run(.apply);
    try expectOutcome(r, .copy_conflict, true);
    try testing.expectEqualStrings("base written by a newer holt", r.detail.?);
    try testing.expectEqualStrings("{\"version\":2}", try content.readSmall(a, newer_path));
}

test "copied: an unchanged side whose stat matches the base is not read" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.alloc();
    const p = try f.write("file", "content");
    const st = (try base_mod.statOf(p)).?;
    const fake: base_mod.File = .{ .path = "", .sha256 = @splat('z'), .exec = false, .local = st };
    const seen = try see(a, p, .file, st, fake, st.mtime_ns + 10 * base_mod.granularity_ns, false);
    try testing.expectEqualSlices(u8, &fake.sha256, &seen.file.sha256);
    const reread = try see(a, p, .file, st, fake, st.mtime_ns, false);
    try testing.expect(!std.mem.eql(u8, &fake.sha256, &reread.file.sha256));
}

test "copied: an interrupted pull or push loses nothing and finishes on the next exchange" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try expectOutcome(try b.run(.apply), .ok, false);

    try b.writeKept("a", "a-kept");
    interrupt.at = .copy_pull_temp;
    try testing.expectError(error.Interrupted, b.run(.apply));
    interrupt.at = null;
    try expectOutcome(try b.run(.apply), .copy_pulled, false);
    try testing.expectEqualStrings("a-kept", try b.readLocal("a"));

    try b.writeLocal("a", "a-local");
    interrupt.at = .copy_push_staged;
    try testing.expectError(error.Interrupted, b.run(.apply));
    interrupt.at = null;
    try testing.expectEqualStrings("a-kept", try b.readKept("a"));
    try expectOutcome(try b.run(.apply), .copy_pushed, false);
    try testing.expectEqualStrings("a-local", try b.readKept("a"));
}

test "copied: an online-only kept member moves nothing and is unsettled; a local link inside the copy is skipped" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try expectOutcome(try b.run(.apply), .ok, false);

    try std.Io.Dir.cwd().deleteFile(io(), try b.kept("a"));
    try b.writeKept(".a.icloud", "");
    try b.writeLocal("a", "edited");
    const r = try b.run(.apply);
    try expectOutcome(r, .online_only, true);
    try testing.expectEqualStrings("edited", try b.readLocal("a"));

    try std.Io.Dir.cwd().deleteFile(io(), try b.kept(".a.icloud"));
    try b.writeKept("a", "edited");
    try std.Io.Dir.cwd().symLink(io(), "a", try b.local("ln"), .{});
    const s = try b.run(.apply);
    try expectOutcome(s, .copy_member_skipped, false);
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.kept("ln")));
}

test "copied: a copy made from a kept copy that changes meanwhile records what was copied, so the change is pulled, not pushed over" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".envrc", .file);
    try b.writeKept("", "v1");
    try fsutil.ensureDir(std.Io.Dir.path.dirname(try b.local("")).?);
    try content.createLink(try b.kept(""), try b.local(""), .file);
    race_kept = try b.kept("");
    interrupt.hook = raceKept;
    defer interrupt.hook = null;
    try expectOutcome(try b.run(.apply), .copy_made, false);
    interrupt.hook = null;
    try testing.expectEqualStrings("v1", try b.readLocal(""));
    try expectOutcome(try b.run(.apply), .copy_pulled, false);
    try testing.expectEqualStrings("v2 remote", try b.readLocal(""));
    try testing.expectEqualStrings("v2 remote", try b.readKept(""));
}

var race_kept: []const u8 = "";

fn raceKept(p: interrupt.Point) void {
    if (p != .convert_copied) return;
    std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = race_kept, .data = "v2 remote" }) catch {};
}

test "copied: what one side cannot walk below is never read as deleted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("sub/f", "f");
    try b.writeKept("sub/f", "f");
    try b.writeLocal("other/g", "g");
    try b.writeKept("other/g", "g");
    try expectOutcome(try b.run(.apply), .ok, false);

    try fsutil.ensureDir(try b.kept("sub/.git"));
    const nested = try b.run(.apply);
    try testing.expectEqual(copy.Outcome.copy_conflict, Bed.member(nested, "sub/f").?.outcome);
    try testing.expectEqualStrings("f", try b.readLocal("sub/f"));
    try std.Io.Dir.cwd().deleteDir(io(), try b.kept("sub/.git"));

    try std.Io.Dir.cwd().deleteTree(io(), try b.local("other"));
    try std.Io.Dir.cwd().symLink(io(), try b.kept("other"), try b.local("other"), .{});
    const linked = try b.run(.apply);
    try testing.expectEqual(copy.Outcome.copy_conflict, Bed.member(linked, "other/g").?.outcome);
    try testing.expectEqualStrings("g", try b.readKept("other/g"));
}

test "copied: a member this tree pushed is deleted locally once a later exchange recorded it unchanged" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try expectOutcome(try b.run(.apply), .ok, false);
    try b.writeLocal("new", "n");
    try expectOutcome(try b.run(.apply), .copy_pushed, false);
    try expectOutcome(try b.run(.apply), .ok, false);
    try std.Io.Dir.cwd().deleteFile(io(), try b.kept("new"));
    const r = try b.run(.apply);
    try testing.expectEqual(copy.Outcome.copy_deleted_local, Bed.member(r, "new").?.outcome);
}

test "copied: a cut-short temporary of an interrupted member pull is set aside, never put in place" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.alloc();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try expectOutcome(try b.run(.apply), .ok, false);
    try clone.addPending(a, b.t.c.common_dir, .{ .tree = b.t.c.tree, .rel = ".claude/gone", .op = .release, .worktree = b.t.c.worktree });
    const tmp = try b.t.tempPath(".claude/gone");
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = tmp, .data = "half" });
    try expectOutcome(try b.run(.apply), .ok, false);
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.local("gone")));
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.kept("gone")));
    try testing.expectEqual(content.Entry.absent, try content.entryAt(tmp));
    try testing.expectEqual(@as(usize, 0), (try clone.readPending(a, b.t.c.common_dir)).len);
}

fn boundedRun(n: usize) !void {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.alloc();
    const b = try Bed.init(&f, ".claude", .dir);
    for (0..n) |i| {
        const name = try a.print("d{d}/f{d}.md", .{ i % 100, i });
        try b.writeLocal(name, name);
        try b.writeKept(name, name);
    }
    clock_ahead_for_test = 10 * std.time.ns_per_s;
    defer clock_ahead_for_test = 0;

    hashed_for_test = 0;
    try expectOutcome(try b.run(.apply), .ok, false);
    try testing.expect(hashed_for_test <= 2 * n);

    hashed_for_test = 0;
    try expectOutcome(try b.run(.apply), .ok, false);
    try testing.expectEqual(@as(usize, 0), hashed_for_test);

    try b.writeLocal("d7/f7.md", "edited");
    hashed_for_test = 0;
    const edited = try b.run(.apply);
    try testing.expectEqual(copy.Outcome.copy_pushed, Bed.member(edited, "d7/f7.md").?.outcome);
    try testing.expect(hashed_for_test <= 2);
}

test "copied: a copy of 1,000 unchanged files hashes each side at most once, and once recorded reads none until one changes" {
    try boundedRun(1000);
}

test "copied: a 10,000-file copy is exchanged in a bounded number of reads" {
    try boundedRun(10_000);
}

test "copied: a base that cannot be read moves nothing and says so" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeLocal("a", "a");
    try b.writeKept("a", "a");
    try expectOutcome(try b.run(.apply), .ok, false);
    try b.writeLocal("a", "edited");
    content.large_read_max_for_test = 8;
    defer content.large_read_max_for_test = null;
    const r = try b.run(.apply);
    try expectOutcome(r, .copy_conflict, true);
    try testing.expectEqualStrings("base cannot be read", r.detail.?);
    try testing.expectEqualStrings("a", try content.readSmall(f.alloc(), try b.kept("a")));
}

fn takeRun(b: Bed, member: []const u8, side: copy.Side) !Result {
    const a = b.f.alloc();
    return exchange(.{
        .ctx = b.t.ctx,
        .tree = b.t,
        .rel = b.rel,
        .kind = .dir,
        .local = .{ .content = .dir },
        .level = .apply,
        .nonce = try base_mod.treeId(a, b.t.c.git_dir, true),
        .fold = .{ .case = false, .norm = false },
        .ignore_case = false,
        .take = .{ .member = member, .side = side },
    });
}

test "copied: a take leaves the other files' records standing, so the next exchange reads only what the take wrote; a refused take writes no base" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    for ([_][]const u8{ "a", "b", "c" }) |n| {
        try b.writeLocal(n, n);
        try b.writeKept(n, n);
    }
    clock_ahead_for_test = 10 * std.time.ns_per_s;
    defer clock_ahead_for_test = 0;
    try expectOutcome(try b.run(.apply), .ok, false);

    const refused = try takeRun(b, "typo", .local);
    try testing.expect(refused.taken == null);
    hashed_for_test = 0;
    try expectOutcome(try b.run(.apply), .ok, false);
    try testing.expectEqual(@as(usize, 0), hashed_for_test);

    try b.writeLocal("a", "a local");
    try b.writeKept("a", "a kept");
    try b.writeLocal("b", "b local");
    const taken = try takeRun(b, "a", .local);
    try testing.expectEqual(copy.Outcome.copy_pushed, taken.taken.?.outcome);
    try testing.expectEqualStrings("b", try content.readSmall(f.alloc(), try b.kept("b")));
    hashed_for_test = 0;
    const next = try b.run(.apply);
    try testing.expectEqual(copy.Outcome.copy_pushed, Bed.member(next, "b").?.outcome);
    try testing.expect(hashed_for_test <= 3);
}

var swap_dir: []const u8 = "";

fn swapDuringCopy(p: interrupt.Point) void {
    if (p != .copy_pull_temp) return;
    const a = std.heap.page_allocator;
    const next = std.mem.concat(a, u8, &.{ swap_dir, ".next" }) catch return;
    const old = std.mem.concat(a, u8, &.{ swap_dir, ".old" }) catch return;
    fsutil.ensureDir(next) catch return;
    std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = std.Io.Dir.path.join(a, &.{ next, "a" }) catch return, .data = "a" }) catch return;
    std.Io.Dir.cwd().rename(swap_dir, std.Io.Dir.cwd(), old, io()) catch return;
    std.Io.Dir.cwd().rename(next, std.Io.Dir.cwd(), swap_dir, io()) catch return;
    std.Io.Dir.cwd().deleteTree(io(), old) catch {};
}

test "copied: a kept directory replaced while it is restored is not taken as settled, so a file not yet arrived is not deleted" {
    var f = try Fixture.init();
    defer f.deinit();
    const b = try Bed.init(&f, ".claude", .dir);
    try b.writeKept("a", "a");
    try b.writeKept("b", "b");
    swap_dir = try b.kept("");
    interrupt.hook = swapDuringCopy;
    defer interrupt.hook = null;
    try expectOutcome(try b.run(.apply), .copy_restored, false);
    interrupt.hook = null;
    try testing.expectEqualStrings("b", try b.readLocal("b"));
    try testing.expectEqual(content.Entry.absent, try content.entryAt(try b.kept("b")));

    try expectOutcome(try b.run(.apply), .copy_kept_changing, true);
    try testing.expectEqualStrings("b", try b.readLocal("b"));
}
