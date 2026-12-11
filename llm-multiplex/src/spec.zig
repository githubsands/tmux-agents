//! Agent specs: "name" (the command is the name) or "name:command".
const std = @import("std");

pub const Spec = struct {
    name: []const u8,
    command: []const u8,
};

pub const Error = error{ EmptyName, BadName, EmptyCommand };

/// Parse "name" or "name:command". The result borrows from `text`.
pub fn parse(text: []const u8) Error!Spec {
    const colon = std.mem.indexOfScalar(u8, text, ':');
    const name = std.mem.trim(u8, if (colon) |i| text[0..i] else text, " \t");
    const command = std.mem.trim(u8, if (colon) |i| text[i + 1 ..] else name, " \t");
    if (name.len == 0) return error.EmptyName;
    if (!validName(name)) return error.BadName;
    if (command.len == 0) return error.EmptyCommand;
    return .{ .name = name, .command = command };
}

/// Names are used in file paths and as @name targets: letters, digits, '-' and '_'.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

test "name only" {
    const s = try parse("claude");
    try std.testing.expectEqualStrings("claude", s.name);
    try std.testing.expectEqualStrings("claude", s.command);
}

test "name and command" {
    const s = try parse("opus:claude --model opus");
    try std.testing.expectEqualStrings("opus", s.name);
    try std.testing.expectEqualStrings("claude --model opus", s.command);
}

test "command may contain colons" {
    const s = try parse("local:ollama run qwen3:8b");
    try std.testing.expectEqualStrings("local", s.name);
    try std.testing.expectEqualStrings("ollama run qwen3:8b", s.command);
}

test "bad specs" {
    try std.testing.expectError(error.EmptyName, parse(":bash"));
    try std.testing.expectError(error.BadName, parse("a b:bash"));
    try std.testing.expectError(error.EmptyCommand, parse("x:"));
}
