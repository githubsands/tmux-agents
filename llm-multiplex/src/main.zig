//! llm-multiplex: run several CLI agents (claude, codex, gemini, ...) as panes
//! of one tmux window, driven from an interactive frontend in a control pane.
//!
//!   llm-multiplex [-s session] [-L socket] [agent ...]
//!     agent = name | name:command      (default: claude codex gemini)
//!
//! Uses only stock tmux commands; works with the tmux-agents fork or stock tmux.
const std = @import("std");
const spec = @import("spec.zig");
const session = @import("session.zig");
const tmux_mod = @import("tmux.zig");
const control = @import("control.zig");
const Tmux = tmux_mod.Tmux;

const usage =
    \\usage: llm-multiplex [-s session] [-L socket] [agent ...]
    \\
    \\  agent        name, or name:command (default: claude codex gemini)
    \\  -s session   tmux session name (default: multiplex)
    \\  -L socket    tmux socket name (default: tmux's own)
    \\  -h           show this help
    \\
    \\Each agent runs in its own pane of window "agents"; the bottom pane is the
    \\interactive frontend: type to prompt every agent, @name to prompt one,
    \\/help for commands. If the session exists, llm-multiplex attaches to it.
    \\Set LLM_MULTIPLEX_TMUX to use another tmux binary.
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    const args = try init.minimal.args.toSlice(arena);

    var session_name: []const u8 = "multiplex";
    var socket: ?[]const u8 = null;
    var is_control = false;
    var specs: std.ArrayList(spec.Spec) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "-L")) {
            i += 1;
            if (i == args.len) fail("{s} needs a value\n{s}", .{ a, usage });
            if (a[1] == 's') session_name = args[i] else socket = args[i];
        } else if (std.mem.eql(u8, a, "--control")) {
            is_control = true;
        } else if (a.len > 0 and a[0] == '-') {
            fail("unknown option {s}\n{s}", .{ a, usage });
        } else {
            const s = spec.parse(a) catch |err| fail("bad agent '{s}': {s} (use name or name:command)", .{ a, @errorName(err) });
            for (specs.items) |other| if (std.mem.eql(u8, other.name, s.name)) fail("agent name '{s}' used twice", .{s.name});
            try specs.append(arena, s);
        }
    }
    if (!spec.validName(session_name)) fail("session name '{s}': use letters, digits, '-' and '_'", .{session_name});
    if (specs.items.len == 0) {
        for ([_][]const u8{ "claude", "codex", "gemini" }) |n| try specs.append(arena, .{ .name = n, .command = n });
    }

    var tmux: Tmux = .{
        .gpa = gpa,
        .io = io,
        .bin = env.get("LLM_MULTIPLEX_TMUX") orelse "tmux",
        .socket = socket,
    };
    const feed_dir = try session.feedDir(arena, env, session_name);

    if (is_control) return runControl(gpa, io, &tmux, session_name, feed_dir, env);
    try launch(arena, io, &tmux, session_name, socket, feed_dir, specs.items, env);
}

fn runControl(gpa: std.mem.Allocator, io: std.Io, tmux: *Tmux, name: []const u8, feed_dir: []u8, env: *const std.process.Environ.Map) !void {
    var out_buf: [16 * 1024]u8 = undefined;
    var out: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    var ui: control.Ui = .{
        .gpa = gpa,
        .io = io,
        .tmux = tmux,
        .session_name = name,
        .window = try session.windowTarget(gpa, name),
        .feed_dir = feed_dir,
        .self_pane = env.get("TMUX_PANE"),
        .out = &out.interface,
    };
    try ui.run();
}

fn launch(
    arena: std.mem.Allocator,
    io: std.Io,
    tmux: *Tmux,
    name: []const u8,
    socket: ?[]const u8,
    feed_dir: []const u8,
    specs: []const spec.Spec,
    env: *const std.process.Environ.Map,
) !void {
    const target = try std.fmt.allocPrint(arena, "={s}", .{name});
    const exists = if (tmux.exec(&.{ "has-session", "-t", target })) true else |_| false;

    if (!exists) {
        // Agent panes, side by side.
        var last: ?[]u8 = null;
        for (specs) |s| {
            const pane = session.addAgent(tmux, io, name, s, feed_dir, last) catch |err|
                fail("could not start agent {s}: {s} ({s})", .{ s.name, tmux_mod.last_error, @errorName(err) });
            last = pane;
        }

        // The frontend: this same binary in control mode, full width at the bottom.
        const self_exe = try std.process.executablePathAlloc(io, arena);
        var cmd: std.ArrayList(u8) = .empty;
        try cmd.appendSlice(arena, try tmux_mod.shellQuote(arena, self_exe));
        try cmd.appendSlice(arena, " --control -s ");
        try cmd.appendSlice(arena, try tmux_mod.shellQuote(arena, name));
        if (socket) |sock| {
            try cmd.appendSlice(arena, " -L ");
            try cmd.appendSlice(arena, try tmux_mod.shellQuote(arena, sock));
        }
        if (env.get("LLM_MULTIPLEX_TMUX")) |bin| {
            try cmd.appendSlice(arena, " ; exit");
            // Pass the tmux binary on to the control pane.
            cmd.items = try std.fmt.allocPrint(arena, "LLM_MULTIPLEX_TMUX={s} {s}", .{ try tmux_mod.shellQuote(arena, bin), cmd.items[0 .. cmd.items.len - " ; exit".len] });
        }
        const window = try session.windowTarget(arena, name);
        const control_pane = tmux.run(&.{ "split-window", "-v", "-f", "-l", "35%", "-t", window, "-P", "-F", "#{pane_id}", cmd.items }) catch |err|
            fail("could not start the control pane: {s} ({s})", .{ tmux_mod.last_error, @errorName(err) });
        const cp = std.mem.trim(u8, control_pane, " \r\n");
        try tmux.exec(&.{ "set-option", "-p", "-t", cp, "@llm-control", "1" });
        try tmux.exec(&.{ "select-pane", "-t", cp });
    }

    // Attach (or switch, from inside tmux on the same server).
    if (env.get("TMUX") != null and socket == null) {
        try tmux.exec(&.{ "switch-client", "-t", target });
        return;
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, tmux.bin);
    if (socket) |sock| try argv.appendSlice(arena, &.{ "-L", sock });
    try argv.appendSlice(arena, &.{ "attach-session", "-t", target });
    var attach_env = try env.clone(arena);
    _ = attach_env.swapRemove("TMUX"); // allow attaching to another server from inside tmux
    const err = std.process.replace(io, .{ .argv = argv.items, .environ_map = &attach_env });
    fail("could not attach: {s}", .{@errorName(err)});
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("llm-multiplex: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

test {
    _ = spec;
    _ = @import("feed.zig");
    _ = tmux_mod;
    _ = control;
    _ = @import("text.zig");
    _ = @import("term.zig");
    _ = @import("editor.zig");
    _ = @import("dialog.zig");
    _ = @import("screen.zig");
}
