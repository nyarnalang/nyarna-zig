//! The Resolver resolves names in Nodes to symbols or fields.
//! It handles both direct symbol references (e.g. `\someName`) and access
//! names (e.g. `\someExpr()::someName`).

const std = @import("std");

const graph     = @import("graph.zig");
const nyarna    = @import("../../nyarna.zig");

const errors      = nyarna.errors;
const Interpreter = nyarna.Interpreter;
const lib         = nyarna.lib;
const model       = nyarna.model;

const last = @import("../helpers.zig").last;

/// A Context provides resolution for names that are not established symbols.
/// The main use-case for this are references to other symbols in a declare
/// command, as they need to be resolved before they are established as symbols.
/// In that use-case, the Context also registers dependencies between symbols.
pub const Context = struct {
  pub const Result = union(enum) {
    /// The name resolves to an unfinished function. The returned type may be
    /// used to calculate the type of calls to this function.
    unfinished_function: model.Type,
    /// The name resolves to a record of the surrounding \declare that is not
    /// finished yet. The returned type is the record: it may be used as type
    /// like `unfinished_type`, and is the result of calls.
    unfinished_record: model.Type,
    /// The name resolves to an unfinished variable. The returned type may be
    /// used to calculate retrievals on this variable.
    unfinished_variable: model.Type,
    /// The name has been resolved to a type which has not yet been finalized.
    /// The returned type may be used as inner type to construct another type,
    /// but must not be used for anything else since it is unfinished.
    unfinished_type: model.Type,
    /// The name has been resolved to the given variable.
    variable: *model.Symbol.Variable,
    /// The symbol's name can be resolved to a sibling symbol but no type
    /// information is currently available. The value is the index of the
    /// target sibling node. It is used when building up a dependency graph
    /// between items in a \declare command, it creates a dependency edge
    /// between the current node and the node at the given index.
    known: u21,
    /// return this if the name cannot be resolved but may be later. This is
    /// used when discovering cross-function references because there may be
    /// variables yet unresolved that should not lead to an error.
    unknown,
    /// The referenced symbol is unknown altogether and the caller must assume
    /// this reference cannot be resolved in future steps. Returning .failed
    /// implies that an appropriate error has been logged.
    failed,
  };
  pub const StrippedResult = union(enum) {
    unfinished_function: model.Type,
    unfinished_record  : model.Type,
    unfinished_variable: model.Type,
    unfinished_type    : model.Type,
    variable           : *model.Symbol.Variable,
    /// subject *may* be resolvable in the future but currently isn't.
    unknown,
    /// subject is guaranteed to be poison and an error message has been logged.
    poison,
  };
  pub const AccessData = struct {
    result: StrippedResult,
    is_prefix: bool,
  };

  pub const Target = union(enum) {
    ns: u15,
    t : model.Type,
  };

  /// try to resolve an unresolved name in the current context.
  /// this function is called when the name originates in a symref in the
  /// correct namespace (if context is namespace-based) or in an access on the
  /// correct type or an expression of the correct type
  /// (if context is type-based).
  resolveNameFn: *const fn(
    ctx     : *Context,
    name    : []const u8,
    name_pos: model.Position,
  ) nyarna.Error!Result,

  /// registers all links to sibling nodes that are encountered.
  /// will be set during graph processing and is not to be set by the caller.
  dependencies: std.ArrayList(usize) = undefined,
  /// the target in whose namespace all symbols declared via this context
  /// reside. either a command character namespace or a type.
  target: Target,
  /// used if multiple context are active. Resolution is delegated to upper
  /// context if this one is not able to resolve.
  parent: ?*Context = null,
  /// index of the sibling node defining the relationships of a \declare, if
  /// any. \mult and \div depend on it.
  relations: ?u21 = null,

  fn strip(
    ctx  : *Context,
    local: std.mem.Allocator,
    res  : Result
  ) !StrippedResult {
    return switch (res) {
      .unfinished_function => |t| StrippedResult{.unfinished_function = t},
      .unfinished_record   => |t| StrippedResult{.unfinished_record = t},
      .unfinished_variable => |t| StrippedResult{.unfinished_variable = t},
      .unfinished_type     => |t| StrippedResult{.unfinished_type = t},
      .variable            => |v| StrippedResult{.variable = v},
      .known               => |index| {
        for (ctx.dependencies.items) |item| {
          if (item == index) return StrippedResult.unknown;
        }
        try ctx.dependencies.append(local, index);
        return StrippedResult.unknown;
      },
      .unknown => StrippedResult.unknown,
      .failed => StrippedResult.poison,
    };
  }

  /// manually establish a link to the symbol of the given name. used for some
  /// system.ny bootstrapping.
  pub fn establishLink(
    ctx  : *Context,
    intpr: *Interpreter,
    name : []const u8,
  ) !StrippedResult {
    const res = try ctx.resolveNameFn(ctx, name, model.Position.intrinsic());
    return try ctx.strip(intpr.allocator(), res);
  }

  /// try to resolve an unresolved symbol reference in the context.
  pub fn resolveSymbol(
    ctx  : *Context,
    intpr: *Interpreter,
    item : *model.Node.UnresolvedSymref,
  ) nyarna.Error!StrippedResult {
    switch (ctx.target) {
      .ns => |ns| if (ns == item.ns) {
        const res = try ctx.resolveNameFn(ctx, item.name, item.node().pos);
        if (res == .unknown) if (ctx.parent) |p| {
          return try p.resolveSymbol(intpr, item);
        };
        return try ctx.strip(intpr.allocator(), res);
      },
      .t => {},
    }
    return StrippedResult.unknown;
  }

  /// try to resolve an unresolved access node in the context.
  pub fn resolveAccess(
    ctx    : *Context,
    intpr  : *Interpreter,
    subject: *model.Node,
    name   : *model.Node.Literal,
    stage  : Interpreter.Stage,
  ) !AccessData {
    switch (ctx.target) {
      .ns => {},
      .t => |t| {
        switch (subject.data) {
          .resolved_symref => |*rsym| switch (rsym.sym.data) {
            .@"type" => |st| if (t.eql(st)) return AccessData{
              .result = try ctx.strip(intpr.allocator(),
                try ctx.resolveNameFn(ctx, name.content, name.node().pos)),
              .is_prefix = false,
            },
            else => {},
          },
          else => {},
        }
        const pt = (try intpr.probeType(subject, stage, false)) orelse {
          // typically means that we hit a variable in a function body. If so,
          // we just assume that this variable has the \declare type.
          // This means we'll resolve the name of this access in our defs to
          // discover dependencies.
          // This will overreach but we accept that for now.
          // we ignore the result and return .unknown to avoid linking to a
          // possibly wrong function.
          _ = try ctx.strip(intpr.allocator(),
            try ctx.resolveNameFn(ctx, name.content, name.node().pos));
          return AccessData{.result = .unknown, .is_prefix = true};
        };
        if (t.eql(pt)) return AccessData{
          .result = try ctx.strip(intpr.allocator(),
            try ctx.resolveNameFn(ctx, name.content, name.node().pos)),
          .is_prefix = true,
        };
      }
    }
    return AccessData{.result = .unknown, .is_prefix = false};
  }
};

/// Result of resolving an accessor chain.
pub const Chain = union(enum) {
  /// chain descends into a runtime value. The base will be either a variable
  /// or an arbitrary expression.
  runtime: struct {
    base: *model.Node,
    /// command character used for the base
    ns: u15,
    /// list of items to descend into at runtime.
    indexes: std.ArrayList(model.Node.Assign.PathItem) = .empty,
    /// the current type of the accessed value.
    t: model.Type,
    /// position of the last resolved name in the chain.
    last_name_pos: model.Position,
    /// if true, base is unresolved and chain has been calculated on its
    /// currently known return type (possibly as part of a fixpoint iteration).
    preliminary: bool,
  },
  /// last chain item was resolved to a symbol.
  sym_ref: struct {
    ns: u15,
    sym: *model.Symbol,
    name_pos: model.Position,
    /// set if target symbol is declare in the namespace of a type and has
    /// been accessed via an expression of that type. Such a reference must
    /// directly be called.
    prefix: ?*model.Node = null,
    /// set if the symref has been resolved on a preliminary type, for example
    /// due to fixpoint iteration.
    preliminary: bool,
  },
  /// last chain item was resolved to a function that is not yet fully known.
  /// however what is known is its (possibly preliminary) return type with
  /// which we can continue discovering types, if it is called.
  function_returning: struct {
    /// command character used for the base
    ns: u15,
    returns: model.Type,
  },
  /// the resolution failed because an identifier in the chain could not be
  /// resolved – this is not necessarily an error since the chain may be
  /// successfully resolved later. The value is the namespace.
  failed: u15,
  /// this will be set if the chain is guaranteed to be faulty.
  poison,

  fn symRef(
    ns         : u15,
    sym        : *model.Symbol,
    prefix     : ?*model.Node,
    name_pos   : model.Position,
    preliminary: bool,
  ) Chain {
    return .{.sym_ref = .{
      .ns = ns, .sym = sym, .prefix = prefix, .name_pos = name_pos,
      .preliminary = preliminary,
    }};
  }

  fn runtimeChain(
    ns           : u15,
    base         : *model.Node,
    indexes      : std.ArrayList(model.Node.Assign.PathItem),
    t            : model.Type,
    last_name_pos: model.Position,
    preliminary  : bool,
  ) Chain {
    return .{.runtime = .{
      .ns = ns, .base = base, .indexes = indexes, .t = t,
      .last_name_pos = last_name_pos, .preliminary = preliminary,
    }};
  }

  fn functionReturning(t: model.Type, ns: u15) Chain {
    return .{.function_returning = .{.returns = t, .ns = ns}};
  }
};

/// Represents a chain that can be called.
pub const CallContext = union(enum) {
  known: struct {
    target   : *model.Node,
    ns       : u15,
    signature: *const model.Signature,
    first_arg: ?*model.Node,
  },
  unknown, poison,

  fn chainIntoCallCtx(
    intpr : *Interpreter,
    target: *model.Node,
    t     : model.Type,
    ns    : u15,
  ) !CallContext {
    const callable = switch (t) {
      .structural => |strct| switch (strct.*) {
        .callable => |*callable| callable,
        else => null,
      },
      .named => |named| switch (named.data) {
        .poison => return CallContext.poison,
        else => null,
      },
    } orelse {
      intpr.ctx.logger.CantBeCalled(&.{t.at(target.pos)});
      return CallContext.poison;
    };
    return CallContext{.known = .{
      .target = target,
      .ns = ns,
      .signature = callable.sig,
      .first_arg = null,
    }};
  }

  pub fn fromChain(
    intpr: *Interpreter,
    node : *model.Node,
    res  : Chain,
  ) !CallContext {
    switch (res) {
      .runtime => |rc| {
        if (rc.preliminary) return .unknown;
        const subject = if (rc.indexes.items.len == 0) rc.base
        else (try intpr.node_gen.raccess(
          node.pos, rc.base, rc.indexes.items, rc.last_name_pos, rc.ns)).node();
        return try chainIntoCallCtx(intpr, subject, rc.t, rc.ns);
      },
      .sym_ref => |*sr| {
        // node is not a resolved_symref if we are calling via prefix. In that
        // case, we need to create a proper symref node that we are calling.
        const target = if (node.data == .resolved_symref) node
        else (try intpr.node_gen.rsymref(node.pos, .{
          .ns = sr.ns, .sym = sr.sym, .name_pos = sr.name_pos,
        })).node();
        switch (sr.sym.data) {
          .func => |func| {
            return CallContext{.known = .{
              .target = target,
              .ns = sr.ns,
              .signature = func.sig(),
              .first_arg = sr.prefix,
            }};
          },
          .@"type" => |t| {
            const constructor_type = try intpr.ctx.types().typeType(t);
            switch (constructor_type) {
              .structural => |strct| switch (strct.*) {
                .callable => |*callable| {
                  return CallContext{.known = .{
                    .target = target,
                    .ns = undefined,
                    .signature = callable.sig,
                    .first_arg = null,
                  }};
                },
                else => {},
              },
              .named => |named| switch (named.data) {
                .poison => return .poison,
                else => {},
              }
            }
            intpr.ctx.logger.CantBeCalled(&.{constructor_type.at(node.pos)});
            return CallContext.poison;
          },
          .prototype => |pt| {
            return CallContext{.known = .{
              .target = node,
              .ns = undefined,
              .signature = if (
                intpr.ctx.types().prototypeConstructor(pt).callable
              ) |c| c.sig else {
                intpr.ctx.logger.ConstructorUnavailable(node.pos);
                return .poison;
              },
              .first_arg = null,
            }};
          },
          .poison, .variable => unreachable,
        }
      },
      .function_returning, .failed => return .unknown,
      .poison => return .poison,
    }
  }
};

/// result of trying to resolve an access item
const AccessResult = union(enum) {
  field: struct {
    access: struct {
      t    : *model.Type.Record,
      index: usize,
    },
    t: model.Type,
  },
  symbol: *model.Symbol,
};

const Resolver = @This();

intpr: *Interpreter,
stage: Interpreter.Stage,
/// if set, the frame whose variables are established while resolving: when
/// the resolver reaches a `var_decl` node, it establishes its variables in
/// the frame, so that the references that follow in the same scope resolve
/// to them.
frame: ?*Interpreter.FrameCtx = null,
/// the capture variables of the `Capture` nodes around the node that is
/// resolved. The keyword that owns a capture establishes its variables only
/// when it is executed, which has not happened yet in code that is resolved
/// before (a template). A reference to a name that such a variable will have
/// must not be resolved to another symbol that has the name already.
captures: ?*const Captures = null,

const Captures = struct {
  vars: []const model.Value.Ast.VarDef,
  next: ?*const Captures,
};

/// the namespace of the capture variable that will hide the given symbol, if
/// there is one around the node that is resolved: it has the symbol's name,
/// and the symbol is the one that its namespace finds for the name. Symbols of
/// the same name in other namespaces are not affected.
fn hiddenByCapture(
  self : Resolver,
  sym  : *model.Symbol,
  level: u16,
) ?u15 {
  var cur = self.captures;
  while (cur) |c| : (cur = c.next) {
    for (c.vars) |v| if (std.mem.eql(u8, v.name, sym.name)) {
      if (self.intpr.namespace(v.ns).lookup(v.name, level) == sym) return v.ns;
    };
  }
  return null;
}

/// the number of bytes of the command character of the given namespace.
fn commandCharLen(self: Resolver, ns: u15) u3 {
  var iter = self.intpr.command_characters.iterator();
  while (iter.next()) |entry| if (entry.value_ptr.* == ns) {
    return @intCast(std.unicode.utf8CodepointSequenceLength(
      entry.key_ptr.*) catch 1);
  };
  return 1;
}

/// whether a reference by the given name is inside the scope of a capture
/// variable of that name.
fn isCaptured(self: Resolver, ns: u15, name: []const u8) bool {
  var cur = self.captures;
  while (cur) |c| : (cur = c.next) {
    for (c.vars) |v| if (v.ns == ns and std.mem.eql(u8, v.name, name)) {
      return true;
    };
  }
  return false;
}

pub fn init(intpr: *Interpreter, stage: Interpreter.Stage) Resolver {
  return .{.intpr = intpr, .stage = stage};
}

/// the names of the accesses generated for indexing, see Parser.Impl.
pub const getter_name = ":getter";
pub const setter_name = ":setter";

/// returns the `{getter}` or `{setter}` of the given type, if any.
fn findAccessor(
  intpr: *Interpreter,
  t    : model.Type,
  kind : model.Symbol.Accessor,
) nyarna.Error!?*model.Symbol {
  if (intpr.type_namespaces.getPtr(t)) |ns| {
    if (ns.accessors.slot(kind).*) |sym| return sym;
  }
  if (try intpr.ctx.types().instanceSymsOf(t)) |isyms| {
    var pair = try isyms.accessors(intpr.ctx);
    if (pair.slot(kind).*) |sym| return sym;
  }
  switch (t) {
    .named => |named| switch (named.data) {
      .record => |*rec| for (rec.embeds) |embed| {
        if (try findAccessor(intpr, embed.t.typedef(), kind)) |sym| return sym;
      },
      else => {},
    },
    else => {},
  }
  return null;
}

fn searchAccessible(
  intpr: *Interpreter,
  t    : model.Type,
  name : []const u8
) nyarna.Error!?AccessResult {
  if (std.mem.eql(u8, name, getter_name)) {
    return if (try findAccessor(intpr, t, .getter)) |sym| (
      AccessResult{.symbol = sym}
    ) else null;
  } else if (std.mem.eql(u8, name, setter_name)) {
    return if (try findAccessor(intpr, t, .setter)) |sym| (
      AccessResult{.symbol = sym}
    ) else null;
  }
  switch (t) {
    .named => |named| switch (named.data) {
      .record => |*rec| {
        for (
          rec.constructor.sig.parameters[rec.first_own..], 0..
        ) |field, index| {
          if (std.mem.eql(u8, field.name, name)) {
            return AccessResult{
              .field = .{
                .access = .{.t = rec, .index = index},
                .t = field.spec.t,
              },
            };
          }
        }
      },
      else => {},
    },
    else => {},
  }
  if (intpr.type_namespaces.get(t)) |ns| {
    if (ns.data.get(name)) |sym| return AccessResult{.symbol = sym};
  }
  if (try intpr.ctx.types().instanceSymsOf(t)) |isyms| {
    if (try isyms.findFunc(intpr.ctx, name)) |sym| {
      return AccessResult{.symbol = sym};
    }
    if (try isyms.findType(intpr.ctx, name)) |sym| {
      return AccessResult{.symbol = sym};
    }
  }
  switch (t) {
    .named => |named| switch (named.data) {
      .record => |*rec| {
        for (rec.embeds) |embed| {
          if (try searchAccessible(intpr, embed.t.typedef(), name)) |res| {
            return res;
          }
        }
      },
      else => {},
    },
    else => {},
  }
  return null;
}

/// the values of an enum can be accessed via its namespace, e.g.
/// `\Bool::true`. They are not symbols, but resolve to the enum value. Symbols
/// in the type's namespace (functions and member types) take precedence.
fn enumValue(
  intpr: *Interpreter,
  t    : model.Type,
  name : []const u8,
  pos  : model.Position,
) !?*model.Expression {
  const e = switch (t) {
    .named => |named| switch (named.data) {
      .@"enum" => |*en| en,
      else => return null,
    },
    .structural => return null,
  };
  if (!e.values.contains(name)) return null;
  const val = (try intpr.ctx.enumFrom(pos, name, e)) orelse return null;
  return try intpr.ctx.createValueExpr(val.value());
}

fn resolveSymref(self: Resolver, rs: *model.Node.ResolvedSymref) Chain {
  switch (rs.sym.data) {
    .poison   => return Chain.poison,
    .variable => |*v| {
      if (v.macro_param) |index| {
        // a reference to a parameter of the macro whose body is resolved. The
        // argument is not known before the macro is called, so the
        // reference stays as it is until it is replaced.
        const ns = rs.ns;
        const node = rs.node();
        node.data = .{.macro_arg = .{
          .ns = ns, .index = index, .name = rs.sym.name,
          .name_pos = rs.name_pos,
        }};
        return Chain{.failed = ns};
      }
      if (v.spec.t.isNamed(.every)) {
        if (self.stage.kind == .intermediate) return Chain{.failed = rs.ns};
        // the variable never got its type, which happens if the expression
        // it is initialized with could not be interpreted. An error has been
        // reported for that, so this is a follow-up.
        return Chain.poison;
      } else {
        return Chain.runtimeChain(
          rs.ns, rs.node(), .empty, v.spec.t, rs.name_pos, false);
      }
    },
    else => {},
  }
  return Chain.symRef(rs.ns, rs.sym, null, rs.name_pos, false);
}

fn fromResult(
  self    : Resolver,
  node    : *model.Node,
  ns      : u15,
  name    : []const u8,
  name_pos: model.Position,
  res     : Context.StrippedResult,
  stage   : Interpreter.Stage,
) nyarna.Error!Chain {
  switch (res) {
    .variable => |v| {
      node.data = .{.resolved_symref = .{
        .sym = v.sym(),
        .ns = ns,
        .name_pos = name_pos,
      }};
      std.debug.assert(!v.spec.t.isNamed(.every));
      return Chain.runtimeChain(ns, node, .empty, v.spec.t, name_pos, false);
    },
    .poison  => {
      node.data = .poison;
      return Chain.poison;
    },
    .unknown => switch (stage.kind) {
      .keyword => {
        self.intpr.ctx.logger.CannotResolveImmediately(node.pos);
        return Chain.poison;
      },
      .final => {
        self.intpr.ctx.logger.UnknownSymbol(node.pos, name);
        node.data = .poison;
        return Chain.poison;
      },
      .assumed => unreachable,
      else => return Chain{.failed = ns},
    },
    .unfinished_function, .unfinished_record =>
      |t| return Chain.functionReturning(t, ns),
    .unfinished_variable => |t|
      return Chain.runtimeChain(ns, node, .empty, t, name_pos, true),
    // a reference to a type of the surrounding \declare that has not been
    // finalized yet, e.g. a named Sequence used as type of a record field.
    // The type is only used to construct other types, see
    // `Context.Result.unfinished_type`.
    .unfinished_type => |t| {
      const expr = try self.intpr.ctx.createValueExpr(
        (try self.intpr.ctx.values.@"type"(node.pos, t)).value());
      node.data = .{.expression = expr};
      return Chain.runtimeChain(
        ns, node, .empty, expr.expected_type, name_pos, false);
    },
  }
}

fn resolveUAccess(
  self: Resolver,
  uacc: *model.Node.UnresolvedAccess,
) nyarna.Error!Chain {
  const name_lit: ?*model.Node.Literal = switch (uacc.name.data) {
    .literal => |*lit| lit,
    .poison  => null,
    else     => if (
      try self.intpr.associate(
        uacc.name, self.intpr.ctx.types().text().predef(), self.stage)
    ) |expr| blk: {
      const value = try self.intpr.ctx.evaluate(expr);
      switch (value.data) {
        .text   => |*txt| {
          uacc.name.data = .{.literal = .{
            .kind    = .text,
            .content = txt.content,
          }};
          break :blk &uacc.name.data.literal;
        },
        .poison => {
          uacc.name.data = .poison;
          break :blk null;
        },
        else => unreachable,
      }
    } else null
  };

  var res = try self.resolveChain(uacc.subject);
  // the type whose namespace has been searched, for the error message.
  var subject_type: ?model.Type = null;
  const ns = switch (res) {
    // access on an unknown function. can't be resolved.
    .function_returning => |*fr| fr.ns,
    .runtime => |*rc| blk: {
      // an error has been logged for the subject already.
      if (rc.t.isNamed(.poison)) return Chain.poison;
      const type_val = switch (rc.base.data) {
        .expression => |expr| switch (expr.data) {
          .value => |val| switch (val.data) {
            .@"type" => |tv| if (rc.indexes.items.len == 0) tv else null,
            else => null,
          },
          else => null,
        },
        else => null,
      };

      subject_type = if (type_val) |tv| tv.t else rc.t;
      if (type_val) |tv| {
        if (name_lit) |name| {
          const found = try searchAccessible(self.intpr, tv.t, name.content);
          if (found == null) {
            if (
              try enumValue(self.intpr, tv.t, name.content, uacc.name.pos)
            ) |expr| {
              uacc.node().data = .{.expression = expr};
              return Chain.runtimeChain(
                rc.ns, uacc.node(), .empty, expr.expected_type,
                uacc.name.pos, false);
            }
          }
        }
      }
      if (
        if (name_lit) |name| (
          try searchAccessible(
            self.intpr, if (type_val) |tv| tv.t else rc.t, name.content)
        ) else @as(?AccessResult, null)
      ) |sr| switch (sr) {
        .field => |field| {
          if (type_val != null) {
            self.intpr.ctx.logger.FieldAccessWithoutInstance(uacc.node().pos);
            return .poison;
          } else {
            try rc.indexes.append(
              self.intpr.allocator(), .{.field = .{
                .t     = field.access.t,
                .index = field.access.index,
              }});
            rc.t = field.t;
            return res;
          }
        },
        .symbol => |sym| {
          if (sym.data == .poison) return Chain.poison;
          if (type_val != null) {
            return Chain.symRef(
              rc.ns, sym, null, rc.last_name_pos, false);
          }
          const subject = if (rc.indexes.items.len == 0) rc.base
            else (try self.intpr.node_gen.raccess(
              uacc.node().pos, rc.base, rc.indexes.items, rc.last_name_pos,
              rc.ns)).node();
          return Chain.symRef(
            rc.ns, sym, subject, uacc.name.pos, rc.preliminary);
        },
      };
      break :blk rc.ns;
    },
    .sym_ref => |ref| blk: {
      if (!ref.preliminary and ref.prefix != null) {
        self.intpr.ctx.logger.PrefixedSymbolMustBeCalled(uacc.subject.pos);
        return Chain.poison;
      }
      switch (ref.sym.data) {
        .func => |func| {
          subject_type = func.callable.typedef();
          const target = (
            if (name_lit) |name| (
              try searchAccessible(
                self.intpr, func.callable.typedef(), name.content)
            ) else @as(?AccessResult, null)
          ) orelse break :blk ref.ns;
          switch (target) {
            .field => unreachable, // OPPORTUNITY: do functions have fields?
            .symbol => |sym| {
              if (sym.data == .poison) return .poison;
              return Chain.symRef(
                ref.ns, sym, uacc.subject, uacc.name.pos, ref.preliminary);
            },
          }
        },
        .@"type" => |t| {
          subject_type = t;
          const target = (
            if (name_lit) |name| (
              try searchAccessible(self.intpr, t, name.content)
            ) else @as(?AccessResult, null)
          ) orelse {
            if (name_lit) |name| if (
              try enumValue(self.intpr, t, name.content, uacc.name.pos)
            ) |expr| {
              uacc.node().data = .{.expression = expr};
              return Chain.runtimeChain(
                ref.ns, uacc.node(), .empty, expr.expected_type,
                uacc.name.pos, false);
            };
            break :blk ref.ns;
          };
          switch (target) {
            .field => {
              self.intpr.ctx.logger.FieldAccessWithoutInstance(
                uacc.node().pos);
              return .poison;
            },
            .symbol => |sym| {
              if (sym.data == .poison) return .poison;
              return Chain.symRef(
                ref.ns, sym, null, ref.name_pos, ref.preliminary);
            },
          }
        },
        .variable, .poison, .prototype => unreachable,
      }
    },
    .failed => |ns| ns,
    .poison => return res,
  };

  // during resolution there may still be unresolved accesses to the
  // current type's namespace, so we don't poison in that case yet.
  if (self.stage.kind != .intermediate or uacc.name.data == .poison) {
    if (name_lit) |name| {
      const subject = (
        subject_type orelse self.intpr.ctx.types().poison()
      ).at(uacc.node().pos);
      if (std.mem.eql(u8, name.content, getter_name)) {
        self.intpr.ctx.logger.NoGetter(&.{subject});
      } else if (std.mem.eql(u8, name.content, setter_name)) {
        self.intpr.ctx.logger.NoSetter(&.{subject});
      } else {
        self.intpr.ctx.logger.UnknownSymbol(uacc.name.pos, name.content);
      }
      const node = uacc.node();
      node.data = .poison;
    }
    return Chain.poison;
  } else if (self.stage.resolve_ctx) |ctx| {
    if (name_lit) |name| {
      const ares = try ctx.resolveAccess(
        self.intpr, uacc.subject, name, self.stage);
      return try self.fromResult(
        uacc.node(), ns, name.content, uacc.name.pos, ares.result, self.stage);
    }
  }
  return Chain{.failed = ns};
}

fn resolveUCall(
  self : Resolver,
  ucall: *model.Node.UnresolvedCall,
) nyarna.Error!Chain {
  var res = try self.resolveChain(ucall.target);
  switch (res) {
    .function_returning => |*fr| {
      return Chain.runtimeChain(fr.ns, ucall.target, .empty, fr.returns,
        ucall.node().pos.after(), true);
    },
    .runtime => |*rc| {
      if (rc.preliminary) {
        switch (rc.t) {
          .structural => |strct| switch (strct.*) {
            .callable => |*callable| {
              return Chain.runtimeChain(
                rc.ns, ucall.node(), .empty, callable.sig.returns,
                ucall.node().pos.after(), true
              );
            },
            else => {},
          },
          else => {},
        }
        return Chain{.failed = rc.ns}; // TODO: or poison (?)
      } else {
        const expr = (
          try self.intpr.interpretCallToChain(ucall, res, self.stage)
        ) orelse return Chain{.failed = rc.ns};
        const node = ucall.node();
        node.data = .{.expression = expr};
        return Chain.runtimeChain(
          undefined, node, .empty, expr.expected_type, rc.last_name_pos, false);
      }
    },
    .sym_ref => |*sr| {
      if (sr.preliminary) {
        switch (sr.sym.data) {
          .func => |f|
            return Chain.runtimeChain(sr.ns, ucall.node(), .empty,
              f.callable.sig.returns, sr.name_pos, true),
          .variable => |*v| {
            switch (v.spec.t) {
              .structural => |strct| switch (strct.*) {
                .callable => |*callable| return Chain.runtimeChain(
                  sr.ns, ucall.node(), .empty, callable.sig.returns,
                  sr.name_pos, true),
                else => {},
              },
              else => {},
            }
            return Chain{.failed = sr.ns};
          },
          .@"type" => |t| return Chain.runtimeChain(
            sr.ns, ucall.node(), .empty, t, sr.name_pos, true),
          // since prototypes cannot be assigned to variables or returned
          // from functions, delayed resolution can never result in a
          // prototype.
          .prototype => unreachable,
          .poison => return Chain.poison,
        }
      } else {
        const expr = (
          try self.intpr.interpretCallToChain(ucall, res, self.stage)
        ) orelse return Chain{.failed = sr.ns};
        const node = ucall.node();
        node.data = .{.expression = expr};
        return Chain.runtimeChain(
          undefined, node, .empty, expr.expected_type, sr.name_pos, false);
      }
    },
    .failed, .poison => return res,
  }
}

/// resolves an accessor chain of *model.Node. if stage.kind != .intermediate,
/// failure to resolve the base symbol will be reported as error and
/// .poison will be returned; else .failed will be returned.
pub fn resolveChain(
  self : Resolver,
  chain: *model.Node,
) nyarna.Error!Chain {
  var ns: u15 = undefined;
  const last_name_pos = switch (chain.data) {
    .macro_arg         => |*ma| return Chain{.failed = ma.ns},
    .resolved_symref   => |*rs| return self.resolveSymref(rs),
    .unresolved_access => |*uacc| return try self.resolveUAccess(uacc),
    .unresolved_call   => |*ucall| return try self.resolveUCall(ucall),
    .unresolved_symref => |*usym| {
      const namespace = self.intpr.namespace(usym.ns);
      const name_pos = usym.namePos();
      if (self.isCaptured(usym.ns, usym.name)) {
        // the capture variable will be established later. This is only
        // reached before the keyword is executed, which is not the final
        // stage.
        return Chain{.failed = usym.ns};
      } else if (namespace.lookup(usym.name, chain.level)) |sym| {
        chain.data = .{.resolved_symref = .{
          .ns = usym.ns, .sym = sym, .name_pos = name_pos,
        }};
        return self.resolveSymref(&chain.data.resolved_symref);
      } else if (self.stage.resolve_ctx) |ctx| {
        return try self.fromResult(chain, usym.ns, usym.name, name_pos,
          try ctx.resolveSymbol(self.intpr, usym), self.stage);
      } else switch (self.stage.kind) {
        .keyword => {
          self.intpr.ctx.logger.CannotResolveImmediately(chain.pos);
          return Chain.poison;
        },
        .final => {
          self.intpr.ctx.logger.UnknownSymbol(chain.pos, usym.name);
          chain.data = .poison;
          return Chain.poison;
        },
        .assumed => unreachable,
        else => return Chain{.failed = usym.ns},
      }
    },
    .resolved_access => |*racc| blk: {
      ns = racc.ns;
      break :blk racc.last_name_pos;
    },
    else => chain.pos.after(),
  };

  if (try self.intpr.tryInterpret(chain, self.stage)) |expr| {
    chain.data = .{.expression = expr};
    return Chain.runtimeChain(
      undefined, chain, .empty, expr.expected_type, last_name_pos, false);
  } else return switch (self.stage.kind) {
    .intermediate => Chain{.failed = ns},
    else => Chain.poison,
  };
}

/// true iff the given call target is the keyword \mult or \div. This
/// occurs in fullast content, where keywords are not called immediately.
fn callsIntrinsicOp(self: Resolver, target: *model.Node) bool {
  if (!self.intpr.ctx.types().system_loaded) return false;
  const sym = switch (target.data) {
    .resolved_symref => |rs| rs.sym,
    else => return false,
  };
  const func = switch (sym.data) {
    .func => |f| f,
    else => return false,
  };
  const index = switch (func.data) {
    .ext => |ext| ext.impl_index,
    else => return false,
  };
  const keywords = &self.intpr.ctx.data.system_keywords;
  return index == keywords.mult or index == keywords.div;
}

/// \mult and \div use the relationships of the enclosing \declare, which
/// must therefore be established before them. This registers a dependency on
/// the declare's relations, if any.
fn relationsDependency(self: Resolver) !void {
  var cur = self.stage.resolve_ctx;
  while (cur) |ctx| : (cur = ctx.parent) {
    if (ctx.relations) |index| {
      _ = try ctx.strip(self.intpr.allocator(), .{.known = index});
      return;
    }
  }
}

/// Calls of `\var` and of macros inside of a frame are executed when the frame
/// resolves its body, if that has not happened yet. This is the case if they
/// have been given as `fullast`, e.g. in the template of a macro. They may
/// declare variables, which the frame needs to establish where the call is.
/// Returns true if the call has been executed, in which case it has been
/// resolved, too.
fn executeInFrame(self: Resolver, node: *model.Node) nyarna.Error!bool {
  const callee: *model.Symbol = switch (node.data) {
    .resolved_call => |*rc| switch (rc.target.data) {
      .resolved_symref => |*rs| rs.sym,
      else => return false,
    },
    .unresolved_call => |*uc| switch (try self.resolveChain(uc.target)) {
      .sym_ref => |sr| sr.sym,
      else => return false,
    },
    else => return false,
  };
  const func = switch (callee.data) {
    .func => |f| f,
    else  => return false,
  };
  const is_var = func.data == .ext and std.mem.eql(u8, callee.name, "var") and
    std.mem.eql(u8, func.defined_at.source.locator.repr, ".std.system");
  const is_macro = func.sig().returns.isNamed(.ast) and func.data != .ext;
  if (!is_var and !is_macro) return false;

  self.intpr.defer_vars += 1;
  defer self.intpr.defer_vars -= 1;
  const result = try self.intpr.tryInterpret(node, .{
    .kind = .intermediate, .resolve_ctx = self.stage.resolve_ctx,
  });
  if (result) |expr| {
    node.data = .{.expression = expr};
    return true;
  }
  // the call has been replaced by what it generated, or it could not be
  // executed yet.
  switch (node.data) {
    .resolved_call, .unresolved_call => return false,
    else => {},
  }
  try self.resolve(node);
  return true;
}

/// resolves a subtree that is a scope of its own, e.g. an argument of a call:
/// variables that are established inside of it are not visible behind it, and
/// their slots in the frame may be used again.
fn resolveScoped(self: Resolver, node: *model.Node) nyarna.Error!void {
  const frame = self.frame orelse return try self.resolve(node);
  const mark = try self.intpr.markSyms();
  const live = frame.live;
  defer {
    self.intpr.resetSyms(mark);
    frame.live = live;
  }
  try self.resolve(node);
}

/// resolves nodes that share one scope, like the items of a sorter block.
fn resolveScopedItems(self: Resolver, items: []*model.Node) nyarna.Error!void {
  const frame = self.frame orelse {
    for (items) |item| try self.resolve(item);
    return;
  };
  const mark = try self.intpr.markSyms();
  const live = frame.live;
  defer {
    self.intpr.resetSyms(mark);
    frame.live = live;
  }
  for (items) |item| try self.resolve(item);
}

/// resolves a subtree that is the body of another frame. The variables in it
/// are established by whatever owns that frame.
fn resolveNested(self: Resolver, node: *model.Node) nyarna.Error!void {
  var inner = self;
  inner.frame = null;
  try inner.resolve(node);
}

/// resolves the content of an `Ast` value, which is in the scope of its
/// capture variables.
fn resolveAst(self: Resolver, ast: *model.Value.Ast) nyarna.Error!void {
  if (ast.capture.len == 0) return try self.resolve(ast.root);
  const captures = Captures{.vars = ast.capture, .next = self.captures};
  var inner = self;
  inner.captures = &captures;
  try inner.resolve(ast.root);
}

/// try to resolve all unresolved names in the given node.
pub fn resolve(
  self: Resolver,
  node: *model.Node,
) nyarna.Error!void {
  switch (node.data) {
    .macro_arg         => {},
    .unrolled          => |un| try self.resolve(un.inner),
    .assign            => |ass| {
      switch (ass.target) {
        .unresolved => |ures| try self.resolve(ures),
        .resolved   => {},
      }
      try self.resolveScoped(ass.replacement);
    },
    .backend  => |ba| {
      if  (ba.vars)  |vnode| try self.resolveNested(vnode);
      for (ba.funcs) |def|   try self.resolveNested(def.content);
      if  (ba.body)  |bval|  try self.resolveNested(bval.root);
    },
    .@"if" => |ifn| {
      try self.resolveScoped(ifn.condition);
      try self.resolveScoped(ifn.then.root);
      if (ifn.@"else") |en| try self.resolveScoped(en);
    },
    .concat     => |con| for (con.items) |item| try self.resolve(item),
    .builtin_type => {},
    .builtingen => |bgen| {
      switch (bgen.params) {
        .unresolved => |unode| try self.resolve(unode),
        .resolved   => |res| for (res.locations) |lref| switch (lref) {
          .node => |lnode| try self.resolve(lnode.node()),
          .expr, .value, .poison => {},
        },
        .pregen => {},
      }
      switch (bgen.returns) {
        .node => |rnode| try self.resolve(rnode),
        .expr => {},
      }
    },
    .capture    => |cap| {
      const captures = Captures{.vars = cap.vars, .next = self.captures};
      var inner = self;
      inner.captures = &captures;
      try inner.resolve(cap.content);
    },
    .definition => |def| try self.resolve(def.content),
    .@"for"     => |f| {
      try self.resolveScoped(f.input);
      if (f.collector) |cnode| try self.resolveScoped(cnode);
      try self.resolveNested(f.body);
    },
    .expression => |expr| switch (expr.data) {
      .value => |value| switch (value.data) {
        .ast => |*ast| try self.resolveAst(ast),
        else => {},
      },
      // the parser interprets a reference to a variable right away.
      .var_retrieval => |vr| if (self.hiddenByCapture(vr.variable.sym(), node.level)) |ns| {
        node.data = .{.unresolved_symref = .{
          .ns         = ns,
          .name       = vr.variable.sym().name,
          .nschar_len = self.commandCharLen(ns),
        }};
      },
      else => {},
    },
    .funcgen => |fgen| {
      switch (fgen.params) {
        .unresolved => |pnode| try self.resolve(pnode),
        .resolved   => |res| for (res.locations) |lref| switch (lref) {
          .node => |lnode| try self.resolve(lnode.node()),
          .expr, .value, .poison => {},
        },
        .pregen => {},
      }
      try self.resolveNested(fgen.body);
    },
    .gen_concat       => |gc| try self.resolve(gc.inner),
    .gen_enum         => |ge| for (ge.values) |vi| try self.resolve(vi.node),
    .gen_intersection => |gi| for (gi.types) |item| try self.resolve(item.node),
    .gen_list         => |gl| try self.resolve(gl.inner),
    .gen_map          => |gm| {
      try self.resolve(gm.key);
      try self.resolve(gm.value);
    },
    .gen_dimension    => {},
    .gen_numeric      => |gn| {
      try self.resolve(gn.base);
      for ([_]?*model.Node{gn.min, gn.max, gn.exp, gn.rounding}) |item| {
        if (item) |n| try self.resolve(n);
      }
    },
    .gen_optional  => |go| try self.resolve(go.inner),
    .gen_unique    => |gu| if (gu.constr_params) |pn| try self.resolve(pn),
    .gen_prototype => |gp| {
      switch (gp.params) {
        .unresolved => |unode| try self.resolve(unode),
        .resolved   => |res| for (res.locations) |lref| switch (lref) {
          .node => |lnode| try self.resolve(lnode.node()),
          .expr => |expr| switch (expr.data) {
            .value => |value| switch (value.data) {
              .ast => |*ast| try self.resolveAst(ast),
              else => {},
            },
            else => {},
          },
          .value, .poison => {},
        },
        .pregen => {},
      }
      if (gp.constructor) |n| try self.resolve(n);
    },
    .gen_record => |gr| {
      switch (gr.fields) {
        .unresolved => |unode| try self.resolve(unode),
        .resolved   => |res| for (res.locations) |lref| switch (lref) {
          .node => |lnode| try self.resolve(lnode.node()),
          .expr => |expr| switch (expr.data) {
            .value => |value| switch (value.data) {
              .ast => |*ast| try self.resolveAst(ast),
              else => {},
            },
            else => {},
          },
          .value, .poison => {},
        },
        .pregen => {},
      }
      if (gr.abstract) |anode| try self.resolve(anode);
      for (gr.embed) |embed| try self.resolve(embed.node);
    },
    .gen_sequence => |gs| {
      for (gs.inner) |item| try self.resolve(item.node);
      for ([_]?*model.Node{gs.direct, gs.auto}) |cur| {
        if (cur) |n| try self.resolve(n);
      }
    },
    .gen_textual => |*gt| if (self.stage.resolve_ctx) |ctx| {
      // bootstrapping for system.ny
      if (std.mem.eql(u8, ".std.system", gt.node().pos.source.locator.repr)) {
        _ = try ctx.establishLink(self.intpr, "UnicodeCategory");
        for (gt.categories) |cat| try self.resolve(cat.node);
        for ([_]?*model.Node{gt.exclude_chars, gt.include_chars}) |cur| {
          if (cur) |n| try self.resolve(n);
        }
      }
    },
    .highlighter => |*hl| {
      try self.resolve(hl.syntax);
      for (hl.renderers) |renderer| try self.resolveNested(renderer.content);
    },
    .import, .literal => {},
    .location => |loc| {
      try self.resolve(loc.name);
      if (loc.@"type") |tnode| try self.resolve(tnode);
      if (loc.default) |dnode| try self.resolve(dnode);
      for (loc.annotations) |anode| try self.resolve(anode);
    },
    .map => |map| {
      try self.resolveScoped(map.input);
      if (map.func) |fnode| try self.resolveScoped(fnode);
      if (map.collector) |cnode| try self.resolveScoped(cnode);
    },
    .match => |mat| {
      try self.resolveScoped(mat.subject);
      for (mat.cases) |case| {
        try self.resolveScoped(case.t);
        try self.resolveNested(case.content.root);
      }
      if (mat.generic) |gen| try self.resolveAst(gen);
    },
    .matcher => |mtr| {
      try self.resolve(mtr.body.node());
      if (mtr.input) |i| try self.resolveScoped(i);
    },
    .type_of => |to| try self.resolveScoped(to.expr),
    .params => |pa| {
      try self.resolveScoped(pa.callable);
      try self.resolveScoped(pa.include);
      try self.resolveScoped(pa.exclude);
    },
    // the branches are not resolved if one of them has been selected: the other
    // one may be invalid. If the condition cannot be evaluated yet, e.g.
    // in a template, both are resolved, so that references to the parameters
    // of the template are known when it is applied.
    .when => |wh| switch (try self.intpr.decideWhen(node, self.stage)) {
      .decided => try self.resolve(node),
      .poison  => {},
      .waiting => {
        try self.resolveScoped(wh.condition);
        try self.resolveAst(wh.then);
        if (wh.@"else") |en| try self.resolveAst(en);
      },
    },
    .annotate => |an| {
      try self.resolveScoped(an.callable);
      try self.resolveScoped(an.annotations);
    },
    .location_annotations => |la| try self.resolveScoped(la.location),
    .unroll => |un| {
      try self.resolveScoped(un.input);
      if (un.collector) |c| try self.resolveScoped(c);
      try self.resolveAst(un.body);
    },
    .annotation_of => |ao| {
      try self.resolveScoped(ao.subject);
      try self.resolveScoped(ao.name);
      try self.resolveScoped(ao.@"type");
    },
    .intrinsic_op => |nop| {
      for (nop.operands) |op| try self.resolveScoped(op);
      for ([_]?*model.Node{nop.exp, nop.rounding}) |item| {
        if (item) |n| try self.resolveScoped(n);
      }
      // \add and \sub don't use relationships.
      if (nop.kind == .mult or nop.kind == .div) {
        try self.relationsDependency();
      }
    },
    .output  => |out| {
      try self.resolveScoped(out.name);
      try self.resolveScoped(out.body);
      if (out.schema) |snode| try self.resolveScoped(snode);
    },
    .poison        => {},
    .relations => |rel| for (rel.items) |item| {
      for ([_]*model.Node{item.lhs, item.rhs1, item.rhs2}) |side| {
        try self.resolve(side);
      }
    },
    .resolved_call => |rcall| {
      if (self.frame != null and try self.executeInFrame(node)) return;
      _ = try self.resolveChain(rcall.target);
      if (self.callsIntrinsicOp(rcall.target)) try self.relationsDependency();
      for (rcall.args, rcall.sig.parameters) |arg, param| {
        // an argument that is a frame root contains variables that belong to
        // the frame it will be the body of.
        if (param.spec.t.isNamed(.frame_root)) try self.resolveNested(arg)
        else try self.resolveScoped(arg);
      }
      if (rcall.sorter) |items| try self.resolveScopedItems(items);
    },
    .resolved_access => {},
    .resolved_symref => |*rs| if (self.isCaptured(rs.ns, rs.sym.name)) {
      // the parser has resolved the name to a symbol that exists already, but
      // the capture variable that is established later hides it.
      const name_len =
        rs.name_pos.start.byte_offset - node.pos.start.byte_offset;
      node.data = .{.unresolved_symref = .{
        .ns         = rs.ns,
        .name       = rs.sym.name,
        .nschar_len = @intCast(name_len),
      }};
    },
    .root_def => |rd| {
      if (rd.root) |rnode| try self.resolve(rnode);
      if (rd.params) |pnode| try self.resolve(pnode);
    },
    .seq => |seq| for (seq.items) |item| try self.resolve(item.content),
    .unresolved_access => |uacc| {
      try self.resolve(uacc.subject);
      try self.resolve(uacc.name);
    },
    .unresolved_call   => |ucall| {
      if (self.frame != null and try self.executeInFrame(node)) return;
      _ = try self.resolveChain(ucall.target);
      if (self.callsIntrinsicOp(ucall.target)) try self.relationsDependency();
      for (ucall.proto_args) |arg| try self.resolveScoped(arg.content);
    },
    .unresolved_symref => _ = try self.resolveChain(node),
    .list_literal => |ll| for (ll.items) |item| try self.resolveScoped(item),
    .map_literal  => |ml| {
      for (ml.keys) |key| try self.resolveScoped(key);
      for (ml.values) |value| try self.resolveScoped(value);
    },
    .varargs => |va| {
      for (va.content.items) |item| try self.resolveScoped(item.node);
    },
    .varmap  => |vm| for (vm.content.items) |item| {
      switch (item.key) {
        .node   => |knode| try self.resolveScoped(knode),
        .direct => {},
      }
      try self.resolveScoped(item.value);
    },
    .var_decl => |*vd| {
      // the initial values see the scope as it is before the variables.
      try self.resolve(vd.defs);
      if (self.frame) |frame| {
        try self.intpr.establishVarDecl(node, vd, frame, self.stage);
      }
    },
    .void      => {},
    .vt_setter => |vts| try self.resolve(vts.content),
  }
}
