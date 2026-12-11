//! Display width and wrapping for terminal text (UTF-8).
const std = @import("std");

/// Columns a codepoint takes: 2 for wide (CJK, emoji), 0 for combining marks, else 1.
pub fn cpWidth(cp: u21) u2 {
    if (cp >= 0x300 and cp <= 0x36f) return 0;
    if (cp == 0x200d or (cp >= 0xfe00 and cp <= 0xfe0f)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115f) or (cp >= 0x2e80 and cp <= 0xa4cf) or
        (cp >= 0xac00 and cp <= 0xd7a3) or (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe30 and cp <= 0xfe4f) or (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or (cp >= 0x1f300 and cp <= 0x1faff)) return 2;
    return 1;
}

/// Display width of a string.
pub fn width(s: []const u8) usize {
    var w: usize = 0;
    var it = Iter{ .s = s };
    while (it.next()) |cp| w += cpWidth(cp.cp);
    return w;
}

/// Byte length of the longest prefix of `s` that fits in `cols` columns.
pub fn fit(s: []const u8, cols: usize) usize {
    var w: usize = 0;
    var it = Iter{ .s = s };
    while (it.next()) |cp| {
        const cw = cpWidth(cp.cp);
        if (w + cw > cols) return cp.start;
        w += cw;
    }
    return s.len;
}

pub const Cp = struct { cp: u21, start: usize, len: usize };

/// UTF-8 iterator that never fails: an invalid byte is one codepoint U+FFFD.
pub const Iter = struct {
    s: []const u8,
    i: usize = 0,
    pub fn next(self: *Iter) ?Cp {
        if (self.i >= self.s.len) return null;
        const start = self.i;
        const n = std.unicode.utf8ByteSequenceLength(self.s[start]) catch 1;
        if (start + n > self.s.len) {
            self.i += 1;
            return .{ .cp = 0xfffd, .start = start, .len = 1 };
        }
        const cp = std.unicode.utf8Decode(self.s[start .. start + n]) catch {
            self.i += 1;
            return .{ .cp = 0xfffd, .start = start, .len = 1 };
        };
        self.i += n;
        return .{ .cp = cp, .start = start, .len = n };
    }
};

/// Split `s` (one logical line) into pieces at most `cols` wide, breaking at
/// a space when one is near the end. Pieces are slices of `s`.
pub fn wrap(gpa: std.mem.Allocator, s: []const u8, cols: usize, out: *std.ArrayList([]const u8)) !void {
    if (cols == 0) return;
    var rest = s;
    if (rest.len == 0) return out.append(gpa, rest);
    while (rest.len > 0) {
        var n = fit(rest, cols);
        if (n == 0) n = (std.unicode.utf8ByteSequenceLength(rest[0]) catch 1);
        if (n < rest.len) {
            // Prefer to break after a space in the last third of the piece.
            if (std.mem.lastIndexOfScalar(u8, rest[0..n], ' ')) |sp| {
                if (sp > 0 and sp + 1 >= n - n / 3) n = sp + 1;
            }
        }
        try out.append(gpa, std.mem.trimEnd(u8, rest[0..n], " "));
        rest = rest[n..];
    }
}

test "width" {
    try std.testing.expectEqual(@as(usize, 5), width("hello"));
    try std.testing.expectEqual(@as(usize, 3), width("a→b"));
    try std.testing.expectEqual(@as(usize, 4), width("日本"));
}

test "fit" {
    try std.testing.expectEqual(@as(usize, 3), fit("abcdef", 3));
    try std.testing.expectEqual(@as(usize, 3), fit("日本", 3)); // only one wide char fits
}

test "wrap breaks at spaces" {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try wrap(std.testing.allocator, "the quick brown fox jumps", 10, &out);
    try std.testing.expectEqualStrings("the quick", out.items[0]);
    try std.testing.expectEqualStrings("brown fox", out.items[1]);
    try std.testing.expectEqualStrings("jumps", out.items[2]);
}

test "wrap long word" {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try wrap(std.testing.allocator, "abcdefghij", 4, &out);
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqualStrings("ij", out.items[2]);
}
