//! Compiles what `metal reverb create` and `metal reverb gen` write, against
//! the reverb that they get, and tries it with real requests. Not part of an
//! app; `zig build test` runs it.

const std = @import("std");
const reverb = @import("reverb");
const Context = reverb.Context;

const handler = @import("gen/handler.zig");
const crud = @import("gen/crud.zig");
const middleware = @import("gen/middleware.zig");
const websocket = @import("gen/websocket.zig");

test {
    _ = @import("src/main.zig");
}

const Server = reverb.Server(struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 0,
    max: usize = 8,
    max_body_size: usize = 64 * 1024,
});

fn account(ctx: *Context) !void {
    try ctx.STRING("account");
}

fn serve(server: *Server) void {
    server.listen() catch |err| std.debug.panic("server: {t}", .{err});
}

const App = struct {
    arena: std.heap.ArenaAllocator,
    server: Server,
    thread: std.Thread,
    port: u16,

    fn start(app: *App, add: *const fn (*Server) anyerror!void) !void {
        app.arena = .init(std.testing.allocator);
        errdefer app.arena.deinit();
        try app.server.new(.{}, app.arena.allocator());
        errdefer app.server.deinit();
        try add(&app.server);
        try app.server.bindListener();
        app.port = try app.server.boundPort();
        app.thread = try std.Thread.spawn(.{}, serve, .{&app.server});
    }

    fn stop(app: *App) void {
        app.server.stop();
        app.thread.join();
        app.server.deinit();
        app.arena.deinit();
    }

    fn expect(app: *App, status: std.http.Status, answer: []const u8, method: std.http.Method, path: []const u8, payload: ?[]const u8) !void {
        var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
        defer client.deinit();
        var url: [128]u8 = undefined;
        var buffer: [512]u8 = undefined;
        var body: std.Io.Writer = .fixed(&buffer);
        const result = try client.fetch(.{
            .location = .{ .url = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}{s}", .{ app.port, path }) },
            .method = method,
            .payload = payload,
            .headers = if (payload != null) .{ .content_type = .{ .override = "application/json" } } else .{},
            .response_writer = &body,
        });
        try std.testing.expectEqual(status, result.status);
        // `ctx.JSON` sends it with line breaks; the tests have it without.
        const json = std.json.parseFromSlice(std.json.Value, std.testing.allocator, body.buffered(), .{}) catch
            return std.testing.expectEqualStrings(answer, body.buffered());
        defer json.deinit();
        const short = try std.json.Stringify.valueAlloc(std.testing.allocator, json.value, .{});
        defer std.testing.allocator.free(short);
        try std.testing.expectEqualStrings(answer, short);
    }
};

fn addRoutes(server: *Server) !void {
    try handler.addRoutes(server);
    try websocket.setUp(server);
    try server.get("/account", account, &.{middleware.check});
}

test "gen handler, middleware and websocket" {
    var app: App = undefined;
    try app.start(addRoutes);
    defer app.stop();
    try app.expect(.ok, "{\"text\":\"Hello from __NAME__\"}", .GET, "/__ROUTE__", null);
    try app.expect(.ok, "{\"text\":\"hi\"}", .POST, "/__ROUTE__", "{\"text\":\"hi\"}");
    try app.expect(.bad_request, "Send {\"text\": \"...\"}", .POST, "/__ROUTE__", "hi");
    try app.expect(.unauthorized, "Sign in first", .GET, "/account", null);
}

fn addCrudRoutes(server: *Server) !void {
    try crud.addRoutes(server);
}

test "gen crud" {
    var app: App = undefined;
    try app.start(addCrudRoutes);
    defer app.stop();
    const route = "/__ROUTE__";
    try app.expect(.ok, "[]", .GET, route, null);
    try app.expect(.created, "{\"id\":1,\"name\":\"Ada\"}", .POST, route, "{\"name\":\"Ada\"}");
    try app.expect(.created, "{\"id\":2,\"name\":\"Alan\"}", .POST, route, "{\"name\":\"Alan\"}");
    try app.expect(.ok, "{\"id\":1,\"name\":\"Grace\"}", .POST, route ++ "/1", "{\"name\":\"Grace\"}");
    try app.expect(.ok, "{\"id\":1,\"name\":\"Grace\"}", .GET, route ++ "/1", null);
    try app.expect(.no_content, "", .DELETE, route ++ "/1", null);
    try app.expect(.not_found, "Not found", .GET, route ++ "/1", null);
    try app.expect(.ok, "[{\"id\":2,\"name\":\"Alan\"}]", .GET, route, null);
}
