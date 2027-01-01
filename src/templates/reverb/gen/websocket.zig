//! __NAME__: sends every websocket message back.
//!
//! A server has one of these, and it answers on any path. In src/main.zig,
//! before server.listen():
//!
//!     try @import("handlers/__NAME__.zig").setUp(&server);

const std = @import("std");
const reverb = @import("reverb");
const Context = reverb.Context;
const WebSocket = reverb.WebSocket;

pub fn setUp(server: anytype) !void {
    try server.useWss(.{
        .max_body_size = 64 * 1024,
        .onConnection = onConnection,
        .onMessage = onMessage,
    });
}

/// Any website can connect with your visitor's cookies, so if they matter,
/// check `ctx.http_header.origin` here.
fn onConnection(ws: *WebSocket, _: *Context) !void {
    try ws.sendText("welcome");
}

/// `message` is gone when this returns: copy what you keep.
fn onMessage(ws: *WebSocket, message: WebSocket.Message, _: *Context) !void {
    switch (message) {
        .Text => |text| try ws.sendText(text),
        .Binary => |bytes| try ws.sendBinary(bytes),
        .Ping => |data| try ws.sendPong(data),
        .Pong => {},
        .Close => |close| try ws.sendClose(close.code, ""),
    }
}
