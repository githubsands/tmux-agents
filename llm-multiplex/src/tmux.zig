//! Run tmux commands: `tmux [-L socket] args...`, returning stdout.
const std = @import("std");

pub const Tmux = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The tmux binary (LLM_MULTIPLEX_TMUX, default "tmux").
    bin: []const u8,
    /// Optional socket name (-L).
    socket: ?[]const u8,

    pub const Error = error{TmuxFailed} || std.process.RunError || std.mem.Allocator.Error;

    /// Run a tmux command. Returns its stdout (caller frees); a non-zero exit
    /// is error.TmuxFailed, with tmux's message in `last_error`.
    pub fn run(self: *Tmux, args: []const []const u8) Error![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.append(self.gpa, self.bin);
        if (self.socket) |s| try argv.appendSlice(self.gpa, &.{ "-L", s });
        try argv.appendSlice(self.gpa, args);

        const result = try std.process.run(self.gpa, self.io, .{ .argv = argv.items });
        defer self.gpa.free(result.stderr);
        if (!result.term.success()) {
            const msg = std.mem.trim(u8, result.stderr, " \t\r\n");
            const n = @min(msg.len, last_error_buf.len);
            @memcpy(last_error_buf[0..n], msg[0..n]);
            last_error = last_error_buf[0..n];
            self.gpa.free(result.stdout);
            return error.TmuxFailed;
        }
        return result.stdout;
    }

    /// Run a tmux command and ignore its output.
    pub fn exec(self: *Tmux, args: []const []const u8) Error!void {
        self.gpa.free(try self.run(args));
    }
};

var last_error_buf: [512]u8 = undefined;
/// tmux's error message from the last failed command.
pub var last_error: []const u8 = "";

/// Quote a string for /bin/sh using single quotes.
pub fn shellQuote(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '\'');
    for (s) |c| {
        if (c == '\'') try out.appendSlice(gpa, "'\\''") else try out.append(gpa, c);
    }
    try out.append(gpa, '\'');
    return out.toOwnedSlice(gpa);
}

test "shellQuote" {
    const q = try shellQuote(std.testing.allocator, "it's here");
    defer std.testing.allocator.free(q);
    try std.testing.expectEqualStrings("'it'\\''s here'", q);
}
