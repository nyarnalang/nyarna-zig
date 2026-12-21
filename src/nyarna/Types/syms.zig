const std = @import("std");

const Accessors        = @import("../Interpreter/Accessors.zig");
const nyarna           = @import("../../nyarna.zig");
const SigBuilderResult = @import("sigs.zig").SigBuilderResult;

const model  = nyarna.model;
const Types  = nyarna.Types;

const stringOrder = @import("../helpers.zig").stringOrder;

/// PrototypeSyms contains the definitions of functions and member types
/// belonging to a prototype. Those are to be named for each instance of that
/// prototype, see InstanceSyms.
///
/// The symbols are named lazily to avoid lots of superfluous
/// instantiations for every instance of e.g. Concat (which are often implicitly
/// created).
pub const PrototypeSyms = struct {
  pub const FuncItem = struct {
    name: *model.Value.TextScalar,
    /// each parameter is an expression that will evaluate to a location value.
    /// the parameters may reference the prototype's variables, defined below.
    params: []*model.Expression,
    /// expression that returns a type, may reference prototype variables.
    returns   : *model.Expression,
    impl_index: usize,
    /// whether this function is the `{getter}`, `{setter}` or `{invariant}` of
    /// the instances.
    accessor  : model.Symbol.Accessor = .none,
  };
  /// a type that exists in the namespace of every instance of the prototype.
  pub const TypeItem = struct {
    /// name as declared, its position is used as declaration position of the
    /// type symbol in each instance's namespace.
    name : *model.Value.TextScalar,
    /// the prototype of which the type must be an instance.
    proto: model.Prototype,
    impl : nyarna.lib.system.MemberTypeImpl,
  };
  constructor: ?struct {
    params    : []*model.Expression,
    impl_index: usize,
  } = null,
  funcs: []FuncItem = &.{},
  types: []TypeItem = &.{},
  /// position of the \protosyms block that declared funcs and types, if any.
  /// each prototype can have at most one such block.
  declared_at: ?model.Position = null,
  /// used by the variables referencing an instance's arguments. Must be filled
  /// when instantiating a prototype func. the first variable will be \This, the
  /// reference to the named type.
  var_container: *model.VariableContainer = undefined,

  /// names of the variables available in the constructor parameters and in the
  /// symbols of the given prototype. The first one, \This, references the
  /// instance type. It is followed by the arguments of the instantiation, then
  /// by the variables derived from the instance (see
  /// InstanceSyms.derivedArgs), which are not available in the constructor.
  pub fn varNames(prototype: model.Prototype) []const []const u8 {
    return switch (prototype) {
      .@"enum", .intersection, .record, .textual => &.{"This"},
      .concat, .list, .optional, .sequence => &.{"This", "Inner"},
      .dimension => &.{"This", "Inverse", "Suffix"},
      .numeric => &.{"This", "Base", "Suffix"},
      .hashmap => &.{"This", "Key", "Value"},
    };
  }

  fn lessThan(
    context: u0,
    lhs    : FuncItem,
    rhs    : FuncItem,
  ) bool {
    _ = context;
    return stringOrder(lhs.name.content, rhs.name.content) == .lt;
  }

  /// given list will be consumed.
  pub fn setFuncs(self: *PrototypeSyms, funcs: []FuncItem) void {
    std.mem.sort(FuncItem, funcs, @as(u0, 0), lessThan);
    self.funcs = funcs;
  }

  /// returns the index of the function with the given name, if any.
  pub fn findFunc(self: *PrototypeSyms, name: []const u8) ?usize {
    var funcs = self.funcs;
    var offset: usize = 0;
    while (funcs.len > 0) {
      const i = @divTrunc(funcs.len, 2);
      const func = funcs[i];
      switch (stringOrder(name, func.name.content)) {
        .lt => funcs = funcs[0..i],
        .eq => return offset + i,
        .gt => {
          funcs = funcs[i+1..];
          offset += i+1;
        },
      }
    } else return null;
  }
};

/// The symbols of a prototype instance: its functions and member types, which
/// are created lazily from the definitions in PrototypeSyms.
pub const InstanceSyms = struct {
  pt: *PrototypeSyms,
  /// symbols of the instance's functions, created lazily.
  func_syms: []?*model.Symbol,
  /// symbols of the instance's member types, created lazily.
  type_syms: []?*model.Symbol,
  /// arguments of the instantiation. The first argument is always the resulting
  /// type, then come the user-supplied arguments to the Prototype call.
  arguments  : []*model.Value.TypeVal,
  /// arguments for the variables derived from the instance, computed lazily.
  derived    : ?[]*model.Value.TypeVal = null,
  constructor: ?*model.Type.Callable,
  /// the instance's getter and setter, computed lazily by `accessors()`.
  accessor_syms: ?Accessors.Pair = null,
  building_accessors: bool = false,

  pub fn create(
    pt       : *PrototypeSyms,
    allocator: std.mem.Allocator,
    arguments: []*model.Value.TypeVal,
  ) !*InstanceSyms {
    const ret = try allocator.create(InstanceSyms);
    errdefer allocator.destroy(ret);
    ret.* = .{
      .pt          = pt,
      .func_syms   = try allocator.alloc(?*model.Symbol, pt.funcs.len),
      .type_syms   = try allocator.alloc(?*model.Symbol, pt.types.len),
      .arguments   = arguments,
      .constructor = null,
    };
    @memset(ret.func_syms, null);
    @memset(ret.type_syms, null);
    return ret;
  }

  /// the funcs and types of the prototype may have been declared after this
  /// instance has been created. If so, extend the symbol lists accordingly.
  fn ensureSymLists(self: *InstanceSyms, allocator: std.mem.Allocator) !void {
    inline for (.{.{"func_syms", "funcs"}, .{"type_syms", "types"}}) |f| {
      const cur = @field(self, f.@"0");
      const len = @field(self.pt, f.@"1").len;
      if (cur.len < len) {
        const new = try allocator.alloc(?*model.Symbol, len);
        @memcpy(new[0..cur.len], cur);
        @memset(new[cur.len..], null);
        @field(self, f.@"0") = new;
      }
    }
  }

  fn buildCallableRes(comptime ret_t: type) type {
    return if (ret_t == *model.Expression) ?SigBuilderResult
    else SigBuilderResult;
  }

  fn buildCallable(
    self   : *InstanceSyms,
    ctx    : nyarna.Context,
    params : []*model.Expression,
    ret    : anytype,
    /// whether the derived variables are available. false for the constructor.
    derived: bool,
  ) !buildCallableRes(@TypeOf(ret)) {
    // computed before allocating the stack frame since this may build the
    // constructor of other instances of the same prototype.
    if (derived and self.derived == null) {
      self.derived = try self.derivedArgs(ctx);
    }
    // fill variable container with argument values.
    var eval = ctx.evaluator();
    self.pt.var_container.cur_frame = try eval.allocateStackFrame(
      self.pt.var_container.num_values, self.pt.var_container.cur_frame);
    const frame = self.pt.var_container.cur_frame.? + 1;
    defer eval.resetStackFrame(
      &self.pt.var_container.cur_frame, self.pt.var_container.num_values, false
    );
    for (self.arguments, 0..) |arg, i| frame[i] = .{.value = arg.value()};
    const num_values = self.pt.var_container.num_values;
    if (derived) {
      for (self.derived.?, self.arguments.len..) |arg, i| {
        frame[i] = .{.value = arg.value()};
      }
    } else for (self.arguments.len..num_values) |i| {
      frame[i] = .{.value = try ctx.values.poison(model.Position.intrinsic())};
    }

    const ret_type = if (@TypeOf(ret) == *model.Expression) switch (
      (try eval.evaluate(ret)).data
    ) {
      .@"type" => |tv| tv.t,
      .poison  => return null,
      else     => unreachable,
    } else ret;

    // since this is language defined, we can be sure no func has more than 10
    // args.
    var locs: [10]?*model.Value.Location = undefined;

    var finder = Types.CallableReprFinder.init(ctx.types());
    for (params, 0..) |param, i| switch ((try eval.evaluate(param)).data) {
      .location => |*loc| {
        try finder.push(loc);
        locs[i] = loc;
      },
      .poison   => locs[i] = null,
      else      => unreachable,
    };

    const finder_res = try finder.finish(ret_type, false);
    var builder = try Types.SigBuilder.init(
      ctx, params.len, ret_type, finder_res.needs_different_repr
    );
    for (params, 0..) |_, i| if (locs[i]) |loc| try builder.push(loc);
    return builder.finish();
  }

  /// returns the symbol of the function with the given name, if the
  /// prototype declares one.
  pub fn findFunc(
    self: *InstanceSyms,
    ctx : nyarna.Context,
    name: []const u8,
  ) nyarna.Error!?*model.Symbol {
    const index = self.pt.findFunc(name) orelse return null;
    try self.ensureSymLists(ctx.global());
    if (self.func_syms[index]) |sym| return sym;
    const def = self.pt.funcs[index];

    const sym = try ctx.global().create(model.Symbol);
    sym.* = .{
      .defined_at  = def.name.value().origin,
      .name        = def.name.content,
      .data        = undefined,
      .parent_type = self.arguments[0].t,
    };

    const builder_res = (
      try self.buildCallable(ctx, def.params, def.returns, true)
    ) orelse {
      sym.data = .poison;
      self.func_syms[index] = sym;
      return sym;
    };

    const container = try ctx.global().create(model.VariableContainer);
    container.* =
      .{.num_values = @as(u15, @intCast(builder_res.sig.parameters.len))};
    const func = try ctx.global().create(model.Function);
    func.* = .{
      .callable   = try builder_res.createCallable(ctx.global(), .function),
      .defined_at = def.name.value().origin,
      .data = .{.ext = .{
        .ns_dependent = false,
        .impl_index   = def.impl_index,
      }},
      .name = sym,
      .variables = container,
    };
    sym.data = .{.func = func};
    self.func_syms[index] = sym;
    // the signatures of the accessors are checked when the first one is used.
    if (
      def.accessor != .none and !self.building_accessors and
      self.accessor_syms == null
    ) _ = try self.accessors(ctx);
    return sym;
  }

  /// returns the `{getter}` and `{setter}` of the instance, if the prototype
  /// declares them. Checks their signatures when called first.
  pub fn accessors(
    self: *InstanceSyms,
    ctx : nyarna.Context,
  ) nyarna.Error!Accessors.Pair {
    if (self.accessor_syms) |cached| return cached;
    self.building_accessors = true;
    defer self.building_accessors = false;
    var ret = Accessors.Pair{};
    for (self.pt.funcs) |item| {
      if (item.accessor == .none) continue;
      const sym = (try self.findFunc(ctx, item.name.content)).?;
      sym.accessor = item.accessor;
      const slot = ret.slot(item.accessor);
      slot.* = sym;
    }
    const t = self.arguments[0].t;
    // validate. the functions are declared in the stdlib, so violations are
    // reported at the declaration.
    if (ret.getter) |sym| {
      if (!Accessors.check(
        ctx, t, sym, .getter, null, sym.defined_at)) ret.getter = null;
    }
    if (ret.setter) |sym| {
      if (!Accessors.check(
        ctx, t, sym, .setter, ret.getter, sym.defined_at)) ret.setter = null;
    }
    if (ret.invariant) |sym| {
      if (!Accessors.check(
        ctx, t, sym, .invariant, null, sym.defined_at)) ret.invariant = null;
    }
    self.accessor_syms = ret;
    return ret;
  }

  /// returns the symbol of the member type with the given name, if the
  /// prototype declares one.
  pub fn findType(
    self: *InstanceSyms,
    ctx : nyarna.Context,
    name: []const u8,
  ) nyarna.Error!?*model.Symbol {
    for (self.pt.types, 0..) |item, index| {
      if (!std.mem.eql(u8, item.name.content, name)) continue;
      try self.ensureSymLists(ctx.global());
      if (self.type_syms[index]) |sym| return sym;

      const instance = self.arguments[0].t;
      const t = try item.impl(ctx, instance);
      const data: model.Symbol.Data = if (t.isNamed(.poison)) .poison
      else if (Types.prototypeOf(t) != item.proto) blk: {
        // the implementation doesn't match the declaration in system.ny.
        ctx.logger.WrongType(item.name.value().origin, item.name.content);
        break :blk .poison;
      } else blk: {
        // the type has been created by the implementation. generate its
        // constructor, which is usually done when creating a type value.
        if (try ctx.types().instanceSymsOf(t)) |isyms| {
          try isyms.genConstructor(ctx);
        }
        break :blk .{.@"type" = t};
      };
      const sym = try ctx.global().create(model.Symbol);
      sym.* = .{
        .defined_at  = item.name.value().origin,
        .name        = item.name.content,
        .data        = data,
        .parent_type = instance,
      };
      // name the created type after the member type, unless it already has a
      // name (e.g. Number::Inverse is Number).
      if (data == .@"type") switch (data.@"type") {
        .named => |named| if (named.name != .symbol) {
          named.name = .{.symbol = sym};
        },
        .structural => {},
      };
      self.type_syms[index] = sym;
      return sym;
    }
    return null;
  }

  /// computes the arguments of the variables derived from the instance (see
  /// PrototypeSyms.varNames). Those are member types, retrieved via findType()
  /// so that they are named consistently.
  fn derivedArgs(
    self: *InstanceSyms,
    ctx : nyarna.Context,
  ) nyarna.Error![]*model.Value.TypeVal {
    const t = self.arguments[0].t;
    switch (t) {
      .named => |named| switch (named.data) {
        .dimension => {
          const ret = try ctx.global().alloc(*model.Value.TypeVal, 2);
          ret[0] = try memberTypeArg(ctx, self, "Inverse");
          ret[1] = try memberTypeArg(ctx, self, "Suffix");
          return ret;
        },
        .numeric => |*num| {
          const base = (
            try ctx.types().instanceSymsOf(num.dimension.typedef())
          ).?;
          const ret = try ctx.global().alloc(*model.Value.TypeVal, 1);
          ret[0] = try memberTypeArg(ctx, base, "Suffix");
          return ret;
        },
        else => return &.{},
      },
      .structural => return &.{},
    }
  }

  fn memberTypeArg(
    ctx  : nyarna.Context,
    isyms: *InstanceSyms,
    name : []const u8,
  ) nyarna.Error!*model.Value.TypeVal {
    const t = if (try isyms.findType(ctx, name)) |sym| switch (sym.data) {
      .@"type" => |mt| mt,
      else     => ctx.types().poison(),
    } else ctx.types().poison();
    return try ctx.values.@"type"(model.Position.intrinsic(), t);
  }

  pub fn genConstructor(
    self: *InstanceSyms,
    ctx : nyarna.Context,
  ) !void {
    if (self.constructor != null) return;
    // values of types containing Ast only exist as arguments of keywords.
    // those types cannot be constructed, and their constructor would not be
    // a valid signature for a function.
    if (Types.containsAst(self.arguments[0].t)) return;
    if (self.pt.constructor) |constr| {
      ctx.types().instantiating_instance_syms = true;
      defer ctx.types().instantiating_instance_syms = false;

      const builder_res = try self.buildCallable(
        ctx, constr.params, self.arguments[0].t, false);
      const callable = try builder_res.createCallable(ctx.global(), .@"type");
      self.constructor = callable;
    }
  }
};
