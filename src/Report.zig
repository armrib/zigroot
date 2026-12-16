//! Turns `Reachability.deadSymbols` + `Scc` into printable findings:
//! one per dead declaration, or one per dead *cycle* (a strongly
//! connected component of mutually-referencing dead declarations, which
//! is a single thing to delete), each located at `path:line:column` with
//! `path` relative to the project root.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Semantic = @import("semantic/Semantic.zig");

const FileId = @import("FileId.zig").FileId;
const IgnoreTags = @import("IgnoreTags.zig");
const Project = @import("Project.zig");
const Reachability = @import("Reachability.zig");
const Scc = @import("Scc.zig");
const SymbolId = @import("SymbolId.zig").SymbolId;

/// What a finding means, and whether it should fail a build.
///
/// - `.dead`: nothing reaches it. A real finding.
/// - `.possible`: only reached through an `.unknown` edge from live code —
///   a runtime-named `@field(...)`, or a type handed to an `anytype`
///   parameter or an external generic — so not certainly dead.
/// - `.test_only`: unreachable from production roots, but reached from a
///   `test { ... }` block (Phase 37). Test-support code, reported the way a
///   test-only *file* already is rather than treated as dead.
pub const Class = enum { dead, possible, test_only };

pub const Finding = struct {
    id: SymbolId,
    /// Relative to the `base_dir` passed to `collect`. Owned.
    path: []const u8,
    /// 1-based, of the declaration's name token (or the declaration node
    /// when it has none).
    line: u32,
    column: u32,
    /// `fn`, `const`, `var`, `struct`, `enum`, `union`, `error set`.
    kind: []const u8,
    name: []const u8,
    /// Dead descendants folded into this finding — see
    /// `Reachability.deadSymbols`.
    nested: usize,
    /// Which of the three findings this is — see `Class`.
    class: Class,
    /// Every member of the dead cycle this finding stands for, `id`
    /// included; empty for a plain declaration. Borrows `Scc`.
    cycle: []const SymbolId,
    /// A dead or possibly dead declaration carrying a `// ZIGROOT:D1 ignore` tag: reviewed,
    /// so it is not printed or counted. See `IgnoreTags`.
    tagged: bool = false,

    fn lessThan(_: void, a: Finding, b: Finding) bool {
        switch (std.mem.order(u8, a.path, b.path)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        if (a.line != b.line) return a.line < b.line;
        return a.column < b.column;
    }
};

pub const Location = struct { line: u32, column: u32 };

/// Where `id` is declared: its name token if ZLint recorded one, else the
/// start of its declaration node.
pub fn locate(project: *const Project, id: SymbolId) Location {
    const f = project.file(id.file);
    const sym = f.semantic.symbols.get(id.local);
    const span = if (sym.token.unwrap()) |tok| f.semantic.tokenSpan(@intFromEnum(tok)) else f.semantic.nodeSpan(sym.decl);
    const loc = Semantic.Location.fromSpan(f.source, span);
    return .{ .line = loc.line, .column = loc.column };
}

pub fn kindOf(sym: *const Semantic.Symbol) []const u8 {
    if (sym.flags.s_fn) return "fn";
    if (sym.flags.s_struct) return "struct";
    if (sym.flags.s_enum) return "enum";
    if (sym.flags.s_union) return "union";
    if (sym.flags.s_error) return "error set";
    if (sym.flags.s_variable and !sym.flags.s_const) return "var";
    return "const";
}

/// Every dead declaration as a `Finding`, a dead cycle collapsed into one
/// (anchored on whichever member `deadSymbols` listed first), sorted by
/// path, then line, then column. `base_dir` is what paths are made
/// relative to — the directory holding `build.zig`. Caller owns the list
/// (free with `deinit`).
pub fn collect(
    gpa: Allocator,
    project: *const Project,
    dead: []const Reachability.Dead,
    scc: *const Scc,
    base_dir: []const u8,
    test_reachable: *const Reachability,
) !std.ArrayListUnmanaged(Finding) {
    var findings: std.ArrayListUnmanaged(Finding) = .empty;
    errdefer deinit(&findings, gpa);

    var reported_cycles: std.AutoHashMapUnmanaged(Scc.ComponentId, void) = .empty;
    defer reported_cycles.deinit(gpa);

    for (dead) |d| {
        const sym = project.symbol(d.id);
        if (sym.name.len == 0) continue;
        // Phase 38: a test-only file's own declarations are test code, not
        // findings — the same standing a `test { ... }` block already has.
        if (project.file(d.id.file).test_only) continue;

        var cycle: []const SymbolId = &.{};
        if (scc.componentOf(d.id)) |component| {
            if (scc.isCyclic(component)) {
                if (reported_cycles.contains(component)) continue;
                try reported_cycles.put(gpa, component, {});
                cycle = scc.members(component);
            }
        }

        const abs = project.file(d.id.file).path;
        const rel = std.fs.path.relative(gpa, base_dir, abs) catch try gpa.dupe(u8, abs);
        errdefer gpa.free(rel);
        const loc = locate(project, d.id);
        const class = classify(d, test_reachable);
        const tagged = class != .test_only and IgnoreTags.attachedTo(project.file(d.id.file).source, loc.line) == .tagged;
        try findings.append(gpa, .{
            .id = d.id,
            .path = rel,
            .line = loc.line,
            .column = loc.column,
            .kind = kindOf(&sym),
            .name = sym.name,
            .nested = d.nested,
            .class = class,
            .cycle = cycle,
            .tagged = tagged,
        });
    }

    std.mem.sort(Finding, findings.items, {}, Finding.lessThan);
    return findings;
}

/// A `.possible` finding stays `.possible` even when a test reaches it:
/// what makes it uncertain is the `@field(...)` edge, not who walked there.
fn classify(d: Reachability.Dead, test_reachable: *const Reachability) Class {
    if (d.possible) return .possible;
    if (test_reachable.isReachable(d.id)) return .test_only;
    return .dead;
}

pub fn deinit(findings: *std.ArrayListUnmanaged(Finding), gpa: Allocator) void {
    for (findings.items) |f| gpa.free(f.path);
    findings.deinit(gpa);
}

/// Prints `finding` as `line:column: kind name`, without the path — for
/// grouping consecutive findings under one file header via `printGrouped`.
pub fn printLine(project: *const Project, finding: Finding) void {
    std.debug.print("    {d}:{d}: {s} {s}", .{ finding.line, finding.column, finding.kind, finding.name });
    printSuffix(project, finding);
    std.debug.print("\n", .{});
}

fn printSuffix(project: *const Project, finding: Finding) void {
    if (finding.nested > 0) std.debug.print(" (+{d} nested)", .{finding.nested});
    if (finding.cycle.len > 0) {
        std.debug.print(" (cycle of {d}:", .{finding.cycle.len});
        var first = true;
        for (finding.cycle) |member| {
            const name = project.symbol(member).name;
            if (name.len == 0) continue;
            std.debug.print("{s} {s}", .{ if (first) "" else ",", name });
            first = false;
        }
        std.debug.print(")", .{});
    }
}

/// Prints `findings` grouped under one `  path` header per distinct file,
/// each followed by its `line:column: kind name` entries. `findings` must
/// already be sorted by path (as `collect` returns them); entries of a class
/// other than `want` are skipped, since each class gets its own section.
pub fn printGrouped(project: *const Project, findings: []const Finding, want: Class) void {
    var current_path: ?[]const u8 = null;
    for (findings) |f| {
        if (f.class != want or f.tagged) continue;
        if (current_path == null or !std.mem.eql(u8, current_path.?, f.path)) {
            std.debug.print("\n  {s}\n", .{f.path});
            current_path = f.path;
        }
        printLine(project, f);
    }
}

/// A ZIGROOT tag that suppresses nothing: `invalid` when it does not parse,
/// otherwise its target is neither dead nor possibly dead (stale).
pub const TagProblem = struct { file: FileId, line: u32, invalid: bool };

/// Every tag in the project that does not suppress a dead or possibly dead finding. Each
/// loaded file is scanned, test-only files included, since a tag there is
/// as inert as one anywhere else. `findings` are the full list from `collect`.
pub fn tagProblems(gpa: Allocator, project: *const Project, findings: []const Finding) !std.ArrayListUnmanaged(TagProblem) {
    var problems: std.ArrayListUnmanaged(TagProblem) = .empty;
    errdefer problems.deinit(gpa);
    for (project.files.items, 0..) |file, index| {
        if (std.mem.indexOf(u8, file.source, IgnoreTags.prefix) == null) continue;
        const id = FileId.fromIndex(index);
        const tags = try IgnoreTags.scan(gpa, file.source);
        defer gpa.free(tags);
        for (tags) |tag| {
            if (!tag.valid) {
                try problems.append(gpa, .{ .file = id, .line = tag.line, .invalid = true });
            } else if (!hasFindingAt(findings, id, tag.target)) {
                try problems.append(gpa, .{ .file = id, .line = tag.line, .invalid = false });
            }
        }
    }
    return problems;
}

fn hasFindingAt(findings: []const Finding, file: FileId, line: u32) bool {
    for (findings) |f| {
        if (f.class != .test_only and f.id.file == file and f.line == line) return true;
    }
    return false;
}
