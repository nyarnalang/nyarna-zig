//! Builds Match expressions

const std = @import("std");

const IntersectionChecker = @import("IntersectionChecker.zig");
const nyarna              = @import("../../nyarna.zig");

const model = nyarna.model;
const Types = nyarna.Types;

match  : *model.Expression.Match,
intpr  : *nyarna.Interpreter,
builder: Types.IntersectionBuilder,
checker: IntersectionChecker,

pub fn init(
  intpr    : *nyarna.Interpreter,
  pos      : model.Position,
  num_cases: usize,
) !@This() {
  const expr = try intpr.ctx.global().create(model.Expression);
  expr.* = .{
    .pos  = pos,
    .data = .{.match = .{
      .cases   = .{},
      .subject = undefined,
    }},
    .expected_type = undefined,
  };
  return @This(){
    .match   = &expr.data.match,
    .intpr   = intpr,
    .builder =
      try Types.IntersectionBuilder.init(num_cases, intpr.ctx.global()),
    .checker = IntersectionChecker.init(intpr, true),
  };
}

fn types(self: *@This()) *nyarna.Types {
  return self.intpr.ctx.types();
}

pub fn push(
  self     : *@This(),
  t        : *const model.Type,
  pos      : model.Position,
  expr     : *model.Expression,
  container: *model.VariableContainer,
  has_var  : bool,
) !void {
  if (try self.checker.push(&self.builder, t, pos)) {
    try self.match.cases.putNoClobber(self.intpr.ctx.global(), t.at(pos), .{
      .expr      = expr,
      .container = container,
      .has_var   = has_var,
    });
  }
}

fn posLess(a: model.Position, b: model.Position) bool {
  if (a.source != b.source) {
    return std.mem.order(u8, a.source.name, b.source.name) == .lt;
  }
  return a.start.byte_offset < b.start.byte_offset;
}

fn branchLess(_: void, a: model.SpecType, b: model.SpecType) bool {
  return posLess(a.pos, b.pos);
}

fn recordLess(_: void, a: model.Type, b: model.Type) bool {
  return posLess(a.named.at, b.named.at);
}

/// whether a branch of the given type can receive a value of the type of the
/// subject. Branches are not checked for subjects that are neither records, nor
/// textual, nor an intersection of those.
pub fn isReachable(subject: model.Type, branch: model.Type) bool {
  var scalar: ?model.Type = null;
  var records: []const model.Type = &.{};
  switch (subject) {
    .structural => |strct| switch (strct.*) {
      .intersection => |*inter| {
        scalar  = inter.scalar;
        records = inter.types;
      },
      else => return true,
    },
    .named => |named| switch (named.data) {
      .record => records = @as([*]const model.Type, @ptrCast(&subject))[0..1],
      .textual => scalar = subject,
      else => return true,
    },
  }
  if (!branch.isNamed(.record)) {
    return if (scalar) |s| branch.eql(s) else false;
  }
  const brec = &branch.named.data.record;
  for (records) |r| {
    const rrec = &r.named.data.record;
    if (rrec.isOrEmbeds(brec) or brec.isOrEmbeds(rrec)) return true;
  }
  return false;
}

/// checks the branches against the type of the subject. Every value the
/// subject may have must be accepted by a branch, and every branch must be
/// able to receive a value. Returns false (after logging errors) if not.
///
/// The scalar type of the subject, if any, must be exactly the scalar type of
/// the branches. A record is accepted by a branch for a record it embeds. If
/// the subject's type is not a record, scalar or intersection of these (or not
/// yet known), nothing is checked here: type association reports it.
///
/// Errors are reported ordered by position (the order of cases in the hash map
/// and of types in an intersection depends on addresses), so that the output
/// is reproducible.
pub fn checkSubject(
  self   : *@This(),
  subject: model.Type,
) std.mem.Allocator.Error!bool {
  var scalar: ?model.Type = null;
  var records: []const model.Type = &.{};
  switch (subject) {
    .structural => |strct| switch (strct.*) {
      .intersection => |*inter| {
        scalar  = inter.scalar;
        records = inter.types;
      },
      else => return true,
    },
    .named => |named| switch (named.data) {
      .record => records = @as([*]const model.Type, @ptrCast(&subject))[0..1],
      .textual => scalar = subject,
      else => return true,
    },
  }
  const alloc = self.intpr.allocator();
  const sorted_records = try alloc.dupe(model.Type, records);
  defer alloc.free(sorted_records);
  std.mem.sort(model.Type, sorted_records, {}, recordLess);
  records = sorted_records;
  const branches = try alloc.alloc(model.SpecType, self.match.cases.count());
  defer alloc.free(branches);
  {
    var keys = self.match.cases.keyIterator();
    var i: usize = 0;
    while (keys.next()) |key| : (i += 1) branches[i] = key.*;
  }
  std.mem.sort(model.SpecType, branches, {}, branchLess);

  var ok = true;
  var branch_scalar: ?model.SpecType = null;
  for (branches) |branch| {
    if (!branch.t.isNamed(.record)) {
      branch_scalar = branch;
      continue;
    }
    const brec = &branch.t.named.data.record;
    const reachable = for (records) |r| {
      const rrec = &r.named.data.record;
      if (rrec.isOrEmbeds(brec) or brec.isOrEmbeds(rrec)) break true;
    } else false;
    if (!reachable) {
      self.intpr.ctx.logger.UnreachableMatchBranch(&.{branch});
      ok = false;
    }
  }
  for (records) |r| {
    const rrec = &r.named.data.record;
    var covered = false;
    for (branches) |key| {
      if (
        key.t.isNamed(.record) and
        rrec.isOrEmbeds(&key.t.named.data.record)
      ) {
        covered = true;
        break;
      }
    }
    if (!covered) {
      self.intpr.ctx.logger.UncoveredMatchType(&.{r.at(self.match.expr().pos)});
      ok = false;
    }
  }
  if (scalar) |s| {
    if (branch_scalar == null or !branch_scalar.?.t.eql(s)) {
      self.intpr.ctx.logger.UncoveredMatchType(&.{s.at(self.match.expr().pos)});
      ok = false;
    }
  }
  if (branch_scalar) |bs| {
    if (scalar == null or !bs.t.eql(scalar.?)) {
      self.intpr.ctx.logger.UnreachableMatchBranch(&.{bs});
      ok = false;
    }
  }
  return ok;
}

pub fn finalize(
  self: *@This(),
  subject: *model.Expression,
) !*model.Expression {
  var out_type = self.types().every();
  var iter = self.match.cases.iterator();
  var seen_poison = false;
  while (iter.next()) |item| {
    const new_out =
      try self.types().sup(out_type, item.value_ptr.expr.expected_type);
    if (new_out.isNamed(.poison)) {
      self.intpr.ctx.logger.IncompatibleTypes(
        &.{item.value_ptr.expr.expected_type.at(item.value_ptr.expr.pos),
           out_type.at(self.match.expr().pos)});
      seen_poison = true;
    } else {
      out_type = new_out;
    }
  }

  const expr = self.match.expr();
  if (seen_poison) {
    expr.data = .poison;
    expr.expected_type = self.types().poison();
  } else {
    self.match.subject = subject;
    expr.expected_type = out_type;
  }
  return expr;
}