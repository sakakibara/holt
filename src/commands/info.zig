//! `holt info <project>`: read-only summary of a project - its org/name,
//! content/hub paths, and per-member-repo identity, clone path,
//! cloned-or-missing state, and kept paths with their state.

const std = @import("std");
const cli = @import("cli");
const app = @import("../app.zig");
const common = @import("common.zig");
const marker = @import("../marker.zig");
const git = @import("../git.zig");
const ui = @import("../ui.zig");
const fsutil = @import("../fsutil.zig");
const json = @import("json");
const workspace = @import("../workspace.zig");
const project_mod = @import("../project.zig");
const kept_hooks = @import("kept_hooks.zig");
const testing = std.testing;
const testutil = @import("../testutil.zig");

const color_red = "31";
const color_green = "32";

const Spec = struct {
    project: cli.Pos([]const u8, .{ .complete = app.cat(.project), .help = "the project to inspect" }),
    json: cli.Flag(.{ .help = "emit a JSON object instead of human-readable text" }),
};

pub const command = app.command(Spec, .{
    .name = "info",
    .summary = "Show a project's paths and member repos",
    .usage = "holt info <project>",
    .group = .inspect,
    .needs_context = true,
    .details =
    \\Example:
    \\  holt info myproj
    ,
}, run);

fn run(ctx: *app.Ctx, a: cli.Args(Spec)) anyerror!u8 {
    const project_query = a.project;

    const ws = ctx.context.?.ws;
    const alloc = ctx.alloc;

    const p = (try common.resolveOne(ctx, project_query)) orelse return 1;

    if (a.json) return runJson(ctx, &ws, &p);

    try ctx.out.print("{s}/{s}\n", .{ p.org, p.name });
    try ctx.out.print("content: {s}\n", .{try app.tilde(ctx, p.content_path)});
    try ctx.out.print("hub: {s}\n", .{try app.tilde(ctx, p.hub_path)});

    for (p.marker.entries) |*e| {
        if (e.raw_source == null) continue;
        const src = e.source orelse {
            try ctx.out.print("  {s}: [", .{e.name});
            try ui.color(ctx.context.?.color, ctx.out, color_red, "unusable marker value");
            try ctx.out.writeAll("]\n");
            continue;
        };
        const id = src.id();
        const rel = try id.relPath(alloc);
        const clone_path = try id.clonePath(alloc, ws.cfg.code_root);
        try ctx.out.print("  {s}: {s} ({s}) [", .{ e.name, rel, try app.tilde(ctx, clone_path) });
        const exists = fsutil.exists(clone_path);
        const readable = exists and try git.inspectable(alloc, clone_path);
        if (!exists) {
            try ui.color(ctx.context.?.color, ctx.out, color_red, "missing");
        } else if (!readable) {
            try ui.color(ctx.context.?.color, ctx.out, color_red, "cloned, unreadable");
        } else {
            try ui.color(ctx.context.?.color, ctx.out, color_green, "cloned");
        }
        try ctx.out.writeAll("]\n");
        if (exists and !readable) continue;
        for (try kept_hooks.keptPaths(ctx, clone_path, rel, exists)) |k| {
            try ctx.out.print("    kept: {s} ({s}) [", .{ k.rel, k.kind });
            const good = std.mem.eql(u8, k.state, "linked") or std.mem.eql(u8, k.state, "copy");
            try ui.color(ctx.context.?.color, ctx.out, if (good) color_green else color_red, try std.mem.replaceOwned(u8, alloc, k.state, "_", " "));
            try ctx.out.writeAll("]\n");
        }
    }

    return 0;
}

/// Emits the project as a single JSON object: org, name, content/hub paths,
/// and a `repos` array of {name, identity, clone_path, state, kept}, where
/// `state` is "missing", "unreadable", or "cloned", and `kept` is an array
/// of {rel, kind, state} (`kept_hooks.KeptPath`).
fn runJson(ctx: *app.Ctx, ws: *const workspace.Workspace, p: *const project_mod.Project) anyerror!u8 {
    const alloc = ctx.alloc;

    var repo_items: std.ArrayList(json.Value) = .empty;
    for (p.marker.entries) |*e| {
        if (e.raw_source == null) continue;
        var ro: json.ObjectMap = .empty;
        try ro.put(alloc, "name", .{ .string = e.name });
        const src = e.source orelse {
            try ro.put(alloc, "state", .{ .string = "unusable" });
            try repo_items.append(alloc, .{ .object = ro });
            continue;
        };
        const id = src.id();
        const rel = try id.relPath(alloc);
        const clone_path = try id.clonePath(alloc, ws.cfg.code_root);
        const state: []const u8 = if (!fsutil.exists(clone_path))
            "missing"
        else if (!try git.inspectable(alloc, clone_path))
            "unreadable"
        else
            "cloned";

        try ro.put(alloc, "identity", .{ .string = rel });
        try ro.put(alloc, "clone_path", .{ .string = clone_path });
        try ro.put(alloc, "state", .{ .string = state });
        var kept_items: std.ArrayList(json.Value) = .empty;
        if (!std.mem.eql(u8, state, "unreadable")) {
            for (try kept_hooks.keptPaths(ctx, clone_path, rel, !std.mem.eql(u8, state, "missing"))) |k| {
                var ko: json.ObjectMap = .empty;
                try ko.put(alloc, "rel", .{ .string = k.rel });
                try ko.put(alloc, "kind", .{ .string = k.kind });
                try ko.put(alloc, "state", .{ .string = k.state });
                try kept_items.append(alloc, .{ .object = ko });
            }
        }
        try ro.put(alloc, "kept", .{ .array = try kept_items.toOwnedSlice(alloc) });
        try repo_items.append(alloc, .{ .object = ro });
    }

    var obj: json.ObjectMap = .empty;
    try obj.put(alloc, "org", .{ .string = p.org });
    try obj.put(alloc, "name", .{ .string = p.name });
    try obj.put(alloc, "content_path", .{ .string = p.content_path });
    try obj.put(alloc, "hub_path", .{ .string = p.hub_path });
    try obj.put(alloc, "repos", .{ .array = try repo_items.toOwnedSlice(alloc) });

    try json.encode(ctx.out, .{ .object = obj }, .{});
    try ctx.out.writeByte('\n');
    return 0;
}

test "run: golden output over a project with one present clone and one missing clone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
    const ws = try testutil.testWorkspace(arena, root);

    var repos: std.array_hash_map.String([]const u8) = .empty;
    try repos.put(arena, "absent", "https://github.com/acme/absent");
    try repos.put(arena, "present", "https://github.com/acme/present");
    try testutil.writeMarker(arena, try ws.projectsRoot(arena), "acme", "proj", repos, .empty);

    const present_path = try std.Io.Dir.path.join(arena, &.{ ws.cfg.code_root, "github.com", "acme", "present" });
    try fsutil.ensureDir(present_path);
    const init_res = try git.run(arena, &.{ "git", "init", "-q", "-b", "main", present_path }, null);
    try testing.expectEqual(@as(u8, 0), init_res.status);

    const got = try testutil.runCmd(arena, command.run, ws, &.{"proj"});
    try testing.expectEqual(@as(u8, 0), got.code);

    // info renders paths for humans, so each is tilde-abbreviated on display.
    const content_path = try fsutil.contractTilde(arena, app.envOf_current(), try std.Io.Dir.path.join(arena, &.{ ws.cfg.synced_root, "projects", "acme", "proj" }));
    const hub_path = try fsutil.contractTilde(arena, app.envOf_current(), try std.Io.Dir.path.join(arena, &.{ ws.cfg.hub_root, "acme", "proj" }));
    const absent_clone = try fsutil.contractTilde(arena, app.envOf_current(), try std.Io.Dir.path.join(arena, &.{ ws.cfg.code_root, "github.com", "acme", "absent" }));
    const present_clone = try fsutil.contractTilde(arena, app.envOf_current(), try std.Io.Dir.path.join(arena, &.{ ws.cfg.code_root, "github.com", "acme", "present" }));
    const want = try arena.print(
        \\acme/proj
        \\content: {s}
        \\hub: {s}
        \\  absent: github.com/acme/absent ({s}) [missing]
        \\  present: github.com/acme/present ({s}) [cloned]
        \\
    , .{ content_path, hub_path, absent_clone, present_clone });
    try testing.expectEqualStrings(want, got.out);
}

test "run: --json emits a parseable object with per-repo identity, path, and state" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
    const ws = try testutil.testWorkspace(arena, root);

    var repos: std.array_hash_map.String([]const u8) = .empty;
    try repos.put(arena, "absent", "https://github.com/acme/absent");
    try repos.put(arena, "present", "https://github.com/acme/present");
    try testutil.writeMarker(arena, try ws.projectsRoot(arena), "acme", "proj", repos, .empty);

    const present_path = try std.Io.Dir.path.join(arena, &.{ ws.cfg.code_root, "github.com", "acme", "present" });
    try fsutil.ensureDir(present_path);
    const init_res = try git.run(arena, &.{ "git", "init", "-q", "-b", "main", present_path }, null);
    try testing.expectEqual(@as(u8, 0), init_res.status);

    const got = try testutil.runCmd(arena, command.run, ws, &.{ "proj", "--json" });
    try testing.expectEqual(@as(u8, 0), got.code);
    try testing.expect(std.mem.find(u8, got.out, "\x1b[") == null);

    const Kept = struct { rel: []const u8, kind: []const u8, state: []const u8 };
    const Repo = struct { name: []const u8, identity: []const u8, clone_path: []const u8, state: []const u8, kept: []Kept };
    const Obj = struct { org: []const u8, name: []const u8, content_path: []const u8, hub_path: []const u8, repos: []Repo };
    const parsed = try json.parseInto(Obj, arena, got.out, .{});
    try testing.expectEqualStrings("acme", parsed.org);
    try testing.expectEqualStrings("proj", parsed.name);
    try testing.expectEqual(@as(usize, 2), parsed.repos.len);
    for (parsed.repos) |r| {
        if (std.mem.eql(u8, r.name, "absent")) {
            try testing.expectEqualStrings("missing", r.state);
            try testing.expectEqualStrings("github.com/acme/absent", r.identity);
        } else if (std.mem.eql(u8, r.name, "present")) {
            try testing.expectEqualStrings("cloned", r.state);
        } else return error.TestUnexpectedResult;
    }
}

test "run: a clone that exists but is not a readable git repo is reported as such" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
    const ws = try testutil.testWorkspace(arena, root);

    var repos: std.array_hash_map.String([]const u8) = .empty;
    try repos.put(arena, "broken", "https://github.com/acme/broken");
    try testutil.writeMarker(arena, try ws.projectsRoot(arena), "acme", "proj", repos, .empty);

    // A plain directory, no .git at all: exists on disk but isn't a repo.
    const broken_path = try std.Io.Dir.path.join(arena, &.{ ws.cfg.code_root, "github.com", "acme", "broken" });
    try fsutil.ensureDir(broken_path);

    const got = try testutil.runCmd(arena, command.run, ws, &.{"proj"});
    try testing.expectEqual(@as(u8, 0), got.code);
    try testing.expect(std.mem.find(u8, got.out, "[cloned, unreadable]") != null);
}

test "run: no matching project exits 1 and reports on stderr" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
    const ws = try testutil.testWorkspace(arena, root);

    const got = try testutil.runCmd(arena, command.run, ws, &.{"nope"});
    try testing.expectEqual(@as(u8, 1), got.code);
    try testing.expect(std.mem.find(u8, got.err, "nope") != null);
}

test "run: a corrupt marker reports a malformed-marker hint, not \"no project matches\"" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
    const ws = try testutil.testWorkspace(arena, root);

    const broken_dir = try std.Io.Dir.path.join(arena, &.{ ws.cfg.synced_root, "projects", "acme", "broken" });
    try fsutil.ensureDir(broken_dir);
    const broken_marker = try std.Io.Dir.path.join(arena, &.{ broken_dir, marker.marker_basename });
    try std.Io.Dir.cwd().writeFile(fsutil.io(), .{ .sub_path = broken_marker, .data = "not json" });

    const got = try testutil.runCmd(arena, command.run, ws, &.{"acme/broken"});
    try testing.expectEqual(@as(u8, 1), got.code);
    try testing.expect(std.mem.find(u8, got.err, "has a malformed marker") != null);
    try testing.expect(std.mem.find(u8, got.err, "holt doctor") != null);
    try testing.expect(std.mem.find(u8, got.err, "no project matches") == null);
}

test "run: an unusable member prints its own state and the others still render" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sb = try testutil.Sandbox.init(testing.allocator);
    defer sb.deinit();
    const ws = try testutil.testWorkspace(arena, sb.root);

    var repos: std.array_hash_map.String([]const u8) = .empty;
    try repos.put(arena, "good", "https://holt-test.invalid/acme/good");
    try repos.put(arena, "broken", "not a url");
    try testutil.writeMarker(arena, try ws.projectsRoot(arena), "acme", "proj", repos, .empty);

    const got = try testutil.runCmd(arena, command.run, ws, &.{"proj"});
    try testing.expectEqual(@as(u8, 0), got.code);
    try testing.expect(std.mem.find(u8, got.out, "unusable marker value") != null);
    try testing.expect(std.mem.find(u8, got.out, "good:") != null);
}

test "run: --json marks an unusable member and keeps the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sb = try testutil.Sandbox.init(testing.allocator);
    defer sb.deinit();
    const ws = try testutil.testWorkspace(arena, sb.root);

    var repos: std.array_hash_map.String([]const u8) = .empty;
    try repos.put(arena, "good", "https://holt-test.invalid/acme/good");
    try repos.put(arena, "broken", "not a url");
    try testutil.writeMarker(arena, try ws.projectsRoot(arena), "acme", "proj", repos, .empty);

    const got = try testutil.runCmd(arena, command.run, ws, &.{ "proj", "--json" });
    try testing.expectEqual(@as(u8, 0), got.code);
    try testing.expect(std.mem.find(u8, got.out, "unusable") != null);
    try testing.expect(std.mem.find(u8, got.out, "good") != null);
}

test "run: each member repo lists its kept paths with their state, and --json adds them as kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sb = try testutil.Sandbox.init(testing.allocator);
    defer sb.deinit();
    var bed = try kept_hooks.TestBed.init(arena, &sb, "");
    defer bed.deinit();
    try bed.createStore();
    const c = try bed.clone("holt-test.invalid/acme/widget");
    try bed.write(c, ".superpowers/plan.md", "plan");
    try bed.write(c, "notes.txt", "notes");
    try bed.keep(c, ".superpowers");
    try bed.keep(c, "notes.txt");
    try bed.remove(c, "notes.txt");
    const gone = try bed.clone("holt-test.invalid/acme/gone");
    try bed.write(gone, "a.txt", "a");
    try bed.keep(gone, "a.txt");
    try std.Io.Dir.cwd().deleteTree(fsutil.io(), gone);
    var repos: std.array_hash_map.String([]const u8) = .empty;
    try repos.put(arena, "widget", "https://holt-test.invalid/acme/widget");
    try repos.put(arena, "gone", "https://holt-test.invalid/acme/gone");
    try testutil.writeMarker(arena, try bed.ws.projectsRoot(arena), "acme", "proj", repos, .empty);
    const before = try kept_hooks.snapshot(arena, c, try std.Io.Dir.path.join(arena, &.{ c, ".git" }));

    const got = try testutil.runCmd(arena, command.run, bed.ws, &.{"proj"});
    try testing.expectEqual(@as(u8, 0), got.code);
    try testing.expect(std.mem.find(u8, got.out, "    kept: .superpowers (dir) [linked]\n    kept: notes.txt (file) [not linked]\n") != null);
    try testing.expect(std.mem.find(u8, got.out, "    kept: a.txt (file) [not cloned]\n") != null);
    try testing.expectEqualStrings(before, try kept_hooks.snapshot(arena, c, try std.Io.Dir.path.join(arena, &.{ c, ".git" })));

    const js = try testutil.runCmd(arena, command.run, bed.ws, &.{ "proj", "--json" });
    try testing.expectEqual(@as(u8, 0), js.code);
    const Kept = struct { rel: []const u8, kind: []const u8, state: []const u8 };
    const Repo = struct { name: []const u8, identity: []const u8, clone_path: []const u8, state: []const u8, kept: []Kept };
    const Obj = struct { org: []const u8, name: []const u8, content_path: []const u8, hub_path: []const u8, repos: []Repo };
    const parsed = try json.parseInto(Obj, arena, js.out, .{});
    for (parsed.repos) |r| {
        if (std.mem.eql(u8, r.name, "widget")) {
            try testing.expectEqual(@as(usize, 2), r.kept.len);
            try testing.expectEqualStrings(".superpowers", r.kept[0].rel);
            try testing.expectEqualStrings("dir", r.kept[0].kind);
            try testing.expectEqualStrings("linked", r.kept[0].state);
            try testing.expectEqualStrings("not_linked", r.kept[1].state);
        } else {
            try testing.expectEqual(@as(usize, 1), r.kept.len);
            try testing.expectEqualStrings("not_cloned", r.kept[0].state);
        }
    }
}

test "run: a kept path held as a copy is copy once synced, and copy not synced while its copy differs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sb = try testutil.Sandbox.init(testing.allocator);
    defer sb.deinit();
    var bed = try kept_hooks.TestBed.init(arena, &sb, "");
    defer bed.deinit();
    try bed.createStore();
    const c = try bed.clone("holt-test.invalid/acme/widget");
    try bed.write(c, ".superpowers/plan.md", "plan");
    try bed.keep(c, ".superpowers");
    var repos: std.array_hash_map.String([]const u8) = .empty;
    try repos.put(arena, "widget", "https://holt-test.invalid/acme/widget");
    try testutil.writeMarker(arena, try bed.ws.projectsRoot(arena), "acme", "proj", repos, .empty);
    bed.ws.cfg.kept_form = .copy;

    const before = try testutil.runCmd(arena, command.run, bed.ws, &.{"proj"});
    try testing.expect(std.mem.find(u8, before.out, "    kept: .superpowers (dir) [copy not synced]\n") != null);
    _ = try testutil.runCmd(arena, @import("sync.zig").command.run, bed.ws, &.{});
    const synced = try testutil.runCmd(arena, command.run, bed.ws, &.{"proj"});
    try testing.expect(std.mem.find(u8, synced.out, "    kept: .superpowers (dir) [copy]\n") != null);

    try bed.write(c, ".superpowers/plan.md", "edited");
    const js = try testutil.runCmd(arena, command.run, bed.ws, &.{ "proj", "--json" });
    const Kept = struct { rel: []const u8, kind: []const u8, state: []const u8 };
    const Repo = struct { name: []const u8, identity: []const u8, clone_path: []const u8, state: []const u8, kept: []Kept };
    const Obj = struct { org: []const u8, name: []const u8, content_path: []const u8, hub_path: []const u8, repos: []Repo };
    const parsed = try json.parseInto(Obj, arena, js.out, .{});
    try testing.expectEqualStrings("copy_not_synced", parsed.repos[0].kept[0].state);
}

test "run: kept paths are shown while a kept-file writer holds the clone's and the key's locks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sb = try testutil.Sandbox.init(testing.allocator);
    defer sb.deinit();
    var bed = try kept_hooks.TestBed.init(arena, &sb, "");
    defer bed.deinit();
    try bed.createStore();
    const c = try bed.clone("holt-test.invalid/acme/widget");
    try bed.write(c, "notes.txt", "notes");
    try bed.keep(c, "notes.txt");
    var repos: std.array_hash_map.String([]const u8) = .empty;
    try repos.put(arena, "widget", "https://holt-test.invalid/acme/widget");
    try testutil.writeMarker(arena, try bed.ws.projectsRoot(arena), "acme", "proj", repos, .empty);
    const kept = @import("../kept.zig");
    const kc = try bed.kc();
    const cl = try kept.clone.inspect(arena, c, kc.code_root);
    const ctx_mod = @import("../kept/ctx.zig");
    ctx_mod.lock_nonblocking_for_test = true;
    defer ctx_mod.lock_nonblocking_for_test = false;
    const clone_lock = try kept.lockClone(kc, cl.common_dir);
    defer clone_lock.release();
    const key_lock = try kept.lockKey(kc, cl.key.?);
    defer key_lock.release();

    const got = try testutil.runCmd(arena, command.run, bed.ws, &.{"proj"});
    try testing.expectEqual(@as(u8, 0), got.code);
    try testing.expect(std.mem.find(u8, got.out, "    kept: notes.txt (file) [linked]\n") != null);
}
