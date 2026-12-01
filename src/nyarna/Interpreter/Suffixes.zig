//! The suffixes of the dimensions that are in scope in a module. Used to type
//! literals with suffixes where no target type is given (operands of \mult
//! and \div).
//!
//! A dimension is in scope while a symbol naming it (or its inverse) is in
//! scope. The suffixes of a dimension's inverse are registered with it, since
//! both are always available together.

const std = @import("std");

const nyarna = @import("../../nyarna.zig");

const model     = nyarna.model;
const Dimension = model.Type.Dimension;

const Suffixes = @This();

const Entry = struct {
  suffix   : []const u8,
  /// the declared dimension (never an inverse one).
  dim      : *Dimension,
  /// the suffix is a suffix of the inverse of `dim`.
  inverse  : bool,
  /// depth of the scope in which the entry lives, see
  /// Interpreter.scopeDepth().
  anchor   : usize,
};

/// result of looking up a suffix.
pub const Result = union(enum) {
  /// the dimension that uses the suffix and whether the suffix is one of its
  /// inverse.
  found: struct {
    dim    : *Dimension,
    inverse: bool,
  },
  none,
  /// all dimensions that use the suffix, at least two.
  ambiguous: []*Dimension,
};

entries: std.ArrayList(Entry) = .empty,

/// registers the suffixes of the given dimension and its inverse, unless they
/// already are in scope.
pub fn add(
  self  : *Suffixes,
  alloc : std.mem.Allocator,
  dim   : *Dimension,
  anchor: usize,
) !void {
  const declared = if (dim.is_inverse) dim.inverse.? else dim;
  for (self.entries.items) |e| if (e.dim == declared) return;
  for (declared.suffixes) |u| try self.entries.append(alloc, .{
    .suffix = u.suffix, .dim = declared, .inverse = false, .anchor = anchor,
  });
  for (declared.inverse_suffixes) |u| try self.entries.append(alloc, .{
    .suffix = u.suffix, .dim = declared, .inverse = true, .anchor = anchor,
  });
}

/// removes all entries whose anchor is deeper than the given scope depth.
pub fn removeDeeperThan(self: *Suffixes, depth: usize) void {
  var i = self.entries.items.len;
  while (i > 0) {
    i -= 1;
    if (self.entries.items[i].anchor > depth) {
      _ = self.entries.orderedRemove(i);
    }
  }
}

pub fn lookup(
  self  : *Suffixes,
  alloc : std.mem.Allocator,
  suffix: []const u8,
) !Result {
  var found: ?Entry = null;
  var all: std.ArrayList(*Dimension) = .empty;
  for (self.entries.items) |e| if (std.mem.eql(u8, e.suffix, suffix)) {
    if (found) |prev| {
      if (all.items.len == 0) try all.append(alloc, prev.dim);
      try all.append(alloc, e.dim);
    } else found = e;
  };
  if (all.items.len > 0) return .{.ambiguous = all.items};
  const e = found orelse return .none;
  return .{.found = .{.dim = e.dim, .inverse = e.inverse}};
}
