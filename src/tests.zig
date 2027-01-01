//! Test root.
//!
//! Zig only runs test blocks in files that are part of the compilation, so a
//! module nobody imports is silently untested. Everything with tests gets
//! imported here, and `zig build test` uses this file as its root.

test {
    _ = @import("main.zig");
    _ = @import("Time.zig");
    _ = @import("time/epoch.zig");
    _ = @import("file_contents.zig");
    _ = @import("quick_build.zig");
    _ = @import("build_progress.zig");
    _ = @import("dev_reload.zig");
    _ = @import("update.zig");
    _ = @import("examples.zig");
    _ = @import("mac_release.zig");
}
