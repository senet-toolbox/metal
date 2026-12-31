//! Shows what a build is doing and for how long, in one line that changes:
//!
//!   ⠹ Building 12.3 s  5/8 steps, compiling ryven-backend
//!
//! Zig draws its steps when it writes to a terminal, and tells nobody else. So
//! it gets a terminal of its own here: `Screen` reads the steps from what it
//! draws there, and passes on the rest, such as errors, for the real one.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const ui = @import("techy_spinner.zig");
const Time = @import("Time.zig");
const proc_state = @import("proc_state.zig");
const isatty = @import("posix.zig").isatty;

const can_watch = builtin.os.tag != .windows;
const redraw_ms = 80;

/// Whether there is a terminal to draw the line on. Without one, as in CI,
/// only the start and the end of a build are printed.
pub fn isLive() bool {
    return can_watch and ui.Ansi.enabled and isatty(2);
}

/// What a build is doing now.
pub const Status = struct {
    done: u32 = 0,
    total: u32 = 0,
    /// The first of the things that are running, in words.
    task_buffer: [80]u8 = undefined,
    task_len: usize = 0,
    /// How many others run beside it.
    others: u32 = 0,
    /// `zig build --watch` waits for a change.
    waiting: bool = false,

    pub fn task(self: *const Status) []const u8 {
        return self.task_buffer[0..self.task_len];
    }

    /// Reads one of Zig's drawings: a line for each thing that runs, and what
    /// belongs to it below, behind branches in the terminal's line characters.
    fn read(drawing: []const u8) Status {
        const top = 0;
        var status: Status = .{};
        var lines = std.mem.splitScalar(u8, drawing, '\n');
        while (lines.next()) |raw| {
            var line = raw;
            var depth: usize = top;
            while (true) {
                if (std.mem.startsWith(u8, line, "\x1b(0")) {
                    const end = std.mem.indexOf(u8, line, "\x1b(B") orelse break;
                    line = line[end + 3 ..];
                    depth += 1;
                } else if (std.mem.startsWith(u8, line, "   ")) {
                    line = line[3..];
                    depth += 1;
                } else break;
            }
            line = std.mem.trim(u8, line, " \r");
            // Behind the last line come only commands for the terminal.
            if (line.len == 0 or line[0] == 0x1b) continue;

            const count, const name = splitCount(line);
            if (depth == top and std.mem.eql(u8, name, "steps")) {
                status.done, status.total = count;
            } else if (depth == top and std.mem.startsWith(u8, name, "watching ")) {
                status.waiting = true;
            } else if (depth == top or (depth == 1 and status.total > 0)) {
                status.add(name);
            }
        }
        return status;
    }

    fn add(self: *Status, name: []const u8) void {
        // Zig can draw a step before its name is there.
        for (name) |byte| if (!std.ascii.isPrint(byte)) return;
        if (self.task_len > 0) {
            self.others += 1;
            return;
        }
        const words = describe(name, &self.task_buffer);
        self.task_len = words.len;
    }
};

/// "[3/8] steps" is 3 of 8 and "steps". A count without a total is dropped.
fn splitCount(line: []const u8) struct { [2]u32, []const u8 } {
    const none: [2]u32 = .{ 0, 0 };
    if (line[0] != '[') return .{ none, line };
    const end = std.mem.indexOf(u8, line, "] ") orelse return .{ none, line };
    const name = line[end + 2 ..];
    const slash = std.mem.indexOfScalar(u8, line[0..end], '/') orelse return .{ none, name };
    const done = std.fmt.parseInt(u32, line[1..slash], 10) catch return .{ none, name };
    const total = std.fmt.parseInt(u32, line[slash + 1 .. end], 10) catch return .{ none, name };
    return .{ .{ done, total }, name };
}

/// Zig's name for a step in words: "compile exe app debug native" is
/// "compiling app".
fn describe(name: []const u8, buffer: []u8) []const u8 {
    for ([_][]const u8{ "Compile Configure Script", "Run Configure Script", "Compile Build Script" }) |script| {
        if (std.mem.eql(u8, name, script)) return copy(buffer, "", "reading build.zig");
    }
    if (std.mem.startsWith(u8, name, "Fetch Packages")) return copy(buffer, "", "fetching packages");
    if (std.mem.startsWith(u8, name, "Debouncing")) return "";
    var words = std.mem.tokenizeScalar(u8, name, ' ');
    if (std.mem.eql(u8, words.next() orelse "", "compile") and words.next() != null) {
        if (words.next()) |what| return copy(buffer, "compiling ", what);
    }
    return copy(buffer, "", name);
}

fn copy(buffer: []u8, lead: []const u8, name: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    // Of a name that is too long, what fits.
    writer.print("{s}{s}", .{ lead, name }) catch {};
    return writer.buffered();
}

/// Tells Zig's drawings from the rest of what it writes to a terminal, and
/// how long the build has been running.
pub const Screen = struct {
    gpa: std.mem.Allocator,
    status: Status = .{},
    /// When the build began. Null while Zig waits for a change.
    started: ?i64,
    /// A build ended, and Zig has not said yet that it waits.
    ended: bool = false,
    pending: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,

    const drawing_start = "\x1b[?2026h";
    const drawing_end = "\x1b[?2026l";
    const clear_below = "\x1b[J";
    /// Shows progress in the terminal's tab. Ends with `command_end`.
    const tab_progress = "\x1b]9;4;";
    const command_end = "\x1b\\";

    pub fn deinit(self: *Screen) void {
        self.pending.deinit(self.gpa);
        self.text.deinit(self.gpa);
    }

    /// Takes what Zig wrote and gives back what is not a drawing, valid until
    /// the next call.
    pub fn feed(self: *Screen, bytes: []const u8, now: i64) ![]const u8 {
        self.text.clearRetainingCapacity();
        try self.pending.appendSlice(self.gpa, bytes);
        var rest: []const u8 = self.pending.items;
        while (rest.len > 0) {
            const escape = std.mem.indexOfScalar(u8, rest, 0x1b) orelse rest.len;
            try self.text.appendSlice(self.gpa, rest[0..escape]);
            rest = rest[escape..];
            if (rest.len == 0) break;

            if (std.mem.startsWith(u8, rest, drawing_start)) {
                const stop = std.mem.indexOf(u8, rest, drawing_end) orelse break;
                self.see(.read(rest[drawing_start.len + clear_below.len .. @max(stop, drawing_start.len + clear_below.len)]), now);
                rest = rest[stop + drawing_end.len ..];
            } else if (std.mem.startsWith(u8, rest, tab_progress)) {
                const stop = std.mem.indexOfPos(u8, rest, tab_progress.len, command_end) orelse break;
                rest = rest[stop + command_end.len ..];
            } else if (std.mem.startsWith(u8, rest, clear_below)) {
                rest = rest[clear_below.len..];
            } else {
                const cut = for ([_][]const u8{ drawing_start, tab_progress, clear_below }) |command| {
                    if (std.mem.startsWith(u8, command, rest)) break true;
                } else false;
                if (cut) break;
                try self.text.append(self.gpa, rest[0]);
                rest = rest[1..];
            }
        }
        self.pending.replaceRangeAssumeCapacity(0, self.pending.items.len - rest.len, &.{});
        return self.text.items;
    }

    fn see(self: *Screen, status: Status, now: i64) void {
        self.status = status;
        if (status.waiting) {
            self.started = null;
            self.ended = false;
        } else if (self.started == null and (!self.ended or status.total == 0)) {
            // Right after a build its last drawing can come once more.
            self.started = now;
            self.ended = false;
        }
    }

    /// Call when a build has ended. How long it took, if its start was seen.
    pub fn end(self: *Screen, now: i64) ?i64 {
        const started = self.started orelse return null;
        self.started = null;
        self.ended = true;
        return now - started;
    }
};

/// 87 ms, 12.3 s, or 2 min 5 s.
pub const Duration = struct {
    ms: i64,

    pub fn format(self: Duration, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const ms: u64 = @intCast(@max(self.ms, 0));
        if (ms < 1000) return writer.print("{d} ms", .{ms});
        const s = ms / 1000;
        if (s < 60) return writer.print("{d}.{d} s", .{ s, ms % 1000 / 100 });
        return writer.print("{d} min {d} s", .{ s / 60, s % 60 });
    }
};

/// The line, without its colours in `columns` to spare: a longer one would
/// wrap, and stay behind when the next is drawn.
fn drawLine(writer: *std.Io.Writer, label: []const u8, ms: i64, status: *const Status, spinner: []const u8, columns: usize) !void {
    var tail_buffer: [160]u8 = undefined;
    var tail: std.Io.Writer = .fixed(&tail_buffer);
    if (status.total > 0) try tail.print("{d}/{d} steps", .{ status.done, status.total });
    if (status.task_len > 0) try tail.print("{s}{s}", .{ if (status.total > 0) ", " else "", status.task() });
    if (status.others > 0) try tail.print(" and {d} more", .{status.others});

    var time_buffer: [32]u8 = undefined;
    // Milliseconds would only flicker here.
    const time = if (ms < 1000)
        try std.mem.print(&time_buffer, "0.{d} s", .{@as(u64, @intCast(@max(ms, 0))) / 100})
    else
        try std.mem.print(&time_buffer, "{f}", .{Duration{ .ms = ms }});
    const used = "⠹ ".len - 2 + label.len + 1 + time.len + 2;
    const room = @min(tail.buffered().len, columns -| used -| 1);
    try writer.print("{s}{s}{s} {s}{s} {s}{s}  {s}{s}{s}", .{
        ui.Ansi.bright_cyan, spinner,     ui.Ansi.reset,
        ui.Ansi.bold,        label,       ui.Ansi.reset,
        time,                ui.Ansi.dim, tail.buffered()[0..room],
        ui.Ansi.reset,
    });
}

/// Reads what a build writes and draws the line meanwhile.
pub const Monitor = struct {
    /// Zig's terminal, or a pipe.
    fd: posix.fd_t,
    live: bool,
    label: []const u8,
    screen: Screen,
    /// Set when the program has ended: something it started may still have the
    /// terminal open.
    exited: std.atomic.Value(bool) = .init(false),
    shown: bool = false,
    /// The text so far ends in the middle of a line.
    mid_line: bool = false,
    drawn_at: i64 = 0,
    frame: usize = 0,
    buffer: [16 * 1024]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, fd: posix.fd_t, live: bool, label: []const u8) Monitor {
        return .{ .fd = fd, .live = live, .label = label, .screen = .{ .gpa = gpa, .started = Time.milliTimestamp() } };
    }

    pub fn deinit(self: *Monitor) void {
        self.clear();
        self.screen.deinit();
    }

    /// The next text for the real terminal, which has no line on it then.
    /// Null when the build's program has ended.
    pub fn next(self: *Monitor) ?[]const u8 {
        while (true) {
            var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&fds, redraw_ms) catch return null;
            if (ready == 0 and self.exited.load(.acquire)) return null;
            var text: []const u8 = "";
            if (ready > 0) {
                // Linux reports an error when nothing has the terminal open.
                const len = posix.read(self.fd, &self.buffer) catch 0;
                if (len == 0) return null;
                text = self.screen.feed(self.buffer[0..len], Time.milliTimestamp()) catch return null;
            }
            if (text.len > 0) {
                self.mid_line = text[text.len - 1] != '\n';
                self.clear();
                return text;
            }
            self.draw();
        }
    }

    fn draw(self: *Monitor) void {
        if (!self.live or self.mid_line) return;
        const now = Time.milliTimestamp();
        const started = self.screen.started orelse return self.clear();
        if (now - self.drawn_at < redraw_ms) return;
        self.drawn_at = now;
        self.frame += 1;

        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        const spinner = ui.SpinnerStyle.dots.frames();
        drawLine(&writer, self.label, now - started, &self.screen.status, spinner[self.frame % spinner.len], terminalColumns()) catch return;
        // The cursor goes back to the start, so what others print comes there.
        std.debug.print("{s}\r{s}{s}\r", .{ if (self.shown) "" else ui.Ansi.hide_cursor, ui.Ansi.clear_line, writer.buffered() });
        self.shown = true;
    }

    pub fn clear(self: *Monitor) void {
        if (!self.shown) return;
        self.shown = false;
        std.debug.print("\r{s}{s}", .{ ui.Ansi.clear_line, ui.Ansi.show_cursor });
    }
};

fn terminalColumns() usize {
    var size: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const request: c_int = @bitCast(@as(u32, posix.T.IOCGWINSZ));
    if (std.c.ioctl(2, request, &size) != 0 or size.col == 0) return 80;
    return size.col;
}

/// TIOCSWINSZ, which Zig's std does not have for macOS.
const set_size: u32 = if (builtin.os.tag.isDarwin()) 0x80087467 else posix.T.IOCSWINSZ;

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

/// A terminal that nobody sees: what a program writes to `inner` can be read
/// from `outer`.
pub const Terminal = struct {
    outer: posix.fd_t,
    inner: posix.fd_t,

    pub fn open() !Terminal {
        if (!can_watch) return error.Unsupported;
        const flags: posix.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
        const outer = posix_openpt(@bitCast(posix.O{ .ACCMODE = .RDWR, .NOCTTY = true }));
        if (outer < 0) return error.NoTerminal;
        errdefer close(outer);
        // Or the app that metal starts would keep it open.
        _ = std.c.fcntl(outer, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC));
        if (grantpt(outer) != 0 or unlockpt(outer) != 0) return error.NoTerminal;
        const name = ptsname(outer) orelse return error.NoTerminal;
        const inner = std.c.open(name, flags);
        if (inner < 0) return error.NoTerminal;
        errdefer close(inner);

        // Lines as they are written, not with "\r\n".
        var attributes = try posix.tcgetattr(inner);
        attributes.oflag.OPOST = false;
        try posix.tcsetattr(inner, .NOW, attributes);
        // Zig draws no more than fits; long names are cut here, not there.
        const size: posix.winsize = .{ .row = 40, .col = 200, .xpixel = 0, .ypixel = 0 };
        const request: c_int = @bitCast(set_size);
        if (std.c.ioctl(inner, request, &size) != 0) return error.NoTerminal;
        return .{ .outer = outer, .inner = inner };
    }

    pub fn file(self: Terminal) std.Io.File {
        return .{ .handle = self.inner, .flags = .{ .nonblocking = false } };
    }

    pub fn close(fd: posix.fd_t) void {
        _ = std.c.close(fd);
    }
};

pub const Outcome = struct {
    ok: bool,
    took: Duration,
};

/// Whether these are the words of a Zig build, which does well in a terminal
/// of its own. An app's own build command may want the real one.
pub fn isZigBuild(argv: []const []const u8) bool {
    return argv.len >= 2 and std.mem.eql(u8, argv[0], "zig") and std.mem.eql(u8, argv[1], "build");
}

/// Runs a program to its end behind the line, or with `live` off as it is.
/// Its errors are shown; what to say at the end is left to the caller.
pub fn run(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, label: []const u8, live: bool) !Outcome {
    const started = Time.milliTimestamp();
    const terminal: ?Terminal = if (live and isLive()) Terminal.open() catch null else null;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stderr = if (terminal) |one| .{ .file = one.file() } else .inherit,
    }) catch |err| {
        if (terminal) |one| {
            Terminal.close(one.inner);
            Terminal.close(one.outer);
        }
        return err;
    };
    if (can_watch) proc_state.child_pid.store(child.id.?, .release);
    defer proc_state.child_pid.store(0, .release);

    var monitor: Monitor = undefined;
    var watcher: ?std.Thread = null;
    if (terminal) |one| {
        Terminal.close(one.inner);
        monitor = .init(gpa, one.outer, true, label);
        // Nobody would read what the program writes.
        watcher = std.Thread.spawn(.{}, watch, .{&monitor}) catch |err| {
            child.kill(io);
            Terminal.close(one.outer);
            return err;
        };
    }
    const term = child.wait(io);
    if (watcher) |thread| {
        monitor.exited.store(true, .release);
        thread.join();
        monitor.deinit();
        Terminal.close(terminal.?.outer);
    }
    return .{
        .ok = switch (try term) {
            .exited => |code| code == 0,
            else => false,
        },
        .took = .{ .ms = Time.milliTimestamp() - started },
    };
}

fn watch(monitor: *Monitor) void {
    while (monitor.next()) |text| std.debug.print("{s}", .{text});
}

/// The line for something that says nothing itself, such as Apple's check.
pub const Wait = struct {
    label: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn start(self: *Wait) void {
        if (isLive()) self.thread = std.Thread.spawn(.{}, tick, .{self}) catch null;
    }

    pub fn stop(self: *Wait) void {
        self.done.store(true, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn tick(self: *Wait) void {
        var monitor: Monitor = .init(std.heap.page_allocator, -1, true, self.label);
        defer monitor.deinit();
        while (!self.done.load(.acquire)) {
            monitor.draw();
            Time.sleep(redraw_ms * std.time.ns_per_ms);
        }
    }
};

// What Zig 0.17 writes, from a recording.
const test_start = Screen.drawing_start ++ Screen.clear_below;
const test_reading = test_start ++ "Compile Configure Script\n\x1b]9;4;3\x1b\\\r\x1bM" ++ Screen.drawing_end;
const test_compiling = test_start ++ "[3/8] steps\n\x1b(0tq\x1b(B compile exe ryven-backend debug native\n" ++
    "\x1b(0mq\x1b(B compile exe seed debug native\n\x1b]9;4;1;37\x1b\\\r\x1bM\x1bM\x1bM" ++ Screen.drawing_end;
const test_waiting = test_start ++ "watching 7 directories, 1 processes\n\x1b]9;4;0\x1b\\\r\x1bM" ++ Screen.drawing_end;
const test_change = test_start ++ "Debouncing (Change Detected)\n\x1b]9;4;0\x1b\\\r\x1bM" ++ Screen.drawing_end;

test "Screen takes the steps out of what Zig writes, however it arrives" {
    const written = test_reading ++ test_compiling ++ "\x1b[J\x1b]9;4;0\x1b\\\x1b[1msrc/main.zig:3:1: error: bad\x1b[0m\n" ++ test_compiling;
    for ([_]usize{ written.len, 7, 1 }) |size| {
        var screen: Screen = .{ .gpa = std.testing.allocator, .started = 0 };
        defer screen.deinit();
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(std.testing.allocator);
        var chunks = std.mem.window(u8, written, size, size);
        while (chunks.next()) |chunk| try text.appendSlice(std.testing.allocator, try screen.feed(chunk, 1));
        try std.testing.expectEqualStrings("\x1b[1msrc/main.zig:3:1: error: bad\x1b[0m\n", text.items);
        try std.testing.expectEqualStrings("compiling ryven-backend", screen.status.task());
        try std.testing.expectEqual([3]u32{ 3, 8, 1 }, .{ screen.status.done, screen.status.total, screen.status.others });
    }
}

test "Screen times each build of a Zig that keeps running" {
    var screen: Screen = .{ .gpa = std.testing.allocator, .started = 100 };
    defer screen.deinit();
    _ = try screen.feed(test_reading ++ test_compiling, 200);
    try std.testing.expectEqual(4000, screen.end(4100));
    // The last drawing once more, and then it waits.
    _ = try screen.feed(test_compiling, 4150);
    try std.testing.expectEqual(null, screen.started);
    _ = try screen.feed(test_waiting, 4200);
    try std.testing.expect(screen.status.waiting);
    _ = try screen.feed(test_change, 9000);
    _ = try screen.feed(test_compiling, 9100);
    try std.testing.expectEqual(300, screen.end(9300));
    // One that was too quick to be seen.
    try std.testing.expectEqual(null, screen.end(9400));
    // The next change comes before Zig said that it waits.
    _ = try screen.feed(test_change, 9500);
    try std.testing.expectEqual(200, screen.end(9700));
}

test "a step without a name yet is left out" {
    const status: Status = .read("[0/7] steps\n\x1b(0mq\x1b(B [2863311530/2863311530] \xaa\xaa\xaa\n\x1b]9;4;3\x1b\\");
    try std.testing.expectEqualStrings("", status.task());
    try std.testing.expectEqual(7, status.total);
}

test describe {
    var buffer: [80]u8 = undefined;
    try std.testing.expectEqualStrings("reading build.zig", describe("Run Configure Script", &buffer));
    try std.testing.expectEqualStrings("compiling vapor", describe("compile exe vapor debug wasm32-wasi", &buffer));
    try std.testing.expectEqualStrings("install vapor", describe("install vapor", &buffer));
    try std.testing.expectEqual(80, describe(&@as([120]u8, @splat('x')), &buffer).len);
}

test "the line fits the terminal" {
    const status: Status = .read("[3/8] steps\n\x1b(0mq\x1b(B compile exe ryven-backend debug native\n");
    var buffer: [512]u8 = undefined;
    for ([_]usize{ 0, 30, 200 }, [_][]const u8{
        "⠹ Building 12.3 s  ",
        "⠹ Building 12.3 s  3/8 steps,",
        "⠹ Building 12.3 s  3/8 steps, compiling ryven-backend",
    }) |columns, want| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try drawLine(&writer, "Building", 12345, &status, "⠹", columns);
        // Without the colours.
        var seen: [512]u8 = undefined;
        var len: usize = 0;
        var parts = std.mem.splitScalar(u8, writer.buffered(), 0x1b);
        var first = true;
        while (parts.next()) |part| : (first = false) {
            const visible = if (first) part else part[std.mem.indexOfScalar(u8, part, 'm').? + 1 ..];
            @memcpy(seen[len..][0..visible.len], visible);
            len += visible.len;
        }
        try std.testing.expectEqualStrings(want, seen[0..len]);
        if (columns > 0) try std.testing.expect(try std.unicode.utf8CountCodepoints(want) < columns);
    }
}

test Duration {
    var buffer: [32]u8 = undefined;
    for ([_]i64{ 40, 12345, 59999, 125000 }, [_][]const u8{ "40 ms", "12.3 s", "59.9 s", "2 min 5 s" }) |ms, text| {
        try std.testing.expectEqualStrings(text, try std.mem.print(&buffer, "{f}", .{Duration{ .ms = ms }}));
    }
}

test "run shows a program's errors and says how it ended" {
    if (!can_watch) return;
    const io = std.testing.io;
    try std.testing.expect((try run(std.testing.allocator, io, &.{"true"}, "Building", false)).ok);
    try std.testing.expect(!(try run(std.testing.allocator, io, &.{"false"}, "Building", false)).ok);
}

test Terminal {
    if (!can_watch) return;
    const terminal: Terminal = try .open();
    defer Terminal.close(terminal.outer);
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "sh", "-c", "test -t 2 && echo yes >&2" },
        .stderr = .{ .file = terminal.file() },
    });
    var monitor: Monitor = .init(std.testing.allocator, terminal.outer, false, "");
    defer monitor.deinit();
    try std.testing.expectEqualStrings("yes\n", monitor.next().?);
    _ = try child.wait(std.testing.io);
    Terminal.close(terminal.inner);
    monitor.exited.store(true, .release);
    try std.testing.expectEqual(null, monitor.next());
}
