//! Find what an agent is asking on its screen: a question and, when the agent
//! shows a menu, its options. Menus are a run of option lines with one marked
//! as selected (❯, ●, ›, >), numbered ("❯ 1. Yes") or not ("❯ No, exit").
const std = @import("std");
const feed = @import("feed.zig");
const text = @import("text.zig");
const screen = @import("screen.zig");

pub const max_options = 9;

pub const Option = struct { key: u8, label: []const u8 };

pub const Prompt = struct {
    question: []const u8,
    options: [max_options]Option = undefined,
    count: usize = 0,
    /// The option the agent's own menu has selected.
    selected: usize = 0,
    /// Numbered menus are answered with the number key; others with arrow keys and Enter.
    numbered: bool = false,
};

const Row = struct {
    /// Text with box borders removed.
    body: []const u8,
    /// Column where the label starts (after any marker).
    col: usize,
    label: []const u8,
    marked: bool,
};

fn row(raw: []const u8) Row {
    const body = screen.unbox(raw);
    const lead = body.len - std.mem.trimStart(u8, body, " ").len;
    var s = body[lead..];
    var col = lead;
    var marked = false;
    for ([_][]const u8{ "❯", "●", "›", ">", "→" }) |m| {
        if (std.mem.startsWith(u8, s, m)) {
            const after = s[m.len..];
            const sp = after.len - std.mem.trimStart(u8, after, " ").len;
            if (sp == 0) break; // e.g. ">=" is not a marker
            col += text.width(m) + sp;
            s = after[sp..];
            marked = true;
            break;
        }
    }
    return .{ .body = body, .col = col, .label = std.mem.trimEnd(u8, s, " "), .marked = marked };
}

fn numberOf(label: []const u8) ?u8 {
    if (label.len >= 4 and label[0] >= '1' and label[0] <= '9' and (label[1] == '.' or label[1] == ')') and label[2] == ' ') return label[0];
    return null;
}

/// Lines are slices of `snapshot`.
pub fn parse(snapshot: []const u8) ?Prompt {
    var lines: [500][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, snapshot, " \r\n"), '\n');
    while (it.next()) |l| {
        if (n == lines.len) {
            // Keep the most recent lines.
            std.mem.copyForwards([]const u8, lines[0 .. lines.len - 1], lines[1..]);
            n -= 1;
        }
        lines[n] = std.mem.trimEnd(u8, l, " \r");
        n += 1;
    }

    // The selected option: the lowest marked line among the last 14 non-blank lines.
    var cursor: ?usize = null;
    var i = n;
    var looked: usize = 0;
    while (i > 0 and looked < 14) {
        i -= 1;
        const r = row(lines[i]);
        if (r.body.len == 0) continue;
        looked += 1;
        if (r.marked and r.label.len > 0 and !feed.decorative(r.label)) {
            cursor = i;
            break;
        }
    }

    if (cursor) |c| menu: {
        const cr = row(lines[c]);
        const numbered = numberOf(cr.label) != null;
        // Allowed markers: any for numbered menus; ❯ or ● for plain ones (› and > are input prompts).
        if (!numbered and !(std.mem.indexOf(u8, cr.body, "❯") != null or std.mem.indexOf(u8, cr.body, "●") != null)) break :menu;

        // Options: adjacent lines whose labels start in the same column.
        var first = c;
        while (first > 0) {
            const r = row(lines[first - 1]);
            if (!isOption(r, cr.col, numbered)) break;
            first -= 1;
        }
        var last = c;
        while (last + 1 < n) {
            const r = row(lines[last + 1]);
            if (!isOption(r, cr.col, numbered)) break;
            last += 1;
        }
        const count = last - first + 1;
        if (count < 2 or count > max_options) break :menu;

        // The question: the nearest line ending in '?' within 8 lines above.
        // A numbered menu without one takes the nearest line above as its title.
        var k = first;
        var up: usize = 0;
        var nearest: ?[]const u8 = null;
        const question: []const u8 = while (k > 0 and up < 8) {
            k -= 1;
            const q = screen.clean(lines[k]);
            if (q.len == 0 or feed.decorative(q)) continue;
            up += 1;
            if (nearest == null) nearest = q;
            if (q[q.len - 1] == '?') break q;
        } else (if (numbered) (nearest orelse break :menu) else break :menu);

        var p: Prompt = .{ .question = question, .numbered = numbered };
        for (first..last + 1) |li| {
            const r = row(lines[li]);
            if (r.marked) p.selected = p.count;
            if (numbered) {
                const key = numberOf(r.label) orelse break :menu;
                if (key != '1' + @as(u8, @intCast(p.count))) break :menu;
                p.options[p.count] = .{ .key = key, .label = std.mem.trim(u8, r.label[3..], " ") };
            } else {
                p.options[p.count] = .{ .key = '1' + @as(u8, @intCast(p.count)), .label = r.label };
            }
            p.count += 1;
        }
        return p;
    }

    // No menu: a plain question on the last line.
    if (feed.question(snapshot)) |q| return .{ .question = q };
    return null;
}

fn isOption(r: Row, col: usize, numbered: bool) bool {
    if (r.label.len == 0 or feed.decorative(r.label)) return false;
    if (r.label[r.label.len - 1] == '?') return false;
    if (numbered) return numberOf(r.label) != null and r.col <= col + 1 and r.col + 1 >= col;
    return r.col == col;
}

test "numbered permission menu in a box" {
    const s =
        \\╭──────────────────────────────╮
        \\│ Edit file                    │
        \\│ Do you want to make this edit to parser.c? │
        \\│ ❯ 1. Yes                     │
        \\│   2. Yes, allow all edits    │
        \\│   3. No, and tell me what to do │
        \\╰──────────────────────────────╯
        \\  Esc to cancel
    ;
    const p = parse(s).?;
    try std.testing.expectEqualStrings("Do you want to make this edit to parser.c?", p.question);
    try std.testing.expectEqual(@as(usize, 3), p.count);
    try std.testing.expect(p.numbered);
    try std.testing.expectEqualStrings("Yes, allow all edits", p.options[1].label);
}

test "gemini trust menu: question five lines up, ● marker" {
    const s =
        \\ │ Do you trust the files in this folder?                               │
        \\ │                                                                      │
        \\ │ Trusting a folder allows Gemini CLI to load its local                │
        \\ │ configurations, including custom commands, hooks, MCP servers, agent │
        \\ │ skills, and settings. These configurations could execute code on     │
        \\ │ your behalf or change the behavior of the CLI.                       │
        \\ │                                                                      │
        \\ │ ● 1. Trust folder (lmx-real)                                         │
        \\ │   2. Trust parent folder (scratchpad)                                │
        \\ │   3. Don't trust                                                     │
        \\ │                                                                      │
        \\ ╰──────────────────────────────────────────────────────────────────────╯
    ;
    const p = parse(s).?;
    try std.testing.expectEqualStrings("Do you trust the files in this folder?", p.question);
    try std.testing.expectEqual(@as(usize, 3), p.count);
    try std.testing.expectEqualStrings("Don't trust", p.options[2].label);
}

test "claude trust menu: unnumbered ❯ options" {
    const s =
        \\ Quick safety check: Is this a project you created or one you trust?
        \\ (Like your own code, a well-known open source project, or work from
        \\ your team). If not, take a moment to review what's in this folder
        \\ first.
        \\ Claude Code'll be able to read, edit, and execute files here.
        \\ Security guide
        \\ ❯ No, exit
        \\   Yes, I trust this folder
        \\ enter to confirm · esc to cancel
    ;
    const p = parse(s).?;
    try std.testing.expect(!p.numbered);
    try std.testing.expectEqual(@as(usize, 2), p.count);
    try std.testing.expectEqualStrings("Yes, I trust this folder", p.options[1].label);
    try std.testing.expectEqual(@as(usize, 0), p.selected);
}

test "codex idle input is not a menu" {
    const s =
        \\  /review - review any changes and find issues
        \\
        \\› Ask Codex to do anything
        \\
        \\  GPT-6-Luna default · /private/tmp/x
        \\  ← for agents · ? for shortcuts
    ;
    try std.testing.expect(parse(s) == null);
}

test "codex update menu: numbered, no question mark" {
    const s =
        \\  Update available · 0.167.0 → 0.177.1
        \\  Release notes: https://github.com/openai/codex/releases/latest
        \\› 1. Update now (runs `brew upgrade --cask codex`)
        \\  2. Skip
        \\  3. Skip until next version
        \\  enter continue · esc skip
    ;
    const p = parse(s).?;
    try std.testing.expectEqualStrings("Release notes: https://github.com/openai/codex/releases/latest", p.question);
    try std.testing.expectEqual(@as(usize, 3), p.count);
    try std.testing.expectEqualStrings("Skip", p.options[1].label);
}

test "a numbered list in an answer is not a menu" {
    try std.testing.expect(parse("Here is the plan:\n1. Parse\n2. Test\nDone.\n> \n") == null);
}

test "plain question" {
    const p = parse("working\nContinue?\n").?;
    try std.testing.expectEqualStrings("Continue?", p.question);
    try std.testing.expectEqual(@as(usize, 0), p.count);
}
