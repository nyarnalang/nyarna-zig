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

/// the parts of a type that decides which values a branch accepts or which
/// values a subject may have: its scalar type and its records.
const Parts = struct {
  scalar : ?model.Type = null,
  records: []const model.Type = &.{},
};

/// the parts of the type of a branch. Its key may be an intersection, which
/// covers a scalar type and all its records at once. Anything that is not a
/// record counts as scalar.
fn branchParts(t: *const model.Type) Parts {
  return switch (t.*) {
    .structural => |strct| switch (strct.*) {
      .intersection => |*inter| .{
        .scalar = inter.scalar, .records = inter.types,
      },
      else => .{.scalar = t.*},
    },
    .named => |named| switch (named.data) {
      .record => .{.records = @as([*]const model.Type, @ptrCast(t))[0..1]},
      else => .{.scalar = t.*},
    },
  };
}

/// the parts of the type of a subject, null if it is neither a record, nor
/// textual, nor an intersection of those: Such branches are not checked
/// statically.
fn subjectParts(subject: *const model.Type) ?Parts {
  return switch (subject.*) {
    .structural => |strct| switch (strct.*) {
      .intersection => |*inter| .{
        .scalar = inter.scalar, .records = inter.types,
      },
      else => null,
    },
    .named => |named| switch (named.data) {
      .record => .{
        .records = @as([*]const model.Type, @ptrCast(subject))[0..1],
      },
      .textual => .{.scalar = subject.*},
      else => null,
    },
  };
}

/// whether a branch of the given type can receive a value of the type of the
/// subject. A branch with an intersection as key can if any of its parts can.
/// Branches are not checked for subjects that are neither records, nor
/// textual, nor an intersection of those.
pub fn isReachable(subject: model.Type, branch: model.Type) bool {
  const sp = subjectParts(&subject) orelse return true;
  const bp = branchParts(&branch);
  if (bp.scalar) |bs| if (sp.scalar) |ss| if (bs.eql(ss)) return true;
  for (bp.records) |b| {
    const brec = &b.named.data.record;
    for (sp.records) |r| {
      const rrec = &r.named.data.record;
      if (rrec.isOrEmbeds(brec) or brec.isOrEmbeds(rrec)) return true;
    }
  }
  return false;
}

/// given a list of branch types of a `match`, calculates and returns all types
/// a subject value evaluated from an expression of the given type may have
/// that is not covered by any branch type according to `match`'s semantics.
/// a record value is covered by any of the record's embedded types on a
/// branch, besides the record type itself.
///
/// returns null if the subject's type is not a record, textual or an
/// intersection of those.
pub fn uncovered(
  alloc   : std.mem.Allocator,
  subject : model.Type,
  branches: []const model.Type,
) std.mem.Allocator.Error!?[]model.Type {
  const sp = subjectParts(&subject) orelse return null;
  var res: std.ArrayList(model.Type) = .empty;
  if (sp.scalar) |s| {
    const covered = for (branches) |branch| {
      if (branchParts(&branch).scalar) |bs| if (bs.eql(s)) break true;
    } else false;
    if (!covered) try res.append(alloc, s);
  }
  for (sp.records) |r| {
    const rrec = &r.named.data.record;
    var covered = false;
    for (branches) |branch| {
      for (branchParts(&branch).records) |b| {
        if (rrec.isOrEmbeds(&b.named.data.record)) covered = true;
      }
    }
    if (!covered) try res.append(alloc, r);
  }
  return res.items;
}

/// checks the branches against the type of the subject. Every value the
/// subject may have must be accepted by a branch, and every branch must be
/// able to receive a value. Returns false (after logging errors) if not.
///
/// The scalar type of the subject, if any, must be exactly the scalar type of
/// the branches. A record is accepted by a branch for a record it embeds. The
/// key of a branch may be an intersection, which accepts the records in it and
/// possibly a scalar type. If the subject's type is not a record, scalar or
/// intersection of these (or not yet known), nothing is checked here: type
/// association reports it.
///
/// Errors are reported ordered by position (the order of cases in the hash map
/// and of types in an intersection depends on addresses), so that the output
/// is reproducible.
pub fn checkSubject(
  self   : *@This(),
  subject: model.Type,
) std.mem.Allocator.Error!bool {
  const sp = subjectParts(&subject) orelse return true;
  const scalar = sp.scalar;
  const alloc = self.intpr.allocator();
  const sorted_records = try alloc.dupe(model.Type, sp.records);
  defer alloc.free(sorted_records);
  std.mem.sort(model.Type, sorted_records, {}, recordLess);
  const records: []const model.Type = sorted_records;
  const branches = try alloc.alloc(model.SpecType, self.match.cases.count());
  defer alloc.free(branches);
  {
    var keys = self.match.cases.keyIterator();
    var i: usize = 0;
    while (keys.next()) |key| : (i += 1) branches[i] = key.*;
  }
  std.mem.sort(model.SpecType, branches, {}, branchLess);

  var ok = true;
  // the branch that only has a scalar type, and the scalar type that any
  // branch has (there is at most one).
  var scalar_branch: ?model.SpecType = null;
  var branch_scalar: ?model.Type = null;
  for (branches) |branch| {
    const parts = branchParts(&branch.t);
    if (parts.scalar) |bs| branch_scalar = bs;
    if (parts.records.len == 0) {
      scalar_branch = branch;
      continue;
    }
    if (!isReachable(subject, branch.t)) {
      self.intpr.ctx.logger.UnreachableMatchBranch(&.{branch});
      ok = false;
    }
  }
  for (records) |r| {
    const rrec = &r.named.data.record;
    var covered = false;
    for (branches) |key| {
      for (branchParts(&key.t).records) |b| {
        if (rrec.isOrEmbeds(&b.named.data.record)) covered = true;
      }
    }
    if (!covered) {
      self.intpr.ctx.logger.UncoveredMatchType(&.{r.at(self.match.expr().pos)});
      ok = false;
    }
  }
  if (scalar) |s| {
    if (branch_scalar == null or !branch_scalar.?.eql(s)) {
      self.intpr.ctx.logger.UncoveredMatchType(&.{s.at(self.match.expr().pos)});
      ok = false;
    }
  }
  if (scalar_branch) |bs| {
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
