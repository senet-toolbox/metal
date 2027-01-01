const std = @import("std");
const Vapor = @import("vapor");
const Theme = @import("theme");

/// Called by the JS runtime once vapor.wasm has loaded, and by the static
/// generator (src/generator.zig).
pub export fn init() void {
    Vapor.init(.{});

    // The colours `.palette` gives. A visitor starts with the one their system
    // has; `Theme.toggleTheme()` changes it.
    Vapor.setGlobalStyleVariables(.{
        .themes = &.{
            .{ .name = "light", .theme = Theme.Light, .default = true },
            .{ .name = "dark", .theme = Theme.Dark },
        },
    });

    // Register every page here.
    @import("routes/Page.zig").init();
}

pub const std_options = std.Options{
    .log_level = .debug,
    .logFn = Vapor.lib.log,
};
