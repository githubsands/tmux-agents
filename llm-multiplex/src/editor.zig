//! The input box: a multi-line text buffer with a cursor, wrapped to a width.
const std = @import("std");
const text = @import("text.zig");

pub const Row = struct { start: usize, end: usize };

pub const Editor = struct {
    buf: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    /// Column the cursor wants when moving up and down.
    goal_col: ?usize = null,

    pub fn deinit(self: *Editor, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
    }

    pub fn items(self: *const Editor) []const u8 {
        return self.buf.items;
    }

    pub fn clear(self: *Editor) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
        self.goal_col = null;
    }

    pub fn set(self: *Editor, gpa: std.mem.Allocator, s: []const u8) !void {
        self.clear();
        try self.buf.appendSlice(gpa, s);
        self.cursor = s.len;
    }

    pub fn insert(self: *Editor, gpa: std.mem.Allocator, s: []const u8) !void {
        try self.buf.insertSlice(gpa, self.cursor, s);
        self.cursor += s.len;
        self.goal_col = null;
    }

    pub fn backspace(self: *Editor) void {
        if (self.cursor == 0) return;
        const start = prev(self.buf.items, self.cursor);
        self.remove(start, self.cursor);
        self.cursor = start;
    }

    pub fn delete(self: *Editor) void {
        if (self.cursor >= self.buf.items.len) return;
        self.remove(self.cursor, next(self.buf.items, self.cursor));
    }

    pub fn left(self: *Editor) void {
        self.cursor = prev(self.buf.items, self.cursor);
        self.goal_col = null;
    }

    pub fn right(self: *Editor) void {
        self.cursor = next(self.buf.items, self.cursor);
        self.goal_col = null;
    }

    pub fn home(self: *Editor) void {
        self.cursor = lineStart(self.buf.items, self.cursor);
        self.goal_col = null;
    }

    pub fn end(self: *Editor) void {
        self.cursor = lineEnd(self.buf.items, self.cursor);
        self.goal_col = null;
    }

    pub fn wordLeft(self: *Editor) void {
        const b = self.buf.items;
        var i = self.cursor;
        while (i > 0 and isSpace(b[i - 1])) i -= 1;
        while (i > 0 and !isSpace(b[i - 1])) i -= 1;
        self.cursor = i;
        self.goal_col = null;
    }

    pub fn wordRight(self: *Editor) void {
        const b = self.buf.items;
        var i = self.cursor;
        while (i < b.len and isSpace(b[i])) i += 1;
        while (i < b.len and !isSpace(b[i])) i += 1;
        self.cursor = i;
        self.goal_col = null;
    }

    /// Ctrl-W: delete the word before the cursor.
    pub fn deleteWord(self: *Editor) void {
        const at = self.cursor;
        self.wordLeft();
        self.remove(self.cursor, at);
    }

    /// Ctrl-U: delete to the start of the line.
    pub fn killToStart(self: *Editor) void {
        const start = lineStart(self.buf.items, self.cursor);
        self.remove(start, self.cursor);
        self.cursor = start;
    }

    /// Ctrl-K: delete to the end of the line.
    pub fn killToEnd(self: *Editor) void {
        self.remove(self.cursor, lineEnd(self.buf.items, self.cursor));
    }

    fn remove(self: *Editor, from: usize, to: usize) void {
        if (to <= from) return;
        self.buf.replaceRangeAssumeCapacity(from, to - from, &.{});
        self.goal_col = null;
    }

    /// Visual rows of the text wrapped to `cols`, and the cursor's row and column.
    pub fn layout(self: *const Editor, gpa: std.mem.Allocator, cols: usize, rows: *std.ArrayList(Row)) !struct { row: usize, col: usize } {
        rows.clearRetainingCapacity();
        const b = self.buf.items;
        var line_start: usize = 0;
        while (true) {
            const line_end = std.mem.indexOfScalarPos(u8, b, line_start, '\n') orelse b.len;
            var s = line_start;
            while (true) {
                const n = text.fit(b[s..line_end], @max(cols, 1));
                const e = if (n == 0 and s < line_end) next(b, s) else s + n;
                try rows.append(gpa, .{ .start = s, .end = e });
                s = e;
                if (s >= line_end) break;
            }
            if (line_end >= b.len) break;
            line_start = line_end + 1;
        }
        // Find the cursor: in the row that contains it; at a wrap point it
        // belongs to the next row, at a line end to that line's last row.
        var crow: usize = 0;
        for (rows.items, 0..) |r, i| {
            if (self.cursor >= r.start and self.cursor <= r.end) {
                crow = i;
                const more_wrapped = i + 1 < rows.items.len and rows.items[i + 1].start == r.end;
                if (self.cursor < r.end or !more_wrapped) break;
            }
        }
        const r = rows.items[crow];
        return .{ .row = crow, .col = text.width(b[r.start..self.cursor]) };
    }

    /// Move the cursor one visual row up (-1) or down (1). Returns false at the edge.
    pub fn vertical(self: *Editor, gpa: std.mem.Allocator, cols: usize, dir: i2) !bool {
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(gpa);
        const pos = try self.layout(gpa, cols, &rows);
        const target: isize = @as(isize, @intCast(pos.row)) + dir;
        if (target < 0 or target >= rows.items.len) return false;
        const goal = self.goal_col orelse pos.col;
        const r = rows.items[@intCast(target)];
        self.cursor = r.start + text.fit(self.buf.items[r.start..r.end], goal);
        self.goal_col = goal;
        return true;
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t';
}

fn prev(s: []const u8, i: usize) usize {
    var j = i;
    while (j > 0) {
        j -= 1;
        if (s[j] & 0xc0 != 0x80) break;
    }
    return j;
}

fn next(s: []const u8, i: usize) usize {
    if (i >= s.len) return s.len;
    var j = i + 1;
    while (j < s.len and s[j] & 0xc0 == 0x80) j += 1;
    return j;
}

fn lineStart(s: []const u8, i: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, s[0..i], '\n')) |n| n + 1 else 0;
}

fn lineEnd(s: []const u8, i: usize) usize {
    return std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
}

test "insert, move, delete" {
    const gpa = std.testing.allocator;
    var e: Editor = .{};
    defer e.deinit(gpa);
    try e.insert(gpa, "hello world");
    e.wordLeft();
    try std.testing.expectEqual(@as(usize, 6), e.cursor);
    e.deleteWord();
    try std.testing.expectEqualStrings("world", e.items());
    e.end();
    e.backspace();
    try std.testing.expectEqualStrings("worl", e.items());
}

test "layout wraps and places the cursor" {
    const gpa = std.testing.allocator;
    var e: Editor = .{};
    defer e.deinit(gpa);
    try e.insert(gpa, "abcdefgh\nxy");
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(gpa);
    const pos = try e.layout(gpa, 5, &rows);
    try std.testing.expectEqual(@as(usize, 3), rows.items.len); // "abcde" "fgh" "xy"
    try std.testing.expectEqual(@as(usize, 2), pos.row);
    try std.testing.expectEqual(@as(usize, 2), pos.col);
}

test "vertical movement keeps the column" {
    const gpa = std.testing.allocator;
    var e: Editor = .{};
    defer e.deinit(gpa);
    try e.insert(gpa, "first line\nab\nthird line");
    try std.testing.expect(try e.vertical(gpa, 80, -1)); // to "ab", col clamps to 2
    try std.testing.expectEqual(@as(usize, 13), e.cursor);
    try std.testing.expect(try e.vertical(gpa, 80, -1)); // back up to col 10
    try std.testing.expectEqual(@as(usize, 10), e.cursor);
    try std.testing.expect(!try e.vertical(gpa, 80, -1));
}

test "empty buffer has one row" {
    const gpa = std.testing.allocator;
    var e: Editor = .{};
    defer e.deinit(gpa);
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(gpa);
    const pos = try e.layout(gpa, 10, &rows);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqual(@as(usize, 0), pos.col);
}
