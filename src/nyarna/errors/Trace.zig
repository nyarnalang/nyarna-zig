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

const max_text_len = 32;
const max_value_len = 48;

/// writes a short rendering of a value for diagnostics. Values that have no
/// short form are shown as `…`, long ones are cut off.
pub fn writeValue(w: *std.Io.Writer, value: *const model.Value) !void {
  switch (value.data) {
    .text => |*t| {
      const shown = t.content[0..@min(t.content.len, max_text_len)];
      for (shown) |c| switch (c) {
        '\n'   => try w.writeAll("\\n"),
        '\r'   => try w.writeAll("\\r"),
        else   => try w.writeByte(c),
      };
      if (shown.len < t.content.len) try w.writeAll("…");
    },
    .@"type" => |*t| try writeLimited(w, "{f}", .{t.t.formatter()}),
    .num     => |*n| try writeLimited(w, "{f}", .{n.formatter()}),
    .@"enum" => |*e| try w.writeAll(e.t.values.keys()[e.index]),
    .void    => {},
    .poison  => try w.writeAll("<error>"),
    else     => try w.writeAll("…"),
  }
}

fn writeLimited(
  w         : *std.Io.Writer,
  comptime fmt: []const u8,
  args      : anytype,
) !void {
  var buf: [max_value_len]u8 = undefined;
  var fixed = std.Io.Writer.fixed(&buf);
  fixed.print(fmt, args) catch {
    // too long. The cut may be inside of a multi-byte character.
    var len = fixed.buffered().len;
    while (len > 0 and buf[len - 1] & 0xC0 == 0x80) len -= 1;
    if (len > 0 and buf[len - 1] >= 0xC0) len -= 1;
    try w.writeAll(buf[0..len]);
    try w.writeAll("…");
    return;
  };
  try w.writeAll(fixed.buffered());
}
