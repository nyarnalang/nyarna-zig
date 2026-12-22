//! One entry of the chain of calls that led to the place where an error was
//! logged. The chain is a linked list through the Zig stack: every entry lives
//! as long as the call it describes, and `Reporter.trace` points to the
//! innermost one. It is the same for calls that happen while the module is
//! loaded (expansions of macros, functions evaluated in a static context) and
//! for calls at runtime, since both never happen at the same time.
//!
//! Nothing is copied when an entry is pushed. The arguments are rendered when
//! an error is logged, from the values that the entry refers to.
const std = @import("std");

const model = @import("../model.zig");

const Trace = @This();

pub const Kind = enum {
  /// a function call. `pos` is the position of the call.
  call,
  /// the expansion of a macro call. `pos` is the position of the call.
  macro_call,
  /// one iteration of an `\unroll`. `pos` is the position of the `\unroll`.
  unroll,
};

pub const Callee = union(enum) {
  func: *const model.Function,
  /// for callees that are not functions, or that have no function yet.
  name: []const u8,
};

pub const Args = union(enum) {
  none,
  /// evaluated arguments. null is an argument that has no value, like the
  /// `Ast` of a macro; it is shown as `…`.
  values: []const ?*model.Value,
  /// evaluated arguments with names, like the captures of an unroll.
  named: struct {
    names : []const []const u8,
    values: []const *model.Value,
  },
  /// the arguments of a function in the function's stack frame.
  frame: struct {
    params: []const model.Signature.Parameter,
    items : [*]const model.StackItem,
  },
};

prev  : ?*const Trace = null,
kind  : Kind,
pos   : model.Position,
callee: Callee,
args  : Args = .none,

/// true for calls that the implementation makes itself, like the invocation of
/// a module's backend. They are not shown.
pub fn isInternal(pos: model.Position) bool {
  const resolver = pos.source.locator.resolver orelse return false;
  return std.mem.eql(u8, resolver, "exec");
}

/// makes the entry the innermost one of the given chain. Returns the entry
/// to be passed to `pop`.
pub fn push(self: *Trace, head: *?*const Trace) void {
  self.prev = head.*;
  head.*   = self;
}

pub fn pop(self: *const Trace, head: *?*const Trace) void {
  head.* = self.prev;
}

/// the number of entries at the start and at the end of a chain that are
/// shown if the chain is long, e.g. because of recursion.
pub const keep = 10;

/// goes through a chain, innermost entry first, leaving out the middle of
/// long chains.
pub const Iterator = struct {
  pub const Item = union(enum) {
    entry  : *const Trace,
    /// the number of entries that are left out.
    skipped: usize,
  };

  cur  : ?*const Trace,
  total: usize,
  index: usize = 0,

  pub fn init(innermost: *const Trace) Iterator {
    return .{.cur = innermost, .total = innermost.depth()};
  }

  pub fn next(self: *Iterator) ?Item {
    const entry = self.cur orelse return null;
    if (self.total > 2 * keep and self.index == keep) {
      const skipped = self.total - 2 * keep;
      var cur: ?*const Trace = entry;
      for (0..skipped) |_| cur = cur.?.prev;
      self.cur   = cur;
      self.index += skipped;
      return .{.skipped = skipped};
    }
    self.cur   = entry.prev;
    self.index += 1;
    return .{.entry = entry};
  }
};

/// the number of entries in the chain that ends with this entry.
pub fn depth(self: *const Trace) usize {
  var n: usize = 0;
  var cur: ?*const Trace = self;
  while (cur) |c| : (cur = c.prev) n += 1;
  return n;
}

/// writes the name of the callee, qualified with its type if it is declared
/// in the namespace of a type.
pub fn writeCallee(self: *const Trace, w: *std.Io.Writer) !void {
  switch (self.callee) {
    .name => |name| try w.writeAll(name),
    .func => |func| if (func.name) |sym| {
      if (sym.parent_type) |pt| try w.print("{f}::", .{pt.formatter()});
      try w.writeAll(sym.name);
    } else try w.writeAll("<unnamed function>"),
  }
}

/// writes the arguments in parentheses. For function calls, each argument is
/// prefixed with the parameter's name.
pub fn writeArgs(self: *const Trace, w: *std.Io.Writer) !void {
  switch (self.args) {
    .none => {},
    .values => |values| {
      try w.writeByte('(');
      for (values, 0..) |value, index| {
        if (index > 0) try w.writeAll(", ");
        if (value) |v| try writeValue(w, v) else try w.writeAll("…");
      }
      try w.writeByte(')');
    },
    .named => |named| {
      try w.writeByte('(');
      for (named.names, named.values, 0..) |name, value, index| {
        if (index > 0) try w.writeAll(", ");
        try w.print("{s}=", .{name});
        try writeValue(w, value);
      }
      try w.writeByte(')');
    },
    .frame => |frame| {
      try w.writeByte('(');
      for (frame.params, 0..) |param, index| {
        if (index > 0) try w.writeAll(", ");
        try w.print("{s}=", .{param.name});
        try writeValue(w, frame.items[index].value);
      }
      try w.writeByte(')');
    },
  }
}

/// writes the callee and its arguments, e.g. `Container(Text)`.
pub fn writeCall(self: *const Trace, w: *std.Io.Writer) !void {
  try self.writeCallee(w);
  try self.writeArgs(w);
}

/// the longest part of a text that is shown, in bytes.
const max_text_len = 32;
/// the longest rendering of a value, in bytes.
const max_value_len = 100;
/// the number of items of a collection or fields of a record that are shown.
const max_items = 4;
/// values nested deeper than this are shown as `…`.
const max_depth = 2;

/// writes a short rendering of a value for diagnostics, in the syntax of verse:
/// texts are quoted, enum values are `.name`, records are written like calls
/// with named arguments (`Point(x=1, y="a")`), lists and maps in brackets.
/// Long values are cut off, values that have no short form are shown as `…`.
pub fn writeValue(w: *std.Io.Writer, value: *const model.Value) !void {
  var buf: [max_value_len]u8 = undefined;
  var fixed = std.Io.Writer.fixed(&buf);
  render(&fixed, value, 0) catch |err| switch (err) {
    error.WriteFailed => {
      // too long. The cut may be inside of a multi-byte character.
      var len = fixed.buffered().len;
      while (len > 0 and buf[len - 1] & 0xC0 == 0x80) len -= 1;
      if (len > 0 and buf[len - 1] >= 0xC0) len -= 1;
      try w.writeAll(buf[0..len]);
      try w.writeAll("…");
      return;
    },
  };
  try w.writeAll(fixed.buffered());
}

fn renderText(w: *std.Io.Writer, content: []const u8) std.Io.Writer.Error!void {
  var end = @min(content.len, max_text_len);
  // do not cut inside of a multi-byte character.
  while (end < content.len and content[end] & 0xC0 == 0x80) end -= 1;
  try w.writeByte('"');
  for (content[0..end]) |c| switch (c) {
    '\\' => try w.writeAll("\\\\"),
    '"'  => try w.writeAll("\\\""),
    '\n' => try w.writeAll("\\n"),
    '\r' => try w.writeAll("\\r"),
    '\t' => try w.writeAll("\\t"),
    0...8, 11, 12, 14...31, 127 => try w.print("\\x{x:0>2}", .{c}),
    else => try w.writeByte(c),
  };
  if (end < content.len) try w.writeAll("…");
  try w.writeByte('"');
}

fn render(
  w    : *std.Io.Writer,
  value: *const model.Value,
  level: usize,
) std.Io.Writer.Error!void {
  switch (value.data) {
    .text    => |*t| try renderText(w, t.content),
    .@"type" => |*t| try w.print("{f}", .{t.t.formatter()}),
    .num     => |*n| try w.print("{f}", .{n.formatter()}),
    .@"enum" => |*e| try w.print(".{s}", .{e.t.values.keys()[e.index]}),
    .void    => try w.writeAll("null"),
    .poison  => try w.writeAll("<error>"),
    .list    => |*l| try renderItems(w, l.content.items, level),
    .concat  => |*c| try renderItems(w, c.content.items, level),
    .seq     => |*s| {
      if (level >= max_depth) return w.writeAll("[…]");
      try w.writeByte('[');
      for (s.content.items, 0..) |item, index| {
        if (index == max_items) {
          try w.writeAll(", …");
          break;
        }
        if (index > 0) try w.writeAll(", ");
        try render(w, item.content, level + 1);
      }
      try w.writeByte(']');
    },
    .hashmap => |*m| {
      if (level >= max_depth) return w.writeAll("[…]");
      try w.writeByte('[');
      var iter = m.items.iterator();
      var index: usize = 0;
      while (iter.next()) |entry| : (index += 1) {
        if (index == max_items) {
          try w.writeAll(", …");
          break;
        }
        if (index > 0) try w.writeAll(", ");
        try render(w, entry.key_ptr.*, level + 1);
        try w.writeAll(": ");
        try render(w, entry.value_ptr.*, level + 1);
      }
      try w.writeByte(']');
    },
    .record  => |*r| {
      try w.print("{f}(", .{r.t.typedef().formatter()});
      if (level >= max_depth) {
        try w.writeAll("…)");
        return;
      }
      const params = r.t.constructor.sig.parameters;
      for (r.fields, 0..) |field, index| {
        if (index == max_items) {
          try w.writeAll(", …");
          break;
        }
        if (index > 0) try w.writeAll(", ");
        try w.print("{s}=", .{params[index].name});
        try render(w, field, level + 1);
      }
      try w.writeByte(')');
    },
    else     => try w.writeAll("…"),
  }
}

fn renderItems(
  w    : *std.Io.Writer,
  items: []const *model.Value,
  level: usize,
) std.Io.Writer.Error!void {
  if (level >= max_depth) return w.writeAll("[…]");
  try w.writeByte('[');
  for (items, 0..) |item, index| {
    if (index == max_items) {
      try w.writeAll(", …");
      break;
    }
    if (index > 0) try w.writeAll(", ");
    try render(w, item, level + 1);
  }
  try w.writeByte(']');
}
