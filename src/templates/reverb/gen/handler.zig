//! __NAME__: answers at /__ROUTE__.
//!
//! Add its routes once, in addRoutes() in src/main.zig:
//!
//!     try @import("handlers/__NAME__.zig").addRoutes(server);

const std = @import("std");
const Context = @import("reverb").Context;

pub fn addRoutes(server: anytype) !void {
    try server.get("/__ROUTE__", get, &.{});
    try server.post("/__ROUTE__", post, &.{});
}

const Message = struct { text: []const u8 };

fn get(ctx: *Context) !void {
    try ctx.JSON(Message, .{ .text = "Hello from __NAME__" });
}

fn post(ctx: *Context) !void {
    const message = ctx.glue(Message) catch return ctx.ERROR(400, "Send {\"text\": \"...\"}");
    try ctx.JSON(Message, message);
}
