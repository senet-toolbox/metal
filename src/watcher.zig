// watcher.zig - Vapor Dev Server with Techy UI
const std = @import("std");
const fs = std.fs;
const process = std.process;
const time = std.time;
const heap = std.heap;
const Reverb = @import("reverb");
const ui = @import("techy_spinner.zig");
const builtin = @import("builtin");
const proc_state = @import("proc_state.zig");
const fs_watcher = @import("fs_watcher.zig");
const Time = @import("Time.zig");
const posix = @import("posix.zig");
const quick_build = @import("quick_build.zig");
const build_progress = @import("build_progress.zig");

pub const Config = struct {
    watch_paths: []const []const u8 = &.{"src"},
    build_command: []const []const u8 = &.{ "zig", "build" },
    make_command: []const []const u8 = &.{ "zig", "build" },
    run_dev_command: []const []const u8 = &.{ "zig", "run", "src/main.zig" },
    run_command: []const []const u8 = &.{"zig-out/bin/app"},
    file_extensions: []const []const u8 = &.{ ".zig", ".html", ".md" },
    exclude_dirs: []const []const u8 = &.{ "zig-cache", "zig-out" },
    debounce_ms: u64 = 100,
    project_name: []const u8 = "vapor-app",
    open_on_start: bool = false,
    app_host: []const u8 = "localhost",
    app_port: u16 = 5173,
    enable_keyboard_shortcuts: bool = true,
    process_environ: std.process.Environ = .empty,
    start_websocket_server: bool = true,
    notify_websocket: ?*const fn ([]const u8) void = null,
    /// When set, spawn this command after a successful build without waiting
    /// for it to exit.  The process is killed before the next rebuild.
    /// Useful for backend frameworks that are their own server.
    run_after_build: ?[]const []const u8 = null,
    /// With no `run_after_build`, run the one executable `zig build`
    /// installed into `zig-out/bin`, the same way. A backend's server is
    /// that executable, so `metal reverb run` needs no configuration.
    run_installed_exe: bool = false,
    /// Given to the server in the PORT variable, as hosts do.
    server_port: ?u16 = null,
    /// Where `run_installed_exe` looks.
    installed_exe_dir: []const u8 = "zig-out/bin",
    /// The app is a Mac window and not a server. It stays open until the next
    /// build has succeeded, and reopens behind the editor.
    mac_window: bool = false,
    /// Build once before watching. Off when the caller has just built, as
    /// `metal vapor run` does before starting its server.
    initial_build: bool = true,
    /// Keep Zig running and let it notice the changes, instead of running
    /// `make_command` after each. See quick_build.zig.
    quick_build: bool = false,
};

const InputState = struct {
    mutex: std.Io.Mutex = .{ .state = .{ .raw = .unlocked } },
    reload_requested: bool = false,
    open_requested: bool = false,
    quit_requested: bool = false,
    clear_requested: bool = false,
    help_requested: bool = false,
};

const RequestedInput = struct {
    reload: bool,
    open: bool,
    quit: bool,
    clear: bool,
    help: bool,
};

const WatchContext = struct {
    allocator: std.mem.Allocator,
    config: Config,
    last_mod_times: std.StringHashMap(i128),
    child_process: ?std.process.Child = null,
    /// Whether the app was started before, so a window opens in front once.
    started_before: bool = false,
    /// `findInstalledExe` explains a miss once, not after every rebuild.
    warned_about_exe: bool = false,
    input_state: *InputState,
    quick: ?quick_build.QuickBuild = null,
    /// When the file was saved that Zig is about to build in, in milliseconds.
    /// 0 when there is none. Zig itself says late that it has begun.
    saved_at: std.atomic.Value(i64) = .init(0),
    threaded: std.Io.Threaded = undefined,
    io: std.Io = undefined,

    pub fn init(allocator: std.mem.Allocator, config: Config, input_state: *InputState) !*WatchContext {
        const ctx = try allocator.create(WatchContext);
        ctx.* = .{
            .allocator = allocator,
            .config = config,
            .last_mod_times = std.StringHashMap(i128).init(allocator),
            .input_state = input_state,
            .threaded = std.Io.Threaded.init(allocator, .{
                .environ = config.process_environ,
            }),
        };
        ctx.io = ctx.threaded.io();
        return ctx;
    }

    pub fn deinit(self: *WatchContext) void {
        var it = self.last_mod_times.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.last_mod_times.deinit();
        self.allocator.destroy(self);
    }

    fn shouldWatch(self: *WatchContext, path: []const u8) bool {
        for (self.config.file_extensions) |ext| {
            if (std.mem.endsWith(u8, path, ext)) {
                for (self.config.exclude_dirs) |excluded| {
                    if (std.mem.indexOf(u8, path, excluded) != null) {
                        return false;
                    }
                }
                return true;
            }
        }
        return false;
    }

    fn killCurrentProcess(self: *WatchContext) !void {
        if (self.child_process) |*child| {
            child.kill(self.io);
            self.child_process = null;
            proc_state.app_pid.store(0, .release);
        }
    }

    /// Starts the app `zig build` made, if metal is to run one.
    fn startApp(self: *WatchContext) void {
        if (self.config.run_after_build) |run_argv| {
            self.spawnServer(run_argv);
        } else if (self.config.run_installed_exe) {
            if (self.findInstalledExe()) |exe_path| {
                defer self.allocator.free(exe_path);
                self.spawnServer(&.{exe_path});
            }
        }
    }

    fn sendWebSocketText(self: *WatchContext, message: []const u8) void {
        if (self.config.notify_websocket) |notify| {
            notify(message);
        } else {
            sendCurrentWsText(message);
        }
    }

    fn sinceSaved(self: *WatchContext) ?build_progress.Duration {
        const saved_at = self.saved_at.swap(0, .acq_rel);
        return if (saved_at == 0) null else .{ .ms = Time.milliTimestamp() - saved_at };
    }

    fn printBuilding() void {
        std.debug.print("{s}Building...{s}\n", .{ ui.Ansi.dim, ui.Ansi.reset });
    }

    fn printEnd(ok: bool, took: ?build_progress.Duration) void {
        const color = if (ok) ui.Ansi.bright_green else ui.Ansi.bright_red;
        const what = if (ok) "✓ Built" else "✗ Build failed";
        if (took) |duration| {
            const word = if (ok) "in" else "after";
            std.debug.print("{s}{s}{s} {s} {f}\n", .{ color, what, ui.Ansi.reset, word, duration });
        } else std.debug.print("{s}{s}{s}\n", .{ color, what, ui.Ansi.reset });
    }

    /// Starts Zig, again if it was running, and waits for its first build.
    fn startQuickBuild(self: *WatchContext) !void {
        const quick = &self.quick.?;
        const before = quick.reported.load(.acquire);
        if (!quick.live) printBuilding();
        self.sendWebSocketText("reloading");
        try quick.start();
        while (quick.reported.load(.acquire) == before) Time.sleep(10 * std.time.ns_per_ms);
    }

    /// Zig finished a build, or quit. Runs on the thread that reads its output.
    fn onQuickBuild(context: *anyopaque, event: quick_build.Event) void {
        const self: *WatchContext = @ptrCast(@alignCast(context));
        const output = switch (event) {
            .built => |result| result.output,
            .quit => |output| output,
        };
        if (output.len > 0) std.debug.print("\n{s}\n\n", .{output});
        if (event == .built and event.built.ok) {
            printEnd(true, self.sinceSaved() orelse event.built.took);
            self.sendWebSocketText("refresh");
            return;
        }
        printEnd(false, self.sinceSaved() orelse if (event == .built) event.built.took else null);
        self.sendWebSocketText("failed");
    }

    /// When build.zig and build.zig.zon last changed. Zig watches them too,
    /// but it quits when build.zig does not compile.
    fn buildFilesTime(self: *WatchContext) i128 {
        var newest: i128 = 0;
        for ([_][]const u8{ "build.zig", "build.zig.zon" }) |path| {
            const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch continue;
            newest = @max(newest, stat.mtime.nanoseconds);
        }
        return newest;
    }

    fn buildAndRun(self: *WatchContext) !void {
        if (self.quick != null) return self.startQuickBuild();

        // A window can stay open until there is a new one; a server has to
        // give up its port.
        if (!self.config.mac_window) try self.killCurrentProcess();

        self.sendWebSocketText("reloading");

        const live = build_progress.isZigBuild(self.config.make_command);
        if (!live or !build_progress.isLive()) printBuilding();
        const result = try build_progress.run(self.allocator, self.io, self.config.make_command, "Building", live);
        printEnd(result.ok, result.took);
        if (!result.ok) return self.sendWebSocketText("failed");
        self.sendWebSocketText("refresh");

        // For backend frameworks and Mac apps: start the app after a
        // successful build. It runs until it is killed for the next one.
        try self.killCurrentProcess();
        self.startApp();
    }

    fn scanForChanges(self: *WatchContext) !?[]const u8 {
        const cwd = std.Io.Dir.cwd();
        var first_changed_path: ?[]const u8 = null;

        for (self.config.watch_paths) |watch_path| {
            var dir = try cwd.openDir(self.io, watch_path, .{ .iterate = true });
            defer dir.close(self.io);

            var walker = try dir.walk(self.allocator);
            defer walker.deinit();

            while (try walker.next(self.io)) |entry| {
                const path = try std.fs.path.join(self.allocator, &.{ watch_path, entry.path });

                if (!self.shouldWatch(path)) {
                    self.allocator.free(path);
                    continue;
                }

                // An editor that saves by renaming may have just moved it.
                const stat = cwd.statFile(self.io, path, .{}) catch {
                    self.allocator.free(path);
                    continue;
                };
                const mod_time = stat.mtime.nanoseconds;

                if (self.last_mod_times.getEntry(path)) |existing| {
                    if (existing.value_ptr.* != mod_time) {
                        existing.value_ptr.* = mod_time;
                        if (first_changed_path == null) first_changed_path = existing.key_ptr.*;
                    }
                    self.allocator.free(path);
                    continue;
                }

                self.last_mod_times.put(path, mod_time) catch |err| {
                    self.allocator.free(path);
                    return err;
                };
                if (first_changed_path == null) first_changed_path = path;
            }
        }

        return first_changed_path;
    }

    /// Starts the app's own server. A failure is reported and the watcher
    /// carries on, so the next save can fix whatever stopped it.
    fn spawnServer(self: *WatchContext, argv: []const []const u8) void {
        const in_background = self.config.mac_window and self.started_before;
        var environ_map: ?std.process.Environ.Map = null;
        defer if (environ_map) |*map| map.deinit();
        if (in_background or self.config.server_port != null) {
            environ_map = self.config.process_environ.createMap(self.allocator) catch null;
        }
        if (environ_map) |*map| {
            // A window that reopens after a save must not take the keyboard
            // from the editor; vapor's `run` reads this.
            if (in_background) map.put("VAPOR_BACKGROUND", "1") catch {};
            if (self.config.server_port) |port| {
                var text: [5]u8 = undefined;
                map.put("PORT", std.fmt.bufPrint(&text, "{d}", .{port}) catch unreachable) catch {};
            }
        }
        self.started_before = true;

        // stdin stays with metal: the keyboard shortcuts read it.
        const child = std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = .ignore,
            .environ_map = if (environ_map) |*map| map else null,
        }) catch |err| {
            std.debug.print("{s}Could not start {s}: {s}{s}\n", .{
                ui.Ansi.bright_red,
                argv[0],
                @errorName(err),
                ui.Ansi.reset,
            });
            return;
        };
        proc_state.app_pid.store(child.id.?, .release);
        self.child_process = child;
        std.debug.print("{s}Started {s}{s}\n", .{ ui.Ansi.dim, argv[0], ui.Ansi.reset });
    }

    /// The path of the one executable in `installed_exe_dir`, owned by the caller.
    /// Null, said once, when there is none or more than one: metal cannot
    /// tell which is the server then, and metal.zon's `.run_command` can.
    fn findInstalledExe(self: *WatchContext) ?[]u8 {
        const bin_dir = self.config.installed_exe_dir;
        var dir = std.Io.Dir.cwd().openDir(self.io, bin_dir, .{ .iterate = true }) catch {
            self.warnNoExe("zig build installed nothing into");
            return null;
        };
        defer dir.close(self.io);

        var found: ?[]u8 = null;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .file or !isExecutable(self.io, dir, entry.name)) continue;
            if (found) |first| {
                self.allocator.free(first);
                self.warnNoExe("there is more than one executable in");
                return null;
            }
            found = std.fs.path.join(self.allocator, &.{ bin_dir, entry.name }) catch return null;
        }
        if (found == null) self.warnNoExe("zig build installed no executable into");
        return found;
    }

    fn warnNoExe(self: *WatchContext, reason: []const u8) void {
        if (self.warned_about_exe) return;
        self.warned_about_exe = true;
        std.debug.print(
            "{s}Not starting the app: {s} {s}.{s}\n",
            .{ ui.Ansi.bright_yellow, reason, self.config.installed_exe_dir, ui.Ansi.reset },
        );
        if (self.config.mac_window) return;
        std.debug.print(
            "{s}Name it in metal.zon: .run_command = .{{ \"zig-out/bin/<name>\" }}{s}\n",
            .{ ui.Ansi.dim, ui.Ansi.reset },
        );
    }

    /// The box claims a server, so it shows only when one is running.
    fn printReady(self: *WatchContext) void {
        if (self.config.mac_window) return;
        const serving = self.child_process != null or
            self.config.start_websocket_server or
            self.config.notify_websocket != null;
        if (serving) ui.serverReady(self.config.app_port);
    }

    fn openAppUrl(self: *WatchContext) !void {
        // Opens the window again, in front, e.g. after it was closed.
        if (self.config.mac_window) {
            try self.killCurrentProcess();
            self.started_before = false;
            self.startApp();
            return;
        }

        const url = try std.fmt.allocPrint(self.allocator, "http://{s}:{d}", .{
            self.config.app_host,
            self.config.app_port,
        });
        defer self.allocator.free(url);

        var cmd: []const []const u8 = undefined;
        switch (builtin.os.tag) {
            .macos => cmd = &.{ "open", url },
            .linux => cmd = &.{ "xdg-open", url },
            .windows => cmd = &.{ "cmd", "/C", "start", "", url },
            else => {
                std.debug.print(
                    "{s}Auto-open not supported on this OS{s}\n",
                    .{ ui.Ansi.bright_yellow, ui.Ansi.reset },
                );
                return;
            },
        }

        var child = try std.process.spawn(self.io, .{
            .argv = cmd,
            .stderr = .ignore,
            .stdout = .ignore,
        });

        _ = try child.wait(self.io);

        std.debug.print(
            "{s}Opened {s}{s}\n",
            .{ ui.Ansi.dim, url, ui.Ansi.reset },
        );
    }
};

fn isExecutable(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    if (builtin.os.tag == .windows) {
        return std.ascii.endsWithIgnoreCase(name, ".exe");
    } else {
        const stat = dir.statFile(io, name, .{}) catch return false;
        return stat.permissions.toMode() & 0o111 != 0;
    }
}

fn consumeInput(state: *InputState) RequestedInput {
    std.Io.Threaded.mutexLockUncancelable(&state.mutex);
    defer std.Io.Threaded.mutexUnlock(&state.mutex);

    const requested: RequestedInput = .{
        .reload = state.reload_requested,
        .open = state.open_requested,
        .quit = state.quit_requested,
        .clear = state.clear_requested,
        .help = state.help_requested,
    };
    state.reload_requested = false;
    state.open_requested = false;
    state.clear_requested = false;
    state.help_requested = false;
    // quit_requested is sticky — once set, the watcher should exit.
    return requested;
}

fn printShortcutsHelp() void {
    std.debug.print("\n  {s}Shortcuts:{s}\n", .{ ui.Ansi.bright_cyan, ui.Ansi.reset });
    std.debug.print("    {s}r{s}  rebuild now\n", .{ ui.Ansi.bright_yellow, ui.Ansi.reset });
    std.debug.print("    {s}o{s}  open the app\n", .{ ui.Ansi.bright_yellow, ui.Ansi.reset });
    std.debug.print("    {s}c{s}  clear screen\n", .{ ui.Ansi.bright_yellow, ui.Ansi.reset });
    std.debug.print("    {s}?{s}  this help\n", .{ ui.Ansi.bright_yellow, ui.Ansi.reset });
    std.debug.print("    {s}q{s}  quit\n\n", .{ ui.Ansi.bright_yellow, ui.Ansi.reset });
}

fn keyboardInputLoop(ctx: *WatchContext) !void {
    if (!ctx.config.enable_keyboard_shortcuts) return;
    if (builtin.os.tag == .windows) return;

    const stdin_fd = std.posix.STDIN_FILENO;

    // Only enter raw mode if stdin is a tty — otherwise reads would burn CPU
    // and termios calls would fail.
    if (!posix.isatty(stdin_fd)) return;

    const original = posix.tcgetattr(stdin_fd) catch return;
    var raw = original;
    // Disable canonical line buffering and echo, but KEEP ISIG so Ctrl-C still
    // delivers SIGINT to our handler in proc_state.zig.
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;

    posix.tcsetattr(stdin_fd, .NOW, raw) catch return;
    proc_state.rememberRawMode(stdin_fd, original);
    defer {
        posix.tcsetattr(stdin_fd, .NOW, original) catch {};
        proc_state.forgetRawMode();
    }

    var byte: [1]u8 = undefined;
    while (true) {
        const n = std.posix.read(stdin_fd, &byte) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return,
        };
        if (n == 0) return; // EOF
        const key = std.ascii.toLower(byte[0]);

        std.Io.Threaded.mutexLockUncancelable(&ctx.input_state.mutex);
        switch (key) {
            'r' => ctx.input_state.reload_requested = true,
            'o' => ctx.input_state.open_requested = true,
            'c' => ctx.input_state.clear_requested = true,
            '?', 'h' => ctx.input_state.help_requested = true,
            'q' => {
                ctx.input_state.quit_requested = true;
                std.Io.Threaded.mutexUnlock(&ctx.input_state.mutex);
                return;
            },
            else => {},
        }
        std.Io.Threaded.mutexUnlock(&ctx.input_state.mutex);
    }
}

fn watchFiles(self: *WatchContext) !void {
    if (self.config.quick_build) self.quick = .{
        .gpa = self.allocator,
        .io = self.io,
        .color = ui.Ansi.enabled,
        .live = build_progress.isLive(),
        .context = self,
        .report = WatchContext.onQuickBuild,
    };
    defer if (self.quick) |*quick| quick.stop();
    var build_files_time = self.buildFilesTime();
    // A changed file that is not Zig, waiting to see whether Zig builds it in.
    var pending: ?struct { since: i64, reported: u32 } = null;

    // Initial file scan to populate mod times
    _ = try self.scanForChanges();

    if (self.config.initial_build) try self.buildAndRun();

    // Show server ready message
    self.printReady();
    std.debug.print(
        "{s}Shortcuts:{s} {s}r{s} reload  {s}o{s} open  {s}c{s} clear  {s}?{s} help  {s}q{s} quit\n",
        .{
            ui.Ansi.dim,         ui.Ansi.reset,
            ui.Ansi.bright_cyan, ui.Ansi.reset,
            ui.Ansi.bright_cyan, ui.Ansi.reset,
            ui.Ansi.bright_cyan, ui.Ansi.reset,
            ui.Ansi.bright_cyan, ui.Ansi.reset,
            ui.Ansi.bright_cyan, ui.Ansi.reset,
        },
    );

    if (self.config.open_on_start) {
        self.openAppUrl() catch |err| {
            std.debug.print("{s}Failed to open browser: {s}{s}\n", .{
                ui.Ansi.bright_yellow,
                @errorName(err),
                ui.Ansi.reset,
            });
        };
    }

    // Try to set up a native filesystem-event watcher. If it fails, fall back
    // to pure polling (the loop below already handles either case via the
    // is_native flag).
    var maybe_fs_watcher: ?fs_watcher.Watcher = fs_watcher.Watcher.init(
        self.allocator,
        self.config.watch_paths,
    ) catch |err| blk: {
        std.debug.print(
            "{s}fs_watcher init failed ({s}); using polling{s}\n",
            .{ ui.Ansi.dim, @errorName(err), ui.Ansi.reset },
        );
        break :blk null;
    };
    defer if (maybe_fs_watcher) |*w| w.deinit();

    const using_native = maybe_fs_watcher != null and fs_watcher.Watcher.is_native;

    if (try self.scanForChanges()) |changed_path| {
        ui.fileChanged(changed_path);
        // Zig, if it is running, has seen this for itself.
        if (self.quick == null) try self.buildAndRun();
    }

    // Watch loop
    std.debug.print(
        "{s}Watching for changes... ({s}){s}\n",
        .{
            ui.Ansi.dim,
            if (using_native) "native fs events" else "polling",
            ui.Ansi.reset,
        },
    );

    while (true) {
        const requested = consumeInput(self.input_state);

        if (requested.reload) {
            std.debug.print(
                "{s}{s}Manual reload requested{s}\n",
                .{ ui.Ansi.clear_line, ui.Ansi.bright_cyan, ui.Ansi.reset },
            );
            try self.buildAndRun();
            std.debug.print("{s}Watching for changes...{s}\n", .{ ui.Ansi.dim, ui.Ansi.reset });
        }

        if (requested.open) {
            self.openAppUrl() catch |err| {
                std.debug.print("{s}Failed to open browser: {s}{s}\n", .{
                    ui.Ansi.bright_yellow,
                    @errorName(err),
                    ui.Ansi.reset,
                });
            };
        }

        if (requested.clear) {
            std.debug.print("{s}", .{ui.Ansi.clear_screen});
            self.printReady();
            std.debug.print("{s}Watching for changes...{s}\n", .{ ui.Ansi.dim, ui.Ansi.reset });
        }

        if (requested.help) {
            printShortcutsHelp();
        }

        if (requested.quit) {
            std.debug.print(
                "\n{s}Shutting down...{s}\n",
                .{ ui.Ansi.bright_cyan, ui.Ansi.reset },
            );
            self.killCurrentProcess() catch {};
            return;
        }

        // Wait for filesystem activity (or the input thread, indirectly via
        // its 150ms cap). Native backends return immediately on real changes
        // and otherwise sleep efficiently; the polling fallback just sleeps.
        const should_scan = if (maybe_fs_watcher) |*w|
            w.wait(150)
        else blk: {
            Time.sleep(150 * std.time.ns_per_ms);
            break :blk true;
        };

        if (self.quick) |*quick| {
            const changed = if (should_scan) try self.scanForChanges() else null;
            const build_files_now = self.buildFilesTime();
            const build_files_changed = build_files_now != build_files_time;
            build_files_time = build_files_now;
            if (changed) |changed_path| {
                ui.fileChanged(changed_path);
                // Now, if a file came from elsewhere with an old date.
                const now = Time.milliTimestamp();
                const saved: i64 = @intCast(@divTrunc(self.last_mod_times.get(changed_path) orelse 0, std.time.ns_per_ms));
                self.saved_at.store(if (saved > now - 2000 and saved <= now) saved else now, .release);
                if (!std.mem.endsWith(u8, changed_path, ".zig")) pending = .{
                    .since = Time.milliTimestamp(),
                    .reported = quick.reported.load(.acquire),
                };
            }
            if (!quick.alive.load(.acquire)) {
                if (changed != null or build_files_changed) try self.startQuickBuild();
            } else if (pending) |file| {
                if (quick.reported.load(.acquire) != file.reported) {
                    pending = null;
                } else if (Time.milliTimestamp() - file.since > 500) {
                    // Not part of the program: the page may load it itself.
                    pending = null;
                    self.saved_at.store(0, .release);
                    self.sendWebSocketText("refresh");
                }
            }
            continue;
        }

        if (should_scan) {
            if (try self.scanForChanges()) |changed_path| {
                ui.fileChanged(changed_path);
                try self.buildAndRun();
                std.debug.print("{s}Watching for changes...{s}\n", .{ ui.Ansi.dim, ui.Ansi.reset });
            }
        } else {
            continue;
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
//  WebSocket Handlers
// ═══════════════════════════════════════════════════════════════════════════════

var current_ws: ?*Reverb.WebSocket = null;
var ws_mutex: std.Io.Mutex = .{ .state = .{ .raw = .unlocked } };

// Simple ring buffer for cross-thread WS messages (watcher → sender thread).
const WS_QUEUE_SIZE = 8;
var ws_queue: [WS_QUEUE_SIZE][]const u8 = undefined;
var ws_queue_head: usize = 0; // next write slot
var ws_queue_tail: usize = 0; // next read slot
var ws_queue_ready: bool = false;

fn wsQueuePush(message: []const u8) void {
    std.Io.Threaded.mutexLockUncancelable(&ws_mutex);
    defer std.Io.Threaded.mutexUnlock(&ws_mutex);
    const next_head = (ws_queue_head + 1) % WS_QUEUE_SIZE;
    if (next_head == ws_queue_tail) return; // full, drop message
    ws_queue[ws_queue_head] = message;
    ws_queue_head = next_head;
}

fn wsQueuePop() ?[]const u8 {
    std.Io.Threaded.mutexLockUncancelable(&ws_mutex);
    defer std.Io.Threaded.mutexUnlock(&ws_mutex);
    if (ws_queue_tail == ws_queue_head) return null;
    const message = ws_queue[ws_queue_tail];
    ws_queue_tail = (ws_queue_tail + 1) % WS_QUEUE_SIZE;
    return message;
}

fn onConnection(ws: *Reverb.WebSocket, _: *Reverb.Context) !void {
    std.debug.print("Client connected\n", .{});
    std.Io.Threaded.mutexLockUncancelable(&ws_mutex);
    current_ws = ws;
    std.Io.Threaded.mutexUnlock(&ws_mutex);
    try ws.sendText("connected");
}

fn onMessage(_: *Reverb.WebSocket, message: Reverb.WebSocket.Message, _: *Reverb.Context) !void {
    switch (message) {
        .Text => |text| {
            std.debug.print("{s}Message: {s}{s}\n", .{ ui.Ansi.dim, text, ui.Ansi.reset });
        },
        .Close => {
            std.Io.Threaded.mutexLockUncancelable(&ws_mutex);
            current_ws = null;
            std.Io.Threaded.mutexUnlock(&ws_mutex);
        },
        else => {},
    }
}

/// Pushes a message onto the queue for the sender thread to deliver.
fn sendCurrentWsText(message: []const u8) void {
    if (ws_queue_ready) {
        wsQueuePush(message);
    }
}

/// Runs on its own thread. Polls the queue and sends each message
/// through the WebSocket connection.
fn wsSenderLoop() void {
    while (true) {
        if (wsQueuePop()) |message| {
            std.Io.Threaded.mutexLockUncancelable(&ws_mutex);
            const ws = current_ws;
            std.Io.Threaded.mutexUnlock(&ws_mutex);
            if (ws) |w| {
                w.sendText(message) catch {
                    std.Io.Threaded.mutexLockUncancelable(&ws_mutex);
                    current_ws = null;
                    std.Io.Threaded.mutexUnlock(&ws_mutex);
                };
            }
        } else {
            // No messages — sleep briefly to avoid busy-spinning.
            Time.sleep(10 * std.time.ns_per_ms);
        }
    }
}

fn refreshWss() !void {
    sendCurrentWsText("refresh");
}

fn reloading() !void {
    sendCurrentWsText("reloading");
}

fn handleRequest(_: *Reverb.Context) !void {}

const ReverbConfig = struct {
    /// Loopback, matching the dev HTTP server. Loom's own default is 0.0.0.0,
    /// and an unauthenticated reload socket has no business on the network.
    host: []const u8 = "127.0.0.1",
    port: u16 = 3003,
    max: usize = 1024,
    max_body_size: usize = 1024 * 1024 * 10,
};

fn createWSS(port: u16, allocator: std.mem.Allocator) !void {
    var server: Reverb.Server(ReverbConfig) = undefined;
    try server.new(.{
        .port = port,
        .max = 1024,
        .max_body_size = 1024 * 1024 * 10,
    }, allocator);
    try server.useWss(.{
        .onConnection = onConnection,
        .onMessage = onMessage,
        .max_body_size = 4 * 1024 * 1024,
    });
    std.debug.print("Listening on port {d}\n", .{port});
    try server.listen();
}

// ═══════════════════════════════════════════════════════════════════════════════
//  Public API
// ═══════════════════════════════════════════════════════════════════════════════

pub fn run(port: u16, allocator: std.mem.Allocator) !void {
    runWithConfig(port, allocator, Config{}) catch {};
}

pub fn runWithConfig(port: u16, allocator: std.mem.Allocator, config: Config) !void {
    const input_state = try allocator.create(InputState);
    input_state.* = .{};
    defer allocator.destroy(input_state);

    const ctx = try WatchContext.init(allocator, config, input_state);
    defer ctx.deinit();

    if (config.start_websocket_server) {
        // Init the WS message queue + sender thread
        ws_queue_ready = true;
        var sender_thread = try std.Thread.spawn(.{}, wsSenderLoop, .{});
        sender_thread.detach();

        // Start WebSocket server in background
        var server_thread = try std.Thread.spawn(.{}, createWSS, .{ port, allocator });
        server_thread.detach();

        Time.sleep(500 * std.time.ns_per_ms);
    }

    if (config.enable_keyboard_shortcuts) {
        var input_thread = try std.Thread.spawn(.{}, keyboardInputLoop, .{ctx});
        input_thread.detach();
    }

    // Start file watcher (this blocks)
    var watcher_thread = try std.Thread.spawn(.{}, watchFiles, .{ctx});
    watcher_thread.join();
}
