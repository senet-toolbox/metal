//! __NAME__: runs before the routes you give it to.
//!
//! In src/main.zig:
//!
//!     const __NAME__ = @import("middleware/__NAME__.zig");
//!     try server.get("/account", account, &.{__NAME__.check});

const std = @import("std");
const Context = @import("reverb").Context;

const Next = *const fn (*Context) anyerror!void;

/// Returns what runs next: `next`, or another function that answers instead.
pub fn check(next: Next, ctx: *Context) !Next {
    // Anyone can send a cookie: look up whether this one is a real session.
    if (ctx.getCookie("session") == null) return refuse;
    return next;
}

fn refuse(ctx: *Context) !void {
    try ctx.ERROR(401, "Sign in first");
}
