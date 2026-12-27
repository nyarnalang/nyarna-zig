const std = @import("std");

const nyarna = @import("../../nyarna.zig");

const Interpreter = nyarna.Interpreter;
const lib         = nyarna.lib;
const model       = nyarna.model;

/// the items of `include` or `exclude`.
const Filter = struct {
  /// names of parameters, and flags (starting with `.`).
  names: std.StringHashMapUnmanaged(void) = .empty,
  /// annotation record types.
  types: std.ArrayList(*const model.Type.Record) = .empty,
  /// annotation values.
  vals : std.ArrayList(*model.Value) = .empty,

  fn isEmpty(self: *const Filter) bool {
    return (
      self.names.count() == 0 and self.types.items.len == 0 and
      self.vals.items.len == 0
    );
  }

  fn matches(
    self: *const Filter,
    sig : *const model.Signature,
    i   : usize,
    loc : *const model.Value.Location,
  ) bool {
    if (self.names.contains(loc.name.content)) return true;
    const param = sig.parameters[i];
    const primary = if (sig.primary) |p| p == i else false;
    const flags = [_]struct{n: []const u8, set: bool}{
      .{.n = ".primary" , .set = primary},
      .{.n = ".implicit", .set = primary and sig.implicit},
      .{.n = ".sortable", .set = param.sortable},
      .{.n = ".varargs" , .set = param.capture == .varargs},
      .{.n = ".varmap"  , .set = if (sig.varmap) |v| v == i else false},
      .{.n = ".mut"     , .set = param.capture == .mut},
    };
    for (flags) |flag| {
      if (flag.set and self.names.contains(flag.n)) return true;
    }
    for (self.types.items) |t| {
      if (loc.annotations.find(t) != null) return true;
    }
    for (self.vals.items) |v| {
      if (loc.annotations.find(v.data.record.t)) |ann| {
        if (lib.system.valuesEqual(ann, v)) return true;
      }
    }
    return false;
  }

  fn addValue(
    self : *Filter,
    intpr: *Interpreter,
    val  : *model.Value,
  ) nyarna.Error!void {
    const alloc = intpr.allocator();
    switch (val.data) {
      .text   => |*txt| try self.names.put(alloc, txt.content, {}),
      .@"type" => |tv| switch (tv.t) {
        .named => |named| switch (named.data) {
          .record => |*rec| try self.types.append(alloc, rec),
          else => intpr.ctx.logger.AnnotationNotARecord(val.origin),
        },
        else => intpr.ctx.logger.AnnotationNotARecord(val.origin),
      },
      .record => try self.vals.append(alloc, val),
      .list   => |*lst| for (lst.content.items) |item| {
        try self.addValue(intpr, item);
      },
      .concat => |*con| for (con.content.items) |item| {
        try self.addValue(intpr, item);
      },
      .poison => {},
      else => intpr.ctx.logger.AnnotationNotARecord(val.origin),
    }
  }

  /// returns false if an item cannot be interpreted yet.
  fn collect(
    self : *Filter,
    intpr: *Interpreter,
    stage: Interpreter.Stage,
    args : *model.Node,
  ) nyarna.Error!bool {
    const alloc = intpr.allocator();
    const items = try intpr.node_gen.toVarargsItemList(args);
    for (items) |item| {
      if (
        !item.direct and item.node.data == .literal and
        item.node.data.literal.kind == .enum_literal
      ) {
        const name = item.node.data.literal.content;
        try self.names.put(
          alloc, try std.fmt.allocPrint(alloc, ".{s}", .{name}), {});
        continue;
      }
      const expr = (
        try intpr.tryInterpret(item.node, stage)
      ) orelse return false;
      try self.addValue(intpr, try intpr.ctx.evaluate(expr));
    }
    return true;
  }
};

/// interprets a `\params` node. Returns null if the callable or an item cannot
/// be interpreted yet.
pub fn paramsOf(
  intpr: *Interpreter,
  stage: Interpreter.Stage,
  node : *model.Node,
  pa   : *model.Node.Params,
) nyarna.Error!?*model.Expression {
  const pos = node.pos;
  const waiting = stage.kind == .intermediate;
  const expr = (
    try intpr.tryInterpret(pa.callable, stage)
  ) orelse {
    if (waiting) return null;
    intpr.ctx.logger.CannotResolveImmediately(pa.callable.pos);
    return try intpr.ctx.createValueExpr(try intpr.ctx.values.poison(pos));
  };
  const value = try intpr.ctx.evaluate(expr);
  const vt = try intpr.ctx.types().valueType(value);
  if (vt.isNamed(.poison)) {
    return try intpr.ctx.createValueExpr(try intpr.ctx.values.poison(pos));
  }
  if (!vt.isStruc(.callable)) {
    intpr.ctx.logger.HasNoParameters(&.{vt.at(pos)});
    return try intpr.ctx.createValueExpr(try intpr.ctx.values.poison(pos));
  }

  var included = Filter{};
  var excluded = Filter{};
  if (
    !(try included.collect(intpr, stage, pa.include)) or
    !(try excluded.collect(intpr, stage, pa.exclude))
  ) {
    if (waiting) return null;
    intpr.ctx.logger.CannotResolveImmediately(pos);
    return try intpr.ctx.createValueExpr(try intpr.ctx.values.poison(pos));
  }
  const sig = vt.structural.callable.sig;

  const t = (try intpr.ctx.types().list(intpr.ctx.types().location())).?;
  const list = try intpr.ctx.values.list(pos, &t.structural.list);
  for (vt.structural.callable.locations, 0..) |loc, i| {
    if (
      !included.isEmpty() and !included.matches(sig, i, &loc.data.location)
    ) continue;
    if (excluded.matches(sig, i, &loc.data.location)) continue;
    try list.content.append(intpr.ctx.global(), loc);
  }
  return try intpr.ctx.createValueExpr(list.value());
}

/// adds the annotations of an `\annotate` node. Returns null if the callable,
/// a name or a value cannot be interpreted yet, in which case nothing is
/// changed.
pub fn annotateOf(
  intpr: *Interpreter,
  stage: Interpreter.Stage,
  node : *model.Node,
  an   : *model.Node.Annotate,
) nyarna.Error!?*model.Expression {
  const pos = node.pos;
  const waiting = stage.kind == .intermediate;
  const poison = try intpr.ctx.createValueExpr(
    try intpr.ctx.values.poison(pos));
  const expr = (
    try intpr.tryInterpret(an.callable, stage)
  ) orelse {
    if (waiting) return null;
    intpr.ctx.logger.CannotResolveImmediately(an.callable.pos);
    return poison;
  };
  const value = try intpr.ctx.evaluate(expr);
  const vt = try intpr.ctx.types().valueType(value);
  if (vt.isNamed(.poison)) return poison;
  if (!vt.isStruc(.callable)) {
    intpr.ctx.logger.HasNoParameters(&.{vt.at(pos)});
    return poison;
  }
  const locations = vt.structural.callable.locations;
  // parameters that a record inherits cannot be annotated via the record.
  const first_own: usize = switch (value.data) {
    .@"type" => |tv| switch (tv.t) {
      .named => |named| switch (named.data) {
        .record => |*rec| rec.first_own,
        else    => 0,
      },
      else => 0,
    },
    else => 0,
  };
  const text_type = intpr.ctx.types().system.text;
  const Pending = struct {
    loc  : *model.Value.Location,
    given: []*model.Value,
  };
  var pending: std.ArrayList(Pending) = .empty;
  var eval = intpr.ctx.evaluator();
  for (an.annotations.data.varmap.content.items) |item| switch (item.key) {
    .direct => intpr.ctx.logger.AnnotateKeyNotText(item.value.pos),
    .node => |key| {
      const key_expr = (
        try intpr.associate(key, text_type.predef(), stage)
      ) orelse {
        if (waiting) return null;
        intpr.ctx.logger.CannotResolveImmediately(key.pos);
        continue;
      };
      const name = switch ((try intpr.ctx.evaluate(key_expr)).data) {
        .text   => |*txt| txt.content,
        .poison => continue,
        else    => {
          intpr.ctx.logger.AnnotateKeyNotText(key.pos);
          continue;
        },
      };
      // the argument is an `Ast` value that holds the node.
      const vnode = switch (item.value.data) {
        .expression => |ex| switch (ex.data) {
          .value => |val| switch (val.data) {
            .ast => |*ast| ast.root,
            else => item.value,
          },
          else => item.value,
        },
        else => item.value,
      };
      const vexpr = (
        try intpr.tryInterpret(vnode, stage)
      ) orelse {
        if (waiting) return null;
        intpr.ctx.logger.CannotResolveImmediately(vnode.pos);
        continue;
      };
      if (vexpr.containsNonStatic(intpr.ctx.logger)) continue;
      const target = for (locations, 0..) |loc, i| {
        if (std.mem.eql(u8, loc.data.location.name.content, name)) {
          break .{loc, i};
        }
      } else {
        intpr.ctx.logger.AnnotateNoParameters(key.pos);
        continue;
      };
      if (target[1] < first_own) {
        intpr.ctx.logger.AnnotateInheritedParameter(key.pos);
        continue;
      }
      var given: std.ArrayList(*model.Value) = .empty;
      try eval.collectAnnotations(
        &given, try intpr.ctx.evaluate(vexpr), vexpr.pos);
      try pending.append(intpr.allocator(), .{
        .loc = &target[0].data.location, .given = given.items,
      });
    },
  };
  for (pending.items) |p| try eval.storeAnnotations(p.loc, p.given);
  return try intpr.ctx.createValueExpr(try intpr.ctx.values.void(pos));
}

pub const Impl = lib.Provider.Wrapper(struct {
  //---------
  // keywords
  //---------

  pub fn params(
    intpr   : *Interpreter,
    pos     : model.Position,
    callable: *model.Node,
    include : *model.Node,
    exclude : *model.Node,
  ) nyarna.Error!*model.Node {
    return (
      try intpr.node_gen.paramsOf(pos, callable, include, exclude)
    ).node();
  }

  pub fn annotate(
    intpr      : *Interpreter,
    pos        : model.Position,
    callable   : *model.Node,
    annotations: *model.Node.Varmap,
  ) nyarna.Error!*model.Node {
    const node = (
      try intpr.node_gen.annotate(pos, callable, annotations.node())
    ).node();
    // the annotations are added right away if possible, since later code
    // depends on the order. Otherwise, the node waits.
    return if (
      try intpr.tryInterpret(node, .{.kind = .intermediate})
    ) |expr| try intpr.node_gen.expression(expr) else node;
  }

  pub fn annotation(
    intpr  : *Interpreter,
    pos    : model.Position,
    subject: *model.Node,
    name   : *model.Node,
    t      : *model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.annotationOf(pos, subject, name, t)).node();
  }

  pub fn typeOf(
    intpr: *Interpreter,
    pos  : model.Position,
    expr : *model.Node,
  ) nyarna.Error!*model.Node {
    // the expression is not evaluated. Keywords in it are, like everywhere
    // else, since the argument is not `fullast`.
    return (try intpr.node_gen.typeOf(pos, expr)).node();
  }

  pub fn access(
    intpr  : *Interpreter,
    pos    : model.Position,
    subject: *model.Node,
    name   : *model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.uAccess(pos, subject, name, 0)).node();
  }
});

pub const instance = Impl.init();
