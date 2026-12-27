const std = @import("std");

const DefCollector = @import("../Interpreter/DefCollector.zig");
const nyarna       = @import("../../nyarna.zig");
const system       = @import("system.zig");

const Context     = nyarna.Context;
const Evaluator   = nyarna.Evaluator;
const Interpreter = nyarna.Interpreter;
const lib         = nyarna.lib;
const model       = nyarna.model;

const last = @import("../helpers.zig").last;

/// copies the items of a relations block into the generator's storage.
fn relationItems(
  gen : model.NodeGenerator,
  node: ?*model.Node,
) ![]model.Node.Relations.Item {
  const n = node orelse return &.{};
  return switch (n.data) {
    .relations => (try gen.copy(n)).data.relations.items,
    else       => &.{},
  };
}

pub const Types = lib.Provider.Wrapper(struct {

  pub fn @"Definition"(
    intpr   : *Interpreter,
    pos     : model.Position,
    name    : *model.Value.TextScalar,
    merge   : *model.Value.Enum,
    accessor: *model.Value.Enum,
    node    : *model.Value.Ast,
  ) nyarna.Error!*model.Node {
    const expr = try intpr.interpret(node.root);
    var eval = intpr.ctx.evaluator();
    const val = try eval.evaluate(expr);
    switch (val.data) {
      .@"type", .funcref => {},
      .poison => return intpr.node_gen.poison(pos),
      else => {
        intpr.ctx.logger.EntityCannotBeNamed(val.origin);
        return intpr.node_gen.poison(pos);
      }
    }
    const def_val =
      try intpr.ctx.values.definition(pos, name, switch (val.data) {
        .@"type" => |tv| .{.@"type" = tv.t},
        .funcref => |fr| .{.func = fr.func},
        .poison  => return try intpr.node_gen.poison(pos),
        else => {
          intpr.ctx.logger.EntityCannotBeNamed(pos);
          return try intpr.node_gen.poison(pos);
        }
      }, val.origin);
    def_val.merge = if (merge.index == 1) merge.value().origin else null;
    switch (accessor.index) {
      1 => def_val.getter = accessor.value().origin,
      2 => def_val.setter = accessor.value().origin,
      3 => def_val.invariant = accessor.value().origin,
      else => {},
    }
    return intpr.genValueNode(def_val.value());
  }

  pub fn @"Enum"(
    eval : *Evaluator,
    pos  : model.Position,
    input: *model.Value.TextScalar,
  ) nyarna.Error!*model.Value {
    return if (try eval.ctx.enumFrom(input.value().origin, input.content,
      &eval.target_type.named.data.@"enum")) |ev| ev.value()
    else try eval.ctx.values.poison(pos);
  }

  pub fn @"List"(
    _    : *Evaluator,
    pos  : model.Position,
    items: *model.Value.List,
  ) nyarna.Error!*model.Value {
    // implementation guarantees that items is a newly constructed list, even if
    // the value has been given via direct named argument.
    const ret = items.value();
    ret.origin = pos;
    return ret;
  }

  pub fn @"HashMap"(
    _    : *Evaluator,
    pos  : model.Position,
    items: *model.Value.HashMap,
  ) nyarna.Error!*model.Value {
    // implementation guarantees that items is a newly constructed map, even if
    // the value has been given via direct named argument.
    const ret = items.value();
    ret.origin = pos;
    return ret;
  }

  pub fn @"Location"(
    intpr  : *Interpreter,
    pos    : model.Position,
    name   : *model.Value.TextScalar,
    t      : ?*model.Value.TypeVal,
    primary: *model.Value.Enum,
    implicit: *model.Value.Enum,
    sortable: *model.Value.Enum,
    varargs: *model.Value.Enum,
    varmap : *model.Value.Enum,
    mut    : *model.Value.Enum,
    annotations: *model.Node,
    header : ?*model.Value.BlockHeader,
    default: ?*model.Value.Ast,
  ) nyarna.Error!*model.Node {
    const default_expr = if (default) |node| (
      if (t) |given_type| (
        (
          try intpr.associate(
            node.root, given_type.t.at(given_type.value().origin),
            .{.kind = .final})
        ) orelse return intpr.node_gen.poison(pos)
      ) else try intpr.interpret(node.root)
    ) else null;

    const additionals = if (
      header != null or varargs.index == 1 or varmap.index == 1 or
      mut.index == 1 or primary.index == 1 or
      implicit.index == 1 or sortable.index == 1
    ) blk: {
      const container =
        try intpr.ctx.global().create(model.Node.Location.Additionals);
      container.* = .{
        .primary = if (primary.index == 1) primary.value().origin else null,
        .implicit =
          if (implicit.index == 1) implicit.value().origin else null,
        .sortable =
          if (sortable.index == 1) sortable.value().origin else null,
        .varargs = if (varargs.index == 1) varargs.value().origin else null,
        .varmap  = if (varmap.index == 1)  varmap.value().origin  else null,
        .mut     = if (mut.index == 1)     mut.value().origin     else null,
        .header  = header,
      };
      break :blk container;
    } else null;

    const annot_items = try intpr.node_gen.toVarargsItemList(annotations);
    const annot_exprs = try intpr.ctx.global().alloc(
      *model.Expression, annot_items.len);
    for (annot_items, annot_exprs) |item, *dst| {
      dst.* = try intpr.interpret(item.node);
    }

    // just generate a location expression here, evaluating that will do all
    // necessary checks
    const expr = try intpr.ctx.global().create(model.Expression);
    expr.* = .{
      .pos = pos,
      .expected_type = intpr.ctx.types().location(),
      .data = .{.location = .{
        .name = try intpr.ctx.createValueExpr(name.value()),
        .@"type" =
          if (t) |tv| try intpr.ctx.createValueExpr(tv.value()) else null,
        .default = default_expr,
        .additionals = additionals,
        .annotations = annot_exprs,
      }},
    };
    return try intpr.node_gen.expression(expr);
  }

  pub fn @"Dimension"(
    eval : *Evaluator,
    pos  : model.Position,
    input: *model.Value.TextScalar,
  ) nyarna.Error!*model.Value {
    const dim = &eval.target_type.named.data.dimension;
    return if (
      try eval.ctx.dimFromText(input.value().origin, input.content, dim)
    ) |nv| nv.value() else try eval.ctx.values.poison(pos);
  }

  pub fn @"Numeric"(
    eval : *Evaluator,
    pos  : model.Position,
    input: *model.Value.TextScalar,
  ) nyarna.Error!*model.Value {
    const numeric = &eval.target_type.named.data.numeric;
    return if (
      try eval.ctx.numericFromText(input.value().origin, input.content, numeric)
    ) |nv| nv.value() else try eval.ctx.values.poison(pos);
  }

  pub fn @"Output"(
    intpr : *Interpreter,
    pos   : model.Position,
    name  : *model.Node,
    schema: ?*model.Node,
    body  : *model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.output(pos, name, schema, body)).node();
  }

  pub fn @"SchemaDef"(
    intpr    : *Interpreter,
    pos      : model.Position,
    root     : *model.Node,
    public   : ?*model.Node,
    private  : ?*model.Node,
    relations: ?*model.Node,
    backends : ?*model.Value.Ast,
  ) nyarna.Error!*model.Node {
    // we generate the nodes into the global storage so that they survive the
    // finalization of current module's interpreter.
    const gen = model.NodeGenerator.init(intpr.ctx.global(), intpr.ctx);

    var collector = DefCollector{.dt = intpr.ctx.types().definition()};
    for ([_]?*model.Node{public, private}) |item| {
      if (item) |node| try collector.collect(node, intpr);
    }
    try collector.allocate(intpr.ctx.global());
    if (public)  |pnode| try collector.append(pnode, intpr, true, gen);
    if (private) |pnode| try collector.append(pnode, intpr, false, gen);
    const defs = collector.finish();

    var doc_var: ?model.Value.Ast.VarDef = null;
    const backend_defs: []*model.Node.Definition = if (backends) |bval| blk: {
      lib.reportCaptures(intpr, bval, 1);
      if (bval.capture.len > 0) doc_var = bval.capture[0];

      collector = DefCollector{.dt = intpr.ctx.types().definition()};
      try collector.collect(bval.root, intpr);
      try collector.allocate(intpr.ctx.global());
      try collector.append(bval.root, intpr, false, gen);
      break :blk collector.finish();
    } else &.{};

    const val = try intpr.ctx.values.schemaDef(
      pos, defs, try gen.copy(root), backend_defs, doc_var);
    val.relations = try relationItems(gen, relations);
    return try intpr.genValueNode(val.value());
  }

  pub fn @"SchemaExt"(
    intpr    : *Interpreter,
    pos      : model.Position,
    public   : ?*model.Node,
    private  : ?*model.Node,
    relations: ?*model.Node,
    backends : ?*model.Value.Ast,
  ) nyarna.Error!*model.Node {
    // we generate the nodes into the global storage so that they survive the
    // finalization of current module's interpreter.
    const gen = model.NodeGenerator.init(intpr.ctx.global(), intpr.ctx);

    var collector = DefCollector{.dt = intpr.ctx.types().definition()};
    for ([_]?*model.Node{public, private}) |item| {
      if (item) |node| try collector.collect(node, intpr);
    }
    try collector.allocate(intpr.ctx.global());
    if (public)  |pnode| try collector.append(pnode, intpr, true, gen);
    if (private) |pnode| try collector.append(pnode, intpr, false, gen);
    const defs = collector.finish();

    var doc_var: ?model.Value.Ast.VarDef = null;
    const backend_defs: []*model.Node.Definition = if (backends) |bval| blk: {
      lib.reportCaptures(intpr, bval, 1);
      if (bval.capture.len > 0) doc_var = bval.capture[0];

      collector = DefCollector{.dt = intpr.ctx.types().definition()};
      try collector.collect(bval.root, intpr);
      try collector.allocate(intpr.ctx.global());
      try collector.append(bval.root, intpr, false, gen);
      break :blk collector.finish();
    } else &.{};

    const val = try intpr.ctx.values.schemaExt(
      pos, defs, backend_defs, doc_var);
    val.relations = try relationItems(gen, relations);
    return try intpr.genValueNode(val.value());
  }

  pub fn @"Textual"(
    eval : *Evaluator,
    pos  : model.Position,
    input: *model.Value.TextScalar,
  ) nyarna.Error!*model.Value {
    return if (try eval.ctx.textFromString(input.value().origin, input.content,
      &eval.target_type.named.data.textual)) |nv| nv.value()
    else try eval.ctx.values.poison(pos);
  }

  pub fn @"Void"(
    eval: *Evaluator,
    pos : model.Position,
  ) nyarna.Error!*model.Value {
    return try eval.ctx.values.@"void"(pos);
  }
});

pub const types = Types.init();

pub const Prototypes = lib.Provider.Wrapper(struct {
  pub fn @"Concat"(
    intpr: *Interpreter,
    pos  : model.Position,
    inner: *model.Node,
  ) nyarna.Error!*model.Node {
    return if (switch (inner.data) {
      .void => blk: {
        intpr.ctx.logger.MissingParameterArgument(
          "inner", pos, model.Position.intrinsic());
        break :blk true;
      },
      .poison => true,
      else => false,
    }) intpr.node_gen.poison(pos) else (
      try intpr.node_gen.tgConcat(pos, inner)
    ).node();
  }

  pub fn @"Enum"(
    intpr : *Interpreter,
    pos   : model.Position,
    values: *model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.tgEnum(
      pos, try intpr.node_gen.toVarargsItemList(values))).node();
  }

  pub fn @"Intersection"(
    intpr      : *Interpreter,
    pos        : model.Position,
    input_types: *model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.tgIntersection(
      pos, try intpr.node_gen.toVarargsItemList(input_types))).node();
  }

  pub fn @"List"(
    intpr: *Interpreter,
    pos  : model.Position,
    inner: *model.Node,
  ) nyarna.Error!*model.Node {
    return if (switch (inner.data) {
      .void => blk: {
        intpr.ctx.logger.MissingParameterArgument(
          "inner", pos, model.Position.intrinsic());
        break :blk true;
      },
      .poison => true,
      else => false,
    }) intpr.node_gen.poison(pos) else (
      try intpr.node_gen.tgList(pos, inner)).node();
  }

  pub fn @"HashMap"(
    intpr: *Interpreter,
    pos  : model.Position,
    key  : *model.Node,
    value: *model.Node,
  ) nyarna.Error!*model.Node {
    var invalid = switch (key.data) {
      .void => blk: {
        intpr.ctx.logger.MissingParameterArgument(
          "key", pos, model.Position.intrinsic());
        break :blk true;
      },
      .poison => true,
      else => false
    };
    switch (value.data) {
      .void => {
        intpr.ctx.logger.MissingParameterArgument(
          "value", pos, model.Position.intrinsic());
        invalid = true;
      },
      .poison => invalid = true,
      else => {}
    }
    return if (invalid) intpr.node_gen.poison(pos)
    else (try intpr.node_gen.tgHashMap(pos, key,value)).node();
  }

  pub fn @"Dimension"(
    intpr   : *Interpreter,
    pos     : model.Position,
    suffixes: *model.Node,
  ) nyarna.Error!*model.Node {
    const expr = try intpr.interpret(suffixes);
    const value = try intpr.ctx.evaluate(expr);
    switch (value.data) {
      .hashmap => |*m| {
        return (try intpr.node_gen.tgDimension(pos, m)).node();
      },
      .poison => return try intpr.node_gen.poison(pos),
      else => unreachable,
    }
  }

  pub fn @"Numeric"(
    intpr   : *Interpreter,
    pos     : model.Position,
    base    : *model.Node,
    min     : ?*model.Node,
    max     : ?*model.Node,
    exp     : ?*model.Node,
    rounding: ?*model.Node,
  ) nyarna.Error!*model.Node {
    return (
      try intpr.node_gen.tgNumeric(pos, base, min, max, exp, rounding)
    ).node();
  }

  pub fn @"Optional"(
    intpr: *Interpreter,
    pos  : model.Position,
    inner: *model.Node,
  ) nyarna.Error!*model.Node {
    return if (switch (inner.data) {
      .void => blk: {
        intpr.ctx.logger.MissingParameterArgument(
          "inner", pos, model.Position.intrinsic());
        break :blk true;
      },
      .poison => true,
      else => false
    }) intpr.node_gen.poison(pos) else
      (try intpr.node_gen.tgOptional(pos, inner)).node();
  }

  pub fn @"Record"(
    intpr   : *Interpreter,
    pos     : model.Position,
    embed   : *model.Node,
    abstract: ?*model.Node,
    fields  : ?*model.Node,
  ) nyarna.Error!*model.Node {
    const fnode = fields orelse try (intpr.node_gen.void(pos));
    return (
      try intpr.node_gen.tgRecord(
        pos, try intpr.node_gen.toVarargsItemList(embed), abstract, fnode)
    ).node();
  }

  pub fn @"Sequence"(
    intpr : *Interpreter,
    pos   : model.Position,
    inner : *model.Node,
    direct: ?*model.Node,
    auto  : ?*model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.tgSequence(
      pos, direct, try intpr.node_gen.toVarargsItemList(inner), auto)).node();
  }

  pub fn @"Textual"(
    intpr  : *Interpreter,
    pos    : model.Position,
    cats   : *model.Node,
    include: ?*model.Node,
    exclude: ?*model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.tgTextual(
      pos, try intpr.node_gen.toVarargsItemList(cats), include, exclude)
    ).node();
  }
});

pub const prototypes = Prototypes.init();