// main.zig — improved DX version

const std = @import("std");
const Contents = @import("file_contents.zig").Contents;
const print = std.debug.print;
const Reverb = @import("reverb");
const watcher = @import("watcher.zig");
const dev_reload = @import("dev_reload.zig");
const MetalUI = @import("metal_ui.zig");
const SpinnerUI = @import("spinner.zig");
const TechyUI = @import("techy_spinner.zig");
const build_progress = @import("build_progress.zig");
const builtin = @import("builtin");
const MetalConfigMod = @import("metal_config.zig");
const QuickBuild = @import("quick_build.zig");
const proc_state = @import("proc_state.zig");
const Time = @import("Time.zig");
const update = @import("update.zig");
const examples = @import("examples.zig");
const mac_release = @import("mac_release.zig");

const Ansi = MetalUI.Ansi;

/// Disable colors when stdout isn't a TTY or NO_COLOR is set in the env.
/// Colour and cursor codes only for a terminal. Everything metal prints goes
/// through std.debug.print, i.e. stderr, so that is the stream to test.
/// NO_COLOR (https://no-color.org) turns them off regardless.
fn applyColorPolicy() void {
    const no_color = main_init.environ_map.contains("NO_COLOR") or !posix.isatty(2);
    if (no_color) {
        MetalUI.Ansi.disable();
        TechyUI.Ansi.disable();
        SpinnerUI.Color.disable();
        SpinnerUI.Cursor.disable();
        @import("proc_state.zig").emit_escapes = false;
    }
}

const Command = enum {
    add,
    gen,
    help,
    create,
    unknown,
    run,
    version,
    build,
    release,
    doctor,
    clean,
    upgrade,
    update,
};

const GenOptions = struct {
    output_path: ?[]const u8 = null,
    quiet: bool = false,
    template: ?[]const u8 = null,
    name: ?[]const u8 = null,
    gen_type: []const u8 = "",
    dry_run: bool = false,
    force: bool = false,
};

/// Default output directory for a given gen type. The CLI is opinionated:
/// pages live under src/routes/, components under src/components/, a server's
/// routes under src/handlers/. `--output` overrides this entirely.
fn defaultGenDir(gen_type: []const u8) []const u8 {
    if (std.mem.eql(u8, gen_type, "page")) return "src/routes";
    if (std.mem.eql(u8, gen_type, "component")) return "src/components";
    if (std.mem.eql(u8, gen_type, "card")) return "src/components";
    if (std.mem.eql(u8, gen_type, "button")) return "src/components";
    if (std.mem.eql(u8, gen_type, "fetch")) return "src/components";
    if (std.mem.eql(u8, gen_type, "crud")) return "src/handlers";
    if (std.mem.eql(u8, gen_type, "handler")) return "src/handlers";
    if (std.mem.eql(u8, gen_type, "websocket")) return "src/handlers";
    if (std.mem.eql(u8, gen_type, "middleware")) return "src/middleware";
    return "src";
}

pub const Config = struct {
    watch_paths: []const []const u8 = &.{"src"},
    build_command: []const []const u8 = &.{ "zig", "build" },
    make_command: []const []const u8 = &.{"make"},
    run_dev_command: []const []const u8 = &.{ "zig", "run", "src/main.zig" },
    run_command: []const []const u8 = &.{"zig-out/bin/app"},
    file_extensions: []const []const u8 = &.{ ".zig", ".html" },
    exclude_dirs: []const []const u8 = &.{ "zig-cache", "zig-out" },
    debounce_ms: u64 = 100,
};

fn parseFramework(cmd: []const u8) ?FrameworkType {
    if (std.mem.eql(u8, cmd, "vapor")) return .vapor;
    if (std.mem.eql(u8, cmd, "reverb")) return .reverb;
    if (std.mem.eql(u8, cmd, "canopy")) return .canopy;
    return null;
}

fn parseCommand(cmd: []const u8) Command {
    if (std.mem.eql(u8, cmd, "gen")) return .gen;
    if (std.mem.eql(u8, cmd, "create")) return .create;
    if (std.mem.eql(u8, cmd, "help")) return .help;
    if (std.mem.eql(u8, cmd, "run")) return .run;
    if (std.mem.eql(u8, cmd, "version")) return .version;
    if (std.mem.eql(u8, cmd, "build")) return .build;
    if (std.mem.eql(u8, cmd, "add")) return .add;
    if (std.mem.eql(u8, cmd, "release")) return .release;
    if (std.mem.eql(u8, cmd, "doctor")) return .doctor;
    if (std.mem.eql(u8, cmd, "clean")) return .clean;
    if (std.mem.eql(u8, cmd, "upgrade")) return .upgrade;
    if (std.mem.eql(u8, cmd, "update")) return .update;
    return .unknown;
}

// ─── Doctor / Clean ─────────────────────────────────────────────────────────

/// Locate a binary on $PATH and capture its first stdout line as a version string.
/// Returns an owned slice the caller must free, or null if not found.
fn probeTool(name: []const u8, version_args: []const []const u8) !?[]u8 {
    var argv_buf: [8][]const u8 = undefined;
    argv_buf[0] = name;
    for (version_args, 0..) |a, i| argv_buf[i + 1] = a;
    const argv = argv_buf[0 .. 1 + version_args.len];

    var child = try std.process.spawn(main_init.io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    var read_buf: [4096]u8 = undefined; // reader's internal buffer
    var stdout_buf: [65536]u8 = undefined; // where your data ends up

    var n: usize = 0; // number of bytes read
    if (child.stdout) |out| {
        var file_reader = out.reader(main_init.io, &read_buf);
        n = file_reader.interface.readSliceShort(&stdout_buf) catch 0;
    }

    var err_buf: [4096]u8 = undefined; // reader's internal buffer
    // Drain stderr so the child can exit cleanly.
    if (child.stderr) |errf| {
        var dump: [512]u8 = undefined;
        var file_reader = errf.reader(main_init.io, &err_buf);
        _ = file_reader.interface.readSliceShort(&dump) catch 0;
    }
    const result = child.wait(main_init.io) catch return null;
    switch (result) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    // Take the first line only.
    const slice = stdout_buf[0..n];
    const newline = std.mem.indexOfScalar(u8, slice, '\n') orelse slice.len;
    const trimmed = std.mem.trim(u8, slice[0..newline], " \t\r\n");
    return try allocator.dupe(u8, trimmed);
}

fn printDoctorEntry(name: []const u8, version: ?[]u8, required: bool) void {
    if (version) |v| {
        std.debug.print("  {s}✓{s} {s}{s:<12}{s} {s}{s}{s}\n", .{
            Ansi.bright_green,
            Ansi.reset,
            Ansi.bright_white,
            name,
            Ansi.reset,
            Ansi.dim,
            v,
            Ansi.reset,
        });
    } else {
        const marker = if (required) "✗" else "○";
        const color = if (required) Ansi.bright_red else Ansi.bright_yellow;
        const status = if (required) "missing (required)" else "missing (optional)";
        std.debug.print("  {s}{s}{s} {s}{s:<12}{s} {s}{s}{s}\n", .{
            color,
            marker,
            Ansi.reset,
            Ansi.bright_white,
            name,
            Ansi.reset,
            Ansi.dim,
            status,
            Ansi.reset,
        });
    }
}

fn runDoctorCommand() !u8 {
    std.debug.print("\n  {s}{s}metal doctor{s} {s}— environment check{s}\n\n", .{
        Ansi.bold,
        Ansi.bright_cyan,
        Ansi.reset,
        Ansi.dim,
        Ansi.reset,
    });

    const Probe = struct { name: []const u8, args: []const []const u8, required: bool };
    const probes = [_]Probe{
        .{ .name = "zig", .args = &.{"version"}, .required = true },
        .{ .name = "git", .args = &.{"--version"}, .required = false },
        .{ .name = "wasm-opt", .args = &.{"--version"}, .required = false },
        .{ .name = "brotli", .args = &.{"--version"}, .required = false },
        .{ .name = "tar", .args = &.{"--version"}, .required = false },
    };

    var any_missing_required = false;
    for (probes) |p| {
        const ver = try probeTool(p.name, p.args);
        defer if (ver) |v| allocator.free(v);
        if (ver == null and p.required) any_missing_required = true;
        printDoctorEntry(p.name, ver, p.required);
    }

    std.debug.print("\n", .{});
    if (any_missing_required) {
        MetalUI.printError("Required tooling missing", "install the items marked above");
        // `metal doctor` is meant to gate setup scripts, so a missing
        // requirement has to be visible to the shell, not only to the reader.
        return ExitCode.failure;
    }
    MetalUI.printSuccess("Doctor", "all required tools available");
    return ExitCode.ok;
}

fn rmTreeIfExists(path: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(main_init.io, path) catch |err| {
        // deleteTree returns success if the path doesn't exist on most platforms,
        // but log unexpected failures so the user isn't left guessing.
        if (err != error.FileNotFound) {
            MetalUI.printWarning("Could not remove", path);
        }
        return false;
    };
    return true;
}

fn runCleanCommand() !u8 {
    std.debug.print("\n  {s}{s}metal clean{s}\n\n", .{
        Ansi.bold,
        Ansi.bright_cyan,
        Ansi.reset,
    });

    const targets = [_][]const u8{
        "zig-out",
        ".zig-cache",
        "zig-cache",
    };

    var removed: usize = 0;
    const cwd = std.Io.Dir.cwd();

    for (targets) |t| {
        // Probe existence so we can report what we actually touched.
        const exists = blk: {
            cwd.access(main_init.io, t, .{}) catch break :blk false;
            break :blk true;
        };
        if (!exists) {
            std.debug.print("  {s}─{s} {s}{s}{s} {s}(skipped, not present){s}\n", .{
                Ansi.dim,
                Ansi.reset,
                Ansi.bright_white,
                t,
                Ansi.reset,
                Ansi.dim,
                Ansi.reset,
            });
            continue;
        }
        if (rmTreeIfExists(t)) {
            removed += 1;
            std.debug.print("  {s}✓{s} {s}{s}{s} {s}removed{s}\n", .{
                Ansi.bright_green,
                Ansi.reset,
                Ansi.bright_white,
                t,
                Ansi.reset,
                Ansi.dim,
                Ansi.reset,
            });
        }
    }

    std.debug.print("\n", .{});
    if (removed == 0) {
        MetalUI.printSuccess("Clean", "nothing to remove");
    } else {
        MetalUI.printSuccess("Clean", "build artifacts removed");
    }
    return ExitCode.ok;
}

// ─── Upgrade ────────────────────────────────────────────────────────────────

const metal_version = @import("build_options").version;
const metal_repo_default = "senet-toolbox/metal";
const install_script_url = "https://raw.githubusercontent.com/senet-toolbox/metal/main/install.sh";

/// Replaces the metal binary that is running, wherever it lives, with the
/// latest release (or `$METAL_VERSION`). install.sh does the download,
/// checksum and atomic rename; this decides *which file* it replaces, and
/// whether it should at all.
fn runUpgradeCommand() u8 {
    std.debug.print("\n  {s}{s}metal upgrade{s}\n\n", .{
        Ansi.bold,
        Ansi.bright_cyan,
        Ansi.reset,
    });

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(main_init.io, &exe_buf) catch |err| {
        MetalUI.printError("Upgrade failed", "cannot find the running metal binary");
        std.debug.print("  {s}{t}{s}\n\n", .{ Ansi.dim, err, Ansi.reset });
        return ExitCode.failure;
    };
    const exe_path = exe_buf[0..exe_len];
    const exe_dir = std.fs.path.dirname(exe_path) orelse ".";

    switch (classifyInstall(exe_path)) {
        .homebrew => {
            MetalUI.printError("Installed with Homebrew", exe_path);
            printHint("Upgrade it with:", "brew upgrade metal");
            return ExitCode.failure;
        },
        .source_build => {
            MetalUI.printError("This metal was built from source", exe_path);
            printHint("Update it with:", "git pull && zig build");
            return ExitCode.failure;
        },
        .renamed => {
            MetalUI.printError("Not named metal", exe_path);
            std.debug.print("  {s}metal upgrade installs {s}/metal; rename this binary or reinstall with install.sh.{s}\n\n", .{ Ansi.dim, exe_dir, Ansi.reset });
            return ExitCode.failure;
        },
        .standalone => {},
    }

    // An explicit version is honoured as asked, downgrades included; the
    // latest release only ever moves metal forward.
    const requested = main_init.environ_map.get("METAL_VERSION");
    var latest_buf: [64]u8 = undefined;
    const target: []const u8 = if (requested) |v| std.mem.trimStart(u8, v, "v") else blk: {
        MetalUI.printStep("Checking", "latest release");
        const repo = main_init.environ_map.get("METAL_REPO") orelse metal_repo_default;
        break :blk latestReleaseVersion(repo, &latest_buf) catch {
            MetalUI.printError("Upgrade failed", "could not determine the latest release (is github.com reachable?)");
            return ExitCode.failure;
        };
    };

    const current_v = comptime std.SemanticVersion.parse(metal_version) catch
        @compileError("build.zig.zon .version is not semver: " ++ metal_version);
    const target_v = std.SemanticVersion.parse(target) catch {
        MetalUI.printError("Not a version", target);
        return ExitCode.failure;
    };
    const order = current_v.order(target_v);
    if (order == .eq or (order == .gt and requested == null)) {
        MetalUI.printSuccess("Up to date", "metal " ++ metal_version);
        if (order == .gt) {
            std.debug.print("  {s}(newer than the latest release, {s}){s}\n", .{ Ansi.dim, target, Ansi.reset });
        }
        std.debug.print("\n", .{});
        return ExitCode.ok;
    }

    // Refuse before downloading anything rather than half-install.
    checkWritable(exe_dir) catch |err| {
        MetalUI.printError("Cannot write to", exe_dir);
        std.debug.print("  {s}{t}{s}\n", .{ Ansi.dim, err, Ansi.reset });
        printHint("Either run it with sudo:", "sudo metal upgrade");
        std.debug.print("  {s}or install a copy you own in ~/.local/bin, then delete {s}:{s}\n", .{ Ansi.dim, exe_path, Ansi.reset });
        std.debug.print("    {s}curl -fsSL {s} | sh{s}\n\n", .{ Ansi.bright_white, install_script_url, Ansi.reset });
        return ExitCode.failure;
    };

    const from_to = std.fmt.allocPrint(allocator, "{s} → {s}  ({s})", .{ metal_version, target, exe_path }) catch {
        MetalUI.printError("Upgrade failed", "out of memory");
        return ExitCode.failure;
    };
    defer allocator.free(from_to);
    MetalUI.printStep("Upgrading", from_to);

    // Arguments go in as positional parameters, not spliced into the script,
    // so no path can be read as shell syntax. Fetching the script first means
    // a failed download stops here instead of piping nothing into sh.
    const script =
        \\set -e
        \\s=$(curl -fsSL "$3")
        \\METAL_INSTALL_DIR="$1" METAL_VERSION="$2" METAL_UPGRADE=1 sh -c "$s"
    ;
    // METAL_INSTALL_SCRIPT (any URL curl takes, file:// included) is for
    // testing an install.sh that is not on main yet.
    const install_url = main_init.environ_map.get("METAL_INSTALL_SCRIPT") orelse install_script_url;
    var child = std.process.spawn(main_init.io, .{
        .argv = &.{ "sh", "-c", script, "sh", exe_dir, target, install_url },
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch {
        MetalUI.printError("Upgrade failed", "could not run sh");
        return ExitCode.failure;
    };
    const term = child.wait(main_init.io) catch {
        MetalUI.printError("Upgrade failed", "install script did not finish");
        return ExitCode.failure;
    };
    if (term != .exited or term.exited != 0) {
        MetalUI.printError("Upgrade failed", "install script reported an error (metal was not changed)");
        return ExitCode.failure;
    }

    // Ask the new binary itself, so a wrong file or stale copy cannot pass.
    if (!binaryReportsVersion(exe_path, target)) {
        MetalUI.printWarning("Installed, but", "the new binary did not report the expected version");
        return ExitCode.failure;
    }
    const done = std.fmt.allocPrint(allocator, "metal {s}", .{target}) catch return ExitCode.ok;
    defer allocator.free(done);
    MetalUI.printSuccess("Upgraded", done);
    std.debug.print("\n", .{});
    return ExitCode.ok;
}

const InstallKind = enum { standalone, homebrew, source_build, renamed };

/// What kind of install `path` (the resolved path of the running binary) is.
fn classifyInstall(path: []const u8) InstallKind {
    const brew_markers = [_][]const u8{ "/Cellar/", "/opt/homebrew/", "/home/linuxbrew/" };
    for (brew_markers) |m| {
        if (std.mem.indexOf(u8, path, m) != null) return .homebrew;
    }
    if (std.mem.indexOf(u8, path, "/zig-out/") != null) return .source_build;
    if (!std.mem.eql(u8, std.fs.path.basename(path), "metal")) return .renamed;
    return .standalone;
}

test classifyInstall {
    try std.testing.expectEqual(InstallKind.homebrew, classifyInstall("/opt/homebrew/Cellar/metal/2.0.0/bin/metal"));
    try std.testing.expectEqual(InstallKind.homebrew, classifyInstall("/usr/local/Cellar/metal/2.0.0/bin/metal"));
    try std.testing.expectEqual(InstallKind.homebrew, classifyInstall("/home/linuxbrew/.linuxbrew/bin/metal"));
    try std.testing.expectEqual(InstallKind.source_build, classifyInstall("/home/me/metal/zig-out/bin/metal"));
    try std.testing.expectEqual(InstallKind.renamed, classifyInstall("/usr/local/bin/metal-old"));
    try std.testing.expectEqual(InstallKind.standalone, classifyInstall("/usr/local/bin/metal"));
    try std.testing.expectEqual(InstallKind.standalone, classifyInstall("/Users/me/.local/bin/metal"));
}

/// `https://github.com/o/r/releases/tag/v1.2.3` → `1.2.3`; null for any
/// other URL, e.g. `/releases` itself when the repo has no release yet.
fn versionFromReleaseUrl(url: []const u8) ?[]const u8 {
    const marker = "/releases/tag/v";
    const i = std.mem.lastIndexOf(u8, url, marker) orelse return null;
    const v = std.mem.trim(u8, url[i + marker.len ..], " \r\n");
    if (v.len == 0 or std.mem.indexOfScalar(u8, v, '/') != null) return null;
    return v;
}

test versionFromReleaseUrl {
    try std.testing.expectEqualStrings("1.2.3", versionFromReleaseUrl("https://github.com/senet-toolbox/metal/releases/tag/v1.2.3").?);
    try std.testing.expectEqualStrings("2.0.0", versionFromReleaseUrl("https://github.com/o/r/releases/tag/v2.0.0\n").?);
    try std.testing.expectEqual(null, versionFromReleaseUrl("https://github.com/o/r/releases"));
    try std.testing.expectEqual(null, versionFromReleaseUrl("https://github.com/o/r/releases/tag/v"));
}

/// The newest release's version, read from where GitHub's `releases/latest`
/// redirects (no API, so no rate limit). Same method as install.sh.
fn latestReleaseVersion(repo: []const u8, out: []u8) ![]const u8 {
    const url = try std.fmt.allocPrint(allocator, "https://github.com/{s}/releases/latest", .{repo});
    defer allocator.free(url);
    const result = try std.process.run(allocator, main_init.io, .{
        .argv = &.{ "curl", "-fsSLI", "-o", "/dev/null", "-w", "%{url_effective}", url },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.CurlFailed;
    const v = versionFromReleaseUrl(result.stdout) orelse return error.NoRelease;
    if (v.len > out.len) return error.NoRelease;
    @memcpy(out[0..v.len], v);
    return out[0..v.len];
}

/// Creates and removes a file in `dir`: the same permission the final
/// rename-over needs, tested before anything is downloaded.
fn checkWritable(dir: []const u8) !void {
    const probe = try std.fs.path.join(allocator, &.{ dir, ".metal-upgrade-probe" });
    defer allocator.free(probe);
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.createFile(main_init.io, probe, .{ .truncate = true });
    file.close(main_init.io);
    try cwd.deleteFile(main_init.io, probe);
}

fn binaryReportsVersion(exe_path: []const u8, version: []const u8) bool {
    const result = std.process.run(allocator, main_init.io, .{
        .argv = &.{ exe_path, "version" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const needle = std.fmt.allocPrint(allocator, "v{s}", .{version}) catch return false;
    defer allocator.free(needle);
    // `metal version` prints `v<version>` followed by a colour reset or a
    // newline, never more digits; check the next byte so 2.0.1 is not 2.0.10.
    for ([_][]const u8{ result.stdout, result.stderr }) |out| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, out, at, needle)) |i| : (at = i + 1) {
            const next = i + needle.len;
            if (next == out.len or !(std.ascii.isDigit(out[next]) or out[next] == '.')) return true;
        }
    }
    return false;
}

fn printHint(lead: []const u8, command: []const u8) void {
    std.debug.print("  {s}{s}{s}\n    {s}{s}{s}\n\n", .{ Ansi.dim, lead, Ansi.reset, Ansi.bright_white, command, Ansi.reset });
}

fn callCommand(cmd: []const []const u8) !void {
    var child = try std.process.spawn(main_init.io, .{
        .argv = cmd,
    });

    // Wait for build to complete
    const result = try child.wait(main_init.io);

    // Check result and show appropriate message
    switch (result) {
        .exited => |code| {
            if (code != 0) {
                // On failure, we might want to show the error
                // Read stderr to get the actual error message
                // Optionally show error output
                if (child.stderr) |stderr| {
                    var err_buffer: [4096]u8 = undefined;
                    var file_reader = stderr.reader(main_init.io, err_buffer[0..]);
                    const err_output = file_reader.interface.allocRemaining(allocator, .limited(4096)) catch "";
                    if (err_output.len > 0) {
                        std.debug.print("\n{s}{s}Error Details:{s}\n", .{
                            Ansi.dim,
                            Ansi.bright_red,
                            Ansi.reset,
                        });
                        // Show first few lines of error
                        var lines = std.mem.splitScalar(u8, err_output, '\n');
                        var count: usize = 0;
                        while (lines.next()) |line| {
                            if (count >= 5) {
                                std.debug.print("{s}  ... (more errors){s}\n", .{ Ansi.dim, Ansi.reset });
                                break;
                            }
                            if (line.len > 0) {
                                std.debug.print("  {s}{s}{s}\n", .{ Ansi.dim, line, Ansi.reset });
                                count += 1;
                            }
                        }
                        std.debug.print("\n", .{});
                    }
                }
                return error.CommandFailed;
            }
        },
        else => {
            return;
        },
    }
}

/// Runs a build, showing its steps and the time, and says how long it took.
/// `error.CommandFailed` after its errors were shown.
fn runTimed(cmd: []const []const u8, live: bool) !void {
    const result = try build_progress.run(allocator, main_init.io, cmd, "Building", live);
    if (!result.ok) return error.CommandFailed;
    var buffer: [48]u8 = undefined;
    MetalUI.printSuccess("Built", std.mem.print(&buffer, "in {f}", .{result.took}) catch unreachable);
}

fn runReleaseStage(
    step: usize,
    total_steps: usize,
    stage_label: []const u8,
    success_label: []const u8,
    cmd: []const []const u8,
) !void {
    var label_buffer: [192]u8 = undefined;
    const label = try std.mem.print(&label_buffer, "[{d}/{d}] {s}", .{ step, total_steps, stage_label });
    if (!build_progress.isLive()) std.debug.print("{s}\n", .{label});
    const result = try build_progress.run(allocator, main_init.io, cmd, label, true);
    if (!result.ok) {
        std.debug.print("{s}✗{s} {s}, after {f}\n", .{ Ansi.bright_red, Ansi.reset, stage_label, result.took });
        return error.CommandFailed;
    }
    std.debug.print("{s}✓{s} {s}, {f}\n", .{ Ansi.bright_green, Ansi.reset, success_label, result.took });
}

const TemplateFile = struct {
    path: []const u8,
    content: []const u8,
};

const vapor_templates = [_]TemplateFile{
    .{ .path = "build.zig", .content = @embedFile("templates/build.zig") },
    .{ .path = "build.zig.zon", .content = @embedFile("templates/build.zig.zon") },
    .{ .path = "src/main.zig", .content = @embedFile("templates/src/main.zig") },
    .{ .path = "src/Theme.zig", .content = @embedFile("templates/src/Theme.zig") },
    .{ .path = "assets/icon.svg", .content = @embedFile("templates/assets/icon.svg") },
    .{ .path = "src/config.zig", .content = @embedFile("templates/src/config.zig") },
    .{ .path = "template.html", .content = @embedFile("templates/template.html") },
    .{ .path = ".gitignore", .content = @embedFile("templates/gitignore") },
    .{ .path = "src/routes/Page.zig", .content = @embedFile("templates/src/routes/Page.zig") },
    .{ .path = "src/generator.zig", .content = @embedFile("templates/src/generator.zig") },
};

const reverb_templates = [_]TemplateFile{
    .{ .path = "build.zig", .content = @embedFile("templates/reverb/build.zig") },
    .{ .path = "build.zig.zon", .content = @embedFile("templates/reverb/build.zig.zon") },
    .{ .path = "src/main.zig", .content = @embedFile("templates/reverb/src/main.zig") },
    .{ .path = ".gitignore", .content = @embedFile("templates/reverb/gitignore") },
};

/// Lines in a template's build.zig.zon that `create` rewrites per project.
///
/// Zig treats `.fingerprint` as a globally unique package id and validates its
/// high 32 bits as CRC-32 of `.name`, so a template that shipped a fixed pair
/// would make every scaffolded app the same package.
const name_placeholder = ".name = .metal_project_name,";
const fingerprint_placeholder = ".fingerprint = 0x0000000000000000,";
/// The name of the program, in a server's build.zig.
const exe_name_placeholder = ".name = \"metal_project_name\",";

/// Folds a directory name into a bare Zig identifier, which is the only form
/// Zig accepts for a package name — `my-app` and `2048` are both rejected.
fn packageNameFromDir(gpa: std.mem.Allocator, dir_name: []const u8) ![]const u8 {
    // Zig refuses a longer one.
    const max_len = 32;
    const full = std.fs.path.basename(dir_name);
    const base = full[0..@min(full.len, max_len)];

    // A leading digit, an empty name and a keyword all fail Zig's bare
    // identifier check, and one prefix fixes every one of them.
    const prefix = "app_";
    const buf = try gpa.alloc(u8, prefix.len + base.len);
    errdefer gpa.free(buf);

    const folded = buf[prefix.len..];
    for (base, folded) |c, *out| {
        out.* = if (std.ascii.isAlphanumeric(c) or c == '_') c else '_';
    }

    if (std.zig.isValidId(folded)) {
        const name = try gpa.dupe(u8, folded);
        gpa.free(buf);
        return name;
    }

    @memcpy(buf[0..prefix.len], prefix);
    if (buf.len <= max_len) return buf;
    defer gpa.free(buf);
    return gpa.dupe(u8, buf[0..max_len]);
}

/// The high half must be CRC-32 of the name — Zig checks it and refuses to
/// build otherwise. The low half is the id, which Zig rejects if it is 0 or
/// 0xffffffff.
fn generateFingerprint(package_name: []const u8) u64 {
    const checksum: u64 = std.hash.Crc32.hash(package_name);

    // std 0.16 exposes no portable CSPRNG, and the id only has to be unique
    // across projects rather than unguessable, so a nanosecond clock reading
    // run through the default PRNG covers it.
    const seed: u64 = @bitCast(@as(i64, @truncate(Time.nanoTimestamp())));
    var prng = std.Random.DefaultPrng.init(seed);
    const id = prng.random().intRangeAtMost(u32, 1, 0xffff_fffe);

    return (checksum << 32) | id;
}

/// Returns the project-specific rendering of a template, or null for the
/// templates that are copied out verbatim. Caller owns the returned memory.
fn renderTemplate(gpa: std.mem.Allocator, file: TemplateFile, package_name: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, file.path, "build.zig")) {
        if (std.mem.indexOf(u8, file.content, exe_name_placeholder) == null) return null;
        const name_line = try std.fmt.allocPrint(gpa, ".name = \"{s}\",", .{package_name});
        defer gpa.free(name_line);
        return try std.mem.replaceOwned(u8, gpa, file.content, exe_name_placeholder, name_line);
    }
    if (!std.mem.eql(u8, file.path, "build.zig.zon")) return null;

    if (std.mem.indexOf(u8, file.content, name_placeholder) == null or
        std.mem.indexOf(u8, file.content, fingerprint_placeholder) == null)
    {
        // The template drifted away from the placeholders. Failing here beats
        // scaffolding a project that collides with every other one.
        return error.TemplatePlaceholderMissing;
    }

    const name_line = try std.fmt.allocPrint(gpa, ".name = .{s},", .{package_name});
    defer gpa.free(name_line);

    const fingerprint_line = try std.fmt.allocPrint(
        gpa,
        ".fingerprint = 0x{x:0>16},",
        .{generateFingerprint(package_name)},
    );
    defer gpa.free(fingerprint_line);

    const named = try std.mem.replaceOwned(u8, gpa, file.content, name_placeholder, name_line);
    defer gpa.free(named);

    return try std.mem.replaceOwned(u8, gpa, named, fingerprint_placeholder, fingerprint_line);
}

test packageNameFromDir {
    const gpa = std.testing.allocator;

    const cases = [_]struct { dir: []const u8, want: []const u8 }{
        .{ .dir = "fresh", .want = "fresh" },
        .{ .dir = "my-app", .want = "my_app" },
        .{ .dir = "my app.v2", .want = "my_app_v2" },
        .{ .dir = "/tmp/nested/site", .want = "site" },
        // Not bare identifiers on their own: leading digit, keyword, empty.
        .{ .dir = "2048", .want = "app_2048" },
        .{ .dir = "test", .want = "app_test" },
        .{ .dir = "", .want = "app_" },
        .{ .dir = "a-name-that-is-longer-than-zig-allows", .want = "a_name_that_is_longer_than_zig_a" },
        .{ .dir = "2-names-that-are-longer-than-zig-allows", .want = "app_2_names_that_are_longer_than" },
    };

    for (cases) |case| {
        const got = try packageNameFromDir(gpa, case.dir);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(case.want, got);
        try std.testing.expect(std.zig.isValidId(got));
    }
}

test generateFingerprint {
    for ([_][]const u8{ "fresh", "my_app", "app_2048" }) |name| {
        const fingerprint = generateFingerprint(name);
        try std.testing.expectEqual(std.hash.Crc32.hash(name), @as(u32, @truncate(fingerprint >> 32)));

        const id: u32 = @truncate(fingerprint);
        try std.testing.expect(id != 0 and id != 0xffff_ffff);
    }
}

test "renderTemplate gives each project its own package identity" {
    const gpa = std.testing.allocator;
    for ([_][]const TemplateFile{ &vapor_templates, &reverb_templates }) |templates| {
        const zon = try findTemplate(templates, "build.zig.zon");
        const first = (try renderTemplate(gpa, zon, "alpha")).?;
        defer gpa.free(first);
        const second = (try renderTemplate(gpa, zon, "beta")).?;
        defer gpa.free(second);

        try std.testing.expect(std.mem.indexOf(u8, first, ".name = .alpha,") != null);
        try std.testing.expect(std.mem.indexOf(u8, second, ".name = .beta,") != null);

        // No placeholder may survive into a scaffolded project.
        for ([_][]const u8{ first, second }) |rendered| {
            try std.testing.expect(std.mem.indexOf(u8, rendered, name_placeholder) == null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, fingerprint_placeholder) == null);
        }
        // `linkLocal` fills this in.
        try std.testing.expect(std.mem.indexOf(u8, first, empty_dependencies) != null);
    }

    // Different names must not share a fingerprint — that collision is the
    // whole bug this rendering exists to prevent.
    try std.testing.expect(generateFingerprint("alpha") >> 32 != generateFingerprint("beta") >> 32);
}

test "renderTemplate names a server's program after the project" {
    const gpa = std.testing.allocator;
    const rendered = (try renderTemplate(gpa, try findTemplate(&reverb_templates, "build.zig"), "my_server")).?;
    defer gpa.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ".name = \"my_server\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "metal_project_name") == null);
}

test "renderTemplate copies every other template verbatim" {
    for (vapor_templates ++ reverb_templates) |file| {
        if (std.mem.indexOf(u8, file.content, "metal_project_name") != null) continue;
        try std.testing.expectEqual(
            @as(?[]const u8, null),
            try renderTemplate(std.testing.allocator, file, "alpha"),
        );
    }
}

fn findTemplate(templates: []const TemplateFile, path: []const u8) !TemplateFile {
    for (templates) |file| if (std.mem.eql(u8, file.path, path)) return file;
    return error.TemplateMissing;
}

/// Makes a vapor app or a reverb server. `local_path` is a checkout of that
/// framework to use, instead of the version this metal pins.
fn runCreateCommand(dir_name: []const u8, local_path: ?[]const u8) !u8 {
    const cwd = std.Io.Dir.cwd();
    const package: Packages = if (framework_type == .reverb) .reverb else .vapor;
    const name = @tagName(package);
    const templates: []const TemplateFile = if (package == .reverb) &reverb_templates else &vapor_templates;

    // Resolve the path before writing anything, so a typo leaves no
    // half-made project behind.
    const local_abs: ?[:0]u8 = if (local_path) |vp| blk: {
        const zon = try std.fs.path.join(allocator, &.{ vp, "build.zig.zon" });
        defer allocator.free(zon);
        cwd.access(main_init.io, zon, .{}) catch {
            MetalUI.printError("Not a checkout (no build.zig.zon)", vp);
            return ExitCode.usage;
        };
        break :blk try cwd.realPathFileAlloc(main_init.io, vp, allocator);
    } else null;
    defer if (local_abs) |p| allocator.free(p);

    // Probe first. `createDirPath` is mkdir -p: it succeeds on a directory that
    // already exists, so catching PathAlreadyExists from it never fires and
    // `create` would overwrite an existing project's files one by one.
    if (cwd.access(main_init.io, dir_name, .{})) |_| {
        MetalUI.printError("Directory already exists", dir_name);
        return ExitCode.failure;
    } else |_| {}

    try cwd.createDirPath(main_init.io, dir_name);

    var project_dir = try cwd.openDir(main_init.io, dir_name, .{});
    defer project_dir.close(main_init.io);

    MetalUI.printCreateStart(dir_name);

    const package_name = try packageNameFromDir(allocator, dir_name);
    defer allocator.free(package_name);

    for (templates, 0..) |file, i| {
        var buffer: [4096]u8 = undefined;
        const message = try std.fmt.bufPrint(&buffer, "Creating {s}", .{file.path});
        MetalUI.printCreateStep(i + 1, templates.len, message, "📄");

        if (std.fs.path.dirname(file.path)) |dirname| {
            try project_dir.createDirPath(main_init.io, dirname);
        }

        const new_file = try project_dir.createFile(main_init.io, file.path, .{});
        defer new_file.close(main_init.io);
        var w_buffer: [4096]u8 = undefined;
        var file_writer = new_file.writer(main_init.io, &w_buffer);

        const rendered = try renderTemplate(allocator, file, package_name);
        defer if (rendered) |content| allocator.free(content);

        try file_writer.interface.writeAll(rendered orelse file.content);
        try file_writer.interface.flush();
    }

    if (local_abs) |abs| {
        MetalUI.printStep("Linking", abs);
        linkLocal(name, project_dir, dir_name, abs) catch |err| {
            MetalUI.printError("Could not add the local dependency", @errorName(err));
            return ExitCode.failure;
        };
        MetalUI.printCreateSuccess(dir_name, name);
        return ExitCode.ok;
    }

    // Pull in the version this template is written against.
    MetalUI.printStep("Fetching", if (package == .reverb) "reverb" else "vapor " ++ vapor_pin);
    zigFetchSave(name, package.url(), .{ .path = dir_name }) catch {
        MetalUI.printError("Could not fetch into", dir_name);
        print("\n  {s}The files are on disk, but the project will not build until you{s}\n", .{ Ansi.dim, Ansi.reset });
        print("  {s}run `metal {s} add {s}` inside it.{s}\n\n", .{ Ansi.dim, name, name, Ansi.reset });
        // Files were written, so this is not a clean failure — but the scaffold
        // cannot build yet, and a script that chains `create && build` needs to
        // stop here rather than fail confusingly one step later.
        return ExitCode.failure;
    };

    MetalUI.printCreateSuccess(dir_name, name);
    return ExitCode.ok;
}

/// `create --example`: the files of an app in the examples repository, with a
/// name of its own. It keeps the vapor version it is tested with.
fn createFromExample(dir_name: []const u8, example: []const u8) !u8 {
    const io = main_init.io;
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(io, dir_name, .{})) |_| {
        MetalUI.printError("Directory already exists", dir_name);
        return ExitCode.failure;
    } else |_| {}

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const files = examples.fetch(arena, io, main_init.environ_map.get("METAL_EXAMPLES"), example) catch |err| return switch (err) {
        error.Unknown => ExitCode.usage,
        error.Failed => ExitCode.failure,
        else => |other| other,
    };

    const package_name = try packageNameFromDir(arena, dir_name);
    try cwd.createDirPath(io, dir_name);
    var project_dir = try cwd.openDir(io, dir_name, .{});
    defer project_dir.close(io);
    for (files) |file| {
        if (std.fs.path.dirname(file.path)) |parent| try project_dir.createDirPath(io, parent);
        const content = if (std.mem.eql(u8, file.path, "build.zig.zon"))
            try examples.renameProject(arena, file.content, package_name, generateFingerprint(package_name))
        else
            file.content;
        try project_dir.writeFile(io, .{
            .sub_path = file.path,
            .data = content,
            .flags = .{ .permissions = if (file.executable) .executable_file else .default_file },
        });
    }

    MetalUI.printCreateSuccess(dir_name, "vapor");
    return ExitCode.ok;
}

const empty_dependencies = ".dependencies = .{},";

/// Points the new project's build.zig.zon at a local checkout of vapor or
/// reverb, for developing it and an app side by side. Zig requires `.path` to
/// be relative to the build root.
fn linkLocal(name: []const u8, project_dir: std.Io.Dir, dir_name: []const u8, local_abs: []const u8) !void {
    const io = main_init.io;
    const project_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, dir_name, allocator);
    defer allocator.free(project_abs);
    const rel = try std.fs.path.relative(allocator, project_abs, null, project_abs, local_abs);
    defer allocator.free(rel);

    const zon = try project_dir.readFileAlloc(io, "build.zig.zon", allocator, .limited(64 * 1024));
    defer allocator.free(zon);

    const at = std.mem.indexOf(u8, zon, empty_dependencies) orelse return error.TemplateMissing;
    const updated = try std.fmt.allocPrint(allocator, "{s}.dependencies = .{{\n        .{s} = .{{ .path = \"{s}\" }},\n    }},{s}", .{
        zon[0..at], name, rel, zon[at + empty_dependencies.len ..],
    });
    defer allocator.free(updated);

    try project_dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = updated });
}

/// The vapor version new projects are pinned to. The scaffold templates are
/// written against this version's API, so it moves together with them, not on
/// its own: bump it when metal is released against a new vapor tag.
///
/// Must name a vapor tag (`git tag` name, e.g. "v3.1.0"); release.yml refuses
/// "main", which would let new apps float.
pub const vapor_ref = "v4.6.0";

/// What new apps get: `vapor_ref`, unless this metal was built with
/// `-Dvapor-ref=<tag or commit>`.
pub const vapor_pin = @import("build_options").vapor_ref orelse vapor_ref;

/// The component library that goes with `vapor_ref`; move them together.
const opaque_ref = "v0.1.30";

/// The packages `add` knows, by the name of their repository.
const Packages = enum {
    vapor,
    vaporize,
    @"opaque-ui",
    reverb,
    @"reverb-auth",
    @"pg-orm",
    @"reverb-errors",
    @"claude-zig",

    fn forServers(package: Packages) bool {
        return switch (package) {
            .vapor, .vaporize, .@"opaque-ui" => false,
            .reverb, .@"reverb-auth", .@"pg-orm", .@"reverb-errors", .@"claude-zig" => true,
        };
    }

    /// What it is called in build.zig.zon, and what you @import.
    fn importName(package: Packages) []const u8 {
        return switch (package) {
            .vapor, .vaporize, .reverb => @tagName(package),
            .@"opaque-ui" => "opaque_ui",
            .@"reverb-auth" => "reverb_auth",
            .@"pg-orm" => "pg_orm",
            .@"reverb-errors" => "reverb_errors",
            .@"claude-zig" => "claude",
        };
    }

    /// Vapor, reverb and opaque-ui at the version this metal is made for; the
    /// others at their newest.
    fn url(package: Packages) []const u8 {
        return switch (package) {
            .vapor => "git+https://github.com/senet-toolbox/vapor#" ++ vapor_pin,
            .reverb => @import("build_options").reverb_url,
            .@"opaque-ui" => "git+https://github.com/senet-toolbox/opaque#" ++ opaque_ref,
            inline else => |other| "git+https://github.com/senet-toolbox/" ++ @tagName(other),
        };
    }
};

fn printAvailablePackages() void {
    print("\n  {s}Available packages:{s}", .{ Ansi.dim, Ansi.reset });
    for (std.enums.values(Packages)) |package| {
        if (framework_type == .canopy or package.forServers() == (framework_type == .reverb)) print(" {s}", .{@tagName(package)});
    }
    print("\n\n", .{});
}

fn fetchPackage(name: []const u8) !void {
    const package = std.meta.stringToEnum(Packages, name) orelse {
        MetalUI.printError("Unknown package", name);
        printAvailablePackages();
        return error.PackageNotFound;
    };

    MetalUI.printStep("Fetching", name);

    zigFetchSave(package.importName(), package.url(), .inherit) catch {
        MetalUI.printError("Failed to fetch package", name);
        return error.ZigFetchFailed;
    };

    MetalUI.printSuccess("Added", name);

    // build.zig of a new server has reverb already, and a list for the rest.
    if (package.forServers() and package != .reverb) {
        const import = package.importName();
        print("\n  {s}To @import it, add this to build.zig:{s}\n\n", .{ Ansi.dim, Ansi.reset });
        print("    const {s} = b.dependency(\"{s}\", .{{ .target = target, .optimize = optimize }});\n\n", .{ import, import });
        print("  {s}and this to its imports:{s}\n\n", .{ Ansi.dim, Ansi.reset });
        print("    .{{ .name = \"{s}\", .module = {s}.module(\"{s}\") }},\n\n", .{ import, import, import });
    }
}

/// Runs `zig fetch --save=<name> <url>`.
///
/// Zig resolves the URL to a concrete commit, computes the hash and writes the
/// `.url` / `.hash` pair into build.zig.zon itself. Letting it do that is what
/// keeps installs on the current release — a hand-written version pin here goes
/// stale the moment vapor is tagged again.
///
/// Note: `--save` overwrites an existing dependency of the same name *keeping
/// its field name*, so a pre-existing `.path` entry would be left as a `.path`
/// holding a URL. Templates must therefore not pre-declare these packages.
fn zigFetchSave(package: []const u8, url: []const u8, cwd: std.process.Child.Cwd) !void {
    const save_arg = try std.fmt.allocPrint(allocator, "--save={s}", .{package});
    defer allocator.free(save_arg);

    var child = try std.process.spawn(main_init.io, .{
        .argv = &.{ "zig", "fetch", save_arg, url },
        .stdout = .pipe,
        .stderr = .pipe,
        .cwd = cwd,
    });

    const stdout = child.stdout.?;
    var read_buf: [4096]u8 = undefined;
    var file_reader = stdout.reader(main_init.io, &read_buf);
    const output = try file_reader.interface.allocRemaining(allocator, .limited(1024 * 1024));
    allocator.free(output);

    const result = try child.wait(main_init.io);
    if (result.exited != 0) return error.ZigFetchFailed;
}

const RunOptions = struct {
    static: bool = false,
    generate: bool = false,
    release: bool = false,
    ssg: bool = false,
    open: bool = false,
    port: ?u16 = null,
    host: ?[]const u8 = null,
    port_explicit: bool = false,
    /// The computer a server is built for, such as x86_64-linux-musl.
    target: ?[]const u8 = null,
    /// Build the app as a Mac program instead of a site.
    mac: bool = false,
    /// `release --mac` signs the app, unless this says not to.
    sign: bool = true,
};

/// There is no browser to reload when a Mac app is rebuilt.
fn ignoreWsText(_: []const u8) void {}

test "parseRunOptions reads --mac beside other flags" {
    const options = parseRunOptions(&.{ "--mac", "-r" });
    try std.testing.expect(options.mac and options.release);
    try std.testing.expect(!parseRunOptions(&.{"-r"}).mac);
    try std.testing.expect(options.sign and !parseRunOptions(&.{ "--mac", "--no-sign" }).sign);
}

fn parseRunOptions(args: []const [:0]const u8) RunOptions {
    var run_options = RunOptions{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.startsWith(u8, arg, "-")) {
            if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--static")) {
                run_options.static = true;
            } else if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--generate")) {
                run_options.generate = true;
            } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--release")) {
                run_options.release = true;
            } else if (std.mem.eql(u8, arg, "--ssg")) {
                run_options.ssg = true;
            } else if (std.mem.eql(u8, arg, "--mac")) {
                run_options.mac = true;
            } else if (std.mem.eql(u8, arg, "--no-sign")) {
                run_options.sign = false;
            } else if (std.mem.eql(u8, arg, "--open")) {
                run_options.open = true;
            } else if (std.mem.eql(u8, arg, "--port") or std.mem.eql(u8, arg, "-p")) {
                if (i + 1 < args.len) {
                    const parsed = std.fmt.parseInt(u16, args[i + 1], 10) catch {
                        MetalUI.printWarning("Invalid port", args[i + 1]);
                        i += 1;
                        continue;
                    };
                    run_options.port = parsed;
                    run_options.port_explicit = true;
                    i += 1;
                }
            } else if (std.mem.eql(u8, arg, "--target")) {
                if (i + 1 < args.len) {
                    run_options.target = args[i + 1];
                    i += 1;
                }
            } else if (std.mem.eql(u8, arg, "--host")) {
                if (i + 1 < args.len) {
                    run_options.host = args[i + 1];
                    i += 1;
                }
            } else {
                MetalUI.printWarning("Unknown flag", arg);
            }
        }
    }
    return run_options;
}

/// Best-effort check whether a TCP port is bindable on 127.0.0.1. We bind, then
/// immediately close — racy by definition, but enough for `is the dev server
/// already on this port?` UX.
const posix = @import("posix.zig");
fn isPortFree(port: u16) bool {
    const sock = posix.socket(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
        0,
    ) catch return false;
    defer posix.close(sock);

    // SO_REUSEADDR so previous TIME_WAIT sockets don't make us think the port is taken.
    const one: c_int = 1;
    _ = std.posix.setsockopt(
        sock,
        std.posix.SOL.SOCKET,
        std.posix.SO.REUSEADDR,
        std.mem.asBytes(&one),
    ) catch {};

    const self_addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;

    // Build a proper sockaddr_in from the parsed IpAddress
    var addr: std.posix.sockaddr.in = .{
        .family = std.posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast(self_addr.ip4.bytes),
        .zero = @splat(0),
    };

    const addr_len: std.posix.socklen_t = switch (self_addr) {
        .ip4 => @sizeOf(std.posix.sockaddr.in),
        .ip6 => @sizeOf(std.posix.sockaddr.in6),
    };

    posix.bind(sock, @ptrCast(&addr), addr_len) catch |err| {
        std.debug.print("Failed to bind socket: {any}\n", .{err});
        return false;
    };

    return true;
}

/// Returns the first free port in [start, start+span). Falls back to `start`
/// if nothing in the range is free so the caller still gets a deterministic value.
fn findFreePort(start: u16, span: u16) u16 {
    var p: u32 = start;
    while (p < @as(u32, start) + span and p < 65535) : (p += 1) {
        if (isPortFree(@intCast(p))) return @intCast(p);
    }
    return start;
}

fn findFreePortExcept(start: u16, span: u16, reserved_port: u16) u16 {
    var p: u32 = start;
    while (p < @as(u32, start) + span and p < 65535) : (p += 1) {
        const candidate: u16 = @intCast(p);
        if (candidate == reserved_port) continue;
        if (isPortFree(candidate)) return candidate;
    }

    if (start != reserved_port) return start;
    return start + 1;
}

/// Parses the tail of a `metal <fw> gen ...` invocation.
/// `gen_args` should already be sliced past the "gen" token, so the first
/// positional is the gen type and the second (optional) is the name.
fn parseGenOptions(gen_args: []const [:0]const u8) GenOptions {
    var options = GenOptions{};

    var positional_idx: usize = 0;
    var i: usize = 0;
    while (i < gen_args.len) : (i += 1) {
        const arg = gen_args[i];

        if (std.mem.startsWith(u8, arg, "-")) {
            if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
                if (i + 1 < gen_args.len) {
                    options.output_path = gen_args[i + 1];
                    i += 1;
                }
            } else if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
                options.quiet = true;
            } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--template")) {
                if (i + 1 < gen_args.len) {
                    options.template = gen_args[i + 1];
                    i += 1;
                }
            } else if (std.mem.eql(u8, arg, "--dry-run")) {
                options.dry_run = true;
            } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--force")) {
                options.force = true;
            } else {
                MetalUI.printWarning("Unknown flag", arg);
            }
        } else {
            switch (positional_idx) {
                0 => options.gen_type = arg,
                1 => options.name = arg,
                else => {},
            }
            positional_idx += 1;
        }
    }

    return options;
}

fn runGenCommand(contents: *const Contents, options: GenOptions) !void {
    // Validate the gen type before doing anything visible.
    const gen_type_enum = contents.getGenType(options.gen_type);
    const belongs = framework_type == .canopy or gen_type_enum.forServers() == (framework_type == .reverb);
    if (gen_type_enum == .null or !belongs) {
        MetalUI.printError("Unknown generation type", options.gen_type);
        print("  {s}Available:{s}", .{ Ansi.dim, Ansi.reset });
        for (std.enums.values(@TypeOf(gen_type_enum))) |gen_type| {
            if (gen_type == .null) continue;
            if (framework_type == .canopy or gen_type.forServers() == (framework_type == .reverb)) print(" {s}", .{@tagName(gen_type)});
        }
        print("\n\n", .{});
        return error.UnknownGenType;
    }

    if (!options.quiet) {
        MetalUI.printStep("Generating", options.gen_type);
    }

    try generateDefaultFile(contents, options, gen_type_enum);
}

fn generateDefaultFile(
    contents: *const Contents,
    options: GenOptions,
    gen_type_enum: @import("file_contents.zig").GenType,
) !void {
    const cwd = std.Io.Dir.cwd();
    const raw_name: []const u8 = options.name orelse "Basic";
    if (raw_name.len == 0) {
        MetalUI.printError("Missing name", "usage: metal <fw> gen <type> <Name>");
        return error.MissingName;
    }

    // Capitalized struct/file name (e.g. `home` → `Home`).
    const first_upper = std.ascii.toUpper(raw_name[0]);
    const rest = raw_name[1..];
    const struct_name = try std.fmt.allocPrint(allocator, "{c}{s}", .{ first_upper, rest });
    defer allocator.free(struct_name);

    // Resolve the final on-disk path.
    const output_path = if (options.output_path) |op|
        try allocator.dupe(u8, op)
    else
        try std.fmt.allocPrint(allocator, "{s}/{s}.zig", .{
            defaultGenDir(options.gen_type),
            struct_name,
        });
    defer allocator.free(output_path);

    // Refuse to overwrite without --force.
    if (!options.force) {
        if (cwd.statFile(main_init.io, output_path, .{})) |_| {
            MetalUI.printError("File already exists", output_path);
            print("  {s}Use {s}--force{s}{s} to overwrite\n\n", .{
                Ansi.dim,
                Ansi.bright_yellow,
                Ansi.reset,
                Ansi.dim,
            });
            return error.FileAlreadyExists;
        } else |_| {}
    }

    const content = try contents.getContent(.Gen, gen_type_enum, struct_name);

    if (options.dry_run) {
        MetalUI.printStep("Would create", output_path);
        print("  {s}── preview ──{s}\n", .{ Ansi.dim, Ansi.reset });
        // Print first ~20 lines so the user can sanity-check.
        const max_lines: usize = 20;
        var total_lines: usize = 0;
        var it1 = std.mem.splitScalar(u8, content, '\n');
        while (it1.next()) |_| total_lines += 1;

        var printed: usize = 0;
        var it2 = std.mem.splitScalar(u8, content, '\n');
        while (it2.next()) |line| {
            if (printed >= max_lines) break;
            print("  {s}{s}{s}\n", .{ Ansi.dim, line, Ansi.reset });
            printed += 1;
        }
        if (total_lines > printed) {
            print("  {s}… ({d} more lines){s}\n", .{ Ansi.dim, total_lines - printed, Ansi.reset });
        }
        print("\n", .{});
        return;
    }

    // Make parent dirs as needed.
    if (std.fs.path.dirname(output_path)) |parent| {
        try cwd.createDirPath(main_init.io, parent);
    }

    const file = cwd.createFile(main_init.io, output_path, .{ .truncate = true }) catch |err| {
        MetalUI.printError("Failed to create file", output_path);
        return err;
    };
    defer file.close(main_init.io);
    var w_buffer: [4096]u8 = undefined;
    var file_writer = file.writer(main_init.io, &w_buffer);
    try file_writer.interface.writeAll(content);
    // Without this the buffered bytes are dropped on close and the file is empty.
    try file_writer.interface.flush();

    if (!options.quiet) {
        MetalUI.printSuccess("Generated", output_path);
    }
}

fn buildCommand(cmds: []const []const u8) !void {
    if (std.mem.eql(u8, "x86_64-linux", cmds[0])) {
        try callCommand(&.{ "zig", "build-exe", "src/main.zig", "-target", "x86_64-linux", "-O", "ReleaseFast" });
        return;
    }
    if (std.mem.eql(u8, "arm-macos", cmds[0])) {
        try callCommand(&.{ "zig", "build-exe", "server.zig", "-target", "aarch64-macos", "-O", "ReleaseFast" });
        return;
    }
}

/// Whether `--mac` can work here; says why if not.
fn canBuildMac(opts: RunOptions) bool {
    if (framework_type != .vapor) {
        MetalUI.printError("--mac is for vapor apps", "usage: metal vapor run --mac");
        return false;
    }
    if (builtin.os.tag != .macos) {
        MetalUI.printError("--mac needs a Mac", "AppKit, which draws the window, is only there");
        return false;
    }
    const source = std.Io.Dir.cwd().readFileAlloc(main_init.io, "build.zig", allocator, .limited(1024 * 1024)) catch {
        MetalUI.printError("No build.zig here", "run this in the app's directory");
        return false;
    };
    defer allocator.free(source);
    if (std.mem.indexOf(u8, source, "addMacApp") == null) {
        MetalUI.printError(
            "This app's build.zig has no Mac build",
            "add vapor's addMacApp to it; see \"Running in a Mac window\" in vapor's README",
        );
        return false;
    }
    if (opts.generate or opts.static or opts.ssg or opts.port != null or opts.host != null) {
        MetalUI.printWarning("Ignored", "options for a site have no effect with --mac");
    }
    return true;
}

const default_build_command: []const []const u8 = &.{ "zig", "build" };

/// Where `zig build macos` installs the app.
const mac_exe_dir = "zig-out/macos";

/// A release is ReleaseSafe: size matters for wasm, which is downloaded on a
/// visit, and not here.
fn macBuildCommand(release: bool) []const []const u8 {
    return if (release) &.{ "zig", "build", "macos", "--release=safe" } else &.{ "zig", "build", "macos" };
}

test macBuildCommand {
    try std.testing.expectEqual(3, macBuildCommand(false).len);
    try std.testing.expectEqualStrings("--release=safe", macBuildCommand(true)[3]);
}

/// Whether `metal vapor run` keeps Zig running between builds: a plain debug
/// build, of an app that has vapor's `-Ddev`, with nothing against it in
/// metal.zon.
fn usesQuickBuild(opts: RunOptions, config: MetalConfigMod.MetalConfig, build_zig: []const u8) bool {
    if (opts.release or opts.generate or opts.static or opts.ssg) return false;
    if (config.build_command != null or config.quick_build == false) return false;
    return QuickBuild.isSupportedBy(build_zig);
}

test usesQuickBuild {
    const build_zig = "vapor_build.addDevOption(b, exe);";
    try std.testing.expect(usesQuickBuild(.{}, .{}, build_zig));
    try std.testing.expect(usesQuickBuild(.{}, .{ .quick_build = true }, build_zig));
    try std.testing.expect(!usesQuickBuild(.{}, .{ .quick_build = false }, build_zig));
    try std.testing.expect(!usesQuickBuild(.{}, .{ .build_command = &.{ "make", "site" } }, build_zig));
    try std.testing.expect(!usesQuickBuild(.{ .release = true }, .{}, build_zig));
    try std.testing.expect(!usesQuickBuild(.{ .static = true }, .{}, build_zig));
    try std.testing.expect(!usesQuickBuild(.{}, .{}, "b.installArtifact(exe);"));
}

/// Whether an app's build.zig has vapor's release step, which makes the whole
/// site. New apps have it since metal 3.4.0.
fn hasReleaseStep(build_zig: []const u8) bool {
    return std.mem.indexOf(u8, build_zig, "addRelease(") != null and
        std.mem.indexOf(u8, build_zig, "step(\"release\"") != null;
}

test hasReleaseStep {
    try std.testing.expect(hasReleaseStep(@embedFile("templates/build.zig")));
    try std.testing.expect(!hasReleaseStep("b.installArtifact(exe);"));
}

/// `metal vapor release`: the site to deploy, in release/. An app without the
/// step for it gets an optimized wasm in zig-out/release/, as before.
fn releaseSite(opts: RunOptions) !void {
    const build_zig = std.Io.Dir.cwd().readFileAlloc(main_init.io, "build.zig", allocator, .limited(1024 * 1024)) catch "";
    if (!hasReleaseStep(build_zig)) {
        try runBuild(opts);
        MetalUI.printSuccess("Output", "zig-out/release/vapor.wasm");
        MetalUI.printWarning(
            "No site",
            "this app's build.zig makes only the wasm; add vapor's addRelease, see \"Releasing\" in its README",
        );
        return;
    }
    var cmd: [6][]const u8 = .{ "zig", "build", "release", "--release=small", undefined, undefined };
    var len: usize = 4;
    if (opts.generate or opts.ssg) {
        cmd[len] = "-Dgenerate=true";
        len += 1;
    }
    if (opts.static) {
        cmd[len] = "-Dstatic=true";
        len += 1;
    }
    MetalUI.printStep("Building", "the site to deploy");
    runTimed(cmd[0..len], true) catch {
        MetalUI.printError("Build failed", "see errors above\n");
        return error.CommandFailed;
    };
    MetalUI.printSuccess("Output", "release/");
}

fn isBackend() bool {
    return framework_type == .reverb or framework_type == .canopy;
}

/// A server is ReleaseSafe, as a Mac app is: it still stops at a mistake such
/// as reading past the end of a list.
const server_release_command: []const []const u8 = &.{ "zig", "build", "--release=safe" };

/// `metal reverb build` and `release`: the program, in zig-out/bin.
fn buildServer(opts: RunOptions) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var command: std.ArrayList([]const u8) = .empty;
    try command.appendSlice(arena.allocator(), if (opts.release) server_release_command else default_build_command);
    if (opts.target) |target| {
        try command.append(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "-Dtarget={s}", .{target}));
    }
    MetalUI.printStep("Building", if (opts.release) "the server, release" else "the server, debug");
    runTimed(command.items, true) catch {
        MetalUI.printError("Build failed", "see errors above\n");
        return error.CommandFailed;
    };
    MetalUI.printSuccess("Output", "zig-out/bin/");
}

test "a server's options" {
    const options = parseRunOptions(&.{ "--target", "x86_64-linux-musl", "-r" });
    try std.testing.expectEqualStrings("x86_64-linux-musl", options.target.?);
    try std.testing.expect(options.release);
}

/// Build the zig project with the appropriate flags.
fn runBuild(opts: RunOptions) !void {
    var cmd_buf: [8][]const u8 = undefined;
    var cmd_len: usize = 0;

    cmd_buf[cmd_len] = "zig";
    cmd_len += 1;
    cmd_buf[cmd_len] = "build";
    cmd_len += 1;

    if (opts.generate) {
        cmd_buf[cmd_len] = "-Dgenerate=true";
        cmd_len += 1;
    }
    if (opts.static) {
        cmd_buf[cmd_len] = "-Dstatic=true";
        cmd_len += 1;
    }
    if (opts.release) {
        cmd_buf[cmd_len] = "--release=small";
        cmd_len += 1;
    }

    if (!opts.release) {
        MetalUI.printStep("Building", "debug");
        return runTimed(cmd_buf[0..cmd_len], true) catch {
            MetalUI.printError("Build failed", "see errors above\n");
            return error.CommandFailed;
        };
    } else {
        const total_release_steps = 4;
        std.debug.print("\n", .{});
        MetalUI.printStep("Release pipeline", "starting");

        runReleaseStage(
            1,
            total_release_steps,
            "Building --release=small",
            "Release-small build complete",
            cmd_buf[0..cmd_len],
        ) catch {
            MetalUI.printError("Build failed", "release-small stage failed");
            return error.CommandFailed;
        };

        runReleaseStage(
            2,
            total_release_steps,
            "Preparing release output folder",
            "Release output folder ready",
            &.{ "mkdir", "-p", "zig-out/release" },
        ) catch {
            MetalUI.printError("Build failed", "could not prepare zig-out/release");
            return error.FailedToCreateReleaseFolder;
        };

        runReleaseStage(
            3,
            total_release_steps,
            "Optimizing wasm with wasm-opt -Oz",
            "Wasm optimization complete",
            &.{
                "wasm-opt",
                "zig-out/bin/vapor.wasm",
                "-Oz",
                "-o",
                "zig-out/release/vapor.wasm",
                "--enable-bulk-memory",
                "--strip-debug",
                "--enable-sign-ext",
                "--enable-nontrapping-float-to-int",
            },
        ) catch {
            MetalUI.printError("Build failed", "wasm-opt stage failed");
            return error.FailedToOptimizeWasm;
        };

        runReleaseStage(
            4,
            total_release_steps,
            "Compressing wasm with brotli -q 11",
            "Brotli compression complete",
            &.{ "brotli", "-f", "-q", "11", "zig-out/release/vapor.wasm" },
        ) catch {
            MetalUI.printError("Build failed", "brotli compression failed");
            return error.CommandFailed;
        };
    }

    MetalUI.printSuccess("Build", "complete");
}

const FrameworkType = enum {
    none,
    vapor,
    reverb,
    canopy,
};

var framework_type: FrameworkType = .none;

// ─── File serving ────────────────────────────────────────────────────────────

const mimeTypes = .{
    .{ ".html", "text/html; charset=utf8" },
    .{ ".js", "application/javascript" },
    .{ ".wasm", "application/wasm" },
    .{ ".css", "text/css" },
    .{ ".png", "image/png" },
    .{ ".jpg", "image/jpeg" },
    .{ ".webp", "image/webp" },
    .{ ".gif", "image/gif" },
    .{ ".svg", "image/svg+xml" },
    .{ ".txt", "text/plain; charset=utf8" },
    .{ ".woff", "font/woff" },
    .{ ".woff2", "font/woff2" },
    .{ ".md", "text/html; charset=utf8" },
    .{ ".zig", "text/html; charset=utf8" },
    .{ ".tsx", "text/html; charset=utf8" },
    .{ ".mp4", "video/mp4" },
    .{ ".ico", "image/x-icon" },
};

const staticExtensions = .{
    ".wasm", ".js",  ".css",  ".png",  ".jpg",   ".webp", ".gif",
    ".svg",  ".ico", ".txt",  ".woff", ".woff2", ".zig",  ".md",
    ".tsx",  ".mp4", ".html",
};

const compressibleExtensions = .{
    .{ ".wasm", "application/wasm" },
    // .{ ".js", "application/javascript" },
    // .{ ".css", "text/css" },
    // .{ ".html", "text/html; charset=utf8" },
};

pub fn mimeForPath(path: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    inline for (mimeTypes) |kv| {
        if (std.mem.eql(u8, extension, kv[0])) return kv[1];
    }
    return "text/html; charset=utf8";
}

/// Strips the query string and fragment from a request target.
///
/// `handleRequest` matches on file extension, and `/static/app.js?v=3` has the
/// extension `.js?v=3` — so without this the cache-busting query strings every
/// browser sends would fall through to the SPA fallback.
pub fn requestPathOnly(target: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, target, "?#") orelse target.len;
    return target[0..end];
}

/// Whether a request path is safe to resolve against the project directory.
///
/// The dev server opens `"." ++ path`, so a `..` segment escapes the project
/// and reads anything the developer can read. That matters more than it looks:
/// this server has no authentication, and `--host 0.0.0.0` puts it on the
/// local network.
///
/// The check is a whitelist on structure rather than a blacklist on strings:
/// the path must be absolute, and every segment must be an ordinary name.
/// Percent-encoded dots are rejected too — nothing in this path decodes them
/// today, but that is a property of the current server, not a guarantee.
pub fn isSafeRequestPath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;

    // A NUL truncates the name at the syscall boundary, so "/a.css\x00/../.."
    // would be checked as one thing and opened as another.
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;

    // Backslash is a separator on Windows and an ordinary character here;
    // rejecting it keeps one meaning of a path across platforms.
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;

    if (std.ascii.findIgnoreCase(path, "%2e") != null) return false;
    if (std.ascii.findIgnoreCase(path, "%2f") != null) return false;
    if (std.ascii.findIgnoreCase(path, "%5c") != null) return false;

    var segments = std.mem.splitScalar(u8, path[1..], '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, "..")) return false;
    }

    return true;
}

test requestPathOnly {
    try std.testing.expectEqualStrings("/static/app.js", requestPathOnly("/static/app.js?v=3"));
    try std.testing.expectEqualStrings("/index.html", requestPathOnly("/index.html#top"));
    try std.testing.expectEqualStrings("/style.css", requestPathOnly("/style.css"));
    try std.testing.expectEqualStrings("/", requestPathOnly("/?a=b"));
    try std.testing.expectEqualStrings("", requestPathOnly("?a=b"));

    // The extension is what routing keys off, and a query string hides it.
    try std.testing.expectEqualStrings("text/css", mimeForPath(requestPathOnly("/a.css?v=1")));
}

test isSafeRequestPath {
    const safe = [_][]const u8{
        "/",
        "/index.html",
        "/static/style.css",
        "/deeply/nested/path/file.woff2",
        // A dot inside a segment is an ordinary character.
        "/a..b/c.js",
        "/...js",
        // A single dot segment cannot leave the directory.
        "/./a.css",
    };
    for (safe) |p| try std.testing.expect(isSafeRequestPath(p));

    const unsafe = [_][]const u8{
        // The extension check would let each of these through to openFile.
        "/../../../../etc/passwd.css",
        "/static/../../secrets.js",
        "/..",
        "/a/../../b.png",
        // Percent-encoded forms, in case anything upstream starts decoding.
        "/%2e%2e/%2e%2e/etc/passwd.css",
        "/%2E%2E/secrets.js",
        "/static%2f..%2fsecret.css",
        // Not absolute.
        "static/style.css",
        "",
        // Separator confusion and truncation.
        "/..\\..\\windows.css",
        "/a.css\x00/../../etc/passwd",
    };
    for (unsafe) |p| try std.testing.expect(!isSafeRequestPath(p));
}

test browsableHost {
    // A wildcard bind is not an address a browser can open.
    try std.testing.expectEqualStrings("localhost", browsableHost("0.0.0.0"));
    try std.testing.expectEqualStrings("localhost", browsableHost("::"));
    try std.testing.expectEqualStrings("127.0.0.1", browsableHost("127.0.0.1"));
    try std.testing.expectEqualStrings("192.168.1.10", browsableHost("192.168.1.10"));
}

test "dev server defaults to loopback" {
    // Loom's own default is 0.0.0.0. This server reads the project directory
    // with no authentication, so the default here has to override that.
    try std.testing.expectEqualStrings("127.0.0.1", default_host);
    try std.testing.expectEqualStrings("127.0.0.1", (ReverbConfig{}).host);
}

/// The page for a path with no prerendered file. vapor >= 2.1 writes
/// release/app.html, a client-rendered shell that renders any route (dynamic
/// ones, and /error for unknown paths); older releases only have the
/// prerendered home page, which would hydrate as the wrong route.
fn releaseFallback() []const u8 {
    std.Io.Dir.cwd().access(main_init.io, "release/app.html", .{}) catch return "./release/index.html";
    return "./release/app.html";
}

/// Whether a request is a page navigation. Browsers send `text/html` in Accept
/// when navigating; fetch() sends `*/*` unless told otherwise.
fn acceptsHtml(accept: []const u8) bool {
    return std.mem.indexOf(u8, accept, "text/html") != null;
}

test acceptsHtml {
    try std.testing.expect(acceptsHtml("text/html,application/xhtml+xml,*/*;q=0.8"));
    try std.testing.expect(!acceptsHtml("*/*"));
    try std.testing.expect(!acceptsHtml(""));
}

fn isStaticFile(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    inline for (staticExtensions) |ext| {
        if (std.mem.eql(u8, extension, ext)) return true;
    }
    return false;
}

var static_mode: bool = false;
var generate: bool = false;
var ssg: bool = false;
var release_mode: bool = false;
var allocator = std.heap.page_allocator;

fn sendDevContent(gpa: std.mem.Allocator, ctx: *Reverb.Context, content_type: []const u8, payload: []const u8) !void {
    // Client.write can retain a pending slice after this handler returns, so
    // this must not be freed here. It belongs to the per-request arena, which
    // is reset only when this thread takes its next request.
    const response = try std.fmt.allocPrint(
        gpa,
        "HTTP/1.1 200 OK\r\n" ++
            "Vary: Origin\r\n" ++
            "Cache-Control: no-store\r\n" ++
            "Content-Type: {s}\r\n" ++
            "Content-Length: {d}\r\n\r\n" ++
            "{s}",
        .{ content_type, payload.len, payload },
    );
    try ctx.RAW(response);
}

/// Scratch memory for building one response.
///
/// Reverb can hold on to a response slice after `handleRequest` returns, which
/// is why the previous code leaked every allocation on purpose. Resetting at
/// the *start* of the next request on this thread keeps that property — the
/// last response stays valid until this thread is asked for another one —
/// while bounding total usage at (threads x largest response) instead of
/// growing without limit for as long as the dev server runs.
threadlocal var request_arena: std.heap.ArenaAllocator = undefined;
threadlocal var request_arena_initialized: bool = false;

/// Must be called exactly once per request, before any response allocation.
fn beginRequest() std.mem.Allocator {
    if (request_arena_initialized) {
        _ = request_arena.reset(.retain_capacity);
    } else {
        request_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        request_arena_initialized = true;
    }
    return request_arena.allocator();
}

fn handleRequest(ctx: *Reverb.Context) !void {
    const ra = beginRequest();

    const request_path = requestPathOnly(ctx.http_header.path);
    var path: []const u8 = request_path;
    const mime = mimeForPath(path);

    if (std.ascii.findIgnoreCase(path, "com.chrome.devtools")) |_| {
        try ctx.STRING("Chrome Dev Tools Not found");
        return;
    }

    // Everything below resolves `path` against the project directory, so it has
    // to be known-good before the first join, not after.
    if (!isSafeRequestPath(path)) {
        try ctx.ERROR(400, "Bad request path");
        return;
    }

    if (generate or static_mode) {
        // Release/static mode: serve from release/ directory
        if (path.len <= 1) {
            // "/" -> serve the prerendered root index
            path = "/release/index.html";
        } else if (isStaticFile(path)) {
            // /static/style.css -> /release/static/style.css
            path = try std.fmt.allocPrint(ra, "/release{s}", .{path});
        } else {
            // /components -> /release/components/index.html
            path = try std.fmt.allocPrint(ra, "/release{s}/index.html", .{path});
        }
    } else {
        // Dev mode: SPA, everything goes to template.html except static files
        if (path.len <= 1) {
            path = "/template.html";
        } else if (isStaticFile(path)) {
            // serve as-is (e.g. /static/style.css from CWD)
        } else if (!acceptsHtml(ctx.http_header.accept)) {
            // A fetch() to a path the dev server does not have, e.g. an API
            // that is not running. Answering with the app shell would hand the
            // caller a 200 and a page of HTML instead of an error.
            try ctx.ERROR(404, "Not found");
            return;
        } else {
            path = "/template.html";
        }
    }

    if (std.ascii.findIgnoreCase(path, "vapor.wasm")) |_| {
        path = "/zig-out/bin/vapor.wasm";
        if (release_mode) path = "/zig-out/release/vapor.wasm";
    }

    // The JS runtime ships with vapor; the app's build installs the copy that
    // matches the wasm next to it.
    if (std.mem.eql(u8, path, "/bundle.min.js") or std.mem.eql(u8, path, "/browser.min.js")) {
        path = try std.fmt.allocPrint(ra, "/zig-out/bin{s}", .{path});
    }

    // Remembered so the release-mode fallback below can retry without the
    // compression suffix, rather than the unrewritten request path.
    const uncompressed_path = path;

    if (release_mode) {
        const encoding = ctx.http_header.accept_encoding;
        if (encoding.len > 1) {
            inline for (compressibleExtensions) |entry| {
                if (std.mem.eql(u8, mime, entry[1])) {
                    if (std.mem.indexOf(u8, encoding, "br") != null) {
                        path = try std.fmt.allocPrint(ra, "{s}.br", .{path});
                        ctx.http_header.content_encoding = "br";
                    } else if (std.mem.indexOf(u8, encoding, "gzip") != null) {
                        path = try std.fmt.allocPrint(ra, "{s}.gzip", .{path});
                        ctx.http_header.content_encoding = "gzip";
                    }
                }
            }
        }
    }

    const file_cwd = try std.fmt.allocPrint(ra, ".{s}", .{path});
    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(main_init.io, file_cwd, .{}) catch |err| blk: {
        std.debug.print("Opening file: {any} {s}\n", .{ err, file_cwd });
        if (release_mode and ctx.http_header.content_encoding.len > 0) {
            ctx.http_header.content_encoding = "";
            // Derived from `request_path`, not `ctx.http_header.path` — the raw
            // target still carries the query string, and only the stripped
            // form was checked by isSafeRequestPath.
            const original = try std.fmt.allocPrint(ra, ".{s}", .{uncompressed_path});
            break :blk cwd.openFile(main_init.io, original, .{}) catch {
                if (isStaticFile(request_path)) {
                    try ctx.ERROR(404, "Not found");
                    return;
                }
                // Fallback: in release mode serve the root index, in dev serve template
                const fallback = if (generate or static_mode) releaseFallback() else "./template.html";
                break :blk cwd.openFile(main_init.io, fallback, .{}) catch |fallback_err| {
                    std.debug.print("Opening file: {any} {s}\n", .{ fallback_err, fallback });
                    try ctx.ERROR(404, "Not found");
                    return;
                };
            };
        }
        // A missing asset is a 404. Only routes fall back to the app shell,
        // where the client-side router takes over.
        if (isStaticFile(request_path)) {
            try ctx.ERROR(404, "Not found");
            return;
        }
        const fallback = if (generate or static_mode) releaseFallback() else "./template.html";
        break :blk cwd.openFile(main_init.io, fallback, .{}) catch |fallback_err| {
            std.debug.print("Opening file: {any} {s}\n", .{ fallback_err, fallback });
            try ctx.ERROR(404, "Not found");
            return;
        };
    };

    // The page has to know which build it is, so metal can tell it of others.
    if (!release_mode and std.mem.endsWith(u8, path, "/template.html")) {
        defer file.close(main_init.io);
        var read_buf: [64 * 1024]u8 = undefined;
        var file_reader = file.reader(main_init.io, &read_buf);
        const content = file_reader.interface.allocRemaining(ra, .limited(1024 * 1024)) catch {
            try ctx.ERROR(500, "Failed to read template");
            return;
        };
        // Not freed on the way out: the arena holds these until this thread
        // starts its next request, which is after reverb has written them.
        const page = dev_reload.inject(ra, content) catch {
            try ctx.ERROR(500, "Failed to add the reload script");
            return;
        };
        try sendDevContent(ra, ctx, "text/html; charset=utf-8", page);
        return;
    }

    try ctx.FILE(file);
}

fn onConnection(_: *Reverb.WebSocket, _: *Reverb.Context) !void {}

/// Any text is the page's question.
fn onMessage(ws: *Reverb.WebSocket, message: Reverb.WebSocket.Message, _: *Reverb.Context) !void {
    if (message != .Text) return;
    var buffer: [64]u8 = undefined;
    // Its tab may just have closed.
    ws.sendTextUncompressed(dev_reload.answer(&buffer)) catch {};
}

/// Interface the dev server binds to unless `--host` or metal.zon says otherwise.
///
/// Loopback, not `0.0.0.0`: the dev server serves files out of the project
/// directory with no authentication, so the default must not be reachable from
/// the network.
pub const default_host = "127.0.0.1";

/// The address to put in a URL for the developer to click.
///
/// `0.0.0.0` is a valid thing to bind and a meaningless thing to browse to, so
/// the banner and `--open` get the loopback form instead.
pub fn browsableHost(bind_host: []const u8) []const u8 {
    if (std.mem.eql(u8, bind_host, "0.0.0.0")) return "localhost";
    if (std.mem.eql(u8, bind_host, "::")) return "localhost";
    return bind_host;
}

const ReverbConfig = struct {
    /// Read by reverb and handed to loom as `server_addr`. Loom's own default
    /// is `0.0.0.0`, which is why this is set explicitly on every path.
    host: []const u8 = default_host,
    port: u16 = 5173,
    max: usize = 1024,
    max_body_size: usize = 1024 * 1024 * 10,
};

pub fn initServer(host: []const u8, port: u16, local_allocator: std.mem.Allocator) !void {
    var server: Reverb.Server(ReverbConfig) = undefined;
    server.new(.{
        .host = host,
        .port = port,
        .max = 1024,
        .max_body_size = 1024 * 1024 * 10,
    }, local_allocator) catch |err| {
        std.debug.print("Server init failed: {s}\n", .{@errorName(err)});
        return err;
    };
    server.useCors(.{
        .cors_headers = .{
            .origin = .{ .override = "http://localhost:5173" },
            .headers = .{ .override = "Content-Type" },
            .credentials = .{ .override = "true" },
        },
    }) catch |err| {
        std.debug.print("Server CORS init failed: {s}\n", .{@errorName(err)});
        return err;
    };
    server.useWss(.{
        .onConnection = onConnection,
        .onMessage = onMessage,
        .max_body_size = 4 * 1024 * 1024,
    }) catch |err| {
        std.debug.print("Server WebSocket init failed: {s}\n", .{@errorName(err)});
        return err;
    };

    server.all(handleRequest, &.{}) catch |err| {
        std.debug.print("Server route init failed: {s}\n", .{@errorName(err)});
        return err;
    };
    server.listen() catch |err| {
        std.debug.print("Server listen failed: {s}\n", .{@errorName(err)});
        return err;
    };
    std.debug.print("Server listen returned unexpectedly\n", .{});
}

var local_allocator1 = std.heap.page_allocator;
var local_allocator2 = std.heap.page_allocator;

pub var main_init: std.process.Init = undefined;
/// Process exit codes.
///
/// A CLI that returns 0 after a failed build breaks every caller that composes
/// it — `metal vapor build && deploy`, `set -e` scripts, CI steps. Every path
/// out of `run` therefore carries an explicit code.
pub const ExitCode = struct {
    /// The command did what was asked.
    pub const ok: u8 = 0;
    /// The command ran and failed (build error, fetch error, watcher error).
    pub const failure: u8 = 1;
    /// The invocation itself was wrong (unknown command, missing argument).
    pub const usage: u8 = 2;
};

pub fn main(init: std.process.Init) !void {
    main_init = init;
    const code = run() catch |err| blk: {
        // `run` only propagates errors it has no better message for; anything
        // with a human explanation is reported at the call site and turned
        // into a code there.
        MetalUI.printError("metal failed", @errorName(err));
        break :blk ExitCode.failure;
    };
    if (code != ExitCode.ok) std.process.exit(code);
}

fn run() !u8 {
    // const allocator = main_init.arena.allocator(); // or use init.gpa
    const args = try main_init.minimal.args.toSlice(allocator);

    applyColorPolicy();

    // A bare `metal` is a request for help, not a mistake.
    if (args.len < 2) {
        MetalUI.printHelp();
        return ExitCode.ok;
    }

    const framework: []const u8 = args[1];

    // Allow bare `metal help` / `metal version` without a framework
    if (std.mem.eql(u8, framework, "help")) {
        MetalUI.printHelp();
        return ExitCode.ok;
    }
    if (std.mem.eql(u8, framework, "version")) {
        MetalUI.printVersion();
        return ExitCode.ok;
    }
    // Framework-agnostic utility commands
    if (std.mem.eql(u8, framework, "doctor")) {
        return runDoctorCommand();
    }
    if (std.mem.eql(u8, framework, "clean")) {
        return runCleanCommand();
    }
    if (std.mem.eql(u8, framework, "upgrade")) {
        return runUpgradeCommand();
    }

    framework_type = parseFramework(framework) orelse {
        MetalUI.printError("Unknown framework", framework);
        print("  {s}Available:{s} vapor, reverb, canopy\n\n", .{ Ansi.dim, Ansi.reset });
        return ExitCode.usage;
    };

    // Bare `metal <framework>` shows scoped help.
    if (args.len < 3) {
        MetalUI.printFrameworkHelp(framework);
        return ExitCode.ok;
    }

    const command = parseCommand(args[2]);

    switch (command) {
        .version => {
            MetalUI.printVersion();
            return ExitCode.ok;
        },

        .help => {
            MetalUI.printFrameworkHelp(framework);
            return ExitCode.ok;
        },

        .doctor => return runDoctorCommand(),

        .clean => return runCleanCommand(),

        .upgrade => return runUpgradeCommand(),

        .update => {
            const usage = "usage: metal <vapor or reverb> update [version, branch or commit]";
            const package: update.Package = switch (framework_type) {
                .vapor => .vapor,
                .reverb => .reverb,
                .canopy, .none => {
                    MetalUI.printError("Only vapor and reverb can be updated", usage);
                    return ExitCode.usage;
                },
            };
            if (args.len > 4 or (args.len == 4 and (args[3].len == 0 or args[3][0] == '-'))) {
                MetalUI.printError("Unknown option", usage);
                return ExitCode.usage;
            }
            return switch (try update.run(allocator, main_init.io, package, if (args.len == 4) args[3] else null)) {
                .ok => ExitCode.ok,
                .usage => ExitCode.usage,
                .failure => ExitCode.failure,
            };
        },

        .create => {
            if (args.len < 4) {
                MetalUI.printError("Missing project name", "usage: metal <framework> create <name>");
                return ExitCode.usage;
            }

            clearScreen();
            callCommand(&.{ "zig", "version" }) catch {
                MetalUI.printZigNotFound();
                return ExitCode.failure;
            };
            clearScreen();
            var local_path: ?[]const u8 = null;
            var example: ?[]const u8 = null;
            const path_option = if (framework_type == .reverb) "--reverb-path" else "--vapor-path";
            var i: usize = 4;
            while (i < args.len) : (i += 1) {
                if (std.mem.eql(u8, args[i], path_option)) {
                    i += 1;
                    if (i >= args.len) {
                        MetalUI.printError("Missing value", if (framework_type == .reverb)
                            "usage: metal reverb create <name> --reverb-path <dir>"
                        else
                            "usage: metal vapor create <name> --vapor-path <dir>");
                        return ExitCode.usage;
                    }
                    local_path = args[i];
                } else if (framework_type == .vapor and std.mem.eql(u8, args[i], "--example")) {
                    i += 1;
                    if (i >= args.len) {
                        MetalUI.printError("Missing value", "usage: metal vapor create <name> --example <app>");
                        return ExitCode.usage;
                    }
                    example = args[i];
                } else {
                    MetalUI.printError("Unknown option", args[i]);
                    return ExitCode.usage;
                }
            }
            if (example) |app| {
                if (local_path != null) {
                    MetalUI.printError("Use --example or --vapor-path", "an example comes with the vapor it is tested with");
                    return ExitCode.usage;
                }
                return createFromExample(args[3], app);
            }
            return runCreateCommand(args[3], local_path);
        },

        .add => {
            if (args.len < 4) {
                MetalUI.printError("Missing package name", "usage: metal <framework> add <package>");
                printAvailablePackages();
                return ExitCode.usage;
            }
            // fetchPackage prints its own diagnosis for both failure modes.
            fetchPackage(args[3]) catch |err| return switch (err) {
                error.PackageNotFound => ExitCode.usage,
                else => ExitCode.failure,
            };
            return ExitCode.ok;
        },

        .gen => {
            if (args.len < 4) {
                MetalUI.printError("Missing generation type", "usage: metal <framework> gen <type> <Name> [--output path] [--force] [--dry-run]");
                return ExitCode.usage;
            }
            const gen_args = args[3..];
            const gen_options = parseGenOptions(gen_args);
            var local_alloc = allocator;
            const contents = Contents{ .allocator = &local_alloc };
            runGenCommand(&contents, gen_options) catch |err| return switch (err) {
                error.UnknownGenType => ExitCode.usage,
                else => blk: {
                    MetalUI.printError("Generation failed", @errorName(err));
                    break :blk ExitCode.failure;
                },
            };
            return ExitCode.ok;
        },

        .run => {
            const run_args = if (args.len > 3) args[3..] else args[0..0];
            const run_options = parseRunOptions(run_args);
            generate = run_options.generate;
            static_mode = run_options.static;
            release_mode = run_options.release;
            ssg = run_options.ssg;

            // Load project-local config (metal.zon). null = no config = defaults.
            const loaded_cfg = MetalConfigMod.load(allocator) catch |err| blk: {
                MetalUI.printWarning("Failed to load metal.zon", @errorName(err));
                break :blk null;
            };
            defer if (loaded_cfg) |lc| MetalConfigMod.freeLoaded(lc);

            // Resolve the bind address: --host > metal.zon > loopback.
            //
            // The default is deliberately 127.0.0.1. This server reads files
            // from the project directory and has no authentication, so binding
            // every interface would expose a developer's working tree to the
            // local network. `--host 0.0.0.0` is the opt-in.
            const host: []const u8 = blk: {
                if (run_options.host) |h| break :blk h;
                if (loaded_cfg) |lc| {
                    if (lc.config.host) |h| break :blk h;
                }
                break :blk default_host;
            };

            // Install signal handler before spawning anything so a Ctrl-C during
            // build doesn't leave a zombie child.
            proc_state.install();

            // A Mac app is a window: there is nothing to serve.
            if (run_options.mac) {
                if (!canBuildMac(run_options)) return ExitCode.failure;
                MetalUI.printServerBanner(framework, 0, run_options);
                watcher.runWithConfig(0, local_allocator2, .{
                    .make_command = macBuildCommand(run_options.release),
                    .enable_keyboard_shortcuts = true,
                    .process_environ = main_init.minimal.environ,
                    .start_websocket_server = false,
                    .notify_websocket = ignoreWsText,
                    .run_installed_exe = true,
                    .installed_exe_dir = mac_exe_dir,
                    .mac_window = true,
                }) catch |err| {
                    MetalUI.printError("Watcher failed", @errorName(err));
                    return ExitCode.failure;
                };
                return ExitCode.ok;
            }

            // Backend frameworks (reverb, canopy) are their own server.
            // metal rebuilds on change and restarts that server: the
            // metal.zon `.run_command`, or else the one executable `zig
            // build` installed. It binds no port itself, so there is no
            // probing and no dev HTTP server.
            if (isBackend()) {
                // The app binds its own port. It is told which one in PORT, as
                // hosts do; an app that does not read that keeps its own.
                const wanted_port: ?u16 = run_options.port orelse if (loaded_cfg) |lc| lc.config.port else null;
                const display_port: u16 = wanted_port orelse blk: {
                    const text = main_init.environ_map.get("PORT") orelse break :blk 8080;
                    break :blk std.fmt.parseInt(u16, text, 10) catch 8080;
                };
                MetalUI.printServerBanner(framework, display_port, run_options);

                watcher.runWithConfig(display_port, local_allocator2, .{
                    .open_on_start = run_options.open,
                    .app_port = display_port,
                    .app_host = host,
                    .enable_keyboard_shortcuts = true,
                    .process_environ = main_init.minimal.environ,
                    .start_websocket_server = false,
                    .notify_websocket = null,
                    .server_port = wanted_port,
                    .make_command = (if (loaded_cfg) |lc| lc.config.build_command else null) orelse
                        if (run_options.release) server_release_command else default_build_command,
                    .run_after_build = if (loaded_cfg) |lc| lc.config.run_command else null,
                    .run_installed_exe = true,
                }) catch |err| {
                    MetalUI.printError("Watcher failed", @errorName(err));
                    return ExitCode.failure;
                };
                return ExitCode.ok;
            }

            // ── Vapor (frontend): metal spins up a dev server + watcher ──

            // Resolve effective port: --flag > metal.zon > default (5173)
            var requested_port: u16 = 5173;
            if (run_options.port) |p| {
                requested_port = p;
            } else if (loaded_cfg) |lc| {
                if (lc.config.port) |p| requested_port = p;
            }

            // Port resolution: if explicit and taken → bail; if implicit and
            // taken → fall back to the next free port in a small window.
            var effective_port: u16 = requested_port;
            if (!isPortFree(requested_port)) {
                if (run_options.port_explicit) {
                    var pbuf: [16]u8 = undefined;
                    const ps = std.fmt.bufPrint(&pbuf, "{d}", .{requested_port}) catch "?";
                    MetalUI.printError("Port already in use", ps);
                    return ExitCode.failure;
                }
                effective_port = findFreePort(requested_port + 1, 32);
                if (effective_port != requested_port) {
                    var pbuf: [64]u8 = undefined;
                    const msg = std.fmt.bufPrint(&pbuf, "{d} taken → using {d}", .{ requested_port, effective_port }) catch "auto-picked";
                    MetalUI.printWarning("Port", msg);
                }
            }

            MetalUI.printServerBanner(framework, effective_port, run_options);

            const metal_config: MetalConfigMod.MetalConfig = if (loaded_cfg) |lc| lc.config else .{};
            const build_zig = std.Io.Dir.cwd().readFileAlloc(main_init.io, "build.zig", allocator, .limited(1024 * 1024)) catch "";
            defer allocator.free(build_zig);
            const quick = usesQuickBuild(run_options, metal_config, build_zig);

            // Both have already explained a failure. A quick build is the
            // watcher's: it goes on after a mistake, too.
            if (metal_config.build_command) |build_command| {
                MetalUI.printStep("Building", "with build_command from metal.zon");
                runTimed(build_command, build_progress.isZigBuild(build_command)) catch {
                    MetalUI.printError("Build failed", "see errors above\n");
                    return ExitCode.failure;
                };
            } else if (!quick) {
                runBuild(run_options) catch return ExitCode.failure;
            }

            // The pages' questions come in over the same server as HTTP.
            dev_reload.start(quick);

            // Start HTTP + WebSocket server in a background thread
            const server_thread = try std.Thread.spawn(.{}, initServer, .{ host, effective_port, local_allocator1 });
            server_thread.detach();

            // Give the server a moment to bind
            Time.sleep(500 * std.time.ns_per_ms);

            // Start file watcher (blocks until quit) — recompiles on change
            // and sends WebSocket "refresh" to connected browsers
            watcher.runWithConfig(effective_port, local_allocator2, .{
                .open_on_start = run_options.open,
                .app_port = effective_port,
                .app_host = browsableHost(host),
                .enable_keyboard_shortcuts = true,
                .process_environ = main_init.minimal.environ,
                .start_websocket_server = false,
                .notify_websocket = dev_reload.tell,
                .make_command = metal_config.build_command orelse default_build_command,
                .quick_build = quick,
                // Otherwise it was built above; the watcher prints "ready".
                .initial_build = quick,
            }) catch |err| {
                MetalUI.printError("Watcher failed", @errorName(err));
                return ExitCode.failure;
            };
            return ExitCode.ok;
        },

        .release, .build => {
            // Ctrl-C ends the build too, and brings the cursor back.
            proc_state.install();
            const run_args = if (args.len > 3) args[3..] else args[0..0];
            var run_options = parseRunOptions(run_args);

            // `release` command implies release mode
            if (command == .release) run_options.release = true;

            generate = run_options.generate;
            static_mode = run_options.static;
            release_mode = run_options.release;

            if (run_options.mac) {
                if (!canBuildMac(run_options)) return ExitCode.failure;
                if (command == .release and run_options.sign) {
                    const loaded = MetalConfigMod.load(allocator) catch |err| {
                        MetalUI.printError("Failed to load metal.zon", @errorName(err));
                        return ExitCode.failure;
                    };
                    defer if (loaded) |config| MetalConfigMod.freeLoaded(config);
                    const options: mac_release.Options = if (loaded) |config| config.config.mac orelse .{} else .{};
                    const made = mac_release.run(allocator, main_init.io, options) catch |err| {
                        MetalUI.printError("Could not release the Mac app", @errorName(err));
                        return ExitCode.failure;
                    };
                    return if (made) ExitCode.ok else ExitCode.failure;
                }
                MetalUI.printStep("Building", if (run_options.release) "Mac app, release" else "Mac app, debug");
                runTimed(macBuildCommand(run_options.release), true) catch {
                    MetalUI.printError("Build failed", "see errors above");
                    return ExitCode.failure;
                };
                MetalUI.printSuccess("Output", mac_exe_dir);
                return ExitCode.ok;
            }

            // This is the one that matters most: `metal vapor build && deploy`
            // must not deploy a build that failed.
            if (isBackend()) {
                buildServer(run_options) catch return ExitCode.failure;
            } else if (command == .release) {
                releaseSite(run_options) catch return ExitCode.failure;
            } else {
                runBuild(run_options) catch return ExitCode.failure;
            }
            return ExitCode.ok;
        },

        .unknown => {
            MetalUI.printError("Unknown command", args[2]);
            print("  {s}Run {s}metal {s} help{s} for available commands\n\n", .{
                Ansi.dim,
                framework,
                Ansi.reset,
                Ansi.reset,
            });
            return ExitCode.usage;
        },
    }
}

pub fn clearScreen() void {
    print("\x1B[2J\x1B[H", .{});
}
