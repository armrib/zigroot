//! Phase 37: classifying a dead symbol as test-support rather than dead.

const std = @import("std");
const t = std.testing;
const Project = @import("Project.zig");
const Roots = @import("Roots.zig");
const Resolver = @import("Resolver.zig");
const Reachability = @import("Reachability.zig");
const Report = @import("Report.zig");
const Scc = @import("Scc.zig");

fn writeFile(dir: std.fs.Dir, path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.makePath(d);
    var f = try dir.createFile(path, .{});
    defer f.close();
    try f.writeAll(contents);
}

test "a helper only a test block reaches is test_only, not dead" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(tmp.dir, "main.zig",
        \\const std = @import("std");
        \\
        \\pub fn main() void {
        \\    _ = shipped(1);
        \\}
        \\
        \\fn shipped(n: u32) u32 {
        \\    return n + 1;
        \\}
        \\
        \\fn fixture() u32 {
        \\    return seed();
        \\}
        \\
        \\fn seed() u32 {
        \\    return 7;
        \\}
        \\
        \\fn reachedByNothing() u32 {
        \\    return 9;
        \\}
        \\
        \\test "shipped adds one" {
        \\    try std.testing.expectEqual(@as(u32, 8), shipped(fixture()));
        \\}
        \\
    );

    const root_path = try tmp.dir.realpathAlloc(t.allocator, "main.zig");
    defer t.allocator.free(root_path);

    var project: Project = .init(t.allocator);
    defer project.deinit();
    _ = try project.addRoot(root_path);

    var roots = try Roots.build(t.allocator, &project, .analyze);
    defer roots.deinit(t.allocator);
    var cross_file = try Resolver.build(t.allocator, &project);
    defer cross_file.deinit(t.allocator);
    var reachability = try Reachability.build(t.allocator, &project, &roots, &cross_file);
    defer reachability.deinit(t.allocator);
    var dead = try reachability.deadSymbols(t.allocator, &project);
    defer dead.deinit(t.allocator);
    var scc = try Scc.build(t.allocator, &project, &cross_file);
    defer scc.deinit(t.allocator);

    var test_roots = try Roots.buildTestBlockRoots(t.allocator, &project);
    defer test_roots.deinit(t.allocator);
    try test_roots.roots.appendSlice(t.allocator, roots.roots.items);
    var test_reachable = try Reachability.build(t.allocator, &project, &test_roots, &cross_file);
    defer test_reachable.deinit(t.allocator);

    var findings = try Report.collect(t.allocator, &project, dead.items, &scc, "", &test_reachable);
    defer Report.deinit(&findings, t.allocator);

    // `fixture` is named by the test block; `seed` only by `fixture`, so the
    // classification has to follow the chain, not just the direct reference.
    try t.expectEqual(Report.Class.test_only, classOf(findings.items, "fixture").?);
    try t.expectEqual(Report.Class.test_only, classOf(findings.items, "seed").?);
    try t.expectEqual(Report.Class.dead, classOf(findings.items, "reachedByNothing").?);
    try t.expectEqual(@as(?Report.Class, null), classOf(findings.items, "shipped"));
}

fn classOf(findings: []const Report.Finding, name: []const u8) ?Report.Class {
    for (findings) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.class;
    }
    return null;
}

test "a helper only a test-only file reaches is test_only, not dead" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(tmp.dir, "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const exe = b.addExecutable(.{
        \\        .name = "app",
        \\        .root_module = b.createModule(.{ .root_source_file = b.path("main.zig") }),
        \\    });
        \\    b.installArtifact(exe);
        \\}
        \\
    );
    try writeFile(tmp.dir, "main.zig",
        \\const support = @import("support.zig");
        \\
        \\pub fn main() void {
        \\    support.shipped();
        \\}
        \\
        \\test {
        \\    _ = @import("helper_test.zig");
        \\}
        \\
    );
    try writeFile(tmp.dir, "support.zig",
        \\pub fn shipped() void {}
        \\pub fn fixtureOnly() void {}
        \\pub fn reachedByNothing() void {}
        \\
    );
    try writeFile(tmp.dir, "helper_test.zig",
        \\const support = @import("support.zig");
        \\test "fixture" {
        \\    support.fixtureOnly();
        \\}
        \\
    );

    const build_zig_path = try tmp.dir.realpathAlloc(t.allocator, "build.zig");
    defer t.allocator.free(build_zig_path);

    var project: Project = .init(t.allocator);
    defer project.deinit();
    try project.loadBuildGraph(build_zig_path);

    var roots = try Roots.build(t.allocator, &project, .analyze);
    defer roots.deinit(t.allocator);
    var cross_file = try Resolver.build(t.allocator, &project);
    defer cross_file.deinit(t.allocator);
    var reachability = try Reachability.build(t.allocator, &project, &roots, &cross_file);
    defer reachability.deinit(t.allocator);
    var dead = try reachability.deadSymbols(t.allocator, &project);
    defer dead.deinit(t.allocator);
    var scc = try Scc.build(t.allocator, &project, &cross_file);
    defer scc.deinit(t.allocator);

    var test_roots = try Roots.buildTestBlockRoots(t.allocator, &project);
    defer test_roots.deinit(t.allocator);
    try test_roots.roots.appendSlice(t.allocator, roots.roots.items);
    var test_reachable = try Reachability.build(t.allocator, &project, &test_roots, &cross_file);
    defer test_reachable.deinit(t.allocator);

    var findings = try Report.collect(t.allocator, &project, dead.items, &scc, "", &test_reachable);
    defer Report.deinit(&findings, t.allocator);

    try t.expectEqual(Report.Class.test_only, classOf(findings.items, "fixtureOnly").?);
    try t.expectEqual(Report.Class.dead, classOf(findings.items, "reachedByNothing").?);
    try t.expectEqual(@as(?Report.Class, null), classOf(findings.items, "shipped"));
}

test "a type handed to an anytype parameter is reached, at possible confidence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(tmp.dir, "main.zig",
        \\const FdWriter = struct {
        \\    fd: u32,
        \\    fn write(self: FdWriter, n: u32) u32 {
        \\        return self.fd + n;
        \\    }
        \\};
        \\
        \\fn writeFull(writer: anytype, n: u32) u32 {
        \\    return writer.write(n);
        \\}
        \\
        \\pub fn main() void {
        \\    _ = writeFull(FdWriter{ .fd = 1 }, 2);
        \\}
        \\
        \\fn reachedByNothing() void {}
        \\
    );

    const root_path = try tmp.dir.realpathAlloc(t.allocator, "main.zig");
    defer t.allocator.free(root_path);

    var project: Project = .init(t.allocator);
    defer project.deinit();
    _ = try project.addRoot(root_path);

    var roots = try Roots.build(t.allocator, &project, .analyze);
    defer roots.deinit(t.allocator);
    var cross_file = try Resolver.build(t.allocator, &project);
    defer cross_file.deinit(t.allocator);
    var reachability = try Reachability.build(t.allocator, &project, &roots, &cross_file);
    defer reachability.deinit(t.allocator);
    var dead = try reachability.deadSymbols(t.allocator, &project);
    defer dead.deinit(t.allocator);
    var scc = try Scc.build(t.allocator, &project, &cross_file);
    defer scc.deinit(t.allocator);

    var test_roots = try Roots.buildTestBlockRoots(t.allocator, &project);
    defer test_roots.deinit(t.allocator);
    try test_roots.roots.appendSlice(t.allocator, roots.roots.items);
    var test_reachable = try Reachability.build(t.allocator, &project, &test_roots, &cross_file);
    defer test_reachable.deinit(t.allocator);

    var findings = try Report.collect(t.allocator, &project, dead.items, &scc, "", &test_reachable);
    defer Report.deinit(&findings, t.allocator);

    // The callee is a project function, so its body says exactly which member
    // it picks off the parameter: `write` is reached outright, not guessed at.
    try t.expectEqual(@as(?Report.Class, null), classOf(findings.items, "write"));
    try t.expectEqual(Report.Class.dead, classOf(findings.items, "reachedByNothing").?);
}

test "a type handed to an unanalyzed module is reached, at possible confidence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(tmp.dir, "main.zig",
        \\const std = @import("std");
        \\
        \\const KeyContext = struct {
        \\    pub fn hash(self: KeyContext, key: u32) u64 {
        \\        _ = self;
        \\        return key;
        \\    }
        \\};
        \\
        \\pub fn main() void {
        \\    _ = std.HashMap(u32, u32, KeyContext, 80);
        \\}
        \\
        \\fn reachedByNothing() void {}
        \\
    );

    const root_path = try tmp.dir.realpathAlloc(t.allocator, "main.zig");
    defer t.allocator.free(root_path);

    var project: Project = .init(t.allocator);
    defer project.deinit();
    _ = try project.addRoot(root_path);

    var roots = try Roots.build(t.allocator, &project, .analyze);
    defer roots.deinit(t.allocator);
    var cross_file = try Resolver.build(t.allocator, &project);
    defer cross_file.deinit(t.allocator);
    var reachability = try Reachability.build(t.allocator, &project, &roots, &cross_file);
    defer reachability.deinit(t.allocator);
    var dead = try reachability.deadSymbols(t.allocator, &project);
    defer dead.deinit(t.allocator);
    var scc = try Scc.build(t.allocator, &project, &cross_file);
    defer scc.deinit(t.allocator);

    var test_roots = try Roots.buildTestBlockRoots(t.allocator, &project);
    defer test_roots.deinit(t.allocator);
    try test_roots.roots.appendSlice(t.allocator, roots.roots.items);
    var test_reachable = try Reachability.build(t.allocator, &project, &test_roots, &cross_file);
    defer test_reachable.deinit(t.allocator);

    var findings = try Report.collect(t.allocator, &project, dead.items, &scc, "", &test_reachable);
    defer Report.deinit(&findings, t.allocator);

    // Nothing here can say which member `std` picks, so the whole export set
    // stays uncertain rather than dead.
    try t.expectEqual(Report.Class.possible, classOf(findings.items, "hash").?);
    try t.expectEqual(Report.Class.dead, classOf(findings.items, "reachedByNothing").?);
}

test "a type handed to an unanalyzed module is reviewed by a tag, and a tag on a live declaration is stale" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(tmp.dir, "main.zig",
        \\const std = @import("std");
        \\
        \\const KeyContext = struct {
        \\    // ZIGROOT:D1 ignore std.HashMap calls it through the context type
        \\    pub fn hash(self: KeyContext, key: u32) u64 {
        \\        _ = self;
        \\        return key;
        \\    }
        \\};
        \\
        \\pub fn main() void {
        \\    _ = std.HashMap(u32, u32, KeyContext, 80);
        \\    live();
        \\}
        \\
        \\fn reachedByNothing() void {}
        \\// ZIGROOT:D1 ignore stale: main is live
        \\pub fn live() void {}
        \\
    );

    const root_path = try tmp.dir.realpathAlloc(t.allocator, "main.zig");
    defer t.allocator.free(root_path);

    var project: Project = .init(t.allocator);
    defer project.deinit();
    _ = try project.addRoot(root_path);

    var roots = try Roots.build(t.allocator, &project, .analyze);
    defer roots.deinit(t.allocator);
    var cross_file = try Resolver.build(t.allocator, &project);
    defer cross_file.deinit(t.allocator);
    var reachability = try Reachability.build(t.allocator, &project, &roots, &cross_file);
    defer reachability.deinit(t.allocator);
    var dead = try reachability.deadSymbols(t.allocator, &project);
    defer dead.deinit(t.allocator);
    var scc = try Scc.build(t.allocator, &project, &cross_file);
    defer scc.deinit(t.allocator);

    var test_roots = try Roots.buildTestBlockRoots(t.allocator, &project);
    defer test_roots.deinit(t.allocator);
    try test_roots.roots.appendSlice(t.allocator, roots.roots.items);
    var test_reachable = try Reachability.build(t.allocator, &project, &test_roots, &cross_file);
    defer test_reachable.deinit(t.allocator);

    var findings = try Report.collect(t.allocator, &project, dead.items, &scc, "", &test_reachable);
    defer Report.deinit(&findings, t.allocator);

    try t.expectEqual(@as(?bool, true), taggedOf(findings.items, "hash"));
    try t.expectEqual(@as(?bool, false), taggedOf(findings.items, "reachedByNothing"));

    var problems = try Report.tagProblems(t.allocator, &project, findings.items);
    defer problems.deinit(t.allocator);
    try t.expectEqual(@as(usize, 1), problems.items.len);
    try t.expect(!problems.items[0].invalid);
}

test "what a test block reaches through a call-typed variable is test_only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(tmp.dir, "main.zig",
        \\const pool = @import("pool.zig");
        \\
        \\pub fn main() void {
        \\    var p = pool.StringPool.init();
        \\    p.shipped();
        \\}
        \\
        \\test "unmint" {
        \\    var p = pool.StringPool.init();
        \\    p.unmintFrom(1);
        \\}
        \\
    );
    try writeFile(tmp.dir, "pool.zig",
        \\pub const StringPool = struct {
        \\    n: u32 = 0,
        \\    pub fn init() StringPool {
        \\        return .{};
        \\    }
        \\    pub fn shipped(self: *StringPool) void {
        \\        self.n = 1;
        \\    }
        \\    pub fn unmintFrom(self: *StringPool, id: u32) void {
        \\        self.n = id;
        \\    }
        \\    pub fn reachedByNothing(self: *StringPool) void {
        \\        self.n = 0;
        \\    }
        \\};
        \\
    );

    const root_path = try tmp.dir.realpathAlloc(t.allocator, "main.zig");
    defer t.allocator.free(root_path);

    var project: Project = .init(t.allocator);
    defer project.deinit();
    _ = try project.addRoot(root_path);

    var roots = try Roots.build(t.allocator, &project, .analyze);
    defer roots.deinit(t.allocator);
    var cross_file = try Resolver.build(t.allocator, &project);
    defer cross_file.deinit(t.allocator);
    var reachability = try Reachability.build(t.allocator, &project, &roots, &cross_file);
    defer reachability.deinit(t.allocator);
    var dead = try reachability.deadSymbols(t.allocator, &project);
    defer dead.deinit(t.allocator);
    var scc = try Scc.build(t.allocator, &project, &cross_file);
    defer scc.deinit(t.allocator);

    var test_roots = try Roots.buildTestBlockRoots(t.allocator, &project);
    defer test_roots.deinit(t.allocator);
    try test_roots.roots.appendSlice(t.allocator, roots.roots.items);
    var test_reachable = try Reachability.build(t.allocator, &project, &test_roots, &cross_file);
    defer test_reachable.deinit(t.allocator);

    var findings = try Report.collect(t.allocator, &project, dead.items, &scc, "", &test_reachable);
    defer Report.deinit(&findings, t.allocator);

    // `p`'s type is only known from `init`'s return, so the chain has to
    // cross the `@import` before `unmintFrom` is reachable at all.
    try t.expectEqual(Report.Class.test_only, classOf(findings.items, "unmintFrom").?);
    try t.expectEqual(Report.Class.dead, classOf(findings.items, "reachedByNothing").?);
    try t.expectEqual(@as(?Report.Class, null), classOf(findings.items, "shipped"));
}

test "a ZIGROOT:D1 tag suppresses a dead declaration; a tag on live code is stale" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(tmp.dir, "main.zig",
        \\pub fn main() void {
        \\    _ = live();
        \\    _ = live2();
        \\}
        \\fn live() u32 {
        \\    return 1;
        \\}
        \\// ZIGROOT:D1 ignore reached through a generated table
        \\fn tagged_dead() u32 {
        \\    return 2;
        \\}
        \\fn untagged_dead() u32 {
        \\    return 3;
        \\}
        \\// ZIGROOT:D1 ignore stale: live2 is called from main
        \\fn live2() u32 {
        \\    return 4;
        \\}
        \\
    );

    const root_path = try tmp.dir.realpathAlloc(t.allocator, "main.zig");
    defer t.allocator.free(root_path);

    var project: Project = .init(t.allocator);
    defer project.deinit();
    _ = try project.addRoot(root_path);

    var roots = try Roots.build(t.allocator, &project, .analyze);
    defer roots.deinit(t.allocator);
    var cross_file = try Resolver.build(t.allocator, &project);
    defer cross_file.deinit(t.allocator);
    var reachability = try Reachability.build(t.allocator, &project, &roots, &cross_file);
    defer reachability.deinit(t.allocator);
    var dead = try reachability.deadSymbols(t.allocator, &project);
    defer dead.deinit(t.allocator);
    var scc = try Scc.build(t.allocator, &project, &cross_file);
    defer scc.deinit(t.allocator);
    var test_roots = try Roots.buildTestBlockRoots(t.allocator, &project);
    defer test_roots.deinit(t.allocator);
    try test_roots.roots.appendSlice(t.allocator, roots.roots.items);
    var test_reachable = try Reachability.build(t.allocator, &project, &test_roots, &cross_file);
    defer test_reachable.deinit(t.allocator);

    var findings = try Report.collect(t.allocator, &project, dead.items, &scc, "", &test_reachable);
    defer Report.deinit(&findings, t.allocator);

    try t.expectEqual(@as(?bool, true), taggedOf(findings.items, "tagged_dead"));
    try t.expectEqual(@as(?bool, false), taggedOf(findings.items, "untagged_dead"));
    try t.expectEqual(@as(?bool, null), taggedOf(findings.items, "live2"));

    var problems = try Report.tagProblems(t.allocator, &project, findings.items);
    defer problems.deinit(t.allocator);
    try t.expectEqual(@as(usize, 1), problems.items.len);
    try t.expectEqual(@as(u32, 15), problems.items[0].line);
    try t.expect(!problems.items[0].invalid);
}

fn taggedOf(findings: []const Report.Finding, name: []const u8) ?bool {
    for (findings) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.tagged;
    }
    return null;
}

