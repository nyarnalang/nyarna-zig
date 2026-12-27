const std = @import("std");

const nyarna = @import("../../nyarna.zig");

const Interpreter = nyarna.Interpreter;
const model       = nyarna.model;
const Types       = nyarna.Types;

const IntersectionChecker = @This();

const Result = struct {
  scalar: ?model.Type = null,
  append: ?[]const model.Type = null,
  failed: bool = false,
};

intpr  : *Interpreter,
scalar : ?model.SpecType = null,
unique : bool,
/// if set, enum, numeric and dimension types are kept as they are instead of
/// being refused (for `unique`) or converted to Text. This is for the
/// branches of a `\match` in a template that has been selected for a subject
/// of such a type, see `Interpreter.tryInterpretMatch`.
exact_scalars: bool = false,

pub fn init(intpr  : *Interpreter, unique : bool) IntersectionChecker {
  return .{
    .intpr   = intpr,
    .unique  = unique,
  };
}

/// whether the type cannot be part of an intersection: it is a scalar that
/// intersections only hold as Text.
pub fn isNonIntersectable(t: model.Type) bool {
  return switch (t) {
    .named => |named| switch (named.data) {
      .numeric, .dimension, .@"enum" => true,
      else => false,
    },
    .structural => false,
  };
}

/// builder shall always be the same. The pointer is put in the struct fields
/// for simpler interfacing particularly with value copying in init() functions.
pub fn push(
  self   : *@This(),
  builder: *Types.IntersectionBuilder,
  t      : *const model.Type,
  pos    : model.Position,
) !bool {
  var result: Result = switch (t.*) {
    .structural => |strct| switch (strct.*) {
      .intersection => |*ci| Result{
        .scalar = ci.scalar, .append = ci.types,
      },
      else => Result{.failed = true},
    },
    .named => |named| switch (named.data) {
      .textual, .space, .literal => Result{.scalar = t.*},
      .numeric, .dimension, .@"enum" => if (self.exact_scalars) (
        Result{.scalar = t.*}
      ) else if (self.unique) {
        self.intpr.ctx.logger.InvalidMatchType(&.{t.at(pos)});
        return false;
      } else Result{.scalar = self.intpr.ctx.types().text()},
      .record =>
        Result{.append = @as([*]const model.Type, @ptrCast(t))[0..1]},
      else => Result{.failed = true},
    },
  };

  if (result.failed) {
    if (self.unique) {
      self.intpr.ctx.logger.InvalidMatchType(&.{t.at(pos)});
    } else {
      self.intpr.ctx.logger.InvalidInnerIntersectionType(&.{t.at(pos)});
    }
  }
  if (result.scalar) |s| {
    if (self.scalar) |prev| {
      if (!s.eql(prev.t)) {
        self.intpr.ctx.logger.MultipleScalarTypes(&.{s.at(pos), prev});
        result.failed = true;
      } else if (self.unique) {
        const t_fmt = s.formatter();
        const repr =
          try self.intpr.allocator().print("{f}", .{t_fmt});
        defer self.intpr.allocator().free(repr);
        self.intpr.ctx.logger.DuplicateMatchType(repr, pos, prev.pos);
        result.failed = true;
      }
    } else {
      self.scalar = s.at(pos);
      // an intersection can contain records, too.
      if (result.append == null) return true;
    }
  }
  if (result.append) |append| {
    if (self.unique) {
      for (append) |*item| {
        if (try builder.pushUnique(item, pos)) |prev| {
          const t_fmt = item.formatter();
          const repr =
            try self.intpr.allocator().print("{f}", .{t_fmt});
          defer self.intpr.allocator().free(repr);
          self.intpr.ctx.logger.DuplicateMatchType(repr, pos, prev);
          result.failed = true;
        }
      }
    } else {
      try builder.push(append);
    }
  }
  return !result.failed;
}

pub fn finish(
  self   : *@This(),
  builder: *Types.IntersectionBuilder,
) !model.Type {
  if (self.scalar) |*found_scalar| {
    try builder.push(
      @as([*]const model.Type, @ptrCast(&found_scalar.t))[0..1]);
  }
  return try builder.finish(self.intpr.ctx.types());
}