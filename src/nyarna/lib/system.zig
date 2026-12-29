const std = @import("std");

const CycleResolution = @import("../Interpreter/CycleResolution.zig");
const DefCollector    = @import("../Interpreter/DefCollector.zig");
const Globals         = @import("../Globals.zig");
const nyarna          = @import("../../nyarna.zig");
const Resolver        = @import("../Interpreter/Resolver.zig");
const VarProcessor    = @import("../Interpreter/VarProcessor.zig");

const errors      = nyarna.errors;
const Interpreter = nyarna.Interpreter;
const lib         = nyarna.lib;
const model       = nyarna.model;

const addOverflow = @import("../helpers.zig").addOverflow;
const last        = @import("../helpers.zig").last;
const mulOverflow = @import("../helpers.zig").mulOverflow;
const stringOrder = @import("../helpers.zig").stringOrder;
const subOverflow = @import("../helpers.zig").subOverflow;

/// Native implementation of a type declared in the `types` block of a
/// prototype. Receives the prototype instance and returns the member type with
/// the declared name in that instance's namespace.
pub const MemberTypeImpl = *const fn(
  ctx: nyarna.Context,
  t  : model.Type,
) nyarna.Error!model.Type;

/// Implementations of the member types declared in the `types` blocks of the
/// prototypes in system.ny, named `"<Prototype>::<Name>"`.
/// Must contain only functions of type MemberTypeImpl.
/// Parameters can't be named `instance` since that would shadow the
/// declaration of the same name in this file.
pub const MemberTypes = struct {
  pub fn @"Dimension::Inverse"(
    ctx: nyarna.Context,
    t  : model.Type,
  ) nyarna.Error!model.Type {
    return (try ctx.types().inverseOf(&t.named.data.dimension)).typedef();
  }

  pub fn @"Dimension::Suffix"(
    ctx: nyarna.Context,
    t  : model.Type,
  ) nyarna.Error!model.Type {
    const dim = &t.named.data.dimension;
    if (dim.is_inverse) {
      // the enum is shared with the declared dimension. Retrieve it from
      // there so that it is named after the declared dimension's member type.
      const declared = (
        try ctx.types().instanceSymsOf(dim.inverse.?.typedef())
      ).?;
      const sym = (try declared.findType(ctx, "Suffix")).?;
      return switch (sym.data) {
        .@"type" => |st| st,
        else     => ctx.types().poison(),
      };
    }
    return (try ctx.types().suffixEnumOf(dim)).typedef();
  }
};

/// Looks up the implementation of a prototype's member type by its name
/// (`"<Prototype>::<Name>"`).
pub fn memberTypeImpl(name: []const u8) ?MemberTypeImpl {
  inline for (@typeInfo(MemberTypes).@"struct".decl_names) |decl| {
    if (std.mem.eql(u8, name, decl)) return @field(MemberTypes, decl);
  }
  return null;
}

/// the integer value of an argument of an integral Numeric type like Positive.
fn intArg(v: *const model.Value.NumScalar) i64 {
  return v.content.toInt().?;
}

fn naturalValue(
  eval : *nyarna.Evaluator,
  pos  : model.Position,
  value: usize,
) !*model.Value {
  return (try eval.ctx.intValue(
    pos, &eval.ctx.types().system.natural.named.data.numeric,
    @intCast(value))).value();
}

/// compares two values of the same dimension.
const Comparer = struct {
  order: std.math.Order,

  fn init(left: *model.Value, right: *model.Value) Comparer {
    return .{.order = left.data.num.content.order(right.data.num.content)};
  }

  fn compare(self: Comparer, op: std.math.CompareOperator) bool {
    return self.order.compare(op);
  }
};

/// the unit with the given suffix, which is a suffix of the dimension or of its
/// inverse (the dimension's Suffix enum contains both).
fn suffixUnit(
  dim   : *const model.Type.Dimension,
  suffix: []const u8,
) model.Num.Unit {
  for (dim.suffixes) |u| if (std.mem.eql(u8, u.suffix, suffix)) {
    return .{.factor = u.factor, .suffix = u.suffix, .inverse = false};
  };
  for (dim.inverseSuffixes()) |u| if (std.mem.eql(u8, u.suffix, suffix)) {
    return .{.factor = u.factor, .suffix = u.suffix, .inverse = true};
  };
  unreachable;
}

fn roundingPolicy(v: *const model.Value.Enum) model.RoundingPolicy {
  return std.meta.stringToEnum(
    model.RoundingPolicy, v.t.values.entries.items(.key)[v.index]).?;
}

/// describes the product calculated by scale, for error messages.
fn productRepr(
  eval   : *nyarna.Evaluator,
  base   : *model.Value.NumScalar,
  factors: *model.Value.List,
) ![]const u8 {
  var repr = try eval.ctx.global().print("{f}", .{base.formatter()});
  for (factors.content.items) |item| {
    repr = try eval.ctx.global().print(
      "{s} * {f}", .{repr, item.data.num.formatter()});
  }
  return repr;
}

fn boolArg(v: *const model.Value.Enum) bool {
  return v.index == 1;
}

pub fn createMatchCases(
  intpr: *Interpreter,
  cases  : *model.Node.Varmap,
) nyarna.Error![]model.Node.Match.Case {
  const map_type = (
    try intpr.ctx.types().hashMap(
      intpr.ctx.types().@"type"(), intpr.ctx.types().ast())
  ).?;
  var collected = try std.ArrayList(model.Node.Match.Case).initCapacity(
    intpr.allocator(), cases.content.items.len);
  for (cases.content.items) |case| switch (case.key) {
    .direct => {
      const res = try intpr.interpret(case.value);
      if (!res.expected_type.isNamed(.poison)) {
        intpr.ctx.logger.ExpectedExprOfTypeXGotY(&.{
          res.expected_type.at(res.pos),
          map_type.predef(),
        });
      }
    },
    .node => |node| {
      const ast = &case.value.data.expression.data.value.data.ast;
      const T = @FieldType(model.Node.Match.Case, "variable");
      lib.reportCaptures(intpr, ast, 1);
      const variable: T =
        if (ast.capture.len == 0) .none else T{.def = ast.capture[0]};
      try collected.append(intpr.allocator(), .{
        .t        = node,
        .content  = ast,
        .variable = variable,
      });
    },
  };
  return collected.items;
}

pub fn createRenderers(
  intpr    : *Interpreter,
  renderers: *model.Node.Varmap,
) nyarna.Error![]model.Node.Highlighter.Renderer {
  const map_type = (
    try intpr.ctx.types().hashMap(
      intpr.ctx.types().literal(), intpr.ctx.types().ast())
  ).?;
  var collected =
    try std.ArrayList(model.Node.Highlighter.Renderer).initCapacity(
      intpr.allocator(), renderers.content.items.len);
  for (renderers.content.items) |renderer| switch (renderer.key) {
    .direct => {
      const res = try intpr.interpret(renderer.value);
      if (!res.expected_type.isNamed(.poison)) {
        intpr.ctx.logger.ExpectedExprOfTypeXGotY(&.{
          res.expected_type.at(res.pos), map_type.predef()});
      }
    },
    .node => |node| {
      const name_lit = switch (node.data) {
        .literal => |*l| l,
        else => blk: {
          const name_expr = (
            try intpr.associate(
              node, intpr.ctx.types().literal().predef(), .{.kind = .keyword})
          ) orelse {
            node.data = .poison;
            continue;
          };
          const name_val = try intpr.ctx.evaluate(name_expr);
          switch (name_val.data) {
            .text   => |txt| break :blk try intpr.node_gen.literal(
              node.pos, .text, txt.content),
            .poison => continue,
            else    => unreachable,
          }
        }
      };

      const ast = &renderer.value.data.expression.data.value.data.ast;
      lib.reportCaptures(intpr, ast, 1);
      const variable = if (ast.capture.len == 0) null else ast.capture[0];
      try collected.append(intpr.allocator(), .{
        .name = name_lit, .content = ast.root, .variable = variable,
      });
    },
  };
  return collected.items;
}

/// structural equality of two values of the same type.
pub fn valuesEqual(a: *model.Value, b: *model.Value) bool {
  if (a == b) return true;
  return switch (a.data) {
    .text => |*t| b.data == .text and
      std.mem.eql(u8, t.content, b.data.text.content),
    .num => |*n| b.data == .num and n.dim == b.data.num.dim and
      n.content.order(b.data.num.content) == .eq,
    .@"enum" => |*e| b.data == .@"enum" and e.t == b.data.@"enum".t and
      e.index == b.data.@"enum".index,
    .@"type" => |*t| b.data == .@"type" and
      model.Type.eql(t.t, b.data.@"type".t),
    .void => b.data == .void,
    .concat => |*c| b.data == .concat and
      sliceEqual(c.content.items, b.data.concat.content.items),
    .list => |*l| b.data == .list and
      sliceEqual(l.content.items, b.data.list.content.items),
    .seq => |*sq| blk: {
      if (b.data != .seq) break :blk false;
      const other = b.data.seq.content.items;
      if (sq.content.items.len != other.len) break :blk false;
      for (sq.content.items, other) |x, y| {
        if (x.lf_after != y.lf_after or !valuesEqual(x.content, y.content)) {
          break :blk false;
        }
      }
      break :blk true;
    },
    .record => |*r| b.data == .record and r.t == b.data.record.t and
      sliceEqual(r.fields, b.data.record.fields),
    .hashmap => |*h| blk: {
      if (b.data != .hashmap) break :blk false;
      const other = &b.data.hashmap.items;
      if (h.items.count() != other.count()) break :blk false;
      var it = h.items.iterator();
      while (it.next()) |entry| {
        const found = other.get(entry.key_ptr.*) orelse break :blk false;
        if (!valuesEqual(entry.value_ptr.*, found)) break :blk false;
      }
      break :blk true;
    },
    else => false,
  };
}

fn sliceEqual(a: []const *model.Value, b: []const *model.Value) bool {
  if (a.len != b.len) return false;
  for (a, b) |x, y| if (!valuesEqual(x, y)) return false;
  return true;
}

/// generates the content of an `\unroll` whose input has been interpreted.
pub fn unrollWith(
  intpr     : *Interpreter,
  pos       : model.Position,
  call_level: u16,
  expr      : *model.Expression,
  collector : ?*model.Node,
  body      : *model.Value.Ast,
) nyarna.Error!*model.Node {
  if (
    !switch (expr.expected_type) {
      .structural => |strct| switch (strct.*) {
        .concat, .list, .optional, .sequence => true,
        else => false,
      },
      .named => false,
    }
  ) {
    // poison is an error that has been reported already.
    if (!expr.expected_type.isNamed(.poison)) {
      intpr.ctx.logger.NotIterable(&.{expr.expected_type.at(expr.pos)});
    }
    return try intpr.node_gen.poison(pos);
  }
  var value = try intpr.ctx.evaluate(expr);
  var generated: std.ArrayList(*model.Node) = .empty;
  try generated.ensureTotalCapacityPrecise(intpr.allocator(),
    switch (value.data) {
    .concat   => |*con| con.content.items.len,
    .list     => |*lst| lst.content.items.len,
    .seq      => |*seq| seq.content.items.len,
    .poison   => return try intpr.node_gen.poison(pos),
    // next two can occur when input has been optional
    .void     => 0,
    else      => 1,
  });

  // the body is a template and the captures are its parameters: references
  // to them become `MacroArg` nodes when the template is resolved, which
  // happens once. Each iteration replaces them with the item, the result is
  // interpreted on its own, so it needs frames of its own.
  const num_captures = @min(body.capture.len, 2);
  const mark = try intpr.markSyms();
  defer intpr.resetSyms(mark);
  var registered = true;
  for (body.capture[0..num_captures], 0..) |cap, index| {
    const container =
      try intpr.ctx.global().create(model.VariableContainer);
    container.* = .{.num_values = 0};
    const sym = try intpr.ctx.global().create(model.Symbol);
    sym.* = .{
      .defined_at = cap.pos,
      .name       = cap.name,
      .data       = .{.variable = .{
        // nothing about the item is known before it replaces the reference.
        .spec        = intpr.ctx.types().every().at(cap.pos),
        .container   = container,
        .offset      = 0,
        .kind        = .given,
        .macro_param = @intCast(index),
      }},
      // the references are in the body, which is stamped like the call.
      .level = call_level,
    };
    if (!try intpr.namespace(cap.ns).tryRegister(intpr, sym)) {
      registered = false;
    }
  }
  // the error has been logged.
  if (!registered) return try intpr.node_gen.poison(pos);

  const template = try intpr.node_gen.copy(body.root);
  try Resolver.init(intpr, .{.kind = .intermediate}).resolve(template);

  var copier = intpr.node_gen;
  copier.fresh_frames = true;
  copier.level = call_level + 1;
  var items: [2]*model.Node = undefined;
  var item_values: [2]*model.Value = undefined;
  const names = try intpr.ctx.global().alloc([]const u8, num_captures);
  for (names, body.capture[0..num_captures]) |*name, cap| name.* = cap.name;

  var iter = model.Iterator.init(&value);
  var i: i64 = 0; while (iter.next()) |val| : (i += 1) {
    if (num_captures > 0) {
      items[0] = try intpr.genValueNode(val);
      item_values[0] = val;
    }
    if (num_captures > 1) {
      const int_val = try intpr.ctx.intValue(value.origin,
        &intpr.ctx.types().system.integer.named.data.numeric, i);
      items[1] = try intpr.genValueNode(int_val.value());
      item_values[1] = int_val.value();
    }
    var subst = model.NodeGenerator.Substitution{
      .nodes = items[0..num_captures],
    };
    copier.substitution = &subst;
    // the content is interpreted later, not by this keyword. The node makes
    // the iteration appear in the call chain of errors in the content.
    generated.appendAssumeCapacity((try intpr.node_gen.unrolled(
      pos, try copier.copy(template), names,
      try intpr.ctx.global().dupe(*model.Value, item_values[0..num_captures]),
    )).node());
  }

  if (collector) |cnode| {
    const cexpr = try intpr.interpret(cnode);
    const cvalue = try intpr.ctx.evaluate(cexpr);
    switch (cvalue.data) {
      .poison    => return intpr.node_gen.poison(pos),
      .prototype => |pv| switch (pv.pt) {
        .concat =>
          return (try intpr.node_gen.concat(pos, generated.items)).node(),
        .list, .sequence =>
          std.debug.panic("unrolling into non-concat not implemented", .{}),
        else => {},
      },
      else => {},
    }
    intpr.ctx.logger.InvalidCollector(expr.pos);
    return intpr.node_gen.poison(pos);
  } else return (try intpr.node_gen.concat(pos, generated.items)).node();
}

/// the annotations of a location as static list of record values.
pub fn locationAnnotationsOf(
  intpr: *Interpreter,
  stage: Interpreter.Stage,
  node : *model.Node,
  la   : *model.Node.LocationAnnotations,
) nyarna.Error!?*model.Expression {
  const pos = node.pos;
  const poison = try intpr.ctx.createValueExpr(
    try intpr.ctx.values.poison(pos));
  const expr = (
    try intpr.associate(
      la.location, intpr.ctx.types().location().predef(), stage)
  ) orelse {
    if (stage.kind == .intermediate) return null;
    intpr.ctx.logger.CannotResolveImmediately(la.location.pos);
    return poison;
  };
  if (expr.containsNonStatic(intpr.ctx.logger)) return poison;
  const value = try intpr.ctx.evaluate(expr);
  const loc = switch (value.data) {
    .location => |*l| l,
    else      => return poison,
  };
  const items = loc.annotations.items.items;
  // the list's inner type is the common type of the annotations.
  var inner = intpr.ctx.types().system.text;
  for (items, 0..) |item, i| {
    const it = item.data.record.t.typedef();
    inner = if (i == 0) it else try intpr.ctx.types().sup(inner, it);
  }
  const t = (try intpr.ctx.types().list(inner)).?;
  const list = try intpr.ctx.values.list(pos, &t.structural.list);
  for (items) |item| {
    item.retain();
    try list.content.append(intpr.ctx.global(), item);
  }
  return try intpr.ctx.createValueExpr(list.value());
}

pub const Impl = lib.Provider.Wrapper(struct {
  //---------
  // keywords
  //---------

  pub fn backend(
    intpr: *Interpreter,
    pos  : model.Position,
    vars : ?*model.Node,
    funcs: ?*model.Node,
    body : ?*model.Value.Ast,
  ) nyarna.Error!*model.Node {
    const func_defs: []*model.Node.Definition = if (funcs) |items| blk: {
      var collector = DefCollector{.dt = intpr.ctx.types().definition()};
      try collector.collect(items, intpr);
      try collector.allocate(intpr.allocator());
      try collector.append(items, intpr, false, intpr.node_gen);
      break :blk collector.finish();
    } else &.{};

    return (try intpr.node_gen.backend(pos, vars, func_defs, body)).node();
  }

  pub fn block(
    intpr  : *Interpreter,
    pos    : model.Position,
    content: *model.Node,
  ) nyarna.Error!*model.Node {
    _ = intpr; _ = pos;
    return content;
  }

  pub fn verse(
    intpr  : *Interpreter,
    pos    : model.Position,
    content: *model.Node,
  ) nyarna.Error!*model.Node {
    _ = intpr; _ = pos;
    return content;
  }

  pub fn builtin(
    intpr  : *Interpreter,
    pos    : model.Position,
    returns: *model.Node,
    params : ?*model.Node,
  ) nyarna.Error!*model.Node {
    const pnode = params orelse try intpr.node_gen.void(pos);
    return (try intpr.node_gen.builtinGen(
      pos, pnode, .{.node = returns})).node();
  }

  pub fn declare(
    intpr    : *Interpreter,
    pos      : model.Position,
    ns       : u15,
    parent   : ?model.Type,
    public   : ?*model.Node,
    private  : ?*model.Node,
    relations: ?*model.Node,
  ) nyarna.Error!*model.Node {
    var collector = DefCollector{.dt = intpr.ctx.types().definition()};
    for ([_]?*model.Node{public, private}) |item| {
      if (item) |node| try collector.collect(node, intpr);
    }
    try collector.allocate(intpr.allocator());

    if (public)  |pnode| {
      try collector.append(pnode, intpr, true, intpr.node_gen);
    }
    if (private) |pnode| {
      try collector.append(pnode, intpr, false, intpr.node_gen);
    }
    // the relations block always yields a relations node.
    const rnode = if (relations) |r| (
      if (r.data == .relations) r else null
    ) else null;
    var res = try CycleResolution.create(
      intpr, collector.finish(), ns, parent, rnode);
    try res.execute();
    return intpr.node_gen.@"void"(pos);
  }

  pub fn add(
    intpr   : *Interpreter,
    pos     : model.Position,
    summands: *model.Node,
  ) nyarna.Error!*model.Node {
    const items = try intpr.node_gen.toVarargsItemList(summands);
    const operands = try intpr.allocator().alloc(*model.Node, items.len);
    for (items, 0..) |item, i| operands[i] = item.node;
    return (
      try intpr.node_gen.intrinsicOp(pos, .add, operands, null, null)
    ).node();
  }

  pub fn sub(
    intpr     : *Interpreter,
    pos       : model.Position,
    minuend   : *model.Node,
    subtrahend: *model.Node,
  ) nyarna.Error!*model.Node {
    const operands = try intpr.allocator().dupe(
      *model.Node, &.{minuend, subtrahend});
    return (
      try intpr.node_gen.intrinsicOp(pos, .sub, operands, null, null)
    ).node();
  }

  fn comparison(
    intpr: *Interpreter,
    pos  : model.Position,
    kind : model.Node.IntrinsicOp.Kind,
    left : *model.Node,
    right: *model.Node,
  ) nyarna.Error!*model.Node {
    const operands = try intpr.allocator().dupe(*model.Node, &.{left, right});
    return (
      try intpr.node_gen.intrinsicOp(pos, kind, operands, null, null)
    ).node();
  }

  pub fn eq(
    intpr: *Interpreter, pos: model.Position, left: *model.Node,
    right: *model.Node,
  ) nyarna.Error!*model.Node {
    return comparison(intpr, pos, .eq, left, right);
  }

  pub fn neq(
    intpr: *Interpreter, pos: model.Position, left: *model.Node,
    right: *model.Node,
  ) nyarna.Error!*model.Node {
    return comparison(intpr, pos, .neq, left, right);
  }

  pub fn lt(
    intpr: *Interpreter, pos: model.Position, left: *model.Node,
    right: *model.Node,
  ) nyarna.Error!*model.Node {
    return comparison(intpr, pos, .lt, left, right);
  }

  pub fn gt(
    intpr: *Interpreter, pos: model.Position, left: *model.Node,
    right: *model.Node,
  ) nyarna.Error!*model.Node {
    return comparison(intpr, pos, .gt, left, right);
  }

  pub fn lte(
    intpr: *Interpreter, pos: model.Position, left: *model.Node,
    right: *model.Node,
  ) nyarna.Error!*model.Node {
    return comparison(intpr, pos, .lte, left, right);
  }

  pub fn gte(
    intpr: *Interpreter, pos: model.Position, left: *model.Node,
    right: *model.Node,
  ) nyarna.Error!*model.Node {
    return comparison(intpr, pos, .gte, left, right);
  }

  pub fn listOf(
    intpr: *Interpreter,
    pos  : model.Position,
    items: *model.Node,
  ) nyarna.Error!*model.Node {
    const list = try intpr.node_gen.toVarargsItemList(items);
    const nodes = try intpr.allocator().alloc(*model.Node, list.len);
    for (list, 0..) |item, i| nodes[i] = item.node;
    return (try intpr.node_gen.listLiteral(pos, nodes)).node();
  }

  pub fn mapOf(
    intpr: *Interpreter,
    pos  : model.Position,
    items: *model.Node.Varmap,
  ) nyarna.Error!*model.Node {
    const map_type = (
      try intpr.ctx.types().hashMap(
        intpr.ctx.types().ast(), intpr.ctx.types().ast())
    ).?;
    var keys: std.ArrayList(*model.Node) = .empty;
    var values: std.ArrayList(*model.Node) = .empty;
    for (items.content.items) |item| switch (item.key) {
      .direct => {
        // a whole map cannot be given: the items must be known as nodes.
        const res = try intpr.interpret(item.value);
        if (!res.expected_type.isNamed(.poison)) {
          intpr.ctx.logger.ExpectedExprOfTypeXGotY(&.{
            res.expected_type.at(res.pos), map_type.predef()});
        }
      },
      .node => |key| {
        try keys.append(intpr.allocator(), key);
        // the argument is an `Ast` value that holds the node.
        const value = switch (item.value.data) {
          .expression => |expr| switch (expr.data) {
            .value => |val| switch (val.data) {
              .ast => |*ast| ast.root,
              else => try intpr.node_gen.poison(item.value.pos),
            },
            else => try intpr.node_gen.poison(item.value.pos),
          },
          else => item.value,
        };
        try values.append(intpr.allocator(), value);
      },
    };
    return (
      try intpr.node_gen.mapLiteral(pos, keys.items, values.items)
    ).node();
  }

  pub fn mult(
    intpr   : *Interpreter,
    pos     : model.Position,
    factors : *model.Node,
    exp     : ?*model.Node,
    rounding: ?*model.Node,
  ) nyarna.Error!*model.Node {
    const items = try intpr.node_gen.toVarargsItemList(factors);
    const operands = try intpr.allocator().alloc(*model.Node, items.len);
    for (items, 0..) |item, i| operands[i] = item.node;
    return (
      try intpr.node_gen.intrinsicOp(pos, .mult, operands, exp, rounding)
    ).node();
  }

  pub fn div(
    intpr      : *Interpreter,
    pos        : model.Position,
    numerator  : *model.Node,
    denominator: *model.Node,
    exp        : ?*model.Node,
    rounding   : ?*model.Node,
  ) nyarna.Error!*model.Node {
    const operands = try intpr.allocator().dupe(
      *model.Node, &.{numerator, denominator});
    return (
      try intpr.node_gen.intrinsicOp(pos, .div, operands, exp, rounding)
    ).node();
  }

  pub fn @"for"(
    intpr    : *Interpreter,
    pos      : model.Position,
    input    : *model.Node,
    collector: ?*model.Node,
    body     : *model.Value.Ast,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.@"for"(
      pos, input, collector, body.root, body.capture, body.container.?)).node();
  }

  pub fn fragment(
    intpr  : *Interpreter,
    pos    : model.Position,
    root   : *model.Node,
    options: ?*model.Node,
    params : ?*model.Node,
  ) nyarna.Error!*model.Node {
    switch (intpr.specified_content) {
      .library => |lpos|
        intpr.ctx.logger.MultipleModuleKinds("library", pos, lpos),
      .standalone => |*s|
        intpr.ctx.logger.MultipleModuleKinds("standalone", pos, s.pos),
      .fragment => |*f|
        intpr.ctx.logger.MultipleModuleKinds("fragment", pos, f.pos),
      .unspecified => {
        if (options) |input| {
          var list: std.ArrayList(model.locations.Ref) = .empty;
          try intpr.collectLocations(input, &list);
          var registrar = intpr.loader.registerOptions();
          _ = try
            intpr.processLocations(&list.items, .{.kind = .final}, &registrar);
          try registrar.finalize(0);
        }
        return (
          try intpr.node_gen.rootDef(pos, .fragment, root, params)
        ).node();
      }
    }
    return try intpr.node_gen.poison(pos);
  }

  pub fn func(
    intpr    : *Interpreter,
    pos      : model.Position,
    ns       : u15,
    @"return": ?*model.Node,
    params   : ?*model.Node,
    body     : *model.Value.Ast,
  ) nyarna.Error!*model.Node {
    lib.reportCaptures(intpr, body, 0);
    const pnode = params orelse try intpr.node_gen.void(pos);
    // type system ensures body.container isn't null here
    return (
      try intpr.node_gen.funcgen(
        pos, @"return", pnode, ns, body.root, body.container.?)
    ).node();
  }

  pub fn macro(
    intpr : *Interpreter,
    pos   : model.Position,
    ns    : u15,
    params: ?*model.Node,
    body  : *model.Node,
  ) nyarna.Error!*model.Node {
    const pnode = params orelse try intpr.node_gen.void(pos);
    // macros have no stack frame, but their parameters need a container.
    const container =
      try intpr.ctx.global().create(model.VariableContainer);
    container.* = .{.num_values = 0};
    const fgen = try intpr.node_gen.funcgen(
      pos, null, pnode, ns, body, container);
    fgen.is_macro    = true;
    // macros are keywords, which return an Ast.
    fgen.cur_returns = intpr.ctx.types().ast();
    return fgen.node();
  }

  pub fn highlighter(
    intpr     : *Interpreter,
    pos       : model.Position,
    syntax    : *model.Node,
    renderers : *model.Node.Varmap,
  ) nyarna.Error!*model.Node {
    const rlist = try createRenderers(intpr, renderers);
    return (try intpr.node_gen.highlighter(pos, syntax, rlist)).node();
  }

  pub fn @"if"(
    intpr    : *Interpreter,
    pos      : model.Position,
    condition: *model.Node,
    then     : *model.Value.Ast,
    @"else"  : ?*model.Node,
  ) nyarna.Error!*model.Node {
    const depends =
      model.Node.containsArgument(condition, intpr.call_level);
    const ret = try intpr.allocator().create(model.Node);
    ret.* = .{
      .pos = pos,
      .data = .{.@"if" = .{
        .condition = condition,
        .then      = then,
        .@"else"   = @"else",
        .depends_on_arg = depends,
      }},
    };
    return ret;
  }

  pub fn when(
    intpr    : *Interpreter,
    pos      : model.Position,
    condition: *model.Node,
    then     : *model.Value.Ast,
    @"else"  : ?*model.Value.Ast,
  ) nyarna.Error!*model.Node {
    lib.reportCaptures(intpr, then, 1);
    if (@"else") |en| lib.reportCaptures(intpr, en, 0);
    const node = (
      try intpr.node_gen.when(pos, condition, then, @"else")
    ).node();
    // the branch is selected right away if possible. Otherwise, the node waits,
    // e.g. in a template whose condition depends on a parameter.
    return switch (try intpr.decideWhen(node, .{.kind = .intermediate})) {
      .decided, .waiting => node,
      .poison  => try intpr.node_gen.poison(pos),
    };
  }

  pub fn import(
    intpr  : *Interpreter,
    pos    : model.Position,
    ns     : u15,
    locator: *model.Node,
  ) nyarna.Error!*model.Node {
    const expr = (
      try intpr.associate(locator, intpr.ctx.types().text().predef(),
        .{.kind = .keyword})
    ) orelse return try intpr.node_gen.poison(pos);
    const value = try intpr.ctx.evaluate(expr);
    if (value.data == .poison) return try intpr.node_gen.poison(pos);
    const parsed = model.Locator.parse(value.data.text.content) catch {
      intpr.ctx.logger.InvalidLocator(locator.pos);
      return try intpr.node_gen.poison(pos);
    };
    if (try intpr.loader.searchModule(locator.pos, parsed)) |index| {
      return (try intpr.node_gen.import(pos, ns, index)).node();
    } else {
      return try intpr.node_gen.poison(pos);
    }
  }

  pub fn keyword(
    intpr : *Interpreter,
    pos   : model.Position,
    params: ?*model.Node,
  ) nyarna.Error!*model.Node {
    const pnode = params orelse try intpr.node_gen.void(pos);
    const ast_val =
      (try intpr.ctx.values.@"type"(pos, intpr.ctx.types().ast())).value();
    return (try intpr.node_gen.builtinGen(
      pos, pnode, .{.expr = try intpr.ctx.createValueExpr(ast_val)})).node();
  }

  pub fn library(
    intpr  : *Interpreter,
    pos    : model.Position,
    options: ?*model.Node,
  ) nyarna.Error!*model.Node {
    switch (intpr.specified_content) {
      .library => |lpos|
        intpr.ctx.logger.MultipleModuleKinds("library", pos, lpos),
      .standalone => |*s|
        intpr.ctx.logger.MultipleModuleKinds("standalone", pos, s.pos),
      .fragment => |*f|
        intpr.ctx.logger.MultipleModuleKinds("fragment", pos, f.pos),
      .unspecified => {
        if (options) |input| {
          var list: std.ArrayList(model.locations.Ref) = .empty;
          try intpr.collectLocations(input, &list);
          var registrar = intpr.loader.registerOptions();
          _ = try
            intpr.processLocations(&list.items, .{.kind = .final}, &registrar);
          try registrar.finalize(0);
        }
        return (
          try intpr.node_gen.rootDef(pos, .library, undefined, undefined)
        ).node();
      }
    }
    return try intpr.node_gen.poison(pos);
  }

  pub fn map(
    intpr    : *Interpreter,
    pos      : model.Position,
    input    : *model.Node,
    proc_func: ?*model.Node,
    collector: ?*model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.map(pos, input, proc_func, collector)).node();
  }

  pub fn match(
    intpr  : *Interpreter,
    pos    : model.Position,
    subject: *model.Node,
    generic: ?*model.Value.Ast,
    cases  : *model.Node.Varmap,
  ) nyarna.Error!*model.Node {
    const call_level = intpr.call_level;
    if (generic) |gen| lib.reportCaptures(intpr, gen, 1);
    const content = try createMatchCases(intpr, cases);
    const ret = try intpr.node_gen.match(pos, subject, content, generic);
    // a subject that depends on a parameter of the template that contains the
    // call, or of one that contains that template, is typed statically for
    // every application of the template, so branches for other types are dead.
    ret.allow_dead_branches = model.Node.containsArgument(subject, call_level);
    return ret.node();
  }

  pub fn matcher(
    intpr  : *Interpreter,
    pos    : model.Position,
    input  : ?*model.Node,
    generic: ?*model.Value.Ast,
    cases  : *model.Node.Varmap,
  ) nyarna.Error!*model.Node {
    const container = try intpr.ctx.global().create(model.VariableContainer);
    container.num_values = 1;
    const sym = try intpr.ctx.global().create(model.Symbol);
    sym.* = .{
      .defined_at = pos,
      .name       = "value",
      .data = .{.variable = .{
        // only set during interpretation.
        .spec      = undefined,
        .container = container,
        .offset    = 0,
        .kind      = .given,
      }},
    };
    const subject = try intpr.node_gen.rsymref(pos, .{
      .ns       = 0,
      .sym      = sym,
      .name_pos = pos,
    });

    const content = try match(intpr, pos, subject.node(), generic, cases);

    return (try intpr.node_gen.matcher(
      pos, &content.data.match, input, container, &sym.data.variable)).node();
  }

  pub fn standalone(
    intpr  : *Interpreter,
    pos    : model.Position,
    options: ?*model.Node,
    params : ?*model.Node,
    schema : ?*model.Node,
  ) nyarna.Error!*model.Node {
    switch (intpr.specified_content) {
      .library => |lpos|
        intpr.ctx.logger.MultipleModuleKinds("library", pos, lpos),
      .standalone => |*s|
        intpr.ctx.logger.MultipleModuleKinds("standalone", pos, s.pos),
      .fragment => |*f|
        intpr.ctx.logger.MultipleModuleKinds("fragment", pos, f.pos),
      .unspecified => {
        if (options) |input| {
          if (try intpr.locationsCanGenVars(input, .{.kind = .keyword})) {
            var list: std.ArrayList(model.locations.Ref) = .empty;
            try intpr.collectLocations(input, &list);
            var registrar = intpr.loader.registerOptions();
            _ = try intpr.processLocations(
              &list.items, .{.kind = .final}, &registrar);
            try registrar.finalize(0);
          }
        }
        return (
          try intpr.node_gen.rootDef(pos, .standalone, schema, params)
        ).node();
      }
    }
    return try intpr.node_gen.poison(pos);
  }

  pub fn unroll(
    intpr    : *Interpreter,
    pos      : model.Position,
    input    : *model.Node,
    collector: ?*model.Node,
    body     : *model.Value.Ast,
  ) nyarna.Error!*model.Node {
    lib.reportCaptures(intpr, body, 2);
    // if the input cannot be interpreted yet, e.g. since it depends on the
    // parameter of a macro and the keyword is executed while the macro is
    // defined (in verse content), the keyword waits.
    const expr = (
      try intpr.tryInterpret(input, .{.kind = .intermediate})
    ) orelse return (
      try intpr.node_gen.unroll(pos, input, collector, body)
    ).node();
    return try unrollWith(intpr, pos, intpr.call_level, expr, collector, body);
  }

  pub fn @"var"(
    intpr: *Interpreter,
    pos  : model.Position,
    ns   : u15,
    defs : *model.Node,
  ) nyarna.Error!*model.Node {
    // inside of a frame, the construct that owns it establishes the variables,
    // since it must lay out all variables of the frame.
    if (intpr.var_containers.items.len > 1 or intpr.defer_vars > 0) {
      last(intpr.var_containers.items).container.has_decls = true;
      // a variable that is declared in the scope of a macro call belongs to
      // the call, but it is established when the frame is resolved.
      const level = intpr.symbolLevel(intpr.call_level);
      return (try intpr.node_gen.varDecl(
        pos, defs, ns, if (level != intpr.call_level) level else null)).node();
    }
    return try (try VarProcessor.init(intpr, ns, pos)).node(defs);
  }

  //---------------------
  // prototype functions
  //---------------------

  pub fn @"Textual::len"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    self: *model.Value.TextScalar,
  ) nyarna.Error!*model.Value {
    return try naturalValue(eval, pos, self.content.len);
  }

  pub fn @"Textual::eq"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TextScalar,
    other: *model.Value.TextScalar,
  ) nyarna.Error!*model.Value {
    const index =
      if (std.mem.eql(u8, self.content, other.content)) @as(usize, 1) else 0;
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum", index)
    ).value();
  }

  pub fn @"Textual::neq"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TextScalar,
    other: *model.Value.TextScalar,
  ) nyarna.Error!*model.Value {
    const index =
      if (std.mem.eql(u8, self.content, other.content)) @as(usize, 0) else 1;
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum", index)
    ).value();
  }

  pub fn @"Textual::slice"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TextScalar,
    start: ?*model.Value.NumScalar,
    end  : ?*model.Value.NumScalar,
  ) nyarna.Error!*model.Value {
    const from: usize =
      if (start) |num| @as(usize, @intCast(intArg(num) - 1)) else 0;
    const to: usize =
      if (end) |num| @intCast(intArg(num) - 1) else self.content.len;
    if (from > to) {
      const msg = try eval.ctx.global().print(
        "invalid slice: {}..{}", .{from + 1, to + 1});
      eval.ctx.logger.IndexError(pos, msg);
      return try eval.ctx.values.poison(pos);
    } else if (to > self.content.len) {
      const msg = try eval.ctx.global().print(
        "index out of range: {}", .{to + 1});
      eval.ctx.logger.IndexError(pos, msg);
      return try eval.ctx.values.poison(pos);
    }
    return (
      try eval.ctx.values.textScalar(pos, self.t, self.content[from..to])
    ).value();
  }

  pub fn @"Textual::replace"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    self: *model.Value.TextScalar,
    old : *model.Value.List,
    new : *model.Value.List,
  ) nyarna.Error!*model.Value {
    const alloc = eval.ctx.global();
    if (old.content.items.len != new.content.items.len) {
      const msg = try alloc.print(
        "mismatched list lengths: old({}), new({})",
        .{old.content.items.len, new.content.items.len}
      );
      eval.ctx.logger.MismatchedListLengths(pos, msg);
      return try eval.ctx.values.poison(pos);
    }
    var expected_content_mult: usize = 1;
    for (old.content.items, new.content.items) |old_item, new_item| {
      if (old_item.data.text.content.len == 0) {
        eval.ctx.logger.InvalidEmptyArg(
          old_item.origin, "invalid empty value in old"
        );
        return try eval.ctx.values.poison(pos);
      }
      if (old_item.data.text.content.len < new_item.data.text.content.len) {
        expected_content_mult = 2;
      }
    }
    var res: std.ArrayList(u8) = .empty;
    errdefer res.deinit(alloc);
    try res.ensureTotalCapacity(
      alloc, self.content.len * expected_content_mult
    );
    var i: usize = 0;
    var last_match: usize = 0;
    outer: while (i < self.content.len) {
      for (old.content.items, new.content.items) |old_item, new_item| {
        const old_content = old_item.data.text.content;
        const new_content = new_item.data.text.content;
        if (std.mem.startsWith(u8, self.content[i..], old_content)) {
          try res.appendSlice(alloc, self.content[last_match..i]);
          try res.appendSlice(alloc, new_content);
          i += old_content.len;
          last_match = i;
          continue :outer;
        }
      }
      i += 1;
    }
    try res.appendSlice(alloc, self.content[last_match..]);
    return (try eval.ctx.values.textScalar(
      pos, self.t, try res.toOwnedSlice(alloc)
    )).value();
  }

  // the following functions are available on Dimension and Numeric types.
  // eval.target_type is the type the function is called on, which is the
  // result type. Arguments are values of the dimension.

  pub fn @"Dimension::add"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    list: *model.Value.List,
  ) nyarna.Error!*model.Value {
    var res: ?model.Num.Result = .{.num = .fromInt(0), .inexact = false};
    for (list.content.items) |item| {
      const cur = res orelse break;
      res = if (cur.num.add(item.data.num.content)) |sum| .{
        .num = sum.num, .inexact = cur.inexact or sum.inexact,
      } else null;
    }
    const unit = if (list.content.items.len == 0) 0
    else list.content.items[0].data.num.cur_unit;
    return try eval.ctx.numAsValue(pos, res, unit, eval.target_type);
  }
  pub const @"Numeric::add" = @"Dimension::add";

  pub fn @"Dimension::sub"(
    eval      : *nyarna.Evaluator,
    pos       : model.Position,
    minuend   : *model.Value,
    subtrahend: *model.Value,
  ) nyarna.Error!*model.Value {
    return try eval.ctx.numAsValue(pos,
      minuend.data.num.content.sub(subtrahend.data.num.content),
      minuend.data.num.cur_unit, eval.target_type);
  }
  pub const @"Numeric::sub" = @"Dimension::sub";

  /// \mult and \div pass values of other dimensions, reinterpreted as
  /// Number or \This.
  pub fn @"Dimension::scale"(
    eval    : *nyarna.Evaluator,
    pos     : model.Position,
    base    : *model.Value.NumScalar,
    factors : *model.Value.List,
    exp     : ?*model.Value.NumScalar,
    rounding: ?*model.Value.Enum,
  ) nyarna.Error!*model.Value {
    var prod = model.Num.Product.init(base.content);
    for (factors.content.items) |item| prod.mul(item.data.num.content);
    const numeric: ?*const model.Type.Numeric =
      switch (eval.target_type.named.data) {
        .numeric => |*n| n,
        else     => null,
      };
    const eff_exp: ?i8 = if (exp) |e| @intCast(intArg(e))
      else if (numeric) |n| n.exp else null;
    const res: ?model.Num.Result = if (eff_exp) |e| blk: {
      const policy = if (rounding) |r| roundingPolicy(r)
        else if (numeric) |n| n.rounding else .halfEven;
      switch (prod.finishFitted(e, policy)) {
        .ok       => |num| break :blk .{.num = num, .inexact = false},
        .inexact  => {
          eval.ctx.logger.RoundingNecessary(
            pos, try productRepr(eval, base, factors));
          return try eval.ctx.values.poison(pos);
        },
        .overflow => break :blk null,
      }
    } else prod.finish();
    // a reinterpreted base has lost its unit when coerced to \This.
    return try eval.ctx.numAsValue(pos, res, base.cur_unit, eval.target_type);
  }
  pub const @"Numeric::scale" = @"Dimension::scale";

  /// the reciprocal of the value. Its unit is kept, but will be in the
  /// denominator of the result.
  pub fn @"Dimension::invert"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    value: *model.Value.NumScalar,
  ) nyarna.Error!*model.Value {
    if (value.content.isZero()) {
      eval.ctx.logger.DivisionByZero(
        pos, try eval.ctx.global().print("{f}", .{value.formatter()}));
      return try eval.ctx.values.poison(pos);
    }
    var prod = model.Num.Product.init(.fromInt(1));
    prod.div(value.content);
    const dim = value.dim;
    const inv = try eval.ctx.types().inverseOf(@constCast(dim));
    // the suffixes of `inv` and its inverse are those of `dim`'s inverse and
    // `dim`, see Type.Dimension.unitAt().
    const unit = if (value.cur_unit < dim.suffixes.len) (
      inv.suffixes.len + value.cur_unit
    ) else value.cur_unit - dim.suffixes.len;
    return try eval.ctx.numAsValue(pos, prod.finish(), unit, inv.typedef());
  }

  /// the value as Number, optionally rounded.
  pub fn @"Dimension::value"(
    eval          : *nyarna.Evaluator,
    pos           : model.Position,
    value         : *model.Value.NumScalar,
    exp           : ?*model.Value.NumScalar,
    rounding      : *model.Value.Enum,
    forceDecimals : *model.Value.Enum,
  ) nyarna.Error!*model.Value {
    var num = value.content;
    if (exp) |e| switch (
      num.roundTo(
        @intCast(intArg(e)), roundingPolicy(rounding), boolArg(forceDecimals))
    ) {
      .ok       => {},
      .inexact  => {
        eval.ctx.logger.RoundingNecessary(
          pos, try eval.ctx.global().print("{f}", .{value.formatter()}));
        return try eval.ctx.values.poison(pos);
      },
      .overflow => {
        eval.ctx.logger.OutOfRange(pos, value.typedef(), "<overflow>");
        return try eval.ctx.values.poison(pos);
      },
    };
    const number = &eval.ctx.types().system.number.named.data.dimension;
    return (try eval.ctx.values.numScalar(pos, number, null, num, 0)).value();
  }
  pub const @"Numeric::value" = @"Dimension::value";

  /// renders the value as Text.
  pub fn @"Dimension::fmt"(
    eval          : *nyarna.Evaluator,
    pos           : model.Position,
    value         : *model.Value.NumScalar,
    suffix        : ?*model.Value.Enum,
    exp           : ?*model.Value.NumScalar,
    rounding      : *model.Value.Enum,
    forceDecimals : *model.Value.Enum,
  ) nyarna.Error!*model.Value {
    const unit = if (suffix) |sv| suffixUnit(
      value.dim, sv.t.values.entries.items(.key)[sv.index]
    ) else value.unit();
    const opts = model.Num.RenderOptions{
      .exp            = if (exp) |e| @intCast(intArg(e)) else null,
      .rounding       = roundingPolicy(rounding),
      .force_decimals = boolArg(forceDecimals),
    };
    switch (model.Num.Rendered.init(value.content, unit, opts)) {
      .ok => |r| return (
        try eval.ctx.values.textScalar(pos, eval.ctx.types().text(),
          try eval.ctx.global().print("{f}", .{r}))
      ).value(),
      .inexact  => {
        eval.ctx.logger.RoundingNecessary(
          pos, try eval.ctx.global().print("{f}", .{value.formatter()}));
        return try eval.ctx.values.poison(pos);
      },
      .overflow => {
        eval.ctx.logger.OutOfRange(pos, value.typedef(), "<overflow>");
        return try eval.ctx.values.poison(pos);
      },
    }
  }
  pub const @"Numeric::fmt" = @"Dimension::fmt";


  pub fn @"Dimension::lt"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    left : *model.Value,
    right: *model.Value,
  ) nyarna.Error!*model.Value {
    const comp = Comparer.init(left, right);
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum",
        if (comp.compare(.lt)) 1 else 0)
    ).value();
  }
  pub const @"Numeric::lt" = @"Dimension::lt";

  pub fn @"Dimension::lte"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    left : *model.Value,
    right: *model.Value,
  ) nyarna.Error!*model.Value {
    const comp = Comparer.init(left, right);
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum",
        if (comp.compare(.lte)) 1 else 0)
    ).value();
  }
  pub const @"Numeric::lte" = @"Dimension::lte";

  pub fn @"Dimension::eq"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    left : *model.Value,
    right: *model.Value,
  ) nyarna.Error!*model.Value {
    const comp = Comparer.init(left, right);
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum",
        if (comp.compare(.eq)) 1 else 0)
    ).value();
  }
  pub const @"Numeric::eq" = @"Dimension::eq";

  pub fn @"Dimension::gt"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    left : *model.Value,
    right: *model.Value,
  ) nyarna.Error!*model.Value {
    const comp = Comparer.init(left, right);
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum",
        if (comp.compare(.gt)) 1 else 0)
    ).value();
  }
  pub const @"Numeric::gt" = @"Dimension::gt";

  pub fn @"Dimension::gte"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    left : *model.Value,
    right: *model.Value,
  ) nyarna.Error!*model.Value {
    const comp = Comparer.init(left, right);
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum",
        if (comp.compare(.gte)) 1 else 0)
    ).value();
  }
  pub const @"Numeric::gte" = @"Dimension::gte";

  pub fn @"Dimension::neq"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    left : *model.Value,
    right: *model.Value,
  ) nyarna.Error!*model.Value {
    const comp = Comparer.init(left, right);
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum",
        if (comp.compare(.neq)) 1 else 0)
    ).value();
  }
  pub const @"Numeric::neq" = @"Dimension::neq";

  pub fn @"List::len"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    list: *model.Value.List,
  ) nyarna.Error!*model.Value {
    return try naturalValue(eval, pos, list.content.items.len);
  }

  pub fn @"List::item"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    list : *model.Value.List,
    index: *model.Value.NumScalar,
  ) nyarna.Error!*model.Value {
    const i = intArg(index);
    if (i > list.content.items.len) {
      const msg = try eval.ctx.global().print(
        "<List with {} items>: {}", .{
          list.content.items.len, i
        }
      );
      defer eval.ctx.global().free(msg);
      eval.ctx.logger.IndexError(pos, msg);
      return eval.ctx.values.poison(pos);
    }
    return list.content.items[@as(usize, @intCast(i - 1))];
  }

  pub fn @"Concat::len"(
    eval  : *nyarna.Evaluator,
    pos   : model.Position,
    concat: *model.Value.Concat,
  ) nyarna.Error!*model.Value {
    return try naturalValue(eval, pos, concat.content.items.len);
  }

  pub fn @"List::set"(
    eval  : *nyarna.Evaluator,
    pos   : model.Position,
    list  : *model.Value.List,
    index : *model.Value.NumScalar,
    value : *model.Value,
  ) nyarna.Error!*model.Value {
    const i = intArg(index);
    if (i > list.content.items.len) {
      const msg = try eval.ctx.global().print(
        "<List with {} items>: {}", .{list.content.items.len, i});
      defer eval.ctx.global().free(msg);
      eval.ctx.logger.IndexError(pos, msg);
      return eval.ctx.values.poison(pos);
    }
    replaceItem(&list.content.items[@as(usize, @intCast(i - 1))], value);
    return eval.ctx.values.@"void"(pos);
  }

  pub fn @"Concat::set"(
    eval  : *nyarna.Evaluator,
    pos   : model.Position,
    concat: *model.Value.Concat,
    index : *model.Value.NumScalar,
    value : *model.Value,
  ) nyarna.Error!*model.Value {
    const i = intArg(index);
    if (i > concat.content.items.len) {
      const msg = try eval.ctx.global().print(
        "<Concat with {} items>: {}", .{concat.content.items.len, i});
      defer eval.ctx.global().free(msg);
      eval.ctx.logger.IndexError(pos, msg);
      return eval.ctx.values.poison(pos);
    }
    replaceItem(&concat.content.items[@as(usize, @intCast(i - 1))], value);
    return eval.ctx.values.@"void"(pos);
  }

  pub fn @"Sequence::item"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    seq : *model.Value.Seq,
    index: *model.Value.NumScalar,
  ) nyarna.Error!*model.Value {
    const i = intArg(index);
    if (i > seq.content.items.len) {
      const msg = try eval.ctx.global().print(
        "<Sequence with {} items>: {}", .{seq.content.items.len, i});
      defer eval.ctx.global().free(msg);
      eval.ctx.logger.IndexError(pos, msg);
      return eval.ctx.values.poison(pos);
    }
    return seq.content.items[@as(usize, @intCast(i - 1))].content;
  }

  pub fn @"Sequence::set"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    seq  : *model.Value.Seq,
    index: *model.Value.NumScalar,
    value: *model.Value,
  ) nyarna.Error!*model.Value {
    const i = intArg(index);
    if (i > seq.content.items.len) {
      const msg = try eval.ctx.global().print(
        "<Sequence with {} items>: {}", .{seq.content.items.len, i});
      defer eval.ctx.global().free(msg);
      eval.ctx.logger.IndexError(pos, msg);
      return eval.ctx.values.poison(pos);
    }
    replaceItem(&seq.content.items[@as(usize, @intCast(i - 1))].content, value);
    return eval.ctx.values.@"void"(pos);
  }

  pub fn @"HashMap::item"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    hm  : *model.Value.HashMap,
    key : *model.Value,
  ) nyarna.Error!*model.Value {
    return hm.items.get(key) orelse {
      var buffer: [64]u8 = undefined;
      const msg = try eval.ctx.global().print(
        "<HashMap>: key '{s}'", .{keyRepr(&buffer, key)});
      defer eval.ctx.global().free(msg);
      eval.ctx.logger.IndexError(pos, msg);
      return eval.ctx.values.poison(pos);
    };
  }

  pub fn @"HashMap::set"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    hm   : *model.Value.HashMap,
    key  : *model.Value,
    value: *model.Value,
  ) nyarna.Error!*model.Value {
    const res = try hm.items.getOrPut(key);
    if (res.found_existing) {
      replaceItem(res.value_ptr, value);
    } else {
      value.retain();
      res.value_ptr.* = value;
    }
    return eval.ctx.values.@"void"(pos);
  }

  /// replaces the value in the given slot, which is held by a mutated
  /// container. The container holds a reference to its content.
  fn replaceItem(slot: **model.Value, value: *model.Value) void {
    const old = slot.*;
    value.retain();
    slot.* = value;
    old.release();
  }

  fn keyRepr(buffer: []u8, key: *model.Value) []const u8 {
    return switch (key.data) {
      .text => |*txt| txt.content,
      .num  => |*num| std.mem.print(buffer, "{f}", .{num.formatter()}) catch "?",
      .@"enum" => |*en| en.t.values.entries.items(.key)[en.index],
      else => "?",
    };
  }

  pub fn @"Concat::item"(
    eval  : *nyarna.Evaluator,
    pos   : model.Position,
    concat: *model.Value.Concat,
    index : *model.Value.NumScalar,
  ) nyarna.Error!*model.Value {
    const i = intArg(index);
    if (i > concat.content.items.len) {
      const msg = try eval.ctx.global().print(
        "<Concat with {} items>: {}", .{
          concat.content.items.len, i
        }
      );
      defer eval.ctx.global().free(msg);
      eval.ctx.logger.IndexError(pos, msg);
      return eval.ctx.values.poison(pos);
    }
    return concat.content.items[@as(usize, @intCast(i - 1))];
  }

  //---------------------------------------------------------------
  // equality, mutation of lists and hashmaps, enums
  //---------------------------------------------------------------

  fn boolValue(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    value: bool,
  ) !*model.Value {
    return (
      try eval.ctx.values.@"enum"(
        pos, &eval.ctx.types().system.boolean.named.data.@"enum",
        if (value) 1 else 0)
    ).value();
  }

  pub fn @"Concat::eq"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value,
    other: *model.Value,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, valuesEqual(self, other));
  }
  pub const @"List::eq"     = @"Concat::eq";
  pub const @"Sequence::eq" = @"Concat::eq";
  pub const @"HashMap::eq"  = @"Concat::eq";
  pub const @"Enum::eq"     = @"Concat::eq";
  pub const @"Record::eq"   = @"Concat::eq";

  pub fn @"Concat::neq"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value,
    other: *model.Value,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, !valuesEqual(self, other));
  }
  pub const @"List::neq"     = @"Concat::neq";
  pub const @"Sequence::neq" = @"Concat::neq";
  pub const @"HashMap::neq"  = @"Concat::neq";
  pub const @"Enum::neq"     = @"Concat::neq";
  pub const @"Record::neq"   = @"Concat::neq";

  pub fn @"Sequence::len"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    seq : *model.Value.Seq,
  ) nyarna.Error!*model.Value {
    return try naturalValue(eval, pos, seq.content.items.len);
  }

  pub fn @"HashMap::len"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    hm  : *model.Value.HashMap,
  ) nyarna.Error!*model.Value {
    return try naturalValue(eval, pos, hm.items.count());
  }

  pub fn @"HashMap::remove"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    hm  : *model.Value.HashMap,
    key : *model.Value,
  ) nyarna.Error!*model.Value {
    const removed = hm.items.fetchRemove(key);
    if (removed) |kv| {
      kv.key.release();
      kv.value.release();
    }
    return try boolValue(eval, pos, removed != null);
  }

  fn listIndexError(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    len  : usize,
    index: i64,
  ) !*model.Value {
    const msg = try eval.ctx.global().print(
      "<List with {} items>: {}", .{len, index});
    defer eval.ctx.global().free(msg);
    eval.ctx.logger.IndexError(pos, msg);
    return eval.ctx.values.poison(pos);
  }

  pub fn @"List::push"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    list : *model.Value.List,
    items: *model.Value.List,
  ) nyarna.Error!*model.Value {
    const alloc = eval.ctx.global();
    try list.content.ensureUnusedCapacity(alloc, items.content.items.len);
    for (items.content.items) |item| {
      item.retain();
      list.content.appendAssumeCapacity(item);
    }
    return eval.ctx.values.@"void"(pos);
  }

  pub fn @"List::pop"(
    eval  : *nyarna.Evaluator,
    pos   : model.Position,
    list  : *model.Value.List,
    amount: *model.Value.NumScalar,
  ) nyarna.Error!*model.Value {
    const n = intArg(amount);
    const len = list.content.items.len;
    if (n > len) return try listIndexError(eval, pos, len, n);
    const count: usize = @intCast(n);
    for (list.content.items[len - count..]) |item| item.release();
    list.content.shrinkRetainingCapacity(len - count);
    return eval.ctx.values.@"void"(pos);
  }

  pub fn @"List::insert"(
    eval  : *nyarna.Evaluator,
    pos   : model.Position,
    list  : *model.Value.List,
    before: *model.Value.NumScalar,
    items : *model.Value.List,
  ) nyarna.Error!*model.Value {
    const i = intArg(before);
    const len = list.content.items.len;
    if (i > len + 1) return try listIndexError(eval, pos, len, i);
    for (items.content.items) |item| item.retain();
    try list.content.insertSlice(
      eval.ctx.global(), @intCast(i - 1), items.content.items);
    return eval.ctx.values.@"void"(pos);
  }

  pub fn @"List::remove"(
    eval  : *nyarna.Evaluator,
    pos   : model.Position,
    list  : *model.Value.List,
    start : *model.Value.NumScalar,
    amount: *model.Value.NumScalar,
  ) nyarna.Error!*model.Value {
    const i = intArg(start);
    const n = intArg(amount);
    const len = list.content.items.len;
    if (i > len + 1 or n > len + 1 - @as(usize, @intCast(i))) {
      return try listIndexError(eval, pos, len, i + n - 1);
    }
    const from: usize = @intCast(i - 1);
    const count: usize = @intCast(n);
    for (list.content.items[from..from + count]) |item| item.release();
    list.content.replaceRangeAssumeCapacity(from, count, &.{});
    return eval.ctx.values.@"void"(pos);
  }

  pub fn @"List::clear"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    list: *model.Value.List,
  ) nyarna.Error!*model.Value {
    for (list.content.items) |item| item.release();
    list.content.clearRetainingCapacity();
    return eval.ctx.values.@"void"(pos);
  }

  pub fn @"Enum::len"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    self: *model.Value.Enum,
  ) nyarna.Error!*model.Value {
    return try naturalValue(eval, pos, self.t.values.count());
  }

  pub fn @"Enum::item"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    index: *model.Value.NumScalar,
  ) nyarna.Error!*model.Value {
    const t = &eval.target_type.named.data.@"enum";
    const i = intArg(index);
    if (i > t.values.count()) {
      const msg = try eval.ctx.global().print(
        "<Enum with {} values>: {}", .{t.values.count(), i});
      defer eval.ctx.global().free(msg);
      eval.ctx.logger.IndexError(pos, msg);
      return eval.ctx.values.poison(pos);
    }
    return (
      try eval.ctx.values.@"enum"(pos, t, @intCast(i - 1))
    ).value();
  }

  pub fn @"Enum::index"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    self: *model.Value.Enum,
  ) nyarna.Error!*model.Value {
    return (try eval.ctx.intValue(
      pos, &eval.ctx.types().system.positive.named.data.numeric,
      @intCast(self.index + 1))).value();
  }

  //----------------------
  // unique type functions
  //----------------------

  fn countTrue(items: *model.Value.List) usize {
    var n: usize = 0;
    for (items.content.items) |item| n += item.data.@"enum".index;
    return n;
  }

  pub fn @"Bool::not"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    self: *model.Value.Enum,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, self.index == 0);
  }

  pub fn @"Bool::or"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    items: *model.Value.List,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, countTrue(items) > 0);
  }

  pub fn @"Bool::and"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    items: *model.Value.List,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, countTrue(items) == items.content.items.len);
  }

  pub fn @"Bool::nor"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    items: *model.Value.List,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, countTrue(items) == 0);
  }

  pub fn @"Bool::nand"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    items: *model.Value.List,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, countTrue(items) != items.content.items.len);
  }

  pub fn @"Bool::xor"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.Enum,
    other: *model.Value.Enum,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, self.index != other.index);
  }

  pub fn @"Location::name"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    this: *model.Value.Location,
  ) nyarna.Error!*model.Value {
    _ = eval; _ = pos;
    return this.name.value();
  }

  pub fn @"Location::annotations"(
    intpr: *Interpreter,
    pos  : model.Position,
    this : *model.Node,
  ) nyarna.Error!*model.Node {
    const node = (
      try intpr.node_gen.locationAnnotations(pos, this)
    ).node();
    return if (
      try intpr.tryInterpret(node, .{.kind = .intermediate})
    ) |expr| try intpr.node_gen.expression(expr) else node;
  }

  pub fn @"Type::name"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    this: *model.Value.TypeVal,
  ) nyarna.Error!*model.Value {
    const name: ?[]const u8 = switch (this.t) {
      .named => |named| switch (named.name) {
        .symbol  => |sym| sym.name,
        .display => |d| d,
        .none    => null,
      },
      .structural => null,
    };
    return if (name) |n| (
      try eval.ctx.values.textScalar(
        pos, eval.ctx.types().system.text, try eval.ctx.global().dupe(u8, n))
    ).value() else blk: {
      eval.ctx.logger.TypeHasNoName(&.{this.t.at(pos)});
      break :blk try eval.ctx.values.poison(pos);
    };
  }

  pub fn @"Type::eq"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TypeVal,
    other: *model.Value.TypeVal,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, self.t.eql(other.t));
  }

  pub fn @"Type::neq"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TypeVal,
    other: *model.Value.TypeVal,
  ) nyarna.Error!*model.Value {
    return try boolValue(eval, pos, !self.t.eql(other.t));
  }

  pub fn @"Type::lt"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TypeVal,
    other: *model.Value.TypeVal,
  ) nyarna.Error!*model.Value {
    return try boolValue(
      eval, pos, eval.ctx.types().lesser(self.t, other.t));
  }

  pub fn @"Type::lte"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TypeVal,
    other: *model.Value.TypeVal,
  ) nyarna.Error!*model.Value {
    return try boolValue(
      eval, pos, eval.ctx.types().lesserEqual(self.t, other.t));
  }

  pub fn @"Type::gt"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TypeVal,
    other: *model.Value.TypeVal,
  ) nyarna.Error!*model.Value {
    return try boolValue(
      eval, pos, eval.ctx.types().greater(self.t, other.t));
  }

  pub fn @"Type::gte"(
    eval : *nyarna.Evaluator,
    pos  : model.Position,
    self : *model.Value.TypeVal,
    other: *model.Value.TypeVal,
  ) nyarna.Error!*model.Value {
    return try boolValue(
      eval, pos, eval.ctx.types().greaterEqual(self.t, other.t));
  }

  pub fn @"Location::type"(
    eval: *nyarna.Evaluator,
    pos : model.Position,
    this: *model.Value.Location,
  ) nyarna.Error!*model.Value {
    _ = pos;
    return (
      try eval.ctx.values.@"type"(this.spec.pos, this.spec.t)
    ).value();
  }

  pub fn @"SchemaDef::use"(
    intpr     : *Interpreter,
    pos       : model.Position,
    schema_def: *model.Value.SchemaDef,
    b_name    : ?*model.Value.TextScalar,
    extensions: *model.Value.List,
  ) nyarna.Error!*model.Node {
    const builder = try nyarna.Loader.SchemaBuilder.create(
      schema_def, intpr.ctx.data, b_name);
    for (extensions.content.items) |val| {
      try builder.pushExt(&val.data.schema_ext);
    }
    const schema = (
      try builder.finalize(pos)
    ) orelse {
      return intpr.node_gen.poison(pos);
    };
    return try intpr.genValueNode(schema.value());
  }
});

pub const instance = Impl.init();

pub const Checker = struct {
  const TagType = @typeInfo(model.Type.Named.Data).@"union".tag_type.?;
  const ExpectedSymbol = struct {
    name: []const u8,
    kind: union(enum) {
      @"type": TagType,
      prototype, keyword, builtin,
    },
    seen: bool = false,
    /// pointer into types.Lattice where the type should be hooked into
    t_hook: ?*model.Type = null,
    /// pointer into Globals where the index of the function implementation
    /// should be hooked into.
    f_hook: ?*usize = null,
  };

  fn ExpectedData(tuples: anytype) type {
    const ArrayType = [tuples.len]ExpectedSymbol;
    return struct {
      const Array = ArrayType;
      fn init(types: *nyarna.Types, data: *Globals) ArrayType {
        var ret: ArrayType = undefined;
        inline for (tuples, 0..) |tuple, i| {
          if (i > 0) if (stringOrder(tuple.@"0", tuples[i-1].@"0") != .gt) {
            std.debug.panic("wrong order: \"{s}\" >= \"{s}\"",
              .{tuples[i-1].@"0", tuple.@"0"});
          };
          if (comptime std.mem.eql(u8, @tagName(tuple.@"1"), "prototype")) {
            ret[i] = .{.name = tuple.@"0", .kind = .prototype};
          } else if (
            comptime std.mem.eql(u8, @tagName(tuple.@"1"), "keyword")
          ) {
            ret[i] = .{
              .name   = tuple.@"0",
              .kind   = .keyword,
              .f_hook = if (tuple.len == 3)
                &@field(data.system_keywords, @tagName(tuple.@"2"))
              else null,
            };
          } else if (
            comptime std.mem.eql(u8, @tagName(tuple.@"1"), "builtin")
          ) {
            ret[i] = .{.name = tuple.@"0", .kind = .builtin};
          } else {
            ret[i] = .{
              .name   = tuple.@"0",
              .kind   = .{.@"type" = tuple.@"1"},
              .t_hook = if (tuple.len == 3)
                &@field(types.system, @tagName(tuple.@"2"))
              else null
            };
          }
        }
        return ret;
      }
    };
  }

  const ExpectedDataInst = ExpectedData(.{
    .{"Accessor",        .@"enum"},
    .{"Ast",             .ast},
    .{"Bool",            .@"enum", .boolean},
    .{"Bool::and",       .builtin},
    .{"Bool::nand",      .builtin},
    .{"Bool::nor",       .builtin},
    .{"Bool::not",       .builtin},
    .{"Bool::or",        .builtin},
    .{"Bool::xor",       .builtin},
    .{"Concat",          .prototype},
    .{"Definition",      .definition},
    .{"Dimension",       .prototype},
    .{"Enum",            .prototype},
    .{"Exp",             .numeric},
    .{"HashMap",         .prototype},
    .{"Identifier",      .textual, .identifier},
    .{"Integer",         .numeric, .integer},
    .{"Intersection",    .prototype},
    .{"List",            .prototype},
    .{"Location",        .location},
    .{"Location::annotations", .keyword},
    .{"Location::name",  .builtin},
    .{"Location::type",  .builtin},
    .{"Natural",         .numeric, .natural},
    .{"Number",          .dimension, .number},
    .{"Numeric",         .prototype},
    .{"Optional",        .prototype},
    .{"Output",          .output},
    .{"OutputName",      .textual, .output_name},
    .{"Positive",        .numeric, .positive},
    .{"Record",          .prototype},
    .{"RoundingPolicy",  .@"enum", .rounding_policy},
    .{"Schema",          .schema},
    .{"SchemaDef",       .schema_def},
    .{"SchemaDef::use",  .keyword},
    .{"SchemaExt",       .schema_ext},
    .{"Sequence",        .prototype},
    .{"Text",            .textual, .text},
    .{"Textual",         .prototype},
    .{"Type",            .@"type"},
    .{"Type::eq",        .builtin},
    .{"Type::gt",        .builtin},
    .{"Type::gte",       .builtin},
    .{"Type::lt",        .builtin},
    .{"Type::lte",       .builtin},
    .{"Type::name",      .builtin},
    .{"Type::neq",       .builtin},
    .{"UnicodeCategory", .@"enum", .unicode_category},
    .{"Void",            .void},
    .{"add",             .keyword},
    .{"backend",         .keyword},
    .{"block",           .keyword},
    .{"builtin",         .keyword},
    .{"div",             .keyword, .div},
    .{"eq",              .keyword},
    .{"for",             .keyword},
    .{"fragment",        .keyword},
    .{"gt",              .keyword},
    .{"gte",             .keyword},
    .{"highlighter",     .keyword},
    .{"if",              .keyword},
    .{"keyword",         .keyword},
    .{"library",         .keyword},
    .{"listOf",          .keyword},
    .{"lt",              .keyword},
    .{"lte",             .keyword},
    .{"map",             .keyword},
    .{"mapOf",           .keyword},
    .{"match",           .keyword},
    .{"matcher",         .keyword, .matcher},
    .{"mult",            .keyword, .mult},
    .{"neq",             .keyword},
    .{"standalone",      .keyword},
    .{"sub",             .keyword},
    .{"unroll",          .keyword},
    .{"verse",           .keyword},
    .{"when",            .keyword},
  });

  data  : ExpectedDataInst.Array,
  logger: *nyarna.errors.Handler,
  buffer: [256]u8 = undefined,

  pub fn init(
    data  : *Globals,
    logger: *nyarna.errors.Handler,
  ) Checker {
    return .{
      .data   = ExpectedDataInst.init(&data.types, data),
      .logger = logger,
    };
  }

  fn implName(self: *Checker, sym: *model.Symbol) []const u8 {
    return if (sym.parent_type) |t| blk: {
      const t_name = switch (t) {
        .named => |named| switch (named.name) {
          .symbol  => |name_sym| name_sym.name,
          .display => |name| name,
          .none    => unreachable,
        },
        .structural => |struc| @tagName(struc.*),
      };
      @memcpy(self.buffer[0..t_name.len], t_name);
      @memcpy(self.buffer[t_name.len..][0..2], "::");
      @memcpy(
        self.buffer[t_name.len + 2..][0..sym.name.len], sym.name);
      break :blk self.buffer[0..t_name.len + 2 + sym.name.len];
    } else sym.name;
  }

  pub fn check(self: *Checker, sym: *model.Symbol) void {
    const impl_name = self.implName(sym);

    // list of expected items is sorted by name, so we'll do a binary search
    var data: []ExpectedSymbol = &self.data;
    while (data.len > 0) {
      const index = @divTrunc(data.len, 2);
      const cur = &data[index];
      data = switch (stringOrder(impl_name, cur.name)) {
        .lt => data[0..index],
        .gt => data[index+1..],
        .eq => {
          switch (cur.kind) {
            .prototype => if (sym.data != .prototype) {
              self.logger.ShouldBePrototype(sym.defined_at, impl_name);
            },
            .@"type" => |t| switch (sym.data) {
              .@"type" => |st| if (
                st == .named and st.named.data == t
              ) {
                if (cur.t_hook) |target| target.* = st;
              } else {
                self.logger.WrongType(sym.defined_at, impl_name);
              },
              else => self.logger.ShouldBeType(sym.defined_at, impl_name),
            },
            .keyword => if (
              sym.data == .func and sym.data.func.callable.sig.isKeyword()
            ) {
              if (cur.f_hook) |target| {
                target.* = sym.data.func.data.ext.impl_index;
              }
            } else self.logger.ShouldBeKeyword(sym.defined_at, impl_name),
            .builtin => if (
              sym.data != .func or sym.data.func.callable.sig.isKeyword()
            ) self.logger.ShouldBeBuiltin(sym.defined_at, impl_name),
          }
          cur.seen = true;
          return;
        }
      };
    }
    self.logger.UnknownSystemSymbol(sym.defined_at, impl_name);
  }

  pub fn finish(
    self : *Checker,
    desc : *const model.Source.Descriptor,
    types: nyarna.Types,
  ) void {
    const pos = model.Position{
      .source = desc,
      .start  = model.Cursor.unknown(),
      .end    = model.Cursor.unknown(),
    };
    for (&self.data) |*cur| {
      if (!cur.seen) switch (cur.kind) {
        .@"type"   => self.logger.MissingType(pos, cur.name),
        .prototype => self.logger.MissingPrototype(pos, cur.name),
        .keyword   => self.logger.MissingKeyword(pos, cur.name),
        .builtin   => self.logger.MissingBuiltin(pos, cur.name),
      };
    }
    inline for (.{.dimension, .@"enum", .numeric, .textual}) |f| {
      if (@field(types.prototype_syms, @tagName(f)).constructor == null) {
        self.logger.MissingConstructor(pos, @tagName(f));
      }
    }
  }
};
