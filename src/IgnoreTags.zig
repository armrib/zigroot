//! `// ZIGROOT:D1 ignore <reason>`: a reviewed dead declaration. The tag is a
//! standalone line directly above the declaration; `///` doc lines may sit
//! between them. Dead and possibly dead findings take a tag; a possibly dead
//! one is a declaration the reviewer knows is reached through an edge the scan
//! cannot pin down. A tag whose target is neither is stale, and a `// ZIGROOT:` line that does not parse is
//! invalid. Pure text: the project-level check lives in `Report.tagProblems`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const prefix = "// ZIGROOT:";
const head = "D1 ignore ";

pub const Attachment = enum { none, tagged, invalid };

/// One tag line, with the line it attaches to (0 when nothing follows it).
pub const Tag = struct { line: u32, target: u32, valid: bool };

/// `trimmed` is one source line with its surrounding blanks removed.
pub fn isTagLine(trimmed: []const u8) bool {
    return std.mem.startsWith(u8, trimmed, prefix);
}

/// `trimmed` must be a tag line; valid means `D1 ignore` and a non-blank reason.
pub fn valid(trimmed: []const u8) bool {
    const body = trimmed[prefix.len..];
    if (!std.mem.startsWith(u8, body, head)) return false;
    return std.mem.trim(u8, body[head.len..], " \t\r").len > 0;
}

/// What the nearest non-doc line above `decl_line` (1-based) says about it.
pub fn attachedTo(source: []const u8, decl_line: u32) Attachment {
    var state: Attachment = .none;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: u32 = 0;
    while (lines.next()) |raw| {
        number += 1;
        if (number >= decl_line) break;
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "///")) continue;
        state = if (!isTagLine(trimmed)) .none else if (valid(trimmed)) .tagged else .invalid;
    }
    return state;
}

/// Every tag line of `source`, in order. Caller frees the slice.
pub fn scan(gpa: Allocator, source: []const u8) ![]Tag {
    var tags: std.ArrayListUnmanaged(Tag) = .empty;
    errdefer tags.deinit(gpa);
    var pending: ?Tag = null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: u32 = 0;
    while (lines.next()) |raw| {
        number += 1;
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "///")) continue;
        if (pending) |tag| {
            try tags.append(gpa, .{ .line = tag.line, .target = number, .valid = tag.valid });
            pending = null;
        }
        if (isTagLine(trimmed)) pending = .{ .line = number, .target = 0, .valid = valid(trimmed) };
    }
    if (pending) |tag| try tags.append(gpa, tag);
    return tags.toOwnedSlice(gpa);
}

test "a valid tag needs D1, ignore and a reason" {
    try std.testing.expect(valid("// ZIGROOT:D1 ignore reached through a table"));
    try std.testing.expect(!valid("// ZIGROOT:D1 ignore"));
    try std.testing.expect(!valid("// ZIGROOT:D1 ignore   "));
    try std.testing.expect(!valid("// ZIGROOT:D2 ignore reason"));
    try std.testing.expect(!valid("// ZIGROOT:D1 skip reason"));
}

test "attachedTo skips doc lines and stops at any other line" {
    const source = "// ZIGROOT:D1 ignore reason\n/// doc\nfn a() void {}\nconst x = 0;\n// ZIGROOT:D1 ignore reason\n\nfn b() void {}\n";
    try std.testing.expectEqual(Attachment.tagged, attachedTo(source, 3));
    try std.testing.expectEqual(Attachment.none, attachedTo(source, 4));
    try std.testing.expectEqual(Attachment.none, attachedTo(source, 7));
    try std.testing.expectEqual(Attachment.none, attachedTo(source, 1));
}

test "attachedTo reports a malformed tag as invalid" {
    const source = "// ZIGROOT:D1 ignore\nfn a() void {}\n";
    try std.testing.expectEqual(Attachment.invalid, attachedTo(source, 2));
}

test "scan pairs each tag with the next non-doc line" {
    const gpa = std.testing.allocator;
    const source = "// ZIGROOT:D1 ignore reason\n/// doc\nfn a() void {}\n// ZIGROOT:D1 ignore\nfn b() void {}\n// ZIGROOT:D1 ignore tail";
    const tags = try scan(gpa, source);
    defer gpa.free(tags);
    try std.testing.expectEqual(@as(usize, 3), tags.len);
    try std.testing.expectEqual(Tag{ .line = 1, .target = 3, .valid = true }, tags[0]);
    try std.testing.expectEqual(Tag{ .line = 4, .target = 5, .valid = false }, tags[1]);
    try std.testing.expectEqual(Tag{ .line = 6, .target = 0, .valid = true }, tags[2]);
}
