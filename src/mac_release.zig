//! `metal vapor release --mac`: makes a Mac app that other Macs open without a
//! warning.
//!
//! That takes a certificate from Apple to sign it with, and Apple's approval of
//! the signed app ("notarizing"), which is an automatic check and not a review.
//! Both are optional: without them the app is built for this Mac, and metal says
//! what to do for the rest. No password goes through metal. notarytool keeps the
//! login in the keychain, under the name of a profile.

const std = @import("std");
const MetalUI = @import("metal_ui.zig");
const build_progress = @import("build_progress.zig");

const Ansi = MetalUI.Ansi;
const Allocator = std.mem.Allocator;

/// Where `zig build macos` installs the app.
const out_dir = "zig-out/macos";
const build_command = [_][]const u8{ "zig", "build", "macos", "--release=safe" };

/// `.mac` in metal.zon.
pub const Options = struct {
    /// The certificate's name or SHA-1, for a Mac that has more than one.
    certificate: ?[]const u8 = null,
    /// The name notarytool keeps the login under.
    notary_profile: []const u8 = "metal",
};

const Certificate = struct {
    sha1: []const u8,
    name: []const u8,

    /// The team in "Developer ID Application: Jane Doe (TEAM123456)".
    fn team(self: Certificate) ?[]const u8 {
        const open = std.mem.lastIndexOfScalar(u8, self.name, '(') orelse return null;
        const end = std.mem.indexOfScalarPos(u8, self.name, open, ')') orelse return null;
        return self.name[open + 1 .. end];
    }
};

/// Says on its own what went wrong; false if something did.
pub fn run(gpa: Allocator, io: std.Io, options: Options) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const release: Release = .{ .arena = arena_state.allocator(), .io = io, .options = options };
    return release.make();
}

const Release = struct {
    arena: Allocator,
    io: std.Io,
    options: Options,

    fn make(self: Release) !bool {
        const all = try certificates(self.arena, (try self.call(&.{ "security", "find-identity", "-v", "-p", "codesigning" })).stdout);
        const certificate = choose(all, self.options.certificate) catch |err| {
            switch (err) {
                error.NotFound => MetalUI.printError("This Mac does not have the certificate in metal.zon", self.options.certificate.?),
                error.Several => MetalUI.printError(
                    "This Mac has more than one certificate to sign with",
                    "name one in metal.zon, as .mac = .{ .certificate = \"…\" }, by its name or number:",
                ),
            }
            for (all) |one| std.debug.print("  {s}  {s}\n", .{ one.sha1, one.name });
            if (all.len > 0) std.debug.print("\n", .{});
            return false;
        };

        const signing: ?Certificate = if (certificate == null) signing: {
            MetalUI.printWarning("Not signed", "other Macs will warn before they open this app");
            hint("Make a \"Developer ID Application\" certificate, then release again:", "Xcode > Settings > Accounts > Manage Certificates > +");
            break :signing null;
        } else if (!try self.canSign()) signing: {
            MetalUI.printWarning("Not signed", "this app's vapor cannot do that yet");
            hint("Get a newer one, then release again:", "metal vapor update");
            break :signing null;
        } else certificate;

        // Before the build, which takes longer than finding out.
        const notarizing = signing != null and switch (try self.login()) {
            .ok => true,
            .missing => missing: {
                MetalUI.printWarning("Not approved", "other Macs will not open this app before Apple approved it");
                hint(
                    "Save a login once, with an app-specific password from account.apple.com:",
                    try std.fmt.allocPrint(self.arena, "xcrun notarytool store-credentials {s} --team-id {s} --apple-id <your Apple ID>", .{
                        self.options.notary_profile,
                        signing.?.team() orelse "<your team>",
                    }),
                );
                break :missing false;
            },
            .failed => return false,
        };

        // An app of another name, or a file that is no longer in it, would stay.
        try self.removeApps();
        MetalUI.printStep("Building", "Mac app, release");
        if (signing) |one| {
            MetalUI.printStep("Signing as", one.name);
            const sign = try std.fmt.allocPrint(self.arena, "-Dmac-sign={s}", .{one.sha1});
            if (!try self.show(&(build_command ++ .{sign}))) return false;
        } else if (!try self.show(&build_command)) return false;

        const app = try self.findApp() orelse {
            MetalUI.printSuccess("Built", out_dir);
            if (signing != null) MetalUI.printWarning("Not signed", "there is no .app: add .bundle to addMacApp in build.zig");
            return true;
        };
        if (signing != null and !try self.expect("The signature is not right", &.{ "codesign", "--verify", "--deep", "--strict", app })) return false;
        if (notarizing) {
            if (!try self.notarize(app)) return false;
            if (!try self.expect("Could not attach Apple's approval", &.{ "xcrun", "stapler", "staple", app })) return false;
            // What another Mac asks before it opens the app.
            if (!try self.expect("macOS does not accept the app", &.{ "spctl", "--assess", "--type", "execute", app })) return false;
        }
        MetalUI.printSuccess("Built", app);
        if (notarizing) {
            const zip = try self.zipPath(app);
            if (!try self.pack(app, zip)) return false;
            MetalUI.printSuccess("To share", zip);
        }
        return true;
    }

    /// Whether the app's vapor has `-Dmac-sign`: an unknown option fails a build.
    fn canSign(self: Release) !bool {
        const help = try self.call(&.{ "zig", "build", "--help" });
        // A build.zig with a mistake: the build is about to show it.
        if (!succeeded(help.term)) return true;
        return std.mem.indexOf(u8, help.stdout, "-Dmac-sign") != null;
    }

    fn login(self: Release) !enum { ok, missing, failed } {
        const asked = try self.call(&.{ "xcrun", "notarytool", "history", "--keychain-profile", self.options.notary_profile });
        if (succeeded(asked.term)) return .ok;
        const said = try std.mem.concat(self.arena, u8, &.{ asked.stderr, asked.stdout });
        if (std.mem.indexOf(u8, said, "No Keychain password item found") != null) return .missing;
        MetalUI.printError("Apple's notary service did not take the login", std.mem.trim(u8, said, " \r\n"));
        return .failed;
    }

    fn notarize(self: Release, app: []const u8) !bool {
        const zip = out_dir ++ "/.notarize.zip";
        defer std.Io.Dir.cwd().deleteFile(self.io, zip) catch {};
        if (!try self.pack(app, zip)) return false;

        MetalUI.printStep("Notarizing", "Apple checks the app, which usually takes some minutes");
        const profile = self.options.notary_profile;
        var wait: build_progress.Wait = .{ .label = "Waiting for Apple" };
        wait.start();
        defer wait.stop();
        const sent = try self.call(&.{ "xcrun", "notarytool", "submit", zip, "--keychain-profile", profile, "--wait", "--output-format", "json" });
        wait.stop();
        const answer = std.json.parseFromSliceLeaky(Answer, self.arena, sent.stdout, .{ .ignore_unknown_fields = true }) catch {
            MetalUI.printError("Could not send the app to Apple", std.mem.trim(u8, if (sent.stderr.len > 0) sent.stderr else sent.stdout, " \r\n"));
            return false;
        };
        if (std.mem.eql(u8, answer.status, "Accepted")) return true;

        MetalUI.printError("Apple did not approve the app", answer.status);
        const log = try self.call(&.{ "xcrun", "notarytool", "log", answer.id, "--keychain-profile", profile });
        const report = std.json.parseFromSliceLeaky(Report, self.arena, log.stdout, .{ .ignore_unknown_fields = true }) catch {
            std.debug.print("{s}\n", .{log.stdout});
            return false;
        };
        for (report.issues orelse &.{}) |issue| std.debug.print("  {s}{s}{s}\n    {s}\n", .{
            Ansi.bright_white, issue.path orelse "", Ansi.reset, issue.message orelse "",
        });
        std.debug.print("\n", .{});
        return false;
    }

    const Answer = struct { id: []const u8, status: []const u8 };
    const Report = struct {
        issues: ?[]const struct { path: ?[]const u8 = null, message: ?[]const u8 = null } = null,
    };

    /// A zip as Finder makes it, which keeps the signature.
    fn pack(self: Release, app: []const u8, zip: []const u8) !bool {
        return self.expect("Could not make the zip", &.{ "ditto", "-c", "-k", "--keepParent", app, zip });
    }

    fn zipPath(self: Release, app: []const u8) ![]const u8 {
        const plist = try std.fmt.allocPrint(self.arena, "{s}/Contents/Info.plist", .{app});
        const version = try self.call(&.{ "plutil", "-extract", "CFBundleShortVersionString", "raw", plist });
        return zipName(self.arena, app, if (succeeded(version.term)) std.mem.trim(u8, version.stdout, " \r\n") else "");
    }

    fn removeApps(self: Release) !void {
        while (try self.findApp()) |app| try std.Io.Dir.cwd().deleteTree(self.io, app);
    }

    fn findApp(self: Release) !?[]const u8 {
        var dir = std.Io.Dir.cwd().openDir(self.io, out_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (entry.kind != .directory or !std.mem.endsWith(u8, entry.name, ".app")) continue;
            return try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ out_dir, entry.name });
        }
        return null;
    }

    fn call(self: Release, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(self.arena, self.io, .{ .argv = argv });
    }

    /// Runs what should work, and shows what it said if it did not.
    fn expect(self: Release, failure: []const u8, argv: []const []const u8) !bool {
        const result = try self.call(argv);
        if (succeeded(result.term)) return true;
        MetalUI.printError(failure, std.mem.trim(u8, if (result.stderr.len > 0) result.stderr else result.stdout, " \r\n"));
        return false;
    }

    /// Runs a build, which shows its own progress and errors.
    fn show(self: Release, argv: []const []const u8) !bool {
        const result = try build_progress.run(self.arena, self.io, argv, "Building", true);
        if (result.ok) {
            var buffer: [48]u8 = undefined;
            MetalUI.printSuccess("Compiled", std.mem.print(&buffer, "in {f}", .{result.took}) catch unreachable);
            return true;
        }
        MetalUI.printError("Build failed", "see errors above");
        return false;
    }
};

fn succeeded(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn hint(lead: []const u8, command: []const u8) void {
    std.debug.print("  {s}{s}{s}\n    {s}{s}{s}\n\n", .{ Ansi.dim, lead, Ansi.reset, Ansi.bright_white, command, Ansi.reset });
}

/// Of what `security find-identity -v` lists, the ones for apps outside the App
/// Store: `  1) <SHA-1> "Developer ID Application: Jane Doe (TEAM123456)"`.
fn certificates(arena: Allocator, listed: []const u8) ![]const Certificate {
    var found: std.ArrayList(Certificate) = .empty;
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        const open = std.mem.indexOfScalar(u8, line, '"') orelse continue;
        const end = std.mem.lastIndexOfScalar(u8, line, '"').?;
        if (end == open) continue;
        const name = line[open + 1 .. end];
        if (!std.mem.startsWith(u8, name, "Developer ID Application:")) continue;
        const number = std.mem.indexOfScalar(u8, line[0..open], ')') orelse continue;
        try found.append(arena, .{ .sha1 = std.mem.trim(u8, line[number + 1 .. open], " "), .name = name });
    }
    return found.items;
}

fn choose(all: []const Certificate, wanted: ?[]const u8) error{ NotFound, Several }!?Certificate {
    const want = wanted orelse return switch (all.len) {
        0 => null,
        1 => all[0],
        else => error.Several,
    };
    var found: ?Certificate = null;
    for (all) |one| {
        if (std.ascii.eqlIgnoreCase(one.sha1, want)) return one;
        if (!std.mem.eql(u8, one.name, want)) continue;
        // A certificate and its successor have the same name.
        if (found != null) return error.Several;
        found = one;
    }
    return found orelse error.NotFound;
}

/// "zig-out/macos/My App.app" and "1.2.0": "zig-out/macos/My App-1.2.0.zip".
fn zipName(arena: Allocator, app: []const u8, version: []const u8) ![]const u8 {
    const name = app[0 .. app.len - ".app".len];
    if (version.len == 0) return std.fmt.allocPrint(arena, "{s}.zip", .{name});
    return std.fmt.allocPrint(arena, "{s}-{s}.zip", .{ name, version });
}

test certificates {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const all = try certificates(arena_state.allocator(),
        \\  1) 1111111111111111111111111111111111111111 "Apple Development: Jane Doe (AAAAAAAAAA)"
        \\  2) 2222222222222222222222222222222222222222 "Developer ID Application: Doe (Works) \"Ltd\" (TEAM123456)"
        \\  3) 3333333333333333333333333333333333333333 "Developer ID Installer: Jane Doe (TEAM123456)"
        \\     3 valid identities found
        \\
    );
    try std.testing.expectEqual(1, all.len);
    try std.testing.expectEqualStrings("2222222222222222222222222222222222222222", all[0].sha1);
    try std.testing.expectEqualStrings("TEAM123456", all[0].team().?);
    try std.testing.expectEqual(0, (try certificates(arena_state.allocator(), "     0 valid identities found\n")).len);
}

test choose {
    const old: Certificate = .{ .sha1 = "AA11", .name = "Developer ID Application: Jane Doe (T)" };
    const new: Certificate = .{ .sha1 = "BB22", .name = "Developer ID Application: Jane Doe (T)" };
    const other: Certificate = .{ .sha1 = "CC33", .name = "Developer ID Application: Doe Ltd (U)" };
    try std.testing.expectEqual(null, try choose(&.{}, null));
    try std.testing.expectEqualStrings("AA11", (try choose(&.{old}, null)).?.sha1);
    try std.testing.expectError(error.Several, choose(&.{ old, other }, null));
    try std.testing.expectEqualStrings("CC33", (try choose(&.{ old, other }, other.name)).?.sha1);
    try std.testing.expectError(error.Several, choose(&.{ old, new }, old.name));
    try std.testing.expectEqualStrings("BB22", (try choose(&.{ old, new }, "bb22")).?.sha1);
    try std.testing.expectError(error.NotFound, choose(&.{old}, "Nobody"));
    try std.testing.expectError(error.NotFound, choose(&.{}, "Nobody"));
}

test zipName {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("zig-out/macos/My App-1.2.0.zip", try zipName(arena_state.allocator(), "zig-out/macos/My App.app", "1.2.0"));
    try std.testing.expectEqualStrings("a/B.zip", try zipName(arena_state.allocator(), "a/B.app", ""));
}
