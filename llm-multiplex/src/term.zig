//! The terminal: raw mode, full screen, bracketed paste, mouse wheel, size,
//! and decoding input bytes into keys.
const std = @import("std");
const posix = std.posix;

extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

pub const Size = struct { rows: usize, cols: usize };

pub fn size() ?Size {
    var ws: posix.winsize = undefined;
    if (ioctl(1, @intCast(std.c.T.IOCGWINSZ), &ws) != 0 or ws.col == 0) return null;
    return .{ .rows = ws.row, .cols = ws.col };
}

pub const Terminal = struct {
    saved: ?posix.termios = null,

    /// Raw mode, alternate screen, bracketed paste and mouse wheel reporting.
    pub fn enter(self: *Terminal, out: *std.Io.Writer) void {
        if (posix.tcgetattr(0)) |t| {
            self.saved = t;
            var raw = t;
            raw.lflag.ICANON = false;
            raw.lflag.ECHO = false;
            raw.lflag.ISIG = false;
            raw.lflag.IEXTEN = false;
            raw.iflag.ICRNL = false;
            raw.iflag.IXON = false;
            raw.cc[@intFromEnum(posix.V.MIN)] = 1;
            raw.cc[@intFromEnum(posix.V.TIME)] = 0;
            posix.tcsetattr(0, .FLUSH, raw) catch {};
        } else |_| {}
        out.writeAll("\x1b[?1049h\x1b[?2004h\x1b[?1000h\x1b[?1006h\x1b[2J") catch {};
        out.flush() catch {};
    }

    pub fn leave(self: *Terminal, out: *std.Io.Writer) void {
        out.writeAll("\x1b[?1006l\x1b[?1000l\x1b[?2004l\x1b[?25h\x1b[?1049l") catch {};
        out.flush() catch {};
        if (self.saved) |t| posix.tcsetattr(0, .FLUSH, t) catch {};
    }
};

pub const Key = union(enum) {
    text: []const u8,
    paste: []const u8,
    enter,
    newline, // Ctrl-J, Alt-Enter, Shift-Enter where the terminal reports it
    backspace,
    delete,
    up,
    down,
    left,
    right,
    word_left,
    word_right,
    home,
    end,
    page_up,
    page_down,
    tab,
    shift_tab,
    esc,
    wheel_up,
    wheel_down,
    ctrl: u8, // the letter, e.g. 'c' for Ctrl-C
};

/// Turns input bytes into keys. Incomplete sequences wait for more input.
pub const Decoder = struct {
    pending: std.ArrayList(u8) = .empty,
    in_paste: bool = false,
    paste: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Decoder, gpa: std.mem.Allocator) void {
        self.pending.deinit(gpa);
        self.paste.deinit(gpa);
    }

    /// Decode `bytes`. Slices in the keys are allocated in `arena`.
    pub fn feed(self: *Decoder, gpa: std.mem.Allocator, arena: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(Key)) !void {
        try self.pending.appendSlice(gpa, bytes);
        const b = self.pending.items;
        var i: usize = 0;
        while (i < b.len) {
            if (self.in_paste) {
                const rest = b[i..];
                if (std.mem.indexOf(u8, rest, "\x1b[201~")) |end| {
                    try self.paste.appendSlice(gpa, rest[0..end]);
                    try out.append(arena, .{ .paste = try arena.dupe(u8, self.paste.items) });
                    self.paste.clearRetainingCapacity();
                    self.in_paste = false;
                    i += end + 6;
                    continue;
                }
                // Keep a possible partial end marker for the next read.
                const keep = @min(rest.len, 5);
                try self.paste.appendSlice(gpa, rest[0 .. rest.len - keep]);
                i = b.len - keep;
                break;
            }
            const c = b[i];
            if (c == 0x1b) {
                if (i + 1 == b.len) {
                    try out.append(arena, .esc);
                    i += 1;
                    continue;
                }
                const n = b[i + 1];
                if (n == '[' or n == 'O') {
                    var j = i + 2;
                    while (j < b.len and !(b[j] >= 0x40 and b[j] <= 0x7e)) j += 1;
                    if (j >= b.len) break; // incomplete
                    const seq = b[i + 2 .. j + 1];
                    i = j + 1;
                    if (std.mem.eql(u8, seq, "200~")) {
                        self.in_paste = true;
                        continue;
                    }
                    if (try csi(arena, seq)) |k| try out.append(arena, k);
                    continue;
                }
                i += 2;
                switch (n) {
                    '\r', '\n' => try out.append(arena, .newline),
                    'b' => try out.append(arena, .word_left),
                    'f' => try out.append(arena, .word_right),
                    0x7f => try out.append(arena, .{ .ctrl = 'w' }),
                    else => {
                        try out.append(arena, .esc);
                        i -= 1; // decode the next byte on its own
                    },
                }
                continue;
            }
            switch (c) {
                '\r' => try out.append(arena, .enter),
                '\n' => try out.append(arena, .newline),
                0x7f, 0x08 => try out.append(arena, .backspace),
                '\t' => try out.append(arena, .tab),
                else => if (c < 0x20) {
                    try out.append(arena, .{ .ctrl = c + 'a' - 1 });
                } else {
                    // A run of text; keep an incomplete UTF-8 tail for later.
                    var j = i;
                    while (j < b.len and b[j] >= 0x20 and b[j] != 0x7f) j += 1;
                    var end = j;
                    if (j == b.len) {
                        var k = j;
                        while (k > i and b[k - 1] & 0xc0 == 0x80) k -= 1;
                        if (k > i) {
                            const need = std.unicode.utf8ByteSequenceLength(b[k - 1]) catch 1;
                            if (k - 1 + need > j) end = k - 1;
                        }
                    }
                    if (end > i) try out.append(arena, .{ .text = try arena.dupe(u8, b[i..end]) });
                    if (end < j) {
                        i = end;
                        break;
                    }
                    i = j;
                    continue;
                },
            }
            i += 1;
        }
        // Keep whatever was not consumed.
        const left = self.pending.items.len - i;
        std.mem.copyForwards(u8, self.pending.items[0..left], self.pending.items[i..]);
        self.pending.shrinkRetainingCapacity(left);
    }

    fn csi(arena: std.mem.Allocator, seq: []const u8) !?Key {
        _ = arena;
        const final = seq[seq.len - 1];
        const params = seq[0 .. seq.len - 1];
        if (params.len > 0 and params[0] == '<') {
            // SGR mouse: <button;x;y M/m
            var it = std.mem.splitScalar(u8, params[1..], ';');
            const button = std.fmt.parseInt(u32, it.next() orelse "", 10) catch return null;
            if (final != 'M') return null;
            if (button == 64) return .wheel_up;
            if (button == 65) return .wheel_down;
            return null;
        }
        const alt_or_ctrl = std.mem.endsWith(u8, params, ";3") or std.mem.endsWith(u8, params, ";5");
        return switch (final) {
            'A' => .up,
            'B' => .down,
            'C' => if (alt_or_ctrl) .word_right else .right,
            'D' => if (alt_or_ctrl) .word_left else .left,
            'H' => .home,
            'F' => .end,
            'Z' => .shift_tab,
            'u' => if (std.mem.eql(u8, params, "13;2")) .newline else null,
            '~' => if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7")) .home else if (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8")) .end else if (std.mem.eql(u8, params, "3")) .delete else if (std.mem.eql(u8, params, "5")) .page_up else if (std.mem.eql(u8, params, "6")) .page_down else if (std.mem.eql(u8, params, "27;2;13")) .newline else null,
            else => null,
        };
    }
};

fn decodeAll(input: []const []const u8) !std.ArrayList(Key) {
    const gpa = std.testing.allocator;
    var d: Decoder = .{};
    defer d.deinit(gpa);
    var keys: std.ArrayList(Key) = .empty;
    for (input) |chunk| try d.feed(gpa, test_arena.allocator(), chunk, &keys);
    return keys;
}
var test_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);

test "text, enter, arrows" {
    const keys = try decodeAll(&.{"hi\r\x1b[A\x1b[1;5C"});
    try std.testing.expectEqualStrings("hi", keys.items[0].text);
    try std.testing.expect(keys.items[1] == .enter);
    try std.testing.expect(keys.items[2] == .up);
    try std.testing.expect(keys.items[3] == .word_right);
}

test "split escape sequence and utf8 across reads" {
    const keys = try decodeAll(&.{ "a\xe2\x86", "\x92\x1b[", "B" });
    try std.testing.expectEqualStrings("a", keys.items[0].text);
    try std.testing.expectEqualStrings("→", keys.items[1].text);
    try std.testing.expect(keys.items[2] == .down);
}

test "bracketed paste keeps newlines" {
    const keys = try decodeAll(&.{ "\x1b[200~line1\rline2", "\x1b[20", "1~x" });
    try std.testing.expectEqualStrings("line1\rline2", keys.items[0].paste);
    try std.testing.expectEqualStrings("x", keys.items[1].text);
}

test "lone esc, alt-enter, ctrl keys, wheel" {
    const keys = try decodeAll(&.{ "\x1b", "\x1b\r\x03\x1b[<64;10;5M\x1b[<65;1;1M" });
    try std.testing.expect(keys.items[0] == .esc);
    try std.testing.expect(keys.items[1] == .newline);
    try std.testing.expectEqual(@as(u8, 'c'), keys.items[2].ctrl);
    try std.testing.expect(keys.items[3] == .wheel_up);
    try std.testing.expect(keys.items[4] == .wheel_down);
}
