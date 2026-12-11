//! Turn an agent's raw terminal output into clean lines: strip escape sequences,
//! split on newlines and carriage returns, and drop blank, box-drawing-only and
//! repeated lines. Same idea as the tmux fork's agent output stripping.
const std = @import("std");

pub const line_max = 1024;

const State = enum { text, esc, csi, string, string_esc };

pub const Stripper = struct {
    state: State = .text,
    buf: [line_max]u8 = undefined,
    len: usize = 0,
    last: [line_max]u8 = undefined,
    last_len: usize = 0,

    /// Feed raw bytes; `emit` is called with each clean, new line.
    pub fn feed(self: *Stripper, bytes: []const u8, ctx: anytype, comptime emit: fn (@TypeOf(ctx), []const u8) void) void {
        for (bytes) |ch| {
            switch (self.state) {
                .text => {
                    if (ch == 0x1b) {
                        self.state = .esc;
                    } else if (ch == '\n' or ch == '\r') {
                        self.flush(ctx, emit);
                    } else if (ch == '\t' or (ch >= 0x20 and ch != 0x7f)) {
                        self.buf[self.len] = ch;
                        self.len += 1;
                        if (self.len == line_max) self.flush(ctx, emit);
                    }
                },
                .esc => {
                    if (ch == '[') {
                        self.state = .csi;
                    } else if (std.mem.indexOfScalar(u8, "]P_^X", ch) != null) {
                        self.state = .string;
                    } else if (ch < 0x20 or ch > 0x2f) {
                        self.state = .text;
                    }
                },
                .csi => if (ch >= 0x40 and ch <= 0x7e) {
                    self.state = .text;
                },
                .string => {
                    if (ch == 0x07) {
                        self.state = .text;
                    } else if (ch == 0x1b) {
                        self.state = .string_esc;
                    }
                },
                .string_esc => self.state = if (ch == '\\') .text else .string,
            }
        }
    }

    fn flush(self: *Stripper, ctx: anytype, comptime emit: fn (@TypeOf(ctx), []const u8) void) void {
        const line = std.mem.trim(u8, self.buf[0..self.len], " \t");
        self.len = 0;
        if (line.len == 0 or decorative(line)) return;
        if (std.mem.eql(u8, line, self.last[0..self.last_len])) return;
        @memcpy(self.last[0..line.len], line);
        self.last_len = line.len;
        emit(ctx, line);
    }
};

/// True if a line holds only box-drawing, block or spinner characters and spaces.
pub fn decorative(line: []const u8) bool {
    var it = (std.unicode.Utf8View.init(line) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        const plain_border = cp == ' ' or cp == '-' or cp == '=' or cp == '_' or cp == '|' or cp == '+';
        const box = cp >= 0x2500 and cp <= 0x259f;
        const braille_spinner = cp >= 0x2800 and cp <= 0x28ff;
        if (!plain_border and !box and !braille_spinner) return false;
    }
    return true;
}

/// The question an agent is waiting on: the lowest non-blank screen line ending in '?'.
pub fn question(screen: []const u8) ?[]const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, screen, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or decorative(line)) continue;
        // Strip box borders around the text, e.g. "│ Allow this edit? │".
        const inner = std.mem.trim(u8, line, " \t│|");
        if (inner.len > 0 and inner[inner.len - 1] == '?') return inner;
        return null;
    }
    return null;
}

// ---- tests ----

const Collect = struct {
    lines: std.ArrayList([]u8) = .empty,
    gpa: std.mem.Allocator,
    fn add(self: *Collect, line: []const u8) void {
        const copy = self.gpa.dupe(u8, line) catch unreachable;
        self.lines.append(self.gpa, copy) catch unreachable;
    }
    fn deinit(self: *Collect) void {
        for (self.lines.items) |l| self.gpa.free(l);
        self.lines.deinit(self.gpa);
    }
};

fn run(input: []const u8, c: *Collect) void {
    var s: Stripper = .{};
    s.feed(input, c, Collect.add);
}

test "strips colours and cursor movement" {
    var c: Collect = .{ .gpa = std.testing.allocator };
    defer c.deinit();
    run("\x1b[1;32mhello\x1b[0m world\r\n\x1b[2K\x1b[1Gnext\n", &c);
    try std.testing.expectEqual(@as(usize, 2), c.lines.items.len);
    try std.testing.expectEqualStrings("hello world", c.lines.items[0]);
    try std.testing.expectEqualStrings("next", c.lines.items[1]);
}

test "strips OSC titles" {
    var c: Collect = .{ .gpa = std.testing.allocator };
    defer c.deinit();
    run("\x1b]0;my title\x07text\n\x1b]2;t\x1b\\more\n", &c);
    try std.testing.expectEqualStrings("text", c.lines.items[0]);
    try std.testing.expectEqualStrings("more", c.lines.items[1]);
}

test "drops blank, decorative and repeated lines" {
    var c: Collect = .{ .gpa = std.testing.allocator };
    defer c.deinit();
    run("   \n╭──────╮\n⠋⠙⠹\nsame\rsame\nsame\nother\n", &c);
    try std.testing.expectEqual(@as(usize, 2), c.lines.items.len);
    try std.testing.expectEqualStrings("same", c.lines.items[0]);
    try std.testing.expectEqualStrings("other", c.lines.items[1]);
}

test "question is lowest line ending in ?" {
    try std.testing.expectEqualStrings("Allow edit to parser.c?", question("working\n│ Allow edit to parser.c? │\n\n   \n").?);
    try std.testing.expect(question("Continue?\ndone\n") == null);
    try std.testing.expect(question("") == null);
}
