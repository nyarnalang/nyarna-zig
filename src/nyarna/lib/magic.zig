const std = @import("std");
const lib = @import("../lib.zig");

const constructors = @import("constructors.zig");
const DefCollector = @import("../Interpreter/DefCollector.zig");
const nyarna       = @import("../../nyarna.zig");
const system       = @import("system.zig");

const Context     = nyarna.Context;
const Interpreter = nyarna.Interpreter;
const model       = nyarna.model;
const Types       = nyarna.Types;

fn registerMagicFunc(
  intpr    : *Interpreter,
  namespace: *Interpreter.Namespace,
  sym      : *model.Symbol,
) !void {
  try intpr.ctx.data.generic_symbols.append(intpr.ctx.global(), sym);
  const res = try namespace.data.getOrPut(intpr.allocator(), sym.name);
  res.value_ptr.* = sym;
}

fn extFuncSymbol(
  ctx         : Context,
  name        : []const u8,
  ns_dependent: bool,
  bres        : Types.SigBuilderResult,
  p           : *const lib.Provider,
) !?*model.Symbol {
  const ret = try ctx.global().create(model.Symbol);
  ret.defined_at = model.Position.intrinsic();
  ret.name = name;
  if (try lib.extFunc(ctx, name, bres, ns_dependent, p)) |func| {
    func.name = ret;
    ret.data = .{.func = func};
    return ret;
  } else {
    ctx.global().destroy(ret);
    return null;
  }
}

const Impl = lib.Provider.Wrapper(struct {
  /// \magic defines the functions implicitly available in every namespace.
  pub fn magic(
    intpr: *Interpreter,
    pos  : model.Position,
    ns   : u15,
    arg  : *model.Node,
  ) nyarna.Error!*model.Node {
    var collector = DefCollector{.dt = intpr.ctx.types().definition()};
    try collector.collect(arg, intpr);
    try collector.allocate(intpr.allocator());
    try collector.append(arg, intpr, false, intpr.node_gen);
    const decls = collector.finish();

    const namespace = intpr.namespace(ns);
    for (decls) |decl| {
      switch (decl.content.data) {
        .gen_concat, .gen_enum, .gen_intersection, .gen_list, .gen_map,
        .gen_numeric, .gen_optional, .gen_sequence, .gen_prototype, .gen_record,
        .gen_textual, .gen_unique =>
          intpr.ctx.logger.TypeInMagic(decl.node().pos),
        .funcgen => intpr.ctx.logger.NyFuncInMagic(decl.node().pos),
        .builtingen => |*bg| {
          if (try intpr.tryInterpretBuiltin(bg, .{.kind = .intermediate})) {
            const ret_type = switch (
              (try intpr.ctx.evaluate(bg.returns.expr)).data
            ) {
              .poison => continue,
              .@"type" => |tv| tv.t,
              else => unreachable,
            };
            const locations = &bg.params.resolved.locations;
            var finder =
              nyarna.Types.CallableReprFinder.init(intpr.ctx.types());
            if (
              !(try intpr.processLocations(
                locations, .{.kind = .final}, &finder))
            ) continue;
            const finder_res = try finder.finish(ret_type, false);
            var builder = try Types.SigBuilder.init(
              intpr.ctx, locations.len, ret_type,
              finder_res.needs_different_repr);
            for (locations.*) |loc| try builder.push(loc.value);
            const builder_res = builder.finish();

            const sym = (
              try extFuncSymbol(
                intpr.ctx, try intpr.ctx.global().dupe(u8, decl.name.content),
                true, builder_res, &system.instance.provider)
            ) orelse continue;
            sym.defined_at = decl.name.node().pos;
            try registerMagicFunc(intpr, namespace, sym);
          }
        },
        else => intpr.ctx.logger.EntityCannotBeNamed(decl.node().pos),
      }
    }
    return intpr.node_gen.void(pos);
  }

  /// \predefine establishes the given native symbols in the current
  /// namespace. These are needed for defining the symbols of system.ny and are
  /// overridden by their proper definitions later.
  pub fn predefine(
    intpr: *Interpreter,
    pos  : model.Position,
    ns   : u15,
    names: *model.Node,
  ) nyarna.Error!*model.Node {
    const items = try intpr.node_gen.toVarargsItemList(names);
    const namespace = intpr.namespace(ns);
    items: for (items, 0..) |item, index| {
      const name = predefineArgName(item.node) orelse {
        intpr.ctx.logger.InvalidPredefineArg(
          item.node.pos, "must be a plain name");
        continue;
      };
      for (items[0..index]) |prev| {
        const prev_name = predefineArgName(prev.node) orelse continue;
        if (std.mem.eql(u8, name, prev_name)) {
          intpr.ctx.logger.DuplicateSymbolName(
            name, item.node.pos, prev.node.pos);
          continue :items;
        }
      }
      const sym = (
        try predefinedSymbol(intpr.ctx, name, item.node.pos)
      ) orelse {
        intpr.ctx.logger.UnknownPredefinedSymbol(item.node.pos, name);
        continue;
      };
      _ = try namespace.tryRegister(intpr, sym);
    }
    return intpr.node_gen.void(pos);
  }

  pub fn unique(
    intpr        : *Interpreter,
    pos          : model.Position,
    constr_params: ?*model.Node,
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.tgUnique(pos, constr_params)).node();
  }

  pub fn prototype(
    intpr      : *Interpreter,
    pos        : model.Position,
    _          : u15,
    params     : *model.Node,
    constructor: ?*model.Node,
    funcs      : ?*model.Node,
    types      : ?*model.Node,
  ) nyarna.Error!*model.Node {
    return (
      try intpr.node_gen.tgPrototype(pos, params, constructor, funcs, types)
    ).node();
  }
});

fn predefineArgName(node: *model.Node) ?[]const u8 {
  return switch (node.data) {
    .literal => |*lit| if (lit.kind == .text) lit.content else null,
    else     => null,
  };
}

fn typeSymbol(
  ctx : Context,
  name: []const u8,
  pos : model.Position,
  t   : model.Type,
) !*model.Symbol {
  const ret = try ctx.global().create(model.Symbol);
  ret.* = model.Symbol{
    .defined_at = pos,
    .name = name,
    .data = .{.@"type" = t},
    .parent_type = null,
  };
  return ret;
}

fn prototypeSymbol(
  ctx : Context,
  name: []const u8,
  pos : model.Position,
  pt  : model.Prototype,
) !*model.Symbol {
  const ret = try ctx.global().create(model.Symbol);
  ret.* = model.Symbol{
    .defined_at = pos,
    .name = name,
    .data = .{.prototype = pt},
    .parent_type = null,
  };
  return ret;
}

fn prototypeConstructor(
  ctx : Context,
  name: []const u8,
  bres: Types.SigBuilderResult,
) !Types.Constructor {
  const prototypes = constructors.Prototypes.init();
  return Types.Constructor{
    .callable = try bres.createCallable(ctx.global(), .prototype),
    .impl_index = (try lib.registerExtImpl(
      ctx, &prototypes.provider, name, bres.sig.isKeyword())).?,
  };
}

fn locationBlock(ctx: Context) !*model.Value.BlockHeader {
  const loc_syntax = // zig 0.9.0 crashes when inlining this
    model.BlockConfig.SyntaxDef{.pos = model.Position.intrinsic(), .index = 0};
  return try ctx.values.blockHeader(
    model.Position.intrinsic(), model.BlockConfig{
      .syntax = loc_syntax,
      .map = &.{},
      .off_colon = null,
      .off_comment = null,
      .full_ast = null,
    }, null);
}

fn definitionBlock(ctx: Context) !*model.Value.BlockHeader {
  const def_syntax = // zig 0.9.0 crashes when inlining this
    model.BlockConfig.SyntaxDef{.pos = model.Position.intrinsic(), .index = 1};
  return try ctx.values.blockHeader(
    model.Position.intrinsic(), model.BlockConfig{
      .syntax = def_syntax,
      .map = &.{},
      .off_colon = null,
      .off_comment = null,
      .full_ast = null,
    }, null);
}

/// creates the native symbol with the given name that is to be predefined in
/// system.ny via \predefine at the given position. returns null if there is
/// no predefinable symbol with that name.
fn predefinedSymbol(
  ctx : Context,
  name: []const u8,
  pos : model.Position,
) !?*model.Symbol {
  const t = ctx.types();
  const at = model.Position.predefined(pos);
  // the symbols' names must be allocated globally, so use the literals.
  inline for (.{
    .{"Ast", t.ast()}, .{"FrameRoot", t.frameRoot()}, .{"Type", t.@"type"()},
  }) |entry| {
    if (std.mem.eql(u8, name, entry.@"0")) {
      return try typeSymbol(ctx, entry.@"0", at, entry.@"1");
    }
  }
  inline for (.{.{"List", .list}, .{"Optional", .optional}}) |entry| {
    if (std.mem.eql(u8, name, entry.@"0")) {
      // the prototype gets called before it is properly defined, so we also
      // need to register its constructor.
      var b = try Types.SigBuilder.init(ctx, 1, t.ast(), false);
      try b.push((try ctx.values.intrinsicLoc("inner", t.ast())).withPrimary(
        model.Position.intrinsic()));
      @field(t.constructors.prototypes, @tagName(entry.@"1")) =
        try prototypeConstructor(ctx, entry.@"0", b.finish());
      return try prototypeSymbol(ctx, entry.@"0", at, entry.@"1");
    }
  }
  if (std.mem.eql(u8, name, "keyword")) {
    var b = try Types.SigBuilder.init(ctx, 1, t.ast(), false);
    try b.push((try ctx.values.intrinsicLoc("params", t.ast())).withPrimary(
      model.Position.intrinsic()).withHeader(try locationBlock(ctx)));
    const sym = (
      try extFuncSymbol(
        ctx, "keyword", false, b.finish(), &system.instance.provider)
    ).?;
    sym.defined_at = at;
    return sym;
  }
  return null;
}

/// magicModule creates and returns the module that is to be loaded in order to
/// interpret system.ny.
pub fn magicModule(ctx: Context) !*model.Module {
  const module = try ctx.global().create(model.Module);
  module.* = .{
    .root = null,
    .symbols = try ctx.global().alloc(*model.Symbol, 4),
    .standalone = false,
    .schema = null,
  };
  var index: usize = 0;

  const impl = Impl.init();
  const t = ctx.types();
  var b: Types.SigBuilder = undefined;

  const location_block   = try locationBlock(ctx);
  const definition_block = try definitionBlock(ctx);

  b = try Types.SigBuilder.init(ctx, 1, t.ast(), false);
  try b.push((
    try ctx.values.intrinsicLoc("names", (try t.list(t.ast())).?)
  ).withVarargs(model.Position.intrinsic()));
  module.symbols[index] =
    (try extFuncSymbol(ctx, "predefine", true, b.finish(), &impl.provider)).?;
  index += 1;

  b = try Types.SigBuilder.init(ctx, 1, t.ast(), false);
  try b.push(
    (try ctx.values.intrinsicLoc("decls", ctx.types().ast())).withPrimary(
      model.Position.intrinsic()).withHeader(definition_block));
  module.symbols[index] =
    (try extFuncSymbol(ctx, "magic", true, b.finish(), &impl.provider)).?;
  index += 1;

  b = try Types.SigBuilder.init(ctx, 1, t.ast(), false);
  try b.push((try ctx.values.intrinsicLoc(
    "constrParams", (try ctx.types().optional(t.ast())).?
  )).withPrimary(model.Position.intrinsic()).withHeader(location_block));
  module.symbols[index] = (
    try extFuncSymbol(ctx, "unique", false, b.finish(), &impl.provider)
  ).?;
  index += 1;

  b = try Types.SigBuilder.init(ctx, 4, t.ast(), false);
  try b.push((try ctx.values.intrinsicLoc("params", t.ast())).withPrimary(
    model.Position.intrinsic()).withHeader(location_block));
  try b.push((try ctx.values.intrinsicLoc(
    "constructor", (try t.optional(t.ast())).?)).withHeader(location_block));
  try b.push((
    try ctx.values.intrinsicLoc("funcs", (try t.optional(t.ast())).?)
  ).withHeader(definition_block));
  try b.push((
    try ctx.values.intrinsicLoc("types", (try t.optional(t.ast())).?)
  ).withHeader(location_block));
  module.symbols[index] = (
    try extFuncSymbol(ctx, "prototype", true, b.finish(), &impl.provider)
  ).?;
  index += 1;

  std.debug.assert(index == module.symbols.len);

  return module;
}
