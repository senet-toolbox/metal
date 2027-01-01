const std = @import("std");
const reverb = @import("reverb");
const Context = reverb.Context;

const Config = struct {
    /// Only this computer can connect. For everyone who can reach it, use
    /// "0.0.0.0"; behind a proxy on the same computer, keep this.
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    /// How many connections can be open at once.
    max: usize = 1024,
    max_body_size: usize = 1024 * 1024,
};
const Server = reverb.Server(Config);

fn addRoutes(server: *Server) !void {
    try server.get("/", hello, &.{});
    try server.get("/greet/:name", greet, &.{});
}

fn hello(ctx: *Context) !void {
    try ctx.STRING("Hello from Reverb!");
}

fn greet(ctx: *Context) !void {
    const name = ctx.param("name") orelse return ctx.ERROR(400, "Who?");
    const text = try std.fmt.allocPrint(ctx.requestAllocator(), "Hello {s}!", .{name.value});
    try ctx.STRING(text);
}

pub fn main(init: std.process.Init) !void {
    var config: Config = .{};
    // `metal reverb run -p 3000` and many hosts say the port like this.
    if (init.environ_map.get("PORT")) |port| config.port = try std.fmt.parseInt(u16, port, 10);

    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();

    var server: Server = undefined;
    try server.new(config, arena.allocator());
    defer server.deinit();

    try addRoutes(&server);
    try server.installSignalHandlers();
    try server.listen();
}

fn serve(server: *Server) void {
    server.listen() catch |err| std.debug.panic("server: {t}", .{err});
}

test "greets by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // Port 0 is any free port.
    var server: Server = undefined;
    try server.new(.{ .port = 0, .max = 8 }, arena.allocator());
    defer server.deinit();
    try addRoutes(&server);

    try server.bindListener();
    const port = try server.boundPort();
    const thread = try std.Thread.spawn(.{}, serve, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer client.deinit();

    var url: [64]u8 = undefined;
    var answer: [64]u8 = undefined;
    var body: std.Io.Writer = .fixed(&answer);
    const result = try client.fetch(.{
        .location = .{ .url = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/greet/Ada", .{port}) },
        .response_writer = &body,
    });

    try std.testing.expectEqual(.ok, result.status);
    try std.testing.expectEqualStrings("Hello Ada!", body.buffered());
}
