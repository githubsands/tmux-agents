//! Building the multiplex window with stock tmux commands: one pane per agent
//! side by side in window "agents", each tagged @llm-agent=<name> and piped to
//! a feed file, plus the full-width control pane at the bottom.
const std = @import("std");
const Tmux = @import("tmux.zig").Tmux;
const shellQuote = @import("tmux.zig").shellQuote;
const Spec = @import("spec.zig").Spec;

pub const window_name = "agents";

/// "<session>:agents"
pub fn windowTarget(gpa: std.mem.Allocator, session: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "={s}:{s}", .{ session, window_name });
}

/// Directory holding each agent's feed file: $TMPDIR/llm-multiplex/<session>.
pub fn feedDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, session: []const u8) ![]u8 {
    const tmp = env.get("TMPDIR") orelse "/tmp";
    return std.fmt.allocPrint(gpa, "{s}/llm-multiplex/{s}", .{ std.mem.trimEnd(u8, tmp, "/"), session });
}

/// Feed file of one agent.
pub fn feedPath(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}.log", .{ dir, name });
}

/// Start an agent pane. With `split_from` null the session is created with
/// it; otherwise the pane is split off `split_from` and the agent row is
/// evened out. Returns the new pane id (caller frees).
pub fn addAgent(
    tmux: *Tmux,
    io: std.Io,
    session: []const u8,
    spec: Spec,
    dir: []const u8,
    split_from: ?[]const u8,
) ![]u8 {
    const gpa = tmux.gpa;
    const out = if (split_from) |from|
        try tmux.run(&.{ "split-window", "-h", "-d", "-t", from, "-P", "-F", "#{pane_id}", spec.command })
    else
        try tmux.run(&.{ "new-session", "-d", "-s", session, "-n", window_name, "-x", "240", "-y", "60", "-P", "-F", "#{pane_id}", spec.command });
    defer gpa.free(out);
    const pane = try gpa.dupe(u8, std.mem.trim(u8, out, " \r\n"));
    errdefer gpa.free(pane);

    if (split_from == null) {
        const win = try windowTarget(gpa, session);
        defer gpa.free(win);
        // Keep a finished agent's pane open so its last output stays visible.
        try tmux.exec(&.{ "set-option", "-w", "-t", win, "remain-on-exit", "on" });
    }
    try tmux.exec(&.{ "set-option", "-p", "-t", pane, "@llm-agent", spec.name });

    // Start each agent's feed empty, then copy everything it prints into it.
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = try feedPath(gpa, dir, spec.name);
    defer gpa.free(path);
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const quoted = try shellQuote(gpa, path);
    defer gpa.free(quoted);
    const pipe = try std.fmt.allocPrint(gpa, "cat >> {s}", .{quoted});
    defer gpa.free(pipe);
    try tmux.exec(&.{ "pipe-pane", "-o", "-t", pane, pipe });

    if (split_from != null) try tmux.exec(&.{ "select-layout", "-E", "-t", pane });
    return pane;
}
