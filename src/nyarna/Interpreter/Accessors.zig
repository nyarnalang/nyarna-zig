//! Checks for definitions flagged `{getter}`, `{setter}` or `{invariant}`, see
//! `nyarna-spec/mutation-spec.md`. Each type namespace holds at most one of
//! each. They are used for indexing: `\a[1]` calls the getter, and `\a[1]:=(x)`
//! or passing `\a[1]` to a `{mut}` parameter use the setter. The invariant is
//! not used for indexing: it is called to validate values of the type, see
//! `Evaluator.checkInvariant`.

const nyarna = @import("../../nyarna.zig");

const model = nyarna.model;

pub const Kind = model.Symbol.Accessor;

/// the accessors declared in the namespace of a type.
pub const Pair = struct {
  getter: ?*model.Symbol = null,
  setter: ?*model.Symbol = null,
  /// takes a value of the type and returns Optional(Text), which is void if
  /// the value is valid and a description of the violation otherwise.
  invariant: ?*model.Symbol = null,

  pub fn slot(self: *Pair, kind: Kind) *?*model.Symbol {
    return switch (kind) {
      .getter => &self.getter,
      .setter => &self.setter,
      .invariant => &self.invariant,
      .none   => unreachable,
    };
  }
};

/// checks the signature of the accessor `sym` of the type `t`. If the other
/// accessor of the pair already exists, the two are checked for compatibility:
/// both take the same arguments, except that the setter takes the value to set
/// as additional last argument, whose type must be the getter's return type.
/// Violations are logged. returns whether `sym` is valid.
pub fn check(
  ctx  : nyarna.Context,
  t    : model.Type,
  sym  : *model.Symbol,
  kind : Kind,
  other: ?*model.Symbol,
  pos  : model.Position,
) bool {
  if (sym.data != .func) {
    ctx.logger.AccessorNotAFunction(pos);
    return false;
  }
  const params = sym.data.func.sig().parameters;
  if (kind == .invariant) {
    if (params.len != 1) {
      ctx.logger.InvariantParameterCount(pos);
      return false;
    }
    if (!params[0].spec.t.eql(t)) {
      ctx.logger.AccessorWrongThisType(&.{
        params[0].spec.t.at(params[0].pos), t.at(pos),
      });
      return false;
    }
    if (params[0].capture == .mut) {
      ctx.logger.AccessorForbiddenMutability(params[0].pos);
      return false;
    }
    // the result is void if the value is valid, else text that describes the
    // violation, so its type is `Optional(Text)`. A function that always
    // returns text would reject every value, which is no use as an invariant;
    // if that is wanted nevertheless (e.g. for diagnostics), the return type
    // must be given explicitly.
    const returns = sym.data.func.sig().returns;
    const ok = switch (returns) {
      .structural => |struc| switch (struc.*) {
        .optional => |opt| switch (opt.inner) {
          .named => |named| switch (named.data) {
            .textual, .literal, .poison => true,
            else => false,
          },
          .structural => false,
        },
        else => false,
      },
      // errors have been logged already.
      .named => |named| named.data == .poison,
    };
    if (!ok) {
      ctx.logger.InvariantWrongReturnType(pos);
      return false;
    }
    return true;
  }
  const is_setter = kind == .setter;
  if (params.len < @as(usize, if (is_setter) 2 else 1)) {
    ctx.logger.AccessorMissingParameters(pos);
    return false;
  }
  if (!params[0].spec.t.eql(t)) {
    ctx.logger.AccessorWrongThisType(&.{
      params[0].spec.t.at(params[0].pos), t.at(pos),
    });
    return false;
  }
  if ((params[0].capture == .mut) != is_setter) {
    if (is_setter) ctx.logger.AccessorMissingThisMutability(params[0].pos)
    else ctx.logger.AccessorForbiddenMutability(params[0].pos);
    return false;
  }
  for (params[1..]) |param| if (param.capture == .mut) {
    ctx.logger.AccessorForbiddenMutability(param.pos);
    return false;
  };
  const getter = if (is_setter) other else sym;
  const setter = if (is_setter) sym else other;
  if (getter == null or setter == null) return true;
  if (getter.?.data != .func or setter.?.data != .func) return true;
  const gsig = getter.?.data.func.sig();
  const ssig = setter.?.data.func.sig();
  if (ssig.parameters.len != gsig.parameters.len + 1) {
    ctx.logger.AccessorParametersMismatch(pos);
    return false;
  }
  for (gsig.parameters[1..], ssig.parameters[1..gsig.parameters.len]) |g, s| {
    if (
      !std.mem.eql(u8, g.name, s.name) or !g.spec.t.eql(s.spec.t) or
      g.capture != s.capture
    ) {
      ctx.logger.AccessorParametersMismatch(pos);
      return false;
    }
  }
  const value = ssig.parameters[ssig.parameters.len - 1];
  if (!value.spec.t.eql(gsig.returns)) {
    ctx.logger.AccessorValueTypeMismatch(&.{
      value.spec.t.at(value.pos), gsig.returns.at(getter.?.defined_at),
    });
    return false;
  }
  return true;
}

const std = @import("std");
