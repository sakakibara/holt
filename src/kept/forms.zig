//! The form each kept path takes in this clone's working trees: the
//! per-path choices `holt keep --copy|--link` records in the clone's state
//! directory (`kept-forms.json`), then the config's `[kept] form`, then a
//! copy wherever this machine cannot create symlinks.

const std = @import("std");
const json = @import("json");
const fsutil = @import("../fsutil.zig");
const config = @import("../config.zig");
const content = @import("content.zig");
const clone = @import("clone.zig");
const testing = std.testing;

pub const Form = config.KeptForm;

pub const version = 1;
const basename = "kept-forms.json";

pub const Choice = struct { rel: []const u8, form: Form };

/// The per-path choices of a clone. `newer` is set when the file has a
/// version this holt does not know: its choices read as absent, and
/// nothing may rewrite it.
pub const Choices = struct {
    list: []const Choice = &.{},
    newer: bool = false,

    pub fn of(self: Choices, rel: []const u8) ?Form {
        for (self.list) |c| if (std.mem.eql(u8, c.rel, rel)) return c.form;
        return null;
    }
};

fn path(alloc: std.mem.Allocator, common_dir: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ try clone.stateDir(alloc, common_dir), basename });
}

/// The clone's choices. A missing or unreadable file, or one whose
/// entries do not read, holds none.
pub fn read(alloc: std.mem.Allocator, common_dir: []const u8) !Choices {
    const bytes = content.readSmall(alloc, try path(alloc, common_dir)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{},
    };
    const v = json.parse(alloc, bytes, .{}) catch return .{};
    if (v != .object) return .{};
    const ver = v.object.get("version") orelse return .{};
    if (ver != .integer) return .{};
    if (ver.integer != version) return .{ .newer = ver.integer > version };
    const forms = v.object.get("forms") orelse return .{};
    if (forms != .object) return .{};
    var list: std.ArrayList(Choice) = .empty;
    var it = forms.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .string) return .{};
        const f = std.meta.stringToEnum(Form, e.value_ptr.string) orelse return .{};
        try list.append(alloc, .{ .rel = e.key_ptr.*, .form = f });
    }
    return .{ .list = list.items };
}

/// Records `form` as the choice for `rel`, or removes its choice when
/// null. Refuses a file of a newer version.
pub fn set(alloc: std.mem.Allocator, common_dir: []const u8, rel: []const u8, form: ?Form) !void {
    const cur = try read(alloc, common_dir);
    if (cur.newer) return error.NewerFormsFile;
    var forms: json.ObjectMap = .empty;
    for (cur.list) |c| {
        if (!std.mem.eql(u8, c.rel, rel)) try forms.put(alloc, c.rel, .{ .string = @tagName(c.form) });
    }
    if (form) |f| try forms.put(alloc, rel, .{ .string = @tagName(f) });
    var obj: json.ObjectMap = .empty;
    try obj.put(alloc, "version", .{ .integer = version });
    try obj.put(alloc, "forms", .{ .object = forms });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    try json.encode(&aw.writer, .{ .object = obj }, .{ .indent = 2, .sort_keys = true });
    try aw.writer.writeByte('\n');
    const p = try path(alloc, common_dir);
    try fsutil.ensureDir(std.Io.Dir.path.dirname(p).?);
    try fsutil.writeFileAtomic(alloc, p, aw.written());
}

/// The form `rel` takes: its choice, else `default`; always a copy where
/// this machine cannot create symlinks (`can_link` false).
pub fn resolve(choices: Choices, rel: []const u8, default: Form, can_link: bool) Form {
    if (!can_link) return .copy;
    return choices.of(rel) orelse default;
}

test "forms: choices round-trip, a null choice removes one, and resolve orders choice, default, then no symlinks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try a.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);

    try testing.expectEqual(@as(usize, 0), (try read(a, dir)).list.len);
    try set(a, dir, ".claude/settings.local.json", .copy);
    try set(a, dir, ".envrc", .link);
    var got = try read(a, dir);
    try testing.expectEqual(Form.copy, got.of(".claude/settings.local.json").?);
    try testing.expectEqual(Form.link, got.of(".envrc").?);
    try testing.expectEqual(@as(?Form, null), got.of("other"));

    try set(a, dir, ".envrc", null);
    got = try read(a, dir);
    try testing.expectEqual(@as(?Form, null), got.of(".envrc"));
    try testing.expectEqual(Form.copy, got.of(".claude/settings.local.json").?);

    try testing.expectEqual(Form.copy, resolve(got, ".claude/settings.local.json", .link, true));
    try testing.expectEqual(Form.link, resolve(got, "other", .link, true));
    try testing.expectEqual(Form.copy, resolve(got, "other", .copy, true));
    try testing.expectEqual(Form.copy, resolve(got, "other", .link, false));
}

test "forms: an unreadable file holds no choices; a newer version holds none and is never rewritten" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try a.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
    const p = try path(a, dir);
    try fsutil.ensureDir(std.Io.Dir.path.dirname(p).?);

    for ([_][]const u8{ "not json", "[]", "{\"version\":1,\"forms\":{\"a\":\"hardlink\"}}", "{\"forms\":{\"a\":\"copy\"}}" }) |bytes| {
        try fsutil.writeFileAtomic(a, p, bytes);
        const got = try read(a, dir);
        try testing.expectEqual(@as(usize, 0), got.list.len);
        try testing.expect(!got.newer);
    }

    const newer = "{\"version\":2,\"forms\":{\"a\":\"copy\"}}";
    try fsutil.writeFileAtomic(a, p, newer);
    const got = try read(a, dir);
    try testing.expect(got.newer);
    try testing.expectEqual(@as(?Form, null), got.of("a"));
    try testing.expectError(error.NewerFormsFile, set(a, dir, "b", .copy));
    try testing.expectEqualStrings(newer, try content.readSmall(a, p));
}
