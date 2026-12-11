//! Build an agent's transcript from snapshots of its screen (scrollback +
//! visible), not from its raw output, so redraws and spinners don't repeat.
//!
//! Each snapshot is split into content and the agent's own chrome at the
//! bottom (its input box, footer and hints). New content lines are those after
//! the last lines already shown. While the agent works, its last content line
//! (where spinners live) is held back.
const std = @import("std");
const feed = @import("feed.zig");
const text = @import("text.zig");

const tail_len = 3;
const recent_max = 400;

/// Index where the agent's bottom chrome starts: going up from the bottom,
/// past up to three hint lines, through its input box, rules and box edges.
/// Returns lines.len if there is none.
pub fn chromeStart(lines: []const []const u8) usize {
    var start = lines.len;
    var hints: usize = 0;
    var seen_chrome = false;
    var i = lines.len;
    while (i > 0) {
        i -= 1;
        const l = std.mem.trim(u8, lines[i], " ");
        if (l.len == 0) continue;
        if (isChrome(l) or isBoxEdge(l)) {
            seen_chrome = true;
            start = i;
            continue;
        }
        if (!seen_chrome and hints < 3) {
            hints += 1;
            continue;
        }
        break;
    }
    if (!seen_chrome) return lines.len;
    // Blank lines just above the chrome belong to it.
    while (start > 0 and std.mem.trim(u8, lines[start - 1], " ").len == 0) start -= 1;
    return start;
}

fn isBoxEdge(l: []const u8) bool {
    for ([_][]const u8{ "╰", "└", "│", "╭", "┌" }) |m| if (std.mem.startsWith(u8, l, m)) return true;
    return false;
}

fn isChrome(l: []const u8) bool {
    if (std.mem.startsWith(u8, l, "╭") or std.mem.startsWith(u8, l, "┌")) return true;
    if (isRule(l)) return true;
    // An input line: a prompt marker, possibly inside a box.
    const inner = std.mem.trimStart(u8, unbox(l), " ");
    for ([_][]const u8{ ">", "›", "❯" }) |m| {
        if (std.mem.startsWith(u8, inner, m) and !isNumbered(std.mem.trimStart(u8, inner[m.len..], " "))) return true;
    }
    return false;
}

fn isNumbered(s: []const u8) bool {
    return s.len >= 2 and s[0] >= '1' and s[0] <= '9' and (s[1] == '.' or s[1] == ')');
}

/// A horizontal rule: at least 10 columns of mostly ─ / ━ / -.
fn isRule(l: []const u8) bool {
    var rule: usize = 0;
    var other: usize = 0;
    var it = text.Iter{ .s = l };
    while (it.next()) |cp| {
        switch (cp.cp) {
            '─', '━', '-', '═' => rule += 1,
            ' ' => {},
            else => other += 1,
        }
    }
    return rule >= 10 and other <= 2;
}

/// Strip one box border from each side, keeping the indentation inside.
pub fn unbox(l: []const u8) []const u8 {
    var s = std.mem.trimEnd(u8, l, " ");
    const lead = s.len - std.mem.trimStart(u8, s, " ").len;
    if (std.mem.startsWith(u8, s[lead..], "│")) s = s[lead + "│".len ..];
    if (std.mem.endsWith(u8, s, "│")) s = s[0 .. s.len - "│".len];
    return std.mem.trimEnd(u8, s, " ");
}

pub const Tracker = struct {
    tail: [tail_len][]u8 = undefined,
    tail_count: usize = 0,
    started: bool = false,
    recent: std.ArrayList(u64) = .empty,

    pub fn deinit(self: *Tracker, gpa: std.mem.Allocator) void {
        for (self.tail[0..self.tail_count]) |t| gpa.free(t);
        self.recent.deinit(gpa);
    }

    /// Treat everything in this snapshot as already shown.
    pub fn baseline(self: *Tracker, gpa: std.mem.Allocator, snapshot: []const u8) !void {
        self.started = false;
        const Nop = struct {
            fn f(_: void, _: []const u8) void {}
        };
        try self.update(gpa, snapshot, false, {}, Nop.f);
    }

    /// Feed one snapshot. `emit(ctx, line)` gets each new content line.
    pub fn update(
        self: *Tracker,
        gpa: std.mem.Allocator,
        snapshot: []const u8,
        active: bool,
        ctx: anytype,
        comptime emit: fn (@TypeOf(ctx), []const u8) void,
    ) !void {
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(gpa);
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, snapshot, " \r\n"), '\n');
        while (it.next()) |l| try lines.append(gpa, std.mem.trimEnd(u8, l, " \r"));

        var content = lines.items[0..chromeStart(lines.items)];
        while (content.len > 0 and content[content.len - 1].len == 0) content = content[0 .. content.len - 1];

        if (!self.started) {
            // First look: everything already on screen counts as seen.
            self.started = true;
            try self.remember(gpa, content);
            return;
        }

        const found = self.anchor(content);
        const lost = found == 0 and self.tail_count > 0;
        var end = content.len;
        // While the agent works, hold back its newest line (spinners, partial
        // output) — but only if that line is new.
        if (active and end > found) {
            end -= 1;
            while (end > found and clean(content[end - 1]).len == 0) end -= 1;
        }

        var blank_run: usize = 0;
        var any = false;
        for (content[found..end]) |l| {
            const c = clean(l);
            if (c.len == 0) {
                blank_run += 1;
                continue;
            }
            if (feed.decorative(c)) continue;
            // Lost our place (screen cleared or redrawn): skip what was seen recently.
            if (lost and self.wasRecent(c)) continue;
            if (blank_run > 0 and any) emit(ctx, "");
            blank_run = 0;
            any = true;
            emit(ctx, c);
        }
        if (lost and end == found) return; // nothing settled yet; keep our place
        try self.remember(gpa, content[0..end]);
    }

    /// Index in `content` just after the remembered tail lines, or 0.
    fn anchor(self: *Tracker, content: []const []const u8) usize {
        if (self.tail_count == 0) return 0;
        // Non-blank content lines with their indices.
        var i = content.len;
        while (i > 0) {
            i -= 1;
            // Match the tail ending at line i, skipping blank lines.
            var t = self.tail_count;
            var j: usize = i + 1;
            var ok = true;
            while (t > 0) {
                t -= 1;
                // previous non-blank line
                while (j > 0 and clean(content[j - 1]).len == 0) j -= 1;
                if (j == 0) {
                    ok = false;
                    break;
                }
                j -= 1;
                if (!std.mem.eql(u8, clean(content[j]), self.tail[t])) {
                    ok = false;
                    break;
                }
            }
            if (ok) return i + 1;
        }
        return 0;
    }

    fn remember(self: *Tracker, gpa: std.mem.Allocator, content: []const []const u8) !void {
        // The last few non-blank lines become the new tail.
        var picked: [tail_len][]const u8 = undefined;
        var n: usize = 0;
        var i = content.len;
        while (i > 0 and n < tail_len) {
            i -= 1;
            const c = clean(content[i]);
            if (c.len == 0) continue;
            picked[tail_len - 1 - n] = c;
            n += 1;
        }
        for (self.tail[0..self.tail_count]) |t| gpa.free(t);
        self.tail_count = 0;
        for (picked[tail_len - n ..]) |c| {
            self.tail[self.tail_count] = try gpa.dupe(u8, c);
            self.tail_count += 1;
        }
        // Remember hashes of the visible content for recovery after redraws.
        self.recent.clearRetainingCapacity();
        const first = content.len -| recent_max;
        for (content[first..]) |l| {
            const c = clean(l);
            if (c.len > 0) try self.recent.append(gpa, std.hash.Wyhash.hash(0, c));
        }
    }

    fn wasRecent(self: *Tracker, c: []const u8) bool {
        const h = std.hash.Wyhash.hash(0, c);
        return std.mem.indexOfScalar(u64, self.recent.items, h) != null;
    }
};

/// A content line as shown: box borders and surrounding spaces removed.
pub fn clean(l: []const u8) []const u8 {
    return std.mem.trim(u8, unbox(l), " ");
}

// ---- tests ----

const Collect = struct {
    gpa: std.mem.Allocator,
    lines: std.ArrayList([]u8) = .empty,
    fn add(self: *Collect, l: []const u8) void {
        self.lines.append(self.gpa, self.gpa.dupe(u8, l) catch unreachable) catch unreachable;
    }
    fn deinit(self: *Collect) void {
        for (self.lines.items) |l| self.gpa.free(l);
        self.lines.deinit(self.gpa);
    }
    fn joined(self: *Collect) ![]u8 {
        return std.mem.join(self.gpa, "|", self.lines.items);
    }
};

const claude_idle =
    \\ ✻ Welcome to the agent
    \\
    \\ ───────────────────────────────────────────
    \\ > Try "write a test"
    \\ ───────────────────────────────────────────
    \\   ? for shortcuts
;

const claude_working =
    \\ ✻ Welcome to the agent
    \\
    \\ > say hi
    \\
    \\ ⏺ Hello! How can I help
    \\   you today?
    \\
    \\ ✻ Thinking… (3s · esc to interrupt)
    \\
    \\ ───────────────────────────────────────────
    \\ >
    \\ ───────────────────────────────────────────
    \\   esc to interrupt
;

const claude_done =
    \\ ✻ Welcome to the agent
    \\
    \\ > say hi
    \\
    \\ ⏺ Hello! How can I help
    \\   you today?
    \\
    \\ ───────────────────────────────────────────
    \\ >
    \\ ───────────────────────────────────────────
    \\   ? for shortcuts
;

test "chrome is the input box at the bottom" {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(std.testing.allocator);
    var it = std.mem.splitScalar(u8, claude_idle, '\n');
    while (it.next()) |l| try lines.append(std.testing.allocator, l);
    try std.testing.expectEqual(@as(usize, 1), chromeStart(lines.items));
}

test "startup screen is skipped, new output shown once, spinner held back" {
    const gpa = std.testing.allocator;
    var t: Tracker = .{};
    defer t.deinit(gpa);
    var c: Collect = .{ .gpa = gpa };
    defer c.deinit();
    try t.update(gpa, claude_idle, false, &c, Collect.add);
    try std.testing.expectEqual(@as(usize, 0), c.lines.items.len);
    try t.update(gpa, claude_working, true, &c, Collect.add);
    try t.update(gpa, claude_working, true, &c, Collect.add); // a redraw adds nothing
    try t.update(gpa, claude_done, false, &c, Collect.add);
    const j = try c.joined();
    defer gpa.free(j);
    try std.testing.expectEqualStrings("> say hi||⏺ Hello! How can I help|you today?", j);
}

test "codex: the previous reply's last line is not repeated" {
    const gpa = std.testing.allocator;
    const before =
        \\› State the sum of 2+2
        \\
        \\• 2 + 2 = 4.
        \\
        \\  Worked for <1s • 2:28 PM
        \\
        \\
        \\› Ask Codex to do anything
        \\
        \\  GPT-6-Luna default · /tmp/x
        \\  ← for agents · ? for shortcuts
    ;
    const sent =
        \\› State the sum of 2+2
        \\
        \\• 2 + 2 = 4.
        \\
        \\  Worked for <1s • 2:28 PM
        \\
        \\› Reply with only: ok
        \\
        \\
        \\› Ask Codex to do anything
        \\
        \\  GPT-6-Luna default · /tmp/x
        \\  ← for agents · ? for shortcuts
    ;
    const after =
        \\› State the sum of 2+2
        \\
        \\• 2 + 2 = 4.
        \\
        \\  Worked for <1s • 2:28 PM
        \\
        \\› Reply with only: ok
        \\
        \\• ok
        \\
        \\  Worked for <1s • 2:29 PM
        \\
        \\
        \\› Ask Codex to do anything
        \\
        \\  GPT-6-Luna default · /tmp/x
        \\  ← for agents · ? for shortcuts
    ;
    var t: Tracker = .{};
    defer t.deinit(gpa);
    var c: Collect = .{ .gpa = gpa };
    defer c.deinit();
    try t.baseline(gpa, before);
    try t.update(gpa, before, true, &c, Collect.add); // right after sending: still the old screen
    try t.update(gpa, sent, true, &c, Collect.add);
    try t.update(gpa, after, false, &c, Collect.add);
    const j = try c.joined();
    defer gpa.free(j);
    try std.testing.expectEqualStrings("› Reply with only: ok||• ok||Worked for <1s • 2:29 PM", j);
}

test "box borders are removed" {
    try std.testing.expectEqualStrings("Do you trust this?", clean(" │ Do you trust this?     │"));
}
