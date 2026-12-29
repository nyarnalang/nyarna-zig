//! The Interpreter is part of the process to read in a single file or stream.
//! It provides both the functionality of interpretation, i.e. transformation
//! of AST nodes to expressions, and context data for the lexer and parser.
//!
//! The interpreter implements a push-interface, i.e. nodes are pushed into it
//! for interpretation by the parser. The parser decides when nodes ought to be
//! interpreted.
//!
//! The interpreter is a parameter to keyword implementations, which are allowed
//! to leverage its facilities for the implementation of static semantics.

const std = @import("std");

const Accessors           = @import("Interpreter/Accessors.zig");
const CycleResolution     = @import("Interpreter/CycleResolution.zig");
const graph               = @import("Interpreter/graph.zig");
const IntersectionChecker = @import("Interpreter/IntersectionChecker.zig");
const MatchBuilder        = @import("Interpreter/MatchBuilder.zig");
const nyarna              = @import("../nyarna.zig");
const Parser              = @import("Parser.zig");
const syntaxes            = @import("Parser/syntaxes.zig");
const unicode             = @import("unicode.zig");
const VarProcessor        = @import("Interpreter/VarProcessor.zig");

const errors = nyarna.errors;
const lib    = nyarna.lib;
const Loader = nyarna.Loader;
const model  = nyarna.model;
const Types  = nyarna.Types;

const last = @import("helpers.zig").last;

pub const Relationships = @import("Interpreter/Relationships.zig");
pub const Resolver      = @import("Interpreter/Resolver.zig");
pub const Suffixes      = @import("Interpreter/Suffixes.zig");

pub const Errors = error {
  referred_source_unavailable,
};

/// Describes the current stage when trying to interpret nodes.
pub const Stage = struct {
  kind: enum {
    /// in intermediate stage, symbol resolutions are allowed to fail and won't
    /// generate error messages. This allows forward references e.g. in \declare
    intermediate,
    /// keyword stage is used for interpreting value (non-AST) arguments of
    /// keywords. Failed symbol resolution will issue an error saying that the
    /// symbol cannot be resolved *immediately* (telling the user that forward
    /// references are not possible here).
    keyword,
    /// the final stage of node resolutions, in which all context is available
    /// and thus all nodes must be interpretable. Failed symbol resolution here
    /// will issue an error saying that the symbol is unknown.
    final,
    /// this stage is used when the code assumes that interpretation cannot
    /// fail. Failure will result in an std.debug.panic.
    assumed,
  },
  /// additional resolution context that is set during cyclic resolution /
  /// fixpoint iteration in \declare and templates. This context is queried for
  /// symbol resolution if the symbol is not directly resolvable in its
  /// namespace.
  resolve_ctx: ?*Resolver.Context = null,
};

/// An internal namespace that contains a set of symbols with unique names.
/// This data type is optimized for quick symbol name lookup. In contrast, a
/// module's external namespace is a simple list not supporting name lookup
/// directly since it is only ever imported into internal namespaces, where
/// symbols will be looked up.
pub const Namespace = struct {
  index: ?usize,
  /// the newest symbol of each name. If that name hides other symbols (see
  /// `tryRegister`), they are in `shadows`.
  data : std.array_hash_map.String(*model.Symbol) = .empty,
  /// the symbols that are hidden by a symbol of the same name with a different
  /// level, oldest first. Hiding is rare, so this is usually empty.
  shadows: std.array_hash_map.String(std.ArrayList(*model.Symbol)) = .empty,
  /// the `{getter}`, `{setter}` and `{invariant}` of the type whose namespace
  /// this is.
  accessors: Accessors.Pair = .{},

  /// the symbol that a node of the given level refers to by `name`: the
  /// newest one with the highest level that is not above the node's level.
  /// A symbol established by a template application is not visible to the
  /// nodes that were given as arguments, which have a lower level, if they
  /// can see another symbol of that name. Else, the newest symbol is returned.
  pub fn lookup(
    self : *const Namespace,
    name : []const u8,
    level: u16,
  ) ?*model.Symbol {
    const head = self.data.get(name) orelse return null;
    if (self.shadows.count() == 0) return head;
    const hidden = self.shadows.get(name) orelse return head;
    var best: ?*model.Symbol = null;
    for (hidden.items) |sym| {
      if (sym.level <= level and (best == null or sym.level >= best.?.level)) {
        best = sym;
      }
    }
    if (head.level <= level and (best == null or head.level >= best.?.level)) {
      best = head;
    }
    return best orelse head;
  }

  /// removes the symbol, which must be the newest of its level. A symbol that
  /// had been hidden by it is visible again.
  pub fn unregister(self: *Namespace, sym: *model.Symbol) void {
    if (self.shadows.count() > 0) if (self.shadows.getPtr(sym.name)) |hidden| {
      const head = self.data.getPtr(sym.name).?;
      if (head.* == sym) {
        head.* = hidden.pop().?;
      } else for (hidden.items, 0..) |item, i| if (item == sym) {
        _ = hidden.orderedRemove(i);
        break;
      };
      if (hidden.items.len == 0) _ = self.shadows.orderedRemove(sym.name);
      return;
    };
    const values = self.data.values();
    if (values.len > 0 and values[values.len - 1] == sym) {
      self.data.shrinkRetainingCapacity(values.len - 1);
    } else _ = self.data.orderedRemove(sym.name);
  }

  /// registers a symbol. A symbol of the same name is hidden by it if its
  /// level is different, which happens with the symbols that template
  /// applications establish (e.g. captures of macros): they must not clash
  /// with the symbols of the code that calls the macro. If the level is the
  /// same, the new symbol is not registered and an error is logged.
  pub fn tryRegister(
    self : *Namespace,
    intpr: *Interpreter,
    sym  : *model.Symbol,
  ) std.mem.Allocator.Error!bool {
    const res = try self.data.getOrPut(intpr.allocator(), sym.name);
    // if the symbol exists, check if the existing symbol is predefined.
    // if so, the new symbol overrides a symbol predefined in system.ny via
    // \magic, which is allowed.
    if (res.found_existing and !res.value_ptr.*.defined_at.isPredefined()) {
      const clash = if (res.value_ptr.*.level == sym.level) (
        res.value_ptr.*
      ) else if (self.shadows.get(sym.name)) |hidden| blk: {
        for (hidden.items) |item| if (item.level == sym.level) break :blk item;
        break :blk null;
      } else null;
      if (clash) |existing| {
        intpr.ctx.logger.DuplicateSymbolName(
          sym.name, sym.defined_at, existing.defined_at);
        return false;
      }
      const hidden = try self.shadows.getOrPut(intpr.allocator(), sym.name);
      if (!hidden.found_existing) hidden.value_ptr.* = .empty;
      try hidden.value_ptr.append(intpr.allocator(), res.value_ptr.*);
      res.value_ptr.* = sym;
      return try self.registered(intpr, sym);
    } else {
      res.value_ptr.* = sym;
      return try self.registered(intpr, sym);
    }
  }

  fn registered(
    self : *Namespace,
    intpr: *Interpreter,
    sym  : *model.Symbol,
  ) std.mem.Allocator.Error!bool {
    if (self.index) |index| {
      try intpr.symbols.append(intpr.allocator(), .{
        .ns    = @as(u15, @intCast(index)),
        .sym   = sym,
        .state = .local,
      });
    }
    try intpr.registerSuffixes(sym);
    return true;
  }
};

const IterableInput = struct {
  const Kind = enum {concat, list, sequence};

  kind     : Kind,
  item_type: model.Type,
};

pub const ModuleInOut = struct {
  params: []model.locations.Ref,
  root  : model.Type,
};

const Interpreter = @This();

pub const ActiveVarContainer = struct {
  /// into Interpreter.symbols. At this offset, the first symbol (if any)
  /// of the container is found.
  offset: usize,
  /// unfinished. required to link newly created variables to it.
  container: *model.VariableContainer,
};

/// The frame whose variables are established while its body is resolved, see
/// `Resolver.frame`. Variables get the next free slot of the frame. The slots
/// of variables in a scope that has ended are used again.
pub const FrameCtx = struct {
  container: *model.VariableContainer,
  /// the number of variables in the scopes that are currently open.
  live     : u15 = 0,
};

/// establishes the variables declared by the given node in the given frame and
/// replaces the node by the assignments of their initial values.
pub fn establishVarDecl(
  self : *Interpreter,
  node : *model.Node,
  vd   : *model.Node.VarDecl,
  frame: *FrameCtx,
  stage: Stage,
) !void {
  var proc = try VarProcessor.init(self, vd.ns, node.pos);
  proc.frame = frame;
  proc.sym_level = vd.sym_level;
  // the types of the variables must be known when they are established.
  proc.stage = .{.kind = .final, .resolve_ctx = stage.resolve_ctx};
  const res = try proc.node(vd.defs);
  node.data = res.data;
}

/// greater than zero while a frame executes the keywords in its body that may
/// declare variables, see `Resolver.executeInFrame`. `\var` then always leaves
/// establishing its variables to the frame.
defer_vars: u32 = 0,

/// the number of macro expansions that are currently in progress.
macro_depth: u32 = 0,

/// the level (see `model.Node.level`) of the call of the keyword that is
/// executed. Keywords that apply templates or depend on parameters of the
/// template they are called in read it first thing.
call_level: u16 = 0,

/// the innermost macro expansion that is in progress and may be referred to
/// by calls with the same arguments, see `expandMacro`. A record generated at
/// `pos`, the position of the macro call, is the result of the expansion.
cur_expansion: ?struct {
  /// the memo entry of the expansion, null if the macro is not memoized.
  memo : ?*std.ArrayList(model.Function.Macro.Memo),
  index: usize,
  pos  : model.Position,
  /// the name of the types that the expansion generates, null if the macro
  /// has no name.
  name : ?[]const u8,
} = null,

/// the macro expansion whose template nodes are being interpreted, see
/// `symbolLevel`.
exp_scope: ?struct {
  /// the scope depth at which the expansion started.
  depth      : usize,
  /// the level of the template nodes of the expansion.
  level      : u16,
  /// the level of the call.
  export_level: u16,
} = null,

/// the type that the node at the given position is currently associated with.
/// A keyword like `\listOf` generates a literal at its own position while it is
/// being interpreted, which uses that type as context if it expects a
/// collection (see `resolveCollection`).
association: ?struct {pos: model.Position, t: model.Type} = null,
/// Context of the ModuleLoader that owns this interpreter.
ctx: nyarna.Context,
/// the loader owning this interpreter
loader: *Loader,
/// Maps each existing command character to the index of the namespace it
/// references. Lexer uses this to check whether a character is a command
/// character; the namespace mapping is relevant later for the interpreter.
/// The values are indexes into the namespaces field.
command_characters: std.hash_map.AutoHashMapUnmanaged(u21, u15) = .empty,
/// Used when disabling all command characters. Will be swapped with
/// command_characters until the block disabling the command characters ends.
stored_command_characters: std.hash_map.AutoHashMapUnmanaged(u21, u15) = .empty,
/// Internal namespaces in the source file [6.1].
/// A namespace will not be deleted when it goes out of scope, so that we do
/// not need to apply special care for delayed resolution of symrefs:
/// If a symref cannot initially be resolved to a symbol, it will be stored
/// with namespace index and target name. Since namespaces are never deleted,
// it will still try to find its target symbol in the same namespace when
/// delayed resolution is triggered.
namespaces: std.ArrayList(Namespace) = .empty,
/// Type namespaces [6.2].
/// The namespace of a type is added to this hashmap when the first symbol in
/// that namespace is established. This hashmap is used to lookup any
/// references to symbols in a type's namespace in the current source file.
type_namespaces: std.HashMapUnmanaged(model.Type, Namespace,
  model.Type.HashContext, std.hash_map.default_max_load_percentage) = .empty,
/// Array of alternative syntaxes known to the interpreter [7.12].
/// TODO: make this user-extensible
syntax_registry: [3]syntaxes.SpecialSyntax,
/// convenience object to generate nodes using the interpreter's storage.
node_gen: model.NodeGenerator,
/// symbols declared in the source code. Each symbol is initially alive,
/// until it gets out of scope at which time it becomes dead but stays in the
/// list. This list is used to deregister symbols at the end of their
/// lifetime, and for giving variable containers a list of contained symbols.
/// This list never shrinks.
symbols: std.ArrayList(model.Symbol.Definition) = .empty,
/// length equals the current list of open levels whose type is FrameRoot.
var_containers: std.ArrayList(ActiveVarContainer) = .empty,
/// the marks of the currently open scopes, see markSyms().
scopes: std.ArrayList(Mark) = .empty,
/// the relationships between dimensions established in this module.
relationships: Relationships = .{},
/// the exported relationships of this module. Unlike `relationships`, whose
/// entries end with the scope they are anchored in, an exported relationship
/// lives on after the module has been processed. This table exists to find
/// conflicts between exported relationships before another module imports
/// them.
export_relationships: Relationships = .{},
/// the suffixes of the dimensions in scope.
suffixes: Suffixes = .{},
/// the implementation of builtin functions for this module, if any.
builtin_provider: ?*const lib.Provider,
/// the content of the current file, as specified by \library, \standalone or
/// \fragment.
specified_content: union(enum) {
  library: model.Position,
  standalone: struct {
    pos     : model.Position,
    schema  : ?*model.Value.Schema,
    in_out  : ModuleInOut,
  },
  fragment: struct {
    pos     : model.Position,
    in_out  : ModuleInOut,
  },
  unspecified,
} = .unspecified,

/// creates an interpreter.
pub fn create(
  loader   : *nyarna.Loader,
  provider : ?*const lib.Provider,
) std.mem.Allocator.Error!*Interpreter {
  var ret = try loader.storage.allocator().create(Interpreter);
  ret.* = .{
    .ctx             = loader.ctx(),
    .loader          = loader,
    .syntax_registry = .{
      syntaxes.SymbolDefs.locations(),
      syntaxes.SymbolDefs.definitions(),
      syntaxes.RelationDefs.syntax(),
    },
    .node_gen         = undefined,
    .builtin_provider = provider,
  };
  ret.node_gen = model.NodeGenerator.init(loader.storage.allocator(), ret.ctx);
  ret.addNamespace('\\') catch |e| switch (e) {
    // never happens, as only one namespace is added.
    error.too_many_namespaces           => unreachable,
    std.mem.Allocator.Error.OutOfMemory => |oom| return oom,
  };
  const container = try ret.ctx.global().create(model.VariableContainer);
  container.* = .{.num_values = 0};
  try ret.var_containers.append(loader.storage.allocator(), .{
    .offset = 0, .container = container,
  });
  return ret;
}

pub fn allocator(self: *Interpreter) std.mem.Allocator {
  return self.loader.storage.allocator();
}

pub fn addNamespace(self: *Interpreter, character: u21) !void {
  const index = self.namespaces.items.len;
  if (index > std.math.maxInt(u15)) return error.too_many_namespaces;
  try self.command_characters.put(
    self.allocator(), character, @as(u15, @intCast(index)));
  try self.namespaces.append(self.allocator(), .{.index = index});
  const ns = self.namespace(@as(u15, @intCast(index)));
  // intrinsic symbols of every namespace.
  for (self.ctx.data.generic_symbols.items) |sym| {
    _ = try ns.tryRegister(self, sym);
  }
}

pub fn namespace(self: *Interpreter, ns: u15) *Namespace {
  return &self.namespaces.items[ns];
}

/// the level of a symbol that the node with the given level establishes. It is
/// the node's level, so that the symbol doesn't clash with, and is not seen by,
/// the code of the macro call (its arguments). A symbol that is established in
/// the scope in which the expansion started (e.g. a variable that the macro
/// declares) outlives the expansion, so it belongs to the call.
pub fn symbolLevel(self: *Interpreter, node_level: u16) u16 {
  if (self.exp_scope) |e| {
    if (node_level == e.level and self.scopeDepth() == e.depth) {
      return e.export_level;
    }
  }
  return node_level;
}

pub const Mark = usize;

/// opens a scope. All symbols registered until it is closed via resetSyms()
/// belong to it.
pub fn markSyms(self: *Interpreter) !Mark {
  const ret = self.symbols.items.len;
  try self.scopes.append(self.allocator(), ret);
  return ret;
}

/// closes the scope opened by the markSyms() call that returned `state`.
/// Removes its symbols and the relationships living in it.
pub fn resetSyms(self: *Interpreter, state: Mark) void {
  for (self.symbols.items[state..]) |*ds| {
    if (ds.state != .dead) {
      self.namespace(ds.ns).unregister(ds.sym);
      ds.state = .dead;
    }
  }
  while (self.scopes.items.len > 0 and last(self.scopes.items).* > state) {
    _ = self.scopes.pop();
  }
  if (self.scopes.items.len > 0 and last(self.scopes.items).* == state) {
    _ = self.scopes.pop();
  }
  self.relationships.removeDeeperThan(self.scopes.items.len);
  self.suffixes.removeDeeperThan(self.scopes.items.len);
}

/// if the symbol names a dimension, puts its suffixes in scope.
pub fn registerSuffixes(self: *Interpreter, sym: *model.Symbol) !void {
  switch (sym.data) {
    .@"type" => |t| try self.registerDimensionSuffixes(t),
    else => {},
  }
}

/// if the type is a dimension, puts its suffixes in scope.
pub fn registerDimensionSuffixes(self: *Interpreter, t: model.Type) !void {
  switch (t) {
    .named => |named| switch (named.data) {
      .dimension => |*d| try self.suffixes.add(
        self.allocator(), d, self.scopeDepth()),
      else => {},
    },
    .structural => {},
  }
}

/// the depth of the innermost open scope.
pub fn scopeDepth(self: *Interpreter) usize {
  return self.scopes.items.len;
}

/// the depth of the scope the given symbol lives in. 0 if the symbol isn't
/// in any open scope (e.g. symbols of the system module and of type
/// namespaces), which means it lives as long as the module.
pub fn symbolScopeDepth(self: *Interpreter, sym: *model.Symbol) usize {
  const index = self.symbolIndex(sym) orelse return 0;
  var depth = self.scopes.items.len;
  while (depth > 0) : (depth -= 1) {
    if (self.scopes.items[depth - 1] <= index) return depth;
  }
  return 0;
}

/// the index of the given living symbol in `symbols`, if it is there.
fn symbolIndex(self: *Interpreter, sym: *model.Symbol) ?usize {
  var i = self.symbols.items.len;
  while (i > 0) {
    i -= 1;
    const ds = self.symbols.items[i];
    if (ds.sym == sym and ds.state != .dead) return i;
  }
  return null;
}

/// registers a symbol imported from another module.
fn registerImported(
  self: *Interpreter,
  ns  : *Namespace,
  sym : *model.Symbol,
) !void {
  if (try ns.tryRegister(self, sym)) {
    if (ns.index != null) last(self.symbols.items).state = .imported;
    if (sym.accessor != .none) {
      // checked when it has been declared.
      const slot = ns.accessors.slot(sym.accessor);
      if (slot.*) |prev| {
        self.ctx.logger.DuplicateAccessor(
          sym.name, sym.defined_at, prev.defined_at);
      } else {
        slot.* = sym;
        if (sym.parent_type) |t| try self.ctx.types().registerAccessor(t, sym);
      }
    }
  }
}

/// registers the accessor `sym` (a function whose `accessor` field is set)
/// in the namespace of the type `t`. Logs an error and resets `sym.accessor`
/// if there already is an accessor of that kind, or if the signature is
/// invalid.
pub fn registerAccessor(
  self: *Interpreter,
  ns  : *Namespace,
  t   : model.Type,
  sym : *model.Symbol,
  pos : model.Position,
) !void {
  const kind = sym.accessor;
  const slot = ns.accessors.slot(kind);
  if (slot.*) |prev| {
    self.ctx.logger.DuplicateAccessor(sym.name, pos, prev.defined_at);
    sym.accessor = .none;
    return;
  }
  const other = switch (kind) {
    .getter    => ns.accessors.setter,
    .setter    => ns.accessors.getter,
    .invariant => null,
    .none      => unreachable,
  };
  if (!Accessors.check(self.ctx, t, sym, kind, other, pos)) {
    sym.accessor = .none;
    return;
  }
  slot.* = sym;
  try self.ctx.types().registerAccessor(t, sym);
}

/// establishes relationships exported by another module.
pub fn importRelationships(
  self: *Interpreter,
  rels: []const *const model.Relationship,
) !void {
  for (rels) |rel| {
    _ = try self.relationships.establish(
      self, rel, .{.anchor = self.scopeDepth()});
  }
}

pub fn type_namespace(self: *Interpreter, t: model.Type) !*Namespace {
  const entry = try self.type_namespaces.getOrPutValue(
    self.allocator(), t, Namespace{.index = null});
  return entry.value_ptr;
}

/// imports all symbols in the external namespace of the given module into the
/// internal namespace given by ns_index.
pub fn importModuleSyms(
  self    : *Interpreter,
  module  : *const model.Module,
  ns_index: u15,
) !void {
  const ns = self.namespace(ns_index);
  for (module.symbols) |sym| {
    if (sym.parent_type) |ptype| {
      try self.registerImported(try self.type_namespace(ptype), sym);
    } else try self.registerImported(ns, sym);
  }
  try self.importRelationships(module.relationships);
}

/// imports only the symbols that live in the namespace of a type (like
/// `\Location::name`) of the given module. This is for interpreters that
/// evaluate content from other modules (`SchemaBuilder`): it has been
/// resolved in a module that imports these symbols, but names that are looked
/// up in a type's namespace are searched when it is interpreted.
pub fn importTypeSyms(
  self  : *Interpreter,
  module: *const model.Module,
) !void {
  for (module.symbols) |sym| if (sym.parent_type) |ptype| {
    try self.registerImported(try self.type_namespace(ptype), sym);
  };
}

pub fn removeNamespace(self: *Interpreter, character: u21) void {
  const ns_index = self.command_characters.fetchRemove(character).?;
  _ = ns_index;
  // namespaces are kept in self.namespaces to avoid any errors resulting from
  // unresolved symbols being resolved after the namespace is gone.
  // OPPORTUNITY: check if this can be avoided and then actually remove the
  // namespace
  //std.debug.assert(ns_index.value == self.namespaces.items.len - 1);
  //_ = self.namespaces.pop();
}

fn tryInterpretChainEnd(
  self : *Interpreter,
  node : *model.Node,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  switch (try Resolver.init(self, stage).resolveChain(node)) {
    .runtime => |*rc| {
      if (rc.preliminary) return null;
      if (rc.indexes.items.len == 0) {
        return self.tryInterpret(rc.base, stage);
      } else {
        std.debug.assert(rc.base != node);
        node.data = .{.resolved_access = .{
          .base = rc.base,
          .path = rc.indexes.items,
          .last_name_pos = rc.last_name_pos,
          .ns = rc.ns,
        }};
        return self.tryInterpretRAccess(&node.data.resolved_access, stage);
      }
    },
    .sym_ref => |ref| {
      if (ref.preliminary) return null;
      const value = if (ref.prefix != null) blk: {
        self.ctx.logger.PrefixedSymbolMustBeCalled(node.pos);
        break :blk try self.ctx.values.poison(node.pos);
      } else switch (ref.sym.data) {
        .func => |func|
          (try self.ctx.values.funcRef(node.pos, func)).value(),
        .@"type" => |t|
          (try self.ctx.values.@"type"(node.pos, t)).value(),
        .prototype => |pt|
          (try self.ctx.values.prototype(node.pos, pt)).value(),
        .variable, .poison => unreachable,
      };
      return try self.ctx.createValueExpr(value);
    },
    .failed, .function_returning => return null,
    .poison => return try self.ctx.createValueExpr(
      try self.ctx.values.poison(node.pos)),
  }
}

fn tryInterpretRootDef(
  self: *Interpreter,
  rdef: *model.Node.RootDef,
) nyarna.Error!*model.Expression {
  if (rdef.kind == .library) {
    self.specified_content = .{.library = rdef.node().pos};
  } else {
    var schema: ?*model.Value.Schema = null;
    const root = if (rdef.kind == .fragment) blk: {
      const expr = (
        try self.associate(
          rdef.root.?, self.ctx.types().@"type"().predef(), .{.kind = .final})
      ) orelse break :blk self.ctx.types().poison();
      break :blk switch ((try self.ctx.evaluate(expr)).data) {
        .@"type" => |tv| tv.t,
        .poison  => self.ctx.types().poison(),
        else     => unreachable,
      };
    } else blk: {
      if (rdef.root) |rnode| {
        const expr =
          try self.interpretAs(rnode, self.ctx.types().schema().predef());
        switch ((try self.ctx.evaluate(expr)).data) {
          .schema => |*sch| {
            schema = sch;
            for (sch.symbols) |sym| {
              try self.registerImported(self.namespace(0), sym);
            }
            try self.importRelationships(sch.relationships);
            break :blk sch.root.t;
          },
          .poison => break :blk self.ctx.types().poison(),
          else => unreachable,
        }
      } else break :blk self.ctx.types().text();
    };

    var list: std.ArrayList(model.locations.Ref) = .empty;
    if (rdef.params) |params| {
      if (try self.locationsCanGenVars(params, .{.kind = .final})) {
        try self.collectLocations(params, &list);
      }
    }

    self.specified_content = switch (rdef.kind) {
      .fragment => .{.fragment = .{
        .pos      = rdef.node().pos,
        .in_out   = .{.params = list.items, .root = root},
      }},
      .standalone => .{.standalone = .{
        .pos      = rdef.node().pos,
        .schema   = schema,
        .in_out   = .{.params = list.items, .root = root},
      }},
      .library => unreachable,
    };
  }
  const expr = try self.ctx.global().create(model.Expression);
  expr.* = .{
    .pos           = rdef.node().pos,
    .data          = .void,
    .expected_type = self.ctx.types().@"void"(),
  };
  return expr;
}

fn tryInterpretUAccess(
  self : *Interpreter,
  uacc : *model.Node.UnresolvedAccess,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  return try self.tryInterpretChainEnd(uacc.node(), stage);
}

fn tryInterpretURef(
  self : *Interpreter,
  uref : *model.Node.UnresolvedSymref,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  return try self.tryInterpretChainEnd(uref.node(), stage);
}

const PathResult = union(enum) {
  success: struct {
    path: []model.Expression.Access.PathItem,
    t   : model.Type,
  },
};

fn tryInterpretPath(
  self        : *Interpreter,
  subject_type: model.Type,
  path        : []const model.Node.Assign.PathItem,
) !PathResult {
  var cur_t = subject_type;
  const expr_path = try self.ctx.global().alloc(
    model.Expression.Access.PathItem, path.len);
  for (path, 0..) |item, i| switch (item) {
    .field => |field| {
      cur_t = Types.descend(field.t.typedef(), field.index);
      expr_path[i] = .{.field = .{.index = field.index, .t = field.t}};
    },
  };
  return PathResult{.success = .{.path = expr_path, .t = cur_t}};
}

/// if the target of the assignment is an index `\a[…]`, replaces the assignment
/// by a call of the `{setter}`, which takes the assigned value as additional
/// last argument. returns the node (now a call) if it did.
fn rewriteIndexAssignment(
  self: *Interpreter,
  ass : *model.Node.Assign,
) !?*model.Node {
  const node = switch (ass.target) {
    .unresolved => |n| n,
    .resolved   => return null,
  };
  const uc = switch (node.data) {
    .unresolved_call => |*c| c,
    else => return null,
  };
  const acc = switch (uc.target.data) {
    .unresolved_access => |*a| a,
    else => return null,
  };
  switch (acc.name.data) {
    .literal => |*lit| if (
      !std.mem.eql(u8, lit.content, Resolver.getter_name)
    ) return null,
    else => return null,
  }
  const args = try self.allocator().alloc(
    model.Node.UnresolvedCall.ProtoArg, uc.proto_args.len + 1);
  @memcpy(args[0..uc.proto_args.len], uc.proto_args);
  args[uc.proto_args.len] = .{
    .kind                     = .position,
    .content                  = ass.replacement,
    .had_explicit_block_config = false,
  };
  const name = try self.node_gen.literal(
    acc.name.pos, .text, Resolver.setter_name);
  const access = try self.node_gen.uAccess(
    acc.node().pos, acc.subject, name.node(), acc.ns);
  const call = try self.node_gen.uCall(ass.node().pos, .{
    .target          = access.node(),
    .proto_args      = args,
    .first_block_arg = uc.first_block_arg,
  });
  const ret = ass.node();
  ret.data = call.node().data;
  return ret;
}

fn tryInterpretAss(
  self : *Interpreter,
  ass  : *model.Node.Assign,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  if (try self.rewriteIndexAssignment(ass)) |call| {
    return try self.tryInterpret(call, stage);
  }
  const target = switch (ass.target) {
    .resolved => |*val| val,
    .unresolved => |node| innerblk: {
      switch (try Resolver.init(self, stage).resolveChain(node)) {
        .runtime => |*rc| switch (rc.base.data) {
          .resolved_symref => |*rsym| switch (rsym.sym.data) {
            .variable => |*v| {
              ass.target = .{.resolved = .{
                .target = v,
                .path   = rc.indexes.items,
                .spec   = rc.t.at(node.pos),
                .pos    = node.pos,
              }};
              break :innerblk &ass.target.resolved;
            },
            else => {
              self.ctx.logger.InvalidLvalue(node.pos);
              return self.ctx.createValueExpr(
                try self.ctx.values.poison(ass.node().pos));
            }
          },
          .unresolved_call, .unresolved_symref => return null,
          else => {
            self.ctx.logger.InvalidLvalue(node.pos);
            return try self.ctx.createValueExpr(
              try self.ctx.values.poison(ass.node().pos));
          },
        },
        .sym_ref => |*sr| {
          switch (sr.sym.data) {
            .variable => |*v| {
              ass.target = .{
                .resolved = .{
                  .target = v,
                  .path   = &.{},
                  .spec   = v.spec,
                  .pos    = node.pos,
                },
              };
              break :innerblk &ass.target.resolved;
            },
            else => {},
          }
          self.ctx.logger.InvalidLvalue(node.pos);
          return self.ctx.createValueExpr(
            try self.ctx.values.poison(ass.node().pos));
        },
        .poison => {
          return self.ctx.createValueExpr(
            try self.ctx.values.poison(ass.node().pos));
        },
        .failed, .function_returning => return null,
      }
    }
  };
  // parameters and captures cannot be assigned, but their content can be
  // mutated.
  if (
    target.target.kind == .static or
    (target.target.kind != .assignable and target.path.len == 0)
  ) {
    const sym = target.target.sym();
    self.ctx.logger.CannotAssignToConst(
      sym.name, target.pos, sym.defined_at);
    return self.ctx.createValueExpr(
      try self.ctx.values.poison(ass.node().pos));
  }
  const target_expr = (
    try self.associate(ass.replacement, target.spec, stage)
  ) orelse return null;

  const res =
    try self.tryInterpretPath(target.target.spec.t, target.path);

  const expr = try self.ctx.global().create(model.Expression);
  expr.* = .{
    .pos  = ass.node().pos,
    .data = .{
      .assignment = .{
        .target = target.target,
        .path   = res.success.path,
        .rexpr  = target_expr,
      },
    },
    .expected_type = self.ctx.types().void(),
  };
  return expr;
}

/// probes the given node for its scalar type (if any), and then interprets
/// it using that type, so that any literal nodes will become expression of
/// that type.
fn tryProbeAndInterpret(
  self : *Interpreter,
  input: *model.Node,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const scalar_type = (
    try self.probeForScalarType(input, stage)
  ) orelse return null;
  return self.interpretWithTargetScalar(input, scalar_type.predef(), stage);
}

fn tryInterpretSymref(
  self : *Interpreter,
  ref  : *model.Node.ResolvedSymref,
) nyarna.Error!?*model.Expression {
  switch (ref.sym.data) {
    .func => |func| {
      if (func.sig().isKeyword()) {
        self.ctx.logger.KeywordMustBeCalled(ref.node().pos);
        return self.ctx.createValueExpr(
          try self.ctx.values.poison(ref.node().pos));
      }
      return self.ctx.createValueExpr(
        (try self.ctx.values.funcRef(ref.node().pos, func)).value());
    },
    .variable => |*v| {
      if (v.spec.t.isNamed(.every)) return null;
      const expr = try self.ctx.global().create(model.Expression);
      expr.* = .{
        .pos  = ref.node().pos,
        .data = .{
          .var_retrieval = .{.variable = v},
        },
        .expected_type = v.spec.t,
      };
      return expr;
    },
    .@"type" => |t| return self.ctx.createValueExpr(
      (try self.ctx.values.@"type"(ref.node().pos, t)).value()),
    .prototype => |pt| return self.ctx.createValueExpr(
      (try self.ctx.values.prototype(ref.node().pos, pt)).value()),
    .poison => return self.ctx.createValueExpr(
      try self.ctx.values.poison(ref.node().pos)),
  }
}

/// checks the argument for a `{mut}` parameter: the argument must denote a place
/// (a variable, field or index) so that mutations are observable after the
/// call, and its type must be exactly the type of the parameter. If not, an
/// error is logged and the argument is replaced by poison.
pub fn checkMutArgument(
  self     : *Interpreter,
  node     : *model.Node,
  spec     : model.SpecType,
  orig_type: ?model.Type,
) !void {
  const expr = node.data.expression;
  if (expr.expected_type.isNamed(.poison)) return;
  const ok = if (nyarna.Evaluator.isChain(expr)) blk: {
    if (orig_type) |ot| if (!ot.eql(spec.t) and !ot.isNamed(.poison)) {
      self.ctx.logger.MutArgumentTypeMismatch(
        &.{ot.at(node.pos), spec});
      break :blk false;
    };
    break :blk true;
  } else blk: {
    self.ctx.logger.MutArgumentNotAPlace(node.pos);
    break :blk false;
  };
  if (!ok) {
    node.data = .{.expression = try self.ctx.createValueExpr(
      try self.ctx.values.poison(node.pos))};
  }
}

/// true if `inner` lies within `outer`.
fn posWithin(inner: model.Position, outer: model.Position) bool {
  return inner.source == outer.source and
    inner.start.byte_offset >= outer.start.byte_offset and
    inner.end.byte_offset <= outer.end.byte_offset;
}

/// macro expansions that are nested deeper than this are an error.
const max_macro_depth = 100;

/// expands a call of a macro: the template of the macro is copied, with
/// references to the parameters replaced by the arguments, and the copy is
/// interpreted instead of the call.
///
/// Arguments for parameters of type `Ast` are used as they are. The other
/// arguments are evaluated, which is only possible if they don't refer to
/// variables, and the values replace the references.
fn expandMacro(
  self : *Interpreter,
  rc   : *model.Node.ResolvedCall,
  func : *model.Function,
  args : []*model.Expression,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const macro  = &func.data.macro;
  const params = func.sig().parameters;
  const pos    = rc.node().pos;
  // the template has errors. They have been logged when it was defined.
  if (macro.body.data == .poison) return try self.ctx.createValueExpr(
    try self.ctx.values.poison(pos));
  // the replacements for the references to the parameters, in the order of the
  // parameter variables. A parameter that has no variable is invalid.
  const nodes = try self.allocator().alloc(*model.Node, macro.params.len);
  for (nodes) |*n| n.* = try self.node_gen.poison(pos);
  var seen_poison = false;
  // argument values, used as key for memoization. Macros with `Ast`
  // parameters are not memoized, since their arguments aren't values.
  const memoizable = for (params) |param| {
    if (Types.containsAst(param.spec.t)) break false;
  } else true;
  const key = if (memoizable) (
    try self.allocator().alloc(*model.Value, params.len)
  ) else null;
  // the argument values for naming generated types, null for `Ast`.
  const shown = try self.allocator().alloc(?*model.Value, params.len);
  for (params, args, 0..) |param, arg, index| {
    shown[index] = null;
    const variable_index = for (macro.params, 0..) |v, i| {
      if (std.mem.eql(u8, v.sym().name, param.name)) break i;
    } else null;
    const replacement = if (Types.containsAst(param.spec.t)) blk: {
      const value = try self.ctx.evaluate(arg);
      switch (value.data) {
        .ast    => |*ast| break :blk ast.root,
        .void   => break :blk try self.node_gen.void(pos),
        .poison => {
          seen_poison = true;
          break :blk try self.node_gen.poison(pos);
        },
        else => {
          self.ctx.logger.InternalError(
            pos, "macro parameters that contain Ast must be of type Ast");
          seen_poison = true;
          break :blk try self.node_gen.poison(pos);
        },
      }
    } else if (arg.containsNonStatic(self.ctx.logger)) blk: {
      seen_poison = true;
      break :blk try self.node_gen.poison(pos);
    } else blk: {
      const value = try self.ctx.evaluate(arg);
      if (value.data == .poison) seen_poison = true;
      if (key) |k| k[index] = value;
      shown[index] = value;
      break :blk try self.genValueNode(value);
    };
    if (variable_index) |i| nodes[i] = replacement;
  }
  if (seen_poison) return try self.ctx.createValueExpr(
    try self.ctx.values.poison(pos));

  // a call with the same arguments as an earlier call yields the same result,
  // e.g. the same type if the macro generates a type.
  if (key) |k| for (macro.memo.items) |memo| {
    if (memo.args.len != k.len) continue;
    for (memo.args, k) |x, y| {
      if (!lib.system.valuesEqual(x, y)) break;
    } else if (memo.result) |res| {
      return try self.ctx.createValueExpr(res);
    } else if (memo.generated) |generated| {
      if (
        generated.data.record.unfinished and !memo.active and
        !posWithin(pos, macro.body.pos)
      ) {
        // the expansion has been deferred and the record is not generated
        // yet. Calls from outside the macro can be interpreted when it is. If
        // it still isn't when the call must be interpreted, the call is
        // expanded separately and generates a type of its own.
        if (stage.kind != .final and stage.kind != .keyword) return null;
      } else {
        const tv = (
          try self.ctx.values.@"type"(pos, .{.named = generated})
        ).value();
        // the constructor of an unfinished record does not exist yet, which
        // would otherwise be the type of the expression.
        return if (generated.data.record.unfinished) (
          try self.ctx.createValueExprWithType(tv, self.ctx.types().@"type"())
        ) else try self.ctx.createValueExpr(tv);
      }
    } else {
      self.ctx.logger.RecursiveMacroCall(pos);
      return try self.ctx.createValueExpr(
        try self.ctx.values.poison(pos));
    }
  };
  if (self.macro_depth >= max_macro_depth) {
    self.ctx.logger.MacroExpansionTooDeep(pos);
    return try self.ctx.createValueExpr(try self.ctx.values.poison(pos));
  }

  var subst = model.NodeGenerator.Substitution{.nodes = nodes};
  var gen = self.node_gen;
  gen.substitution = &subst;
  // every expansion is interpreted on its own, so it needs frames of its own.
  gen.fresh_frames = true;
  // the template's nodes need a level that is not the one of any application
  // they are nested in: not only the ones of the call, but also the ones whose
  // expansion is in progress, since the arguments of the call may be placed in
  // them.
  const level = @max(rc.node().level, @as(u32, self.macro_depth)) + 1;
  if (level > std.math.maxInt(u16)) {
    self.ctx.logger.MacroExpansionTooDeep(pos);
    return try self.ctx.createValueExpr(try self.ctx.values.poison(pos));
  }
  gen.level = @intCast(level);
  const expanded = try gen.copy(macro.body);
  // the call is registered while it is expanded so that calls within the
  // expansion can be recognized. If the expansion generates a record, they
  // refer to the (not yet finished) type of the record.
  const memo_index: ?usize = if (key) |k| blk: {
    const global = self.ctx.global();
    for (k) |v| v.retain();
    try macro.memo.append(global, .{
      .args   = try global.dupe(*model.Value, k),
      .result = null,
    });
    break :blk macro.memo.items.len - 1;
  } else null;
  const outer_expansion = self.cur_expansion;
  const outer_scope = self.exp_scope;
  self.exp_scope = .{
    .depth = self.scopeDepth(), .level = gen.level,
    .export_level = rc.node().level,
  };
  const name = try self.macroTypeName(func, shown);
  self.cur_expansion = .{
    .memo  = if (memo_index != null) &macro.memo else null,
    .index = memo_index orelse 0,
    .pos   = expanded.pos,
    .name  = name,
  };
  self.macro_depth += 1;
  var trace = errors.Trace{
    .kind = .macro_call, .pos = pos, .callee = .{.func = func},
    .args = .{.values = shown},
  };
  trace.push(&self.ctx.logger.reporter.trace);
  const result = self.tryInterpret(expanded, stage) catch |err| {
    trace.pop(&self.ctx.logger.reporter.trace);
    self.macro_depth -= 1;
    self.cur_expansion = outer_expansion;
    self.exp_scope = outer_scope;
    return err;
  };
  trace.pop(&self.ctx.logger.reporter.trace);
  self.macro_depth -= 1;
  self.cur_expansion = outer_expansion;
  self.exp_scope = outer_scope;
  if (result) |expr| if (expr.data == .value) {
    nameGeneratedType(expr.data.value, expanded.pos, name);
  };
  if (memo_index) |index| {
    macro.memo.items[index].active = false;
    if (result) |expr| if (expr.data == .value) {
      expr.data.value.retain();
      macro.memo.items[index].result = expr.data.value;
    } else {
      _ = macro.memo.orderedRemove(index);
    } else if (macro.memo.items[index].generated == null) {
      _ = macro.memo.orderedRemove(index);
    }
    // else the expansion is deferred, and the record is generated when the
    // node that replaces the call can be interpreted. Equal calls refer to
    // the record in the meantime and afterwards.
  }
  // if the expansion cannot be interpreted yet, it replaces the call so that
  // it isn't expanded again.
  if (result == null) rc.node().* = expanded.*;
  return result;
}

/// the name of a type that a call of the given macro with the given argument
/// values generates, e.g. `Container(Text)`. Null if the macro has no name.
fn macroTypeName(
  self : *Interpreter,
  func : *model.Function,
  args : []const ?*model.Value,
) nyarna.Error!?[]const u8 {
  const sym = func.name orelse return null;
  var out = std.Io.Writer.Allocating.init(self.ctx.global());
  writeMacroTypeName(&out.writer, sym.name, args) catch
    return error.OutOfMemory; // an allocating writer fails only when out of memory
  return out.toOwnedSlice() catch error.OutOfMemory;
}

fn writeMacroTypeName(
  w    : *std.Io.Writer,
  name : []const u8,
  args : []const ?*model.Value,
) std.Io.Writer.Error!void {
  try w.writeAll(name);
  try w.writeByte('(');
  for (args, 0..) |arg, index| {
    if (index > 0) try w.writeAll(", ");
    if (arg) |value| try errors.Trace.writeValue(w, value)
    else try w.writeAll("…");
  }
  try w.writeByte(')');
}

/// gives the type that a macro expansion generated its name, if the result
/// is such a type. The type is recognized by the position of the call, which
/// is the position of everything that is generated at the top level of the
/// expansion.
fn nameGeneratedType(
  value: *model.Value,
  pos  : model.Position,
  name : ?[]const u8,
) void {
  const n = name orelse return;
  const t = switch (value.data) {
    .@"type" => |*tv| tv.t,
    else     => return,
  };
  const named = switch (t) {
    .named      => |named| named,
    .structural => return,
  };
  if (named.name != .none) return;
  const at = named.at;
  if (
    at.source != pos.source or
    at.start.byte_offset != pos.start.byte_offset or
    at.end.byte_offset != pos.end.byte_offset
  ) return;
  named.name = .{.display = n};
}

/// returns the function if the call is the call of a macro. Macros are
/// keywords that are not implemented by the processor. The function's
/// definition may not be finished yet.
pub fn calledMacro(rc: *model.Node.ResolvedCall) ?*model.Function {
  if (!rc.sig.returns.isNamed(.ast)) return null;
  return switch (rc.target.data) {
    .resolved_symref => |*rs| switch (rs.sym.data) {
      .func => |f| if (f.data != .ext) f else null,
      else  => null,
    },
    else => null,
  };
}

/// the base type of the potential parameter at the given index for a sorter
/// block, see `SigBuilder.sortBase`.
fn sorterBase(sig: *const model.Signature, index: usize) ?model.Type {
  const param = &sig.parameters[index];
  const potential = param.sortable or (
    if (sig.primary) |pi| pi == index else false);
  // the argument of a `{mut}` parameter must be a place.
  if (!potential or param.capture == .mut) return null;
  return Types.SigBuilder.sortBase(param.spec.t);
}

/// whether a parameter with the given base type can receive a value of the
/// record `rec` (or the scalar `scalar`) in a sorter block.
fn sorterChooses(
  self  : *Interpreter,
  base  : model.Type,
  record: ?model.Type,
  scalar: ?model.Type,
) bool {
  switch (base) {
    .named => return record != null and record.?.eql(base),
    .structural => |strct| {
      const inter = &strct.intersection;
      if (record) |rec| {
        for (inter.types) |t| if (t.eql(rec)) return true;
        return false;
      }
      if (scalar) |sc| if (inter.scalar) |bs| {
        return self.ctx.types().lesserEqual(sc, bs);
      };
      return false;
    },
  }
}

/// assigns the expressions of a sorter block to the potential parameters of the
/// callee, by their types. Returns false if the type of an expression is not
/// known yet. Else, the arguments of the parameters are set and the sorter is
/// removed from the call.
fn sortItems(
  self   : *Interpreter,
  rc     : *model.Node.ResolvedCall,
  items  : []*model.Node,
  stage  : Stage,
  runtime: bool,
) nyarna.Error!bool {
  const sig = rc.sig;
  const alloc = self.allocator();
  const types = try alloc.alloc(model.Type, items.len);
  for (items, 0..) |item, i| {
    types[i] = (try self.probeType(item, stage, false)) orelse return false;
  }
  // the items that go to each parameter.
  const assigned = try alloc.alloc(std.ArrayList(*model.Node), sig.parameters.len);
  for (assigned) |*list| list.* = .empty;
  const targets = try self.ctx.global().alloc(?u15, items.len);
  for (targets) |*target| target.* = null;
  var effects: std.ArrayList(*model.Node) = .empty;
  var seen_poison = false;
  for (items, 0..) |item, i| {
    const t = types[i];
    if (t.isNamed(.poison)) {
      seen_poison = true;
      continue;
    }
    if (t.isNamed(.void)) {
      try effects.append(alloc, item);
      continue;
    }
    // optional values and concatenations are assigned by their inner type.
    const Outer = enum {plain, optional, concat};
    var outer = Outer.plain;
    const inner = switch (t) {
      .structural => |strct| switch (strct.*) {
        .optional => |*opt| blk: {
          outer = .optional;
          break :blk opt.inner;
        },
        .concat => |*con| blk: {
          outer = .concat;
          break :blk con.inner;
        },
        else => t,
      },
      .named => t,
    };
    // the records and the scalar that choose the parameter.
    var chosen: ?usize = null;
    var failed = false;
    var buf: [1]model.Type = undefined;
    const records: []const model.Type = switch (inner) {
      .structural => |strct| switch (strct.*) {
        .intersection => |*inter| inter.types,
        else => &.{},
      },
      .named => |named| switch (named.data) {
        .record => blk: {
          buf[0] = inner;
          break :blk buf[0..1];
        },
        else => &.{},
      },
    };
    const scalar: ?model.Type = switch (inner) {
      .structural => |strct| switch (strct.*) {
        .intersection => |*inter| inter.scalar,
        else => null,
      },
      .named => |named| switch (named.data) {
        .record => null,
        else => inner,
      },
    };
    for (records) |rec| {
      var found: ?usize = null;
      for (sig.parameters, 0..) |_, pi| {
        const base = sorterBase(sig, pi) orelse continue;
        if (self.sorterChooses(base, rec, null)) found = pi;
      }
      if (found == null or (chosen != null and chosen.? != found.?)) {
        failed = true;
      } else chosen = found;
    }
    if (scalar) |sc| {
      var found: ?usize = null;
      for (sig.parameters, 0..) |_, pi| {
        const base = sorterBase(sig, pi) orelse continue;
        if (self.sorterChooses(base, null, sc)) found = pi;
      }
      if (found == null or (chosen != null and chosen.? != found.?)) {
        failed = true;
      } else chosen = found;
    }
    if (failed or chosen == null) {
      self.ctx.logger.SorterNoParameter(&.{t.at(item.pos)});
      seen_poison = true;
      continue;
    }
    const target = &sig.parameters[chosen.?];
    const takes_collection = switch (target.spec.t) {
      .structural => |strct| switch (strct.*) {
        .concat => true,
        .optional => outer != .concat,
        else => false,
      },
      .named => false,
    };
    const is_concat = target.spec.t.isStruc(.concat);
    if (outer == .concat and !is_concat or
        outer == .optional and !takes_collection) {
      self.ctx.logger.SorterNeedsCollection(&.{t.at(item.pos)});
      seen_poison = true;
      continue;
    }
    targets[i] = @intCast(chosen.?);
    try assigned[chosen.?].append(alloc, item);
  }
  // build the arguments.
  const pos = rc.sorter_pos orelse rc.node().pos;
  const kinds = try self.ctx.global().alloc(
    model.Node.SorterPlan.Kind, sig.parameters.len);
  for (kinds) |*kind| kind.* = .none;
  if (!runtime and effects.items.len > 0) {
    // the arguments of a keyword or macro are evaluated while the module is
    // loaded, which statements are not.
    self.ctx.logger.SorterStatementInStaticCall(effects.items[0].pos);
  }
  for (sig.parameters, 0..) |param, pi| {
    _ = sorterBase(sig, pi) orelse continue;
    const list = assigned[pi].items;
    const is_concat = param.spec.t.isStruc(.concat);
    const is_optional = param.spec.t.isStruc(.optional);
    if (list.len > 1 and !is_concat) {
      self.ctx.logger.DuplicateParameterArgument(
        param.name, list[1].pos, list[0].pos);
    }
    if (runtime and list.len > 0) {
      // the arguments are the expressions of the items, which are evaluated
      // in source order, see `Expression.Call.Args`.
      kinds[pi] = if (is_concat) .concat else .single;
      continue;
    }
    rc.args[pi] = if (list.len == 0) blk: {
      if (param.default) |dexpr| break :blk try self.node_gen.expression(dexpr);
      if (is_concat or is_optional) break :blk try self.node_gen.@"void"(pos);
      if (!seen_poison) {
        self.ctx.logger.MissingParameterArgument(param.name, pos, param.pos);
      }
      break :blk try self.node_gen.poison(pos);
    } else if (is_concat) (
      try self.node_gen.concat(
        list[0].pos.span(last(list).*.pos),
        try self.ctx.global().dupe(*model.Node, list))
    ).node() else list[0];
  }
  if (runtime) {
    rc.sorted = .{.targets = targets, .kinds = kinds};
  } else rc.sorter = null;
  return true;
}

fn tryInterpretCall(
  self : *Interpreter,
  rc   : *model.Node.ResolvedCall,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const is_keyword = rc.sig.returns.isNamed(.ast);
  if (rc.sorter) |items| if (rc.sorted == null) {
    if (!try self.sortItems(rc, items, stage, !is_keyword)) return null;
  };
  const macro = calledMacro(rc);
  // a macro whose definition is not finished cannot be expanded yet.
  if (macro) |m| if (m.data != .macro) return null;
  const target: ?*model.Expression = if (is_keyword) null else (
    try self.tryInterpret(rc.target, stage)
  ) orelse return null;

  const cur_allocator =
    if (is_keyword) self.allocator() else self.ctx.global();
  var args_failed_to_interpret = false;
  // keyword arguments must be resolvable immediately. Macros are expanded
  // when the arguments are known. If they are not known yet, e.g. because
  // they refer to a type that is defined in the same `declare`, the call stays
  // and is interpreted again when the type is resolved.
  const arg_stage = Stage{
    .kind = if (is_keyword and macro == null) .keyword else stage.kind,
    .resolve_ctx = stage.resolve_ctx,
  };
  // in-place modification of args requires that the arg nodes have been
  // created by the current document. The only way a node from another
  // document can be referenced in the current document is through
  // compile-time functions. Therefore, we always copy call nodes that
  // originate from calls of compile-time functions.
  for (rc.args, 0..) |*arg, i| {
    if (rc.sorted) |plan| if (plan.kinds[i] != .none) continue;
    if (arg.*.data != .expression) {
      const param = &rc.sig.parameters[i];
      // the type of a `{mut}` argument must be known before it is associated
      // since association replaces its expected type.
      const orig_type = if (param.capture == .mut) (
        try self.probeType(arg.*, arg_stage, false)
      ) else null;
      arg.*.data = if (
        try self.associate(arg.*, param.spec, arg_stage)
      ) |e| .{.expression = e}
      else {
        args_failed_to_interpret = true;
        continue;
      };
      if (param.capture == .mut) {
        try self.checkMutArgument(arg.*, param.spec, orig_type);
      }
    }
  }

  // the expressions of the items of a sorter block. Each is converted to the
  // type that its parameter takes.
  var entries: []model.Expression.Call.SorterEntry = &.{};
  if (rc.sorted) |plan| {
    const items = rc.sorter.?;
    entries = try cur_allocator.alloc(
      model.Expression.Call.SorterEntry, items.len);
    for (items, plan.targets, entries) |item, item_target, *entry| {
      if (item.data != .expression) {
        const interpreted = if (item_target) |ti| blk: {
          const param = &rc.sig.parameters[ti];
          const spec = if (plan.kinds[ti] == .concat) cspec: {
            // an item that is a concatenation is concatenated as it is, any
            // other is an item.
            const t = (
              try self.probeType(item, arg_stage, false)
            ) orelse {
              args_failed_to_interpret = true;
              break :blk null;
            };
            break :cspec if (t.isStruc(.concat)) param.spec else (
              param.spec.t.structural.concat.inner.at(param.spec.pos));
          } else param.spec;
          break :blk try self.associate(item, spec, arg_stage);
        } else try self.tryInterpret(item, arg_stage);
        if (interpreted) |e| {
          item.data = .{.expression = e};
        } else {
          args_failed_to_interpret = true;
          continue;
        }
      }
      entry.* = .{
        .target = item_target,
        .expr   = item.data.expression,
      };
    }
  }

  if (args_failed_to_interpret) {
    return if (
      is_keyword and
      (macro == null or stage.kind == .final or stage.kind == .keyword)
    ) try self.ctx.createValueExpr(
      try self.ctx.values.poison(rc.node().pos)) else null;
  }

  const args = try cur_allocator.alloc(
    *model.Expression, rc.sig.parameters.len);
  var seen_poison = false;
  for (rc.args, 0..) |arg, i| {
    if (rc.sorted) |plan| if (plan.kinds[i] != .none) continue;
    args[i] = arg.data.expression;
    if (args[i].expected_type.isNamed(.poison)) seen_poison = true;
  }

  if (target) |rt_target| {
    const expr = try cur_allocator.create(model.Expression);
    expr.* = .{
      .pos  = rc.node().pos,
      .data = .{
        .call = .{
          .ns     = rc.ns,
          .target = rt_target,
          .args   = .{
            .items = blk: {
              const call_items = try cur_allocator.alloc(
                model.Expression.Call.Arg, args.len);
              for (call_items, args, 0..) |*item, arg, i| {
                item.* = if (rc.sorted) |plan| switch (plan.kinds[i]) {
                  .none   => .{.assigned = arg},
                  .single => .single_from_sorter,
                  .concat => .concat_from_sorter,
                } else .{.assigned = arg};
              }
              break :blk call_items;
            },
            .sorter_entries = entries,
          },
        },
      },
      .expected_type = rc.sig.returns,
    };
    return expr;
  } else if (macro) |m| {
    // inside of a frame, a macro may refer to what the frame establishes (its
    // parameters and captures), which does not exist while the content is
    // parsed. The frame executes the call when it resolves its body, see
    // `Resolver.executeInFrame`.
    if (
      stage.kind == .intermediate and self.defer_vars == 0 and
      self.var_containers.items.len > 1
    ) return null;
    return try self.expandMacro(rc, m, args, stage);
  } else {
    // the keyword doesn't get the node of its call, but needs its level.
    self.call_level = rc.node().level;
    var eval = self.ctx.evaluator();
    const res = try eval.evaluateKeywordCall(
      self, rc.node().pos, rc.ns, rc.target.data.resolved_symref.sym, args);
    // if this is an import, the parser must handle it. A collection literal
    // is only interpreted right away if it is being associated with a type,
    // else the type is only known later. A keyword that needs the value
    // (`.keyword` stage, e.g. the input of `\unroll`) can't wait for that, so
    // the type is the supremum of the item types.
    const is_collection = res.data == .list_literal or res.data == .map_literal;
    const interpreted_res = if (
      res.data == .import or
      (
        is_collection and stage.kind != .keyword and
        self.associatedType(rc.node().pos) == null
      )
    ) null else try self.tryInterpret(res, stage);
    if (interpreted_res == null) {
      // it would be nicer to actually replace the original node with `res`
      // but that would make the tryInterpret API more complicated so we just
      // update the original node instead.
      rc.node().* = res.*;
    }
    return interpreted_res;
  }
}

/// the entry of the call chain for an iteration of an `\unroll`.
fn unrollTrace(un: *model.Node.Unrolled) errors.Trace {
  return .{
    .kind = .unroll, .pos = un.node().pos, .callee = .{.name = "<unroll body>"},
    .args = .{.named = .{.names = un.names, .values = un.values}},
  };
}

/// interprets an iteration of an `\unroll`. Errors that are logged while its
/// content is interpreted show the iteration in the call chain.
fn tryInterpretUnrolled(
  self : *Interpreter,
  un   : *model.Node.Unrolled,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var trace = unrollTrace(un);
  trace.push(&self.ctx.logger.reporter.trace);
  defer trace.pop(&self.ctx.logger.reporter.trace);
  return try self.tryInterpret(un.inner, stage);
}

fn tryInterpretCapture(
  self: *Interpreter,
  cpt : *model.Node.Capture,
) !?*model.Expression {
  self.ctx.logger.UnexpectedCaptureVars(
    cpt.vars[0].pos.span(last(cpt.vars).pos));
  // remove capture from the tree, replace it with content
  const content = cpt.content;
  cpt.node().data = content.data;
  return null;
}

fn tryInterpretLoc(
  self : *Interpreter,
  loc  : *model.Node.Location,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var incomplete = false;
  const t = if (loc.@"type") |node| blk: {
    const expr = (
      try self.associate(
        node, self.ctx.types().@"type"().predef(), stage)
    ) orelse {
      incomplete = true;
      break :blk null;
    };
    break :blk expr;
  } else null;

  var default: ?*model.Expression = null;
  if (loc.default) |node| {
    const res: ?*model.Expression = if (t) |texpr| switch (texpr.data) {
      .value => |val| switch (val.data) {
        .@"type" => |tv|
          try self.associate(node, tv.t.at(texpr.pos), stage),
        else => try self.tryInterpret(node, stage),
      },
      else => try self.tryInterpret(node, stage),
    } else try self.tryInterpret(node, stage);
    if (res) |rexpr| default = rexpr else incomplete = true;
  }

  var annotations: []*model.Expression = &.{};
  if (loc.annotations.len > 0) {
    annotations = try self.ctx.global().alloc(
      *model.Expression, loc.annotations.len);
    for (loc.annotations, annotations) |node, *dst| {
      dst.* = (try self.tryInterpret(node, stage)) orelse {
        incomplete = true;
        break;
      };
    }
  }

  if (incomplete) return null;

  const name = (
    try self.associate(loc.name, self.ctx.types().literal().predef(), stage)
  ) orelse return null;

  const ret = try self.ctx.global().create(model.Expression);
  ret.* = .{
    .pos  = loc.node().pos,
    .data = .{.location = .{
      .name        = name,
      .@"type"     = t,
      .default     = default,
      .additionals = loc.additionals,
      .annotations = annotations,
    }},
    .expected_type = self.ctx.types().location(),
  };
  return ret;
}

fn tryInterpretMap(
  self : *Interpreter,
  map  : *model.Node.Map,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var seen_unfinished = false;
  var seen_poison = false;

  var ret_inner_type: model.SpecType = undefined;
  // we need the type of the func to properly interpret scalars inside of the
  // input.
  const func_input_type = if (map.func) |func| blk: {
    if (try self.tryInterpret(func, stage)) |expr| {
      func.data = .{.expression = expr};
      switch (expr.expected_type) {
        .structural => |strct| switch (strct.*) {
          .callable => |*call| {
            ret_inner_type = call.sig.returns.at(func.pos);
            switch (call.sig.parameters.len) {
              1 => break :blk call.sig.parameters[0].spec.t,
              2 => if (
                self.ctx.types().lesserEqual(
                  self.ctx.types().system.positive,
                  call.sig.parameters[1].spec.t)
              ) break :blk call.sig.parameters[0].spec.t,
              else => {}
            }
            self.ctx.logger.UnfitForMapFunction(
              &.{expr.expected_type.at(expr.pos)});
          },
          else => {
            self.ctx.logger.NotCallable(&.{expr.expected_type.at(func.pos)});
          },
        },
        .named => |named| {
          if (named.data != .poison) self.ctx.logger.NotCallable(&.{
            expr.expected_type.at(func.pos)
          });
        },
      }
      seen_poison = true;
    } else seen_unfinished = true;
    break :blk null;
  } else null;

  const input: IterableInput = if (!seen_unfinished) blk: {
    const scalar = if (func_input_type) |t| Types.containedScalar(t) else null;
    if (
      if (scalar) |st| (
        try self.interpretWithTargetScalar(
          map.input, st.at(map.func.?.pos), stage)
      ) else try self.tryInterpret(map.input, stage)
    ) |expr| {
      map.input.data = .{.expression = expr};
      if (
        try self.inspectIterableInput(expr.expected_type.at(expr.pos))
      ) |input_i| {
        if (func_input_type) |it| {
          if (!(self.ctx.types().lesserEqual(input_i.item_type, it))) {
            self.ctx.logger.ExpectedExprOfTypeXGotY(
              &.{input_i.item_type.at(map.input.pos), it.at(map.func.?.pos)});
            expr.data = .poison;
            seen_poison = true;
          }
        } else ret_inner_type = input_i.item_type.at(expr.pos);
        break :blk input_i;
      } else {
        expr.data = .poison;
        seen_poison = true;
        break :blk undefined;
      }
    } else {
      seen_unfinished = true;
      break :blk undefined;
    }
  } else undefined;

  if (seen_poison) {
    map.node().data = .poison;
    return null;
  } else if (seen_unfinished) return null;

  const coll: ?*model.Expression = if (map.collector) |c_node| (
    (try self.tryInterpret(c_node, stage)) orelse return null
  ) else null;

  return try self.genMap(
    map.node().pos, map.input.data.expression, input,
    if (map.func) |f| f.data.expression else null, ret_inner_type.t, coll);
}

fn tryInterpretDef(
  self : *Interpreter,
  def  : *model.Node.Definition,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const expr = (
    try self.tryInterpret(def.content, stage)
  ) orelse return null;
  const value = try self.ctx.evaluate(expr);
  const content:
    @FieldType(model.Value.Definition, "content") =
    switch (value.data) {
      .funcref => |f| .{.func = f.func},
      .@"type" => |tv| .{.@"type" = tv.t},
      else => {
        if (value.data != .poison) {
          self.ctx.logger.InvalidDefinitionValue(
            &.{try self.ctx.types().valueSpecType(value)});
        }
        return try self.ctx.createValueExpr(
          try self.ctx.values.poison(def.node().pos));
      }
    };
  const name = try self.ctx.values.textScalar(
    def.name.node().pos, self.ctx.types().literal(),
    try self.ctx.global().dupe(u8, def.name.content));

  const def_val = try self.ctx.values.definition(
    def.node().pos, name, content, def.node().pos);
  return try self.ctx.createValueExpr(def_val.value());
}

/// check whether input type t is iterable. if so, returns relevant data.
/// Else, reports error(s) and returns null.
fn inspectIterableInput(
  self      : *Interpreter,
  spec      : model.SpecType,
) !?IterableInput {
  return switch (spec.t) {
    .structural => |strct| switch (strct.*) {
      .concat => |*con| IterableInput{.kind = .concat, .item_type = con.inner},
      .list   => |*lst| IterableInput{.kind = .list, .item_type = lst.inner},
      // an optional has no or one item. The items of a loop or map form a
      // concatenation.
      .optional => |*opt| IterableInput{
        .kind = .concat, .item_type = opt.inner,
      },
      .sequence => |*seq| IterableInput{
        .kind = .sequence, .item_type = try self.ctx.types().seqInnerType(seq),
      },
      else => {
        self.ctx.logger.NotIterable(&.{spec});
        return null;
      },
    },
    .named => |named| {
      if (named.data != .poison) self.ctx.logger.NotIterable(&.{spec});
      return null;
    },
  };
}

/// checks if input is interpretable. Returns the iterable
/// kind of the input on success, or null if either input or collector can't be
/// interpreted.
fn inspectForInput(
  self  : *Interpreter,
  f_node: *model.Node.For,
  stage : Stage,
) !?IterableInput {
  if (try self.tryInterpret(f_node.input, stage)) |expr| {
    f_node.input.data = .{.expression = expr};
    if (
      try self.inspectIterableInput(expr.expected_type.at(expr.pos))
    ) |input| {
      if (!f_node.gen_vars) {
        f_node.gen_vars = true;
        const mark = try self.markSyms();
        defer self.resetSyms(mark);
        // the variables of the body come first in the frame, the captures
        // last. Until the variables of the body are established, the captures
        // get provisional slots, which are replaced below.
        const first_capture = f_node.variables.num_values;
        var item_sym: ?*model.Symbol = null;
        var index_sym: ?*model.Symbol = null;
        if (f_node.captures.len > 0) {
          item_sym = try self.ctx.global().create(model.Symbol);
          item_sym.?.* = .{
            .defined_at = f_node.captures[0].pos,
            .name       = f_node.captures[0].name,
            .data       = .{.variable = .{
              .spec       = input.item_type.at(f_node.input.pos),
              .container  = f_node.variables,
              .offset     = f_node.variables.num_values,
              .kind       = .given,
            }},
            .parent_type = null,
            .level = f_node.body.level,
          };
          f_node.variables.num_values += 1;
          _ = try self.namespaces.items[f_node.captures[0].ns].tryRegister(
            self, item_sym.?);
        }
        if (f_node.captures.len > 1) {
          index_sym = try self.ctx.global().create(model.Symbol);
          index_sym.?.* = .{
            .defined_at = f_node.captures[1].pos,
            .name       = f_node.captures[1].name,
            .data       = .{.variable = .{
              .spec       = self.ctx.types().system.positive.predef(),
              .container  = f_node.variables,
              .offset     = f_node.variables.num_values,
              .kind       = .given,
            }},
            .parent_type = null,
            .level = f_node.body.level,
          };
          f_node.variables.num_values += 1;
          _ = try self.namespaces.items[f_node.captures[1].ns].tryRegister(
            self, index_sym.?);
        }
        if (f_node.captures.len > 2) {
          self.ctx.logger.UnexpectedCaptureVars(
            f_node.captures[2].pos.span(last(f_node.captures).pos));
          f_node.captures = f_node.captures[0..1];
        }
        const num_captures = f_node.variables.num_values - first_capture;
        f_node.capture_syms = .{item_sym, index_sym};

        f_node.variables.num_values = first_capture;
        var frame = FrameCtx{.container = f_node.variables};
        var resolver = Resolver.init(self, .{
          .kind = .intermediate, .resolve_ctx = stage.resolve_ctx,
        });
        resolver.frame = &frame;
        try resolver.resolve(f_node.body);
        const captures_start = f_node.variables.num_values;
        if (item_sym) |sym| sym.data.variable.offset = captures_start;
        if (index_sym) |sym| sym.data.variable.offset = captures_start + 1;
        f_node.variables.num_values = captures_start + num_captures;
      }
      return input;
    } else {
      expr.data = .poison;
    }
  }
  return null;
}

fn genMapRetType(
  self     : *Interpreter,
  input    : IterableInput,
  body_pos : model.Position,
  collector: ?*model.Expression,
) !model.Type {
  const gen = if (collector) |expr| blk: {
    const value = try self.ctx.evaluate(expr);
    expr.data = .{.value = value};
    switch (value.data) {
      .poison    => return self.ctx.types().poison(),
      .prototype => |*pv| switch (pv.pt) {
        .concat    => break :blk IterableInput.Kind.concat,
        .list      => break :blk IterableInput.Kind.list,
        .sequence  => break :blk IterableInput.Kind.sequence,
        else       => {},
      },
      else => {}
    }
    self.ctx.logger.InvalidCollector(expr.pos);
    return self.ctx.types().poison();
  } else input.kind;
  return switch (gen) {
    .concat => (
      try self.ctx.types().concat(input.item_type)
    ) orelse blk: {
      self.ctx.logger.InvalidInnerConcatType(&.{input.item_type.at(body_pos)});
      break :blk self.ctx.types().poison();
    },
    .list => (
      try self.ctx.types().list(input.item_type)
    ) orelse blk: {
      self.ctx.logger.InvalidInnerListType(&.{input.item_type.at(body_pos)});
      break :blk self.ctx.types().poison();
    },
    .sequence => blk: {
      var builder = Types.SequenceBuilder.init(
        self.ctx.types(), self.allocator(), true);
      const res = try builder.push(input.item_type.at(body_pos), true);
      res.report(input.item_type.at(body_pos), self.ctx.logger);
      break :blk if (res == .success) (
        (try builder.finish(null, null)).t
      ) else self.ctx.types().poison();
    },
  };
}

fn tryForBodyToFunc(
  self       : *Interpreter,
  f_node     : *model.Node.For,
  input      : IterableInput,
  scalar_type: ?model.SpecType,
  stage      : Stage,
) !?*model.Expression {
  // text in the body that isn't given a scalar type by the context can't be
  // interpreted before the final stage, since its type isn't known yet. The
  // body is the body of a function, so its type is Text then.
  const body_scalar: ?model.SpecType = scalar_type orelse blk: {
    if (try self.probeType(f_node.body, stage, false)) |body_type| {
      if (Types.containedScalar(body_type)) |scalar| {
        if (scalar.isNamed(.literal)) {
          break :blk self.ctx.types().text().at(f_node.body.pos);
        }
      }
    }
    break :blk null;
  };
  if (
    if (body_scalar) |st| (
      try self.interpretWithTargetScalar(f_node.body, st, stage)
    ) else try self.tryInterpret(f_node.body, stage)
  ) |body_expr| {
    // the body is the body of a function, whose result must not be Literal.
    var expr = body_expr;
    const ret_type = try self.inferredReturnType(expr.expected_type);
    if (!ret_type.eql(expr.expected_type)) {
      expr = (
        try self.associate(f_node.body, ret_type.at(expr.pos), stage)
      ).?;
    }
    f_node.body.data = .{.expression = expr};

    var builder = try Types.SigBuilder.init(
      self.ctx, @min(2, f_node.captures.len), expr.expected_type,
      false);
    if (f_node.captures.len > 0) {
      try builder.pushUnwrapped(
        f_node.captures[0].pos, f_node.captures[0].name,
        input.item_type.at(f_node.input.pos));
    }
    if (f_node.captures.len > 1) {
      try builder.pushUnwrapped(
        f_node.captures[1].pos, f_node.captures[1].name,
        self.ctx.types().system.positive.predef());
    }
    const builder_res = builder.finish();

    const ret = try self.ctx.global().create(model.Function);
    ret.* = .{
      .callable = try builder_res.createCallable(self.ctx.global(), .function),
      .name       = null,
      .defined_at = f_node.body.pos,
      .data       = .{.ny = .{.body = expr}},
      .variables  = f_node.variables,
    };
    return try self.ctx.createValueExpr((
      try self.ctx.values.funcRef(f_node.body.pos, ret)
    ).value());
  } else return null;
}

fn genMap(
  self     : *Interpreter,
  pos      : model.Position,
  input    : *model.Expression,
  input_i  : IterableInput,
  func     : ?*model.Expression,
  ret_inner: model.Type,
  collector: ?*model.Expression,
) !*model.Expression {
  const ret_type = try self.genMapRetType(.{
    .kind = input_i.kind,
    .item_type = ret_inner,
  }, if (func) |f| f.pos else input.pos, collector);

  const ret = try self.ctx.global().create(model.Expression);
  ret.* = .{
    .pos = pos,
    .data = .{.map = .{
      .input = input, .func = func,
    }},
    .expected_type = ret_type,
  };
  return ret;
}

fn tryInterpretFor(
  self  : *Interpreter,
  f_node: *model.Node.For,
  stage : Stage,
) !?*model.Expression {
  if (try self.inspectForInput(f_node, stage)) |input| {
    const coll: ?*model.Expression = if (f_node.collector) |c_node| (
      (try self.tryInterpret(c_node, stage)) orelse return null
    ) else null;

    if (try self.tryForBodyToFunc(f_node, input, null, stage)) |func| {
      return try self.genMap(
        f_node.node().pos, f_node.input.data.expression, input, func,
        f_node.body.data.expression.expected_type, coll);
    }
  }
  return null;
}

pub fn tryInterpretImport(
  self  : *Interpreter,
  import: *model.Node.Import,
) Parser.Error!?*model.Expression {
  const me = &self.ctx.data.known_modules.values()[import.module_index];
  switch (me) {
    .loaded => |module| {
      self.importModuleSyms(module, import.ns_index);
      return module.root;
    },
    .require_options => |ml| {
      me.* = .{.require_module = ml};
      return Parser.UnwindReason.referred_module_unavailable;
    },
    .require_module => {
      // cannot happen. if the module is further down the dependency chain
      // than the current one is, then it would have had priority before ours
      // after .require_module has been set.
      unreachable;
    }
  }
}

fn ensureResolved(
  self : *Interpreter,
  node : *model.Node,
  stage: Stage,
) nyarna.Error!?*model.Node {
  switch (node.data) {
    .unresolved_call, .unresolved_symref => {
      if (stage.kind == .final or stage.kind == .keyword) {
        const res = try Resolver.init(self, stage).resolveChain(node);
        switch (res) {
          .runtime => |*rc| {
            std.debug.assert(rc.indexes.items.len == 0);
            return rc.base;
          },
          .func_ref => |*fref| {
            std.debug.assert(fref.prefix == null);
            const expr = try self.ctx.createValueExpr(
              (try self.ctx.values.funcRef(node.pos, fref.target)).value());
            node.data = .{.expression = expr};
            return node;
          },
          .type_ref => |tref| {
            const expr = try self.ctx.createValueExpr(
              (try self.ctx.values.@"type"(node.pos, tref.*)).value());
            node.data = .{.expression = expr};
            return node;
          },
          .proto_ref => |pref| {
            const expr = try self.ctx.createValueExpr(
              (try self.ctx.value.prototype(node.pos, pref.*)).value());
            node.data = .{.expression = expr};
            return node;
          },
          .failed => return null,
          .poison => {
            node.data = .poison;
            return node;
          }
        }
      } else return null;
    },
    else => return node,
  }
}

fn tryInterpretOutput(
  self : *Interpreter,
  out  : *model.Node.Output,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const schema = if (out.schema) |schema_node| blk: {
    const sexpr = (
      try self.associate(
        schema_node, self.ctx.types().schema().predef(), stage)
    ) orelse return null;
    switch ((try self.ctx.evaluate(sexpr)).data) {
      .schema => |*sch| {
        sexpr.data = .{.value = sch.value()};
        schema_node.data = .{.expression = sexpr};
        break :blk sch;
      },
      .poison => {
        out.node().data = .poison;
        return null;
      },
      else => unreachable,
    }
  } else null;
  const root_type =
    if (schema) |schval| schval.root else self.ctx.types().text().predef();
  const expr = (
    try self.associate(out.body, root_type, stage)
  ) orelse return null;
  out.body.data = .{.expression = expr};
  const name_expr = (
    try self.associate(
      out.name, self.ctx.types().system.output_name.predef(), stage)
  ) orelse return null;
  if (name_expr.expected_type.isNamed(.poison)) {
    out.node().data = .poison;
    return null;
  }
  const out_expr = try self.ctx.global().create(model.Expression);
  out_expr.* = .{
    .pos = out.node().pos,
    .data = .{.output = .{
      .name   = name_expr,
      .schema = schema,
      .body   = expr,
    }},
    .expected_type = self.ctx.types().output(),
  };
  return out_expr;
}

fn tryInterpretRAccess(
  self : *Interpreter,
  racc : *model.Node.ResolvedAccess,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  std.debug.assert(racc.base != racc.node());
  const base = (try self.tryInterpret(racc.base, stage)) orelse return null;
  const res = try self.tryInterpretPath(base.expected_type, racc.path);

  const expr = try self.ctx.global().create(model.Expression);
  expr.* = .{
    .pos = racc.node().pos,
    .data = .{.access = .{
      .subject = base,
      .path    = res.success.path,
    }},
    .expected_type = res.success.t,
  };
  return expr;
}

pub fn locationsCanGenVars(
  self : *Interpreter,
  node : *model.Node,
  stage: Stage,
) nyarna.Error!bool {
  switch (node.data) {
    .location => |*loc| {
      if (
        try self.associate(
          loc.name, self.ctx.types().literal().predef(), stage)
      ) |nexpr| {
        loc.name.data = .{.expression = nexpr};
      } else return false;
      if (loc.@"type") |tnode| {
        if (
          try self.associate(
            tnode, self.ctx.types().@"type"().predef(), stage)
        ) |texpr| {
          tnode.data = .{.expression = texpr};
          return true;
        } else return false;
      } else {
        return (try self.probeType(loc.default.?, stage, false)) != null;
      }
    },
    .concat => |*con| {
      for (con.items) |item|
        if (!(try self.locationsCanGenVars(item, stage)))
          return false;
      return true;
    },
    else => if (
      try self.associate(node,
        (try self.ctx.types().concat(self.ctx.types().location())).?.predef(),
        stage)
    ) |expr| {
      node.data = .{.expression = expr};
      return true;
    } else return false,
  }
}

pub fn collectLocations(
  self     : *Interpreter,
  node     : *model.Node,
  collector: *std.ArrayList(model.locations.Ref),
) nyarna.Error!void {
  switch (node.data) {
    .location => |*loc| try collector.append(self.allocator(), .{.node = loc}),
    .concat => |*con|
      for (con.items) |item| try self.collectLocations(item, collector),
    .void, .poison => {},
    else => {
      const value = try self.ctx.evaluate(node.data.expression);
      switch (value.data) {
        .concat => |*con| {
          for (con.content.items) |item|
            try collector.append(
              self.allocator(), .{.value = &item.data.location});
        },
        .poison => {},
        else => unreachable,
      }
    },
  }
}

pub fn tryInterpretLocationsList(
  self : *Interpreter,
  list : *model.locations.List(void),
  stage: Stage,
) !bool {
  switch (list.*) {
    .unresolved => |uc| {
      if (!(try self.locationsCanGenVars(uc, stage))) {
        return false;
      }
      var locs: std.ArrayList(model.locations.Ref) = .empty;
      try self.collectLocations(uc, &locs);
      list.* = .{.resolved = .{.locations = locs.items}};
    },
    else => {},
  }
  return true;
}

pub fn variablesFromLocations(
  self     : *Interpreter,
  locs     : []model.locations.Ref,
  container: *model.VariableContainer,
) ![]*model.Symbol.Variable {
  var variables = try self.allocator().alloc(*model.Symbol.Variable, locs.len);
  var next: usize = 0;
  for (locs, 0..) |*loc, index| {
    var name: *model.Value.TextScalar = undefined;
    var loc_type: model.SpecType = undefined;
    var borrowed: bool = undefined;
    switch (loc.*) {
      .node => |nl| {
        switch (
          (try self.ctx.evaluate(nl.name.data.expression)).data
        ) {
          .text   => |*txt| name = txt,
          .poison => {
            loc.* = .poison;
            continue;
          },
          else => unreachable,
        }
        if (nl.@"type") |lt| {
          switch (
            (try self.ctx.evaluate(lt.data.expression)).data
          ) {
            .@"type" => |vt| loc_type = vt.t.at(lt.pos),
            .poison  => loc_type = self.ctx.types().poison().predef(),
            else     => unreachable,
          }
        } else {
          const probed = (
            try self.probeType(nl.default.?, .{.kind = .final}, false)
          ).?;
          loc_type = try self.storableType(probed.at(nl.default.?.pos));
        }
        borrowed = if (nl.additionals) |a| a.mut != null else false;
      },
      .expr => |expr| switch (expr.data) {
        .location => |*lexpr| {
          switch ((try self.ctx.evaluate(lexpr.name)).data) {
            .text => |*txt| name = txt,
            .poison => {
              loc.* = .poison;
              continue;
            },
            else => unreachable,
          }
          if (lexpr.@"type") |texpr| switch (
            (try self.ctx.evaluate(texpr)).data
          ) {
            .@"type" => |tv| loc_type = tv.t.at(texpr.pos),
            .poison  => loc_type = self.ctx.types().poison().predef(),
            else => unreachable,
          } else {
            loc_type = try self.storableType(
              lexpr.default.?.expected_type.at(lexpr.default.?.pos));
          }
          borrowed = if (lexpr.additionals) |a| a.mut != null else false;
        },
        else => switch ((try self.ctx.evaluate(expr)).data) {
          .location => |*lval| {
            loc.* = .{.value = lval};
            name     = lval.name;
            loc_type = lval.spec;
            borrowed = lval.mut != null;
          },
          .poison => {
            loc.* = .poison;
            continue;
          },
          else => unreachable,
        },
      },
      .value => |lval| {
        name     = lval.name;
        loc_type = lval.spec;
        borrowed = lval.mut != null;
      },
      .poison => continue,
    }
    const sym = try self.ctx.global().create(model.Symbol);
    sym.* = .{
      .defined_at = name.value().origin,
      .name       = name.content,
      .data       = .{.variable = .{
        .spec       = loc_type,
        .container  = container,
        .offset     = container.num_values + @as(u15, @intCast(index)),
        .kind       = if (borrowed) .mutable else .given,
      }},
      .parent_type = null,
    };
    variables[next] = &sym.data.variable;
    next += 1;
  }
  container.num_values += @as(u15, @intCast(next));
  return variables[0..next];
}

/// Tries to change func.params.unresolved to func.params.resolved.
/// returns true if that transition was successful. A return value of false
/// implies that there is at least one yet unresolved reference in the params.
///
/// On success, this function also resolves all unresolved references to the
/// variables in the function's body.
/// establishing the variables that the body of a function declares needs the
/// types of their annotations, which may refer to definitions of the
/// surrounding \declare. Such a function is completed by the \declare, like a
/// macro, or when it must be known. Until then its body must not be
/// interpreted either: calls of macros in it would declare variables outside
/// of the frame.
fn mustWaitForDeclare(func: *model.Node.Funcgen, stage: Stage) bool {
  return !func.is_macro and func.params == .unresolved and
    func.variables.has_decls and
    stage.kind == .intermediate and stage.resolve_ctx == null;
}

pub fn tryInterpretFuncParams(
  self : *Interpreter,
  func : *model.Node.Funcgen,
  stage: Stage,
) !bool {
  if (mustWaitForDeclare(func, stage)) return false;
  if (!(try self.locationsCanGenVars(func.params.unresolved, stage))) {
    return false;
  }
  var locs: std.ArrayList(model.locations.Ref) = .empty;
  try self.collectLocations(func.params.unresolved, &locs);
  const variables =
    try self.variablesFromLocations(locs.items, func.variables);
  func.params = .{
    .resolved = .{.locations = locs.items},
  };
  func.param_vars = variables;
  if (func.is_macro) {
    for (variables, 0..) |v, index| {
      v.macro_param = @intCast(index);
      if (!Types.containsAst(v.spec.t)) continue;
      // an argument for such a parameter is only known when the macro is
      // called, so nothing can be resolved that depends on its type.
      v.spec = self.ctx.types().every().at(v.spec.pos);
    }
  }

  // resolve references to arguments inside body.
  const mark = try self.markSyms();
  defer self.resetSyms(mark);
  const ns = &self.namespaces.items[func.params_ns];
  var all_registered = true;
  for (variables) |v| {
    v.sym().level = func.body.level;
    if (!try ns.tryRegister(self, v.sym())) all_registered = false;
  }
  if (func.is_macro) {
    func.params_invalid = !all_registered or variables.len != locs.items.len;
    // the body of a macro is a template. Its variables are established when
    // it is expanded, wherever that is.
    try Resolver.init(self, .{.kind = .intermediate}).resolve(func.body);
    return true;
  }

  // The frame contains the variables of the body first and the parameters
  // last. The variables are established when the references in the body are
  // resolved, since only the order in which they appear defines which
  // references they apply to.
  const first_param = func.variables.num_values - @as(u15, @intCast(variables.len));
  func.variables.num_values = first_param;
  var frame = FrameCtx{.container = func.variables};
  var resolver = Resolver.init(self, .{
    .kind = .intermediate, .resolve_ctx = stage.resolve_ctx,
  });
  resolver.frame = &frame;
  try resolver.resolve(func.body);
  const params_start = func.variables.num_values;
  for (variables) |v| v.offset = params_start + (v.offset - first_param);
  func.variables.num_values = params_start + @as(u15, @intCast(variables.len));
  return true;
}

pub fn processLocations(
  self     : *Interpreter,
  locs     : *[]model.locations.Ref,
  stage    : Stage,
  collector: anytype,
) nyarna.Error!bool {
  var index: usize = 0;
  var failed_some = false;
  var first_mut: ?model.Position = null;
  // `index` must advance on every path, including the ones that skip a
  // location: retrying a location that failed would never terminate.
  locsLoop: while (index < locs.len) : (index += 1) {
    const loc = &locs.*[index];
    const lval = valueLoop: while (true) switch (loc.*) {
      .node => |nl| {
        const expr = (
          try self.tryInterpretLoc(nl, stage)
        ) orelse {
          failed_some = true;
          continue :locsLoop;
        };
        loc.* = .{.expr = expr};
      },
      .expr => |expr| switch (
        (try self.ctx.evaluate(expr)).data
      ) {
        .location => |*locv| {
          loc.* = .{.value = locv};
          break :valueLoop locv;
        },
        .poison => {
          loc.* = .poison;
          continue :locsLoop;
        },
        else => unreachable,
      },
      .value  => |lval| break :valueLoop lval,
      .poison => continue :locsLoop,
    } else unreachable;
    if (lval.mut) |mut_pos| {
      if (first_mut) |prev| {
        self.ctx.logger.DuplicateMutParam(lval.name.content, mut_pos, prev);
        lval.mut = null;
      } else first_mut = mut_pos;
    }
    try collector.push(lval);
  }
  return !failed_some;
}

/// completes the function generated for the given macro. Its body has been
/// resolved when the parameters were resolved. The body is not interpreted, but
/// becomes the template of the macro. It is copied into global storage, since
/// the macro may be called from other modules, and after the module that
/// defines it has been loaded.
pub fn finishMacro(
  self: *Interpreter,
  func: *model.Node.Funcgen,
  ret : *model.Function,
) !void {
  if (ret.data == .macro) return;
  const gen = model.NodeGenerator.init(self.ctx.global(), self.ctx);
  ret.data = .{.macro = .{
    .body   = try gen.copy(func.body),
    .params = try self.ctx.global().dupe(*model.Symbol.Variable, func.param_vars),
    .probed = func.params_invalid,
  }};
  if (func.params_invalid) ret.data.macro.body.data = .poison;
}

/// checks the template of a macro by expanding it with poison for every
/// argument, as if the macro was called with arguments that are errors
/// themselves. Errors that don't depend on the arguments, like unknown symbols,
/// are logged once, here, instead of at every call. If there are any, the
/// template is replaced by poison: calls of the macro give poison, silently.
///
/// The expansion happens in a scope of its own, and doesn't count as call (no
/// memoization, no naming of types).
pub fn probeMacro(self: *Interpreter, func: *model.Function) !void {
  const macro = &func.data.macro;
  if (macro.probed) return;
  macro.probed = true;
  const pos = func.defined_at;
  const nodes = try self.allocator().alloc(*model.Node, macro.params.len);
  for (nodes) |*n| n.* = try self.node_gen.poison(pos);
  var subst = model.NodeGenerator.Substitution{.nodes = nodes};
  var gen = self.node_gen;
  gen.substitution = &subst;
  gen.fresh_frames = true;
  gen.level = 1;
  const expanded = try gen.copy(macro.body);

  const mark = try self.markSyms();
  defer self.resetSyms(mark);
  const outer_expansion = self.cur_expansion;
  self.cur_expansion = null;
  defer self.cur_expansion = outer_expansion;
  const errors_before = self.ctx.logger.count;
  self.macro_depth += 1;
  defer self.macro_depth -= 1;
  _ = try self.tryInterpret(expanded, .{.kind = .final});
  if (self.ctx.logger.count > errors_before) macro.body.data = .poison;
}

pub fn tryPregenFunc(
  self    : *Interpreter,
  func    : *model.Node.Funcgen,
  ret_type: model.Type,
  stage   : Stage,
) nyarna.Error!?*model.Function {
  switch (func.params) {
    .unresolved =>
      if (!try self.tryInterpretFuncParams(func, stage)) return null,
    .resolved => {},
    .pregen => |pregen| return pregen,
  }
  const params = &func.params.resolved;
  var finder = Types.CallableReprFinder.init(self.ctx.types());
  if (!(try self.processLocations(&params.locations, stage, &finder))) {
    return null;
  }
  const finder_res = try finder.finish(ret_type, false);
  var builder = try Types.SigBuilder.init(self.ctx, params.locations.len,
    ret_type, finder_res.needs_different_repr);
  for (params.locations) |loc| try builder.push(loc.value);
  const builder_res = builder.finish();

  const ret = try self.ctx.global().create(model.Function);
  ret.* = .{
    .callable   = try builder_res.createCallable(self.ctx.global(), .function),
    .name       = null,
    .defined_at = func.node().pos,
    .data = .{
      .ny = .{.body = undefined},
    },
    .variables = func.variables,
  };
  func.params = .{.pregen = ret};
  return ret;
}

/// If the return type of a function is inferred from its body and the body
/// has the type Literal (or contains it as scalar), the function returns Text
/// instead, see `Types.withoutLiteral`. Converting the text into something else
/// is up to the caller, which will then get a type error.
pub fn inferredReturnType(
  self: *Interpreter,
  t   : model.Type,
) std.mem.Allocator.Error!model.Type {
  return try self.ctx.types().withoutLiteral(t);
}

/// calculates the type of a location (variable, field, parameter) whose type
/// is not given but inferred from its default value.
///
/// enum literals are only valid where they are coerced to an enum type, so
/// the type of an enum literal cannot be the type of a location or the return
/// type of a function. Logs an error and returns poison if it is.
///
/// A default value of type Literal (e.g. the result of an `\if` with literal
/// branches) makes the location a Text, see `inferredReturnType`.
pub fn storableType(
  self: *Interpreter,
  spec: model.SpecType,
) std.mem.Allocator.Error!model.SpecType {
  if (spec.t.isNamed(.enum_literal)) {
    self.ctx.logger.UnboundEnumLiteral(spec.pos);
    return self.ctx.types().poison().at(spec.pos);
  }
  return (try self.inferredReturnType(spec.t)).at(spec.pos);
}

pub fn tryInterpretFuncBody(
  self    : *Interpreter,
  func    : *model.Node.Funcgen,
  expected: ?model.SpecType,
  stage   : Stage,
) nyarna.Error!?*model.Expression {
  switch (func.body.data) {
    .expression => |expr| return expr,
    else => {},
  }

  const res = (
    if (expected) |spec| (
      try self.associate(func.body, spec, stage)
    ) else try self.tryInterpret(func.body, stage)
  ) orelse return null;
  if (res.expected_type.isNamed(.enum_literal)) {
    _ = try self.storableType(res.expected_type.at(res.pos));
    res.data = .{.value = try self.ctx.values.poison(res.pos)};
    res.expected_type = self.ctx.types().poison();
  }
  func.body.data = .{.expression = res};
  return res;
}

pub fn tryInterpretFunc(
  self : *Interpreter,
  func : *model.Node.Funcgen,
  stage: Stage,
) nyarna.Error!?*model.Function {
  if (func.is_macro) {
    // the names in the body of a macro are resolved when it is defined, so a
    // macro must not be completed before the other definitions of its
    // `declare` are available. A `declare` completes its macros itself.
    if (stage.kind == .intermediate and stage.resolve_ctx == null) return null;
    const ret = (
      try self.tryPregenFunc(func, self.ctx.types().ast(), stage)
    ) orelse return null;
    try self.finishMacro(func, ret);
    return ret;
  }
  if (mustWaitForDeclare(func, stage)) return null;
  if (func.returns) |rnode| {
    const ret_val = try self.ctx.evaluate(
      (try self.associate(rnode, self.ctx.types().@"type"().predef(),
        .{.kind = .final, .resolve_ctx = stage.resolve_ctx})).?);
    const returns = if (ret_val.data == .poison) (
      self.ctx.types().poison().predef()
    ) else ret_val.data.@"type".t.at(ret_val.origin);
    const ret = (
      try self.tryPregenFunc(func, returns.t, stage)
    ) orelse {
      // just for discovering potential dependencies during \declare
      // resolution.
      _ = try self.tryInterpretFuncBody(func, returns, stage);
      return null;
    };
    const ny = &ret.data.ny;
    ny.body = (
      try self.tryInterpretFuncBody(func, returns, stage)
    ) orelse return null;
    return ret;
  } else {
    var failed_parts = false;
    switch (func.params) {
      .unresolved => {
        if (!try self.tryInterpretFuncParams(func, stage)) {
          failed_parts = true;
        }
      },
      else => {},
    }
    var body_expr = (
      try self.tryInterpretFuncBody(func, null, stage)
    ) orelse return null;
    if (failed_parts) return null;
    const ret_type = try self.inferredReturnType(body_expr.expected_type);
    if (!ret_type.eql(body_expr.expected_type)) {
      body_expr = (
        try self.associate(func.body, ret_type.at(body_expr.pos), stage)
      ).?;
      func.body.data = .{.expression = body_expr};
    }
    const ret = (try self.tryPregenFunc(func, ret_type, stage)).?;
    ret.data.ny.body = body_expr;
    return ret;
  }
}

pub const HighlighterContext = struct {
  ctx   : Resolver.Context,
  vname : []const u8,
  cur_t : model.Type,

  fn init(
    ns    : u15,
    vname : []const u8,
    t     : model.Type,
    parent: ?*Resolver.Context,
  ) @This() {
    return .{
      .ctx = .{
        .resolveNameFn = resolveVar,
        .target        = .{.ns = ns},
        .parent        = parent
      },
      .vname = vname,
      .cur_t = t,
    };
  }

  fn resolveVar(
    ctx : *Resolver.Context,
    name: []const u8,
    _   : model.Position,
  ) nyarna.Error!Resolver.Context.Result {
    const self: *HighlighterContext = @fieldParentPtr("ctx", ctx);
    if (std.mem.eql(u8, name, self.vname)) {
      return Resolver.Context.Result{
        .unfinished_variable = self.cur_t,
      };
    } else return Resolver.Context.Result.unknown;
  }
};

fn probeRenderer(
  self    : *Interpreter,
  renderer: *model.Node.Highlighter.Renderer,
  stage   : Stage,
  ret     : model.Type,
) nyarna.Error!?model.Type {
  var hlctx: HighlighterContext = undefined;
  var inner_stage = stage;
  if (renderer.variable) |v| {
    hlctx = HighlighterContext.init(v.ns, v.name, ret, stage.resolve_ctx);
    inner_stage.resolve_ctx = &hlctx.ctx;
  }
  const probed = try self.probeType(renderer.content, inner_stage, false);
  if (probed == null and stage.kind == .final) {
    // generate errors from unresolved symbols
    _ = try self.tryInterpret(renderer.content, inner_stage);
  }
  return probed;
}

pub fn tryInterpretHighlighter(
  self : *Interpreter,
  hl   : *model.Node.Highlighter,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  // we'll do a fixpoint iteration to determine the return type which will also
  // be the type of the processor variables.
  var res = self.ctx.types().system.text;
  var seen_unfinished = false;
  var seen_poison = false;
  var iter: usize = 0; while (
    iter == 0 or (iter == 1 and !seen_unfinished and !seen_poison)
  ) : (iter += 1) {
    for (hl.renderers, 0..) |*renderer, i| {
      const rt = (try self.probeRenderer(renderer, stage, res)) orelse {
        seen_unfinished = true;
        continue;
      };
      if (rt.isNamed(.poison)) {
        seen_poison = true;
        continue;
      }
      const new = try self.ctx.types().sup(res, rt);
      if (new.isNamed(.poison)) {
        seen_poison = true;
        const found = for (hl.renderers[0..i]) |*prev| {
          const prev_t = (
            try self.probeRenderer(prev, stage, res)
          ) orelse continue;
          if (prev_t.isNamed(.poison)) continue;
          if ((try self.ctx.types().sup(rt, prev_t)).isNamed(.poison)) {
            self.ctx.logger.IncompatibleTypes(&.{
              rt.at(renderer.content.pos), prev_t.at(prev.content.pos),
            });
            break true;
          }
        } else false;
        if (!found) {
          const pos = hl.renderers[0].content.pos.span(
            hl.renderers[i - 1].content.pos);
          self.ctx.logger.IncompatibleTypes(&.{
            rt.at(renderer.content.pos), res.at(pos),
          });
        }
        continue;
      }
      const cnew = (
        try self.ctx.types().concat(new)
      ) orelse {
        self.ctx.logger.InvalidInnerConcatType(
          &.{new.at(renderer.content.pos)});
        continue;
      };
      res = cnew;
    }
  }

  if (seen_unfinished) return null;
  if (seen_poison) {
    const node = hl.node();
    node.data = .poison;
    return null;
  }

  const expr = (
    try self.associate(
      hl.syntax, self.ctx.types().system.identifier.predef(), stage)
  ) orelse return null;
  const val = try self.ctx.evaluate(expr);
  const syntax = switch (val.data) {
    .text => |*txt| blk: {
      if (std.mem.eql(u8, txt.content, "nyarna")) {
        break :blk &self.ctx.data.nyarna_syntax.syntax;
      } else {
        self.ctx.logger.UnknownSyntax(val.origin, txt.content);
        const node = hl.node();
        node.data = .poison;
        return null;
      }
    },
    .poison => {
      const node = hl.node();
      node.data = .poison;
      return null;
    },
    else => unreachable,
  };

  const container = try self.ctx.global().create(model.VariableContainer);
  container.* = .{.num_values = 3};
  const processors = try self.ctx.global().alloc(
    *model.Expression, syntax.tokens.len);

  for (hl.renderers) |renderer| {
    const index = for (syntax.tokens, 0..) |token, i| {
      if (std.mem.eql(u8, token, renderer.name.content)) break i;
    } else {
      self.ctx.logger.UnknownSyntaxToken(
        renderer.name.node().pos, renderer.name.content);
      continue;
    };

    if (renderer.variable) |v| {
      const sym = try self.ctx.global().create(model.Symbol);
      sym.* = .{
        .defined_at = v.pos,
        .name       = v.name,
        .data       = .{.variable = .{
          .spec       = res.at(v.pos),
          .container  = container,
          .offset     = 0,
          .kind       = .given,
        }},
        .parent_type = null,
      };
      const mark = try self.markSyms();
      defer self.resetSyms(mark);
      if (try self.namespace(v.ns).tryRegister(self, sym)) {
        try Resolver.init(self, .{.kind = .intermediate}).resolve(
          renderer.content);
      }
    }

    processors[index] = (
      try self.associate(
        renderer.content, res.at(hl.node().pos), .{.kind = .final})
    ) orelse {
      seen_poison = true;
      continue;
    };
  }

  for (syntax.tokens) |token| {
    for (hl.renderers) |renderer| {
      if (std.mem.eql(u8, renderer.name.content, token)) break;
    } else {
      self.ctx.logger.MissingTokenHandler(hl.node().pos, token);
      seen_poison = true;
    }
  }

  if (seen_poison) {
    const node = hl.node();
    node.data = .poison;
    return null;
  }

  const opt_text =
    (try self.ctx.types().optional(self.ctx.types().system.text)).?;
  var finder = Types.CallableReprFinder.init(self.ctx.types());
  try finder.pushType(opt_text, "before");
  try finder.pushType(self.ctx.types().system.text, "code");
  const finder_res = try finder.finish(res, false);
  var builder = try Types.SigBuilder.init(
    self.ctx, 2, res, finder_res.needs_different_repr);
  try builder.pushUnwrapped(
    model.Position.intrinsic(), "before", opt_text.predef());
  try builder.pushUnwrapped(
    model.Position.intrinsic(), "code", self.ctx.types().system.text.predef());
  builder.val.primary = 1;
  const builder_res = builder.finish();
  const func = try self.ctx.global().create(model.Function);
  func.* = .{
    .callable   = try builder_res.createCallable(self.ctx.global(), .function),
    .name       = null,
    .data       = .{.hl = .{
      .syntax     = syntax,
      .processors = processors,
    }},
    .defined_at = hl.node().pos,
    .variables  = container,
  };

  return try self.ctx.createValueExpr(
    (try self.ctx.values.funcRef(hl.node().pos, func)).value()
  );
}

/// never creates an Expression because builtins may only occur as node in a
/// definition, where they are handled directly. Returns true iff all
/// components have been resolved. Issues error if called in .keyword or
/// .final stage because that implies it is used outside of a definition.
pub fn tryInterpretBuiltin(
  self : *Interpreter,
  bg   : *model.Node.BuiltinGen,
  stage: Stage,
) nyarna.Error!bool {
  switch (bg.returns) {
    .expr => {},
    .node => |rnode| {
      const expr = (
        try self.associate(rnode, self.ctx.types().@"type"().predef(), stage)
      ) orelse return false;
      bg.returns = .{.expr = expr};
    }
  }

  if (!(try self.tryInterpretLocationsList(&bg.params, stage))) return false;
  switch(stage.kind) {
    .keyword, .final => self.ctx.logger.BuiltinMustBeNamed(bg.node().pos),
    else => {}
  }
  return true;
}

pub fn interpretCallToChain(
  self     : *Interpreter,
  uc       : *model.Node.UnresolvedCall,
  chain_res: Resolver.Chain,
  stage    : Stage,
) nyarna.Error!?*model.Expression {
  const call_ctx =
    try Resolver.CallContext.fromChain(self, uc.target, chain_res);
  switch (call_ctx) {
    .known => |k| {
      var sm = try Parser.Mapper.ToSignature.init(
        self, k.target, k.ns, k.signature);
      if (k.first_arg) |prefix| {
        if (try sm.mapper.map(prefix.pos, .position, .flow)) |cursor| {
          try sm.mapper.push(cursor, prefix);
        }
      }
      for (uc.proto_args, 0..) |*arg, index| {
        const flag: Parser.Mapper.ProtoArgFlag = flag: {
          if (index < uc.first_block_arg) break :flag .flow;
          if (arg.had_explicit_block_config) break :flag .block_with_config;
          break :flag .block_no_config;
        };
        if (try sm.mapper.map(arg.content.pos, arg.kind, flag)) |cursor| {
          if (flag == .block_no_config and sm.mapper.config(cursor) != null) {
            self.ctx.logger.BlockNeedsConfig(arg.content.pos);
          }
          try sm.mapper.push(cursor, arg.content);
        }
      }
      const input = uc.node();
      const res = try sm.mapper.finalize(input.pos);
      input.* = res.*;
      return try self.tryInterpret(input, stage);
    },
    .unknown => return null,
    .poison  => return try self.ctx.createValueExpr(
      try self.ctx.values.poison(uc.node().pos)),
  }
}

const CheckResult = enum {
  success, unfinished, poison,
};

/// interprets the type expressions for the cases. If capture variables are
/// declared, creates them and resolves references to them inside the body.
pub fn ensureMatchTypesPresent(
  self : *Interpreter,
  cases: []model.Node.Match.Case,
  stage: Stage,
) nyarna.Error!CheckResult {
  var res: CheckResult = .success;
  for (cases) |*case| {
    const t = if (
      try self.associate(case.t, self.ctx.types().@"type"().predef(), stage)
    ) |expr| blk: {
      case.t.data = .{.expression = expr};
      const value = try self.ctx.evaluate(expr);
      expr.data = .{.value = value};
      expr.expected_type = try self.ctx.types().valueType(value);
      switch (value.data) {
        .@"type" => |tv| break :blk tv.t.at(value.origin),
        .poison => {
          res = .poison;
          continue;
        },
        else => unreachable,
      }
    } else {
      res = .unfinished;
      continue;
    };

    if (case.established) continue;
    case.established = true;
    // the frame of the case contains the variables of the body, followed by
    // the capture variable, which holds the subject.
    const container = case.content.container.?;
    const mark = try self.markSyms();
    defer self.resetSyms(mark);
    var capture: ?*model.Symbol = null;
    switch (case.variable) {
      .def => |val| {
        const sym = try self.ctx.global().create(model.Symbol);
        sym.* = .{
          .defined_at = val.pos,
          .name       = try self.ctx.global().dupe(u8, val.name),
          .data       = .{.variable = .{
            .spec       = t,
            .container  = container,
            // the final slot is known when the body variables are established.
            .offset     = container.num_values,
            .kind       = .given,
            .template_dependent = case.generated,
          }},
          .level = case.content.root.level,
        };
        case.variable = .{.sym = &sym.data.variable};
        const ns = self.namespace(val.ns);
        if (try ns.tryRegister(self, sym)) capture = sym;
      },
      .sym, .none  => {},
    }
    var frame = FrameCtx{.container = container};
    var resolver = Resolver.init(self, .{
      .kind = .intermediate, .resolve_ctx = stage.resolve_ctx,
    });
    resolver.frame = &frame;
    try resolver.resolve(case.content.root);
    if (capture) |sym| sym.data.variable.offset = container.num_values;
  }
  return res;
}

fn tryInterpretMatchCases(
  self : *Interpreter,
  match: *model.Node.Match,
  stage: Stage,
  builder: *MatchBuilder,
) nyarna.Error!CheckResult {
  var res = try self.ensureMatchTypesPresent(match.cases, stage);
  switch (res) {
    .unfinished, .poison => return res,
    .success => {
      for (match.cases) |case| {
        if (try self.tryInterpret(case.content.root, stage)) |content_expr| {
          case.content.root.data = .{.expression = content_expr};
          if (content_expr.expected_type.isNamed(.poison)) res = .poison;
        } else if (res != .poison) res = .unfinished;
      }
    },
  }

  if (res != .success) return res;

  for (match.cases) |case| {
    const has_var = case.content.capture.len > 0;
    try builder.push(
      &case.t.data.expression.data.value.data.@"type".t,
      case.t.pos,
      case.content.root.data.expression,
      case.content.container.?,
      has_var,
    );
  }
  return CheckResult.success;
}

/// generates the cases for the types that the subject may have and no case
/// accepts, from copies of the `generic` template. The variable that each
/// case has is the capture variable of the template and has the type of the
/// case. This requires the type of the subject, so it may have to wait.
fn expandGenericCases(
  self : *Interpreter,
  match: *model.Node.Match,
  stage: Stage,
) nyarna.Error!CheckResult {
  const generic = match.generic.?;
  switch (try self.ensureMatchTypesPresent(match.cases, stage)) {
    .unfinished => return .unfinished,
    .poison     => return .poison,
    .success    => {},
  }
  const subject_type = (
    try self.probeType(match.subject, stage, false)
  ) orelse return .unfinished;
  if (subject_type.isNamed(.poison)) return .poison;
  const branches =
    try self.allocator().alloc(model.Type, match.cases.len);
  for (match.cases, branches) |case, *dst| {
    dst.* = case.t.data.expression.data.value.data.@"type".t;
  }
  const missing_opt: ?[]model.Type = if (
    IntersectionChecker.isNonIntersectable(subject_type)
  ) blk: {
    // an enum, numeric or dimension type cannot be part of an intersection, so
    // the subject has exactly this type, which a branch for exactly that type
    // accepts (`exact_scalars` in `tryInterpretMatch`). The branches of other
    // such types are dead.
    match.allow_dead_branches = true;
    for (branches) |branch| if (branch.eql(subject_type)) {
      break :blk &.{};
    };
    const only = try self.allocator().alloc(model.Type, 1);
    only[0] = subject_type;
    break :blk only;
  } else try MatchBuilder.uncovered(self.allocator(), subject_type, branches);
  const missing = missing_opt orelse {
    self.ctx.logger.GenericSubjectType(
      &.{subject_type.at(match.subject.pos)});
    match.generic = null;
    return .poison;
  };
  const cases = try self.allocator().alloc(
    model.Node.Match.Case, match.cases.len + missing.len);
  @memcpy(cases[0..match.cases.len], match.cases);
  var copier = self.node_gen;
  copier.fresh_frames = true;
  // the copies are template applications: references to their capture
  // variable make code in them depend on the type of the case.
  copier.level = match.node().level + 1;
  const T = @FieldType(model.Node.Match.Case, "variable");
  for (missing, cases[match.cases.len..]) |t, *case| {
    const capture = try copier.copyVarDefs(generic.capture);
    const container = try self.ctx.global().create(model.VariableContainer);
    container.* = .{.num_values = 0};
    case.* = .{
      .t = try self.genValueNode(
        (try self.ctx.values.@"type"(match.node().pos, t)).value()),
      .content = try self.ctx.values.ast(
        try copier.copy(generic.root), container, &.{}, capture),
      .variable = if (capture.len == 0) .none else T{.def = capture[0]},
      .generated = true,
    };
  }
  match.cases   = cases;
  match.generic = null;
  return .success;
}

fn tryInterpretMatch(
  self : *Interpreter,
  match: *model.Node.Match,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  if (match.generic != null) switch (try self.expandGenericCases(match, stage)) {
    .unfinished => return null,
    .poison     => return try self.poisonExpr(match.node().pos),
    .success    => {},
  };
  var exact_scalars = false;
  // a match inside of a template whose keyword has been executed when the
  // template was defined: the subject depends on a parameter through the
  // capture variable of a conditional, which is only known now.
  if (
    !match.allow_dead_branches and match.node().level != 0 and
    model.Node.containsArgument(match.subject, match.node().level)
  ) match.allow_dead_branches = true;
  if (match.allow_dead_branches) {
    // the subject depends on a parameter of a template, so its type is that of
    // the argument: branches for other types are dead and not interpreted.
    // Their bodies may depend on the argument, too.
    switch (try self.ensureMatchTypesPresent(match.cases, stage)) {
      .unfinished => return null,
      .poison     => {},
      .success    => {
        const subject_type =
          (try self.probeType(match.subject, stage, false)) orelse return null;
        // a subject of a type that cannot be part of an intersection (e.g. an
        // enum) is matched by the branch for exactly that type, all others
        // are dead. If the subject has another type, the branches for such
        // types are dead.
        exact_scalars = IntersectionChecker.isNonIntersectable(subject_type);
        var live: usize = 0;
        for (match.cases) |case| {
          const branch = case.t.data.expression.data.value.data.@"type".t;
          const reachable = if (exact_scalars)
            branch.eql(subject_type)
          else if (IntersectionChecker.isNonIntersectable(branch))
            false
          else MatchBuilder.isReachable(subject_type, branch);
          if (reachable) {
            match.cases[live] = case;
            live += 1;
          }
        }
        match.cases = match.cases[0..live];
        if (exact_scalars and live == 0) {
          self.ctx.logger.UncoveredMatchType(
            &.{subject_type.at(match.node().pos)});
          const expr = try self.ctx.global().create(model.Expression);
          expr.* = .{
            .pos = match.node().pos,
            .data = .poison,
            .expected_type = self.ctx.types().poison(),
          };
          return expr;
        }
      },
    }
  }
  var builder = try MatchBuilder.init(self, match.node().pos, match.cases.len);
  builder.checker.exact_scalars = exact_scalars;
  switch (try self.tryInterpretMatchCases(match, stage, &builder)) {
    .poison => {
      const expr = try self.ctx.global().create(model.Expression);
      expr.* = .{
        .pos = match.node().pos,
        .data = .poison,
        .expected_type = self.ctx.types().poison(),
      };
      return expr;
    },
    .unfinished => return null,
    else        => {}
  }
  const subject_type =
    (try self.probeType(match.subject, stage, false)) orelse return null;
  if (!try builder.checkSubject(subject_type)) {
    const expr = try self.ctx.global().create(model.Expression);
    expr.* = .{
      .pos = match.node().pos,
      .data = .poison,
      .expected_type = self.ctx.types().poison(),
    };
    return expr;
  }
  if (
    try self.associate(
      match.subject,
      (try builder.checker.finish(&builder.builder)).at(match.node().pos),
      stage)
  ) |expr| {
    return try builder.finalize(expr);
  } else return null;
}

/// calculates the input type of the matcher and gives its variable that type,
/// which has to be done before the body is probed or interpreted, since a
/// `generic` branch is instantiated for it. Returns null if it cannot be
/// calculated yet.
pub fn prepareMatcher(
  self   : *Interpreter,
  matcher: *model.Node.Matcher,
  stage  : Stage,
) nyarna.Error!?model.Type {
  const input_type = (
    try self.matcherInputType(matcher, stage)
  ) orelse return null;
  matcher.variable.spec = input_type.at(matcher.node().pos);
  return input_type;
}

/// the type that a matcher accepts: the one given as `input`, or the
/// intersection of the types of its cases. Returns null if it cannot be
/// calculated yet.
fn matcherInputType(
  self   : *Interpreter,
  matcher: *model.Node.Matcher,
  stage  : Stage,
) nyarna.Error!?model.Type {
  if (matcher.input_type) |t| return t;
  if (
    (try self.ensureMatchTypesPresent(matcher.body.cases, stage)) != .success
  ) return null;
  const poison = self.ctx.types().poison();
  const generic = matcher.body.generic;
  const given: ?model.Type = if (matcher.input) |node| blk: {
    const expr = (
      try self.associate(node, self.ctx.types().@"type"().predef(), stage)
    ) orelse return null;
    switch ((try self.ctx.evaluate(expr)).data) {
      .@"type" => |tv| break :blk tv.t,
      else     => break :blk poison,
    }
  } else null;
  const branches = try self.allocator().alloc(
    model.Type, matcher.body.cases.len);
  for (matcher.body.cases, branches) |case, *dst| {
    dst.* = case.t.data.expression.data.value.data.@"type".t;
  }
  const result: model.Type = if (generic) |gen| blk: {
    const input = given orelse {
      self.ctx.logger.GenericNeedsInput(gen.root.pos);
      break :blk poison;
    };
    if (input.isNamed(.poison)) break :blk poison;
    const left = try MatchBuilder.uncovered(self.allocator(), input, branches);
    if (left == null or left.?.len == 0) {
      self.ctx.logger.GenericNeverUsed(gen.root.pos);
      break :blk poison;
    }
    break :blk input;
  } else blk: {
    var builder = try Types.IntersectionBuilder.init(
      matcher.body.cases.len, self.allocator());
    var checker = IntersectionChecker.init(self, true);
    var seen_failed = false;
    for (matcher.body.cases) |case| {
      const val = case.t.data.expression.data.value;
      if (!(try checker.push(&builder, &val.data.@"type".t, val.origin))) {
        seen_failed = true;
      }
    }
    const inferred = if (seen_failed) poison else try checker.finish(&builder);
    if (given) |input| {
      if (
        !inferred.isNamed(.poison) and !input.isNamed(.poison) and
        !input.eql(inferred)
      ) {
        self.ctx.logger.MatcherInputMismatch(&.{
          input.at(matcher.input.?.pos), inferred.at(matcher.node().pos)});
        break :blk poison;
      }
      break :blk input;
    }
    break :blk inferred;
  };
  matcher.input_type = result;
  return result;
}

pub fn tryPregenMatcherFunc(
  self    : *Interpreter,
  matcher : *model.Node.Matcher,
  ret_type: model.Type,
  stage   : Stage,
) !?*model.Function {
  if (matcher.pregen) |pregen| return pregen;
  const input_type = (
    try self.prepareMatcher(matcher, stage)
  ) orelse return null;
  if (input_type.isNamed(.poison)) return null;

  var finder = Types.CallableReprFinder.init(self.ctx.types());
  try finder.pushType(input_type, matcher.variable.sym().name);
  const finder_res = try finder.finish(ret_type, false);
  var builder = try Types.SigBuilder.init(
    self.ctx, 1, ret_type, finder_res.needs_different_repr);
  try builder.pushUnwrapped(
    matcher.node().pos, matcher.variable.sym().name, matcher.variable.spec);
  builder.val.primary = 0;
  const builder_res = builder.finish();

  const ret = try self.ctx.global().create(model.Function);
  ret.* = .{
    .callable   =
      try builder_res.createCallable(self.ctx.global(), .function),
    .name       = null,
    .defined_at = matcher.node().pos,
    .data       = .{.ny = undefined},
    .variables  = matcher.container,
  };
  matcher.pregen = ret;
  return ret;
}

pub fn tryInterpretMatcher(
  self   : *Interpreter,
  matcher: *model.Node.Matcher,
  stage  : Stage,
) nyarna.Error!?*model.Function {
  if (matcher.pregen == null) {
    // the type of the subject must be known before the body is probed, since
    // a `generic` branch is instantiated for it.
    const input_type = (
      try self.prepareMatcher(matcher, stage)
    ) orelse return null;
    if (input_type.isNamed(.poison)) {
      matcher.node().data = .poison;
      return null;
    }
  }
  const pregen_func = if (matcher.pregen) |pregen| pregen else (
    if (try self.probeType(matcher.body.node(), stage, false)) |body_type| (
      if (body_type.isNamed(.poison)) {
        matcher.node().data = .poison;
        return null;
      } else (
        try self.tryPregenMatcherFunc(
          matcher, try self.inferredReturnType(body_type), stage)
      ) orelse return null
    ) else return null
  );

  if (matcher.body.generic != null) {
    switch (try self.expandGenericCases(matcher.body, stage)) {
      .unfinished => return null,
      .poison => {
        matcher.node().data = .poison;
        return null;
      },
      .success => {},
    }
  }
  var mb = try MatchBuilder.init(
    self, matcher.body.node().pos, matcher.body.cases.len);
  const match_expr = switch (
    try self.tryInterpretMatchCases(matcher.body, stage, &mb)
  ) {
    .poison => blk: {
      const expr = try self.ctx.global().create(model.Expression);
      expr.* = .{
        .pos = matcher.node().pos,
        .data = .poison,
        .expected_type = self.ctx.types().poison(),
      };
      break :blk expr;
    },
    .unfinished => return null,
    else        => if (
      try self.associate(matcher.body.subject, matcher.variable.spec, stage)
    ) |expr| (
      try mb.finalize(expr)
    ) else return null,
  };

  pregen_func.data.ny.body = match_expr;
  return pregen_func;
}

fn tryInterpretUCall(
  self : *Interpreter,
  uc   : *model.Node.UnresolvedCall,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const resolver = Resolver.init(self, stage);
  const res = try resolver.resolveChain(uc.target);
  return self.interpretCallToChain(uc, res, stage);
}

fn tryInterpretVarargs(
  self : *Interpreter,
  va   : *model.Node.Varargs,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var seen_poison = false;
  var seen_unfinished = false;
  for (va.content.items) |item| {
    const t = if (item.direct) va.t.typedef() else va.t.inner;
    if (
      try self.associate(item.node, .{.t = t, .pos = va.spec_pos}, stage)
    ) |expr| {
      if (expr.expected_type.isNamed(.poison)) seen_poison = true;
      item.node.data = .{.expression = expr};
    } else seen_unfinished = true;
  }
  if (seen_unfinished) {
    return if (stage.kind == .keyword or stage.kind == .final)
      try self.ctx.createValueExpr(
        try self.ctx.values.poison(va.node().pos))
    else null;
  } else if (seen_poison) {
    return try self.ctx.createValueExpr(
      try self.ctx.values.poison(va.node().pos));
  }
  const items = try self.ctx.global().alloc(
    model.Expression.Varargs.Item, va.content.items.len);
  for (va.content.items, 0..) |item, index| {
    items[index] =
      .{.direct = item.direct, .expr = item.node.data.expression};
  }

  const vexpr = try self.ctx.global().create(model.Expression);
  vexpr.* = .{
    .pos  = va.node().pos,
    .data = .{.varargs = .{
      .items = items,
    }},
    .expected_type = va.t.typedef(),
  };
  return vexpr;
}

fn tryInterpretVarmap(
  self : *Interpreter,
  vm   : *model.Node.Varmap,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var seen_poison = false;
  var seen_unfinished = false;
  for (vm.content.items) |item| {
    switch (item.key) {
      .node => |node| {
        if (
          try self.associate(node, .{.t = vm.t.key, .pos = vm.spec_pos}, stage)
        ) |expr| {
          if (expr.expected_type.isNamed(.poison)) seen_poison = true;
          node.data = .{.expression = expr};
        } else seen_unfinished = true;
        if (
          try self.associate(
            item.value, .{.t = vm.t.value, .pos = vm.spec_pos}, stage)
        ) |expr| {
          if (expr.expected_type.isNamed(.poison)) seen_poison = true;
          item.value.data = .{.expression = expr};
        } else seen_unfinished = true;
      },
      .direct => {
        if (
          try self.associate(
            item.value, .{.t = vm.t.typedef(), .pos = vm.spec_pos}, stage)
        ) |expr| {
          if (expr.expected_type.isNamed(.poison)) seen_poison = true;
          item.value.data = .{.expression = expr};
        } else seen_unfinished = true;
      }
    }
  }
  if (seen_unfinished) {
    return if (stage.kind == .keyword or stage.kind == .final)
      try self.ctx.createValueExpr(
        try self.ctx.values.poison(vm.node().pos))
    else null;
  } else if (seen_poison) {
    return try self.ctx.createValueExpr(
      try self.ctx.values.poison(vm.node().pos));
  }
  const items = try self.ctx.global().alloc(
    model.Expression.Varmap.Item, vm.content.items.len);
  for (vm.content.items, 0..) |item, index| {
    items[index] = switch (item.key) {
      .node => |key_node| .{
        .key   = .{.expr = key_node.data.expression},
        .value = item.value.data.expression,
      },
      .direct => .{.key = .direct, .value = item.value.data.expression},
    };
  }

  const vexpr = try self.ctx.global().create(model.Expression);
  vexpr.* = .{
    .pos  = vm.node().pos,
    .data = .{.varmap = .{
      .items = items,
    }},
    .expected_type = vm.t.typedef(),
  };
  return vexpr;
}

fn tryInterpretVarTypeSetter(
  self : *Interpreter,
  vs   : *model.Node.VarTypeSetter,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  if (try self.tryInterpret(vs.content, stage)) |expr| {
    vs.v.spec = expr.expected_type.at(expr.pos);
    return expr;
  } else return null;
}

const TypeResult = union(enum) {
  finished  : model.Type,
  unfinished: model.Type,
  expression: *model.Expression,
  unavailable, failed,
};

/// the result of `tryGetType` for an expression. If its value is known, it
/// must be a type (or poison, for which an error has been logged already).
fn typeExpression(
  self: *Interpreter,
  node: *model.Node,
  expr: *model.Expression,
) TypeResult {
  if (expr.data == .value) switch (expr.data.value.data) {
    .@"type", .poison => {},
    .funcref => {
      self.ctx.logger.NotAType(node.pos);
      node.data = .poison;
      return TypeResult.failed;
    },
    else => {
      self.ctx.logger.ExpectedExprOfTypeXGotY(&.{
        expr.expected_type.at(expr.pos), self.ctx.types().@"type"().predef(),
      });
      node.data = .poison;
      return TypeResult.failed;
    },
  };
  return TypeResult{.expression = expr};
}

fn tryGetType(
  self : *Interpreter,
  node : *model.Node,
  stage: Stage,
) !TypeResult {
  while (true) switch (node.data) {
    .unresolved_symref => |*usym| {
      // symbols that are established already are found in the namespace, the
      // context only knows the definitions that are not finished.
      if (self.namespace(usym.ns).lookup(usym.name, node.level)) |sym| {
        node.data = .{.resolved_symref = .{
          .ns = usym.ns, .sym = sym, .name_pos = usym.namePos(),
        }};
        continue;
      }
      if (stage.resolve_ctx) |ctx| {
        switch (try ctx.resolveSymbol(self, usym)) {
          // a function cannot be used as type, whether it is finished or not.
          .unfinished_function => {
            self.ctx.logger.NotAType(node.pos);
            node.data = .poison;
            return TypeResult.failed;
          },
          .unfinished_record => |t| return TypeResult{.unfinished = t},
          .unfinished_variable => |t| return TypeResult{.unfinished = t},
          .unfinished_type => |t| return TypeResult{.unfinished = t},
          .unknown => if (stage.kind == .keyword or stage.kind == .final) {
            self.ctx.logger.UnknownSymbol(node.pos, usym.name);
            node.data = .poison;
            return TypeResult.failed;
          } else return TypeResult.unavailable,
          .poison => {
            node.data = .poison;
            return TypeResult.failed;
          },
          .variable => |v| {
            if (
              self.ctx.types().lesserEqual(
                v.spec.t, self.ctx.types().@"type"())
            ) {
              const expr = try self.ctx.global().create(model.Expression);
              expr.* = .{
                .pos  = node.pos,
                .data = .{.var_retrieval = .{
                  .variable = v,
                }},
                .expected_type = self.ctx.types().@"type"(),
              };
              return TypeResult{.expression = expr};
            } else {
              self.ctx.logger.ExpectedExprOfTypeXGotY(&.{
                v.spec, self.ctx.types().@"type"().predef(),
              });
              return TypeResult.failed;
            }
          },
        }
      } else if (
        try self.associate(node, self.ctx.types().@"type"().predef(), stage)
      ) |expr| {
        return self.typeExpression(node, expr);
      } else return TypeResult.unavailable;
    },
    .expression => |expr| return self.typeExpression(node, expr),
    .resolved_symref => |*rs| {
      // a function is never a type.
      if (rs.sym.data == .func) {
        self.ctx.logger.NotAType(node.pos);
        node.data = .poison;
        return TypeResult.failed;
      }
      return if (
        try self.associate(node, self.ctx.types().@"type"().predef(), stage)
      ) |expr| self.typeExpression(node, expr) else TypeResult.unavailable;
    },
    else => if (
      try self.associate(node, self.ctx.types().@"type"().predef(), stage)
    ) |expr| {
      return self.typeExpression(node, expr);
    } else return TypeResult.unavailable,
  };
}

/// try to generate a structural type with one inner type.
fn tryGenUnary(
           self         : *Interpreter,
  comptime name         : []const u8,
  comptime register_name: []const u8,
  comptime error_name   : []const u8,
           input        : anytype,
           stage        : Stage,
) nyarna.Error!?*model.Expression {
  const inner = switch (try self.tryGetType(input.inner, stage)) {
    .finished   => |t| t,
    .unfinished => |t| t,
    .expression => |expr| blk: {
      switch (expr.data) {
        .value => |val| switch (val.data) {
          .@"type" => |*tv| break :blk tv.t,
          .poison  => return try self.ctx.createValueExpr(
            try self.ctx.values.poison(input.node().pos)),
          else => unreachable,
        },
        else => {
          const ret = try self.ctx.global().create(model.Expression);
          ret.* = .{
            .pos  = input.node().pos,
            .data = @unionInit(model.Expression.Data, "tg_" ++ name, .{
              .inner = expr,
            }),
            .expected_type = self.ctx.types().@"type"(),
          };
          return ret;
        }
      }
    },
    .unavailable => return null,
    .failed      => return try self.ctx.createValueExpr(
      try self.ctx.values.poison(input.node().pos)),
  };
  const ret: *model.Value = if (input.generated) |target| blk: {
    target.* = @unionInit(model.Type.Structural, name, .{.inner = inner});
    if (try @field(nyarna.Types, register_name)(self.ctx.types(),
        &@field(target.*, name))) {
      const t = model.Type{.structural = target};
      break :blk (try self.ctx.values.@"type"(input.node().pos, t)).value();
    } else {
      @field(errors.Handler, error_name)(self.ctx.logger,
        &[_]model.SpecType{inner.at(input.inner.pos)});
      break :blk try self.ctx.values.poison(input.node().pos);
    }
  } else try self.ctx.unaryTypeVal(
    name, input.node().pos, inner, input.inner.pos, error_name);
  return try self.ctx.createValueExpr(ret);
}

fn tryGenConcat(
  self : *Interpreter,
  gc   : *model.Node.tg.Concat,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  return self.tryGenUnary(
    "concat", "registerConcat", "InvalidInnerConcatType", gc, stage);
}

/// prepares a value given to `Enum`, which accepts enum literals as well as
/// text that has not been given in verse. An enum literal is handled like the
/// text it consists of. Text given in verse is not accepted since it is not an
/// enum literal, in which case an error is logged and the node is poisoned.
fn prepareEnumValue(self: *Interpreter, node: *model.Node) void {
  switch (node.data) {
    .literal => |*l| switch (l.kind) {
      .enum_literal => l.kind = .text,
      .text => if (l.verse) {
        self.ctx.logger.ExpectedEnumLiteral(node.pos);
        node.data = .poison;
      },
      .space => {},
    },
    else => {},
  }
}

fn tryGenEnum(
  self : *Interpreter,
  ge   : *model.Node.tg.Enum,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  // bootstrapping for system.ny
  const no_identifier =
    std.mem.eql(u8, ".std.system", ge.node().pos.source.locator.repr);

  var result = try self.tryProcessVarargs(
    ge.values, if (no_identifier) (
      self.ctx.types().literal()
    ) else self.ctx.types().system.identifier, stage);

  var builder = try Types.EnumBuilder.init(self.ctx, ge.node().pos);

  for (ge.values) |item| {
    if (item.direct) {
      switch (item.node.data.expression.data.value.data) {
        .poison => {},
        .list => |*list| for (list.content.items) |child| {
          try builder.add(child.data.text.content, child.origin);
        },
        else => unreachable,
      }
    } else {
      self.prepareEnumValue(item.node);
      const expr = (
        try self.associate(
          item.node, self.ctx.types().literal().predef(), stage)
      ) orelse {
        if (result.kind != .poison) result.kind = .failed;
        continue;
      };
      const value = try self.ctx.evaluate(expr);
      switch (value.data) {
        .poison => result.kind = .poison,
        .text => |*text| try builder.add(text.content, value.origin),
        else => unreachable,
      }
      expr.data = .{.value = value};
      item.node.data = .{.expression = expr};
    }
  }
  switch (result.kind) {
    .poison  => return try self.ctx.createValueExpr(
      try self.ctx.values.poison(ge.node().pos)),
    .failed  => return null,
    .success => {
      const t = builder.finish().typedef();
      return try self.ctx.createValueExpr(
        (try self.ctx.values.@"type"(ge.node().pos, t)).value());
    },
  }
}

const VarargsProcessResult = struct {
  const Kind = enum{success, failed, poison};
  kind: Kind,
  /// the maximum number of value that can be produced. Sum of the number of
  /// children in direct items that can be interpreted, plus number of
  /// non-direct items.
  max: usize,
};

fn tryProcessVarargs(
  self      : *Interpreter,
  items     : []model.Node.Varargs.Item,
  inner_type: model.Type,
  stage     : Stage,
) nyarna.Error!VarargsProcessResult {
  const list_type = (try self.ctx.types().list(inner_type)).?;
  var failed_some = false;
  var poison = false;
  var count: usize = 0;
  for (items) |item| {
    if (item.direct) {
      const expr = (
        try self.associate(item.node, list_type.predef(), stage)
      ) orelse {
        failed_some = true;
        continue;
      };
      const value = try self.ctx.evaluate(expr);
      switch (value.data) {
        .poison => poison = true,
        .list => |*list| count += list.content.items.len,
        else => unreachable,
      }
      expr.data = .{.value = value};
      item.node.data = .{.expression = expr};
    } else count += 1;
  }
  return VarargsProcessResult{
    .max = count,
    .kind = if (poison) (
      VarargsProcessResult.Kind.poison
    ) else if (failed_some) (
      VarargsProcessResult.Kind.failed
    ) else .success,
  };
}

fn tryGenIntersection(
  self : *Interpreter,
  gi   : *model.Node.tg.Intersection,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var result =
    try self.tryProcessVarargs(gi.types, self.ctx.types().@"type"(), stage);

  var builder = try Types.IntersectionBuilder.init(
    result.max + 1, self.allocator());
  var checker = IntersectionChecker.init(self, false);

  for (gi.types) |item| {
    if (item.direct) {
      const val = item.node.data.expression.data.value;
      switch (val.data) {
        .list => |*list| {
          for (list.content.items) |list_item| {
            _ = try checker.push(
              &builder, &list_item.data.@"type".t, list_item.origin);
          }
        },
        .poison => result.kind = .poison,
        else => unreachable,
      }
    } else {
      const inner = switch (try self.tryGetType(item.node, stage)) {
        .finished   => |t| t,
        .unfinished => |t| t,
        .expression => |expr| switch (
          (try self.ctx.evaluate(expr)).data
        ) {
          .@"type" => |*tv| blk: {
            expr.data = .{.value = tv.value()};
            item.node.data = .{.expression = expr};
            break :blk tv.t;
          },
          .poison => {
            if (result.kind != .poison) result.kind = .failed;
            continue;
          },
          else => unreachable,
        },
        .unavailable => {
          if (result.kind != .poison) result.kind = .failed;
          continue;
        },
        .failed => {
          result.kind = .poison;
          continue;
        },
      };

      // needed because inner goes out of scope
      const inner_alloc = try self.allocator().create(model.Type);
      inner_alloc.* = inner;
      _ = try checker.push(&builder, inner_alloc, item.node.pos);
    }
  }
  switch (result.kind) {
    .poison  => return try self.ctx.createValueExpr(
      try self.ctx.values.poison(gi.node().pos)),
    .failed  => return null,
    .success => {
      if (checker.scalar) |*found_scalar| {
        try builder.push(
          @as([*]const model.Type, @ptrCast(&found_scalar.t))[0..1]
        );
      }
      const t = try builder.finish(self.ctx.types());
      return try self.ctx.createValueExpr(
        (try self.ctx.values.@"type"(gi.node().pos, t)).value());
    }
  }
}

fn tryGenList(
  self : *Interpreter,
  gl   : *model.Node.tg.List,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  return self.tryGenUnary(
    "list", "registerList", "InvalidInnerListType", gl, stage);
}

fn tryGenMap(
  self : *Interpreter,
  gm   : *model.Node.tg.HashMap,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var inner_t: [2]model.SpecType = undefined;
  var inner_e = [2]?*model.Expression{null, null};
  var seen_poison = false;
  var seen_unfinished = false;
  var seen_expr = false;
  for ([_]*model.Node{gm.key, gm.value}, 0..) |item, index| {
    inner_t[index] = switch (try self.tryGetType(item, stage)) {
      .finished, .unfinished => |t| t.at(item.pos),
      .expression => |expr| blk: {
        inner_e[index] = expr;
        switch (expr.data) {
          .value => |val| switch (val.data) {
            .@"type" => |tv| break :blk tv.t.at(item.pos),
            .poison  => {
              seen_poison = true;
              continue;
            },
            else => unreachable,
          },
          else => {
            seen_expr = true;
            continue;
          },
        }
      },
      .unavailable => {
        seen_unfinished = true;
        continue;
      },
      .failed => {
        seen_poison = true;
        continue;
      }
    };
  }
  if (seen_poison) {
    return try self.ctx.createValueExpr(
      try self.ctx.values.poison(gm.node().pos));
  } else if (seen_unfinished) return null;

  if (seen_expr) {
    for (&inner_e, 0..) |*target, index| {
      if (target.* == null) target.* = try self.ctx.createValueExpr((
          try self.ctx.values.@"type"(inner_t[index].pos, inner_t[index].t)
      ).value());
    }
    const expr = try self.ctx.global().create(model.Expression);
    expr.* = .{
      .pos  = gm.node().pos,
      .data = .{.tg_map = .{
        .key   = inner_e[0].?,
        .value = inner_e[1].?,
      }},
      .expected_type = self.ctx.types().@"type"(),
    };
    return expr;
  }

  const ret = if (gm.generated) |target| blk: {
    target.* = .{.hashmap = .{
      .key   = inner_t[0].t,
      .value = inner_t[1].t,
    }};
    if (try self.ctx.types().registerHashMap(&target.hashmap)) {
      break :blk (
        try self.ctx.values.@"type"(gm.node().pos, target.typedef())
      ).value();
    } else {
      self.ctx.logger.InvalidMappingKeyType(inner_t[0..1]);
      break :blk try self.ctx.values.poison(gm.node().pos);
    }
  } else if (try self.ctx.types().hashMap(inner_t[0].t, inner_t[1].t)) |t|
    (try self.ctx.values.@"type"(gm.node().pos, t)).value()
  else blk: {
    self.ctx.logger.InvalidMappingKeyType(inner_t[0..1]);
    break :blk try self.ctx.values.poison(gm.node().pos);
  };
  return try self.ctx.createValueExpr(ret);
}

fn tryGenDimension(
  self : *Interpreter,
  gd   : *model.Node.tg.Dimension,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var builder = try Types.DimensionBuilder.init(
    self.ctx, self.allocator(), gd.node().pos);
  var seen_poison = false;
  var seen_unfinished = false;
  var iter = gd.suffixes.items.iterator();
  while (iter.next()) |entry| {
    const value = switch (entry.value_ptr.*.data) {
      .ast => |*ast| blk: {
        const expr = (try self.associate(
          ast.root, self.ctx.types().literal().predef(), stage)
        ) orelse {
          seen_unfinished = true;
          continue;
        };
        const val = try self.ctx.evaluate(expr);
        entry.value_ptr.* = val;
        break :blk val;
      },
      else => entry.value_ptr.*,
    };
    switch (value.data) {
      .text => |*text| switch (
        Parser.LiteralNumber.from(text.content)
      ) {
        .too_large => {
          self.ctx.logger.NumberTooLarge(value.origin, text.content);
          value.data = .poison;
        },
        .invalid => {
          self.ctx.logger.InvalidNumber(value.origin, text.content);
          value.data = .poison;
        },
        .success => |num| try builder.unit(
          value.origin, num, entry.key_ptr.*.data.text.content),
      },
      .poison => {
        seen_poison = true;
      },
      else => unreachable,
    }
  }
  if (seen_unfinished) {
    builder.abort();
    return null;
  }
  if (seen_poison) {
    builder.abort();
    return try self.ctx.createValueExpr(
      try self.ctx.values.poison(gd.node().pos));
  }
  return try self.ctx.createValueExpr((try self.ctx.values.@"type"(
    gd.node().pos, builder.finish().typedef())).value());
}

const RoundingArg = union(enum) {
  policy: model.RoundingPolicy,
  unfinished,
  poison,
};

/// interprets the given node as RoundingPolicy. Before system.ny has been
/// loaded, the RoundingPolicy enum is not available, so the node is then
/// interpreted as literal naming the policy.
fn roundingPolicyArg(
  self : *Interpreter,
  node : *model.Node,
  stage: Stage,
) nyarna.Error!RoundingArg {
  const types = self.ctx.types();
  const target = if (types.system_loaded) (
    types.system.rounding_policy
  ) else types.literal();
  const expr = (
    try self.associate(node, target.predef(), stage)
  ) orelse return .unfinished;
  node.data = .{.expression = expr};
  const name = switch ((try self.ctx.evaluate(expr)).data) {
    .poison => return .poison,
    .@"enum" => |*ev| ev.t.values.entries.items(.key)[ev.index],
    .text    => |*txt| txt.content,
    else     => unreachable,
  };
  return if (std.meta.stringToEnum(model.RoundingPolicy, name)) |p| .{
    .policy = p,
  } else blk: {
    self.ctx.logger.UnknownSymbol(expr.pos, name);
    break :blk .poison;
  };
}

fn tryGenNumeric(
  self : *Interpreter,
  gn   : *model.Node.tg.Numeric,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const base_expr = (
    try self.associate(gn.base, self.ctx.types().@"type"().predef(), stage)
  ) orelse return null;
  const dimension = switch ((try self.ctx.evaluate(base_expr)).data) {
    .@"type" => |tv| switch (tv.t) {
      .named => |named| switch (named.data) {
        .dimension => |*d| d,
        else => null,
      },
      .structural => null,
    } orelse {
      self.ctx.logger.NotADimension(&.{tv.t.at(base_expr.pos)});
      return try self.ctx.createValueExpr(
        try self.ctx.values.poison(gn.node().pos));
    },
    .poison => return try self.ctx.createValueExpr(
      try self.ctx.values.poison(gn.node().pos)),
    else => unreachable,
  };

  var builder = try Types.NumericBuilder.init(
    self.ctx, gn.node().pos, dimension);
  var seen_poison = false;
  var seen_unfinished = false;
  for ([_]?*model.Node{gn.min, gn.max, gn.exp}, 0..) |e, index| if (e) |item| {
    if (
      try self.associate(
        item, self.ctx.types().literal().predef(), stage)
    ) |expr| {
      item.data = .{.expression = expr};
      const value = try self.ctx.evaluate(expr);
      switch (value.data) {
        .poison => seen_poison = true,
        .text => |*txt| switch (Parser.LiteralNumber.from(txt.content)) {
          .invalid => {
            self.ctx.logger.InvalidNumber(expr.pos, txt.content);
            seen_poison = true;
          },
          .too_large => {
            self.ctx.logger.NumberTooLarge(expr.pos, txt.content);
            seen_poison = true;
          },
          .success => |parsed| switch (index) {
            0 => builder.min(parsed, expr.pos),
            1 => builder.max(parsed, expr.pos),
            2 => builder.exp(parsed, expr.pos),
            else => unreachable,
          },
        },
        else => unreachable,
      }
    } else seen_unfinished = true;
  };
  if (gn.rounding) |item| {
    switch (try self.roundingPolicyArg(item, stage)) {
      .unfinished => seen_unfinished = true,
      .poison     => seen_poison = true,
      .policy     => |p| builder.rounding(p, item.pos),
    }
  }

  if (seen_unfinished) {
    builder.abort();
    return null;
  }
  const ret = if (seen_poison) blk: {
    builder.abort();
    break :blk null;
  } else builder.finish();
  if (ret) |numeric| {
    return try self.ctx.createValueExpr((try self.ctx.values.@"type"(
      gn.node().pos, numeric.typedef())).value());
  } else return try self.ctx.createValueExpr(
    try self.ctx.values.poison(gn.node().pos));
}

fn tryGenOptional(
  self : *Interpreter,
  go   : *model.Node.tg.Optional,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  return self.tryGenUnary(
    "optional", "registerOptional", "InvalidInnerOptionalType", go, stage);
}

fn ensureIsType(
  self: *Interpreter,
  expr: *model.Expression,
) bool {
  if (
    switch (expr.expected_type) {
      .named => |named| switch (named.data) {
        .poison  => return false,
        .@"type" => true,
        else => false,
      },
      .structural => |struc| switch (struc.*) {
        .callable => |*call| call.kind == .type,
        else => false,
      },
    }
  ) return true else {
    self.ctx.logger.ExpectedExprOfTypeXGotY(&.{
      expr.expected_type.at(expr.pos), self.ctx.types().@"type"().predef()
    });
    expr.data = .poison;
    expr.expected_type = self.ctx.types().poison();
    return false;
  }
}

fn tryGenSequence(
  self : *Interpreter,
  gs   : *model.Node.tg.Sequence,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  var failed_some = false;
  var seen_poison = false;
  for ([_]?*model.Node{gs.direct, gs.auto}) |cur| {
    if (cur) |node| {
      const expr = switch (try self.tryGetType(node, stage)) {
        .finished, .unfinished => |t| try self.ctx.createValueExpr(
          (try self.ctx.values.@"type"(node.pos, t)).value()),
        .expression  => |expr| expr,
        .unavailable => {
          failed_some = true;
          continue;
        },
        .failed => {
          seen_poison = true;
          node.data = .poison;
          continue;
        }
      };
      if (!self.ensureIsType(expr)) seen_poison = true;
      node.data = .{.expression = expr};
    }
  }
  const list_type = (try self.ctx.types().list(self.ctx.types().@"type"())).?;
  for (gs.inner) |item| {
    const expr = if (item.direct) blk: {
      if (
        try self.associate(item.node, list_type.predef(), stage)
      ) |expr| break :blk expr;
      failed_some = true;
      continue;
    } else blk: {
      const inner = switch (try self.tryGetType(item.node, stage)) {
        .finished, .unfinished => |t| try self.ctx.createValueExprWithType(
          (try self.ctx.values.@"type"(item.node.pos, t)).value(),
          self.ctx.types().@"type"()),
        .expression  => |expr| expr,
        .unavailable => {
          failed_some = true;
          continue;
        },
        .failed => {
          seen_poison = true;
          continue;
        }
      };
      if (!self.ensureIsType(inner)) seen_poison = true;
      break :blk inner;
    };
    item.node.data = .{.expression = expr};
  }

  if (failed_some) return null;
  if (seen_poison) {
    const expr = try self.ctx.global().create(model.Expression);
    expr.* = .{
      .pos           = gs.node().pos,
      .data          = .poison,
      .expected_type = self.ctx.types().poison(),
    };
    return expr;
  }
  if (gs.generated) |gen| {
    var builder = Types.SequenceBuilder.init(
      self.ctx.types(), self.allocator(), true);
    if (gs.direct) |input| {
      const value = try self.ctx.evaluate(input.data.expression);
      switch (value.data) {
        .poison  => {},
        .@"type" => |tv| {
          const st = tv.t.at(value.origin);
          const res = try builder.push(st, true);
          res.report(st, self.ctx.logger);
        },
        else => unreachable,
      }
    }
    for (gs.inner) |item| {
      const value =
        try self.ctx.evaluate(item.node.data.expression);
      switch (value.data) {
        .poison => {},
        .list => |*lst| {
          std.debug.assert(item.direct);
          for (lst.content.items) |inner| {
            const t = inner.data.@"type".t.at(inner.origin);
            const res = try builder.push(t, false);
            res.report(t, self.ctx.logger);
          }
        },
        .@"type" => |tv| {
          std.debug.assert(!item.direct);
          const st = tv.t.at(value.origin);
          const res = try builder.push(st, false);
          res.report(st, self.ctx.logger);
        },
        else => unreachable,
      }
    }
    const auto_t: ?model.SpecType = if (gs.auto) |auto| blk: {
      const value = try self.ctx.evaluate(auto.data.expression);
      switch (value.data) {
        .poison  => break :blk null,
        .@"type" => |tv| break :blk tv.t.at(auto.pos),
        else => unreachable,
      }
    } else null;
    gen.* = .{.sequence = undefined};
    const res = try builder.finish(auto_t, &gen.sequence);
    res.report(auto_t, self.ctx.logger);
    return try self.ctx.createValueExpr(
      (try self.ctx.values.@"type"(gs.node().pos, res.t)).value());
  } else {
    var inner: std.ArrayList(model.Expression.Varargs.Item) = .empty;
    for (gs.inner) |item| {
      try inner.append(self.ctx.global(),
        .{.direct = item.direct, .expr = item.node.data.expression});
    }
    const expr = try self.ctx.global().create(model.Expression);
    expr.* = .{
      .pos           = gs.node().pos,
      .expected_type = self.ctx.types().@"type"(),
      .data          = .{.tg_sequence = .{
        .direct = if (gs.direct) |direct| direct.data.expression else null,
        .inner  = inner.items,
        .auto   = if (gs.auto) |auto| auto.data.expression else null,
      }},
    };
    return expr;
  }
}

fn tryGenPrototype(
  self : *Interpreter,
  gp   : *model.Node.tg.Prototype,
  stage: Stage,
) nyarna.Error!bool {
  if (!(try self.tryInterpretLocationsList(&gp.params, stage))) return false;
  switch(stage.kind) {
    .keyword, .final => self.ctx.logger.BuiltinMustBeNamed(gp.node().pos),
    else => {}
  }
  return true;
}

const EmbedsMap = std.HashMapUnmanaged(
  model.Type, usize, model.Type.HashContext,
  std.hash_map.default_max_load_percentage);

fn addEmbeds(
  self  : *Interpreter,
  embeds: *EmbedsMap,
  spec  : model.SpecType,
  offset: usize,
) std.mem.Allocator.Error!void {
  const res = try embeds.getOrPut(self.allocator(), spec.t);
  if (!res.found_existing) {
    if (spec.t.isNamed(.record)) {
      for (spec.t.named.data.record.embeds) |inner| {
        try self.addEmbeds(embeds, inner.t.typedef().at(spec.pos), offset + 1);
      }
      res.value_ptr.* = embeds.count() - 1 - offset;
    } else {
      self.ctx.logger.InvalidEmbed(&.{spec});
    }
  }
}

fn tryGenRecord(
  self : *Interpreter,
  gr   : *model.Node.tg.Record,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  if (gr.generated == null) if (self.cur_expansion) |ex| {
    const here = gr.node().pos;
    if (
      here.source == ex.pos.source and
      here.start.byte_offset == ex.pos.start.byte_offset and
      here.end.byte_offset == ex.pos.end.byte_offset
    ) {
      // this record is the result of the macro expansion. It is created now so
      // that recursive calls of the macro within its fields can refer to it.
      const named = try self.ctx.global().create(model.Type.Named);
      named.* = .{
        .at   = here,
        .name = if (ex.name) |n| .{.display = n} else .none,
        .data = .{.record = model.Type.Record.pending},
      };
      gr.generated = named;
      if (ex.memo) |memo| memo.items[ex.index].generated = named;
    }
  };
  var failed_parts = false;
  var abstract = false;
  if (gr.abstract) |anode| if (
    try self.interpretWithTargetScalar(
      anode, self.ctx.types().system.boolean.predef(), stage)
  ) |expr| {
    anode.data = .{.expression = expr};
    const value = try self.ctx.evaluate(expr);
    expr.data = .{.value = value};
    switch (value.data) {
      .poison  => {},
      .@"enum" => |*e| abstract = e.index == 1,
      else     => unreachable,
    }
  };

  var seen_poison = false;
  var embeds = EmbedsMap{};

  const list_type = (try self.ctx.types().list(self.ctx.types().@"type"())).?;
  for (gr.embed) |item| {
    if (item.direct) {
      if (
        try self.associate(item.node, list_type.predef(), stage)
      ) |expr| {
        const value = try self.ctx.evaluate(expr);
        expr.data = .{.value = value};
        switch (value.data) {
          .list   => |*lst| for (lst.content.items) |v| {
            try self.addEmbeds(&embeds, v.data.@"type".t.at(v.origin), 0);
          },
          .poison => expr.expected_type = self.ctx.types().poison(),
          else    => unreachable,
        }
      } else failed_parts = true;
      continue;
    }
    const t: model.SpecType = switch (try self.tryGetType(item.node, stage)) {
      .finished, .unfinished => |t| t.at(item.node.pos),
      .expression  => |expr| blk: {
        const value = try self.ctx.evaluate(expr);
        expr.data = .{.value = value};
        item.node.data = .{.expression = expr};
        switch (value.data) {
          .@"type" => |tv| break :blk tv.t.at(expr.pos),
          .poison => {
            seen_poison = true;
            continue;
          },
          else => unreachable,
        }
      },
      .unavailable => {
        failed_parts = true;
        continue;
      },
      .failed => {
        seen_poison = true;
        continue;
      }
    };
    try self.addEmbeds(&embeds, t, 0);
  }

  while (!failed_parts) switch (gr.fields) {
    .unresolved => {
      if (!try self.tryInterpretLocationsList(&gr.fields, stage)) {
        failed_parts = true;
      }
    },
    .resolved => |*res| {
      var finder = Types.CallableReprFinder.init(self.ctx.types());

      var i: usize = 0; while (i < embeds.count()) : (i += 1) {
        var iter = embeds.iterator();
        while (iter.next()) |entry| {
          if (entry.value_ptr.* == i) {
            const rec = &entry.key_ptr.named.data.record;
            for (rec.constructor.sig.parameters[rec.first_own..]) |param| {
              try finder.pushType(param.spec.t, param.name);
            }
            break;
          }
        }
      }
      const first_own = finder.count;

      if (!(try self.processLocations(&res.locations, stage, &finder))) {
        return null;
      }
      const embed_list = try self.ctx.global().alloc(
        model.Type.Record.Embed, embeds.count());
      var iter = embeds.iterator();
      while (iter.next()) |entry| {
        embed_list[entry.value_ptr.*] = .{
          .t           = &entry.key_ptr.named.data.record,
          .first_field = undefined,
        };
      }
      var field_index: usize = 0;
      for (embed_list) |*embed| {
        embed.first_field = field_index;
        field_index +=
          embed.t.constructor.sig.parameters.len - embed.t.first_own;
      }

      const target = &(gr.generated orelse blk: {
        const named = try self.ctx.global().create(model.Type.Named);
        named.* = .{
          .at   = gr.node().pos,
          .name = .none,
          .data = .{.record = model.Type.Record.pending},
        };
        gr.generated = named;
        break :blk named;
      }).data.record;
      target.embeds = embed_list;
      target.first_own = first_own;
      target.abstract = abstract;

      var names = std.StringHashMapUnmanaged(model.Position){};

      // a record without a primary parameter of its own inherits the primary
      // (or implicit) parameter of its embedded record if exactly one of them
      // has one of its own. Inherited fields are not own fields, so the
      // index is computed relative to the embedding record's fields.
      var inherited: ?struct{
        index: u21, implicit: bool, param: *const model.Signature.Parameter,
      } = null;
      {
        var count: usize = 0;
        for (embed_list) |embed| {
          const sig = embed.t.constructor.sig;
          if (sig.primary) |pi| if (pi >= embed.t.first_own) {
            count += 1;
            inherited = .{
              .index    = @intCast(embed.first_field + pi - embed.t.first_own),
              .implicit = sig.implicit,
              .param    = &sig.parameters[pi],
            };
          };
        }
        if (count != 1) inherited = null;
      }
      // the own locations are evaluated first: they determine whether the
      // `{sortable}` flags of the embedded records can be inherited.
      const own_vals = try self.allocator().alloc(
        ?*model.Value.Location, res.locations.len);
      for (res.locations, own_vals) |*loc, *val| {
        val.* = switch (loc.*) {
          .node => unreachable,
          .expr => |expr| switch (
            (try self.ctx.evaluate(expr)).data
          ) {
            .location => |*lval| lval,
            .poison => null,
            else => unreachable,
          },
          .value => |lval| lval,
          .poison => null,
        };
        if (val.*) |lval| loc.* = .{.value = lval};
      }
      const inherit_sortable = sortableInheritable(
        embed_list, own_vals, inherited);
      if (!inherit_sortable) {
        self.ctx.logger.SortableNotInherited(gr.node().pos);
      }
      // the signature differs from the one of other callables with the same
      // parameter types if it has a primary parameter or the embedded
      // parameters have defaults or captures.
      if (inherited != null) finder.needs_different_repr = true;

      const target_type = model.Type{.named = target.named()};
      const finder_res = try finder.finish(target_type, true);
      std.debug.assert(finder_res.found.* == null);
      var b = try Types.SigBuilder.init(
        self.ctx, res.locations.len + field_index,
        target_type, finder_res.needs_different_repr);
      for (embed_list) |embed| {
        const eparams = embed.t.constructor.sig.parameters;
        for (eparams[embed.t.first_own..], embed.t.first_own..) |param, pi| {
          const nres = try names.getOrPut(self.allocator(), param.name);
          if (nres.found_existing) {
            self.ctx.logger.DuplicateSymbolName(
              param.name, param.pos, nres.value_ptr.*);
          } else nres.value_ptr.* = param.pos;
          // the parameter is pushed even if its name is a duplicate: the
          // signature's size and the callable's position in the type lattice
          // (`finder`) are based on all parameters. The error has been logged.
          var pushed = param;
          if (!inherit_sortable) pushed.sortable = false;
          try b.pushParam(
            pushed,
            embed.t.constructor.locations[pi].data.location.annotations);
        }
      }
      for (own_vals) |maybe_val| if (maybe_val) |lval| {
        try self.checkFieldName(&names, lval);
        try b.push(lval);
      };
      if (b.val.primary == null) if (inherited) |inh| {
        b.val.primary  = inh.index;
        b.val.implicit = inh.implicit;
      };
      const builder_res = b.finish();
      target.constructor =
        try builder_res.createCallable(self.ctx.global(), .@"type");
      target.unfinished = false;
      gr.fields = .{.pregen = undefined};
    },
    .pregen => {
      return try self.ctx.createValueExpr(
        (try self.ctx.values.@"type"(gr.node().pos, .{
          .named = gr.generated.?,
        })).value());
    }
  };
  return null;
}

/// whether the `{sortable}` flags of the parameters of the embedded records
/// are inherited by a record: not if any of them could receive the same type
/// in a sorter block as another one of them, a `{sortable}` or the primary
/// parameter of the record itself, or the primary parameter that it inherits.
/// (Conflicts between the record's own parameters are reported when its
/// signature is built.)
fn sortableInheritable(
  embed_list: []const model.Type.Record.Embed,
  own_vals  : []const ?*model.Value.Location,
  inherited : anytype,
) bool {
  const SigBuilder = Types.SigBuilder;
  // the inherited candidates against all others.
  for (embed_list, 0..) |ea, ei| {
    const pas = ea.t.constructor.sig.parameters[ea.t.first_own..];
    for (pas, 0..) |pa, pai| {
      if (!pa.sortable) continue;
      const a = SigBuilder.sortBase(pa.spec.t) orelse continue;
      // the other parameters of embedded records, each pair once.
      for (embed_list[ei..], 0..) |eb, ebi| {
        const pbs = eb.t.constructor.sig.parameters[eb.t.first_own..];
        const from = if (ebi == 0) pai + 1 else 0;
        for (pbs[from..]) |pb| {
          if (!pb.sortable) continue;
          const b = SigBuilder.sortBase(pb.spec.t) orelse continue;
          if (SigBuilder.sortOverlap(a, b)) return false;
        }
      }
      // the record's own parameters.
      for (own_vals) |maybe| if (maybe) |lval| {
        const own_potential =
          lval.sortable != null or lval.primary != null or
          lval.implicit != null;
        if (!own_potential) continue;
        const b = SigBuilder.sortBase(lval.spec.t) orelse continue;
        if (SigBuilder.sortOverlap(a, b)) return false;
      };
      // the primary parameter of an embedded record.
      if (inherited) |inh| if (inh.param != &pas[pai]) {
        const b = SigBuilder.sortBase(inh.param.spec.t) orelse continue;
        if (SigBuilder.sortOverlap(a, b)) return false;
      };
    }
  }
  return true;
}

/// records the name of a field of a record, and logs an error if another field
/// of the record has the same name, whether it is embedded or declared in the
/// record itself. The field is still part of the record's signature.
fn checkFieldName(
  self : *Interpreter,
  names: *std.StringHashMapUnmanaged(model.Position),
  lval : *model.Value.Location,
) !void {
  const nres = try names.getOrPut(self.allocator(), lval.name.content);
  if (nres.found_existing) {
    self.ctx.logger.DuplicateSymbolName(
      lval.name.content, lval.value().origin, nres.value_ptr.*);
  } else nres.value_ptr.* = lval.value().origin;
}

/// the generation of a record has failed for good, the errors have been
/// logged. Its type may have been referred to already, e.g. by a recursive
/// call of a macro, so it is completed as record without fields. Its values
/// can only be created by errors anyway.
fn finishFailedRecord(
  self: *Interpreter,
  gr  : *model.Node.tg.Record,
) !void {
  const generated = gr.generated orelse return;
  const target = &generated.data.record;
  if (!target.unfinished) return;
  target.embeds    = &.{};
  target.first_own = 0;
  target.abstract  = false;
  const target_type = model.Type{.named = generated};
  var finder = Types.CallableReprFinder.init(self.ctx.types());
  const finder_res = try finder.finish(target_type, true);
  var b = try Types.SigBuilder.init(
    self.ctx, 0, target_type, finder_res.needs_different_repr);
  target.constructor =
    try b.finish().createCallable(self.ctx.global(), .@"type");
  target.unfinished = false;
}

fn putIntoCategories(
  val : *model.Value,
  cats: *unicode.CategorySet
) bool {
  switch (val.data) {
    .@"enum" => |*e| switch (e.index) {
      0    => cats.include(.Lu),
      1    => cats.include(.Ll),
      2    => cats.include(.Lt),
      3    => cats.include(.Lm),
      4    => cats.include(.Lo),
      5    => cats.includeSet(unicode.Lut),
      6    => cats.includeSet(unicode.LC),
      7    => cats.includeSet(unicode.L),
      8    => cats.include(.Mn),
      9    => cats.include(.Mc),
      10   => cats.include(.Me),
      11   => cats.include(.Nd),
      12   => cats.include(.Nl),
      13   => cats.include(.No),
      14   => cats.includeSet(unicode.M),
      15   => cats.include(.Pc),
      16   => cats.include(.Pd),
      17   => cats.include(.Ps),
      18   => cats.include(.Pe),
      19   => cats.include(.Pi),
      20   => cats.include(.Pf),
      21   => cats.include(.Po),
      22   => cats.includeSet(unicode.P),
      23   => cats.include(.Sm),
      24   => cats.include(.Sc),
      25   => cats.include(.Sk),
      26   => cats.include(.So),
      27   => cats.includeSet(unicode.S),
      28   => cats.includeSet(unicode.MPS),
      29   => cats.include(.Zs),
      30   => cats.include(.Zl),
      31   => cats.include(.Zp),
      32   => cats.include(.Cc),
      33   => cats.include(.Cf),
      34   => cats.include(.Co),
      35   => cats.include(.Cn),
      else => unreachable,
    },
    .poison => return false,
    else => unreachable,
  }
  return true;
}

fn tryGenTextual(
  self : *Interpreter,
  gt   : *model.Node.tg.Textual,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  // bootstrapping for system.ny
  const needs_local_category_enum =
    std.mem.eql(u8, ".std.system", gt.node().pos.source.locator.repr);

  var seen_poison = false;
  var failed_some = false;
  var categories = unicode.CategorySet.empty();

  var unicode_category = if (needs_local_category_enum) blk: {
    if (
      self.namespaces.items[0].data.get("UnicodeCategory")
    ) |sym| {
      switch (sym.data) {
        .@"type" => |t| switch (t) {
          .named => |named| switch (named.data) {
            .@"enum" => |e| {
              if (e.values.count() == 36) break :blk t;
              self.ctx.logger.WrongNumberOfEnumValues(sym.defined_at, "36");
            },
            else =>
              self.ctx.logger.WrongType(sym.defined_at, "should be Enum"),
          },
          else => self.ctx.logger.WrongType(sym.defined_at, "should be Enum"),
        },
        else =>
          self.ctx.logger.ShouldBeType(sym.defined_at, "UnicodeCategory"),
      }
    } else self.ctx.logger.MissingType(gt.node().pos, "UnicodeCategory");
    return try self.ctx.createValueExpr(
      try self.ctx.values.poison(gt.node().pos));
  } else self.ctx.types().system.unicode_category;

  for (gt.categories) |item| {
    if (item.direct) {
      const expr = (
        try self.associate(item.node,
          (try self.ctx.types().list(unicode_category)).?.predef(), stage)
      ) orelse {
        failed_some = true;
        continue;
      };
      item.node.data = .{.expression = expr};
      const val = try self.ctx.evaluate(expr);
      switch (val.data) {
        .list => |*list| for (list.content.items) |inner| {
          if (!putIntoCategories(inner, &categories)) seen_poison = true;
        },
        .poison => seen_poison = true,
        else => unreachable,
      }
    } else {
      const expr = (
        try self.associate(item.node, unicode_category.predef(), stage)
      ) orelse {
        failed_some = true;
        continue;
      };
      item.node.data = .{.expression = expr};
      const val = try self.ctx.evaluate(expr);
      if (!putIntoCategories(val, &categories)) seen_poison = true;
    }
  }

  var chars = [2]std.hash_map.AutoHashMapUnmanaged(u21, void){.empty, .empty};
  for ([_]?*model.Node{gt.include_chars, gt.exclude_chars}, 0..) |item, index| {
    if (item) |node| {
      if (
        try self.associate(node, self.ctx.types().literal().predef(), stage)
      ) |expr| {
        node.data = .{.expression = expr};
        const val = try self.ctx.evaluate(expr);
        switch (val.data) {
          .text => |*txt| {
            var iter = std.unicode.Utf8Iterator{.bytes = txt.content, .i = 0};
            while (iter.nextCodepoint()) |code_point| {
              try chars[index].put(self.ctx.global(), code_point, {});
            }
          },
          .poison => seen_poison = true,
          else => unreachable,
        }
      } else failed_some = true;
    }
  }

  if (failed_some) {
    for (&chars) |*map| map.clearAndFree(self.ctx.global());
    return null;
  }
  if (seen_poison) {
    for (&chars) |*map| map.clearAndFree(self.ctx.global());
    return try self.ctx.createValueExpr(
      try self.ctx.values.poison(gt.node().pos));
  }

  if (categories.content == 0 and chars[0].count() == 0) {
    categories = unicode.CategorySet.all();
  }

  const named = try self.ctx.global().create(model.Type.Named);
  named.* = .{
    .at = gt.node().pos,
    .name = .none,
    .data = .{.textual = .{
      .include = .{
        .chars = chars[0],
        .categories = categories,
      },
      .exclude = chars[1],
    }},
  };

  return try self.ctx.createValueExpr((try self.ctx.values.@"type"(
    named.at, model.Type{.named = named})).value());
}

fn tryGenUnique(
  self : *Interpreter,
  gu   : *model.Node.tg.Unique,
  stage: Stage,
) void {
  switch (stage.kind) {
    .keyword, .final => self.ctx.logger.BuiltinMustBeNamed(gu.node().pos),
    else => {}
  }
}

/// Tries to interpret the given node. Consumes the `input` node.
/// The node returned will be
///
///  * equal to the input node on failure
///  * an expression node containing the result of the interpretation
///
/// If a keyword call is encountered, that call will be evaluated and its
/// result will be processed again via tryInterpret.
///
/// if report_failure is set, emits errors to the handler if this or a child
/// node cannot be interpreted.
pub fn tryInterpret(
  self : *Interpreter,
  input: *model.Node,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  return switch (input.data) {
    .assign   => |*ass| self.tryInterpretAss(ass, stage),
    .backend  => {
      if (stage.kind == .keyword or stage.kind == .final) {
        self.ctx.logger.BackendOutsideSchemaDef(input.pos);
        const expr = try self.ctx.global().create(model.Expression);
        expr.* = .{
          .pos = input.pos,
          .data = .poison,
          .expected_type = self.ctx.types().poison(),
        };
        return expr;
      } else return null;
    },
    .builtingen => |*bg| {
      _ = try self.tryInterpretBuiltin(bg, stage);
      return null;
    },
    // only valid as definition inside \protosyms, which processes it. It is
    // an error if it must be interpreted to an expression.
    .builtin_type => switch (stage.kind) {
      .intermediate => return null,
      else => {
        self.ctx.logger.BuiltinTypeOutsideProtosyms(input.pos);
        return try self.ctx.createValueExpr(
          try self.ctx.values.poison(input.pos));
      },
    },
    .capture => |*cpt|    self.tryInterpretCapture(cpt),
    .concat  => self.tryProbeAndInterpret(input, stage),
    .definition => |*def| self.tryInterpretDef(def, stage),
    .expression => |expr| return expr,
    .@"for" => |*f| try self.tryInterpretFor(f, stage),
    .funcgen => |*func| blk: {
      const val = (
        try self.tryInterpretFunc(func, stage)
      ) orelse break :blk null;
      break :blk try self.ctx.createValueExpr(
        (try self.ctx.values.funcRef(input.pos, val)).value());
    },
    .highlighter => |*hl| try self.tryInterpretHighlighter(hl, stage),
    .@"if" => self.tryProbeAndInterpret(input, stage),
    .import => unreachable, // this must always be handled directly
                            // by the parser.
    // the type of a default value without explicit type is known right away,
    // so it can be interpreted in every stage. Otherwise, \declare could not
    // finish the definitions that use it.
    .literal => |*lit| if (lit.untyped_default) {
      const t = try self.untypedDefaultType(input);
      return if (t.isNamed(.poison)) try self.ctx.createValueExpr(
        try self.ctx.values.poison(input.pos))
      else try self.associate(input, t.predef(), stage);
    } else return switch (stage.kind) {
      .keyword, .final => try self.ctx.createValueExpr(
        (try self.ctx.values.textScalar(
            input.pos, self.ctx.types().litType(lit),
            try self.ctx.global().dupe(u8, lit.content))).value()),
      else => null,
    },
    .location          => |*lo| self.tryInterpretLoc(lo, stage),
    .map               => |*mp| self.tryInterpretMap(mp, stage),
    .match             => |*mt| self.tryInterpretMatch(mt, stage),
    .matcher           => |*mt| blk: {
      const val = (
        try self.tryInterpretMatcher(mt, stage)
      ) orelse break :blk null;
      break :blk try self.ctx.createValueExpr(
        (try self.ctx.values.funcRef(input.pos, val)).value());
    },
    // generating the call is deferred until an expected type may be known
    // (see interpretWithTargetScalar()), the result is calculated now.
    .intrinsic_op      => |*no| if (stage.kind == .intermediate) (
      switch ((try self.intrinsicOpPlan(no, stage)) orelse return null) {
        .poison => try self.ctx.createValueExpr(
          try self.ctx.values.poison(input.pos)),
        .ok => null,
      }
    ) else self.tryInterpretIntrinsicOp(no, stage, null),
    .type_of           => |*to| self.tryInterpretTypeOf(input, to, stage),
    .params            => |*pa| lib.meta.paramsOf(self, stage, input, pa),
    .unroll            => |*un| self.tryInterpretUnroll(input, un, stage),
    .when              => self.tryInterpretWhen(input, stage),
    .annotate          => |*an| lib.meta.annotateOf(self, stage, input, an),
    .location_annotations => |*la| (
      lib.system.locationAnnotationsOf(self, stage, input, la)
    ),
    .annotation_of     => |*ao| self.tryInterpretAnnotationOf(input, ao, stage),
    .output            => |*ou| self.tryInterpretOutput(ou, stage),
    // relations are processed by \declare and never yield anything.
    .relations         => try self.ctx.createValueExpr(
      try self.ctx.values.void(input.pos)),
    .resolved_access   => |*ra| self.tryInterpretRAccess(ra, stage),
    // the argument is not known before the macro is called. The templates of
    // macros are never interpreted, so this only happens if the reference
    // has been left outside of a macro.
    .macro_arg         => |*ma| blk: {
      if (stage.kind == .intermediate) break :blk null;
      self.ctx.logger.InternalError(
        input.pos, "reference to macro parameter outside of a macro call");
      break :blk try self.ctx.createValueExpr(
        try self.ctx.values.poison(ma.name_pos));
    },
    .unrolled          => |*un| self.tryInterpretUnrolled(un, stage),
    .resolved_symref   => |*rs| self.tryInterpretSymref(rs),
    .resolved_call     => |*rc| self.tryInterpretCall(rc, stage),
    .seq               =>       self.tryProbeAndInterpret(input, stage),
    .gen_concat        => |*gc| self.tryGenConcat(gc, stage),
    .gen_enum          => |*ge| self.tryGenEnum(ge, stage),
    .gen_intersection  => |*gi| self.tryGenIntersection(gi, stage),
    .gen_list          => |*gl| self.tryGenList(gl, stage),
    .gen_map           => |*gm| self.tryGenMap(gm, stage),
    .gen_dimension     => |*gd| self.tryGenDimension(gd, stage),
    .gen_numeric       => |*gn| self.tryGenNumeric(gn, stage),
    .gen_optional      => |*go| self.tryGenOptional(go, stage),
    .gen_sequence      => |*gp| self.tryGenSequence(gp, stage),
    .gen_prototype     => |*gp| {
      _ = try self.tryGenPrototype(gp, stage);
      return null;
    },
    .gen_record        => |*gr| blk: {
      const res = try self.tryGenRecord(gr, stage);
      if (res == null and (stage.kind == .final or stage.kind == .keyword)) {
        try self.finishFailedRecord(gr);
      }
      break :blk res;
    },
    .gen_textual       => |*gt| self.tryGenTextual(gt, stage),
    .gen_unique        => |*gu| {
      self.tryGenUnique(gu, stage);
      return null;
    },
    .root_def          => |*rd| self.tryInterpretRootDef(rd),
    .unresolved_access => |*ua| self.tryInterpretUAccess(ua, stage),
    .unresolved_call   => |*uc| self.tryInterpretUCall(uc, stage),
    .unresolved_symref => |*us| self.tryInterpretURef(us, stage),
    .list_literal, .map_literal => switch (
      try self.resolveCollection(input, null, stage)
    ) {
      .unresolved => null,
      .resolved   => try self.tryInterpret(input, stage),
    },
    .varargs           => |*va| self.tryInterpretVarargs(va, stage),
    .varmap            => |*vm| self.tryInterpretVarmap(vm, stage),
    .vt_setter         => |*vs| self.tryInterpretVarTypeSetter(vs, stage),
    // the variables aren't established yet, which the construct that owns the
    // frame does. Until then, nothing in the frame can be interpreted. If that
    // doesn't happen, there is no such construct.
    .var_decl          => if (stage.kind == .final) blk: {
      self.ctx.logger.VariablesNotEstablished(input.pos);
      break :blk try self.ctx.createValueExpr(
        try self.ctx.values.poison(input.pos));
    } else null,
    .void, .poison => {
      const expr = try self.ctx.global().create(model.Expression);
      expr.* = .{
        .pos = input.pos,
        .data = if (input.data == .void) .void else .poison,
        .expected_type =
          if (input.data == .void) self.ctx.types().void()
          else self.ctx.types().poison(),
      };
      return expr;
    },
  };
}

fn poisonExpr(
  self: *Interpreter,
  pos : model.Position,
) !*model.Expression {
  return try self.ctx.createValueExpr(try self.ctx.values.poison(pos));
}

pub const WhenResult = enum {
  /// the node has been replaced by the selected branch.
  decided,
  /// errors have been logged, the node has been replaced by poison.
  poison,
  /// the condition cannot be evaluated yet.
  waiting,
};

/// selects the branch of a `\when` node if its condition can be evaluated, and
/// replaces the node by the content of the branch (void if there is none). The
/// other branch is never looked at.
///
/// For a `Bool` condition, `then` is selected if it is true, else `else`. For
/// a condition of any other type (which can be the inner type of an optional,
/// or is optional), `else` is selected if its value is void. Otherwise, `then`
/// is selected, and its capture variable, if any, is replaced by the value.
pub fn decideWhen(
  self : *Interpreter,
  node : *model.Node,
  stage: Stage,
) nyarna.Error!WhenResult {
  const wh = &node.data.when;
  const types = self.ctx.types();
  const cond_type = (
    try self.probeType(wh.condition, stage, false)
  ) orelse return .waiting;
  if (cond_type.isNamed(.poison)) {
    node.data = .poison;
    return .poison;
  }
  const is_bool = cond_type.eql(types.system.boolean) or
    cond_type.isNamed(.literal);
  if (is_bool) {
    if (wh.then.capture.len > 0) {
      self.ctx.logger.WhenCaptureOnBool(wh.then.capture[0].pos);
      node.data = .poison;
      return .poison;
    }
    // comparisons are not interpreted in the intermediate stage (generating
    // their call is deferred until an expected type is known), but the result
    // is needed now.
    const cond = (
      if (wh.condition.data == .intrinsic_op) (
        try self.tryInterpretIntrinsicOp(
          &wh.condition.data.intrinsic_op, stage, null)
      ) else try self.associate(
        wh.condition, types.system.boolean.predef(), stage)
    ) orelse return .waiting;
    if (
      cond.expected_type.isNamed(.poison) or
      cond.containsNonStatic(self.ctx.logger)
    ) {
      node.data = .poison;
      return .poison;
    }
    const truth = switch ((try self.ctx.evaluate(cond)).data) {
      .@"enum" => |*ev| ev.index == 1,
      else => {
        node.data = .poison;
        return .poison;
      },
    };
    const chosen: ?*model.Value.Ast = if (truth) wh.then else wh.@"else";
    node.data = if (chosen) |ast| ast.root.data else .void;
    return .decided;
  }
  const optionable = cond_type.isNamed(.@"void") or switch (cond_type) {
    .structural => |strct| strct.* == .optional,
    .named => false,
  } or (try types.optional(cond_type)) != null;
  if (!optionable) {
    self.ctx.logger.WhenConditionType(&.{cond_type.at(wh.condition.pos)});
    node.data = .poison;
    return .poison;
  }
  const cond = (
    try self.tryInterpret(wh.condition, stage)
  ) orelse return .waiting;
  if (
    cond.expected_type.isNamed(.poison) or
    cond.containsNonStatic(self.ctx.logger)
  ) {
    node.data = .poison;
    return .poison;
  }
  const value = try self.ctx.evaluate(cond);
  switch (value.data) {
    .poison => {
      node.data = .poison;
      return .poison;
    },
    .void => node.data = if (wh.@"else") |ast| ast.root.data else .void,
    else  => node.data = (
      try self.instantiateWhenBranch(node.level, wh.then, value)
    ).data,
  }
  return .decided;
}

/// the content of the `then` branch of a `\when` whose condition has the given
/// value, with the references to the capture variable replaced by the value.
fn instantiateWhenBranch(
  self : *Interpreter,
  level: u16,
  ast  : *model.Value.Ast,
  value: *model.Value,
) nyarna.Error!*model.Node {
  if (ast.capture.len == 0) return ast.root;
  // like in `\unroll`: the capture is a parameter of a template, so references
  // to it become `MacroArg` nodes when the template is resolved.
  const cap = ast.capture[0];
  const mark = try self.markSyms();
  defer self.resetSyms(mark);
  const container = try self.ctx.global().create(model.VariableContainer);
  container.* = .{.num_values = 0};
  const sym = try self.ctx.global().create(model.Symbol);
  sym.* = .{
    .defined_at = cap.pos,
    .name       = cap.name,
    .data       = .{.variable = .{
      .spec        = self.ctx.types().every().at(cap.pos),
      .container   = container,
      .offset      = 0,
      .kind        = .given,
      .macro_param = 0,
    }},
    .level = level,
  };
  if (!try self.namespace(cap.ns).tryRegister(self, sym)) {
    return try self.node_gen.poison(ast.root.pos);
  }
  const template = try self.node_gen.copy(ast.root);
  try Resolver.init(self, .{.kind = .intermediate}).resolve(template);
  var copier = self.node_gen;
  copier.fresh_frames = true;
  copier.level = level + 1;
  var items = [1]*model.Node{try self.genValueNode(value)};
  var subst = model.NodeGenerator.Substitution{.nodes = &items};
  copier.substitution = &subst;
  return try copier.copy(template);
}

fn tryInterpretWhen(
  self : *Interpreter,
  input: *model.Node,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  return switch (try self.decideWhen(input, stage)) {
    .decided => try self.tryInterpret(input, stage),
    .poison  => try self.poisonExpr(input.pos),
    .waiting => if (stage.kind == .intermediate) null else blk: {
      self.ctx.logger.CannotResolveImmediately(
        input.data.when.condition.pos);
      input.data = .poison;
      break :blk try self.poisonExpr(input.pos);
    },
  };
}

/// an `\unroll` that has been postponed since its input could not be
/// interpreted when the keyword was called. The node is replaced by the
/// generated content.
fn tryInterpretUnroll(
  self : *Interpreter,
  input: *model.Node,
  un   : *model.Node.Unroll,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const expr = (
    try self.tryInterpret(un.input, stage)
  ) orelse {
    if (stage.kind == .intermediate) return null;
    self.ctx.logger.CannotResolveImmediately(un.input.pos);
    input.data = .poison;
    return try self.poisonExpr(input.pos);
  };
  const generated = try lib.system.unrollWith(
    self, input.pos, input.level, expr, un.collector, un.body);
  input.data = generated.data;
  return try self.tryInterpret(input, stage);
}

/// `\typeOf`: the type of the expression as value. Until the type is known, the
/// node waits (it may be in a macro template that has not been expanded).
fn tryInterpretTypeOf(
  self : *Interpreter,
  input: *model.Node,
  to   : *model.Node.TypeOf,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const t = (
    try self.probeType(to.expr, stage, false)
  ) orelse {
    if (stage.kind == .final or stage.kind == .keyword) {
      self.ctx.logger.CannotResolveImmediately(to.expr.pos);
      return try self.poisonExpr(input.pos);
    }
    return null;
  };
  if (t.isNamed(.poison)) return try self.poisonExpr(input.pos);
  // a literal is text as far as the user is concerned.
  const res = try self.ctx.types().withoutLiteral(t);
  return try self.ctx.createValueExpr(
    (try self.ctx.values.@"type"(input.pos, res)).value());
}

/// `\annotation`: see `Node.AnnotationOf`.
fn tryInterpretAnnotationOf(
  self : *Interpreter,
  input: *model.Node,
  ao   : *model.Node.AnnotationOf,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  const text_type = self.ctx.types().system.text;
  const subject = (try self.tryInterpret(ao.subject, stage)) orelse null;
  const name_expr = try self.associate(ao.name, text_type.predef(), stage);
  const type_expr = try self.associate(
    ao.@"type", self.ctx.types().@"type"().predef(), stage);
  if (subject == null or name_expr == null or type_expr == null) {
    if (stage.kind == .final or stage.kind == .keyword) {
      self.ctx.logger.CannotResolveImmediately(input.pos);
      return try self.poisonExpr(input.pos);
    }
    return null;
  }
  inline for (.{subject.?, name_expr.?, type_expr.?}) |expr| {
    if (expr.containsNonStatic(self.ctx.logger)) {
      return try self.poisonExpr(input.pos);
    }
  }
  const value = try self.ctx.evaluate(subject.?);
  const vt = try self.ctx.types().valueType(value);
  if (vt.isNamed(.poison)) return try self.poisonExpr(input.pos);
  if (!vt.isStruc(.callable)) {
    self.ctx.logger.HasNoParameters(&.{vt.at(input.pos)});
    return try self.poisonExpr(input.pos);
  }
  const pname = switch ((try self.ctx.evaluate(name_expr.?)).data) {
    .text => |*txt| txt.content,
    else  => return try self.poisonExpr(input.pos),
  };
  const rec = switch ((try self.ctx.evaluate(type_expr.?)).data) {
    .@"type" => |tv| switch (tv.t) {
      .named => |named| switch (named.data) {
        .record => |*r| r,
        else => null,
      },
      else => null,
    },
    else => return try self.poisonExpr(input.pos),
  } orelse {
    self.ctx.logger.AnnotationNotARecord(ao.@"type".pos);
    return try self.poisonExpr(input.pos);
  };
  const loc = for (vt.structural.callable.locations) |loc| {
    if (std.mem.eql(u8, loc.data.location.name.content, pname)) break loc;
  } else {
    self.ctx.logger.AnnotateNoParameters(ao.name.pos);
    return try self.poisonExpr(input.pos);
  };
  const res_type = (try self.ctx.types().optional(rec.typedef())).?;
  const res = if (loc.data.location.annotations.find(rec)) |ann| blk: {
    ann.retain();
    break :blk ann;
  } else try self.ctx.values.void(input.pos);
  return try self.ctx.createValueExprWithType(res, res_type);
}

/// the calculated result of a \mult or \div.
const IntrinsicOpPlan = union(enum) {
  poison,
  ok: model.Node.IntrinsicOp.Resolved,
};

fn intrinsicOpError(
  self : *Interpreter,
  pos  : model.Position,
  res  : Relationships.Result,
  left : *model.Type.Dimension,
  right: *model.Type.Dimension,
  op   : []const u8,
) !void {
  switch (res) {
    .hidden => |rel| self.ctx.logger.RelationHidden(
      try self.ctx.global().print("{f} {s} {f}", .{
        left.typedef().formatter(), op, right.typedef().formatter(),
      }), pos, rel.pos),
    else => self.ctx.logger.NoRelation(
      &.{left.typedef().at(pos), right.typedef().at(pos)}),
  }
}

/// the dimension of a literal operand of \mult or \div: Number if it has no
/// suffix, else the dimension in scope that uses its suffix (or its inverse,
/// see numeric-spec.md). Returns null if an error has been logged.
fn literalDimension(
  self: *Interpreter,
  node: *model.Node,
) !?*model.Type.Dimension {
  const types  = self.ctx.types();
  const number = &types.system.number.named.data.dimension;
  const content = switch (node.data) {
    .literal => |lit| lit.content,
    else     => return number,
  };
  const parsed = switch (Parser.LiteralNumber.from(content)) {
    .success => |p| p,
    // reported when the literal is coerced.
    .invalid, .too_large => return number,
  };
  if (parsed.suffix.len == 0) return number;
  switch (try self.suffixes.lookup(self.allocator(), parsed.suffix)) {
    .found => |f| return if (f.inverse != parsed.suffix_in_denominator) (
      try types.inverseOf(f.dim)
    ) else f.dim,
    .none => {
      self.ctx.logger.NoDimensionForSuffix(node.pos, parsed.suffix);
      return null;
    },
    .ambiguous => |dims| {
      const positions =
        try self.allocator().alloc(model.Position, dims.len);
      for (dims, 0..) |d, i| positions[i] = d.pos();
      self.ctx.logger.AmbiguousSuffix(node.pos, positions);
      return null;
    },
  }
}

/// whether both types are enums, or structural types of the same prototype
/// (concat, list, sequence, hashmap). Only the latter two are comparable by
/// their `eq` function.
fn sameTypeKind(a: model.Type, b: model.Type) bool {
  return switch (a) {
    .named => |n| b == .named and (
      (n.data == .@"enum" and b.named.data == .@"enum") or
      (n.data == .record and b.named.data == .record)
    ),
    .structural => |s| b == .structural and
      std.meta.activeTag(s.*) == std.meta.activeTag(b.structural.*),
  };
}

/// the plan of a comparison. Its operands are either all of the same dimension
/// (literals without suffix have the dimension Number), or textual, or of an
/// enum, record, concat, list, sequence or hashmap type. For the latter two
/// cases, only \eq and \neq are defined, which call the `eq` / `neq` function
/// of the operands' common type. Records are only comparable if they have the
/// same type.
fn comparisonPlan(
  self : *Interpreter,
  nop  : *model.Node.IntrinsicOp,
  stage: Stage,
) !?IntrinsicOpPlan {
  const types  = self.ctx.types();
  const number = &types.system.number.named.data.dimension;
  const alloc  = self.ctx.global();
  const operands = try alloc.dupe(*model.Node, nop.operands);
  const dims = try alloc.alloc(*model.Type.Dimension, operands.len);
  const kinds = try alloc.alloc(?model.Type, operands.len);
  var poison = false;
  var text_type: ?model.Type = null;
  // common type of operands that are neither textual nor numeric.
  var generic_type: ?model.Type = null;
  var first_generic: usize = 0;
  var first_numeric: ?usize = null;
  // the index of the first operand that is a type.
  var first_type: ?usize = null;
  for (operands, 0..) |op, i| {
    const t = (try self.probeType(op, stage, false)) orelse return null;
    dims[i] = number;
    kinds[i] = null;
    switch (t) {
      .named => |named| switch (named.data) {
        .@"type" => {
          kinds[i] = t;
          if (first_type == null) first_type = i;
        },
        .textual => {
          kinds[i] = t;
          text_type = if (text_type) |tt| try types.sup(tt, t) else t;
        },
        .dimension => |*d| {
          dims[i] = d;
          if (first_numeric == null) first_numeric = i;
        },
        .numeric => |*n| {
          dims[i] = @constCast(n.dimension);
          if (first_numeric == null) first_numeric = i;
        },
        .literal => dims[i] = (try self.literalDimension(op)) orelse {
          poison = true;
          continue;
        },
        .space => {},
        .poison => poison = true,
        .@"enum" => {
          if (generic_type == null) first_generic = i;
          generic_type = if (generic_type) |gt| try types.sup(gt, t) else t;
          kinds[i] = t;
        },
        // values of different record types are never equal, so it is an error
        // to compare them.
        .record => {
          if (generic_type) |gt| if (!gt.eql(t)) {
            self.ctx.logger.ExpectedExprOfTypeXGotY(&.{
              t.at(op.pos), gt.at(operands[first_generic].pos)});
            poison = true;
            continue;
          };
          if (generic_type == null) first_generic = i;
          generic_type = t;
          kinds[i] = t;
        },
        else => {
          self.ctx.logger.NotADimension(&.{t.at(op.pos)});
          poison = true;
        },
      },
      .structural => |s| switch (s.*) {
        .concat, .list, .sequence, .hashmap => {
          if (generic_type == null) first_generic = i;
          generic_type = if (generic_type) |gt| try types.sup(gt, t) else t;
          kinds[i] = t;
        },
        // the constructor of a type is used as value of type `Type`.
        .callable => |*c| if (c.kind == .@"type") {
          kinds[i] = types.@"type"();
          if (first_type == null) first_type = i;
        } else {
          self.ctx.logger.NotADimension(&.{t.at(op.pos)});
          poison = true;
        },
        else => {
          self.ctx.logger.NotADimension(&.{t.at(op.pos)});
          poison = true;
        },
      },
    }
  }
  if (poison) return .poison;
  // types are compared by their position in the type lattice.
  if (first_type) |ft| {
    const type_type = types.@"type"();
    for (kinds, 0..) |k, i| {
      const is_type = if (k) |kt| kt.eql(type_type) else false;
      if (!is_type) {
        self.ctx.logger.ExpectedExprOfTypeXGotY(&.{
          type_type.at(operands[ft].pos),
          (k orelse dims[i].typedef()).at(operands[i].pos)});
        return .poison;
      }
    }
    nop.operands = operands;
    nop.resolved = .{
      .result  = dims[0],
      .dims    = dims,
      .factors = &.{},
      .common  = type_type,
    };
    return .{.ok = nop.resolved.?};
  }
  if (generic_type) |gt| {
    if (nop.kind != .eq and nop.kind != .neq) {
      self.ctx.logger.NotADimension(&.{gt.at(nop.node().pos)});
      return .poison;
    }
    // operands must be of the same kind of type; literals are converted to the
    // common type later.
    const bad: ?usize = if (first_numeric) |i| i else for (kinds, 0..) |k, i| {
      if (k) |kt| if (!sameTypeKind(kt, gt)) break i;
    } else null;
    if (bad) |i| {
      const ref = if (i == first_generic) (
        for (kinds, 0..) |k, j| {
          if (k != null and j != i) break j;
        } else (if (i == 0) @as(usize, 1) else 0)
      ) else first_generic;
      self.ctx.logger.ExpectedExprOfTypeXGotY(&.{
        (kinds[ref] orelse gt).at(operands[ref].pos),
        (kinds[i] orelse dims[i].typedef()).at(operands[i].pos)});
      return .poison;
    }
    nop.operands = operands;
    nop.resolved = .{
      .result  = dims[0],
      .dims    = dims,
      .factors = &.{},
      .common  = gt,
    };
    return .{.ok = nop.resolved.?};
  }
  if (text_type) |tt| {
    // literals are text, so numeric operands are the only ones that conflict.
    if (first_numeric) |i| {
      self.ctx.logger.ExpectedExprOfTypeXGotY(&.{
        dims[i].typedef().at(operands[i].pos), tt.at(operands[1 - i].pos)});
      return .poison;
    }
    if (nop.kind != .eq and nop.kind != .neq) {
      self.ctx.logger.NotADimension(&.{tt.at(nop.node().pos)});
      return .poison;
    }
  } else for (dims[1..], operands[1..]) |d, op| if (d != dims[0]) {
    self.ctx.logger.DimensionMismatch(&.{
      dims[0].typedef().at(operands[0].pos), d.typedef().at(op.pos)});
    return .poison;
  };
  nop.operands = operands;
  nop.resolved = .{
    .result  = dims[0],
    .dims    = dims,
    .factors = &.{},
    .common  = text_type,
  };
  return .{.ok = nop.resolved.?};
}

/// calculates the result dimension of a \mult or \div from the
/// relationships between the operands' dimensions, and stores it in the node
/// (reordering its operands). Returns null if the operands' types are not
/// known yet.
fn intrinsicOpPlan(
  self : *Interpreter,
  nop  : *model.Node.IntrinsicOp,
  stage: Stage,
) !?IntrinsicOpPlan {
  if (nop.resolved) |r| return .{.ok = r};
  if (model.Node.IntrinsicOp.isComparison(nop.kind)) {
    return try self.comparisonPlan(nop, stage);
  }
  const types  = self.ctx.types();
  const number = &types.system.number.named.data.dimension;
  const pos    = nop.node().pos;
  // the node may live in global storage (e.g. in a SchemaDef).
  const alloc  = self.ctx.global();
  if (nop.operands.len == 0) {
    switch (nop.kind) {
      .add => self.ctx.logger.AddWithoutSummands(pos),
      else => self.ctx.logger.MultWithoutFactors(pos),
    }
    return .poison;
  }
  const operands = try alloc.dupe(*model.Node, nop.operands);
  const dims = try alloc.alloc(*model.Type.Dimension, operands.len);
  var poison = false;
  for (operands, 0..) |op, i| {
    const t = (try self.probeType(op, stage, false)) orelse return null;
    const d: ?*model.Type.Dimension = switch (t) {
      .named => |named| switch (named.data) {
        .dimension => |*d| d,
        .numeric   => |*n| @constCast(n.dimension),
        .literal   => (try self.literalDimension(op)) orelse {
          poison = true;
          continue;
        },
        .space     => number,
        .poison => {
          poison = true;
          continue;
        },
        else => null,
      },
      .structural => null,
    };
    dims[i] = d orelse {
      self.ctx.logger.NotADimension(&.{t.at(op.pos)});
      poison = true;
      continue;
    };
  }
  if (poison) return .poison;

  var factors: std.ArrayList(model.Num) = .empty;
  const result = switch (nop.kind) {
    // \add and \sub need no relationship, but all operands must have the same
    // dimension, which is also the dimension of the result.
    .eq, .neq, .lt, .gt, .lte, .gte => unreachable,
    .add, .sub => blk: {
      for (dims[1..], operands[1..]) |d, op| if (d != dims[0]) {
        self.ctx.logger.DimensionMismatch(&.{
          dims[0].typedef().at(operands[0].pos), d.typedef().at(op.pos)});
        return .poison;
      };
      break :blk dims[0];
    },
    .mult => blk: {
      // to keep the unit, the only operand that isn't a Number becomes the
      // base of the scale call.
      var non_number: ?usize = null;
      var count: usize = 0;
      for (dims, 0..) |d, i| if (d != number) {
        count += 1;
        non_number = i;
      };
      if (count == 1) if (non_number) |index| {
        const op = operands[index];
        const d = dims[index];
        var i = index;
        while (i > 0) : (i -= 1) {
          operands[i] = operands[i - 1];
          dims[i] = dims[i - 1];
        }
        operands[0] = op;
        dims[0] = d;
      };
      var list: std.ArrayList(*model.Type.Dimension) = .empty;
      try list.appendSlice(self.allocator(), dims);
      reduce: while (list.items.len > 1) {
        for (0..list.items.len) |i| for (i + 1..list.items.len) |j| {
          switch (
            try self.relationships.mult(types, list.items[i], list.items[j])
          ) {
            .found => |found| {
              list.items[i] = found.dim;
              _ = list.orderedRemove(j);
              if (found.factor) |f| try factors.append(alloc, f);
              continue :reduce;
            },
            else => {},
          }
        };
        try self.intrinsicOpError(pos,
          try self.relationships.mult(types, list.items[0], list.items[1]),
          list.items[0], list.items[1], "*");
        return .poison;
      }
      break :blk list.items[0];
    },
    .div => blk: {
      const res = try self.relationships.div(types, dims[0], dims[1]);
      switch (res) {
        .found => |found| {
          if (found.factor) |f| try factors.append(alloc, f);
          break :blk found.dim;
        },
        else => {
          try self.intrinsicOpError(pos, res, dims[0], dims[1], "/");
          return .poison;
        },
      }
    },
  };
  nop.operands = operands;
  nop.resolved = .{
    .result  = result,
    .dims    = dims,
    .factors = factors.items,
  };
  return .{.ok = nop.resolved.?};
}

/// the given operand as node with an expression of the target type,
/// reinterpreting it if necessary. `dim` is the operand's dimension, which
/// literals are coerced into.
fn numericOperand(
  self  : *Interpreter,
  op    : *model.Node,
  dim   : *model.Type.Dimension,
  target: model.Type,
  stage : Stage,
) !?*model.Node {
  const t = (try self.probeType(op, stage, false)) orelse return null;
  const expr = if (t.isNamed(.literal) or t.isNamed(.space)) (
    (try self.associate(op, dim.typedef().predef(), stage)) orelse return null
  ) else (try self.tryInterpret(op, stage)) orelse return null;
  return try self.node_gen.expression(try self.reinterpretAs(expr, target));
}

fn reinterpretAs(
  self  : *Interpreter,
  expr  : *model.Expression,
  target: model.Type,
) !*model.Expression {
  if (
    expr.expected_type.isNamed(.poison) or
    self.ctx.types().lesserEqual(expr.expected_type, target)
  ) return expr;
  const ret = try self.ctx.global().create(model.Expression);
  ret.* = .{
    .pos           = expr.pos,
    .data          = .{.reinterpret = .{.inner = expr}},
    .expected_type = target,
  };
  return ret;
}

/// generates a node calling the function `name` in the namespace of `t`.
pub fn typeFuncCall(
  self: *Interpreter,
  pos : model.Position,
  t   : model.Type,
  name: []const u8,
  args: []model.Node.UnresolvedCall.ProtoArg,
) !*model.Node {
  const subject = try self.genValueNode(
    (try self.ctx.values.@"type"(pos, t)).value());
  const access = try self.node_gen.uAccess(pos, subject,
    (try self.node_gen.literal(pos, .text, name)).node(), 0);
  return (try self.node_gen.uCall(pos, .{
    .target          = access.node(),
    .proto_args      = args,
    .first_block_arg = args.len,
  })).node();
}

/// interprets calls to \add, \sub, \mult and \div.
/// each of those will become a call to a member function of a numeric type (if
/// target is given) or the result dimension (if target is null):
///  * \add become a call to the "add" function.
///  * \sub becomes al call to the "sub" function.
///  * \mult and \div become calls to the "scale" function.
///    calling "scale" on the target type directly will prevent unnecessary
///    precision loss and immediately apply the correct rounding.
fn tryInterpretIntrinsicOp(
  self  : *Interpreter,
  nop   : *model.Node.IntrinsicOp,
  stage : Stage,
  target: ?*const model.Type.Numeric,
) nyarna.Error!?*model.Expression {
  const pos = nop.node().pos;
  const plan = switch ((try self.intrinsicOpPlan(nop, stage)) orelse return null) {
    .poison => return try self.ctx.createValueExpr(
      try self.ctx.values.poison(pos)),
    .ok => |ok| ok,
  };
  const result_t = if (target) |n| (
    if (n.dimension == plan.result) n.typedef() else plan.result.typedef()
  ) else plan.result.typedef();
  const types  = self.ctx.types();
  const number = types.system.number;
  var args: std.ArrayList(model.Node.UnresolvedCall.ProtoArg) = .empty;
  const alloc = self.allocator();
  switch (nop.kind) {
    .eq, .neq, .lt, .gt, .lte, .gte => {
      const name = @tagName(nop.kind);
      if (plan.common) |tt| {
        for (nop.operands) |op| {
          const expr = (
            try self.associate(op, tt.predef(), stage)
          ) orelse return null;
          try args.append(alloc, .{
            .kind = .position, .content = try self.node_gen.expression(expr),
            .had_explicit_block_config = false,
          });
        }
        const call = try self.typeFuncCall(pos, tt, name, args.items);
        return try self.tryInterpret(call, stage);
      }
      for (nop.operands, plan.dims) |op, dim| {
        const node = (
          try self.numericOperand(op, dim, dim.typedef(), stage)
        ) orelse return null;
        try args.append(alloc, .{
          .kind = .position, .content = node,
          .had_explicit_block_config = false,
        });
      }
      const call = try self.typeFuncCall(
        pos, plan.dims[0].typedef(), name, args.items);
      return try self.tryInterpret(call, stage);
    },
    // all operands are values of the common dimension.
    .add, .sub => {
      for (nop.operands, plan.dims) |op, dim| {
        const node = (
          try self.numericOperand(op, dim, dim.typedef(), stage)
        ) orelse return null;
        try args.append(alloc, .{
          .kind = .position, .content = node,
          .had_explicit_block_config = false,
        });
      }
      const name = if (nop.kind == .add) "add" else "sub";
      const call = try self.typeFuncCall(pos, result_t, name, args.items);
      return try self.tryInterpret(call, stage);
    },
    .mult, .div => {},
  }
  const base = (
    try self.numericOperand(nop.operands[0], plan.dims[0], result_t, stage)
  ) orelse return null;
  try args.append(alloc, .{
    .kind = .position, .content = base, .had_explicit_block_config = false,
  });
  switch (nop.kind) {
    .add, .sub, .eq, .neq, .lt, .gt, .lte, .gte => unreachable,
    .mult => for (nop.operands[1..], plan.dims[1..]) |op, dim| {
      const node = (
        try self.numericOperand(op, dim, number, stage)
      ) orelse return null;
      try args.append(alloc, .{
        .kind = .position, .content = node, .had_explicit_block_config = false,
      });
    },
    .div => {
      const den = (
        try self.numericOperand(
          nop.operands[1], plan.dims[1], plan.dims[1].typedef(), stage)
      ) orelse return null;
      const inverted = try self.typeFuncCall(
        den.pos, plan.dims[1].typedef(), "invert", try alloc.dupe(
          model.Node.UnresolvedCall.ProtoArg, &.{.{
            .kind = .position, .content = den,
            .had_explicit_block_config = false,
          }}));
      const expr = (try self.tryInterpret(inverted, stage)) orelse return null;
      try args.append(alloc, .{
        .kind    = .position,
        .content = try self.node_gen.expression(
          try self.reinterpretAs(expr, number)),
        .had_explicit_block_config = false,
      });
    },
  }
  for (plan.factors) |f| {
    const value = try self.ctx.values.numScalar(
      pos, &number.named.data.dimension, null, f, 0);
    try args.append(alloc, .{
      .kind    = .position,
      .content = try self.genValueNode(value.value()),
      .had_explicit_block_config = false,
    });
  }
  if (nop.exp) |exp| try args.append(alloc, .{
    .kind = .{.named = "exp"}, .content = exp,
    .had_explicit_block_config = false,
  });
  if (nop.rounding) |r| try args.append(alloc, .{
    .kind = .{.named = "rounding"}, .content = r,
    .had_explicit_block_config = false,
  });
  const call = try self.typeFuncCall(pos, result_t, "scale", args.items);
  return try self.tryInterpret(call, stage);
}

const RelationOperand = struct {
  dim: *model.Type.Dimension,
  /// the symbol that names the dimension. null if the dimension is the result
  /// of a call that has been evaluated, which no symbol names.
  sym: ?*model.Symbol,
};

/// interprets an operand of a relationship, which must reference a dimension
/// via a symbol (possibly via access, e.g. `\Duration::Inverse`) or be a call
/// that can be evaluated statically and returns a dimension.
fn relationOperand(self: *Interpreter, node: *model.Node) !?RelationOperand {
  try Resolver.init(self, .{.kind = .final}).resolve(node);
  var cur = node;
  const sym: ?*model.Symbol = while (true) switch (cur.data) {
    .resolved_symref   => |rs| break rs.sym,
    .resolved_access   => |ra| cur = ra.base,
    .unresolved_access => |ua| cur = ua.subject,
    // evaluated below. Errors in a call that cannot be evaluated are reported
    // by that.
    .resolved_call, .unresolved_call => break null,
    else => {
      self.ctx.logger.InvalidRelationOperand(node.pos);
      return null;
    },
  };
  const expr = (
    try self.associate(node, self.ctx.types().@"type"().predef(),
      .{.kind = .final})
  ) orelse return null;
  const t = switch ((try self.ctx.evaluate(expr)).data) {
    .@"type" => |tv| tv.t,
    else     => return null,
  };
  switch (t) {
    .named => |named| switch (named.data) {
      .dimension => |*d| return .{.dim = d, .sym = sym},
      .poison    => return null,
      else       => {},
    },
    .structural => {},
  }
  self.ctx.logger.NotADimension(&.{t.at(node.pos)});
  return null;
}

/// establishes the relationships defined in a relations block.
pub fn establishRelations(
  self: *Interpreter,
  node: *model.Node.Relations,
) !void {
  const block_base = self.relationships.next_block;
  var num_blocks: u32 = 0;
  for (node.items) |*item| {
    num_blocks = @max(num_blocks, item.block + 1);
    try self.establishRelation(item, block_base + item.block);
  }
  self.relationships.next_block = block_base + num_blocks;
}

fn establishRelation(
  self : *Interpreter,
  item : *const model.Node.Relations.Item,
  block: u32,
) !void {
  var operands: [3]RelationOperand = undefined;
  var ok = true;
  for ([_]*model.Node{item.lhs, item.rhs1, item.rhs2}, 0..) |node, i| {
    if (try self.relationOperand(node)) |operand| operands[i] = operand else ok = false;
  }
  var factor = model.Num.fromInt(1);
  if (item.factor) |lit| {
    switch (Parser.LiteralNumber.from(lit.content)) {
      .success => |num| if (num.suffix.len > 0) {
        self.ctx.logger.InvalidNumber(lit.node().pos, lit.content);
        ok = false;
      } else if (num.num.numerator <= 0) {
        self.ctx.logger.FactorMustBePositive(lit.node().pos, lit.content);
        ok = false;
      } else {
        factor = num.num.canonical();
      },
      .invalid => {
        self.ctx.logger.InvalidNumber(lit.node().pos, lit.content);
        ok = false;
      },
      .too_large => {
        self.ctx.logger.NumberTooLarge(lit.node().pos, lit.content);
        ok = false;
      },
    }
  }
  if (!ok) return;
  // the inverse is calculated on demand by Relationship.inverseFactor(), so
  // we must make sure here that it can be represented.
  if (model.Relationship.invert(factor) == null) {
    self.ctx.logger.NumberTooLarge(item.factor.?.node().pos,
      item.factor.?.content);
    return;
  }

  const rel = try self.ctx.global().create(model.Relationship);
  rel.* = .{
    .dims   = .{operands[0].dim, operands[1].dim, operands[2].dim},
    .factor = factor,
    .pos    = item.pos,
  };
  if (try Relationships.validate(rel, self.ctx.types())) |invalid| {
    switch (invalid) {
      .number         => self.ctx.logger.RelationOnNumber(item.pos),
      .both_sides     => |dim| self.ctx.logger.DimensionOnBothSides(
        &.{dim.typedef().at(item.pos)}
      ),
      .inverse_square => |dim| self.ctx.logger.InverseIsSquare(
        &.{dim.typedef().at(item.pos)}
      ),
    }
    return;
  }

  // a dimension that no symbol names does not limit the relationship's
  // lifetime.
  var anchor: usize = 0;
  for (operands) |operand| if (operand.sym) |sym| {
    anchor = @max(anchor, self.symbolScopeDepth(sym));
  };
  // relationships are exported unless they are flagged. `{override}` implies
  // `{private}`.
  const exported = item.flag == null;
  const established = try self.relationships.establish(self, rel, .{
    .override = if (item.flag) |f| (
      if (f.kind == .override) f.pos else null
    ) else null,
    .block    = block,
    .anchor   = anchor,
    .exported = exported,
  });
  if (established and exported) {
    // exported relationships must not conflict with each other, even if their
    // lifetimes within this module do not overlap.
    const unique = try self.export_relationships.establish(self, rel, .{
      .anchor       = 1,
      .export_check = true,
    });
    if (unique) {
      try self.loader.public_relationships.append(self.ctx.global(), rel);
    }
  }
}

pub fn interpret(
  self : *Interpreter,
  input: *model.Node,
) nyarna.Error!*model.Expression {
  return if (try self.tryInterpret(input, .{.kind = .final})) |expr| expr
  else try self.ctx.createValueExpr(try self.ctx.values.poison(input.pos));
}

pub fn interpretAs(
  self : *Interpreter,
  input: *model.Node,
  item : model.SpecType,
) nyarna.Error!*model.Expression {
  return if (try self.associate(input, item, .{.kind = .final})) |expr| expr
  else try self.ctx.createValueExpr(try self.ctx.values.poison(input.pos));
}

/// the type of the plain text that is the default value of a location without
/// explicit type (see Node.Literal.untyped_default). Text that looks like a
/// number (see Parser.LiteralNumber) is a value of the dimension given by its
/// suffix, which is Number if there is none. It is an error if the suffix does
/// not belong to a dimension in scope; to get text that looks like a number,
/// the default must be given as `\Text(…)`. Any other text is of type Text.
/// Errors are logged once and turn the node into poison.
fn untypedDefaultType(
  self : *Interpreter,
  input: *model.Node,
) nyarna.Error!model.Type {
  const lit = &input.data.literal;
  return switch (Parser.LiteralNumber.from(lit.content)) {
    .success, .too_large => if (
      try self.literalDimension(input)
    ) |dim| dim.typedef() else blk: {
      input.data = .poison;
      break :blk self.ctx.types().poison();
    },
    .invalid => self.ctx.types().text(),
  };
}

pub fn resolveSymbol(
  self      : *Interpreter,
  pos       : model.Position,
  ns        : u15,
  nschar_len: u3,
  name      : []const u8,
) !*model.Node {
  var syms = &self.namespaces.items[ns].data;
  const ret = try self.allocator().create(model.Node);
  ret.* = .{
    .pos  = pos,
    .data = if (syms.get(name)) |sym| .{
      .resolved_symref = .{
        .ns       = ns,
        .sym      = sym,
        .name_pos = pos.trimFrontChar(nschar_len),
      },
    } else .{
      .unresolved_symref = .{
        .ns = ns, .name = name, .nschar_len = nschar_len,
      }
    },
  };
  return ret;
}

/// Calculate the supremum of the given nodes' types and return it.
///
/// Substructures will be interpreted as necessary (see doc on probeType).
/// If some substructure cannot be interpreted, null is returned.
fn probeNodeList(
  self  : *Interpreter,
  nodes : []const *model.Node,
  stage : Stage,
  sloppy: bool,
) !?model.Type {
  var sup: model.Type = self.ctx.types().every();
  var already_poison = false;
  var seen_unfinished = false;
  for (nodes, 0..) |node, i| {
    const t = (try self.probeType(node, stage, sloppy)) orelse {
      seen_unfinished = true;
      continue;
    };
    if (t.isNamed(.poison)) {
      already_poison = true;
      continue;
    }
    const new = try self.ctx.types().sup(sup, t);
    if (new.isNamed(.poison)) {
      if (self.ctx.types().convertible(t, sup)) continue;
      already_poison = true;
      const found = for (nodes[0..i]) |prev| {
        const prev_t = (
          try self.probeType(prev, stage, sloppy)
        ) orelse continue;
        if (prev_t.isNamed(.poison)) continue;
        if ((try self.ctx.types().sup(t, prev_t)).isNamed(.poison)) {
          self.ctx.logger.IncompatibleTypes(&.{
            t.at(node.pos), prev_t.at(prev.pos),
          });
          break true;
        }
      } else false;
      if (!found) {
        const pos = nodes[0].pos.span(nodes[i - 1].pos);
        self.ctx.logger.IncompatibleTypes(&.{t.at(node.pos), sup.at(pos)});
      }
    } else sup = new;
  }
  if (already_poison) {
    // we could not set nodes to .poison directly before, so that we could
    // issue correct error messages. but we do it now so that the issues will
    // not be reported again.
    sup = self.ctx.types().every();
    for (nodes) |node| {
      const t = (try self.probeType(node, stage, sloppy)) orelse continue;
      const new = try self.ctx.types().sup(sup, t);
      if (new.isNamed(.poison)) {
        // the node is interpreted to report errors in its own content. It is
        // poisoned regardless of the result: an expression would keep the
        // type that conflicts with the other nodes, and the conflict would be
        // reported again whenever the list is probed again (e.g. in the
        // iterations of the function return type calculation).
        _ = try self.tryInterpret(node, .{.kind = .final});
        node.data = .poison;
      } else sup = new;
    }
  }

  return if (seen_unfinished) null
  else if (already_poison) self.ctx.types().poison()
  else sup;
}

/// Calculate the supremum of all scalar types in the given node's Types.
/// considered are direct scalar types, as well as scalar types in
/// concatenations, optionals and paragraphs.
///
/// returns null only in the event of unfinished nodes.
fn probeForScalarType(
  self : *Interpreter,
  input: *model.Node,
  stage: Stage,
) !?model.Type {
  const t = (try self.probeType(input, stage, true)) orelse return null;
  if (t.isNamed(.poison)) return self.ctx.types().poison();
  return Types.containedScalar(t) orelse return self.ctx.types().@"void"();
}

/// returns the type of a reference to the given symbol, for probing the type of
/// `node`. A reference to a keyword is an error since keywords must be called.
/// It is reported (like `tryInterpretSymref` does) and the node is poisoned,
/// so that it is not reported again.
fn probeSymbolType(
  self: *Interpreter,
  node: *model.Node,
  sym : *model.Symbol,
) !model.Type {
  switch (sym.data) {
    .func => |func| if (func.sig().isKeyword()) {
      self.ctx.logger.KeywordMustBeCalled(node.pos);
      node.data = .poison;
      return self.ctx.types().poison();
    },
    else => {},
  }
  return try self.typeFromSymbol(sym);
}

fn typeFromSymbol(self: *Interpreter, sym: *model.Symbol) !model.Type {
  const callable = switch (sym.data) {
    .func      => |f| f.callable,
    .variable  => |v| return v.spec.t,
    .@"type"   => |t| return try self.ctx.types().typeType(t),
    .prototype => |pt| return switch (pt) {
      .record =>
        self.ctx.types().constructors.prototypes.record.callable.?.typedef(),
      .concat =>
        self.ctx.types().constructors.prototypes.concat.callable.?.typedef(),
      .list =>
        self.ctx.types().constructors.prototypes.list.callable.?.typedef(),
      else => self.ctx.types().prototype(),
    },
    .poison => return self.ctx.types().poison(),
  };
  // references to keywords must not be used as standalone values.
  std.debug.assert(!callable.sig.isKeyword());
  return callable.typedef();
}

/// if `probing` is true, the caller only needs to know the type of the `\if`,
/// so the condition does not need to be interpreted.
fn tryResolveIfCond(
  self   : *Interpreter,
  ifn    : *model.Node.If,
  stage  : Stage,
  probing: bool,
) nyarna.Error!CheckResult {
  if (ifn.variable_state != .unprocessed) {
    if (ifn.condition.data.expression.expected_type.isNamed(.poison)) {
      return .poison;
    } else return .success;
  }
  // an `\if` in a template is executed when the template is defined, so the
  // condition is only known to depend on a parameter once the template has
  // been applied.
  const level = ifn.then.root.level;
  if (
    !ifn.depends_on_arg and level != 0 and
    model.Node.containsArgument(ifn.condition, level)
  ) ifn.depends_on_arg = true;
  const cond_expr = (
    if (ifn.condition.data == .literal) (
      try self.interpretWithTargetScalar(
        ifn.condition, self.ctx.types().system.boolean.predef(), stage)
    ) else try self.tryInterpret(ifn.condition, stage)
  ) orelse {
    // intrinsic ops (e.g. comparisons) are not interpreted in the intermediate
    // stage, since generating their call is deferred. A comparison is known to
    // be a Bool, which is all that is needed to probe the type of the `\if`
    // (e.g. for inferring the return type of a function). The condition is
    // interpreted when the final stage is reached.
    if (
      probing and ifn.condition.data == .intrinsic_op and
      stage.kind == .intermediate
    ) {
      if (try self.probeType(ifn.condition, stage, false)) |ct| {
        if (ct.isNamed(.poison)) return .poison;
        if (ct.eql(self.ctx.types().system.boolean)) return .success;
      }
    }
    return .unfinished;
  };
  ifn.condition.data = .{.expression = cond_expr};

  switch (cond_expr.expected_type) {
    .structural => |strct| switch (strct.*) {
      .optional => |opt| {
        lib.reportCaptures(self, ifn.then, 1);
        ifn.variable_state = if (ifn.then.capture.len > 0) blk: {
          const container =
            try self.ctx.global().create(model.VariableContainer);
          container.* = .{.num_values = 1};
          const cap = ifn.then.capture[0];
          const sym = try self.ctx.global().create(model.Symbol);
          sym.* = .{
            .defined_at = cap.pos,
            .name       = cap.name,
            .data       = .{.variable = .{
              .spec       = opt.inner.at(cap.pos),
              .container  = container,
              .offset     = 0,
              .kind       = .given,
              .template_dependent = ifn.depends_on_arg,
            }},
            .parent_type = null,
            .level = ifn.then.root.level,
          };

          {
            const mark = try self.markSyms();
            defer self.resetSyms(mark);
            if (try self.namespace(cap.ns).tryRegister(self, sym)) {
              try Resolver.init(self, .{.kind = .intermediate}).resolve(
                ifn.then.root);
            }
          }

          break :blk .{.generated = &sym.data.variable};
        } else .none;
        return .success;
      },
      else => {},
    },
    .named => |named| switch (named.data) {
      .@"enum" => |*enum_type| if (
        enum_type == &self.ctx.types().system.boolean.named.data.@"enum"
      ) {
        lib.reportCaptures(self, ifn.then, 0);
        ifn.variable_state = .none;
        return .success;
      },
      .poison => {
        // the capture variable is still established, with poison as type, so
        // that references to it in the body don't cause follow-up errors.
        lib.reportCaptures(self, ifn.then, 1);
        if (ifn.then.capture.len > 0) {
          const container =
            try self.ctx.global().create(model.VariableContainer);
          container.* = .{.num_values = 1};
          const cap = ifn.then.capture[0];
          const sym = try self.ctx.global().create(model.Symbol);
          sym.* = .{
            .defined_at = cap.pos,
            .name       = cap.name,
            .data       = .{.variable = .{
              .spec       = self.ctx.types().poison().at(cap.pos),
              .container  = container,
              .offset     = 0,
              .kind       = .given,
              .template_dependent = ifn.depends_on_arg,
            }},
            .parent_type = null,
            .level = ifn.then.root.level,
          };
          const mark = try self.markSyms();
          defer self.resetSyms(mark);
          if (try self.namespace(cap.ns).tryRegister(self, sym)) {
            try Resolver.init(self, .{.kind = .intermediate}).resolve(
              ifn.then.root);
          }
        }
        ifn.variable_state = .none;
        return .poison;
      },
      else => {},
    }
  }
  self.ctx.logger.InvalidIfCondType(&.{
    ifn.condition.data.expression.expected_type.at(ifn.condition.pos)
  });
  ifn.variable_state = .none;
  return .poison;
}

/// Returns the given node's type, if it can be calculated. If the node or its
/// substructures cannot be fully interpreted, null is returned.
///
/// This will modify the given node by interpreting all substructures that
/// are guaranteed not to be type-dependent on context. This means that all
/// nodes are evaluated except for literal nodes, paragraphs, concatenations
/// transitively.
///
/// Semantic errors that are discovered during probing will be logged and lead
/// to poison being returned if stage.kind != .intermediate.
pub fn probeType(
  self  : *Interpreter,
  node  : *model.Node,
  stage : Stage,
  sloppy: bool,
) nyarna.Error!?model.Type {
  switch (node.data) {
    .gen_concat, .gen_enum, .gen_intersection, .gen_list, .gen_map,
    .gen_dimension, .gen_numeric, .gen_optional, .gen_sequence, .gen_record,
    .gen_textual, .gen_unique => if (sloppy) (
      return self.ctx.types().@"type"()
    ) else if (try self.tryInterpret(node, stage)) |expr| {
      node.data = .{.expression = expr};
      return expr.expected_type;
    } else return null,
    .assign, .builtingen, .builtin_type, .@"for", .funcgen, .highlighter,
    .import, .matcher, .root_def, .vt_setter, .type_of, .annotation_of, .params, .unroll, .annotate,
    .location_annotations, .when =>
      if (try self.tryInterpret(node, stage)) |expr| {
        node.data = .{.expression = expr};
        return expr.expected_type;
      } else return null,
    .backend => return null,
    .capture => |cpt| return try self.probeType(cpt.content, stage, sloppy),
    .concat  => |con| {
      var inner =
        (try self.probeNodeList(con.items, stage, sloppy)) orelse return null;
      if (!inner.isNamed(.poison)) {
        inner = (try self.ctx.types().concat(inner)) orelse blk: {
          if (isTextCoercibleScalar(inner)) break :blk self.ctx.types().text();
          self.ctx.logger.InvalidInnerConcatType(&.{inner.at(node.pos)});
          break :blk self.ctx.types().poison();
        };
      }
      if (inner.isNamed(.poison)) {
        node.data = .poison;
      }
      return inner;
    },
    .definition    => return self.ctx.types().definition(),
    .expression    => |e| return e.expected_type,
    .intrinsic_op  => |*nop| switch (
      (try self.intrinsicOpPlan(nop, stage)) orelse return null
    ) {
      .poison => {
        // errors have been logged; don't log them again.
        node.data = .poison;
        return self.ctx.types().poison();
      },
      .ok => |ok| return if (model.Node.IntrinsicOp.isComparison(nop.kind)) (
        self.ctx.types().system.boolean
      ) else ok.result.typedef(),
    },
    .relations     => return self.ctx.types().void(),
    .gen_prototype => return self.ctx.types().prototype(),
    .@"if"         => |*ifn| switch (
      try self.tryResolveIfCond(ifn, stage, true)
    ) {
      .success => if (ifn.@"else") |en| {
        const t = try self.probeNodeList(
          &.{ifn.then.root, en}, stage, sloppy);
        // incompatible branches have been reported. Mark the node so that this
        // won't be reported again when the node is probed or interpreted.
        if (t) |pt| if (pt.isNamed(.poison)) {
          node.data = .poison;
        };
        return t;
      } else {
        // without a branch for the else case, the result may be void.
        const t = (
          try self.probeType(ifn.then.root, stage, sloppy)
        ) orelse return null;
        if (t.isNamed(.poison)) return t;
        return try self.ctx.types().sup(t, self.ctx.types().@"void"());
      },
      .poison     => return self.ctx.types().poison(),
      .unfinished => return null,
    },
    .literal       => |*l| if (l.untyped_default) {
      return try self.untypedDefaultType(node);
    } else return self.ctx.types().litType(l),
    .location => return self.ctx.types().location(),
    .map      => |*map| {
      // will be calculated when we need it first.
      var input_type: ?model.Type = null;
      const calc_inner_type = if (map.func) |func| (
        switch (try Resolver.init(self, stage).resolveChain(func)) {
          .runtime => |rc| switch (rc.t) {
            .structural => |strct| switch (strct.*) {
              .callable => |*call| call.sig.returns.at(func.pos),
              else => null,
            },
            .named => null,
          },
          .sym_ref => |sr| switch (sr.sym.data) {
            .func     => |sf| sf.callable.sig.returns.at(func.pos),
            .variable => |v| switch (v.spec.t) {
              .structural => |strct| switch (strct.*) {
                .callable => |*call| call.sig.returns.at(func.pos),
                else => null,
              },
              .named => null,
            },
            .@"type" => |t| switch (try self.ctx.types().typeType(t)) {
              .structural => |strct| switch (strct.*) {
                .callable => |*call| call.sig.returns.at(func.pos),
                else => null,
              },
              .named => null,
            },
            else => null,
          },
          .function_returning => |fr| (
            if (fr.returns.isNamed(.poison)) (
              self.ctx.types().every()
            ) else fr.returns
          ).at(func.pos),
          .failed => return null,
          .poison => null,
        }
      ) else blk: {
        input_type = (
          try self.probeType(map.input, stage, sloppy)
        ) orelse return null;
        switch (input_type.?) {
          .structural => |strct| switch (strct.*) {
            .concat   => |*con| break :blk con.inner.at(map.input.pos),
            .list     => |*lst| break :blk lst.inner.at(map.input.pos),
            .sequence => |*seq| break :blk (
              try self.ctx.types().seqInnerType(seq)
            ).at(map.input.pos),
            else => break :blk null,
          },
          .named => break :blk null,
        }
      };
      const inner_type = calc_inner_type orelse {
        // something's not right. call interpret to log errors.
        _ = try self.tryInterpret(node, stage);
        return self.ctx.types().poison();
      };
      if (map.collector) |coll| {
        if (try self.tryInterpret(coll, stage)) |expr| {
          const value = try self.ctx.evaluate(expr);
          expr.data = .{.value = value};
          coll.data = .{.expression = expr};
          switch (value.data) {
            .poison    => return self.ctx.types().poison(),
            .prototype => |pv| switch (pv.pt) {
              .list => if (try self.ctx.types().list(inner_type.t)) |lt| (
                return lt
              ),
              .concat => if (try self.ctx.types().concat(inner_type.t)) |ct| (
                return ct
              ),
              .sequence => {
                var builder = Types.SequenceBuilder.init(
                  self.ctx.types(), self.allocator(), true);
                const res = try builder.push(inner_type, true);
                res.report(inner_type, self.ctx.logger);
                if (res == .success) return (try builder.finish(null, null)).t;
              },
              else => {},
            },
            else => {},
          }
          // collector is not right, log errors
          _ = try self.tryInterpret(node, stage);
          return self.ctx.types().poison();
        } else return null;
      } else {
        const it = input_type orelse (
          try self.probeType(map.input, stage, sloppy)
        ) orelse return null;
        switch (it) {
          .structural => |strct| switch (strct.*) {
            .list => if (try self.ctx.types().list(inner_type.t)) |lt| (
              return lt
            ),
            .concat => if (try self.ctx.types().concat(inner_type.t)) |ct| (
              return ct
            ),
            .sequence => {
              var builder = Types.SequenceBuilder.init(
                self.ctx.types(), self.allocator(), true);
              const res = try builder.push(inner_type, true);
              res.report(inner_type, self.ctx.logger);
              if (res == .success) return (try builder.finish(null, null)).t;
            },
            else => {},
          },
          else => {},
        }
        // input has invalid type, log errors
        _ = try self.tryInterpret(node, stage);
        return self.ctx.types().poison();
      }
    },
    .match    => |*match| {
      // the type of the match includes the types of the generated cases.
      if (match.generic != null) switch (
        try self.expandGenericCases(match, stage)
      ) {
        .unfinished => return null,
        .poison     => {
          node.data = .poison;
          return self.ctx.types().poison();
        },
        .success    => {},
      };
      switch (try self.ensureMatchTypesPresent(match.cases, stage)) {
        .unfinished => return null,
        .poison     => {
          node.data = .poison;
          return self.ctx.types().poison();
        },
        .success => {
          var ret = self.ctx.types().every();
          var seen_poison = false;
          for (match.cases, 0..) |case, i| {
            if (try self.probeType(case.content.root, stage, sloppy)) |t| {
              if (t.isNamed(.poison)) {
                seen_poison = true;
              } else {
                const new = try self.ctx.types().sup(ret, t);
                if (new.isNamed(.poison)) {
                  seen_poison = true;
                  case.content.root.data = .poison;
                  self.ctx.logger.IncompatibleTypes(&.{
                    t.at(case.content.root.pos),
                    ret.at(match.cases[0].content.root.pos.span(
                      match.cases[i-1].content.root.pos))
                  });
                } else ret = new;
              }
            } else return null;
          }
          if (seen_poison) return self.ctx.types().poison();
          return ret;
        }
      }
    },
    .output          => return self.ctx.types().output(),
    .resolved_access => |*ra| {
      var t = (try self.probeType(ra.base, stage, sloppy)).?;
      for (ra.path) |item| t = switch(item) {
        .field => |field| Types.descend(field.t.typedef(), field.index),
      };
      return t;
    },
    .resolved_call => |*rc| {
      if (rc.sig.returns.isNamed(.ast)) {
        const is_macro = calledMacro(rc) != null;
        // this is a keyword call. tryInterpretCall will attempt to
        // execute it.
        if (try self.tryInterpretCall(rc, stage)) |expr| {
          node.data = .{.expression = expr};
          return expr.expected_type;
        }
        // a macro whose arguments cannot be evaluated yet stays as it is.
        if (is_macro and node.data == .resolved_call) return null;
        // tryInterpretCall *will* have either called the keyword or
        // generated poison. The keyword may have returned an unresolvable
        // node, on which we recurse.
        std.debug.assert(node.data != .resolved_call);
        return try self.probeType(node, stage, sloppy);
      } else return rc.sig.returns;
    },
    .macro_arg       => return null,
    .unrolled        => |*un| {
      var trace = unrollTrace(un);
      trace.push(&self.ctx.logger.reporter.trace);
      defer trace.pop(&self.ctx.logger.reporter.trace);
      return try self.probeType(un.inner, stage, sloppy);
    },
    .resolved_symref => |*ref| return try self.probeSymbolType(node, ref.sym),
    .seq             => |*seq| {
      var builder = nyarna.Types.SequenceBuilder.init(
        self.ctx.types(), self.allocator(), false);
      var seen_unfinished = false;
      for (seq.items) |*item| {
        if (try self.probeType(item.content, stage, sloppy)) |t| {
          const st = t.at(item.content.pos);
          const res = try builder.push(st, false);
          if (res != .success) {
            item.content.data = .poison;
            res.report(st, self.ctx.logger);
          }
        } else seen_unfinished = true;
      }
      return
        if (seen_unfinished) null else (try builder.finish(null, null)).t;
    },
    .unresolved_access, .unresolved_call, .unresolved_symref => {
      return switch (try Resolver.init(self, stage).resolveChain(node)) {
        .runtime => |*rc| rc.t,
        .sym_ref => |*sr| try self.probeSymbolType(node, sr.sym),
        .failed, .function_returning => null,
        .poison  => blk: {
          node.data = .poison;
          break :blk self.ctx.types().poison();
        },
      };
    },
    .list_literal, .map_literal => switch (
      try self.resolveCollection(node, null, stage)
    ) {
      .unresolved => return null,
      .resolved   => return try self.probeType(node, stage, sloppy),
    },
    .varargs => |*varargs| return varargs.t.typedef(),
    .varmap  => |*varmap| return varmap.t.typedef(),
    .void    => return self.ctx.types().void(),
    .poison  => return self.ctx.types().poison(),
    // the variables are established by the owner of the frame. If it doesn't
    // do that, there is no such owner.
    .var_decl => {
      if (stage.kind == .intermediate) return null;
      self.ctx.logger.VariablesNotEstablished(node.pos);
      node.data = .poison;
      return self.ctx.types().poison();
    },
  }
}

pub fn genValueNode(
  self   : *Interpreter,
  content: *model.Value,
) !*model.Node {
  return try self.node_gen.expression(try self.ctx.createValueExpr(content));
}

/// creates the value of an enum literal `.foo`. It can be coerced to an enum
/// type, which is done statically here. It cannot be coerced to anything else.
fn createEnumLiteral(
  self: *Interpreter,
  l   : *model.Node.Literal,
  spec: model.SpecType,
) nyarna.Error!*model.Value {
  switch (spec.t) {
    .structural => |struc| switch (struc.*) {
      .optional => |*op| return try self.createEnumLiteral(
        l, op.inner.at(spec.pos)),
      else => {},
    },
    .named => |ti| switch (ti.data) {
      .@"enum" => |*e| {
        return if (try self.ctx.enumFrom(l.node().pos, l.content, e)) |ev|
          ev.value() else try self.ctx.values.poison(l.node().pos);
      },
      .enum_literal => return (try self.ctx.values.textScalar(
        l.node().pos, spec.t, try self.ctx.global().dupe(u8, l.content)
      )).value(),
      else => {},
    },
  }
  self.ctx.logger.ExpectedExprOfTypeXGotY(
    &.{self.ctx.types().litType(l).at(l.node().pos), spec});
  return try self.ctx.values.poison(l.node().pos);
}

fn createTextLiteral(
  self: *Interpreter,
  l   : *model.Node.Literal,
  spec: model.SpecType,
) nyarna.Error!*model.Value {
  if (l.kind == .enum_literal) return try self.createEnumLiteral(l, spec);
  switch (spec.t) {
    .structural => |struc| return switch (struc.*) {
      .optional => |*op|
        try self.createTextLiteral(l, op.inner.at(spec.pos)),
      .concat => |*con|
        try self.createTextLiteral(l, con.inner.at(spec.pos)),
      .sequence => |*seq| blk: {
        if (seq.direct) |direct| {
          if (Types.containedScalar(direct)) |scalar| {
            break :blk try self.createTextLiteral(l, scalar.at(spec.pos));
          }
        }
        const lt = self.ctx.types().litType(l);
        self.ctx.logger.ExpectedExprOfTypeXGotY(
          &.{lt.at(l.node().pos), spec});
        break :blk self.ctx.values.poison(l.node().pos);
      },
      .list, .hashmap, .callable => blk: {
        const lt = self.ctx.types().litType(l);
        self.ctx.logger.ExpectedExprOfTypeXGotY(
          &.{lt.at(l.node().pos), spec});
        break :blk try self.ctx.values.poison(l.node().pos);
      },
      .intersection => |*inter| if (inter.scalar) |scalar| {
        return try self.createTextLiteral(l, scalar.at(spec.pos));
      } else {
        const lt = self.ctx.types().litType(l);
        self.ctx.logger.ExpectedExprOfTypeXGotY(
          &.{lt.at(l.node().pos), spec});
        return try self.ctx.values.poison(l.node().pos);
      }
    },
    .named => |ti| switch (ti.data) {
      .textual => |*txt| return if (
        try self.ctx.textFromString(
          l.node().pos, try self.ctx.global().dupe(u8, l.content), txt)
      ) |scalar| scalar.value() else try self.ctx.values.poison(l.node().pos),
      .numeric => |*n| {
        return if (
          try self.ctx.numericFromText(l.node().pos, l.content, n)
        ) |nv| nv.value()
        else try self.ctx.values.poison(l.node().pos);
      },
      .dimension => |*d| {
        return if (
          try self.ctx.dimFromText(l.node().pos, l.content, d)
        ) |nv| nv.value()
        else try self.ctx.values.poison(l.node().pos);
      },
      .@"enum" => |*e| {
        if (l.verse) {
          // enum values are given as enum literals in verse.
          self.ctx.logger.ExpectedExprOfTypeXGotY(
            &.{self.ctx.types().litType(l).at(l.node().pos), spec});
          return try self.ctx.values.poison(l.node().pos);
        }
        return if (try self.ctx.enumFrom(l.node().pos, l.content, e)) |ev|
          ev.value() else try self.ctx.values.poison(l.node().pos);
      },
      .record => {
        const lt = self.ctx.types().litType(l);
        self.ctx.logger.ExpectedExprOfTypeXGotY(
          &.{lt.at(l.node().pos), spec});
        return self.ctx.values.poison(l.node().pos);
      },
      .space => if (l.kind == .space) {
        return (try self.ctx.values.textScalar(
          l.node().pos, spec.t, try self.ctx.global().dupe(u8, l.content))
        ).value();
      } else {
        const lt = self.ctx.types().literal();
        self.ctx.logger.ExpectedExprOfTypeXGotY(
          &.{lt.at(l.node().pos), spec});
        return self.ctx.values.poison(l.node().pos);
      },
      .literal => return (try self.ctx.values.textScalar(
        l.node().pos, spec.t, try self.ctx.global().dupe(u8, l.content)
      )).value(),
      else => return (try self.ctx.values.textScalar(
        l.node().pos,
        if (l.kind == .text) self.ctx.types().literal()
        else self.ctx.types().space(),
        try self.ctx.global().dupe(u8, l.content)
      )).value(),
    },
  }
}

fn probeCheckOrPoison(
  self : *Interpreter,
  input: *model.Node,
  t    : model.Type,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  std.debug.assert(stage.kind != .resolve);
  var actual_type = (
    try self.probeType(input, stage, false)
  ) orelse return null;
  if (
    !actual_type == .poison and
    !self.ctx.types().lesserEqual(actual_type, t)
  ) {
    actual_type = .poison;
    self.ctx.logger.ExpectedExprOfTypeXGotY(
      input.pos, &[_]model.Type{t, actual_type});
  }
  return if (actual_type == .poison)
    try self.ctx.createValueExpr(try self.ctx.values.poison(input.pos))
  else null;
}

/// removes any .space type from concats and paragraphs within t and t itself
/// if the given expression is a concatenation in which only one item is not
/// void, returns that item. Else, returns the expression itself. Items that
/// are void but have to be evaluated (assignments, calls) must not be dropped,
/// so only void values (the whitespace that has been dropped) are skipped.
fn unwrapSingleItem(expr: *model.Expression) *model.Expression {
  switch (expr.data) {
    .concatenation => |items| {
      var single: ?*model.Expression = null;
      for (items) |item| {
        if (item.expected_type.isNamed(.void)) {
          if (item.data == .value) continue;
          return expr;
        }
        if (single != null) return expr;
        single = item;
      }
      return single orelse expr;
    },
    else => return expr,
  }
}

fn typeWithoutSpace(
  self: *Interpreter,
  t   : model.Type,
) std.mem.Allocator.Error!model.Type {
  return switch (t) {
    .structural => |struc| switch (struc.*) {
      .concat   => |*con|
        (try self.ctx.types().concat(try self.typeWithoutSpace(con.inner))).?,
      .optional => |*opt| (
        try self.ctx.types().optional(try self.typeWithoutSpace(opt.inner))
      ).?,
      .sequence => |*seq| blk: {
        if (seq.direct) |direct| {
          const dws = try self.typeWithoutSpace(direct);
          if (dws.eql(direct)) break :blk t;
          return try self.ctx.types().calcSequence(dws, seq.inner);
        }
        break :blk t;
      },
      else => return t,
    },
    .named => t,
  };
}

/// whether values of the type are scalars that can't be concatenated, but
/// coerce to Text.
fn isTextCoercibleScalar(t: model.Type) bool {
  return switch (t) {
    .named => |named| switch (named.data) {
      .@"enum", .numeric, .dimension => true,
      else => false,
    },
    .structural => false,
  };
}

fn mixIfCompatible(
  self  : *Interpreter,
  target: *model.Type,
  add   : model.Type,
  exprs : []*model.Expression,
  index : usize,
) !bool {
  if (add.isNamed(.poison)) return false;
  const new = try self.ctx.types().sup(target.*, add);
  if (new.isNamed(.poison)) {
    if (self.ctx.types().convertible(add, target.*)) {
      const conv = try self.ctx.global().create(model.Expression);
      conv.* = .{
        .pos = exprs[index].pos,
        .data = .{.conversion = .{
          .inner       = exprs[index],
          .target_type = target.*,
        }},
        .expected_type = target.*,
      };
      exprs[index] = conv;
      return true;
    }
    for (exprs[0..index]) |prev| {
      const mixed =
        try self.ctx.types().sup(prev.expected_type, add);
      if (mixed.isNamed(.poison)) {
        const expr = exprs[index];
        self.ctx.logger.IncompatibleTypes(&.{
          expr.expected_type.at(expr.pos), prev.expected_type.at(prev.pos),
        });
        return false;
      }
    }
    unreachable;
  }
  target.* = new;
  return true;
}

/// Same as tryInterpret, but takes a target type that may be used to generate
/// typed literal values from text literals. The target type *must* be a
/// scalar type, .void (in which case .space literals will be removed), or
/// .poison (in which case no scalar checking occurs);
pub fn interpretWithTargetScalar(
  self : *Interpreter,
  input: *model.Node,
  spec : model.SpecType,
  stage: Stage,
) nyarna.Error!?*model.Expression {
  std.debug.assert(switch (spec.t) {
    .structural => false,
    .named => |named| switch (named.data) {
      .textual, .numeric, .dimension, .@"enum", .literal, .space, .every,
      .void,
      .poison => true,
      else => false,
    },
  });
  // \mult and \div round directly to an expected Numeric type. If the
  // dimensions don't match, the result has the calculated dimension and is
  // reported by the caller, like an `.expression` node below.
  if (input.data == .intrinsic_op) switch (spec.t.named.data) {
    .numeric => |*n| return try self.tryInterpretIntrinsicOp(
      &input.data.intrinsic_op, stage, n),
    else => {},
  };
  switch (input.data) {
    .assign, .backend, .builtingen, .builtin_type, .capture, .definition,
    .funcgen, .import, .location, .map, .match, .matcher, .intrinsic_op,
    .type_of, .annotation_of, .params, .unroll, .annotate,
    .location_annotations, .when, .output, .relations,
    .macro_arg, .unrolled, .resolved_access, .resolved_symref, .resolved_call,
    .gen_concat, .gen_enum, .gen_intersection,
    .gen_list, .gen_map, .gen_dimension, .gen_numeric, .gen_optional,
    .gen_sequence, .gen_prototype, .gen_record, .gen_textual, .gen_unique,
    .highlighter, .root_def, .unresolved_access, .unresolved_call,
    .unresolved_symref, .varargs, .varmap, .list_literal, .map_literal => {
      if (try self.tryInterpret(input, stage)) |expr| {
        if (Types.containedScalar(expr.expected_type)) |scalar_type| {
          if (self.ctx.types().lesserEqual(scalar_type, spec.t)) return expr;
          const possible_target_type = if (
            expr.expected_type.isNamed(.space) and spec.t.isNamed(.void)
          ) try self.typeWithoutSpace(expr.expected_type) else if (
            self.ctx.types().convertible(scalar_type, spec.t)
          ) try self.ctx.types().replaceScalar(expr.expected_type, spec.t)
          else null;
          if (possible_target_type) |target_type| {
            const conv = try self.ctx.global().create(model.Expression);
            conv.* = .{
              .pos = expr.pos,
              .expected_type = target_type,
              .data = .{.conversion = .{
                .inner = expr,
                .target_type = target_type,
              }},
            };
            return conv;
          } else {
            self.ctx.logger.ScalarTypesMismatch(
              &.{scalar_type.at(input.pos), spec});
            expr.data = .{.value = try self.ctx.values.poison(input.pos)};
          }
        }
        return expr;
      }
      return null;
    },
    .concat => |con| {
      // force non-concatenable scalars to coerce to Raw
      const inner_scalar = switch (spec.t) {
        .named => |named| switch (named.data) {
          .@"enum", .numeric, .dimension =>
            self.ctx.types().text().at(spec.pos),
          else => spec,
        },
        .structural => unreachable,
      };

      var failed_some = false;
      for (con.items) |item| {
        if (
          try self.interpretWithTargetScalar(item, inner_scalar, stage)
        ) |expr| {
          item.data = .{.expression = expr};
        } else failed_some = true;
      }
      if (failed_some) return null;
      const exprs = try self.ctx.global().alloc(
        *model.Expression, con.items.len);
      var inner_type = self.ctx.types().every();
      var seen_sequence = false;
      var seen_poison = false;
      for (con.items, 0..) |item, i| {
        const expr = item.data.expression;
        exprs[i] = expr;
        if (
          switch (expr.expected_type) {
            .structural => |struc| switch (struc.*) {
              .sequence => |*sec| blk: {
                seen_sequence = true;
                var already_poison = false;
                if (sec.direct) |direct| {
                  if (
                    !(try self.mixIfCompatible(&inner_type, direct, exprs, i))
                  ) {
                    seen_poison = true;
                    already_poison = true;
                  }
                }
                if (!already_poison) for (sec.inner) |inner| {
                  if (
                    !(try self.mixIfCompatible(
                      &inner_type, inner.typedef(), exprs, i))
                  ) {
                    seen_poison = true;
                    already_poison = true;
                    break;
                  }
                };
                if (!already_poison) {
                  if (
                    !(try self.mixIfCompatible(
                      &inner_type, self.ctx.types().space(), exprs, i))
                  ) {
                    seen_poison = true;
                  }
                }
                break :blk false;
              },
              else => true,
            },
            else => true,
          }
        ) {
          if (
            !(try self.mixIfCompatible(
              &inner_type, expr.expected_type, exprs, i))
          ) seen_poison = true;
        }
      }
      const expr = try self.ctx.global().create(model.Expression);
      var expr_type =
        if (seen_poison) null else try self.ctx.types().concat(inner_type);
      if (
        expr_type == null and !seen_poison and isTextCoercibleScalar(inner_type)
      ) {
        // enum and numeric values can't be concatenated, but they coerce to
        // Text, so concatenating them yields Text.
        const text = self.ctx.types().text();
        for (exprs) |*item| if (!item.*.expected_type.eql(text)) {
          const conv = try self.ctx.global().create(model.Expression);
          conv.* = .{
            .pos = item.*.pos,
            .data = .{.conversion = .{.inner = item.*, .target_type = text}},
            .expected_type = text,
          };
          item.* = conv;
        };
        inner_type = text;
        expr_type  = try self.ctx.types().concat(text);
      }
      if (expr_type) |target_type| {
        if (seen_sequence) {
          for (exprs) |*item| {
            if (item.*.expected_type.isStruc(.sequence)) {
              const conv = try self.ctx.global().create(model.Expression);
              conv.* = .{
                .pos = item.*.pos,
                .data = .{.conversion = .{
                  .inner = item.*,
                  .target_type = target_type,
                }},
                .expected_type = target_type,
              };
              item.* = conv;
            }
          }
        }
        expr.* = .{
          .pos = input.pos,
          .data = .{.concatenation = exprs},
          .expected_type = target_type,
        };
        return expr;
      } else {
        if (!seen_poison) {
          self.ctx.logger.InvalidInnerConcatType(
            &.{inner_type.at(input.pos)});
        }
        expr.* = .{
          .pos = input.pos,
          .data = .poison,
          .expected_type = self.ctx.types().poison(),
        };
        return expr;
      }
    },
    .expression => |expr| return expr,
    .@"for" => |*f| {
      if (try self.inspectForInput(f, stage)) |input_i| {
        const coll = if (f.collector) |c_node| (
          (try self.tryInterpret(c_node, stage)) orelse return null
        ) else null;

        if (try self.tryForBodyToFunc(f, input_i, spec, stage)) |func| {
          return try self.genMap(
            input.pos, f.input.data.expression, input_i, func,
            f.body.data.expression.expected_type, coll);
        }
      }
      return null;
    },
    // for text literals, do compile-time type conversions if possible
    .literal => |*l| {
      if (spec.t.isNamed(.void)) return try self.ctx.createValueExpr(
        try self.ctx.values.void(input.pos));
      if (spec.t.isNamed(.poison)) return try self.ctx.createValueExpr(
        try self.ctx.values.poison(input.pos));
      const expr = try self.ctx.global().create(model.Expression);
      expr.pos = input.pos;
      expr.data = .{.value = try self.createTextLiteral(l, spec)};
      expr.expected_type = spec.t;
      return expr;
    },
    .@"if" => |*ifn| {
      var seen_unfinished = false;
      var seen_poison = false;

      switch (try self.tryResolveIfCond(ifn, stage, false)) {
        .success    => {},
        .poison     => seen_poison     = true,
        .unfinished => seen_unfinished = true,
      }

      if (
        try self.interpretWithTargetScalar(ifn.then.root, spec, stage)
      ) |expr| {
        ifn.then.root.data = .{.expression = expr};
        if (expr.expected_type.isNamed(.poison)) seen_poison = true;
      } else seen_unfinished = true;
      if (ifn.@"else") |en| {
        if (try self.interpretWithTargetScalar(en, spec, stage)) |expr| {
          en.data = .{.expression = expr};
          if (expr.expected_type.isNamed(.poison)) seen_poison = true;
        } else seen_unfinished = true;
      }

      if (seen_unfinished) return null;
      // errors have been reported. return a poison expression since null
      // would mean that the node cannot be interpreted yet.
      if (seen_poison) {
        input.data = .poison;
        return try self.ctx.createValueExpr(
          try self.ctx.values.poison(input.pos));
      }

      const tt =
        ifn.then.root.data.expression.expected_type.at(ifn.then.root.pos);
      const et = if (ifn.@"else") |en| (
        en.data.expression.expected_type.at(en.pos)
      ) else self.ctx.types().@"void"().at(input.pos);
      const out_type = try self.ctx.types().sup(tt.t, et.t);
      if (out_type.isNamed(.poison)) {
        self.ctx.logger.IncompatibleTypes(&.{et, tt});
        input.data = .poison;
        return try self.ctx.createValueExpr(
          try self.ctx.values.poison(input.pos));
      }

      const res = try self.ctx.global().create(model.Expression);
      switch (ifn.condition.data.expression.expected_type) {
        .structural => |strct| switch (strct.*) {
          .optional => {
            res.* = .{
              .pos  = input.pos,
              .data = .{.ifopt = .{
                .condition = ifn.condition.data.expression,
                .then      = ifn.then.root.data.expression,
                .@"else"   = if (ifn.@"else") |en| en.data.expression else null,
                .variable  = switch (ifn.variable_state) {
                  .generated   => |v| v,
                  .none        => null,
                  .unprocessed => unreachable,
                },
              }},
              .expected_type = out_type,
            };
            return res;
          },
          else => unreachable,
        },
        .named => {
          const else_expr = if (ifn.@"else") |en| en.data.expression else b: {
            const ve = try self.ctx.global().create(model.Expression);
            ve.* = .{
              .pos           = input.pos,
              .data          = .void,
              .expected_type = self.ctx.types().@"void"(),
            };
            break :b ve;
          };
          const arr = try self.ctx.global().alloc(*model.Expression, 2);
          arr[1] = ifn.then.root.data.expression;
          arr[0] = else_expr;
          res.* = .{
            .pos = input.pos,
            .data = .{.branches = .{
              .condition = ifn.condition.data.expression,
              .branches  = arr,
            }},
            .expected_type = out_type,
          };
          return res;
        }
      }
    },
    .seq => |*seq| {
      var seen_unfinished = false;
      for (seq.items) |item| {
        const res = try self.probeType(item.content, stage, false);
        if (res == null) seen_unfinished = true;
      }
      if (seen_unfinished) return null;
      var builder = Types.SequenceBuilder.init(
        self.ctx.types(), self.allocator(), false);
      const res = try self.ctx.global().alloc(
        model.Expression.Paragraph, seq.items.len);
      var next: usize = 0;
      for (seq.items) |item| {
        var para_type = (try self.probeType(item.content, stage, false)).?;
        var stype = spec;
        // set if the paragraph contains whitespace that is dropped, in which
        // case the type of the interpreted paragraph is authoritative.
        var space_dropped: ?*model.Expression = null;
        if (Types.containedScalar(para_type)) |contained| {
          if (contained.isNamed(.space)) {
            stype = self.ctx.types().@"void"().at(spec.pos);
            para_type = try self.typeWithoutSpace(para_type);
            // whitespace in front of or between commands, e.g. the extra
            // indentation of a paragraph that starts with a command. Once it
            // is dropped, a concatenation of a single item is that item, so
            // that the paragraph is not mistaken for a concatenation.
            const interpreted = (try self.interpretWithTargetScalar(
              item.content, stype, .{.kind = .final})
            ) orelse try self.ctx.createValueExpr(
              try self.ctx.values.poison(item.content.pos));
            const unwrapped = unwrapSingleItem(interpreted);
            space_dropped = unwrapped;
            para_type = unwrapped.expected_type;
          } else {
            para_type = if (
              try self.ctx.types().replaceScalar(para_type, stype.t)
            ) |repl| repl else {
              self.ctx.logger.ExpectedExprOfTypeXGotY(&.{
                para_type.at(item.content.pos), stype,
              });
              _ = try builder.push(self.ctx.types().poison().predef(), false);
              continue;
            };
          }
        }
        const pst = para_type.at(item.content.pos);
        const bres = try builder.push(pst, false);
        if (bres == .success) {
          res[next] = .{
            .content = space_dropped orelse (
              try self.interpretWithTargetScalar(
                item.content, stype, .{.kind = .final})
            ) orelse try self.ctx.createValueExpr(
              try self.ctx.values.poison(item.content.pos)),
            .lf_after = item.lf_after,
          };
          next += 1;
        } else {
          bres.report(pst, self.ctx.logger);
        }
      }
      const expr = try self.ctx.global().create(model.Expression);
      expr.* = .{
        .pos = input.pos,
        .data = .{.sequence = res[0..next]},
        .expected_type = (try builder.finish(null, null)).t,
      };
      return expr;
    },
    // cannot happen, because the vt_setter defines a type, nothing can force
    // a type on the vt_setter.
    .vt_setter => unreachable,
    .var_decl  => {
      if (stage.kind == .intermediate) return null;
      self.ctx.logger.VariablesNotEstablished(input.pos);
      input.data = .poison;
      return try self.ctx.createValueExpr(
        try self.ctx.values.poison(input.pos));
    },
    .void      => return try self.ctx.createValueExpr(
      try self.ctx.values.void(input.pos)),
    .poison    => return try self.ctx.createValueExpr(
      try self.ctx.values.poison(input.pos)),
  }
}

const CollectionResult = enum {resolved, unresolved};

/// the type that the node at the given position is being associated with.
fn associatedType(self: *Interpreter, pos: model.Position) ?model.Type {
  const a = self.association orelse return null;
  return if (
    a.pos.source == pos.source and
    a.pos.start.byte_offset == pos.start.byte_offset and
    a.pos.end.byte_offset == pos.end.byte_offset
  ) a.t else null;
}

/// the common type of the given nodes: the supremum of their types, where text
/// literals have the type Text. Returns null if a type is not known yet, and
/// poison (after logging an error) if there is no common type.
fn commonType(
  self : *Interpreter,
  nodes: []*model.Node,
  stage: Stage,
) !?model.Type {
  const types = self.ctx.types();
  var cur = types.every();
  var first: ?*model.Node = null;
  for (nodes) |n| {
    var t = (try self.probeType(n, stage, false)) orelse return null;
    if (t.isNamed(.literal) or t.isNamed(.space)) t = types.text();
    if (t.isNamed(.poison)) return t;
    const next = try types.sup(cur, t);
    if (next.isNamed(.poison)) {
      self.ctx.logger.IncompatibleTypes(&.{
        t.at(n.pos), cur.at(first.?.pos)});
      return next;
    }
    if (first == null) first = n;
    cur = next;
  }
  return cur;
}

/// the list type that a context of the given type expects, if any.
fn listInContext(context: ?model.Type) ?*model.Type.List {
  const ct = context orelse return null;
  return switch (ct) {
    .structural => |struc| switch (struc.*) {
      .list     => |*lst| lst,
      .optional => |*opt| listInContext(opt.inner),
      else      => null,
    },
    .named => null,
  };
}

/// the hashmap type that a context of the given type expects, if any.
fn mapInContext(context: ?model.Type) ?*model.Type.HashMap {
  const ct = context orelse return null;
  return switch (ct) {
    .structural => |struc| switch (struc.*) {
      .hashmap  => |*map| map,
      .optional => |*opt| mapInContext(opt.inner),
      else      => null,
    },
    .named => null,
  };
}

/// resolves a list or map literal into a Varargs or Varmap node. The type of
/// the collection is taken from the context if it expects a collection of the
/// kind of the literal. Otherwise, it is calculated from the items, with the
/// intersection of the items' types as inner type. The node becomes poison if
/// that fails.
fn resolveCollection(
  self   : *Interpreter,
  node   : *model.Node,
  context: ?model.Type,
  stage  : Stage,
) !CollectionResult {
  const types = self.ctx.types();
  const ctx_type = context orelse self.associatedType(node.pos);
  switch (node.data) {
    .list_literal => |ll| {
      const lt = if (listInContext(ctx_type)) |lst| lst else blk: {
        const inner = (
          try self.commonType(ll.items, stage)
        ) orelse return .unresolved;
        if (inner.isNamed(.poison)) {
          node.data = .poison;
          return .resolved;
        }
        const list = (try types.list(inner)) orelse {
          self.ctx.logger.InvalidInnerListType(&.{inner.at(node.pos)});
          node.data = .poison;
          return .resolved;
        };
        break :blk &list.structural.list;
      };
      var content: std.ArrayList(model.Node.Varargs.Item) = .empty;
      for (ll.items) |item| {
        try content.append(self.allocator(), .{.node = item});
      }
      node.data = .{.varargs = .{
        .spec_pos = node.pos, .t = lt, .content = content,
      }};
    },
    .map_literal => |ml| {
      const mt = if (mapInContext(ctx_type)) |map| map else blk: {
        const key = (
          try self.commonType(ml.keys, stage)
        ) orelse return .unresolved;
        const value = (
          try self.commonType(ml.values, stage)
        ) orelse return .unresolved;
        if (key.isNamed(.poison) or value.isNamed(.poison)) {
          node.data = .poison;
          return .resolved;
        }
        const map = (try types.hashMap(key, value)) orelse {
          self.ctx.logger.InvalidMappingKeyType(&.{key.at(node.pos)});
          node.data = .poison;
          return .resolved;
        };
        break :blk &map.structural.hashmap;
      };
      var content: std.ArrayList(model.Node.Varmap.Item) = .empty;
      for (ml.keys, ml.values) |key, value| {
        try content.append(
          self.allocator(), .{.key = .{.node = key}, .value = value});
      }
      node.data = .{.varmap = .{
        .spec_pos = node.pos, .t = mt, .content = content,
      }};
    },
    else => unreachable,
  }
  return .resolved;
}

/// associates the given node with the given data type, returning an
/// expression. association takes care of:
///  * interpreting the node
///  * checking whether the resulting expression is compatible with t –
///    if not, generate a poison expression
///  * checking whether the resulting expression needs to be converted to
///    conform to the given type, and if yes, wraps the expression in a
///    conversion.
/// null is returned if the association cannot be made currently because of
/// unresolved symbols.
pub fn associate(
  self : *Interpreter,
  node : *model.Node,
  item : model.SpecType,
  stage: Stage,
) !?*model.Expression {
  switch (node.data) {
    .list_literal, .map_literal => switch (
      try self.resolveCollection(node, item.t, stage)
    ) {
      .unresolved => return null,
      .resolved   => {},
    },
    else => {},
  }
  const saved_association = self.association;
  self.association = .{.pos = node.pos, .t = item.t};
  defer self.association = saved_association;
  const scalar_type = Types.containedScalar(item.t) orelse
    (try self.probeForScalarType(node, stage)) orelse return null;

  return if (
    try self.interpretWithTargetScalar(node, scalar_type.predef(), stage)
  ) |expr| blk: {
    if (expr.expected_type.isNamed(.poison)) break :blk expr;
    if (self.ctx.types().lesserEqual(expr.expected_type, item.t)) {
      expr.expected_type = item.t;
      break :blk expr;
    }
    if (self.ctx.types().convertible(expr.expected_type, item.t)) {
      const conv = try self.ctx.global().create(model.Expression);
      conv.* = .{
        .pos = expr.pos,
        .data = .{.conversion = .{
          .inner = expr,
          .target_type = item.t,
        }},
        .expected_type = item.t,
      };
      break :blk conv;
    } else {
      self.ctx.logger.ExpectedExprOfTypeXGotY(
        &.{expr.expected_type.at(node.pos), item});
      expr.data = .{.value = try self.ctx.values.poison(expr.pos)};
      expr.expected_type = self.ctx.types().poison();
      break :blk expr;
    }
  } else null;
}
