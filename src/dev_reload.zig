//! Tells the pages `metal vapor run` serves when to reload.
//!
//! Each page asks, a few times a second (dev_reload.js), and is answered with
//! the state of the last build. So any number of tabs are right, a page that
//! was loaded or away while a build ended finds out, and one from an earlier
//! run of metal does too.

const std = @import("std");
const Time = @import("Time.zig");

const State = enum(u2) { ready, building, failed };

const Now = packed struct(u64) {
    state: State = .ready,
    /// How many builds there were to load.
    builds: u62 = 0,
};

var now: std.atomic.Value(u64) = .init(@bitCast(Now{}));
/// Which run of metal this is.
var run: i64 = 0;

/// Before the server starts. `builds_first` when the first build is still to
/// come: a page from an earlier run then waits for it.
pub fn start(builds_first: bool) void {
    run = Time.milliTimestamp();
    now.store(@bitCast(Now{ .state = if (builds_first) .building else .ready }), .release);
}

/// Takes the watcher's words: "reloading", "refresh" and "failed".
pub fn tell(message: []const u8) void {
    var next: Now = @bitCast(now.load(.acquire));
    if (std.mem.eql(u8, message, "refresh")) {
        next = .{ .state = .ready, .builds = next.builds + 1 };
    } else {
        next.state = if (std.mem.eql(u8, message, "reloading")) .building else .failed;
    }
    now.store(@bitCast(next), .release);
}

pub fn answer(buffer: *[64]u8) []const u8 {
    const current: Now = @bitCast(now.load(.acquire));
    return std.fmt.bufPrint(buffer, "{d}.{d} {t}", .{ run, current.builds, current.state }) catch unreachable;
}

/// `html` with the script at the end of its body. The page loads the program
/// after this, so a build that ends in between is loaded twice, not missed.
pub fn inject(gpa: std.mem.Allocator, html: []const u8) ![]u8 {
    const at = std.mem.lastIndexOf(u8, html, "</body>") orelse html.len;
    const current: Now = @bitCast(now.load(.acquire));
    return std.fmt.allocPrint(gpa, "{s}<script>{s}(\"{d}.{d}\");</script>\n{s}", .{
        html[0..at],
        std.mem.trimEnd(u8, @embedFile("dev_reload.js"), "\n"),
        run,
        current.builds,
        html[at..],
    });
}

test "a page learns of every build, and of those that fail" {
    now.store(@bitCast(Now{}), .release);
    run = 7;
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("7.0 ready", answer(&buffer));
    tell("reloading");
    try std.testing.expectEqualStrings("7.0 building", answer(&buffer));
    tell("failed");
    try std.testing.expectEqualStrings("7.0 failed", answer(&buffer));
    tell("refresh");
    tell("refresh");
    try std.testing.expectEqualStrings("7.2 ready", answer(&buffer));

    const html = try inject(std.testing.allocator, "<body><p></p></body></html>");
    defer std.testing.allocator.free(html);
    try std.testing.expect(std.mem.startsWith(u8, html, "<body><p></p><script>"));
    try std.testing.expect(std.mem.endsWith(u8, html, "(\"7.2\");</script>\n</body></html>"));
}
