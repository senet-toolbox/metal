//! Source templates for `metal <framework> gen <type> <Name>`.
//!
//! The vapor templates are written against vapor's current API and are
//! compiled in CI (see the `scaffold` job), so a vapor API change that breaks
//! them fails there instead of in a user's first `gen`.
//!
//! The reverb ones are files in `templates/reverb/gen/`, and `zig build test`
//! runs them against reverb.
//!
//! Placeholders, replaced by `render`:
//!   __NAME__   the type/file name as given, first letter capitalised (`UserCard`)
//!   __ROUTE__  kebab-case route (`/user-card`), also written `/__ROUTE__`, which
//!              is a route before it is replaced too

const std = @import("std");

pub const CommandType = enum {
    Gen,
    Add,
};

pub const GenType = enum {
    // vapor
    page,
    component,
    card,
    button,
    fetch,
    // reverb
    handler,
    crud,
    middleware,
    websocket,
    null,

    pub fn forServers(gen_type: GenType) bool {
        return switch (gen_type) {
            .page, .component, .card, .button, .fetch, .null => false,
            .handler, .crud, .middleware, .websocket => true,
        };
    }
};

pub const Contents = @This();
allocator: *std.mem.Allocator,

const page_template =
    \\//! __NAME__ page, served at __ROUTE__.
    \\//!
    \\//! Register it once, in src/main.zig's init():
    \\//!
    \\//!     @import("routes/__NAME__.zig").init();
    \\
    \\const Vapor = @import("vapor");
    \\const Box = Vapor.Box;
    \\const Heading = Vapor.Heading;
    \\const Text = Vapor.Text;
    \\
    \\pub fn init() void {
    \\    Vapor.Page(.{ .route = "__ROUTE__" }, render, null);
    \\}
    \\
    \\fn render() void {
    \\    Box().direction(.column).padding(.all(24)).spacing(12).children({
    \\        Heading(1, "__NAME__").end();
    \\        Text("Edit src/routes/__NAME__.zig to change this page.").end();
    \\    });
    \\}
    \\
;

const component_template =
    \\//! __NAME__: a component with its own state. Every instance keeps a
    \\//! separate count.
    \\//!
    \\//!     const __NAME__ = @import("components/__NAME__.zig");
    \\//!     var counter: __NAME__ = .{};
    \\//!
    \\//!     fn render() void {
    \\//!         counter.render();
    \\//!     }
    \\
    \\const Vapor = @import("vapor");
    \\const Row = Vapor.Row;
    \\const Button = Vapor.Button;
    \\const Text = Vapor.Text;
    \\
    \\const __NAME__ = @This();
    \\
    \\count: i32 = 0,
    \\
    \\pub fn render(self: *__NAME__) void {
    \\    Row().spacing(8).children({
    \\        Button(decrement, .{self}).children({
    \\            Text("-").end();
    \\        });
    \\        Text(self.count).end();
    \\        Button(increment, .{self}).children({
    \\            Text("+").end();
    \\        });
    \\    });
    \\}
    \\
    \\fn increment(self: *__NAME__) void {
    \\    self.count += 1;
    \\}
    \\
    \\fn decrement(self: *__NAME__) void {
    \\    self.count -= 1;
    \\}
    \\
;

const card_template =
    \\//! __NAME__: a presentational card, a pure function of its arguments.
    \\//!
    \\//!     @import("components/__NAME__.zig").render("Title", "Body text");
    \\
    \\const Vapor = @import("vapor");
    \\const Box = Vapor.Box;
    \\const Heading = Vapor.Heading;
    \\const Text = Vapor.Text;
    \\
    \\pub fn render(title: []const u8, body: []const u8) void {
    \\    Box()
    \\        .direction(.column)
    \\        .padding(.all(16))
    \\        .spacing(8)
    \\        .border(.solid(.all(1), .hex("#E1E1E1"), .all(8)))
    \\        .children({
    \\        Heading(3, title).end();
    \\        Text(body).end();
    \\    });
    \\}
    \\
;

const button_template =
    \\//! __NAME__: a styled button. Takes a click handler and its arguments, the
    \\//! same way Vapor.Button does.
    \\//!
    \\//!     const __NAME__ = @import("components/__NAME__.zig");
    \\//!     __NAME__.render("Save", save, .{});
    \\
    \\const Vapor = @import("vapor");
    \\const Button = Vapor.Button;
    \\const Text = Vapor.Text;
    \\
    \\pub fn render(label: []const u8, on_click: anytype, args: anytype) void {
    \\    Button(on_click, args)
    \\        .padding(.all(12))
    \\        .border(.solid(.all(1), .palette(.tint), .all(6)))
    \\        .cursor(.pointer)
    \\        .hover(.{ .background = .palette(.tint), .text_color = .white })
    \\        .children({
    \\        Text(label).end();
    \\    });
    \\}
    \\
;

const fetch_template =
    \\//! __NAME__: loads data over HTTP and renders each state of the request.
    \\//!
    \\//!     const __NAME__ = @import("components/__NAME__.zig");
    \\//!     __NAME__.load();    // once, e.g. from your page's init()
    \\//!     __NAME__.render();  // from a render function
    \\
    \\const std = @import("std");
    \\const Vapor = @import("vapor");
    \\const Text = Vapor.Text;
    \\
    \\/// Point this at your API.
    \\const url = "/api__ROUTE__";
    \\
    \\var request: ?*Vapor.Fetch.Request = null;
    \\var body: []const u8 = "";
    \\
    \\pub fn load() void {
    \\    const req = Vapor.fetch(url, .{});
    \\    req.handle(onResponse, .{});
    \\    request = req;
    \\}
    \\
    \\fn onResponse(result: Vapor.Fetch.Result) void {
    \\    switch (result) {
    \\        .ok => |response| body = response.body,
    \\        .err => |err| std.log.err("__NAME__: {s} failed: {s}", .{ url, err.message }),
    \\    }
    \\}
    \\
    \\pub fn render() void {
    \\    const req = request orelse return;
    \\    switch (req.state()) {
    \\        .idle, .loading => Text("Loading...").end(),
    \\        .ok => Text(body).end(),
    \\        .err => Text("Could not load data.").end(),
    \\    }
    \\}
    \\
;

/// `UserCard` -> `/user-card`. Runs of capitals stay together (`HTTPLog` ->
/// `/httplog`), and anything that is not a letter or digit becomes `-`.
fn routeFromName(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '/');
    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            const prev_lower = i > 0 and (std.ascii.isLower(name[i - 1]) or std.ascii.isDigit(name[i - 1]));
            if (prev_lower and out.items[out.items.len - 1] != '-') try out.append(gpa, '-');
            try out.append(gpa, std.ascii.toLower(c));
        } else if (std.ascii.isAlphanumeric(c)) {
            try out.append(gpa, c);
        } else if (out.items[out.items.len - 1] != '-' and out.items[out.items.len - 1] != '/') {
            try out.append(gpa, '-');
        }
    }
    return out.toOwnedSlice(gpa);
}

fn render(gpa: std.mem.Allocator, template: []const u8, name: []const u8) ![]u8 {
    const route = try routeFromName(gpa, name);
    defer gpa.free(route);
    const with_name = try std.mem.replaceOwned(u8, gpa, template, "__NAME__", name);
    defer gpa.free(with_name);
    const with_paths = try std.mem.replaceOwned(u8, gpa, with_name, "/__ROUTE__", route);
    defer gpa.free(with_paths);
    return std.mem.replaceOwned(u8, gpa, with_paths, "__ROUTE__", route);
}

pub fn getGenType(_: *const Contents, file_name: []const u8) GenType {
    return std.meta.stringToEnum(GenType, file_name) orelse GenType.null;
}

pub fn getContent(self: *const Contents, cmd_type: CommandType, gen_type: GenType, file_name: []const u8) ![]const u8 {
    if (cmd_type != .Gen) return error.NoCommand;
    const gpa = self.allocator.*;
    return switch (gen_type) {
        .page => try render(gpa, page_template, file_name),
        .component => try render(gpa, component_template, file_name),
        .card => try render(gpa, card_template, file_name),
        .button => try render(gpa, button_template, file_name),
        .fetch => try render(gpa, fetch_template, file_name),
        .handler => try render(gpa, @embedFile("templates/reverb/gen/handler.zig"), file_name),
        .crud => try render(gpa, @embedFile("templates/reverb/gen/crud.zig"), file_name),
        .middleware => try render(gpa, @embedFile("templates/reverb/gen/middleware.zig"), file_name),
        .websocket => try render(gpa, @embedFile("templates/reverb/gen/websocket.zig"), file_name),
        .null => error.NoCommand,
    };
}

test routeFromName {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "About", "/about" },
        .{ "UserCard", "/user-card" },
        .{ "Page2Go", "/page2-go" },
        .{ "my_page", "/my-page" },
    };
    for (cases) |case| {
        const got = try routeFromName(gpa, case[0]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
}

test "templates leave no placeholder behind" {
    var gpa = std.testing.allocator;
    const contents = Contents{ .allocator = &gpa };
    inline for (.{ GenType.page, .component, .card, .button, .fetch, .handler, .crud, .middleware, .websocket }) |kind| {
        const out = try contents.getContent(.Gen, kind, "UserCard");
        defer gpa.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "__") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "UserCard") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "//user-card") == null);
    }
}
