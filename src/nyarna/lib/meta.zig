const std = @import("std");

const nyarna = @import("../../nyarna.zig");

const Interpreter = nyarna.Interpreter;
const lib         = nyarna.lib;
const model       = nyarna.model;

pub const Impl = lib.Provider.Wrapper(struct {
  //---------
  // keywords
  //---------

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

    fn collect(
      self : *Filter,
      intpr: *Interpreter,
      args : *model.Node,
    ) nyarna.Error!void {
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
          try intpr.tryInterpret(item.node, .{.kind = .keyword})
        ) orelse {
          intpr.ctx.logger.CannotResolveImmediately(item.node.pos);
          continue;
        };
        try self.addValue(intpr, try intpr.ctx.evaluate(expr));
      }
    }
  };

  pub fn params(
    intpr   : *Interpreter,
    pos     : model.Position,
    callable: *model.Node,
    include : *model.Node,
    exclude : *model.Node,
  ) nyarna.Error!*model.Node {

    const expr = (
      try intpr.tryInterpret(callable, .{.kind = .keyword})
    ) orelse return try intpr.node_gen.poison(pos);
    const value = try intpr.ctx.evaluate(expr);
    const vt = try intpr.ctx.types().valueType(value);
    if (vt.isNamed(.poison)) return intpr.node_gen.poison(pos);
    if (!vt.isStruc(.callable)) {
      intpr.ctx.logger.HasNoParameters(&.{vt.at(pos)});
      return try intpr.node_gen.poison(pos);
    }

    var included = Filter{};
    try included.collect(intpr, include);
    var excluded = Filter{};
    try excluded.collect(intpr, exclude);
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
    return try intpr.genValueNode(list.value());
  }

  pub fn annotate(
    intpr      : *Interpreter,
    pos        : model.Position,
    callable   : *model.Node,
    annotations: *model.Node.Varmap,
  ) nyarna.Error!*model.Node {
    const expr = (
      try intpr.tryInterpret(callable, .{.kind = .keyword})
    ) orelse return try intpr.node_gen.poison(pos);
    const value = try intpr.ctx.evaluate(expr);
    const vt = try intpr.ctx.types().valueType(value);
    if (vt.isNamed(.poison)) return intpr.node_gen.poison(pos);
    if (!vt.isStruc(.callable)) {
      intpr.ctx.logger.HasNoParameters(&.{vt.at(pos)});
      return try intpr.node_gen.poison(pos);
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
    var eval = intpr.ctx.evaluator();
    const text_type = intpr.ctx.types().system.text;
    for (annotations.content.items) |item| switch (item.key) {
      .direct => intpr.ctx.logger.AnnotateKeyNotText(item.value.pos),
      .node => |key| {
        const key_expr = (
          try intpr.associate(key, text_type.predef(), .{.kind = .keyword})
        ) orelse continue;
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
          try intpr.tryInterpret(vnode, .{.kind = .keyword})
        ) orelse continue;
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
        try eval.storeAnnotations(&target[0].data.location, given.items);
      },
    };
    return try intpr.node_gen.void(pos);
  }

  pub fn annotation(
    intpr  : *Interpreter,
    pos    : model.Position,
    subject: *model.Node,
    name   : *model.Node,
    t      : *model.Node,
  ) nyarna.Error!*model.Node {
    const expr = (
      try intpr.tryInterpret(subject, .{.kind = .keyword})
    ) orelse return try intpr.node_gen.poison(pos);
    const value = try intpr.ctx.evaluate(expr);
    const vt = try intpr.ctx.types().valueType(value);
    if (vt.isNamed(.poison)) return intpr.node_gen.poison(pos);
    if (!vt.isStruc(.callable)) {
      intpr.ctx.logger.HasNoParameters(&.{vt.at(pos)});
      return try intpr.node_gen.poison(pos);
    }
    const text_type = intpr.ctx.types().system.text;
    const name_expr = (
      try intpr.associate(name, text_type.predef(), .{.kind = .keyword})
    ) orelse return try intpr.node_gen.poison(pos);
    const pname = switch ((try intpr.ctx.evaluate(name_expr)).data) {
      .text => |*txt| txt.content,
      else  => return try intpr.node_gen.poison(pos),
    };
    const t_expr = (
      try intpr.associate(
        t, intpr.ctx.types().@"type"().predef(), .{.kind = .keyword})
    ) orelse {
      intpr.ctx.logger.CannotResolveImmediately(t.pos);
      return try intpr.node_gen.poison(pos);
    };
    const rec = switch ((try intpr.ctx.evaluate(t_expr)).data) {
      .@"type" => |tv| switch (tv.t) {
        .named => |named| switch (named.data) {
          .record => |*r| r,
          else => {
            intpr.ctx.logger.AnnotationNotARecord(t.pos);
            return try intpr.node_gen.poison(pos);
          },
        },
        else => {
          intpr.ctx.logger.AnnotationNotARecord(t.pos);
          return try intpr.node_gen.poison(pos);
        },
      },
      else => return try intpr.node_gen.poison(pos),
    };
    const loc = for (vt.structural.callable.locations) |loc| {
      if (std.mem.eql(u8, loc.data.location.name.content, pname)) break loc;
    } else {
      intpr.ctx.logger.AnnotateNoParameters(name.pos);
      return try intpr.node_gen.poison(pos);
    };
    const res_type = (try intpr.ctx.types().optional(rec.typedef())).?;
    const res = if (loc.data.location.annotations.find(rec)) |ann| blk: {
      ann.retain();
      break :blk ann;
    } else try intpr.ctx.values.void(pos);
    return try intpr.node_gen.expression(
      try intpr.ctx.createValueExprWithType(res, res_type));
  }

  pub fn typeOf(
    intpr: *Interpreter,
    pos  : model.Position,
    expr : *model.Node,
  ) nyarna.Error!*model.Node {
    // the expression is not evaluated. Keywords in it are, like everywhere
    // else, since the argument is not `fullast`.
    const t = (
      try intpr.probeType(expr, .{.kind = .keyword}, false)
    ) orelse {
      intpr.ctx.logger.CannotResolveImmediately(expr.pos);
      return try intpr.node_gen.poison(pos);
    };
    if (t.isNamed(.poison)) return try intpr.node_gen.poison(pos);
    // a literal is text as far as the user is concerned.
    const res = try intpr.ctx.types().withoutLiteral(t);
    return try intpr.genValueNode(
      (try intpr.ctx.values.@"type"(pos, res)).value());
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