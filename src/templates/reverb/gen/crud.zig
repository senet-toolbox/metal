//! __NAME__: a list to read, add to, change and delete from, at /__ROUTE__.
//!
//! Add its routes once, in addRoutes() in src/main.zig:
//!
//!     try @import("handlers/__NAME__.zig").addRoutes(server);
//!
//! It is kept in memory, so it is empty again when the server restarts. For a
//! real one, ask a database in these functions: `metal reverb add pg-orm`.

const std = @import("std");
const Context = @import("reverb").Context;

pub fn addRoutes(server: anytype) !void {
    try server.get("/__ROUTE__", list, &.{});
    try server.post("/__ROUTE__", create, &.{});
    try server.get("/__ROUTE__/:id", show, &.{});
    try server.post("/__ROUTE__/:id", update, &.{});
    try server.delete("/__ROUTE__/:id", delete, &.{});
}

const Item = struct { id: u32, name: []const u8 };
const Input = struct { name: []const u8 };

// One thread runs every handler, so these need no lock.
const gpa = std.heap.smp_allocator;
var items: std.ArrayList(Item) = .empty;
var next_id: u32 = 1;

fn list(ctx: *Context) !void {
    try ctx.JSON([]const Item, items.items);
}

fn show(ctx: *Context) !void {
    const index = find(ctx) orelse return ctx.ERROR(404, "Not found");
    try ctx.JSON(Item, items.items[index]);
}

fn create(ctx: *Context) !void {
    const input = ctx.glue(Input) catch return ctx.ERROR(400, "Send {\"name\": \"...\"}");

    // What comes from the request is gone when this returns: keep a copy.
    const name = try gpa.dupe(u8, input.name);
    errdefer gpa.free(name);
    const item: Item = .{ .id = next_id, .name = name };
    try items.append(gpa, item);
    next_id += 1;

    const json = try std.json.Stringify.valueAlloc(ctx.requestAllocator(), item, .{});
    try ctx.SEND(201, "application/json", json);
}

fn update(ctx: *Context) !void {
    const index = find(ctx) orelse return ctx.ERROR(404, "Not found");
    const input = ctx.glue(Input) catch return ctx.ERROR(400, "Send {\"name\": \"...\"}");

    const item = &items.items[index];
    const name = try gpa.dupe(u8, input.name);
    gpa.free(item.name);
    item.name = name;
    try ctx.JSON(Item, item.*);
}

fn delete(ctx: *Context) !void {
    const index = find(ctx) orelse return ctx.ERROR(404, "Not found");
    gpa.free(items.orderedRemove(index).name);
    try ctx.SEND(204, "text/plain", "");
}

/// Where the item is that the path names.
fn find(ctx: *Context) ?usize {
    const param = ctx.param("id") orelse return null;
    const id = std.fmt.parseInt(u32, param.value, 10) catch return null;
    for (items.items, 0..) |item, index| {
        if (item.id == id) return index;
    }
    return null;
}
