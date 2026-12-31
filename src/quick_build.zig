//! Keeps `zig build -Ddev -fincremental --watch` running for `metal vapor run`.
//!
//! Zig stays in memory, notices changes itself and rebuilds only what they
//! touch, which takes a fraction of a second. This starts it, reads what it
//! prints and reports every build that ends.

const std = @import("std");
const builtin = @import("builtin");
const proc_state = @import("proc_state.zig");
const build_progress = @import("build_progress.zig");
const Time = @import("Time.zig");

/// What vapor's `addDevOption` in an app's build.zig understands.
const command = [_][]const u8{ "zig", "build", "-Ddev", "-fincremental", "--watch", "--summary", "line", "--color" };

/// Whether an app with this build.zig can be built this way.
pub fn isSupportedBy(build_zig: []const u8) bool {
    return std.mem.indexOf(u8, build_zig, "addDevOption(") != null;
}

/// One build that ended.
pub const Result = struct {
    ok: bool,
    /// What Zig printed, i.e. the errors. Valid until the next `Parser.next`.
    output: []const u8,
    /// Null when it was over before Zig said that it had begun.
    took: ?build_progress.Duration = null,
};

/// Cuts Zig's output into builds. Each ends with a line such as
/// "Build Summary: 5/7 steps succeeded (1 failed)".
pub const Parser = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    /// How much of `text` the last result took.
    used: usize = 0,

    pub fn deinit(self: *Parser) void {
        self.text.deinit(self.gpa);
    }

    pub fn feed(self: *Parser, bytes: []const u8) !void {
        try self.text.appendSlice(self.gpa, bytes);
    }

    pub fn next(self: *Parser) ?Result {
        self.dropUsed();
        const text = self.text.items;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, "Build Summary:")) |at| {
            const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return null;
            from = end + 1;
            const line = text[at..end];
            // Not an error message that quotes the words.
            if (std.mem.indexOf(u8, line, "steps succeeded") == null) continue;
            const start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |newline| newline + 1 else 0;
            self.used = end + 1;
            return .{
                .ok = std.mem.indexOf(u8, line, "failed") == null,
                .output = std.mem.trim(u8, text[0..start], " \r\n"),
            };
        }
        return null;
    }

    /// What came after the last build: why Zig quit, once it has.
    pub fn rest(self: *Parser) []const u8 {
        self.dropUsed();
        return std.mem.trim(u8, self.text.items, " \r\n");
    }

    fn dropUsed(self: *Parser) void {
        self.text.replaceRangeAssumeCapacity(0, self.used, &.{});
        self.used = 0;
    }
};

pub const Event = union(enum) {
    built: Result,
    /// Zig quit, which it does when build.zig does not compile. It prints why.
    quit: []const u8,
};

pub const QuickBuild = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    color: bool,
    /// Show the steps and the time while it builds.
    live: bool = false,
    context: *anyopaque,
    /// Called from the thread that reads Zig's output.
    report: *const fn (context: *anyopaque, event: Event) void,

    child: std.process.Child = undefined,
    /// Where Zig's output comes from: a terminal of its own, or a pipe.
    terminal: ?build_progress.Terminal = null,
    reader: ?std.Thread = null,
    alive: std.atomic.Value(bool) = .init(false),
    /// `stop` ends Zig; that is not an event.
    stopping: std.atomic.Value(bool) = .init(false),
    /// How many events there have been.
    reported: std.atomic.Value(u32) = .init(0),

    /// Starts Zig, again if it was running.
    pub fn start(self: *QuickBuild) !void {
        self.stop();
        self.stopping.store(false, .release);
        const argv = command ++ [_][]const u8{if (self.color) "on" else "off"};
        const terminal: ?build_progress.Terminal = if (self.live) build_progress.Terminal.open() catch null else null;
        errdefer if (terminal) |one| build_progress.Terminal.close(one.outer);
        defer if (terminal) |one| build_progress.Terminal.close(one.inner);
        self.terminal = terminal;
        self.child = try std.process.spawn(self.io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stderr = if (terminal) |one| .{ .file = one.file() } else .pipe,
            // Zig starts compilers that it does not take along when it is
            // killed. In a group of their own they all go at once.
            .pgid = if (builtin.os.tag == .windows) null else 0,
        });
        proc_state.build_group.store(if (builtin.os.tag == .windows) 0 else self.child.id.?, .release);
        self.alive.store(true, .release);
        self.reader = std.Thread.spawn(.{}, readOutput, .{self}) catch |err| {
            self.kill();
            self.reap();
            return err;
        };
    }

    pub fn stop(self: *QuickBuild) void {
        const reader = self.reader orelse return;
        self.stopping.store(true, .release);
        self.kill();
        reader.join();
        self.reader = null;
    }

    fn kill(self: *QuickBuild) void {
        if (builtin.os.tag == .windows) {
            if (self.alive.load(.acquire)) self.child.kill(self.io);
            return;
        }
        const group = proc_state.build_group.load(.acquire);
        if (group > 0) _ = std.c.kill(-group, std.posix.system.SIG.TERM);
    }

    fn reap(self: *QuickBuild) void {
        // First, so that nothing signals a group that is no longer this one.
        proc_state.build_group.store(0, .release);
        _ = self.child.wait(self.io) catch {};
        self.alive.store(false, .release);
    }

    fn readOutput(self: *QuickBuild) void {
        var parser: Parser = .{ .gpa = self.gpa };
        defer parser.deinit();
        if (builtin.os.tag == .windows) {
            self.readPipe(&parser);
        } else {
            const fd = if (self.terminal) |one| one.outer else self.child.stderr.?.handle;
            var monitor: build_progress.Monitor = .init(self.gpa, fd, self.terminal != null, "Building");
            defer monitor.deinit();
            while (monitor.next()) |text| {
                parser.feed(text) catch break;
                while (parser.next()) |result| {
                    var built = result;
                    if (monitor.screen.end(Time.milliTimestamp())) |ms| built.took = .{ .ms = ms };
                    self.tell(.{ .built = built });
                }
            }
        }
        // Whatever Zig left running.
        self.kill();
        self.reap();
        if (self.terminal) |one| build_progress.Terminal.close(one.outer);
        self.terminal = null;
        self.tell(.{ .quit = parser.rest() });
    }

    fn readPipe(self: *QuickBuild, parser: *Parser) void {
        var buffer: [16 * 1024]u8 = undefined;
        var stderr = self.child.stderr.?.reader(self.io, &buffer);
        while (true) {
            stderr.interface.fill(1) catch return;
            const bytes = stderr.interface.buffered();
            parser.feed(bytes) catch return;
            stderr.interface.toss(bytes.len);
            while (parser.next()) |result| self.tell(.{ .built = result });
        }
    }

    fn tell(self: *QuickBuild, event: Event) void {
        if (self.stopping.load(.acquire)) return;
        self.report(self.context, event);
        _ = self.reported.fetchAdd(1, .release);
    }
};

test isSupportedBy {
    try std.testing.expect(isSupportedBy("    vapor_build.addDevOption(b, exe);\n"));
    try std.testing.expect(!isSupportedBy("    b.installArtifact(exe);\n"));
}

test "Parser cuts the output into builds, however it arrives" {
    const output =
        "Build Summary: 6/6 steps succeeded\n\n" ++
        "src/main.zig:3:1: error: bad\n\n\x1b[1mBuild Summary:\x1b[0m 3/6 steps succeeded (\x1b[31m1 failed\x1b[0m)\n" ++
        "a \"Build Summary: \" of the app's own\nBuild Summary: 6/6 steps succeeded\n" ++
        "build.zig:1:1: error: worse\n";
    // Whole, and a byte at a time.
    for ([_]usize{ output.len, 1 }) |size| {
        var parser: Parser = .{ .gpa = std.testing.allocator };
        defer parser.deinit();
        var oks: [3]bool = undefined;
        var count: usize = 0;
        var chunks = std.mem.window(u8, output, size, size);
        while (chunks.next()) |chunk| {
            try parser.feed(chunk);
            while (parser.next()) |result| {
                const want: []const u8 = switch (count) {
                    0 => "",
                    1 => "src/main.zig:3:1: error: bad",
                    else => "a \"Build Summary: \" of the app's own",
                };
                try std.testing.expectEqualStrings(want, result.output);
                oks[count] = result.ok;
                count += 1;
            }
        }
        try std.testing.expectEqual(3, count);
        try std.testing.expectEqual([3]bool{ true, false, true }, oks);
        try std.testing.expectEqualStrings("build.zig:1:1: error: worse", parser.rest());
    }
}
