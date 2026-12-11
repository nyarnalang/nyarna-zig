//! A relationship `A = B * C * factor` between three dimensions. It contains
//! six relations, which can be derived from any one of them:
//!
//!   A = B * C                        (factor)
//!   A::Inverse = B::Inverse * C::Inverse  (1 / factor)
//!   B::Inverse = A::Inverse * C      (factor)
//!   C::Inverse = A::Inverse * B      (factor)
//!   B = A * C::Inverse               (1 / factor)
//!   C = A * B::Inverse               (1 / factor)
//!
//! Therefore, the relation given in code is stored as canonical form.
//! Relationships are immutable after creation so that they can be shared by
//! the modules they are imported into.

const std = @import("std");

const model = @import("../model.zig");
const Types = @import("../Types.zig");

const Dimension = model.Type.Dimension;

const Relationship = @This();

/// the dimension yielded by a relation, as stored in lookup tables.
pub const Role = enum {
  first, second, third, first_inverted, second_inverted, third_inverted,
  /// the entry does not yield anything, but hides the relations of an
  /// overridden relationship. The relationship of the entry is the overriding
  /// one.
  hidden,
};

/// A, B and C.
dims  : [3]*Dimension,
/// the scaling factor of the canonical relation, positive. Whoever creates a
/// relationship must make sure that `invert(factor)` is not null.
factor: model.Num,
pos   : model.Position,

/// 1 / factor, or null if that cannot be represented as `model.Num`.
pub fn invert(factor: model.Num) ?model.Num {
  var prod = model.Num.Product.init(.fromInt(1));
  prod.div(factor);
  return if (prod.finish()) |res| res.num else null;
}

/// 1 / factor.
pub fn inverseFactor(self: *const Relationship) model.Num {
  return invert(self.factor).?;
}

/// a relation `lhs = rhs[0] * rhs[1]`, given as roles.
pub const Relation = struct {
  lhs: Role,
  rhs: [2]Role,
};

/// all relations of a relationship.
pub const relations = [6]Relation{
  .{.lhs = .first,           .rhs = .{.second,          .third}},
  .{.lhs = .first_inverted,  .rhs = .{.second_inverted, .third_inverted}},
  .{.lhs = .second_inverted, .rhs = .{.first_inverted,  .third}},
  .{.lhs = .third_inverted,  .rhs = .{.first_inverted,  .second}},
  .{.lhs = .second,          .rhs = .{.first,           .third_inverted}},
  .{.lhs = .third,           .rhs = .{.first,           .second_inverted}},
};

/// the dimension with the given role.
pub fn dim(
  self : *const Relationship,
  types: *Types,
  role : Role,
) !*Dimension {
  return switch (role) {
    .first  => self.dims[0],
    .second => self.dims[1],
    .third  => self.dims[2],
    .first_inverted  => try types.inverseOf(self.dims[0]),
    .second_inverted => try types.inverseOf(self.dims[1]),
    .third_inverted  => try types.inverseOf(self.dims[2]),
    .hidden => unreachable,
  };
}

/// the scaling factor of the relation that yields the given role. Both
/// multiplication and division use this factor when yielding that role.
pub fn factorFor(self: *const Relationship, role: Role) model.Num {
  return switch (role) {
    .first, .second_inverted, .third_inverted => self.factor,
    .first_inverted, .second, .third => self.inverseFactor(),
    .hidden => unreachable,
  };
}

pub fn format(
  self  : *const Relationship,
  writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
  try writer.print("{f} = {f} * {f}", .{
    self.dims[0].typedef().formatter(), self.dims[1].typedef().formatter(),
    self.dims[2].typedef().formatter(),
  });
  // the factor is written like in the relations syntax, e.g. `* 10 / 36`.
  if (self.factor.order(.fromInt(1)) != .eq) {
    const rendered = model.Num.Rendered.init(
      self.factor, .none, .{.force_decimals = false});
    switch (rendered) {
      .ok => |r| try writer.print(" * {f}", .{r}),
      // cannot happen for factors that have been parsed from the input, but
      // this is only used for messages and should not fail.
      .inexact, .overflow => try writer.print(
        " * {}/{} * 10 ^ {}",
        .{self.factor.numerator, self.factor.denominator, self.factor.exponent},
      ),
    }
  }
}

pub fn formatter(
  self: *const Relationship,
) std.fmt.Alt(*const Relationship, format) {
  return .{.data = self};
}
