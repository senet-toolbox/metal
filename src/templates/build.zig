const std = @import("std");
const vapor_build = @import("vapor");

const AppOptions = struct {
    static: bool,
    atomic: bool,
};

const App = struct {
    vapor_dep: *std.Build.Dependency,
    imports: []const std.Build.Module.Import,
};

/// Each kind of build that is set up already: vapor is the same module for
/// the same target and optimize mode, and gets its theme and config once.
var apps: std.ArrayList(struct { arch: std.Target.Cpu.Arch, optimize: std.builtin.OptimizeMode, app: App }) = .empty;

/// The modules the app is made of. To use another package in the app, add it
/// to `imports` at the end.
fn appFor(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, options: AppOptions) App {
    const arch = target.result.cpu.arch;
    for (apps.items) |made| {
        if (made.arch == arch and made.optimize == optimize) return made.app;
    }

    const config_module = b.createModule(.{
        .root_source_file = b.path("src/config.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Vapor — core framework
    const vapor_dep = b.dependency("vapor", .{
        .target = target,
        .optimize = optimize,
        .static = options.static,
        .atomic = options.atomic,
    });
    const vapor_module = vapor_dep.module("vapor");
    vapor_module.addImport("config", config_module);

    // Theme — styling layer (depends on vapor)
    const theme_module = b.createModule(.{
        .root_source_file = b.path("src/Theme.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vapor", .module = vapor_module },
        },
    });
    vapor_module.addImport("theme", theme_module);

    const app: App = .{
        .vapor_dep = vapor_dep,
        .imports = b.allocator.dupe(std.Build.Module.Import, &.{
            .{ .name = "vapor", .module = vapor_module },
            .{ .name = "theme", .module = theme_module },
            .{ .name = "config", .module = config_module },
        }) catch @panic("OOM"),
    };
    apps.append(b.allocator, .{ .arch = arch, .optimize = optimize, .app = app }) catch @panic("OOM");
    return app;
}

/// The app as wasm, the way the JS runtime loads it.
fn wasmExe(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, options: AppOptions) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "vapor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = appFor(b, target, optimize, options).imports,
        }),
    });
    exe.stack_size = 4 * 1024 * 1024;
    // No main, and every `export fn` stays, for the runtime to call.
    exe.entry = .disabled;
    exe.rdynamic = true;
    return exe;
}

/// Runs src/generator.zig, which writes every page as HTML into release/.
fn generatePages(b: *std.Build, options: AppOptions) *std.Build.Step.Run {
    return b.addRunArtifact(b.addExecutable(.{
        .name = "generator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/generator.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            // The generator runs natively and vapor's SSR path uses the C
            // allocator. macOS links libc implicitly; Linux does not.
            .link_libc = true,
            .imports = appFor(b, b.graph.host, .debug, options).imports,
        }),
    }));
}

pub fn build(b: *std.Build) void {
    // ---------------------
    //  Build options
    // ---------------------
    const generate = b.option(bool, "generate", "Generate HTML") orelse false;
    const static = b.option(bool, "static", "Statically link the wasm module") orelse false;
    const atomic = b.option(bool, "atomic", "Atomically link the wasm module") orelse false;
    const optimize = b.standardOptimizeOption(.{});

    // ---------------------
    //  Mac app
    // ---------------------
    // `zig build macos` builds this same app as a Mac program, and
    // `metal vapor run --mac` runs it in a window.
    if (@hasDecl(vapor_build, "addMacApp")) {
        _ = vapor_build.addMacApp(b, .{
            .name = @tagName(@import("build.zig.zon").name),
            .root_source_file = b.path("src/main.zig"),
            .config = b.path("src/config.zig"),
            .theme = b.path("src/Theme.zig"),
            .optimize = optimize,
        });
    } else {
        const too_old = b.addFail("this version of vapor cannot build Mac apps; a newer one is needed");
        b.step("macos", "Build the app as a Mac program").dependOn(&too_old.step);
    }

    const wasm_target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .wasm32, .os_tag = .wasi },
    });

    // ---------------------
    //  The site, while developing
    // ---------------------
    const options: AppOptions = .{ .static = static, .atomic = atomic };
    const vapor_dep = appFor(b, wasm_target, optimize, options).vapor_dep;
    const exe = wasmExe(b, wasm_target, optimize, options);

    // `-Ddev`, for quick builds while developing. `metal vapor run` uses it.
    vapor_build.addDevOption(b, exe);

    b.installArtifact(exe);

    // The JS runtime ships with vapor, so it always matches the wasm built
    // above. Installed next to it as zig-out/bin/bundle.min.js, and beside it
    // the browser-API bindings (audio, canvas, geolocation, ...), which it
    // loads only when the app uses one.
    const install_runtime = b.addInstallBinFile(vapor_dep.namedLazyPath("runtime"), "bundle.min.js");
    const install_browser = b.addInstallBinFile(vapor_dep.namedLazyPath("runtime-browser"), "browser.min.js");
    install_runtime.step.dependOn(&install_browser.step);
    b.getInstallStep().dependOn(&install_runtime.step);

    // `-Dgenerate=true` writes the pages as well. They come with a copy of the
    // runtime, so it has to be installed first.
    if (generate) {
        const pages = generatePages(b, options);
        pages.step.dependOn(&install_runtime.step);
        exe.step.dependOn(&pages.step);
    }

    // ---------------------
    //  The site to deploy
    // ---------------------
    // `metal vapor release`, or `zig build release`, makes it in release/: the
    // wasm built small, and every file the page loads under a name that changes
    // with its contents, for a host to cache forever. It is one page, which
    // renders every route: have the host answer a path it has no file for with
    // index.html. `-Dgenerate=true` writes each route's page too, and then that
    // is app.html.
    const release = b.step("release", "Build the site to deploy, in release/");
    release.dependOn(vapor_build.addRelease(b, vapor_dep, .{
        .wasm = wasmExe(b, wasm_target, .small, options),
        .generate = if (generate) generatePages(b, options) else null,
        // Files for the site's root, such as "robots.txt".
        .copy = &.{},
    }));
}
