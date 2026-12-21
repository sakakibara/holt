//! What reconcile does with one file of a kept path held as a copy, from
//! the base `b`, the local side `l`, and the kept side `k`. A file moves
//! only when one side provably equals the base and the other is stable;
//! anything else moves nothing and is reported. No IO here.

const std = @import("std");
const testing = std.testing;

pub const Content = struct {
    sha256: [64]u8,
    exec: bool,
};

/// One side of a file as read this run.
pub const Seen = union(enum) {
    missing,
    file: Content,
    /// A directory where the other side has, or had, a file.
    dir,
    /// A link, socket, or other entry that is not a regular file.
    not_regular,
    /// Online-only: not read.
    online_only,
    /// Could not be read, or changed while it was read.
    unreadable,
};

pub const Facts = struct {
    /// A member of a kept directory, rather than the kept file itself.
    member: bool,
    /// The local directory of the kept path is missing as a whole, so every
    /// file is restored from the kept copy.
    restoring: bool = false,
    /// The kept directory's identity differs from the base's, or a write to
    /// it is visible: nothing is deleted or pushed.
    kept_changing: bool = false,
    /// This working tree's own push left the file as the base records it.
    pushed: bool = false,
    /// Whether executable bits are compared for this path.
    exec_compared: bool = true,
    /// Whether a new local member's name is a valid kept path
    /// (`paths.check`).
    keepable: bool = true,
    /// The side `holt keep --take-local|--take-kept` named this member to
    /// win, whatever the base says.
    take: ?Side = null,
};

pub const Side = enum { local, kept };

pub const Action = enum {
    none,
    /// Both sides agree: record them as the base.
    record,
    /// Write the kept file to the working tree, setting local aside first.
    pull,
    /// Write the local file to the kept copy, setting the kept file aside
    /// first.
    push,
    /// Remove the kept member, set aside first.
    delete_kept,
    /// Remove the local member, set aside first.
    delete_local,
    /// Both sides are gone: drop the base entry.
    drop,
};

pub const Outcome = enum {
    ok,
    /// holt's link was replaced by a copy of the kept copy. Never decided
    /// here: the path is converted before its files are compared.
    copy_made,
    copy_restored,
    copy_pulled,
    copy_push_replaced,
    copy_pushed,
    copy_deleted_kept,
    copy_deleted_local,
    copy_conflict,
    copy_kept_changing,
    copy_member_refused,
    copy_member_skipped,
    online_only,
};

pub const Decision = struct {
    action: Action,
    outcome: Outcome,
    unsettled: bool,
};

fn d(action: Action, outcome: Outcome, unsettled: bool) Decision {
    return .{ .action = action, .outcome = outcome, .unsettled = unsettled };
}

const conflict = d(.none, .copy_conflict, true);
const changing = d(.none, .copy_kept_changing, true);

fn same(x: Content, y: Content, f: Facts) bool {
    return std.mem.eql(u8, &x.sha256, &y.sha256) and (!f.exec_compared or x.exec == y.exec);
}

/// What to do with one file, given its base `b` (null when the base has no
/// entry for it), and its local and kept sides.
pub fn decide(b: ?Content, l: Seen, k: Seen, f: Facts) Decision {
    if (k == .online_only) return d(.none, .online_only, true);
    if (f.take) |side| return taken(b, l, k, f, side);
    if (l == .not_regular) return d(.none, .copy_member_skipped, false);
    if (l == .unreadable or k == .unreadable or k == .not_regular) return conflict;
    if (l == .dir or k == .dir) return conflict;
    if (l == .online_only) return conflict;
    if (!f.member and k == .missing) return conflict;

    if (l == .missing and (f.restoring or !f.member)) {
        return switch (k) {
            .file => d(.pull, .copy_restored, false),
            .missing => if (b != null) d(.drop, .ok, false) else d(.none, .ok, false),
            else => unreachable,
        };
    }

    switch (l) {
        .file => |lc| switch (k) {
            .file => |kc| {
                if (same(lc, kc, f)) return d(.record, .ok, false);
                const base = b orelse return conflict;
                if (same(lc, base, f)) return d(.pull, if (f.pushed) .copy_push_replaced else .copy_pulled, false);
                if (same(kc, base, f)) return if (f.kept_changing) changing else d(.push, .copy_pushed, false);
                return conflict;
            },
            .missing => {
                const base = b orelse {
                    if (f.kept_changing) return changing;
                    if (!f.keepable) return d(.none, .copy_member_refused, true);
                    return d(.push, .copy_pushed, false);
                };
                if (f.pushed or !same(lc, base, f)) return conflict;
                return if (f.kept_changing) changing else d(.delete_local, .copy_deleted_local, false);
            },
            else => unreachable,
        },
        .missing => switch (k) {
            .file => |kc| {
                const base = b orelse return d(.pull, .copy_pulled, false);
                if (!same(kc, base, f)) return conflict;
                return if (f.kept_changing) changing else d(.delete_kept, .copy_deleted_kept, false);
            },
            .missing => return if (b != null) d(.drop, .ok, false) else d(.none, .ok, false),
            else => unreachable,
        },
        else => unreachable,
    }
}

/// A member a take names: the named side is written over the other, or,
/// when it is missing, the other side's file is removed. Only regular files
/// and absences are taken; while the kept directory is changing only a
/// pull is.
fn taken(b: ?Content, l: Seen, k: Seen, f: Facts, side: Side) Decision {
    const from = if (side == .local) l else k;
    const to = if (side == .local) k else l;
    if (from != .file and from != .missing) return conflict;
    if (to != .file and to != .missing) return conflict;
    if (from == .file and to == .file and same(from.file, to.file, f)) return d(.record, .ok, false);
    if (from == .missing and to == .missing) return if (b != null) d(.drop, .ok, false) else d(.none, .ok, false);
    if (f.kept_changing and !(side == .kept and from == .file)) return changing;
    return switch (side) {
        .local => if (from == .file) d(.push, .copy_pushed, false) else d(.delete_kept, .copy_deleted_kept, false),
        .kept => if (from == .file) d(.pull, .copy_pulled, false) else d(.delete_local, .copy_deleted_local, false),
    };
}

fn c(ch: u8, exec: bool) Content {
    return .{ .sha256 = @splat(ch), .exec = exec };
}

fn file(ch: u8) Seen {
    return .{ .file = c(ch, false) };
}

const member: Facts = .{ .member = true };
const top: Facts = .{ .member = false };

fn expect(want: Decision, got: Decision) !void {
    if (want.action != got.action or want.outcome != got.outcome or want.unsettled != got.unsettled) {
        std.debug.print("want {s}/{s}/{}, got {s}/{s}/{}\n", .{ @tagName(want.action), @tagName(want.outcome), want.unsettled, @tagName(got.action), @tagName(got.outcome), got.unsettled });
        return error.TestUnexpectedResult;
    }
}

test "copy.decide: equal sides record the base, with or without one" {
    for ([_]Facts{ top, member }) |f| {
        try expect(d(.record, .ok, false), decide(c('a', false), file('b'), file('b'), f));
        try expect(d(.record, .ok, false), decide(null, file('b'), file('b'), f));
    }
}

test "copy.decide: only the kept side changed pulls; after this tree's own push it is a replaced push" {
    for ([_]Facts{ top, member }) |f| {
        try expect(d(.pull, .copy_pulled, false), decide(c('a', false), file('a'), file('k'), f));
        var p = f;
        p.pushed = true;
        try expect(d(.pull, .copy_push_replaced, false), decide(c('a', false), file('a'), file('k'), p));
        var ch = f;
        ch.kept_changing = true;
        try expect(d(.pull, .copy_pulled, false), decide(c('a', false), file('a'), file('k'), ch));
    }
}

test "copy.decide: only the local side changed pushes, unless the kept directory is changing" {
    for ([_]Facts{ top, member }) |f| {
        try expect(d(.push, .copy_pushed, false), decide(c('a', false), file('l'), file('a'), f));
        var ch = f;
        ch.kept_changing = true;
        try expect(changing, decide(c('a', false), file('l'), file('a'), ch));
    }
}

test "copy.decide: both changed, or no base and different, is a conflict that moves nothing" {
    for ([_]Facts{ top, member }) |f| {
        try expect(conflict, decide(c('a', false), file('l'), file('k'), f));
        try expect(conflict, decide(null, file('l'), file('k'), f));
    }
}

test "copy.decide: a file on one side and a directory on the other is a conflict" {
    try expect(conflict, decide(c('a', false), .dir, file('a'), member));
    try expect(conflict, decide(c('a', false), file('a'), .dir, member));
    try expect(conflict, decide(null, .dir, file('a'), top));
}

test "copy.decide: the kept file or a whole local directory missing locally is restored" {
    try expect(d(.pull, .copy_restored, false), decide(c('a', false), .missing, file('a'), top));
    try expect(d(.pull, .copy_restored, false), decide(null, .missing, file('k'), top));
    const restoring: Facts = .{ .member = true, .restoring = true };
    try expect(d(.pull, .copy_restored, false), decide(c('a', false), .missing, file('k'), restoring));
    try expect(d(.pull, .copy_restored, false), decide(null, .missing, file('k'), restoring));
}

test "copy.decide: a member deleted locally is deleted from the kept copy only when the kept side still equals the base and the directory is unchanged" {
    try expect(d(.delete_kept, .copy_deleted_kept, false), decide(c('a', false), .missing, file('a'), member));
    try expect(changing, decide(c('a', false), .missing, file('a'), .{ .member = true, .kept_changing = true }));
    try expect(conflict, decide(c('a', false), .missing, file('k'), member));
}

test "copy.decide: a member deleted from the kept copy is deleted locally only when local equals the base, the last exchange was not this tree's push, and the directory is unchanged" {
    try expect(d(.delete_local, .copy_deleted_local, false), decide(c('a', false), file('a'), .missing, member));
    try expect(conflict, decide(c('a', false), file('a'), .missing, .{ .member = true, .pushed = true }));
    try expect(conflict, decide(c('a', false), file('l'), .missing, .{ .member = true, .pushed = true }));
    try expect(changing, decide(c('a', false), file('a'), .missing, .{ .member = true, .kept_changing = true }));
    try expect(conflict, decide(c('a', false), file('l'), .missing, member));
}

test "copy.decide: the kept file itself missing from the kept copy is never pushed into or deleted locally" {
    try expect(conflict, decide(null, file('l'), .missing, top));
    try expect(conflict, decide(c('a', false), file('a'), .missing, top));
    try expect(conflict, decide(c('a', false), .missing, .missing, top));
}

test "copy.decide: a member gone from both sides drops its base entry" {
    try expect(d(.drop, .ok, false), decide(c('a', false), .missing, .missing, member));
    try expect(d(.none, .ok, false), decide(null, .missing, .missing, member));
}

test "copy.decide: a new local member is pushed when its name is keepable and the directory unchanged" {
    try expect(d(.push, .copy_pushed, false), decide(null, file('l'), .missing, member));
    try expect(d(.none, .copy_member_refused, true), decide(null, file('l'), .missing, .{ .member = true, .keepable = false }));
    try expect(changing, decide(null, file('l'), .missing, .{ .member = true, .kept_changing = true }));
}

test "copy.decide: a new kept member is pulled, even while the directory is changing" {
    try expect(d(.pull, .copy_pulled, false), decide(null, .missing, file('k'), member));
    try expect(d(.pull, .copy_pulled, false), decide(null, .missing, file('k'), .{ .member = true, .kept_changing = true }));
}

test "copy.decide: a local member that is not a regular file is skipped; an online-only kept side moves nothing" {
    try expect(d(.none, .copy_member_skipped, false), decide(c('a', false), .not_regular, file('a'), member));
    try expect(d(.none, .online_only, true), decide(c('a', false), file('a'), .online_only, member));
    try expect(d(.none, .online_only, true), decide(null, .missing, .online_only, top));
}

test "copy.decide: closing rule - an unreadable side, a kept entry that is not a regular file, or an online-only local side moves nothing and is unsettled" {
    for ([_]Facts{ top, member }) |f| {
        for ([_]?Content{ null, c('a', false) }) |b| {
            try expect(conflict, decide(b, .unreadable, file('a'), f));
            try expect(conflict, decide(b, file('a'), .unreadable, f));
            try expect(conflict, decide(b, file('a'), .not_regular, f));
            try expect(conflict, decide(b, .online_only, file('a'), f));
            try expect(conflict, decide(b, .missing, .unreadable, f));
        }
    }
}

test "copy.decide: exec bits count as content where compared, and not where ignored" {
    const base = c('a', false);
    const lx: Seen = .{ .file = c('a', true) };
    try expect(d(.push, .copy_pushed, false), decide(base, lx, file('a'), member));
    try expect(d(.record, .ok, false), decide(base, lx, file('a'), .{ .member = true, .exec_compared = false }));
}

test "copy.decide: no outcome but a closing-rule one moves a file unless one side equals the base or the sides agree" {
    const seens = [_]Seen{ .missing, file('a'), file('b'), file('c'), .{ .file = c('a', true) }, .dir, .not_regular, .online_only, .unreadable };
    const bases = [_]?Content{ null, c('a', false), c('b', false) };
    for (bases) |b| for (seens) |l| for (seens) |k| for ([_]bool{ false, true }) |mem| for ([_]bool{ false, true }) |pushed| for ([_]bool{ false, true }) |changing_dir| {
        const f: Facts = .{ .member = mem, .pushed = pushed, .kept_changing = changing_dir };
        if (!mem and k == .missing) try testing.expectEqual(Action.none, decide(b, l, k, f).action);
        const got = decide(b, l, k, f);
        switch (got.action) {
            .none, .drop => {},
            .record => try testing.expect(l == .file and k == .file and same(l.file, k.file, f)),
            .pull => {
                try testing.expect(k == .file);
                const restore = l == .missing and !mem;
                const new_kept = l == .missing and b == null;
                const base_side = b != null and l == .file and same(l.file, b.?, f);
                try testing.expect(restore or new_kept or base_side);
            },
            .push => {
                try testing.expect(l == .file and !changing_dir);
                try testing.expect((k == .missing and b == null) or (k == .file and b != null and same(k.file, b.?, f)));
            },
            .delete_kept => try testing.expect(mem and !changing_dir and l == .missing and k == .file and same(k.file, b.?, f)),
            .delete_local => try testing.expect(mem and !changing_dir and !pushed and k == .missing and l == .file and same(l.file, b.?, f)),
        }
    };
}

test "copy.decide: a take writes the named side over the other whatever the base says, and removes the other side's file when the named side has none" {
    var tl = member;
    tl.take = .local;
    var tk = member;
    tk.take = .kept;
    for ([_]?Content{ null, c('a', false), c('l', false), c('k', false) }) |b| {
        try expect(d(.push, .copy_pushed, false), decide(b, file('l'), file('k'), tl));
        try expect(d(.pull, .copy_pulled, false), decide(b, file('l'), file('k'), tk));
        try expect(d(.push, .copy_pushed, false), decide(b, file('l'), .missing, tl));
        try expect(d(.delete_local, .copy_deleted_local, false), decide(b, file('l'), .missing, tk));
        try expect(d(.delete_kept, .copy_deleted_kept, false), decide(b, .missing, file('k'), tl));
        try expect(d(.pull, .copy_pulled, false), decide(b, .missing, file('k'), tk));
        try expect(d(.record, .ok, false), decide(b, file('s'), file('s'), tl));
    }
    try expect(d(.drop, .ok, false), decide(c('a', false), .missing, .missing, tl));
    try expect(d(.none, .ok, false), decide(null, .missing, .missing, tk));
}

test "copy.decide: a take moves nothing for a directory, a link, or an unread side, and while the kept directory changes only pulls a kept file" {
    var tl = member;
    tl.take = .local;
    var tk = member;
    tk.take = .kept;
    for ([_]Facts{ tl, tk }) |f| {
        for ([_]Seen{ .dir, .not_regular, .unreadable, .online_only }) |odd| {
            if (odd != .online_only) try expect(conflict, decide(null, odd, file('k'), f));
            try expect(if (odd == .online_only) d(.none, .online_only, true) else conflict, decide(null, file('l'), odd, f));
        }
    }
    tl.kept_changing = true;
    tk.kept_changing = true;
    try expect(changing, decide(null, file('l'), file('k'), tl));
    try expect(changing, decide(null, .missing, file('k'), tl));
    try expect(changing, decide(null, file('l'), .missing, tk));
    try expect(d(.pull, .copy_pulled, false), decide(null, file('l'), file('k'), tk));
}
