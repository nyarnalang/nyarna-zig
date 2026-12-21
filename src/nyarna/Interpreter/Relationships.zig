//! The relationships between dimensions that are established in a module,
//! with lookup tables for \mult and \div.
//!
//! The tables map a pair of dimensions to a stack of entries, of which the
//! topmost is the active one. An overriding relationship pushes its entries on
//! top of those of the relationships it overrides, and pushes `hidden` entries
//! for all other keys of those relationships, so that they are hidden
//! completely. Relationships are removed when the scope of their anchor ends.
//! The lifetime rules for overriding make sure that entries are only ever
//! removed from the top of their stack.

const std = @import("std");

const nyarna = @import("../../nyarna.zig");

const Interpreter  = nyarna.Interpreter;
const model        = nyarna.model;
const Types        = nyarna.Types;
const Relationship = model.Relationship;
const Dimension    = model.Type.Dimension;

const Relationships = @This();

pub const Key = struct {
  kind: enum {mult, div},
  a   : *Dimension,
  b   : *Dimension,

  /// the operands of a multiplication are ordered canonically.
  fn mult(x: *Dimension, y: *Dimension) Key {
    return if (@intFromPtr(x) <= @intFromPtr(y)) (
      .{.kind = .mult, .a = x, .b = y}
    ) else .{.kind = .mult, .a = y, .b = x};
  }

  fn div(numerator: *Dimension, denominator: *Dimension) Key {
    return .{.kind = .div, .a = numerator, .b = denominator};
  }
};

pub const Entry = struct {
  rel : *const Relationship,
  role: Relationship.Role,
};

const KeyEntry = struct {
  key : Key,
  role: Relationship.Role,
};

/// an established relationship.
pub const Active = struct {
  rel     : *const Relationship,
  /// depth of the scope in which the relationship lives, see
  /// Interpreter.scopeDepth(). A smaller depth means a longer lifetime.
  anchor  : usize,
  /// relationships defined in the same block may not override each other.
  /// null for imported relationships.
  block   : ?u32,
  /// keys of the entries the relationship has pushed: first its own
  /// entries, then its `hidden` entries.
  keys    : []Key,
  /// number of the relationship's own entries at the start of `keys`.
  num_own : usize,

  /// keys of the relationship's own entries.
  fn ownKeys(self: Active) []Key {
    return self.keys[0..self.num_own];
  }
};

pub const Flags = struct {
  /// position of `{override}`, if given.
  override    : ?model.Position = null,
  block       : ?u32 = null,
  anchor      : usize,
  /// whether the relationship is exported. An exported relationship must not
  /// outlive a relationship that hides one of its relations, since that
  /// relationship will not be there when the exported one is imported.
  exported    : bool = false,
  /// set when establishing a relationship in the table of exported
  /// relationships: conflicts are reported as conflicts between exports.
  export_check: bool = false,
};

/// result of looking up a relation.
pub const Result = union(enum) {
  found: struct {
    dim   : *Dimension,
    /// null if the scaling factor is 1.
    factor: ?model.Num,
  },
  /// no relation exists.
  none,
  /// the relation has been hidden by the given overriding relationship.
  hidden: *const Relationship,
};

/// a reason for a relationship to be invalid.
pub const Invalid = union(enum) {
  /// the relationship contains Number.
  number,
  /// a relation contains a dimension on both sides. The dimension is given.
  both_sides: *Dimension,
  /// a relation has the form `T::Inverse = T * T`. `T` is given.
  inverse_square: *Dimension,
};

entries   : std.AutoHashMapUnmanaged(Key, std.ArrayList(Entry)) = .empty,
active    : std.ArrayList(Active) = .empty,
next_block: u32 = 0,

/// checks whether a relationship may be defined at all.
pub fn validate(rel: *const Relationship, types: *Types) !?Invalid {
  const number = &types.system.number.named.data.dimension;
  for (rel.dims) |d| if (d == number) return .number;
  for (Relationship.relations) |r| {
    const lhs = try rel.dim(types, r.lhs);
    const a   = try rel.dim(types, r.rhs[0]);
    const b   = try rel.dim(types, r.rhs[1]);
    if (lhs == a or lhs == b) return .{.both_sides = lhs};
    if (a == b and lhs == try types.inverseOf(a)) {
      return .{.inverse_square = a};
    }
  }
  return null;
}

/// the entries of the given relationship, one per key.
fn entriesOf(
  rel  : *const Relationship,
  types: *Types,
  alloc: std.mem.Allocator,
) ![]KeyEntry {
  var ret: std.ArrayList(KeyEntry) = .empty;
  for (Relationship.relations) |r| {
    const lhs = try rel.dim(types, r.lhs);
    const a   = try rel.dim(types, r.rhs[0]);
    const b   = try rel.dim(types, r.rhs[1]);
    const items = [_]KeyEntry{
      .{.key = .mult(a, b),   .role = r.lhs},
      .{.key = .div(lhs, a),  .role = r.rhs[1]},
      .{.key = .div(lhs, b),  .role = r.rhs[0]},
    };
    // duplicates occur if dimensions are equal, e.g. in A = B * B.
    add: for (items) |item| {
      for (ret.items) |prev| {
        if (std.meta.eql(prev.key, item.key)) continue :add;
      }
      try ret.append(alloc, item);
    }
  }
  return ret.items;
}

fn indexOf(self: *Relationships, rel: *const Relationship) ?usize {
  for (self.active.items, 0..) |a, i| if (a.rel == rel) return i;
  return null;
}

/// establishes the given relationship in the lookup tables, checking the
/// rules on overriding. Errors are logged. Returns true iff the relationship
/// has been established. Establishing a relationship that already is
/// established does nothing.
pub fn establish(
  self : *Relationships,
  intpr: *Interpreter,
  rel  : *const Relationship,
  flags: Flags,
) !bool {
  if (self.indexOf(rel) != null) return true;
  const alloc  = intpr.allocator();
  const logger = intpr.ctx.logger;
  const own    = try entriesOf(rel, intpr.ctx.types(), alloc);
  const repr   = try intpr.ctx.global().print("{f}", .{rel.formatter()});

  var overridden: std.ArrayList(usize) = .empty;
  var ok = true;
  var outlives = false;
  for (own) |item| {
    const list = self.entries.getPtr(item.key) orelse continue;
    if (list.items.len == 0) continue;
    const top = list.items[list.items.len - 1];
    const index = self.indexOf(top.rel).?;
    if (top.role == .hidden) {
      // the new relationship must not outlive the relationship hiding the
      // relation it would establish.
      if (
        !outlives and
        (flags.exported or self.active.items[index].anchor > flags.anchor)
      ) {
        logger.OutlivesHidingRelationship(repr, rel.pos, top.rel.pos);
        outlives = true;
        ok = false;
      }
    } else if (
      std.mem.findScalar(usize, overridden.items, index) == null
    ) try overridden.append(alloc, index);
  }
  if (overridden.items.len > 0) {
    if (flags.override == null) {
      const previous = self.active.items[overridden.items[0]].rel.pos;
      if (flags.export_check) {
        logger.ExportedRelationshipConflict(repr, rel.pos, previous);
      } else logger.RelationshipConflict(repr, rel.pos, previous);
      ok = false;
    } else for (overridden.items) |index| {
      const other = &self.active.items[index];
      if (flags.block != null and other.block == flags.block) {
        logger.OverrideInSameBlock(repr, rel.pos, other.rel.pos);
        ok = false;
      } else if (other.anchor > flags.anchor) {
        // the overridden relationship must live at least as long.
        logger.OverriddenLivesShorter(repr, rel.pos, other.rel.pos);
        ok = false;
      }
    }
  } else if (flags.override) |pos| {
    logger.NothingToOverride(pos);
    ok = false;
  }
  if (!ok) return false;

  var keys: std.ArrayList(Key) = .empty;
  for (own) |item| {
    try keys.append(alloc, item.key);
    const res = try self.entries.getOrPut(alloc, item.key);
    if (!res.found_existing) res.value_ptr.* = .empty;
    try res.value_ptr.append(alloc, .{.rel = rel, .role = item.role});
  }
  // hide all other relations of the overridden relationships.
  for (overridden.items) |index| {
    hide: for (self.active.items[index].ownKeys()) |key| {
      for (keys.items) |k| if (std.meta.eql(k, key)) continue :hide;
      try self.entries.getPtr(key).?.append(
        alloc, .{.rel = rel, .role = .hidden});
      try keys.append(alloc, key);
    }
  }
  try self.active.append(alloc, .{
    .rel      = rel,
    .anchor   = flags.anchor,
    .block    = flags.block,
    .keys     = keys.items,
    .num_own  = own.len,
  });
  return true;
}

fn removeEntries(
  self: *Relationships,
  keys: []const Key,
  rel : *const Relationship,
) void {
  for (keys) |key| {
    const list = self.entries.getPtr(key).?;
    var i = list.items.len;
    while (i > 0) {
      i -= 1;
      if (list.items[i].rel == rel) {
        _ = list.orderedRemove(i);
        break;
      }
    }
  }
}

/// removes all relationships whose anchor is deeper than the given scope
/// depth.
pub fn removeDeeperThan(self: *Relationships, depth: usize) void {
  var i = self.active.items.len;
  while (i > 0) {
    i -= 1;
    const a = self.active.items[i];
    if (a.anchor > depth) {
      self.removeEntries(a.keys, a.rel);
      _ = self.active.orderedRemove(i);
    }
  }
}

fn get(self: *Relationships, types: *Types, key: Key) !Result {
  const list = self.entries.get(key) orelse return .none;
  if (list.items.len == 0) return .none;
  const top = list.items[list.items.len - 1];
  if (top.role == .hidden) return .{.hidden = top.rel};
  const factor = top.rel.factorFor(top.role);
  return .{.found = .{
    .dim    = try top.rel.dim(types, top.role),
    .factor = if (factor.order(.fromInt(1)) == .eq) null else factor,
  }};
}

/// the relation with `x` and `y` on the right-hand side.
pub fn mult(
  self : *Relationships,
  types: *Types,
  x    : *Dimension,
  y    : *Dimension,
) !Result {
  // implicit relationships T = Number * T
  const number = &types.system.number.named.data.dimension;
  if (x == number) return .{.found = .{.dim = y, .factor = null}};
  if (y == number) return .{.found = .{.dim = x, .factor = null}};
  if (x.inverse == y) return .{.found = .{.dim = number, .factor = null}};
  return try self.get(types, .mult(x, y));
}

/// the relation with `numerator` on the left-hand side and `denominator` on
/// the right-hand side.
pub fn div(
  self       : *Relationships,
  types      : *Types,
  numerator  : *Dimension,
  denominator: *Dimension,
) !Result {
  // implicit relationships T = Number * T
  const number = &types.system.number.named.data.dimension;
  if (denominator == number) {
    return .{.found = .{.dim = numerator, .factor = null}};
  }
  if (numerator == denominator) {
    return .{.found = .{.dim = number, .factor = null}};
  }
  if (numerator == number) return .{.found = .{
    .dim = try types.inverseOf(denominator), .factor = null,
  }};
  return try self.get(types, .div(numerator, denominator));
}
