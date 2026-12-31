//! Project-local config loaded from `metal.zon` (or `.metal.zon`) at the
//! current working directory. Every field is optional in the on-disk schema;
//! values not specified fall back to compiled-in defaults.
//!
//! Example `metal.zon`:
//!
//!     .{
//!         .port = 5173,
//!         .host = "localhost",
//!         .open_on_start = false,
//!         .watch_paths = .{ "src", "assets" },
//!         .file_extensions = .{ ".zig", ".html", ".css" },
//!         .exclude_dirs = .{ "zig-cache", "zig-out", "node_modules" },
//!         .quick_build = false,
//!         .build_command = .{ "zig", "build", "-Dfoo" },
//!         .run_command = .{ "zig-out/bin/server" },
//!         .mac = .{ .notary_profile = "metal" },
//!     }

const std = @import("std");
const Main = @import("main.zig");

pub const MetalConfig = struct {
    port: ?u16 = null,
    host: ?[]const u8 = null,
    open_on_start: ?bool = null,
    watch_paths: ?[]const []const u8 = null,
    file_extensions: ?[]const []const u8 = null,
    exclude_dirs: ?[]const []const u8 = null,
    /// What `metal run` builds with, instead of `zig build`.
    build_command: ?[]const []const u8 = null,
    /// `metal vapor run` keeps Zig running and rebuilds only what changed,
    /// if the app's build.zig has vapor's `addDevOption`. False turns that
    /// off, and so does a `build_command`.
    quick_build: ?bool = null,
    /// What `metal reverb run` starts after each build. Unset, it starts
    /// the one executable in `zig-out/bin`.
    run_command: ?[]const []const u8 = null,
    /// How `metal vapor release --mac` signs the app.
    mac: ?@import("mac_release.zig").Options = null,
};

pub const LoadResult = struct {
    config: MetalConfig,
    path: []const u8,
    /// Owns everything above.
    arena: std.heap.ArenaAllocator,
};

/// Tries `metal.zon` then `.metal.zon` in the current directory.
/// Returns null if neither exists. On parse error, prints to stderr and returns null
/// so the CLI can fall back to defaults rather than refusing to start.
pub fn load(allocator: std.mem.Allocator) !?LoadResult {
    const cwd = std.Io.Dir.cwd();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();

    const candidates = [_][]const u8{ "metal.zon", ".metal.zon" };
    for (candidates) |name| {
        const source = cwd.readFileAllocOptions(
            Main.main_init.io,
            name,
            arena.allocator(),
            .unlimited,
            .of(u8),
            0,
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };

        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const config = std.zon.parse.fromSlice(MetalConfig, .{
            .gpa = allocator,
            .arena = arena.allocator(),
            .source = source,
            .diagnostics = &diagnostics,
            .ignore_unknown_fields = true,
        }) catch |err| {
            switch (err) {
                error.ParseZon => std.debug.print("metal: ignoring {s}:\n{f}", .{ name, diagnostics.fmt(name) }),
                error.OutOfMemory => return err,
            }
            arena.deinit();
            return null;
        };

        return .{ .config = config, .path = name, .arena = arena };
    }
    arena.deinit();
    return null;
}

pub fn freeLoaded(loaded: LoadResult) void {
    loaded.arena.deinit();
}
