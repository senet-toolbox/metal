//! `metal vapor update` and `metal reverb update`: move the app in this folder
//! to another version of what it is built on.
//!
//! `zig fetch --save` does the work and writes build.zig.zon. What it cannot
//! say is which version to fetch: that is read from what the app has now.

const std = @import("std");
const MetalUI = @import("metal_ui.zig");

const Ansi = MetalUI.Ansi;
const Allocator = std.mem.Allocator;

pub const Package = enum {
    vapor,
    reverb,

    fn repository(package: Package) []const u8 {
        return switch (package) {
            inline else => |one| "https://github.com/senet-toolbox/" ++ @tagName(one),
        };
    }
};

const zon_path = "build.zig.zon";

pub const Result = enum { ok, usage, failure };

/// Moves the app to `wanted`: a version, branch or commit. Without one it goes
/// on with what the app follows, a branch or the releases.
pub fn run(gpa: Allocator, io: std.Io, package: Package, wanted: ?[]const u8) !Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = @tagName(package);

    const now = dependency(arena, io, name) catch |err| {
        switch (err) {
            error.FileNotFound => MetalUI.printError("No build.zig.zon here", "run this in the app's folder"),
            error.NotFound => {
                MetalUI.printError(try std.fmt.allocPrint(arena, "No {s} in build.zig.zon", .{name}), "nothing to update");
                hint("Add it with:", try std.fmt.allocPrint(arena, "metal {s} add {s}", .{ name, name }));
            },
            else => |other| return other,
        }
        return .failure;
    };
    const url = switch (now) {
        .url => |url| url,
        .path => |path| {
            MetalUI.printError(try std.fmt.allocPrint(arena, "This app uses a local {s}", .{name}), path);
            hint("Update it there:", "git pull");
            return .failure;
        },
    };
    const from: Pin = .of(url);

    const target = if (wanted) |ref| try refName(arena, ref) else switch (from.follows) {
        .branch => |branch| branch,
        .release => |version| newest: {
            MetalUI.printStep("Checking", try std.fmt.allocPrint(arena, "{s}'s newest version", .{name}));
            const tags = output(arena, io, &.{ "git", "ls-remote", "--tags", "--refs", package.repository() }) catch null;
            const found = newestTag(tags orelse "") orelse {
                MetalUI.printError("Update failed", "could not read the versions (is git installed and github.com reachable?)");
                return .failure;
            };
            // The app may be on one that is not out yet.
            const order = version.order(found);
            if (order != .lt) {
                MetalUI.printSuccess("Up to date", try std.fmt.allocPrint(arena, "{s} {f}", .{ name, version }));
                std.debug.print("\n", .{});
                return .ok;
            }
            break :newest try std.fmt.allocPrint(arena, "v{f}", .{found});
        },
        // It could be on any branch, so where "newer" is cannot be known.
        .nothing => {
            MetalUI.printError(try std.fmt.allocPrint(arena, "This app is fixed to one commit of {s}", .{name}), from.short());
            hint("Say what to move to, a version, branch or commit:", try std.fmt.allocPrint(arena, "metal {s} update main", .{name}));
            return .usage;
        },
    };

    MetalUI.printStep("Fetching", try std.fmt.allocPrint(arena, "{s} {s}", .{ name, target }));
    const fetched = try std.process.run(arena, io, .{
        .argv = &.{
            "zig",
            "fetch",
            try std.fmt.allocPrint(arena, "--save={s}", .{name}),
            try std.fmt.allocPrint(arena, "git+{s}#{s}", .{ package.repository(), target }),
        },
    });
    if (fetched.term != .exited or fetched.term.exited != 0) {
        MetalUI.printError("Update failed", "build.zig.zon was not changed");
        std.debug.print("  {s}{s}{s}\n\n", .{ Ansi.dim, std.mem.trim(u8, fetched.stderr, " \n"), Ansi.reset });
        return .failure;
    }

    const to: Pin = switch (try dependency(arena, io, name)) {
        .url => |new| .of(new),
        .path => unreachable,
    };
    if (from.isSame(to)) {
        MetalUI.printSuccess("Up to date", try std.fmt.allocPrint(arena, "{s} {f}", .{ name, to }));
    } else {
        MetalUI.printSuccess("Updated", try std.fmt.allocPrint(arena, "{s} {f} → {f}", .{ name, from, to }));
        if (package == .vapor) if (from.major()) |old| if (to.major()) |new| if (new > old) {
            hint("A new major version needs changes in your app, listed in:", "https://github.com/senet-toolbox/vapor/blob/main/CHANGELOG.md");
            if (new >= 4 and old < 4) hint("Vapor 4 needs", "Zig 0.17.0");
        };
    }
    std.debug.print("\n", .{});
    return .ok;
}

fn hint(what: []const u8, command: []const u8) void {
    std.debug.print("  {s}{s}{s} {s}{s}{s}\n\n", .{ Ansi.dim, what, Ansi.reset, Ansi.bright_white, command, Ansi.reset });
}

fn output(arena: Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, io, .{ .argv = argv });
    if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
    return result.stdout;
}

/// A version may be written without its "v".
fn refName(arena: Allocator, name: []const u8) ![]const u8 {
    if (std.SemanticVersion.parse(name)) |_| return std.fmt.allocPrint(arena, "v{s}", .{name}) else |_| return name;
}

fn versionOf(tag: []const u8) ?std.SemanticVersion {
    if (!std.mem.startsWith(u8, tag, "v")) return null;
    return std.SemanticVersion.parse(tag[1..]) catch null;
}

/// The highest version in what `git ls-remote --tags` prints, previews left out.
fn newestTag(list: []const u8) ?std.SemanticVersion {
    var newest: ?std.SemanticVersion = null;
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        const marker = "refs/tags/";
        const at = std.mem.indexOf(u8, line, marker) orelse continue;
        const version = versionOf(line[at + marker.len ..]) orelse continue;
        if (version.pre != null) continue;
        if (newest == null or version.order(newest.?) == .gt) newest = version;
    }
    return newest;
}

/// Which version a URL in build.zig.zon names.
const Pin = struct {
    /// Empty when the URL names only a tag.
    commit: []const u8 = "",
    follows: union(enum) { release: std.SemanticVersion, branch: []const u8, nothing } = .nothing,

    fn of(url: []const u8) Pin {
        var pin: Pin = .{};
        const hash = std.mem.indexOfScalar(u8, url, '#') orelse url.len;
        const after = if (hash < url.len) url[hash + 1 ..] else "";
        if (isCommit(after)) pin.commit = after;
        const ref = ref: {
            // `zig fetch` keeps the name it was given beside the commit.
            if (std.mem.indexOf(u8, url[0..hash], "?ref=")) |at| break :ref url[at + "?ref=".len .. hash];
            if (after.len > 0 and pin.commit.len == 0) break :ref after;
            const archive = "/archive/";
            const at = std.mem.indexOf(u8, url, archive) orelse break :ref "";
            var name = url[at + archive.len ..];
            for ([_][]const u8{ ".tar.gz", ".zip" }) |ending| {
                if (std.mem.endsWith(u8, name, ending)) name = name[0 .. name.len - ending.len];
            }
            for ([_][]const u8{ "refs/tags/", "refs/heads/" }) |kind| {
                if (std.mem.startsWith(u8, name, kind)) name = name[kind.len..];
            }
            break :ref name;
        };
        if (isCommit(ref)) {
            pin.commit = ref;
        } else if (versionOf(ref)) |version| {
            pin.follows = .{ .release = version };
        } else if (ref.len > 0 and !std.mem.eql(u8, ref, "HEAD")) {
            pin.follows = .{ .branch = ref };
        }
        return pin;
    }

    fn isCommit(name: []const u8) bool {
        if (name.len != 40) return false;
        for (name) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }

    fn short(self: *const Pin) []const u8 {
        return self.commit[0..@min(7, self.commit.len)];
    }

    fn isSame(self: Pin, other: Pin) bool {
        if (self.commit.len > 0 and other.commit.len > 0) return std.mem.eql(u8, self.commit, other.commit);
        return self.follows == .release and other.follows == .release and self.follows.release.order(other.follows.release) == .eq;
    }

    fn major(self: *const Pin) ?usize {
        return if (self.follows == .release) self.follows.release.major else null;
    }

    pub fn format(self: Pin, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.follows) {
            .release => |version| try writer.print("{f}", .{version}),
            .branch => |branch| try writer.print("{s} {s}", .{ branch, self.short() }),
            .nothing => try writer.writeAll(if (self.commit.len > 0) self.short() else "(no version)"),
        }
    }
};

const Dependency = union(enum) { url: []const u8, path: []const u8 };

/// The app's entry for `name`.
fn dependency(arena: Allocator, io: std.Io, name: []const u8) !Dependency {
    const source = try std.Io.Dir.cwd().readFileAllocOptions(io, zon_path, arena, .limited(1 << 20), .of(u8), 0);
    return find(arena, source, name);
}

/// Finds `.vapor = .{ .url = "..." }` in a build.zig.zon, for the name "vapor".
fn find(arena: Allocator, source: [:0]const u8, wanted: []const u8) !Dependency {
    var tokens: std.zig.Tokenizer = .init(source);
    // The last four, the newest at the end.
    var last: [4]std.zig.Token = @splat(.{ .tag = .invalid, .loc = .{ .start = 0, .end = 0 } });
    var depth: usize = 0;
    var inside: ?usize = null;
    while (true) {
        const token = tokens.next();
        if (token.tag == .eof) return error.NotFound;
        std.mem.copyForwards(std.zig.Token, last[0..3], last[1..4]);
        last[3] = token;
        const name = source[last[1].loc.start..last[1].loc.end];
        switch (token.tag) {
            .l_brace => {
                depth += 1;
                // `vapor`, `=`, `.`, `{`
                const key = source[last[0].loc.start..last[0].loc.end];
                if (inside == null and last[0].tag == .identifier and last[1].tag == .equal and std.mem.eql(u8, key, wanted)) inside = depth;
            },
            .r_brace => {
                if (inside == depth) return error.NotFound;
                depth -|= 1;
            },
            // `url`, `=`, `"..."`
            .string_literal => if (inside == depth and last[1].tag == .identifier and last[2].tag == .equal) {
                const value = try std.zig.string_literal.parseAlloc(arena, source[token.loc.start..token.loc.end]);
                if (std.mem.eql(u8, name, "url")) return .{ .url = value };
                if (std.mem.eql(u8, name, "path")) return .{ .path = value };
            },
            else => {},
        }
    }
}

test find {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const app =
        \\.{
        \\    .name = .vapor,
        \\    .dependencies = .{
        \\        // .vapor = .{ .path = "../old" },
        \\        .other = .{ .url = "https://example.com/other" },
        \\        .vapor = .{
        \\            // .url = "https://example.com/old",
        \\            .hash = "vapor-3.12.3-abc",
        \\            .url = "https://example.com/vapor",
        \\        },
        \\    },
        \\}
    ;
    try std.testing.expectEqualStrings("https://example.com/vapor", (try find(arena, app, "vapor")).url);
    try std.testing.expectEqualStrings("https://example.com/other", (try find(arena, app, "other")).url);
    try std.testing.expectEqualStrings("../vapor", (try find(arena, ".{ .dependencies = .{ .vapor = .{ .path = \"../vapor\" } } }", "vapor")).path);
    try std.testing.expectError(error.NotFound, find(arena, ".{ .name = .vapor, .dependencies = .{ .other = .{ .url = \"a\" } } }", "vapor"));
    try std.testing.expectError(error.NotFound, find(arena, ".{ .dependencies = .{ .vapor = .{}, .other = .{ .url = \"a\" } } }", "vapor"));
}

test "a URL says which vapor an app follows" {
    const commit = "34dd1a6ed8bc7d2ca542a05c6b0d255700334381";
    const git = "git+https://github.com/senet-toolbox/vapor";

    const release: Pin = .of(git ++ "?ref=v3.12.7#" ++ commit);
    try std.testing.expectEqual(7, release.follows.release.patch);
    try std.testing.expectEqualStrings(commit, release.commit);
    try std.testing.expectEqual(3, Pin.of("https://github.com/senet-toolbox/vapor/archive/refs/tags/v3.12.3.tar.gz").follows.release.patch);
    try std.testing.expectEqual(1, Pin.of(git ++ "#v3.12.1").follows.release.patch);

    try std.testing.expectEqualStrings("native-macos", Pin.of(git ++ "?ref=native-macos#" ++ commit).follows.branch);
    try std.testing.expectEqualStrings("main", Pin.of("https://github.com/senet-toolbox/vapor/archive/refs/heads/main.tar.gz").follows.branch);

    try std.testing.expect(Pin.of(git ++ "#" ++ commit).follows == .nothing);
    try std.testing.expect(Pin.of(git ++ "?ref=HEAD#" ++ commit).follows == .nothing);
    const archive: Pin = .of("https://github.com/senet-toolbox/vapor/archive/" ++ commit ++ ".tar.gz");
    try std.testing.expect(archive.follows == .nothing);
    try std.testing.expectEqualStrings("34dd1a6", archive.short());
}

test newestTag {
    const newest = newestTag("a\trefs/tags/v3.9.2\nb\trefs/tags/v3.12.7\nc\trefs/tags/v4.0.0-beta.1\nd\trefs/tags/other\n").?;
    try std.testing.expectEqual(12, newest.minor);
    try std.testing.expectEqual(null, newestTag(""));
}

test refName {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("v3.12.7", try refName(arena_state.allocator(), "3.12.7"));
    try std.testing.expectEqualStrings("v3.12.7", try refName(arena_state.allocator(), "v3.12.7"));
    try std.testing.expectEqualStrings("native-macos", try refName(arena_state.allocator(), "native-macos"));
}
