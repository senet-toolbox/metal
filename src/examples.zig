//! `metal vapor create <name> --example <app>`: starts a project from one of
//! the apps in https://github.com/senet-toolbox/examples, where each folder is
//! a complete app.

const std = @import("std");
const MetalUI = @import("metal_ui.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The version new projects get: a commit or tag of the examples, whose apps
/// are built and tested there. Move it with `vapor_ref` in main.zig.
pub const examples_ref = "013356d17d00aa6cd2afc7b7fee60ccf6e21dd9c";

/// Where the examples are. METAL_EXAMPLES, a .tar.gz at any URL curl takes,
/// file:// included, is for trying them before they are pushed.
const archive_url = "https://github.com/senet-toolbox/examples/archive/" ++ examples_ref ++ ".tar.gz";

pub const File = struct {
    /// From the app's folder.
    path: []const u8,
    content: []const u8,
    executable: bool = false,
};

/// The files of the example `name`, in `arena`. Says what is wrong if it
/// cannot get them.
pub fn fetch(arena: Allocator, io: Io, override: ?[]const u8, name: []const u8) ![]const File {
    const url = override orelse archive_url;
    MetalUI.printStep("Fetching", try std.fmt.allocPrint(arena, "the example {s}", .{name}));
    const result = std.process.run(arena, io, .{
        .argv = &.{ "curl", "-fsSL", "--max-time", "120", url },
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| {
        MetalUI.printError("Could not run curl", @errorName(err));
        return error.Failed;
    };
    if (result.term != .exited or result.term.exited != 0) {
        MetalUI.printError("Could not download the examples", std.mem.trim(u8, result.stderr, " \r\n"));
        return error.Failed;
    }

    var compressed: Io.Reader = .fixed(result.stdout);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var archive: std.compress.flate.Decompress = .init(&compressed, .gzip, window);
    const found = pick(arena, &archive.reader, name) catch |err| {
        MetalUI.printError("Could not read the examples", @errorName(err));
        return error.Failed;
    };
    if (found.files.len == 0) {
        MetalUI.printError("No such example", name);
        std.debug.print("  The examples are: {s}\n\n", .{try std.mem.join(arena, ", ", found.names)});
        return error.Unknown;
    }
    return found.files;
}

const Found = struct {
    files: []const File,
    /// The examples there are.
    names: []const []const u8,
};

/// Takes the folder `name` out of the archive GitHub makes of a repository,
/// which has everything in one folder, such as "examples-1.0.0".
fn pick(arena: Allocator, archive: *Io.Reader, name: []const u8) !Found {
    var files: std.ArrayList(File) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var name_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var link_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var entries: std.tar.Iterator = .init(archive, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
    while (try entries.next()) |entry| {
        if (entry.kind != .file) continue;
        var parts = std.mem.splitScalar(u8, entry.name, '/');
        _ = parts.next();
        const folder = parts.next() orelse continue;
        const path = parts.rest();
        // An app is a folder with a build.zig.zon.
        if (std.mem.eql(u8, path, "build.zig.zon")) try names.append(arena, try arena.dupe(u8, folder));
        if (!std.mem.eql(u8, folder, name) or path.len == 0) continue;
        var steps = std.mem.splitScalar(u8, path, '/');
        while (steps.next()) |step| {
            if (step.len == 0 or std.mem.eql(u8, step, "..") or std.mem.eql(u8, step, ".")) return error.BadPath;
        }

        var content: Io.Writer.Allocating = .init(arena);
        try entries.streamRemaining(entry, &content.writer);
        try files.append(arena, .{
            .path = try arena.dupe(u8, path),
            .content = content.written(),
            .executable = entry.mode & 0o100 != 0,
        });
    }
    // A folder that is no app, such as the tests.
    for (names.items) |app| {
        if (std.mem.eql(u8, app, name)) break;
    } else files.clearRetainingCapacity();
    return .{ .files = files.items, .names = names.items };
}

/// The example's build.zig.zon with a name and fingerprint of its own, as two
/// projects must not share them.
pub fn renameProject(arena: Allocator, zon: []const u8, name: []const u8, fingerprint: u64) ![]const u8 {
    const named = try replaceValue(arena, zon, "\n    .name = ", try std.fmt.allocPrint(arena, ".{s}", .{name}));
    return replaceValue(arena, named, "\n    .fingerprint = ", try std.fmt.allocPrint(arena, "0x{x:0>16}", .{fingerprint}));
}

fn replaceValue(arena: Allocator, zon: []const u8, field: []const u8, value: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, zon, field) orelse return error.UnexpectedZon) + field.len;
    const end = std.mem.indexOfScalarPos(u8, zon, start, ',') orelse return error.UnexpectedZon;
    return std.mem.concat(arena, u8, &.{ zon[0..start], value, zon[end..] });
}

test renameProject {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const zon =
        \\.{
        \\    // .name and .fingerprint belong together.
        \\    .name = .notes,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0xc96e70cf5adfa992, // Changing this has implications.
        \\    .dependencies = .{},
        \\}
    ;
    try std.testing.expectEqualStrings(
        \\.{
        \\    // .name and .fingerprint belong together.
        \\    .name = .my_notes,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0x0000000000000abc, // Changing this has implications.
        \\    .dependencies = .{},
        \\}
    , try renameProject(arena.allocator(), zon, "my_notes", 0xabc));
    try std.testing.expectError(error.UnexpectedZon, renameProject(arena.allocator(), ".{}", "my_notes", 0xabc));
}

test pick {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var written: Io.Writer.Allocating = .init(arena);
    var tar: std.tar.Writer = .{ .underlying_writer = &written.writer };
    for ([_][2][]const u8{
        .{ "examples-1/README.md", "about all" },
        .{ "examples-1/notes/build.zig.zon", "zon" },
        .{ "examples-1/notes/src/main.zig", "notes" },
        .{ "examples-1/notes-two/build.zig.zon", "other" },
        .{ "examples-1/tests/notes.mjs", "test" },
    }) |file| try tar.writeFileBytes(file[0], file[1], .{});

    var archive: Io.Reader = .fixed(written.written());
    const notes = try pick(arena, &archive, "notes");
    try std.testing.expectEqual(2, notes.files.len);
    try std.testing.expectEqualStrings("src/main.zig", notes.files[1].path);
    try std.testing.expectEqualStrings("notes", notes.files[1].content);
    try std.testing.expectEqual(2, notes.names.len);

    // Not an app, and not there.
    for ([_][]const u8{ "tests", "nope", "README.md", "" }) |name| {
        archive = .fixed(written.written());
        const none = try pick(arena, &archive, name);
        try std.testing.expectEqual(0, none.files.len);
        try std.testing.expectEqualStrings("notes-two", none.names[1]);
    }

    try tar.writeFileBytes("examples-1/notes/../../out", "x", .{});
    archive = .fixed(written.written());
    try std.testing.expectError(error.BadPath, pick(arena, &archive, "notes"));
}
