const std = @import("std");
const lib = @import("../lib.zig");

const constructors    = @import("constructors.zig");
const CycleResolution = @import("../Interpreter/CycleResolution.zig");
const DefCollector    = @import("../Interpreter/DefCollector.zig");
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
  ret.* = .{
    .defined_at = model.Position.intrinsic(),
    .name       = name,
    .data       = undefined,
  };
  switch (
    try lib.extFunc(
      ctx, name, bres, ns_dependent, p, model.Position.intrinsic())
  ) {
    .found => |func| {
      func.name = ret;
      ret.data = .{.func = func};
      return ret;
    },
    .unknown, .mismatch => {
      ctx.global().destroy(ret);
      return null;
    },
  }
}

const Impl = lib.Provider.Wrapper(struct {
  /// \allNamespaces defines the functions implicitly available in every
  /// namespace.
  pub fn allNamespaces(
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
        .gen_concat, .gen_dimension, .gen_enum, .gen_intersection, .gen_list,
        .gen_map, .gen_numeric, .gen_optional, .gen_sequence, .gen_prototype,
        .gen_record, .gen_textual, .gen_unique =>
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

  /// \magic(predef=…) establishes the symbols given in `predef` in the
  /// current namespace before its content is parsed, see `predefine()`, which
  /// the parser calls when the primary block starts. At the end of the call,
  /// there is nothing left to do: the result is the content.
  pub fn magic(
    intpr  : *Interpreter,
    pos    : model.Position,
    predef : *model.Node,
    content: *model.Node,
  ) nyarna.Error!*model.Node {
    _ = intpr; _ = pos; _ = predef;
    return content;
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
  ) nyarna.Error!*model.Node {
    return (try intpr.node_gen.tgPrototype(pos, params, constructor)).node();
  }

  /// \protosyms declares the symbols that exist in the namespace of every
  /// instance of the given prototype: functions via \builtin and types via
  /// \builtinType.
  pub fn protosyms(
    intpr: *Interpreter,
    pos  : model.Position,
    ns   : u15,
    proto: *model.Node,
    defs : *model.Node,
  ) nyarna.Error!*model.Node {
    const kind = (
      try prototypeArg(intpr, proto)
    ) orelse return intpr.node_gen.void(pos);
    const types = intpr.ctx.types();
    const pt = types.prototypeSyms(kind);
    if (pt.declared_at) |prev| {
      intpr.ctx.logger.DuplicateProtosyms(kind.name(), pos, prev);
      return intpr.node_gen.void(pos);
    }
    pt.declared_at = pos;

    // the symbols may reference the prototype's variables.
    const mark = try intpr.markSyms();
    defer intpr.resetSyms(mark);
    try CycleResolution.registerPrototypeVars(
      intpr, intpr.namespace(ns), pt, kind);

    var collector = DefCollector{.dt = types.definition()};
    try collector.collect(defs, intpr);
    try collector.allocate(intpr.allocator());
    try collector.append(defs, intpr, false, intpr.node_gen);
    const decls = collector.finish();

    for (decls) |decl| switch (decl.content.data) {
      .unresolved_call, .unresolved_symref => {
        if (
          try intpr.tryInterpret(decl.content, .{.kind = .intermediate})
        ) |expr| {
          decl.content.data = .{.expression = expr};
        } else {
          // cannot be resolved, force error generation.
          const res = try intpr.interpret(decl.content);
          decl.content.data = .{.expression = res};
        }
      },
      else => {},
    };

    var funcs: std.ArrayList(Types.PrototypeSyms.FuncItem) = .empty;
    var mtypes: std.ArrayList(Types.PrototypeSyms.TypeItem) = .empty;
    var names: std.StringHashMapUnmanaged(model.Position) = .empty;
    var seen_accessors: [4]?model.Position = @splat(null);
    for (decls) |decl| {
      const name = decl.name.content;
      const name_pos = decl.name.node().pos;
      const res = try names.getOrPut(intpr.allocator(), name);
      if (res.found_existing) {
        intpr.ctx.logger.DuplicateSymbolName(name, name_pos, res.value_ptr.*);
        continue;
      }
      res.value_ptr.* = name_pos;
      const impl_name =
        try intpr.allocator().print("{s}::{s}", .{kind.name(), name});
      switch (decl.content.data) {
        .builtingen => |*bg| if (
          try intpr.tryInterpretBuiltin(bg, .{.kind = .intermediate})
        ) {
          const impl_index = switch (
            try lib.registerExtImpl(
              intpr.ctx, intpr.builtin_provider.?, impl_name, false,
              bg.params.resolved.locations.len, name_pos)
          ) {
            .found    => |index| index,
            .unknown  => {
              intpr.ctx.logger.UnknownBuiltin(name_pos, impl_name);
              continue;
            },
            .mismatch => continue,
          };
          try funcs.append(intpr.ctx.global(), .{
            .name       = try symbolName(intpr, name, name_pos),
            .params     = try CycleResolution.genParams(
              intpr, bg.params.resolved.locations),
            .returns    = bg.returns.expr,
            .impl_index = impl_index,
            .accessor   = declAccessor(decl),
          });
          if (declAccessor(decl) != .none) {
            const acc_kind = declAccessor(decl);
            const acc_pos = decl.getter orelse decl.setter orelse
              decl.invariant.?;
            if (seen_accessors[@intFromEnum(acc_kind)]) |prev| {
              intpr.ctx.logger.DuplicateAccessor(name, acc_pos, prev);
              funcs.items[funcs.items.len - 1].accessor = .none;
            } else seen_accessors[@intFromEnum(acc_kind)] = acc_pos;
          }
        } else {
          _ = try intpr.tryInterpretBuiltin(bg, .{.kind = .final});
        },
        .builtin_type => |*bt| {
          const impl = lib.system.memberTypeImpl(impl_name) orelse {
            intpr.ctx.logger.UnknownMemberType(name_pos, impl_name);
            continue;
          };
          try mtypes.append(intpr.ctx.global(), .{
            .name  = try symbolName(intpr, name, name_pos),
            .proto = bt.proto,
            .impl  = impl,
          });
        },
        .expression => |expr| if (!expr.expected_type.isNamed(.poison)) {
          intpr.ctx.logger.IllegalContentInProtosyms(decl.node().pos);
        },
        else => intpr.ctx.logger.IllegalContentInProtosyms(decl.node().pos),
      }
    }
    pt.setFuncs(funcs.items);
    pt.types = mtypes.items;
    return intpr.node_gen.void(pos);
  }

  /// \builtinType declares a type in \protosyms that is created by the
  /// implementation for each instance of the prototype. The given prototype is
  /// the one the declared type is an instance of.
  pub fn builtinType(
    intpr: *Interpreter,
    pos  : model.Position,
    proto: *model.Node,
  ) nyarna.Error!*model.Node {
    const kind = (
      try prototypeArg(intpr, proto)
    ) orelse return intpr.node_gen.poison(pos);
    return (try intpr.node_gen.builtinType(pos, kind)).node();
  }
});

fn declAccessor(decl: *const model.Node.Definition) model.Symbol.Accessor {
  return if (decl.getter != null) .getter
  else if (decl.setter != null) .setter
  else if (decl.invariant != null) .invariant
  else .none;
}

/// the name of a symbol declared via \protosyms, as globally allocated value.
fn symbolName(
  intpr: *Interpreter,
  name : []const u8,
  pos  : model.Position,
) !*model.Value.TextScalar {
  return try intpr.ctx.values.textScalar(
    pos, intpr.ctx.types().literal(), try intpr.ctx.global().dupe(u8, name));
}

/// interprets the given argument, which must reference a prototype.
/// A reference to a prototype is typed by its constructor so that it can be
/// called, therefore the parameter cannot simply be typed as Prototype.
fn prototypeArg(intpr: *Interpreter, node: *model.Node) !?model.Prototype {
  const expr = try intpr.interpret(node);
  switch ((try intpr.ctx.evaluate(expr)).data) {
    .prototype => |pv| return pv.pt,
    .poison    => return null,
    else => {
      intpr.ctx.logger.ExpectedExprOfTypeXGotY(&.{
        expr.expected_type.at(expr.pos), intpr.ctx.types().prototype().predef()
      });
      return null;
    },
  }
}

/// establishes the given native symbols in the namespace `ns`. These are
/// needed for defining the symbols of system.ny and are overridden by their
/// proper definitions later. `names` is the list of the symbols given to the
/// parameter `predef` of `\magic`. This is called by the parser as soon as the
/// primary block of `\magic` starts (`Mapper.ToSignature.primaryStarted`),
/// since the content of the block can only be parsed if these symbols exist.
pub fn predefine(
  intpr: *Interpreter,
  ns   : u15,
  names: *model.Node,
) !void {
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
}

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
    .impl_index = switch (
      try lib.registerExtImpl(
        ctx, &prototypes.provider, name, bres.sig.isKeyword(),
        bres.sig.parameters.len, model.Position.intrinsic())
    ) {
      .found => |index| index,
      // signature is built natively and matches the implementation.
      .unknown, .mismatch => unreachable,
    },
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
/// system.ny via \magic at the given position. returns null if there is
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
  if (std.mem.eql(u8, name, "HashMap")) {
    // like for List and Optional, the constructor of the prototype is used
    // before the prototype is properly defined. The constructor of its
    // instances (which is what makes it necessary to predefine HashMap) is
    // set when the prototype is properly defined.
    var b = try Types.SigBuilder.init(ctx, 2, t.ast(), false);
    try b.push(try ctx.values.intrinsicLoc("key", t.ast()));
    try b.push(try ctx.values.intrinsicLoc("value", t.ast()));
    t.constructors.prototypes.hashmap =
      try prototypeConstructor(ctx, "HashMap", b.finish());
    return try prototypeSymbol(ctx, "HashMap", at, .hashmap);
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
    .symbols = try ctx.global().alloc(*model.Symbol, 6),
    .standalone = false,
    .schema = null,
  };
  var index: usize = 0;

  const impl = Impl.init();
  const t = ctx.types();
  var b: Types.SigBuilder = undefined;

  const location_block   = try locationBlock(ctx);
  const definition_block = try definitionBlock(ctx);

  b = try Types.SigBuilder.init(ctx, 2, t.ast(), false);
  try b.push((
    try ctx.values.intrinsicLoc("predef", (try t.list(t.ast())).?)
  ).withVarargs(model.Position.intrinsic()));
  try b.push(
    (try ctx.values.intrinsicLoc("content", t.ast())).withPrimary(
      model.Position.intrinsic()));
  module.symbols[index] =
    (try extFuncSymbol(ctx, "magic", false, b.finish(), &impl.provider)).?;
  // the parser needs to find calls of this keyword, see
  // `Mapper.ToSignature.primaryStarted`.
  ctx.data.system_keywords.magic =
    module.symbols[index].data.func.data.ext.impl_index;
  index += 1;

  b = try Types.SigBuilder.init(ctx, 1, t.ast(), false);
  try b.push(
    (try ctx.values.intrinsicLoc("decls", ctx.types().ast())).withPrimary(
      model.Position.intrinsic()).withHeader(definition_block));
  module.symbols[index] = (
    try extFuncSymbol(ctx, "allNamespaces", true, b.finish(), &impl.provider)
  ).?;
  index += 1;

  b = try Types.SigBuilder.init(ctx, 1, t.ast(), false);
  try b.push((try ctx.values.intrinsicLoc(
    "constrParams", (try ctx.types().optional(t.ast())).?
  )).withPrimary(model.Position.intrinsic()).withHeader(location_block));
  module.symbols[index] = (
    try extFuncSymbol(ctx, "unique", false, b.finish(), &impl.provider)
  ).?;
  index += 1;

  b = try Types.SigBuilder.init(ctx, 2, t.ast(), false);
  try b.push((try ctx.values.intrinsicLoc("params", t.ast())).withPrimary(
    model.Position.intrinsic()).withHeader(location_block));
  try b.push((try ctx.values.intrinsicLoc(
    "constructor", (try t.optional(t.ast())).?)).withHeader(location_block));
  module.symbols[index] = (
    try extFuncSymbol(ctx, "prototype", true, b.finish(), &impl.provider)
  ).?;
  index += 1;

  b = try Types.SigBuilder.init(ctx, 2, t.ast(), false);
  try b.push(try ctx.values.intrinsicLoc("proto", t.ast()));
  try b.push(
    (try ctx.values.intrinsicLoc("defs", t.ast())).withPrimary(
      model.Position.intrinsic()).withHeader(definition_block));
  module.symbols[index] = (
    try extFuncSymbol(ctx, "protosyms", true, b.finish(), &impl.provider)
  ).?;
  index += 1;

  b = try Types.SigBuilder.init(ctx, 1, t.ast(), false);
  try b.push(try ctx.values.intrinsicLoc("proto", t.ast()));
  module.symbols[index] = (
    try extFuncSymbol(ctx, "builtinType", false, b.finish(), &impl.provider)
  ).?;
  index += 1;

  std.debug.assert(index == module.symbols.len);

  return module;
}
