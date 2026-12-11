//! The control pane: a full-screen interactive frontend to the agent panes.
//!
//! Layout, top to bottom: the transcript (scrollable), an optional menu or
//! question dialog, the bordered input box, and a status line. Plain text is
//! sent to every agent; "@name text" to some. "/" starts a command.
const std = @import("std");
const posix = std.posix;
const feed = @import("feed.zig");
const spec_mod = @import("spec.zig");
const session = @import("session.zig");
const tmux_mod = @import("tmux.zig");
const term = @import("term.zig");
const text = @import("text.zig");
const editor_mod = @import("editor.zig");
const dialog = @import("dialog.zig");
const screen = @import("screen.zig");
const Tmux = tmux_mod.Tmux;
const Key = term.Key;

const refresh_ms = 1200;
const running_ms = 2500;
const history_max = 500;
const transcript_max_lines = 20_000;
const input_max_rows = 8;
const menu_max_rows = 8;
const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

const Command = struct { name: []const u8, args: []const u8, help: []const u8, immediate: bool };
const commands = [_]Command{
    .{ .name = "/help", .args = "", .help = "keys and commands", .immediate = true },
    .{ .name = "/agents", .args = "", .help = "list agents, panes, states, questions", .immediate = true },
    .{ .name = "/show", .args = "<name> [lines]", .help = "print an agent's screen", .immediate = false },
    .{ .name = "/focus", .args = "<name>", .help = "jump to an agent's pane", .immediate = false },
    .{ .name = "/new", .args = "<name>[:command]", .help = "start another agent", .immediate = false },
    .{ .name = "/kill", .args = "<name>", .help = "close an agent", .immediate = false },
    .{ .name = "/stop", .args = "[name]", .help = "interrupt agents (Esc)", .immediate = true },
    .{ .name = "/clear", .args = "", .help = "clear the transcript", .immediate = true },
    .{ .name = "/quit", .args = "", .help = "detach; everything keeps running", .immediate = true },
    .{ .name = "/end", .args = "", .help = "end the session and every agent", .immediate = true },
};

// ------------------------------------------------------------- transcript

const BlockKind = enum { welcome, user, agent, notice };

const Block = struct {
    kind: BlockKind,
    id: u64,
    /// Agent name (agent blocks) or targets (user blocks).
    title: []u8,
    colour: u8 = 7,
    lines: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Block, gpa: std.mem.Allocator) void {
        gpa.free(self.title);
        for (self.lines.items) |l| gpa.free(l);
        self.lines.deinit(gpa);
    }
};

// ------------------------------------------------------------------ agents

const Question = struct {
    text: []u8,
    labels: [dialog.max_options][]u8 = undefined,
    keys: [dialog.max_options]u8 = undefined,
    count: usize = 0,
    selected: usize = 0,
    numbered: bool = false,

    fn deinit(self: *Question, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        for (self.labels[0..self.count]) |l| gpa.free(l);
    }
};

const Agent = struct {
    name: []u8,
    pane: []u8,
    colour: u8,
    dead: bool = false,
    offset: u64 = 0,
    last_output_ms: i64 = 0,
    /// Block this agent's output goes to; a new one starts after each prompt.
    block: ?u64 = null,
    question: ?Question = null,
    dismissed: ?[]u8 = null,
    tracker: screen.Tracker = .{},
    last_prompt: ?[]u8 = null,
    last_snapshot_ms: i64 = 0,
    /// Until you first talk to an agent, its screen (start-up banners and
    /// such) is not added to the transcript.
    engaged: bool = false,
    seen: bool = true,

    fn deinit(self: *Agent, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.pane);
        self.tracker.deinit(gpa);
        if (self.last_prompt) |l| gpa.free(l);
        if (self.question) |*q| q.deinit(gpa);
        if (self.dismissed) |d| gpa.free(d);
    }

    fn running(self: *const Agent, now: i64) bool {
        return !self.dead and self.question == null and now - self.last_output_ms < running_ms;
    }

    fn state(self: *const Agent, now: i64) []const u8 {
        if (self.dead) return "exited";
        if (self.question != null) return "waiting";
        if (self.running(now)) return "working";
        return "idle";
    }
};

// --------------------------------------------------------------------- app

const MenuItem = struct { label: []const u8, help: []const u8, insert: []const u8, immediate: bool };

pub const Ui = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    tmux: *Tmux,
    session_name: []const u8,
    window: []u8,
    feed_dir: []u8,
    self_pane: ?[]const u8,
    out: *std.Io.Writer,

    agents: std.ArrayList(Agent) = .empty,
    next_colour: u8 = 0,
    blocks: std.ArrayList(Block) = .empty,
    next_block: u64 = 1,
    total_lines: usize = 0,

    ed: editor_mod.Editor = .{},
    history: std.ArrayList([]u8) = .empty,
    history_pos: usize = 0,
    draft: ?[]u8 = null,

    menu_sel: usize = 0,
    menu_closed_for: ?usize = null, // input length when Esc closed the menu
    dialog_sel: usize = 0,
    dialog_agent: ?usize = null,

    scroll: usize = 0, // rows up from the bottom
    rows: usize = 24,
    cols: usize = 80,
    dirty: bool = true,
    running: bool = true,
    ctrl_c_at: i64 = 0,
    term_state: term.Terminal = .{},
    decoder: term.Decoder = .{},
    frame: std.ArrayList(u8) = .empty,

    // ------------------------------------------------------------ main loop

    pub fn run(self: *Ui) !void {
        self.term_state.enter(self.out);
        defer self.term_state.leave(self.out);

        const intro = try std.fmt.allocPrint(self.gpa, "{s}", .{self.session_name});
        try self.blocks.append(self.gpa, .{ .kind = .welcome, .id = 0, .title = intro });
        self.refreshAgents() catch {};

        var last_refresh = nowMs(self.io);
        var last_spin: i64 = 0;
        var buf: [4096]u8 = undefined;
        while (self.running) {
            const now0 = nowMs(self.io);
            const busy = self.anyRunning(now0);
            var fds = [_]posix.pollfd{.{ .fd = 0, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&fds, if (busy) 80 else 250) catch 0;
            if (ready > 0 and fds[0].revents != 0) {
                const n = posix.read(0, &buf) catch 0;
                if (n == 0) break;
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arena.deinit();
                var keys: std.ArrayList(Key) = .empty;
                self.decoder.feed(self.gpa, arena.allocator(), buf[0..n], &keys) catch {};
                for (keys.items) |k| self.handleKey(k);
                self.dirty = true;
            }

            self.readFeeds();
            const now = nowMs(self.io);
            if (now - last_refresh >= refresh_ms) {
                last_refresh = now;
                self.refreshAgents() catch |err| self.notice("tmux: {s} ({s})", .{ tmux_mod.last_error, @errorName(err) });
                self.dirty = true;
            }
            self.pollScreens(now);
            if (term.size()) |sz| {
                if (sz.rows != self.rows or sz.cols != self.cols) {
                    self.rows = sz.rows;
                    self.cols = sz.cols;
                    self.dirty = true;
                }
            }
            if (busy and now - last_spin >= 100) {
                last_spin = now;
                self.dirty = true;
            }
            if (self.dirty) self.render();
        }
    }

    fn anyRunning(self: *Ui, now: i64) bool {
        for (self.agents.items) |*a| if (a.running(now)) return true;
        return false;
    }

    // ----------------------------------------------------------- transcript

    fn addBlock(self: *Ui, kind: BlockKind, title: []const u8, colour: u8) !*Block {
        try self.blocks.append(self.gpa, .{ .kind = kind, .id = self.next_block, .title = try self.gpa.dupe(u8, title), .colour = colour });
        self.next_block += 1;
        return &self.blocks.items[self.blocks.items.len - 1];
    }

    fn addLine(self: *Ui, b: *Block, line: []const u8) void {
        const copy = self.gpa.dupe(u8, line) catch return;
        b.lines.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            return;
        };
        self.total_lines += 1;
        // Keep memory bounded: drop the oldest blocks (never the welcome).
        while (self.total_lines > transcript_max_lines and self.blocks.items.len > 2) {
            var old = self.blocks.orderedRemove(1);
            self.total_lines -= old.lines.items.len;
            old.deinit(self.gpa);
        }
        self.dirty = true;
    }

    fn findBlock(self: *Ui, id: u64) ?*Block {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            if (self.blocks.items[i].id == id) return &self.blocks.items[i];
        }
        return null;
    }

    fn notice(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        defer self.gpa.free(msg);
        // Consecutive notices share a block.
        const last = &self.blocks.items[self.blocks.items.len - 1];
        const b = if (last.kind == .notice) last else (self.addBlock(.notice, "", 8) catch return);
        var it = std.mem.splitScalar(u8, msg, '\n');
        while (it.next()) |l| self.addLine(b, l);
        self.scroll = 0;
    }

    // -------------------------------------------------------------- keys

    fn handleKey(self: *Ui, k: Key) void {
        if (k != .ctrl or k.ctrl != 'c') self.ctrl_c_at = 0;

        // The question dialog takes keys while the input is empty.
        if (self.dialogActive() and self.ed.items().len == 0) {
            switch (k) {
                .up => return self.moveDialog(-1),
                .down, .tab => return self.moveDialog(1),
                .enter => return self.answerDialog(null),
                .esc => return self.dismissDialog(),
                .text => |t| if (t.len == 1 and t[0] >= '1' and t[0] <= '9') return self.answerDialog(t[0]),
                else => {},
            }
        }

        // The suggestion menu takes navigation keys while it is open.
        if (self.menuItems()) |items| {
            defer self.freeMenu(items);
            if (items.len > 0) switch (k) {
                .up => {
                    self.menu_sel = if (self.menu_sel == 0) items.len - 1 else self.menu_sel - 1;
                    return;
                },
                .down => {
                    self.menu_sel = (self.menu_sel + 1) % items.len;
                    return;
                },
                .tab => return self.acceptMenu(items[@min(self.menu_sel, items.len - 1)], false),
                .enter => {
                    const item = items[@min(self.menu_sel, items.len - 1)];
                    if (!std.mem.eql(u8, std.mem.trimEnd(u8, item.insert, " "), std.mem.trim(u8, self.ed.items(), " ")) or !item.immediate) {
                        return self.acceptMenu(item, true);
                    }
                },
                .esc => {
                    self.menu_closed_for = self.ed.items().len;
                    return;
                },
                else => {},
            };
        }

        const cols = self.inputCols();
        switch (k) {
            .text => |t| self.ed.insert(self.gpa, t) catch {},
            .paste => |t| {
                // Normalise line endings; keep newlines in the input.
                const norm = std.mem.replaceOwned(u8, self.gpa, t, "\r\n", "\n") catch return;
                defer self.gpa.free(norm);
                std.mem.replaceScalar(u8, norm, '\r', '\n');
                self.ed.insert(self.gpa, norm) catch {};
            },
            .newline => self.ed.insert(self.gpa, "\n") catch {},
            .enter => {
                // A trailing backslash continues on a new line.
                const s = self.ed.items();
                if (self.ed.cursor == s.len and s.len > 0 and s[s.len - 1] == '\\') {
                    self.ed.backspace();
                    self.ed.insert(self.gpa, "\n") catch {};
                } else self.submit();
            },
            .backspace => self.ed.backspace(),
            .delete => self.ed.delete(),
            .left => self.ed.left(),
            .right => self.ed.right(),
            .word_left => self.ed.wordLeft(),
            .word_right => self.ed.wordRight(),
            .home => self.ed.home(),
            .end => self.ed.end(),
            .up => if (!(self.ed.vertical(self.gpa, cols, -1) catch false)) self.historyMove(-1),
            .down => if (!(self.ed.vertical(self.gpa, cols, 1) catch false)) self.historyMove(1),
            .page_up => self.scrollBy(@as(isize, @intCast(self.transcriptRows() / 2))),
            .page_down => self.scrollBy(-@as(isize, @intCast(self.transcriptRows() / 2))),
            .wheel_up => self.scrollBy(3),
            .wheel_down => self.scrollBy(-3),
            .tab, .shift_tab => {},
            .esc => {
                if (self.ed.items().len > 0) {
                    self.ed.clear();
                } else if (self.anyRunning(nowMs(self.io))) {
                    self.interrupt(null);
                } else if (self.scroll > 0) {
                    self.scroll = 0;
                }
            },
            .ctrl => |c| switch (c) {
                'a' => self.ed.home(),
                'e' => self.ed.end(),
                'b' => self.ed.left(),
                'f' => self.ed.right(),
                'u' => self.ed.killToStart(),
                'k' => self.ed.killToEnd(),
                'w' => self.ed.deleteWord(),
                'l' => self.dirty = true,
                'd' => if (self.ed.items().len == 0) self.quit() else self.ed.delete(),
                'c' => {
                    if (self.ed.items().len > 0) {
                        self.ed.clear();
                    } else if (nowMs(self.io) - self.ctrl_c_at < 2000) {
                        self.quit();
                    } else {
                        self.ctrl_c_at = nowMs(self.io);
                        self.notice("Press Ctrl-C again to detach (agents keep running). /end ends the session.", .{});
                    }
                },
                else => {},
            },
        }
        if (k == .text or k == .paste or k == .backspace or k == .newline) {
            self.menu_sel = 0;
            self.menu_closed_for = null;
        }
    }

    fn scrollBy(self: *Ui, delta: isize) void {
        const now: isize = @intCast(self.scroll);
        self.scroll = @intCast(@max(0, now + delta));
        // render() clamps to the transcript length.
    }

    fn historyMove(self: *Ui, dir: i2) void {
        const len = self.history.items.len;
        if (len == 0) return;
        if (self.history_pos == len and dir < 0) {
            if (self.draft) |d| self.gpa.free(d);
            self.draft = self.gpa.dupe(u8, self.ed.items()) catch null;
        }
        if (dir < 0 and self.history_pos > 0) self.history_pos -= 1;
        if (dir > 0 and self.history_pos < len) self.history_pos += 1;
        const s = if (self.history_pos < len) self.history.items[self.history_pos] else (self.draft orelse "");
        self.ed.set(self.gpa, s) catch {};
    }

    // ------------------------------------------------------------- menu

    /// Suggestions for the word being typed: commands after "/", agents after "@".
    fn menuItems(self: *Ui) ?[]MenuItem {
        const s = self.ed.items();
        if (self.menu_closed_for) |n| if (n == s.len) return null;
        if (self.ed.cursor != s.len or std.mem.indexOfScalar(u8, s, '\n') != null) return null;
        var list: std.ArrayList(MenuItem) = .empty;

        if (s.len > 0 and s[0] == '/') {
            if (std.mem.indexOfScalar(u8, s, ' ')) |sp| {
                // Argument of a command that takes an agent name.
                const cmd = s[0..sp];
                const arg = s[sp + 1 ..];
                const wants_agent = for ([_][]const u8{ "/show", "/focus", "/kill", "/stop" }) |c| {
                    if (std.mem.eql(u8, c, cmd)) break true;
                } else false;
                if (!wants_agent or std.mem.indexOfScalar(u8, arg, ' ') != null) return null;
                for (self.agents.items) |a| if (std.mem.startsWith(u8, a.name, arg)) {
                    const ins = std.fmt.allocPrint(self.gpa, "{s} {s} ", .{ cmd, a.name }) catch continue;
                    list.append(self.gpa, .{ .label = a.name, .help = a.state(nowMs(self.io)), .insert = ins, .immediate = std.mem.eql(u8, cmd, "/stop") }) catch {};
                };
            } else {
                for (commands) |c| if (std.mem.startsWith(u8, c.name, s)) {
                    const ins = std.fmt.allocPrint(self.gpa, "{s} ", .{c.name}) catch continue;
                    list.append(self.gpa, .{ .label = c.name, .help = c.help, .insert = ins, .immediate = c.immediate }) catch {};
                };
            }
        } else {
            const word_start = if (std.mem.lastIndexOfScalar(u8, s, ' ')) |p| p + 1 else 0;
            const word = s[word_start..];
            if (word.len == 0 or word[0] != '@') return null;
            for (self.agents.items) |a| if (std.mem.startsWith(u8, a.name, word[1..])) {
                const ins = std.fmt.allocPrint(self.gpa, "{s}@{s} ", .{ s[0..word_start], a.name }) catch continue;
                list.append(self.gpa, .{ .label = a.name, .help = a.state(nowMs(self.io)), .insert = ins, .immediate = false }) catch {};
            };
        }
        if (list.items.len == 0) {
            list.deinit(self.gpa);
            return null;
        }
        if (self.menu_sel >= list.items.len) self.menu_sel = 0;
        return list.toOwnedSlice(self.gpa) catch null;
    }

    fn freeMenu(self: *Ui, items: []MenuItem) void {
        for (items) |it| self.gpa.free(it.insert);
        self.gpa.free(items);
    }

    fn acceptMenu(self: *Ui, item: MenuItem, run_if_immediate: bool) void {
        self.ed.set(self.gpa, item.insert) catch {};
        self.menu_sel = 0;
        if (run_if_immediate and item.immediate) self.submit() else self.menu_closed_for = self.ed.items().len;
    }

    // ----------------------------------------------------------- dialog

    fn dialogActive(self: *Ui) bool {
        self.dialog_agent = null;
        for (self.agents.items, 0..) |*a, i| {
            if (a.question) |q| if (q.count > 0) {
                if (self.dialog_agent == null) self.dialog_agent = i;
            };
        }
        return self.dialog_agent != null;
    }

    fn moveDialog(self: *Ui, dir: i2) void {
        const a = &self.agents.items[self.dialog_agent orelse return];
        const q = a.question orelse return;
        if (dir < 0) {
            self.dialog_sel = if (self.dialog_sel == 0) q.count - 1 else self.dialog_sel - 1;
        } else {
            self.dialog_sel = (self.dialog_sel + 1) % q.count;
        }
    }

    fn answerDialog(self: *Ui, key: ?u8) void {
        const a = &self.agents.items[self.dialog_agent orelse return];
        var q = a.question orelse return;
        const choice = key orelse q.keys[@min(self.dialog_sel, q.count - 1)];
        var label: []const u8 = "";
        for (q.keys[0..q.count], 0..) |kk, i| if (kk == choice) {
            label = q.labels[i];
        };
        const keystr = [_]u8{choice};
        const target = choice - '1';
        const ok = if (q.numbered)
            self.tmux.exec(&.{ "send-keys", "-t", a.pane, "-l", &keystr })
        else
            self.navigate(a.pane, q.selected, target);
        ok catch {
            self.notice("Could not answer {s}: {s}", .{ a.name, tmux_mod.last_error });
            return;
        };
        self.userBlock(a.name, if (label.len > 0) label else &keystr);
        a.block = null;
        // Don't ask again while the answered menu is still on the agent's screen.
        if (a.dismissed) |d| self.gpa.free(d);
        a.dismissed = self.gpa.dupe(u8, q.text) catch null;
        q.deinit(self.gpa);
        a.question = null;
        a.last_output_ms = nowMs(self.io);
        self.dialog_sel = 0;
    }

    /// Move an agent's menu selection from `from` to `to` with arrow keys, then Enter.
    fn navigate(self: *Ui, pane: []const u8, from: usize, to: usize) !void {
        var at = from;
        while (at != to) {
            try self.tmux.exec(&.{ "send-keys", "-t", pane, if (to > at) "Down" else "Up" });
            at = if (to > at) at + 1 else at - 1;
        }
        std.Io.sleep(self.io, .fromMilliseconds(50), .awake) catch {};
        try self.tmux.exec(&.{ "send-keys", "-t", pane, "Enter" });
    }

    fn dismissDialog(self: *Ui) void {
        const a = &self.agents.items[self.dialog_agent orelse return];
        var q = a.question orelse return;
        if (a.dismissed) |d| self.gpa.free(d);
        a.dismissed = self.gpa.dupe(u8, q.text) catch null;
        q.deinit(self.gpa);
        a.question = null;
        self.dialog_sel = 0;
        self.notice("{s} is still waiting; answer in its pane (/focus {s}) or with @{s} ...", .{ a.name, a.name, a.name });
    }

    // ----------------------------------------------------------- submit

    fn submit(self: *Ui) void {
        const s = std.mem.trim(u8, self.ed.items(), " \t\n");
        if (s.len == 0) return;
        const owned = self.gpa.dupe(u8, s) catch return;
        defer self.gpa.free(owned);
        self.ed.clear();
        self.scroll = 0;

        if (self.history.items.len == 0 or !std.mem.eql(u8, self.history.items[self.history.items.len - 1], owned)) {
            if (self.history.items.len == history_max) self.gpa.free(self.history.orderedRemove(0));
            if (self.gpa.dupe(u8, owned)) |h| {
                self.history.append(self.gpa, h) catch self.gpa.free(h);
            } else |_| {}
        }
        self.history_pos = self.history.items.len;
        if (self.draft) |d| self.gpa.free(d);
        self.draft = null;

        if (owned[0] == '/' and std.mem.indexOfScalar(u8, owned, '\n') == null) self.command(owned) else self.prompt(owned);
    }

    fn userBlock(self: *Ui, targets: []const u8, msg: []const u8) void {
        const b = self.addBlock(.user, targets, 7) catch return;
        var it = std.mem.splitScalar(u8, msg, '\n');
        while (it.next()) |l| self.addLine(b, l);
    }

    /// Send a prompt to every agent, or to those named with leading @names.
    fn prompt(self: *Ui, msg: []const u8) void {
        var targets: std.ArrayList(usize) = .empty;
        defer targets.deinit(self.gpa);
        var rest = msg;
        while (rest.len > 0 and rest[0] == '@') {
            const end = std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len;
            const name = rest[1..end];
            const idx = self.find(name) orelse {
                self.notice("No agent named {s}. /agents lists them.", .{name});
                return;
            };
            targets.append(self.gpa, idx) catch return;
            rest = std.mem.trimStart(u8, rest[end..], " \t\n");
        }
        if (rest.len == 0) return self.notice("Nothing to send.", .{});
        if (targets.items.len == 0) {
            for (self.agents.items, 0..) |a, i| if (!a.dead) targets.append(self.gpa, i) catch {};
        }
        if (targets.items.len == 0) return self.notice("No running agents. /new <name> starts one.", .{});

        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(self.gpa);
        for (targets.items) |i| {
            const a = &self.agents.items[i];
            if (a.dead) {
                self.notice("{s} has exited.", .{a.name});
                continue;
            }
            // Whatever is on the agent's screen now is not part of the reply.
            self.rebaseline(a);
            self.send(a, rest) catch |err| {
                self.notice("Could not send to {s}: {s} ({s})", .{ a.name, tmux_mod.last_error, @errorName(err) });
                continue;
            };
            a.block = null; // the reply starts a new block
            a.engaged = true;
            if (a.last_prompt) |l| self.gpa.free(l);
            const first_line = msg_first_line: {
                const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                break :msg_first_line rest[0..nl];
            };
            a.last_prompt = self.gpa.dupe(u8, first_line) catch null;
            a.last_output_ms = nowMs(self.io);
            if (names.items.len > 0) names.appendSlice(self.gpa, ", ") catch {};
            names.appendSlice(self.gpa, a.name) catch {};
        }
        if (names.items.len > 0) self.userBlock(names.items, rest);
    }

    fn rebaseline(self: *Ui, a: *Agent) void {
        const snap = self.tmux.run(&.{ "capture-pane", "-p", "-J", "-S", "-1000", "-t", a.pane }) catch return;
        defer self.gpa.free(snap);
        a.tracker.baseline(self.gpa, snap) catch {};
    }

    /// Type a prompt into an agent: pasted (bracketed, so newlines stay in
    /// the agent's input), then Enter.
    fn send(self: *Ui, a: *Agent, msg: []const u8) !void {
        const buffer = try std.fmt.allocPrint(self.gpa, "llm-multiplex-{s}", .{a.name});
        defer self.gpa.free(buffer);
        try self.tmux.exec(&.{ "set-buffer", "-b", buffer, "--", msg });
        try self.tmux.exec(&.{ "paste-buffer", "-p", "-d", "-b", buffer, "-t", a.pane });
        std.Io.sleep(self.io, .fromMilliseconds(80), .awake) catch {};
        try self.tmux.exec(&.{ "send-keys", "-t", a.pane, "Enter" });
    }

    fn command(self: *Ui, line: []const u8) void {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const name = it.next() orelse return;
        const arg = std.mem.trim(u8, it.rest(), " \t");

        if (std.mem.eql(u8, name, "/help")) {
            self.notice("Type to message every agent; @name (or several @names) messages some.", .{});
            for (commands) |c| self.notice("  {s} {s}  {s}", .{ c.name, c.args, c.help });
            self.notice(
                \\Keys: Enter send · Ctrl-J, Alt-Enter or \ Enter new line · ↑/↓ history · Tab complete
                \\      Esc clear input / interrupt agents · PgUp/PgDn or wheel scroll · Ctrl-C twice detach
                \\      When an agent asks something: ↑/↓ or 1-9 choose · Enter answer · Esc dismiss
            , .{});
        } else if (std.mem.eql(u8, name, "/agents")) {
            const now = nowMs(self.io);
            if (self.agents.items.len == 0) self.notice("No agents.", .{});
            for (self.agents.items) |*a| {
                self.notice("  {s}  pane {s}  {s}{s}{s}", .{ a.name, a.pane, a.state(now), if (a.question != null) ": " else "", if (a.question) |q| q.text else "" });
            }
        } else if (std.mem.eql(u8, name, "/show")) {
            self.show(arg);
        } else if (std.mem.eql(u8, name, "/focus")) {
            const a = self.agentArg(arg) orelse return;
            self.tmux.exec(&.{ "select-pane", "-t", a.pane }) catch self.notice("tmux: {s}", .{tmux_mod.last_error});
        } else if (std.mem.eql(u8, name, "/new")) {
            self.newAgent(arg);
        } else if (std.mem.eql(u8, name, "/kill")) {
            const a = self.agentArg(arg) orelse return;
            self.tmux.exec(&.{ "kill-pane", "-t", a.pane }) catch self.notice("tmux: {s}", .{tmux_mod.last_error});
            self.refreshAgents() catch {};
            if (self.agents.items.len > 0) self.tmux.exec(&.{ "select-layout", "-E", "-t", self.agents.items[0].pane }) catch {};
        } else if (std.mem.eql(u8, name, "/stop")) {
            if (arg.len == 0) self.interrupt(null) else if (self.find(arg)) |i| self.interrupt(i) else self.notice("No agent named {s}.", .{arg});
        } else if (std.mem.eql(u8, name, "/clear")) {
            while (self.blocks.items.len > 1) {
                var b = self.blocks.pop().?;
                b.deinit(self.gpa);
            }
            self.total_lines = 0;
            for (self.agents.items) |*a| a.block = null;
            self.scroll = 0;
        } else if (std.mem.eql(u8, name, "/quit")) {
            self.quit();
        } else if (std.mem.eql(u8, name, "/end")) {
            const target = std.fmt.allocPrint(self.gpa, "={s}", .{self.session_name}) catch return;
            defer self.gpa.free(target);
            self.running = false;
            self.tmux.exec(&.{ "kill-session", "-t", target }) catch {};
        } else {
            self.notice("Unknown command {s}. /help lists them.", .{name});
        }
    }

    fn show(self: *Ui, arg: []const u8) void {
        var it = std.mem.tokenizeAny(u8, arg, " \t");
        const a = self.agentArg(it.next() orelse "") orelse return;
        const n = std.fmt.parseInt(usize, it.next() orelse "30", 10) catch 30;
        const capture = self.tmux.run(&.{ "capture-pane", "-p", "-t", a.pane }) catch {
            self.notice("tmux: {s}", .{tmux_mod.last_error});
            return;
        };
        defer self.gpa.free(capture);
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(self.gpa);
        var split = std.mem.splitScalar(u8, std.mem.trimEnd(u8, capture, " \r\n"), '\n');
        while (split.next()) |l| lines.append(self.gpa, std.mem.trimEnd(u8, l, " ")) catch {};
        const from = lines.items.len -| n;
        const title = std.fmt.allocPrint(self.gpa, "{s} screen", .{a.name}) catch return;
        defer self.gpa.free(title);
        const b = self.addBlock(.agent, title, a.colour) catch return;
        for (lines.items[from..]) |l| self.addLine(b, l);
    }

    fn newAgent(self: *Ui, arg: []const u8) void {
        const spec = spec_mod.parse(arg) catch |err| return self.notice("Bad agent '{s}': {s}. Use name or name:command.", .{ arg, @errorName(err) });
        if (self.find(spec.name) != null) return self.notice("There is already an agent named {s}.", .{spec.name});
        const from: []const u8 = if (self.agents.items.len > 0) self.agents.items[self.agents.items.len - 1].pane else self.window;
        const pane = session.addAgent(self.tmux, self.io, self.session_name, spec, self.feed_dir, from) catch |err| {
            return self.notice("Could not start {s}: {s} ({s})", .{ spec.name, tmux_mod.last_error, @errorName(err) });
        };
        self.gpa.free(pane);
        if (self.self_pane) |p| self.tmux.exec(&.{ "select-pane", "-t", p }) catch {};
        self.refreshAgents() catch {};
        self.notice("Started {s}.", .{spec.name});
    }

    fn interrupt(self: *Ui, only: ?usize) void {
        for (self.agents.items, 0..) |a, i| {
            if (a.dead) continue;
            if (only) |o| if (o != i) continue;
            self.tmux.exec(&.{ "send-keys", "-t", a.pane, "Escape" }) catch {};
        }
        self.notice("Interrupted {s}.", .{if (only) |o| self.agents.items[o].name else "all agents"});
    }

    fn quit(self: *Ui) void {
        self.notice("Detached. Agents keep running; return with: tmux attach -t {s}", .{self.session_name});
        self.render();
        self.tmux.exec(&.{"detach-client"}) catch {};
    }

    fn find(self: *Ui, name: []const u8) ?usize {
        for (self.agents.items, 0..) |a, i| if (std.mem.eql(u8, a.name, name)) return i;
        return null;
    }

    fn agentArg(self: *Ui, arg: []const u8) ?*Agent {
        const name = std.mem.trim(u8, std.mem.trimStart(u8, arg, "@"), " ");
        if (name.len == 0) {
            self.notice("Which agent? /agents lists them.", .{});
            return null;
        }
        const i = self.find(name) orelse {
            self.notice("No agent named {s}.", .{name});
            return null;
        };
        return &self.agents.items[i];
    }

    // --------------------------------------------------------- backends

    fn refreshAgents(self: *Ui) !void {
        const out = try self.tmux.run(&.{ "list-panes", "-t", self.window, "-F", "#{pane_id}\t#{@llm-agent}\t#{pane_dead}" });
        defer self.gpa.free(out);

        for (self.agents.items) |*a| a.seen = false;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |l| {
            var fields = std.mem.splitScalar(u8, l, '\t');
            const pane = fields.next() orelse continue;
            const name = fields.next() orelse continue;
            const dead = std.mem.eql(u8, fields.next() orelse "0", "1");
            if (name.len == 0) continue;
            if (self.find(name)) |i| {
                const a = &self.agents.items[i];
                a.seen = true;
                if (dead and !a.dead) self.notice("{s} exited.", .{a.name});
                a.dead = dead;
            } else {
                const palette = [_]u8{ 4, 2, 5, 3, 6, 1 };
                const colour = palette[self.next_colour % palette.len];
                self.next_colour += 1;
                try self.agents.append(self.gpa, .{
                    .name = try self.gpa.dupe(u8, name),
                    .pane = try self.gpa.dupe(u8, pane),
                    .colour = colour,
                    .dead = dead,
                });
            }
        }
        var i: usize = self.agents.items.len;
        while (i > 0) {
            i -= 1;
            if (!self.agents.items[i].seen) {
                var gone = self.agents.orderedRemove(i);
                self.notice("{s} closed.", .{gone.name});
                gone.deinit(self.gpa);
            }
        }
    }

    const Emit = struct {
        ui: *Ui,
        agent: *Agent,
        fn add(self: *const Emit, line: []const u8) void {
            const a = self.agent;
            const ui = self.ui;
            // The agent's echo of our prompt ("> prompt") is already in the transcript.
            if (a.last_prompt) |lp| {
                const t = std.mem.trim(u8, line, " ");
                if (lp.len > 0 and std.mem.endsWith(u8, t, lp) and t.len <= lp.len + 4) return;
            }
            if (line.len == 0 and a.block == null) return;
            const b = (if (a.block) |id| ui.findBlock(id) else null) orelse blk: {
                const nb = ui.addBlock(.agent, a.name, a.colour) catch return;
                a.block = nb.id;
                break :blk nb;
            };
            ui.addLine(b, line);
        }
    };

    fn readFeeds(self: *Ui) void {
        var buf: [16384]u8 = undefined;
        for (self.agents.items) |*a| {
            const path = session.feedPath(self.gpa, self.feed_dir, a.name) catch continue;
            defer self.gpa.free(path);
            const file = std.Io.Dir.openFileAbsolute(self.io, path, .{}) catch continue;
            defer file.close(self.io);
            while (true) {
                const n = file.readPositional(self.io, &.{&buf}, a.offset) catch break;
                if (n == 0) break;
                // The feed only signals activity; the transcript comes from screen snapshots.
                a.offset += n;
                a.last_output_ms = nowMs(self.io);
            }
        }
    }

    /// Snapshot each agent's screen: new transcript lines and any question.
    /// Busy agents are looked at often, idle ones every couple of seconds.
    fn pollScreens(self: *Ui, now: i64) void {
        for (self.agents.items) |*a| {
            if (a.dead) continue;
            const busy = now - a.last_output_ms < running_ms;
            const every: i64 = if (busy) 400 else 2000;
            if (now - a.last_snapshot_ms < every) continue;
            a.last_snapshot_ms = now;
            const snap = self.tmux.run(&.{ "capture-pane", "-p", "-J", "-S", "-1000", "-t", a.pane }) catch continue;
            defer self.gpa.free(snap);
            if (a.engaged) {
                const emit: Emit = .{ .ui = self, .agent = a };
                a.tracker.update(self.gpa, snap, a.running(now), &emit, Emit.add) catch {};
            } else a.tracker.baseline(self.gpa, snap) catch {};
            self.checkQuestion(a, snap);
            self.dirty = true;
        }
    }

    fn checkQuestion(self: *Ui, a: *Agent, snap: []const u8) void {
        const found = dialog.parse(snap);
        if (found) |p| {
            if (a.dismissed) |d| if (std.mem.eql(u8, d, p.question)) return;
            if (a.question) |q| if (std.mem.eql(u8, q.text, p.question) and q.count == p.count) return;
            if (a.question) |*q| q.deinit(self.gpa);
            a.question = null;
            var q: Question = .{ .text = self.gpa.dupe(u8, p.question) catch return, .selected = p.selected, .numbered = p.numbered };
            for (p.options[0..p.count]) |o| {
                q.labels[q.count] = self.gpa.dupe(u8, o.label) catch break;
                q.keys[q.count] = o.key;
                q.count += 1;
            }
            a.question = q;
            self.dialog_sel = p.selected;
            if (q.count == 0) self.notice("{s} asks: {s}  (reply with @{s} ...)", .{ a.name, q.text, a.name });
        } else {
            if (a.question) |*q| q.deinit(self.gpa);
            a.question = null;
            if (a.dismissed) |d| self.gpa.free(d);
            a.dismissed = null;
        }
    }

    // ----------------------------------------------------------- layout

    fn inputCols(self: *Ui) usize {
        return @max(self.cols, 10) - 6; // "│ › " ... " │"
    }

    fn transcriptRows(self: *Ui) usize {
        return @max(self.rows, 8) - 5;
    }

    // ----------------------------------------------------------- render

    const Line = struct {
        prefix: []const u8 = "",
        style: []const u8 = "",
        body: []const u8,
    };

    fn render(self: *Ui) void {
        self.dirty = false;
        const gpa = self.gpa;
        const rows = @max(self.rows, 8);
        const cols = @max(self.cols, 20);
        const now = nowMs(self.io);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Input box.
        var ed_rows: std.ArrayList(editor_mod.Row) = .empty;
        const cur = self.ed.layout(arena, self.inputCols(), &ed_rows) catch return;
        const in_rows = @min(ed_rows.items.len, input_max_rows);
        const in_first = if (cur.row >= in_rows) cur.row + 1 - in_rows else 0;

        // Overlay: question dialog or suggestion menu.
        var overlay: std.ArrayList([]const u8) = .empty;
        if (self.dialogActive() and self.ed.items().len == 0) {
            const a = &self.agents.items[self.dialog_agent.?];
            const q = a.question.?;
            if (self.dialog_sel >= q.count) self.dialog_sel = 0;
            overlay.append(arena, std.fmt.allocPrint(arena, " \x1b[3{d}m\x1b[1m{s}\x1b[0m\x1b[1m asks:\x1b[0m {s}", .{ a.colour, a.name, clip(q.text, cols -| (a.name.len + 7)) }) catch "") catch {};
            for (q.labels[0..q.count], 0..) |l, i| {
                const sel = i == self.dialog_sel;
                overlay.append(arena, std.fmt.allocPrint(arena, "   {s}{c}. {s}\x1b[0m", .{ if (sel) "\x1b[7m › " else "   ", q.keys[i], clip(l, cols -| 12) }) catch "") catch {};
            }
            overlay.append(arena, "\x1b[2m   ↑/↓ or 1-9 to choose · Enter to answer · Esc to dismiss\x1b[0m") catch {};
        } else if (self.menuItems()) |items| {
            defer self.freeMenu(items);
            const first = if (self.menu_sel >= menu_max_rows) self.menu_sel + 1 - menu_max_rows else 0;
            for (items[first..@min(items.len, first + menu_max_rows)], first..) |it, i| {
                const sel = i == self.menu_sel;
                overlay.append(arena, std.fmt.allocPrint(arena, "  {s} {s}{s} \x1b[0m\x1b[2m  {s}\x1b[0m", .{ if (sel) "\x1b[7m" else "", it.label, pad(arena, it.label, 14), it.help }) catch "") catch {};
            }
        }

        const footer = in_rows + 3 + overlay.items.len; // box borders + status
        const t_rows = rows -| footer;

        // Transcript lines, wrapped.
        var tl: std.ArrayList(Line) = .empty;
        self.buildTranscript(arena, cols, now, &tl) catch return;
        const max_scroll = tl.items.len -| t_rows;
        if (self.scroll > max_scroll) self.scroll = max_scroll;
        const end = tl.items.len - self.scroll;
        const start = end -| t_rows;

        const f = &self.frame;
        f.clearRetainingCapacity();
        f.appendSlice(gpa, "\x1b[?25l\x1b[H") catch return;
        var r: usize = 0;
        while (r < t_rows) : (r += 1) {
            const idx = start + r;
            if (idx < end) {
                const l = tl.items[idx];
                f.appendSlice(gpa, l.prefix) catch {};
                f.appendSlice(gpa, l.style) catch {};
                f.appendSlice(gpa, l.body) catch {};
                f.appendSlice(gpa, "\x1b[0m") catch {};
            }
            f.appendSlice(gpa, "\x1b[K\r\n") catch {};
        }
        for (overlay.items) |o| {
            f.appendSlice(gpa, o) catch {};
            f.appendSlice(gpa, "\x1b[K\r\n") catch {};
        }

        // Input box.
        const box_w = cols - 2;
        const dim = "\x1b[38;5;244m";
        f.print(gpa, "{s}╭{s}╮\x1b[0m\x1b[K\r\n", .{ dim, rep(arena, "─", box_w) }) catch {};
        var i: usize = 0;
        while (i < in_rows) : (i += 1) {
            const er = ed_rows.items[in_first + i];
            const seg = self.ed.items()[er.start..er.end];
            const shown = std.mem.trimEnd(u8, seg, "\n");
            const lead: []const u8 = if (in_first + i == 0) "\x1b[1m›\x1b[0m " else "  ";
            f.print(gpa, "{s}│\x1b[0m {s}", .{ dim, lead }) catch {};
            if (self.ed.items().len == 0 and i == 0) {
                const hint = if (self.agents.items.len == 0) "Start an agent with /new <name>" else "Message every agent · @name for one · / for commands";
                const h = clip(hint, box_w -| 4);
                f.print(gpa, "\x1b[2m{s}\x1b[0m{s}", .{ h, pad(arena, h, box_w -| 4) }) catch {};
            } else {
                f.print(gpa, "{s}{s}", .{ shown, pad(arena, shown, box_w -| 4) }) catch {};
            }
            f.print(gpa, "{s}│\x1b[0m\x1b[K\r\n", .{dim}) catch {};
        }
        f.print(gpa, "{s}╰{s}╯\x1b[0m\x1b[K\r\n", .{ dim, rep(arena, "─", box_w) }) catch {};

        // Status line.
        self.statusLine(arena, cols, now) catch {};

        // Cursor in the input box.
        const crow = t_rows + overlay.items.len + 2 + (cur.row - in_first);
        f.print(gpa, "\x1b[{d};{d}H\x1b[?25h", .{ crow, 5 + cur.col }) catch {};

        self.out.writeAll(f.items) catch {};
        self.out.flush() catch {};
    }

    fn buildTranscript(self: *Ui, arena: std.mem.Allocator, cols: usize, now: i64, out: *std.ArrayList(Line)) !void {
        const width = cols -| 4;
        var wrapped: std.ArrayList([]const u8) = .empty;
        for (self.blocks.items, 0..) |*b, bi| {
            if (bi > 0) try out.append(arena, .{ .body = "" });
            switch (b.kind) {
                .welcome => {
                    try out.append(arena, .{ .style = "\x1b[1m", .body = try std.fmt.allocPrint(arena, "✻ llm-multiplex · session {s}", .{b.title}) });
                    const names = try self.agentList(arena);
                    try out.append(arena, .{ .prefix = "  ", .style = "\x1b[2m", .body = try std.fmt.allocPrint(arena, "agents: {s}", .{names}) });
                    try out.append(arena, .{ .prefix = "  ", .style = "\x1b[2m", .body = "type to message every agent · @name for one · /help for commands" });
                },
                .user => {
                    for (b.lines.items, 0..) |l, li| {
                        wrapped.clearRetainingCapacity();
                        try text.wrap(arena, l, width, &wrapped);
                        for (wrapped.items, 0..) |w, wi| {
                            const first = li == 0 and wi == 0;
                            try out.append(arena, .{ .prefix = if (first) "\x1b[1m› \x1b[0m" else "  ", .style = "\x1b[1m", .body = w });
                        }
                    }
                    try out.append(arena, .{ .prefix = "  ", .style = "\x1b[2m", .body = try std.fmt.allocPrint(arena, "→ {s}", .{b.title}) });
                },
                .agent => {
                    var active = false;
                    for (self.agents.items) |*a| if (a.block != null and a.block.? == b.id) {
                        active = a.running(now);
                    };
                    const mark = if (active) spinner[@as(usize, @intCast(@mod(@divTrunc(now, 100), spinner.len)))] else "●";
                    try out.append(arena, .{ .style = try std.fmt.allocPrint(arena, "\x1b[3{d}m\x1b[1m", .{b.colour}), .body = try std.fmt.allocPrint(arena, "{s} {s}{s}", .{ mark, b.title, if (active) "\x1b[0m\x1b[2m  working…" else "" }) });
                    var in_code = false;
                    for (b.lines.items) |l| {
                        if (std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "```")) {
                            in_code = !in_code;
                            continue;
                        }
                        const style: []const u8 = if (in_code) "\x1b[38;5;180m" else if (std.mem.startsWith(u8, l, "#")) "\x1b[1m" else "";
                        wrapped.clearRetainingCapacity();
                        try text.wrap(arena, l, width, &wrapped);
                        for (wrapped.items) |w| try out.append(arena, .{ .prefix = try std.fmt.allocPrint(arena, "\x1b[3{d}m│\x1b[0m ", .{b.colour}), .style = style, .body = w });
                    }
                },
                .notice => {
                    for (b.lines.items) |l| {
                        wrapped.clearRetainingCapacity();
                        try text.wrap(arena, l, width, &wrapped);
                        for (wrapped.items) |w| try out.append(arena, .{ .prefix = "  ", .style = "\x1b[2m", .body = w });
                    }
                },
            }
        }
    }

    fn agentList(self: *Ui, arena: std.mem.Allocator) ![]const u8 {
        var s: std.ArrayList(u8) = .empty;
        for (self.agents.items, 0..) |a, i| {
            if (i > 0) try s.appendSlice(arena, ", ");
            try s.appendSlice(arena, a.name);
        }
        if (s.items.len == 0) try s.appendSlice(arena, "none yet");
        return s.items;
    }

    fn statusLine(self: *Ui, arena: std.mem.Allocator, cols: usize, now: i64) !void {
        const f = &self.frame;
        var used: usize = 1;
        try f.appendSlice(self.gpa, " ");
        for (self.agents.items) |*a| {
            const st = a.state(now);
            const mark = if (a.running(now)) spinner[@as(usize, @intCast(@mod(@divTrunc(now, 100), spinner.len)))] else if (a.question != null) "?" else if (a.dead) "✕" else "○";
            const cost = text.width(mark) + a.name.len + st.len + 5;
            if (used + cost + 12 > cols) break;
            try f.print(self.gpa, "\x1b[3{d}m{s} {s}\x1b[0m\x1b[2m {s}\x1b[0m   ", .{ a.colour, mark, a.name, st });
            used += cost;
        }
        const right: []const u8 = if (self.scroll > 0) try std.fmt.allocPrint(arena, "↑ {d} lines · Esc to jump down", .{self.scroll}) else "/help";
        const gap = cols -| (used + text.width(right) + 1);
        try f.print(self.gpa, "{s}\x1b[2m{s}\x1b[0m\x1b[K", .{ pad(arena, "", gap), right });
    }
};

fn clip(s: []const u8, cols: usize) []const u8 {
    return s[0..text.fit(s, cols)];
}

fn pad(arena: std.mem.Allocator, s: []const u8, cols: usize) []const u8 {
    const w = text.width(s);
    if (w >= cols) return "";
    const p = arena.alloc(u8, cols - w) catch return "";
    @memset(p, ' ');
    return p;
}

fn rep(arena: std.mem.Allocator, s: []const u8, n: usize) []const u8 {
    const out = arena.alloc(u8, s.len * n) catch return "";
    for (0..n) |i| @memcpy(out[i * s.len .. (i + 1) * s.len], s);
    return out;
}

fn nowMs(io: std.Io) i64 {
    const ts = std.Io.Clock.awake.now(io);
    return @intCast(@divTrunc(ts.toNanoseconds(), std.time.ns_per_ms));
}
