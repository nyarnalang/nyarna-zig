//! A graph.Processor that handles cyclic symbol definitions.
//! Used for processing \declare, \SchemaDef, \SchemaExt and \backend nodes.

const std = @import("std");

const DefCollector = @import("DefCollector.zig");
const graph        = @import("graph.zig");
const nyarna       = @import("../../nyarna.zig");
const Resolver     = @import("Resolver.zig");

const Interpreter = nyarna.Interpreter;
const lib         = nyarna.lib;
const model       = nyarna.model;

const CycleResolution = @This();

fn isPrototype(ef: *model.Symbol.ExtFunc) bool {
  return ef.callable.kind == .prototype;
}

fn subjectIsType(uacc: *model.Node.UnresolvedAccess, t: model.Type) bool {
  return switch (uacc.subject.data) {
    .resolved_symref => |*rsym| switch (rsym.sym.data) {
      .@"type" => |st| st.eql(t),
      else => false,
    },
    .expression => |expr| switch (expr.data) {
      .value => |val| switch (val.data) {
        .@"type" => |tval| tval.t.eql(t),
        else => false,
      },
      else => false,
    },
    else => false,
  };
}

/// A Resolver.Context that resolves symbol references to type symbols
/// within the same \declare call. The referenced types are unfinished and must
/// only be used to construct types, never be called or used as value while this
/// context is active.
const TypeResolver = struct {
  ctx     : Resolver.Context,
  dres    : *CycleResolution,
  worklist: std.ArrayList(*model.Node) = .empty,
  ns_data : *Interpreter.Namespace,

  fn init(dres: *CycleResolution, ns: *Interpreter.Namespace) TypeResolver {
    return .{
      .dres = dres,
      .ctx = .{
        .resolveNameFn = linkTypes,
        .target = dres.in,
      },
      .ns_data = ns,
    };
  }

  fn uStruct(gen: anytype) Resolver.Context.Result {
    return .{.unfinished_type = .{.structural = gen.generated.?}};
  }

  fn linkTypes(
    ctx     : *Resolver.Context,
    name    : []const u8,
    name_pos: model.Position,
  ) nyarna.Error!Resolver.Context.Result {
    const self: *TypeResolver = @fieldParentPtr("ctx", ctx);
    for (self.dres.defs) |def| {
      if (std.mem.eql(u8, def.name.content, name)) {
        try self.process(def);
        switch (def.content.data) {
          .gen_concat       => |*gc| return uStruct(gc),
          .gen_intersection => |*gi| return uStruct(gi),
          .gen_list         => |*gl| return uStruct(gl),
          .gen_map          => |*gm| return uStruct(gm),
          .gen_optional     => |*go| return uStruct(go),
          .gen_sequence     => |*gp| return uStruct(gp),
          .gen_record       => |*gr| return Resolver.Context.Result{
            .unfinished_type = .{
              .named = gr.generated orelse std.debug.panic(
                "{f}: reference to type '{s}' " ++
                "that should have been allocated but wasn't",
                .{name_pos.formatter(), name}),
            },
          },
          .gen_unique => |*gu| return Resolver.Context.Result{
            .unfinished_type = gu.generated,
          },
          .builtingen, .funcgen, .gen_prototype => {
            self.dres.intpr.ctx.logger.NotAType(name_pos);
            return Resolver.Context.Result.failed;
          },
          .expression => |expr| switch (expr.data) {
            .poison => return Resolver.Context.Result.failed,
            .value => |value| switch (value.data) {
              .poison => return Resolver.Context.Result.failed,
              .@"type" => |vt| {
                return Resolver.Context.Result{
                  .unfinished_type = vt.t,
                };
              },
              else => {
                const tt = self.dres.intpr.ctx.types().@"type"();
                self.dres.intpr.ctx.logger.ExpectedExprOfTypeXGotY(
                  &.{expr.expected_type.at(expr.pos), tt.predef()});
                return Resolver.Context.Result.failed;
              }
            },
            else => unreachable,
          },
          .poison => return Resolver.Context.Result.failed,
          else => unreachable,
        }
      }
    }
    return Resolver.Context.Result.unknown;
  }

  fn process(self: *TypeResolver, def: *model.Node.Definition) !void {
    switch (def.content.data) {
      .expression, .poison, .gen_record, .gen_unique, .funcgen => return,
      .gen_concat, .gen_intersection, .gen_list, .gen_map, .gen_numeric,
      .gen_optional, .gen_sequence, .gen_prototype => {},
      else => std.debug.panic(
        "{f}: unexpected definition content: {s}", .{
          def.content.pos.formatter(), @tagName(def.content.data)
        }),
    }
    for (self.worklist.items, 0..) |wli, index| if (wli == def.content) {
      const pos_list = try self.dres.intpr.allocator().alloc(
        model.Position, self.worklist.items.len - index - 1);
      for (pos_list, 0..) |*item, pindex| {
        item.* = self.worklist.items[self.worklist.items.len - 1 - pindex].pos;
      }
      self.dres.intpr.ctx.logger.CircularType(def.content.pos, pos_list);
      def.content.data = .poison;
      return;
    };
    try self.worklist.append(self.dres.intpr.allocator(), def.content);
    defer _ = self.worklist.pop();

    const sym = if (try self.dres.intpr.tryInterpret(def.content,
        .{.kind = .final, .resolve_ctx = &self.ctx})) |expr| blk: {
      const value = try self.dres.intpr.ctx.evaluate(expr);
      switch (value.data) {
        .poison => {
          def.content.data = .poison;
          break :blk try self.dres.genSym(def.name, .poison, def.public);
        },
        .@"type" => {
          def.content.data = .{
            .expression = try self.dres.intpr.ctx.createValueExpr(value),
          };
          break :blk try self.dres.genSymFromValue(def.name, value, def.public);
        },
        else => unreachable,
      }
    } else blk: {
      def.content.data = .poison;
      break :blk try self.dres.genSym(def.name, .poison, def.public);
    };
    _ = try self.ns_data.tryRegister(self.dres.intpr, sym);
  }
};

/// A Resolver.Context that returns the current return type of a
/// referenced, unfinished function. That type must only be used to calculate
/// the return type of other unfinished functions. Only when a fixpoint is
/// reached will the calculated type become the definite return type of the
/// function.
const FixpointContext = struct {
  ctx: Resolver.Context,
  dres: *CycleResolution,

  fn init(dres: *CycleResolution) FixpointContext {
    return .{
      .dres = dres,
      .ctx = .{
        .resolveNameFn = funcReturns,
        .target = dres.in,
      },
    };
  }

  fn funcReturns(
    ctx     : *Resolver.Context,
    name    : []const u8,
    name_pos: model.Position,
  ) nyarna.Error!Resolver.Context.Result {
    const self: *TypeResolver = @fieldParentPtr("ctx", ctx);
    for (self.dres.defs) |def| {
      if (std.mem.eql(u8, def.name.content, name)) {
        switch (def.content.data) {
          .gen_record => |*gr| return Resolver.Context.Result{
            .unfinished_record = .{.named = gr.generated.?},
          },
          .funcgen => |*fgen| return Resolver.Context.Result{
            .unfinished_function = fgen.cur_returns,
          },
          .matcher => |*matcher| return Resolver.Context.Result{
            .unfinished_function = matcher.cur_returns,
          },
          // types other than gen_record are guaranteed to have been
          // constructed at this point since they can't contain default
          // expressions which would reference sibling functions.
          else => unreachable,
        }
      }
    }
    self.dres.intpr.ctx.logger.UnknownSymbol(name_pos, name);
    return Resolver.Context.Result.failed;
  }

  fn probeFunc(fc: *FixpointContext, fgen: *model.Node.Funcgen) !bool {
    // macros are keywords, their return type is Ast and not inferred.
    if (fgen.is_macro) return false;
    const new_type = if (fgen.returns) |returns| blk: {
      const expr = try fc.dres.intpr.interpret(returns);
      const val = try fc.dres.intpr.ctx.evaluate(expr);
      switch (val.data) {
        .poison => break :blk fc.dres.intpr.ctx.types().poison(),
        .@"type" => |*tval| break :blk tval.t,
        else => unreachable,
      }
    } else if (
      try fc.dres.intpr.probeType(
        fgen.body, .{.kind = .intermediate, .resolve_ctx = &fc.ctx}, false)
    ) |body_type| (
      try fc.dres.intpr.inferredReturnType(body_type)
    ) else blk: {
        // this happens if there are still unknown symbols in the function
        // body. These are errors since everything resolvable has been
        // resolved at this point. we call interpret solely for issuing error
        // messages.
        const logger = fc.dres.intpr.ctx.logger;
        const errors_before = logger.count;
        _ = try fc.dres.intpr.tryInterpret(
          fgen.body, .{.kind = .final, .resolve_ctx = &fc.ctx});
        // if interpreting the body didn't yield an error, there is a bug
        // somewhere: the type of the body must be known, but isn't. Don't let
        // the function silently become poison.
        if (logger.count == errors_before) logger.InternalError(
          fgen.body.pos, "the return type of a function body could not " ++
          "be determined, but no error has been reported for it");
        fgen.body.data = .poison;
        break :blk fc.dres.intpr.ctx.types().poison();
      };
    if (new_type.eql(fgen.cur_returns)) {
      return false;
    } else {
      fgen.cur_returns = new_type;
      return true;
    }
  }

  fn probeMatcher(fc: *FixpointContext, matcher: *model.Node.Matcher) !bool {
    // the type of the subject must be known for a `generic` branch.
    const input_type = (
      try fc.dres.intpr.prepareMatcher(matcher, .{
        .kind = .intermediate, .resolve_ctx = &fc.ctx,
      })
    ) orelse return false;
    if (input_type.isNamed(.poison)) return false;
    const new_type = if (
      try fc.dres.intpr.probeType(matcher.body.node(), .{
        .kind = .intermediate, .resolve_ctx = &fc.ctx,
      }, false)
    ) |body_type| (
      try fc.dres.intpr.inferredReturnType(body_type)
    ) else blk: {
      // like for functions, this happens if there are still unknown symbols in
      // the body, which are errors at this point. we call tryInterpret solely
      // for issuing error messages.
      const logger = fc.dres.intpr.ctx.logger;
      const errors_before = logger.count;
      _ = try fc.dres.intpr.tryInterpret(
        matcher.body.node(), .{.kind = .final, .resolve_ctx = &fc.ctx});
      // if no error has been issued, there is a bug somewhere: the type of the
      // body must be known, but isn't. Don't let the matcher silently become
      // poison.
      if (logger.count == errors_before) logger.InternalError(
        matcher.body.node().pos, "the return type of a matcher body could " ++
        "not be determined, but no error has been reported for it");
      break :blk fc.dres.intpr.ctx.types().poison();
    };
    if (new_type.eql(matcher.cur_returns)) {
      return false;
    } else {
      matcher.cur_returns = new_type;
      return true;
    }
  }
};


const Processor = graph.Processor(*CycleResolution);

defs             : []*model.Node.Definition,
processor        : Processor,
dep_discovery_ctx: Resolver.Context,
intpr            : *Interpreter,
in               : Resolver.Context.Target,

/// name of the node holding the relations block. It is not a valid
/// identifier, so that symbol references never resolve to it.
const relations_name = ":relations";

/// `relations`, if given, is a relations node. It is processed as additional
/// node in the dependency graph, which depends on the dimensions it
/// references. \mult and \div depend on it.
pub fn create(
  intpr    : *Interpreter,
  defs     : []*model.Node.Definition,
  ns       : u15,
  parent   : ?model.Type,
  relations: ?*model.Node,
) !*CycleResolution {
  const in: Resolver.Context.Target =
    if (parent) |ptype| .{.t = ptype} else .{.ns = ns};
  for (defs) |def| {
    if (def.merge) |pos| {
      intpr.ctx.logger.MergeNotAllowedHere(pos);
      def.merge = null;
    }
  }
  const all_defs = if (relations) |rnode| blk: {
    const ret =
      try intpr.allocator().alloc(*model.Node.Definition, defs.len + 1);
    @memcpy(ret[0..defs.len], defs);
    ret[defs.len] = try intpr.node_gen.definition(rnode.pos, .{
      .name    = try intpr.node_gen.literal(rnode.pos, .text, relations_name),
      .content = rnode,
      .merge   = null,
      .public  = false,
    });
    break :blk ret;
  } else defs;
  const res = try intpr.allocator().create(CycleResolution);
  res.* = .{
    .defs              = all_defs,
    .processor         = try Processor.init(intpr.allocator(), res),
    .dep_discovery_ctx = .{
      .resolveNameFn = discoverDependencies,
      .target        = in,
      .relations     = if (relations != null) @intCast(defs.len) else null,
    },
    .intpr = intpr,
    .in    = in,
  };
  return res;
}

fn createStructural(self: *CycleResolution, gen: anytype) !void {
  gen.generated = try self.intpr.ctx.global().create(model.Type.Structural);
}

fn genSym(
  self   : *CycleResolution,
  name   : *model.Node.Literal,
  content: model.Symbol.Data,
  publish: bool,
) !*model.Symbol {
  const sym = try self.intpr.ctx.global().create(model.Symbol);
  sym.* = .{
    .defined_at  = name.node().pos,
    .name        = try self.intpr.ctx.global().dupe(u8, name.content),
    .data        = content,
    .parent_type = switch (self.in) {
      .t  => |t| t,
      .ns => null,
    },
  };
  if (publish) {
    try self.intpr.loader.public_syms.append(self.intpr.ctx.global(), sym);
  }
  return sym;
}

fn genSymFromValue(
  self   : *CycleResolution,
  name   : *model.Node.Literal,
  value  : *model.Value,
  publish: bool,
) !*model.Symbol {
  switch (value.data) {
    .@"type" => |tref| {
      const sym = try self.genSym(name, .{.@"type" = tref.t}, publish);
      switch (tref.t) {
        .named => |named| if (named.name != .symbol) {
          named.name = .{.symbol = sym};
        },
        else => {},
      }
      return sym;
    },
    .funcref => |fref| {
      const sym = try self.genSym(name, .{.func = fref.func}, publish);
      if (fref.func.name == null) {fref.func.name = sym;}
      return sym;
    },
    .poison => return try self.genSym(name, .poison, publish),
    else => {
      self.intpr.ctx.logger.EntityCannotBeNamed(value.origin);
      return try self.genSym(name, .poison, publish);
    },
  }
}

fn genConstructor(
  self    : *CycleResolution,
  def     : *model.Node.Definition,
  params  : *model.locations.List(void),
  ret_type: model.Type,
  provider: *const lib.Provider,
  ctx     : ?*Resolver.Context,
) !?nyarna.Types.Constructor {
  if (
    (try self.intpr.tryInterpretLocationsList(
      params, .{.kind = .final, .resolve_ctx = ctx}))
  ) {
    var finder = nyarna.Types.CallableReprFinder.init(self.intpr.ctx.types());
    if (
      !(try self.intpr.processLocations(
        &params.resolved.locations, .{.kind = .final}, &finder)
      )
    ) return null;

    const finder_res = try finder.finish(ret_type, true);
    var builder = try nyarna.Types.SigBuilder.init(
      self.intpr.ctx, params.resolved.locations.len, ret_type,
      finder_res.needs_different_repr);
    for (params.resolved.locations) |loc| try builder.push(loc.value);
    const builder_res = builder.finish();

    const index = switch (
      try lib.registerExtImpl(
        self.intpr.ctx, provider, def.name.content,
        builder_res.sig.isKeyword(), builder_res.sig.parameters.len,
        def.name.node().pos)
    ) {
      .found    => |i| i,
      .unknown  => {
        self.intpr.ctx.logger.DoesntHaveConstructor(
          def.name.node().pos, def.name.content);
        return null;
      },
      .mismatch => return null,
    };
    return nyarna.Types.Constructor{
      .impl_index = index,
      .callable = try builder_res.createCallable(
        self.intpr.ctx.global(), .@"type"),
    };
  } else return null;
}

/// generates the expressions for the given locations, which can be evaluated
/// later to location values. Locations that have errors are skipped.
pub fn genParams(
  intpr: *Interpreter,
  refs : []model.locations.Ref,
) ![]*model.Expression {
  const params =
    try intpr.ctx.global().alloc(*model.Expression, refs.len);

  var next: usize = 0;
  for (refs) |input| {
    switch (input) {
      .node => |node| {
        const expr = (
          try intpr.tryInterpret(node.node(), .{.kind = .final})
        ) orelse continue;
        params[next] = expr;
        next += 1;
      },
      .expr => |expr| {
        params[next] = expr;
        next += 1;
      },
      .value => |value| {
        params[next] = try intpr.ctx.createValueExpr(value.value());
        next += 1;
      },
      .poison => {},
    }
  }
  return params[0..next];
}

fn definePrototype(
  self   : *CycleResolution,
  def    : *model.Node.Definition,
  gp     : *model.Node.tg.Prototype,
  ns_data: *Interpreter.Namespace,
) !bool {
  const constructor = (
    try self.genConstructor(
      def, &gp.params, self.intpr.ctx.types().ast(),
      &lib.constructors.prototypes.provider, null)
  ) orelse return false;
  const types = self.intpr.ctx.types();
  const prototype: model.Prototype =
    switch (std.hash.Adler32.hash(def.name.content)) {
    std.hash.Adler32.hash("Concat")       => .concat,
    std.hash.Adler32.hash("Dimension")    => .dimension,
    std.hash.Adler32.hash("Enum")         => .@"enum",
    std.hash.Adler32.hash("Intersection") => .intersection,
    std.hash.Adler32.hash("List")         => .list,
    std.hash.Adler32.hash("HashMap")      => .hashmap,
    std.hash.Adler32.hash("Numeric")      => .numeric,
    std.hash.Adler32.hash("Optional")     => .optional,
    std.hash.Adler32.hash("Sequence")     => .sequence,
    std.hash.Adler32.hash("Record")       => .record,
    std.hash.Adler32.hash("Textual")      => .textual,
    else => unreachable,
  };
  const sym =
    try self.genSym(def.name, .{.prototype = prototype}, def.public);
  _ = try ns_data.tryRegister(self.intpr, sym);

  const pt = types.prototypeSyms(prototype);
  pt.var_container = try self.intpr.ctx.global().create(
    model.VariableContainer);
  pt.var_container.* = .{.num_values = @intCast(
    nyarna.Types.PrototypeSyms.varNames(prototype).len)};
  switch (prototype) {
    inline else => |tag|
      @field(types.constructors.prototypes, @tagName(tag)) = constructor,
  }

  if (gp.constructor) |constr| {
    // the constructor's parameters may reference the prototype's variables.
    const mark = try self.intpr.markSyms();
    defer self.intpr.resetSyms(mark);
    try registerPrototypeVars(self.intpr, ns_data, pt, prototype);

    var list: model.locations.List(void) = .{.unresolved = constr};
    if (try self.intpr.tryInterpretLocationsList(&list, .{.kind = .final})) {
      const impl_index = switch (
        try lib.registerExtImpl(self.intpr.ctx,
          &lib.constructors.types.provider, def.name.content, false,
          list.resolved.locations.len, constr.pos)
      ) {
        .found    => |i| i,
        .unknown  => {
          self.intpr.ctx.logger.DoesntHaveConstructor(
            constr.pos, def.name.content);
          return true;
        },
        .mismatch => return true,
      };
      pt.constructor = .{
        .impl_index = impl_index,
        .params = try genParams(self.intpr, list.resolved.locations),
      };
    }
  }
  return true;
}

/// registers the symbols with which the instance type (via \This) and the
/// arguments of the instantiation can be referenced in the constructor and the
/// symbols of a prototype. The caller is responsible for removing them again
/// via markSyms() / resetSyms().
pub fn registerPrototypeVars(
  intpr    : *Interpreter,
  ns_data  : *Interpreter.Namespace,
  pt       : *nyarna.Types.PrototypeSyms,
  prototype: model.Prototype,
) !void {
  for (nyarna.Types.PrototypeSyms.varNames(prototype), 0..) |var_name, i| {
    const vsym = try intpr.ctx.global().create(model.Symbol);
    vsym.* = .{
      .defined_at = model.Position.intrinsic(),
      .name       = var_name,
      .data       = .{.variable = .{
        .spec       = intpr.ctx.types().@"type"().predef(),
        .container  = pt.var_container,
        .offset     = @as(u15, @intCast(i)),
        .kind       = .given,
      }},
    };
    const success = try ns_data.tryRegister(intpr, vsym);
    std.debug.assert(success);
  }
}

/// true if the node is a call whose callee is named like a macro that is
/// defined in the given definitions (a component of the dependency graph).
fn callsMacroOfComponent(
  self: *CycleResolution,
  node: *model.Node,
  defs: []*model.Node.Definition,
) bool {
  _ = self;
  const target = switch (node.data) {
    .unresolved_call => |*uc| uc.target,
    else => return false,
  };
  const name = switch (target.data) {
    .unresolved_symref => |*us| us.name,
    else => return false,
  };
  for (defs) |def| switch (def.content.data) {
    .funcgen => |*fgen| if (
      fgen.is_macro and std.mem.eql(u8, def.name.content, name)
    ) return true,
    else => {},
  };
  return false;
}

pub fn execute(self: *CycleResolution) !void {
  const ns_data = switch (self.in) {
    .ns => |index| self.intpr.namespace(index),
    .t  => |t|     try self.intpr.type_namespace(t),
  };

  try self.processor.firstStep();
  try self.processor.secondStep(self.intpr.allocator());

  // dimensions have no dependencies. Their suffixes are put in scope before
  // anything else so that literals in \mult and \div may use them anywhere
  // in this \declare.
  for (self.defs) |def| {
    if (def.content.data == .gen_dimension) {
      def.content.data = .{.expression = try self.intpr.interpret(def.content)};
    }
    switch (def.content.data) {
      .expression => |expr| switch (expr.data) {
        .value => |value| switch (value.data) {
          .@"type" => |tv| try self.intpr.registerDimensionSuffixes(tv.t),
          else => {},
        },
        else => {},
      },
      else => {},
    }
  }

  // third step: process components in reverse topological order.

  for (self.processor.components, 0..) |first_index, cmpt_index| {
    const num_nodes = if (cmpt_index == self.processor.components.len - 1)
      self.defs.len - first_index
    else
      self.processor.components[cmpt_index + 1] - first_index;
    const defs = self.defs[first_index..first_index+num_nodes];

    // ensure no more unresolved calls or expressions exist
    for (defs) |def| switch (def.content.data) {
      // if content is given as fullast, resolved_call may call a keyword.
      // this call must also be resolved here.
      .unresolved_call, .unresolved_symref, .resolved_call => {
        // could be function defined in a previous component (that would be
        // fine). Try resolving.
        if (
          try self.intpr.tryInterpret(def.content, .{.kind = .intermediate})
        ) |expr| {
          def.content.data = .{.expression = expr};
        } else switch (def.content.data) {
          .unresolved_call, .unresolved_symref => {
            if (self.callsMacroOfComponent(def.content, defs)) {
              // not an unknown symbol: the macro exists, but depends on this
              // definition.
              self.intpr.ctx.logger.MacroCallInDependencyCycle(
                def.content.pos);
              def.content.data = .{.expression = try
                self.intpr.ctx.createValueExpr(
                  try self.intpr.ctx.values.poison(def.content.pos))};
              continue;
            }
            // still unresolved => cannot be resolved.
            // force error generation.
            const res = try self.intpr.interpret(def.content);
            def.content.data = .{.expression = res};
          },
          else => {},
        }
      },
      // a Numeric type that could not be generated immediately refers to a
      // dimension defined in this \declare. That dimension is in a previous
      // component (dimensions have no dependencies), so it is available now.
      .gen_numeric => {
        const res = try self.intpr.interpret(def.content);
        def.content.data = .{.expression = res};
      },
      // an Enum whose values could not be generated immediately, e.g. because
      // they are not enum literals or plain text. Force error generation.
      .gen_enum => {
        const res = try self.intpr.interpret(def.content);
        def.content.data = .{.expression = res};
      },
      else => {},
    };

    // allocate all types and create their symbols. This allows referring to
    // them even when not all information (record field types, inner types,
    // default expressions) has been resolved.
    alloc_types: for (defs) |def| {
      while (true) switch (def.content.data) {
        .gen_concat => |*gc| {
          try self.createStructural(gc); continue :alloc_types;
        },
        .gen_enum         => unreachable,
        .gen_intersection => |*gi| {
          try self.createStructural(gi); continue :alloc_types;
        },
        .gen_list => |*gl| {
          try self.createStructural(gl); continue :alloc_types;
        },
        .gen_map => |*gm| {
          try self.createStructural(gm); continue :alloc_types;
        },
        .gen_dimension, .gen_numeric => unreachable,
        .gen_optional => |*go| {
          try self.createStructural(go); continue :alloc_types;
        },
        .gen_sequence => |*gs| {
          try self.createStructural(gs); continue :alloc_types;
        },
        .gen_prototype => |*gp| {
          if (try self.definePrototype(def, gp, ns_data))
            continue :alloc_types
          else break;
        },
        .gen_record => |*gr| {
          // the type may exist already if the record has been generated by a
          // macro, and calls of the macro refer to it.
          if (gr.generated == null) {
            const named =
              try self.intpr.ctx.global().create(model.Type.Named);
            named.* = .{
              .at   = def.content.pos,
              .name = .none,
              .data = .{.record = model.Type.Record.pending},
            };
            gr.generated = named;
          }
          continue :alloc_types;
        },
        .gen_textual => unreachable,
        .gen_unique => |*gu| {
          const types = self.intpr.ctx.types();
          gu.generated = switch (std.hash.Adler32.hash(def.name.content)) {
            std.hash.Adler32.hash("Ast")         => types.ast(),
            std.hash.Adler32.hash("BlockHeader") => types.blockHeader(),
            std.hash.Adler32.hash("Definition")  => types.definition(),
            std.hash.Adler32.hash("FrameRoot")   => types.frameRoot(),
            std.hash.Adler32.hash("Literal")     => types.literal(),
            std.hash.Adler32.hash("Location")    => types.location(),
            std.hash.Adler32.hash("Output")      => types.output(),
            std.hash.Adler32.hash("Schema")      => types.schema(),
            std.hash.Adler32.hash("SchemaDef")   => types.schemaDef(),
            std.hash.Adler32.hash("SchemaExt")   => types.schemaExt(),
            std.hash.Adler32.hash("Space")       => types.space(),
            std.hash.Adler32.hash("Type")        => types.@"type"(),
            std.hash.Adler32.hash("Void")        => types.@"void"(),
            else => {
              self.intpr.ctx.logger.UnknownUnique(
                def.name.node().pos, def.name.content);
              break;
            }
          };
          const sym = try self.genSym(
            def.name, .{.@"type" = gu.generated}, def.public);
          if (try ns_data.tryRegister(self.intpr, sym)) {
            std.debug.assert(gu.generated.named.name == .none);
            gu.generated.named.name = .{.symbol = sym};
          }
          continue :alloc_types;
        },
        .funcgen, .builtingen, .matcher, .relations => continue :alloc_types,
        .poison => break,
        // anything that is an expression is already finished and can
        // immediately be established.
        // actually, if we encounter this, it is guaranteed to be the sole
        // entry in this component.
        .expression => |expr| switch (expr.data) {
          .poison => break,
          .value => |value| {
            const sym = try self.genSymFromValue(def.name, value, def.public);
            _ = try ns_data.tryRegister(self.intpr, sym);
            continue :alloc_types;
          },
          else => {
            const value = try self.intpr.ctx.evaluate(expr);
            expr.data = .{.value = value};
          },
        },
        else => {
          const expr = try self.intpr.interpret(def.content);
          def.content.data = .{.expression = expr};
        }
      };
      // establish poison symbols
      const sym = try self.genSym(def.name, .poison, def.public);
      _ = try ns_data.tryRegister(self.intpr, sym);
      def.content.data = .poison;
    }

    // establish relationships. They only depend on dimensions, which are in
    // previous components.
    for (defs) |def| switch (def.content.data) {
      .relations => |*rel| {
        try self.intpr.establishRelations(rel);
        def.content.data = .void;
      },
      else => {},
    };

    // resolve all references to other types in the generated types'
    // arguments. this leaves only nodes defining default values for record
    // fields unresolved, and only if the field type is explicitly given.
    {
      var tr = TypeResolver.init(self, ns_data);
      for (defs) |def| {
        switch (def.content.data) {
          .builtingen => |*bgen| {
            if (
              (try self.intpr.tryInterpretLocationsList(
                &bgen.params, .{.kind = .final, .resolve_ctx = &tr.ctx}))
            ) blk: {
              switch (bgen.returns) {
                .expr => continue,
                .node => |rnode| {
                  const expr = (
                    try self.intpr.associate(
                      rnode, self.intpr.ctx.types().@"type"().predef(),
                      .{.kind = .final})
                  ) orelse break :blk;
                  bgen.returns = .{.expr = expr};
                  continue;
                }
              }
            }
            const sym = try self.genSym(def.name, .poison, def.public);
            _ = try ns_data.tryRegister(self.intpr, sym);
            def.content.data = .poison;
          },
          .gen_concat, .gen_intersection, .gen_list, .gen_map, .gen_optional,
          .gen_sequence => try tr.process(def),
          .gen_record => |*rgen| {
            const errors_before = self.intpr.ctx.logger.count;
            if (
              !(try self.intpr.tryInterpretLocationsList(
                &rgen.fields, .{.kind = .final, .resolve_ctx = &tr.ctx}))
            ) {
              // failure to resolve the fields must never go unnoticed, else
              // the record silently turns into a poison symbol.
              if (self.intpr.ctx.logger.count == errors_before) {
                self.intpr.ctx.logger.RecordFieldsUnresolvable(def.name.node().pos);
              }
              const sym = try self.genSym(def.name, .poison, def.public);
              _ = try ns_data.tryRegister(self.intpr, sym);
              def.content.data = .poison;
            }
          },
          .gen_unique => |*gu| if (gu.constr_params) |params| {
            const ret_type = switch (gu.generated.named.data) {
              // these types have a keyword constructor that returns an ast.
              .location, .definition, .output, .schema_def, .schema_ext =>
                self.intpr.ctx.types().ast(),
              else => gu.generated,
            };
            var locs: model.locations.List(void) = .{.unresolved = params};
            const constructor = (
              try self.genConstructor(
                def, &locs, ret_type, &lib.constructors.types.provider,
                &tr.ctx)
            ) orelse continue;
            const types = self.intpr.ctx.types();
            switch (gu.generated.named.data) {
              .location   => types.constructors.location   = constructor,
              .definition => types.constructors.definition = constructor,
              .output     => types.constructors.output     = constructor,
              .schema_def => types.constructors.schema_def = constructor,
              .schema_ext => types.constructors.schema_ext = constructor,
              .void       => types.constructors.void       = constructor,
              else => unreachable,
            }
          },
          .funcgen => |*fgen| {
            if (fgen.params == .unresolved) {
              const success = try self.intpr.tryInterpretFuncParams(
                  fgen, .{.kind = .final, .resolve_ctx = &tr.ctx});
              if (!success) {
                const sym = try self.genSym(def.name, .poison, def.public);
                _ = try ns_data.tryRegister(self.intpr, sym);
                def.content.data = .poison;
              }
            }
          },
          .matcher => |*mt| {
            const res = try self.intpr.ensureMatchTypesPresent(
              mt.body.cases, .{.kind = .final});
            if (res != .success) {
              const sym = try self.genSym(def.name, .poison, def.public);
              _ = try ns_data.tryRegister(self.intpr, sym);
              def.content.data = .poison;
            }
          },
          else => {},
        }
      }
    }

    // do a fixpoint iteration to calculate the return types of all functions.
    // the cur_returns value of each Funcgen node is initially .every which
    // is the starting point for the iteration.
    {
      var fc = FixpointContext.init(self);

      var changed = true;
      // a maximum of 3 iterations is attempted:
      //  * first one establishes return types based on resolvable content in
      //    body.
      //  * second one re-calculates base on the return types of other
      //    functions.
      //  * third one re-calculates again to propagate changes in return types
      //    from single value to concat.
      //  * there can't be any change afterwards since there is no change that
      //    still has a fixpoint apart from transition from single-value to
      //    concat.
      // the typical worst-case – iterating against call graph order – is
      // avoided since Tarjan ordered the component contents in order.
      var iteration: u8 = 0;
      while (changed and iteration <= 2) : (iteration += 1) {
        changed = false;
        for (defs) |def| {
          switch (def.content.data) {
            .funcgen => |*fgen| if (try fc.probeFunc(fgen)) {changed = true;},
            .matcher => |*m|    if (try fc.probeMatcher(m)) {changed = true;},
            else => {},
          }
        }
      }
      // check if anything changes, which is then an error
      if (changed) for (defs) |def| {
        switch (def.content.data) {
          .funcgen => |*fgen| if (try fc.probeFunc(fgen)) {
            self.intpr.ctx.logger.FailedToCalculateReturnType(
              def.content.pos);
            const sym = try self.genSym(def.name, .poison, def.public);
            _ = try ns_data.tryRegister(self.intpr, sym);
            def.content.data = .poison;
          },
          .matcher => |*m| if (try fc.probeMatcher(m)) {
            self.intpr.ctx.logger.FailedToCalculateReturnType(
              def.content.pos);
            const sym = try self.genSym(def.name, .poison, def.public);
            _ = try ns_data.tryRegister(self.intpr, sym);
            def.content.data = .poison;
          },
          else => {},
        }
      };
    }

    // establish model.Function symbols with fully resolved signatures, and
    // all other symbols that can be constructed by now.
    for (defs) |def| {
      switch (def.content.data) {
        .builtingen => |*bgen| {
          if (
            try self.intpr.tryInterpretBuiltin(bgen, .{.kind = .intermediate})
          ) {
            if (self.intpr.builtin_provider) |provider| blk: {
              const ret_type = switch (
                (try self.intpr.ctx.evaluate(
                  bgen.returns.expr)).data
              ) {
                .@"type" => |tv| tv.t,
                .poison  => break :blk,
                else     => unreachable,
              };
              const locations = &bgen.params.resolved.locations;
              var finder =
                nyarna.Types.CallableReprFinder.init(self.intpr.ctx.types());
              if (
                !(try self.intpr.processLocations(
                  locations, .{.kind = .final}, &finder))
              ) break :blk;
              const finder_res = try finder.finish(ret_type, false);
              var builder = try nyarna.Types.SigBuilder.init(
                self.intpr.ctx, locations.len, ret_type,
                finder_res.needs_different_repr);
              for (locations.*) |loc| try builder.push(loc.value);
              const builder_res = builder.finish();

              const impl_name = switch (self.in) {
                .ns => def.name.content,
                .t  => |t| tblk: {
                  const t_name = switch (t) {
                    .named => |named| switch (named.name) {
                      .symbol  => |sym| sym.name,
                      .display => |name| name,
                      .none    => unreachable,
                    },
                    .structural => |struc| @tagName(struc.*),
                  };
                  const buffer = try self.intpr.allocator().alloc(
                    u8, t_name.len + 2 + def.name.content.len);
                  @memcpy(buffer[0..t_name.len], t_name);
                  @memcpy(buffer[t_name.len..][0..2], "::");
                  @memcpy(
                    buffer[t_name.len + 2..][0..def.name.content.len],
                    def.name.content);
                  break :tblk buffer;
                }
              };
              defer if (self.in == .t) self.intpr.allocator().free(impl_name);

              const sym = try self.genSym(def.name, undefined, def.public);
              sym.data = switch (
                try lib.extFunc(
                  self.intpr.ctx, impl_name, builder_res, false, provider,
                  def.content.pos)
              ) {
                .found => |func| fblk: {
                  func.name = sym;
                  break :fblk .{.func = func};
                },
                .unknown => ublk: {
                  self.intpr.ctx.logger.UnknownBuiltin(
                    def.content.pos, def.name.content);
                  break :ublk .poison;
                },
                .mismatch => .poison,
              };
              _ = try ns_data.tryRegister(self.intpr, sym);
              continue;
            } else {
              self.intpr.ctx.logger.NoBuiltinProvider(def.content.pos);
            }
            const sym = try self.genSym(def.name, .poison, def.public);
            _ = try ns_data.tryRegister(self.intpr, sym);
            def.content.data = .poison;
          }
        },
        .funcgen => |*fgen| blk: {
          const func = (
            try self.intpr.tryPregenFunc(
              fgen, fgen.cur_returns, .{.kind = .final})
          ) orelse {
            def.content.data = .poison;
            break :blk;
          };
          // the body of a macro has been resolved when its parameters were
          // resolved, so the macro can be completed right away.
          if (fgen.is_macro) try self.intpr.finishMacro(fgen, func);
          const sym = try self.genSym(def.name, .{.func = func}, def.public);
          func.name = sym;
          _ = try ns_data.tryRegister(self.intpr, sym);
          continue;
        },
        .matcher => |*m| blk: {
          const func = (
            try self.intpr.tryPregenMatcherFunc(
              m, m.cur_returns, .{.kind = .final})
          ) orelse {
            def.content.data = .poison;
            break :blk;
          };
          const sym = try self.genSym(def.name, .{.func = func}, def.public);
          func.name = sym;
          _ = try ns_data.tryRegister(self.intpr, sym);
          continue;
        },
        else => {},
      }
    }

    // interpret function bodies and generate symbols for records
    for (defs) |def| {
      switch (def.content.data) {
        .gen_record => {
          const expr = try self.intpr.interpret(def.content);
          const value = try self.intpr.ctx.evaluate(expr);
          _ = try ns_data.tryRegister(self.intpr,
            try self.genSymFromValue(def.name, value, def.public));
        },
        .funcgen => |*fgen| {
          const func = fgen.params.pregen;
          if (fgen.is_macro) {
            def.content.data = .{.expression =
              try self.intpr.ctx.createValueExpr((
                try self.intpr.ctx.values.funcRef(def.content.pos, func)
              ).value()),
            };
            continue;
          }
          func.data.ny.body = (
            try self.intpr.tryInterpretFuncBody(
              fgen, fgen.cur_returns.predef(), .{.kind = .final})
          ) orelse {
            const sym = try self.genSym(def.name, .poison, def.public);
            _ = try ns_data.tryRegister(self.intpr, sym);
            def.content.data = .{.expression =
              try self.intpr.ctx.createValueExpr(
                try self.intpr.ctx.values.poison(def.content.pos)
              )
            };
            continue;
          };
          // so that following components can call it
          def.content.data = .{.expression =
            try self.intpr.ctx.createValueExpr((
              try self.intpr.ctx.values.funcRef(def.content.pos, func)
            ).value()),
          };
        },
        .matcher => |*m| {
          const func_val = if (
            try self.intpr.tryInterpretMatcher(m, .{.kind = .final})
          ) |expr| (
            (try self.intpr.ctx.values.funcRef(def.content.pos, expr)).value()
          ) else blk: {
            const sym = try self.genSym(def.name, .poison, def.public);
            _ = try ns_data.tryRegister(self.intpr, sym);
            break :blk try self.intpr.ctx.values.poison(def.content.pos);
          };
          def.content.data = .{
            .expression = try self.intpr.ctx.createValueExpr(func_val),
          };
        },
        else => {}
      }
    }

    // check the templates of the macros of this component, now that the
    // types and functions they refer to exist.
    for (defs) |def| switch (def.content.data) {
      .expression => |expr| switch (expr.data) {
        .value => |value| switch (value.data) {
          .funcref => |*fr| if (fr.func.data == .macro) {
            try self.intpr.probeMacro(fr.func);
          },
          else => {},
        },
        else => {},
      },
      else => {},
    };
  }
  try self.registerAccessors(ns_data);
}

/// registers the definitions flagged `{getter}`, `{setter}` or `{invariant}` as
/// accessors of the type whose namespace is declared.
fn registerAccessors(
  self   : *CycleResolution,
  ns_data: *Interpreter.Namespace,
) !void {
  for (self.defs) |def| {
    const kind: model.Symbol.Accessor =
      if (def.getter != null) .getter else if (def.setter != null) .setter
      else if (def.invariant != null) .invariant else continue;
    const pos = def.getter orelse def.setter orelse def.invariant.?;
    const t = switch (self.in) {
      .t  => |t| t,
      .ns => {
        self.intpr.ctx.logger.AccessorOutsideType(pos);
        continue;
      },
    };
    // errors have been logged when the symbol was generated.
    const sym = ns_data.data.get(def.name.content) orelse continue;
    if (sym.data == .poison) continue;
    sym.accessor = kind;
    try self.intpr.registerAccessor(ns_data, t, sym, pos);
  }
}

//----------------
// graph interface
//----------------

pub fn length(self: *const CycleResolution) usize {
  return self.defs.len;
}

pub fn collectDeps(
  self : *CycleResolution,
  index: usize,
  edges: *[]usize,
) !void {
  self.dep_discovery_ctx.dependencies = .empty;
  const stage = Interpreter.Stage{
    .kind = .intermediate, .resolve_ctx = &self.dep_discovery_ctx};
  try Resolver.init(self.intpr, stage).resolve(self.defs[index].content);
  edges.* = self.dep_discovery_ctx.dependencies.items;
}

pub fn swap(self: *CycleResolution, x: usize, y: usize) void {
  const tmp = self.defs[x];
  self.defs[x] = self.defs[y];
  self.defs[y] = tmp;
}

pub fn nodeName(self: *CycleResolution, index: usize) []const u8 {
  return self.defs[index].name.content;
}

//----------------------------
// ResolutionContext interface
//----------------------------

fn discoverDependencies(
  ctx : *Resolver.Context,
  name: []const u8,
  _   : model.Position,
) nyarna.Error!Resolver.Context.Result {
  const self: *CycleResolution = @fieldParentPtr("dep_discovery_ctx", ctx);
  for (self.defs, 0..) |def, i| if (std.mem.eql(u8, def.name.content, name)) {
    return Resolver.Context.Result{.known = @as(u21, @intCast(i))};
  };
  // we don't know whether this is actually known but it would be a
  // function variable, so we'll leave reporting a potential error to later
  // steps.
  return Resolver.Context.Result.unknown;
}