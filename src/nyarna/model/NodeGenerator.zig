const std = @import("std");

const nyarna = @import("../../nyarna.zig");

const model      = nyarna.model;
const Expression = model.Expression;
const Node       = model.Node;
const Position   = model.Position;
const Symbol     = model.Symbol;
const Type       = model.Type;
const Value      = model.Value;

const Self = @This();

/// Replacements for references to the parameters of a macro, which `copy`
/// applies if it is set.
pub const Substitution = struct {
  /// the nodes that replace the references (`Node.MacroArg`) to the
  /// parameters, indexed like the parameters. Every replacement is a copy.
  nodes: []const *Node,
};

/// capture variables that a copied `\for` has established already. A reference
/// in its body that has been resolved to one is bound to the frame of the
/// original, so in the copy, it is unresolved again (a template contains such
/// loops if their input could be interpreted when the macro was defined).
pub const Unbind = struct {
  sym : *Symbol,
  ns  : u15,
  next: ?*const Unbind,
};

allocator   : std.mem.Allocator,
ctx         : nyarna.Context,
unbind      : ?*const Unbind = null,
substitution: ?*const Substitution = null,
/// the level of the template application that `copy` performs, see
/// `Node.level`. 0 if copies are not part of an application: they keep the
/// levels of the nodes they are copied from.
level: u16 = 0,
/// set by `copy` for the arguments of earlier applications that are copied
/// as part of a template: their nodes keep their levels.
keep_levels: bool = false,
/// if set, `copy` gives the copies of nodes that own a stack frame (functions,
/// loops, frame roots) frames of their own.
///
/// Variable offsets are calculated from the `num_values` of the frame, and the
/// arguments of a function are at the end of its frame. Two functions
/// that share a frame therefore have incompatible layouts as soon as both have
/// registered their variables. Copies that are interpreted, like those of macro
/// templates and `\unroll` bodies, must set this.
///
/// This requires that the variables of the copied nodes are only generated
/// after copying. That is the case for content that has not been interpreted,
/// such as content given as `fullast`.
fresh_frames: bool = false,

pub fn init(allocator: std.mem.Allocator, ctx: nyarna.Context) Self {
  return .{
    .allocator = allocator,
    .ctx       = ctx,
  };
}

fn create(self: Self) !*Node {
  return self.allocator.create(Node);
}

pub fn newNode(self: Self, pos: Position, content: Node.Data) !*Node {
  const ret = try self.create();
  ret.* = .{.pos = pos, .data = content};
  return ret;
}

fn copyContainer(
  self: Self,
  c   : *model.VariableContainer,
) std.mem.Allocator.Error!*model.VariableContainer {
  if (!self.fresh_frames) return c;
  const ret = try self.ctx.global().create(model.VariableContainer);
  ret.* = .{.num_values = c.num_values, .has_decls = c.has_decls};
  return ret;
}

fn copyContainerOpt(
  self: Self,
  c   : ?*model.VariableContainer,
) std.mem.Allocator.Error!?*model.VariableContainer {
  return if (c) |container| try self.copyContainer(container) else null;
}

pub fn copyVarDefs(self: Self, defs: []Value.Ast.VarDef) ![]Value.Ast.VarDef {
  const ret = try self.allocator.alloc(Value.Ast.VarDef, defs.len);
  // no need to copy name, it's allocated in global storage.
  for (defs, 0..) |def, i| ret[i] = def;
  return ret;
}

fn copyArr(
           self: Self,
  comptime T   : type,
  comptime fld : []const u8,
           arr : []*T,
) ![]*T {
  const items = try self.allocator.alloc(*T, arr.len);
  for (arr, 0..) |item, index| {
    items[index] = &@field((try self.copy(item.node())).data, fld);
  }
  return items;
}

fn copyPath(
  self: Self,
  path: []const Node.Assign.PathItem,
) ![]Node.Assign.PathItem {
  const items = try self.allocator.alloc(Node.Assign.PathItem, path.len);
  for (path, 0..) |item, i| switch (item) {
    .field => |index| items[i] = .{.field = index},
  };
  return items;
}

fn copySymDefs(
  self: Self,
  defs: []const Symbol.Definition,
) ![]Symbol.Definition {
  const ret = try self.allocator.alloc(Symbol.Definition, defs.len);
  for (defs, 0..) |def, inner_index| {
    ret[inner_index] = .{
      .ns    = def.ns,
      .sym   = def.sym,
      .state = def.state,
    };
  }
  return ret;
}

/// copies a replacement for a reference. The replacements themselves are not
/// searched for references to replace.
fn copyReplacement(
  self: Self,
  node: *Node,
) std.mem.Allocator.Error!*Node {
  var plain = self;
  plain.substitution = null;
  // the nodes of the argument keep the levels of the application they come
  // from.
  plain.level = 0;
  return try plain.copy(node);
}

/// copies the node and the nodes below it. In a template application (`level`
/// is not 0), the copies get its level, and the copies of parameter references
/// are the arguments, which are marked as such.
pub fn copy(self: Self, node: *Node) std.mem.Allocator.Error!*Node {
  // a node with `arg_level` is an argument of an earlier application that has
  // been put into the template that is applied now (e.g. into the body of an
  // `\unroll`). It and the nodes below it keep the levels of the application
  // they come from, so that their names are looked up like at the caller. They
  // may still contain references to parameters of this template, which are
  // replaced.
  var inner = self;
  if (self.level != 0 and node.arg_level != 0) inner.keep_levels = true;
  const ret = try inner.copyNode(node);
  if (node.data == .macro_arg and self.substitution != null) {
    // `ret` is the argument. It keeps its level, which is the one of the
    // application it was created in; it may have been replaced before, in
    // which case the lower level is the one to keep.
    ret.arg_level = if (ret.arg_level == 0) self.level else (
      @min(ret.arg_level, self.level));
    return ret;
  }
  ret.level =
    if (self.level != 0 and !inner.keep_levels) self.level else node.level;
  ret.arg_level = node.arg_level;
  return ret;
}

/// the namespace of the capture variable that the given symbol is, if a
/// `\for` that is copied has established it.
fn unboundNs(self: Self, sym: *Symbol) ?u15 {
  var cur = self.unbind;
  while (cur) |u| : (cur = u.next) if (u.sym == sym) return u.ns;
  return null;
}

fn copyNode(self: Self, node: *Node) std.mem.Allocator.Error!*Node {
  return switch (node.data) {
    .assign => |*ass| (
      try self.assign(node.pos, .{
        .target = switch (ass.target) {
          .unresolved => |unres| .{.unresolved = try self.copy(unres)},
          .resolved => |res| .{.resolved = .{
            .target = res.target,
            .path   = try self.copyPath(res.path),
            .spec   = res.spec,
            .pos    = res.pos,
          }},
        },
        .replacement = try self.copy(ass.replacement),
      })
    ).node(),
    .backend => |*ba| (
      try self.backend(node.pos,
      if (ba.vars) |vars| try self.copy(vars) else null,
        try self.copyArr(Node.Definition, "definition", ba.funcs),
        if (ba.body) |body| (
          try self.ctx.values.ast(
            try self.copy(body.root), try self.copyContainerOpt(body.container),
            &.{}, &.{})
        ) else null,
      )
    ).node(),
    .builtingen => |*bg| (
      try self.builtinGen(
        node.pos, try self.copy(bg.params.unresolved), switch (bg.returns) {
          .node => |n| .{.node = try self.copy(n)},
          .expr => |e| .{.expr = e},
        })
    ).node(),
    .builtin_type => |bt| (try self.builtinType(node.pos, bt.proto)).node(),
    .capture => |*cap| (
      try self.capture(
        node.pos, try self.copyVarDefs(cap.vars),
        try self.copy(cap.content))
    ).node(),
    .concat => |*con| {
      const items = try self.allocator.alloc(*Node, con.items.len);
      for (con.items, 0..) |item, index| items[index] = try self.copy(item);
      return (try self.concat(node.pos, items)).node();
    },
    .definition => |*def| (
      try self.definition(node.pos, .{
        .name    = &(try self.copy(def.name.node())).data.literal,
        .content = try self.copy(def.content),
        .public  = def.public,
        .merge   = def.merge,
        .getter  = def.getter,
        .setter  = def.setter,
        .invariant = def.invariant,
      })
    ).node(),
    .expression => |expr| blk: {
      switch (expr.data) {
        .var_retrieval => |vr| if (self.unboundNs(vr.variable.sym())) |ns| {
          // the length of the reference is that of the command character and
          // the name, if the name is not ended explicitly.
          const len = node.pos.end.byte_offset - node.pos.start.byte_offset;
          const name = vr.variable.sym().name;
          break :blk (try self.uSymref(node.pos, .{
            .ns         = ns,
            .name       = try self.allocator.dupe(u8, name),
            .nschar_len = @intCast(
              if (len > name.len and len - name.len <= 4) len - name.len else 1),
          })).node();
        },
        .value => |value| switch (value.data) {
          .ast => |*ast| {
            const syms = try self.allocator.alloc(
              model.Symbol.Definition, ast.inner_syms.len);
            for (ast.inner_syms, 0..) |sym, index| syms[index] = sym;
            const cap = try self.copyVarDefs(ast.capture);
            const copied_ast = try self.ctx.values.ast(
              try self.copy(ast.root), try self.copyContainerOpt(ast.container),
              syms, cap);
            const cexpr = try self.ctx.createValueExpr(copied_ast.value());
            break :blk try self.expression(cexpr);
          },
          else => {},
        },
        else => {}
      }
      break :blk try self.expression(expr);
    },
    .root_def   => unreachable, // never copied
    .@"for"     => |*f| blk: {
      var body_gen = self;
      var item  : Unbind = undefined;
      var index : Unbind = undefined;
      if (f.capture_syms[0]) |sym| {
        item = .{.sym = sym, .ns = f.captures[0].ns, .next = body_gen.unbind};
        body_gen.unbind = &item;
      }
      if (f.capture_syms[1]) |sym| {
        index = .{.sym = sym, .ns = f.captures[1].ns, .next = body_gen.unbind};
        body_gen.unbind = &index;
      }
      break :blk (
        try self.@"for"(node.pos, try self.copy(f.input),
          if (f.collector) |collector| try self.copy(collector) else null,
          try body_gen.copy(f.body),
          try self.copyVarDefs(f.captures),
          try self.copyContainer(f.variables),
        )
      ).node();
    },
    .funcgen    => |*fg| blk: {
      const copied = try self.funcgen(node.pos,
        if (fg.returns) |returns| try self.copy(returns) else null,
        try self.copy(fg.params.unresolved), fg.params_ns,
        try self.copy(fg.body), try self.copyContainer(fg.variables));
      copied.is_macro = fg.is_macro;
      break :blk copied.node();
    },
    .highlighter => |*hl| {
      const renderers = try self.allocator.alloc(
        Node.Highlighter.Renderer, hl.renderers.len);
      for (hl.renderers, 0..) |renderer, index| {
        renderers[index] = .{
          .name    = try self.literal(renderer.name.node().pos,
            renderer.name.kind, renderer.name.content),
          .content = try self.copy(renderer.content),
          .variable = if (renderer.variable) |v| Value.Ast.VarDef{
            .ns   = v.ns,
            .name = try self.allocator.dupe(u8, v.name),
            .pos  = v.pos,
          } else null,
        };
      }
      return (
        try self.highlighter(node.pos, try self.copy(hl.syntax), renderers)
      ).node();
    },
    .@"if" => |*ifn| blk: {
      // see `.for`.
      var body_gen = self;
      var cap: Unbind = undefined;
      switch (ifn.variable_state) {
        .generated => |maybe_var| if (maybe_var) |v| {
          cap = .{
            .sym = v.sym(), .ns = ifn.then.capture[0].ns, .next = self.unbind,
          };
          body_gen.unbind = &cap;
        },
        .unprocessed, .none => {},
      }
      const copied = try self.@"if"(node.pos, try self.copy(ifn.condition),
        try self.ctx.values.ast(try body_gen.copy(ifn.then.root), null, &.{},
          try self.copyVarDefs(ifn.then.capture)),
        if (ifn.@"else") |en| try self.copy(en) else null);
      copied.depends_on_arg = ifn.depends_on_arg;
      break :blk copied.node();
    },
    .import  => unreachable, // not allowed inside of schemadef /extensiondef
    .literal => |*lit| blk: {
      const ret = try self.literal(
        node.pos, lit.kind, try self.allocator.dupe(u8, lit.content));
      ret.untyped_default = lit.untyped_default;
      ret.verse = lit.verse;
      break :blk ret.node();
    },
    .location => |*loc| {
      const additionals = if (loc.additionals) |src| blk: {
        const val = try self.allocator.create(Node.Location.Additionals);
        val.* = .{
          .primary  = src.primary,
          .implicit = src.implicit,
          .sortable = src.sortable,
          .varargs = src.varargs,
          .varmap  = src.varmap,
          .mut     = src.mut,
          .header  = src.header,
        };
        break :blk val;
      } else null;

      const res = try self.location(node.pos, try self.copy(loc.name),
        if (loc.@"type") |t| try self.copy(t) else null,
        if (loc.default) |d| try self.copy(d) else null, additionals);
      if (loc.annotations.len > 0) {
        res.annotations =
          try self.allocator.alloc(*Node, loc.annotations.len);
        for (loc.annotations, res.annotations) |src, *dst| {
          dst.* = try self.copy(src);
        }
      }
      return res.node();
    },
    .map => |*mn| return (
      try self.map(node.pos, try self.copy(mn.input),
        if (mn.func)      |func| try self.copy(func) else null,
        if (mn.collector) |coll| try self.copy(coll) else null)
    ).node(),
    .match => |*mat| {
      const cases = try self.allocator.alloc(Node.Match.Case, mat.cases.len);
      for (mat.cases, 0..) |case, index| {
        const inner_syms = try self.copySymDefs(case.content.inner_syms);
        const cpt = try self.copyVarDefs(case.content.capture);
        cases[index] = .{
          .t       = try self.copy(case.t),
          .content = try self.ctx.values.ast(
            try self.copy(case.content.root), case.content.container,
            inner_syms, cpt),
          .generated = case.generated,
          .variable = switch (case.variable) {
            .def => |def| .{.def = Value.Ast.VarDef{
              .ns   = def.ns,
              .name = try self.allocator.dupe(u8, def.name),
              .pos  = def.pos,
            }},
            .sym  => |sym| .{.sym = sym},
            .none => .none,
          },
        };
      }
      const generic = if (mat.generic) |gen| try self.ctx.values.ast(
        try self.copy(gen.root), null, &.{},
        try self.copyVarDefs(gen.capture)) else null;
      const ret = try self.match(
        node.pos, try self.copy(mat.subject), cases, generic);
      ret.allow_dead_branches = mat.allow_dead_branches;
      return ret.node();
    },
    .matcher => |*mtr| (
      try self.matcher(node.pos, &(try self.copy(mtr.body.node())).data.match,
        if (mtr.input) |i| try self.copy(i) else null,
        mtr.container, mtr.variable)
    ).node(),
    .output => |*out| (
      try self.output(node.pos, try self.copy(out.name),
        if (out.schema) |schema| try self.copy(schema) else null,
        try self.copy(out.body))
    ).node(),
    .resolved_access => |*ra| (
      try self.raccess(node.pos, try self.copy(ra.base),
        try self.copyPath(ra.path), ra.last_name_pos, ra.ns)
    ).node(),
    .resolved_call => |*rc| {
      const args = try self.allocator.alloc(*Node, rc.args.len);
      for (rc.args, 0..) |arg, index|  args[index] = try self.copy(arg);
      return (
        try self.rcall(node.pos, .{
          .target = try self.copy(rc.target),
          .args   = args,
          .sig    = rc.sig,
          .ns     = rc.ns,
          .sorter = if (rc.sorter) |items| blk: {
            const copied = try self.allocator.alloc(*Node, items.len);
            for (items, 0..) |item, i| copied[i] = try self.copy(item);
            break :blk copied;
          } else null,
          .sorter_pos = rc.sorter_pos,
          .sorted = rc.sorted,
        })
      ).node();
    },
    .unrolled => |*un| (try self.unrolled(
      node.pos, try self.copy(un.inner), un.names, un.values)).node(),
    .macro_arg => |*ma| {
      if (self.substitution) |subst| {
        return try self.copyReplacement(subst.nodes[ma.index]);
      }
      return (try self.newNode(node.pos, .{.macro_arg = .{
        .ns       = ma.ns,
        .index    = ma.index,
        .name     = ma.name,
        .name_pos = ma.name_pos,
      }}));
    },
    .resolved_symref => |*rs| {
      if (self.unboundNs(rs.sym)) |_| {
        return (try self.uSymref(node.pos, .{
          .ns         = rs.ns,
          .name       = try self.allocator.dupe(u8, rs.sym.name),
          .nschar_len = @intCast(
            rs.name_pos.start.byte_offset - node.pos.start.byte_offset),
        })).node();
      }
      return (
        try self.rsymref(node.pos, .{
          .ns       = rs.ns,
          .sym      = rs.sym,
          .name_pos = rs.name_pos,
        })
      ).node();
    },
    .seq => |*s| {
      var items = try self.allocator.alloc(Node.Seq.Item, s.items.len);
      for (s.items, 0..) |item, index| items[index] = .{
        .content  = try self.copy(item.content),
        .lf_after = item.lf_after,
      };
      return (try self.seq(node.pos, .{.items = items})).node();
    },
    .unresolved_access => |*ua| (
      try self.uAccess(
        node.pos, try self.copy(ua.subject), try self.copy(ua.name), ua.ns)
    ).node(),
    .unresolved_call => |*uc| {
      const proto_args = try self.allocator.alloc(
        Node.UnresolvedCall.ProtoArg, uc.proto_args.len);
      for (uc.proto_args, 0..) |arg, index| {
        proto_args[index] = .{
          .kind = switch (arg.kind) {
            .named     => |name| .{.named  = try self.allocator.dupe(u8, name)},
            .direct    => |name| .{.direct = try self.allocator.dupe(u8, name)},
            .name_expr => |nexpr| .{.name_expr = try self.copy(nexpr)},
            .primary   => .primary,
            .position  => .position,
            .sorter    => .sorter,
          },
          .content = try self.copy(arg.content),
          .had_explicit_block_config = arg.had_explicit_block_config,
        };
      }
      return (
        try self.uCall(node.pos, .{
          .target = try self.copy(uc.target),
          .proto_args = proto_args,
          .first_block_arg = uc.first_block_arg,
        })
      ).node();
    },
    .unresolved_symref => |*us| {
      return (
        try self.uSymref(node.pos, .{
          .ns         = us.ns,
          .name       = try self.allocator.dupe(u8, us.name),
          .nschar_len = us.nschar_len,
        })
      ).node();
    },
    .list_literal => |*ll| {
      const items = try self.allocator.alloc(*Node, ll.items.len);
      for (ll.items, 0..) |item, i| items[i] = try self.copy(item);
      return (try self.listLiteral(node.pos, items)).node();
    },
    .map_literal => |*ml| {
      const keys = try self.allocator.alloc(*Node, ml.keys.len);
      const values = try self.allocator.alloc(*Node, ml.values.len);
      for (ml.keys, 0..) |key, i| keys[i] = try self.copy(key);
      for (ml.values, 0..) |value, i| values[i] = try self.copy(value);
      return (try self.mapLiteral(node.pos, keys, values)).node();
    },
    .varargs => |*va| {
      const ret = try self.varargs(node.pos, va.spec_pos, va.t);
      try ret.content.ensureTotalCapacityPrecise(
        self.allocator, va.content.items.len);
      for (va.content.items) |item| {
        ret.content.appendAssumeCapacity(.{
          .direct = item.direct,
          .node   = try self.copy(item.node),
        });
      }
      return ret.node();
    },
    .varmap => |*vm| {
      var ret = try self.varmap(node.pos, vm.spec_pos, vm.t);
      try ret.content.ensureTotalCapacityPrecise(
        self.allocator, vm.content.items.len);
      for (vm.content.items) |item| {
        ret.content.appendAssumeCapacity(.{
          .key = switch (item.key) {
            .node   => |n| .{.node = try self.copy(n)},
            .direct => .direct,
          },
          .value = try self.copy(item.value),
        });
      }
      return ret.node();
    },
    .vt_setter => |*vts| try self.vtSetter(vts.v, try self.copy(vts.content)),
    .var_decl  => |*vd| (
      try self.varDecl(
        node.pos, try self.copy(vd.defs), vd.ns, vd.sym_level)
    ).node(),
    .intrinsic_op => |*nop| {
      const operands = try self.allocator.alloc(*Node, nop.operands.len);
      for (nop.operands, 0..) |op, i| operands[i] = try self.copy(op);
      const ret = try self.intrinsicOp(node.pos, nop.kind, operands,
        if (nop.exp)      |e| try self.copy(e) else null,
        if (nop.rounding) |r| try self.copy(r) else null);
      ret.resolved = nop.resolved;
      return ret.node();
    },
    .type_of => |*to| (
      try self.typeOf(node.pos, try self.copy(to.expr))
    ).node(),
    .params => |*pa| (
      try self.paramsOf(
        node.pos, try self.copy(pa.callable), try self.copy(pa.include),
        try self.copy(pa.exclude))
    ).node(),
    .when => |*wh| (
      try self.when(
        node.pos, try self.copy(wh.condition),
        try self.ctx.values.ast(try self.copy(wh.then.root), null, &.{},
          try self.copyVarDefs(wh.then.capture)),
        if (wh.@"else") |en| try self.ctx.values.ast(
          try self.copy(en.root), null, &.{},
          try self.copyVarDefs(en.capture)) else null)
    ).node(),
    .annotate => |*an| (
      try self.annotate(
        node.pos, try self.copy(an.callable), try self.copy(an.annotations))
    ).node(),
    .location_annotations => |*la| (
      try self.locationAnnotations(node.pos, try self.copy(la.location))
    ).node(),
    .unroll => |*un| (
      try self.unroll(
        node.pos, try self.copy(un.input),
        if (un.collector) |c| try self.copy(c) else null,
        try self.ctx.values.ast(try self.copy(un.body.root), null, &.{},
          try self.copyVarDefs(un.body.capture)))
    ).node(),
    .annotation_of => |*ao| (
      try self.annotationOf(
        node.pos, try self.copy(ao.subject), try self.copy(ao.name),
        try self.copy(ao.@"type"))
    ).node(),
    .relations => |*rel| {
      const items =
        try self.allocator.alloc(Node.Relations.Item, rel.items.len);
      for (rel.items, 0..) |item, i| {
        items[i] = item;
        items[i].lhs  = try self.copy(item.lhs);
        items[i].rhs1 = try self.copy(item.rhs1);
        items[i].rhs2 = try self.copy(item.rhs2);
        if (item.factor) |f| {
          items[i].factor = &(try self.copy(f.node())).data.literal;
        }
      }
      return (try self.relations(node.pos, items)).node();
    },
    .gen_concat => |*tgc| (
      try self.tgConcat(node.pos, try self.copy(tgc.inner))
    ).node(),
    .gen_enum => |*tge| {
      var values = try self.allocator.alloc(Node.Varargs.Item, tge.values.len);
      for (tge.values, 0..) |val, index| {
        values[index] = .{
          .direct = val.direct,
          .node   = try self.copy(val.node),
        };
      }
      return (try self.tgEnum(node.pos, values)).node();
    },
    .gen_intersection => |*tgi| {
      var types = try self.allocator.alloc(Node.Varargs.Item, tgi.types.len);
      for (tgi.types, 0..) |t, i| {
        types[i] = .{
          .direct = t.direct,
          .node   = try self.copy(t.node),
        };
      }
      return (try self.tgIntersection(node.pos, types)).node();
    },
    .gen_list => |*tgl| (
      try self.tgList(node.pos, try self.copy(tgl.inner))
    ).node(),
    .gen_map => |*tgm| (
      try self.tgHashMap(
        node.pos, try self.copy(tgm.key), try self.copy(tgm.value))
    ).node(),
    .gen_dimension => |*tgd| (
      try self.tgDimension(node.pos, tgd.suffixes)
    ).node(),
    .gen_numeric => |*tgn| (
      try self.tgNumeric(node.pos, try self.copy(tgn.base),
        if (tgn.min) |min| try self.copy(min) else null,
        if (tgn.max) |max| try self.copy(max) else null,
        if (tgn.exp) |exp| try self.copy(exp) else null,
        if (tgn.rounding) |r| try self.copy(r) else null)
    ).node(),
    .gen_optional => |*tgo| (
      try self.tgOptional(node.pos, try self.copy(tgo.inner))
    ).node(),
    .gen_sequence => |*tgs| {
      var inner = try self.allocator.alloc(Node.Varargs.Item, tgs.inner.len);
      for (tgs.inner, 0..) |item, index| {
        inner[index] = .{
          .direct = item.direct,
          .node   = try self.copy(item.node),
        };
      }
      return (
        try self.tgSequence(node.pos,
          if (tgs.direct) |d|    try self.copy(d) else null, inner,
          if (tgs.auto)   |auto| try self.copy(auto) else null)
      ).node();
    },
    .gen_prototype => unreachable, // occurs only in system.ny
    .gen_record => |*tgr| {
      var embed = try self.allocator.alloc(Node.Varargs.Item, tgr.embed.len);
      for (tgr.embed, 0..) |item, index| {
        embed[index] = .{
          .direct = item.direct,
          .node   = try self.copy(item.node),
        };
      }
      return (
        try self.tgRecord(
          node.pos, embed,
          if (tgr.abstract) |anode| try self.copy(anode) else null,
          try self.copy(tgr.fields.unresolved))
      ).node();
    },
    .gen_textual => |*tgt| {
      var categories = try self.allocator.alloc(
        Node.Varargs.Item, tgt.categories.len);
      for (tgt.categories, 0..) |cat, index| {
        categories[index] = .{
          .direct = cat.direct,
          .node   = try self.copy(cat.node),
        };
      }
      return (
        try self.tgTextual(node.pos, categories,
          if (tgt.include_chars) |ic| try self.copy(ic) else null,
          if (tgt.exclude_chars) |ec| try self.copy(ec) else null)
      ).node();
    },
    .gen_unique => unreachable, // occurs only in system.ny
    .void      => try self.@"void"(node.pos),
    .poison    => try self.poison(node.pos),
  };
}

pub fn assign(
  self   : Self,
  pos    : Position,
  content: Node.Assign,
) !*Node.Assign {
  return &(try self.newNode(pos, .{.assign = content})).data.assign;
}

pub fn backend(
  self : Self,
  pos  : Position,
  vars : ?*model.Node,
  funcs: []*model.Node.Definition,
  body : ?*model.Value.Ast,
) !*Node.Backend {
  return &(try self.newNode(pos, .{.backend = .{
    .vars = vars, .funcs = funcs, .body = body,
  }})).data.backend;
}

pub fn builtinGen(
  self   : Self,
  pos    : Position,
  params : *Node,
  returns: @FieldType(Node.BuiltinGen, "returns"),
) !*Node.BuiltinGen {
  return &(try self.newNode(pos, .{.builtingen = .{
    .params  = .{.unresolved = params},
    .returns = returns,
  }})).data.builtingen;
}

pub fn builtinType(
  self : Self,
  pos  : Position,
  proto: model.Prototype,
) !*Node.BuiltinType {
  return &(try self.newNode(
    pos, .{.builtin_type = .{.proto = proto}})).data.builtin_type;
}

pub fn capture(
  self   : Self,
  pos    : Position,
  vars   : []model.Value.Ast.VarDef,
  content: *Node,
) !*Node.Capture {
  return &(try self.newNode(pos, .{.capture = .{
    .vars = vars, .content = content,
  }})).data.capture;
}

pub fn concat(
  self   : Self,
  pos    : Position,
  items  : []*model.Node,
) !*Node.Concat {
  return &(try self.newNode(pos, .{.concat = .{.items = items}})).data.concat;
}

pub fn definition(
  self   : Self,
  pos    : Position,
  content: Node.Definition,
) !*Node.Definition {
  return &(try self.newNode(pos, .{.definition = content})).data.definition;
}

pub fn expression(
  self   : Self,
  content: *Expression,
) !*Node {
  return self.newNode(content.pos, .{.expression = content});
}

pub fn @"for"(
  self     : Self,
  pos      : Position,
  input    : *Node,
  collector: ?*Node,
  body     : *Node,
  captures : []Value.Ast.VarDef,
  variables: *model.VariableContainer,
) !*Node.For {
  return &(try self.newNode(pos, .{.@"for" = .{
    .input     = input,
    .collector = collector,
    .body      = body,
    .captures  = captures,
    .variables = variables,
  }})).data.@"for";
}

pub fn funcgen(
  self     : Self,
  pos      : Position,
  returns  : ?*Node,
  params   : *Node,
  params_ns: u15,
  body     : *Node,
  variables: *model.VariableContainer,
) !*Node.Funcgen {
  return &(try self.newNode(pos, .{.funcgen = .{
    .returns   = returns, .params = .{.unresolved = params},
    .params_ns = params_ns, .body = body,
    .variables = variables, .cur_returns = self.ctx.types().every(),
  }})).data.funcgen;
}

pub fn highlighter(
  self     : Self,
  pos      : Position,
  syntax   : *Node,
  renderers: []Node.Highlighter.Renderer,
) !*Node.Highlighter {
  return &(try self.newNode(pos, .{.highlighter = .{
    .syntax    = syntax,
    .renderers = renderers,
  }})).data.highlighter;
}

pub fn @"if"(
  self     : Self,
  pos      : Position,
  condition: *Node,
  then     : *Value.Ast,
  @"else"  : ?*Node,
) !*Node.If {
  return &(try self.newNode(pos, .{.@"if" = .{
    .condition = condition,
    .then      = then,
    .@"else"   = @"else",
  }})).data.@"if";
}

pub fn import(
  self        : Self,
  pos         : Position,
  ns_index    : u15,
  module_index: usize,
) !*Node.Import {
  return &(try self.newNode(
    pos, .{.import = .{
      .ns_index = ns_index, .module_index = module_index,
    }})).data.import;
}

pub fn literal(
  self   : Self,
  pos    : Position,
  kind   : Node.Literal.Kind,
  content: []const u8,
) !*Node.Literal {
  return &(try self.newNode(pos, .{.literal = .{
    .kind = kind, .content = content,
  }})).data.literal;
}

pub fn location(
  self       : Self,
  pos        : Position,
  name       : *Node,
  @"type"    : ?*Node,
  default    : ?*Node,
  additionals: ?*Node.Location.Additionals,
) !*Node.Location {
  std.debug.assert(@"type" != null or default != null);
  return &(try self.newNode(pos, .{.location = .{
    .name        = name,
    .@"type"     = @"type",
    .default     = default,
    .additionals = additionals,
  }})).data.location;
}

pub fn locationFromValue(
  self : Self,
  ctx  : nyarna.Context,
  value: *Value.Location,
) !*Node.Location {
  const loc_node = try self.location(value.value().origin, .{
    .name = try self.literal(
      value.name.value().origin, .{
        .kind = .text, .content = value.name.content,
      }),
    .@"type" = try self.expression(
      try ctx.createValueExpr(value.value().origin, .{
        .@"type" = .{.t = value.tloc},
      })),
    .default = if (value.default) |d|
      try self.expression(d)
    else null,
    .additionals = null
  });
  if (
    value.primary != null or value.implicit != null or
    value.sortable != null or
    value.varargs != null or value.varmap != null or value.mut != null or
    value.header != null
  ) {
    const add = try self.allocator.create(Node.Location.Additionals);
    inline for ([_][]const u8{
        "primary", "implicit", "sortable", "varargs", "varmap", "mut",
        "header"}) |field|
      @field(add, field) = @field(value, field);
    loc_node.additionals = add;
  }
  return loc_node;
}

pub fn map(
  self     : Self,
  pos      : Position,
  input    : *Node,
  func     : ?*Node,
  collector: ?*Node,
) !*Node.Map {
  return &(try self.newNode(pos, .{.map = .{
    .input = input, .func = func, .collector = collector,
  }})).data.map;
}

pub fn match(
  self   : Self,
  pos    : Position,
  subject: *Node,
  cases  : []Node.Match.Case,
  generic: ?*Value.Ast,
) !*Node.Match {
  return &(try self.newNode(pos, .{.match = .{
    .subject = subject,
    .cases   = cases,
    .generic = generic,
  }})).data.match;
}

pub fn matcher(
  self     : Self,
  pos      : Position,
  body     : *Node.Match,
  input    : ?*Node,
  container: *model.VariableContainer,
  variable : *Symbol.Variable,
) !*Node.Matcher {
  return &(try self.newNode(pos, .{.matcher = .{
    .body        = body,
    .input       = input,
    .container   = container,
    .variable    = variable,
    .cur_returns = self.ctx.types().every(),
  }})).data.matcher;
}

pub fn output(
  self  : Self,
  pos   : Position,
  name  : *Node,
  schema: ?*Node,
  body  : *Node,
) !*Node.Output {
  return &(try self.newNode(pos, .{.output = .{
    .name = name, .schema = schema, .body = body,
  }})).data.output;
}

pub fn intrinsicOp(
  self    : Self,
  pos     : Position,
  kind    : Node.IntrinsicOp.Kind,
  operands: []*Node,
  exp     : ?*Node,
  rounding: ?*Node,
) !*Node.IntrinsicOp {
  return &(try self.newNode(pos, .{.intrinsic_op = .{
    .kind     = kind,
    .operands = operands,
    .exp      = exp,
    .rounding = rounding,
  }})).data.intrinsic_op;
}

pub fn typeOf(
  self: Self,
  pos : Position,
  expr: *Node,
) !*Node.TypeOf {
  return &(try self.newNode(pos, .{.type_of = .{
    .expr = expr,
  }})).data.type_of;
}

pub fn paramsOf(
  self    : Self,
  pos     : Position,
  callable: *Node,
  include : *Node,
  exclude : *Node,
) !*Node.Params {
  return &(try self.newNode(pos, .{.params = .{
    .callable = callable,
    .include  = include,
    .exclude  = exclude,
  }})).data.params;
}

pub fn when(
  self     : Self,
  pos      : Position,
  condition: *Node,
  then     : *Value.Ast,
  @"else"  : ?*Value.Ast,
) !*Node.When {
  return &(try self.newNode(pos, .{.when = .{
    .condition = condition,
    .then      = then,
    .@"else"   = @"else",
  }})).data.when;
}

pub fn annotate(
  self       : Self,
  pos        : Position,
  callable   : *Node,
  annotations: *Node,
) !*Node.Annotate {
  return &(try self.newNode(pos, .{.annotate = .{
    .callable    = callable,
    .annotations = annotations,
  }})).data.annotate;
}

pub fn locationAnnotations(
  self : Self,
  pos  : Position,
  loc  : *Node,
) !*Node.LocationAnnotations {
  return &(try self.newNode(pos, .{.location_annotations = .{
    .location = loc,
  }})).data.location_annotations;
}

pub fn unroll(
  self     : Self,
  pos      : Position,
  input    : *Node,
  collector: ?*Node,
  body     : *Value.Ast,
) !*Node.Unroll {
  return &(try self.newNode(pos, .{.unroll = .{
    .input     = input,
    .collector = collector,
    .body      = body,
  }})).data.unroll;
}

pub fn annotationOf(
  self    : Self,
  pos     : Position,
  subject : *Node,
  name    : *Node,
  @"type" : *Node,
) !*Node.AnnotationOf {
  return &(try self.newNode(pos, .{.annotation_of = .{
    .subject = subject,
    .name    = name,
    .@"type" = @"type",
  }})).data.annotation_of;
}

pub fn relations(
  self : Self,
  pos  : Position,
  items: []Node.Relations.Item,
) !*Node.Relations {
  return &(
    try self.newNode(pos, .{.relations = .{.items = items}})
  ).data.relations;
}

pub fn raccess(
  self         : Self,
  pos          : Position,
  base         : *Node,
  path         : []const Node.Assign.PathItem,
  last_name_pos: Position,
  ns: u15,
) !*Node.ResolvedAccess {
  return &(try self.newNode(pos, .{.resolved_access = .{
    .base           = base,
    .path           = path,
    .last_name_pos  = last_name_pos,
    .ns             = ns,
  }})).data.resolved_access;
}

pub fn rcall(
  self   : Self,
  pos    : Position,
  content: Node.ResolvedCall,
) !*Node.ResolvedCall {
  return &(try self.newNode(
    pos, .{.resolved_call = content})).data.resolved_call;
}

pub fn rsymref(
  self   : Self,
  pos    : Position,
  content: Node.ResolvedSymref,
) !*Node.ResolvedSymref {
  return &(try self.newNode(
    pos, .{.resolved_symref = content})).data.resolved_symref;
}

pub fn rootDef(
  self  : Self,
  pos   : Position,
  kind  : @FieldType(Node.RootDef, "kind"),
  root  : ?*Node,
  params: ?*Node,
) !*Node.RootDef {
  return &(try self.newNode(
    pos, .{.root_def = .{
      .kind   = kind,
      .root   = root,
      .params = params,
    }}
  )).data.root_def;
}

pub fn seq(
  self   : Self,
  pos    : Position,
  content: Node.Seq,
) !*Node.Seq {
  return &(try self.newNode(pos, .{.seq = content})).data.seq;
}

pub fn tgConcat(
  self : Self,
  pos  : Position,
  inner: *Node,
) !*Node.tg.Concat {
  return &(try self.newNode(
    pos, .{.gen_concat = .{.inner = inner}})).data.gen_concat;
}

pub fn tgEnum(
  self  : Self,
  pos   : Position,
  values: []Node.Varargs.Item,
) !*Node.tg.Enum {
  return &(try self.newNode(
    pos, .{.gen_enum = .{.values = values}})).data.gen_enum;
}

pub fn tgHashMap(
  self : Self,
  pos  : Position,
  key  : *Node,
  value: *Node,
) !*Node.tg.HashMap {
  return &(try self.newNode(
    pos, .{.gen_map = .{.key = key, .value = value}})).data.gen_map;
}

pub fn tgIntersection(
  self : Self,
  pos  : Position,
  types: []Node.Varargs.Item
) !*Node.tg.Intersection {
  return &(try self.newNode(
    pos, .{.gen_intersection = .{.types = types}})).data.gen_intersection;
}

pub fn tgList(
  self : Self,
  pos  : Position,
  inner: *Node,
) !*Node.tg.List {
  return &(try self.newNode(
    pos, .{.gen_list = .{.inner = inner}})).data.gen_list;
}

pub fn tgDimension(
  self    : Self,
  pos     : Position,
  suffixes: *Value.HashMap,
) !*Node.tg.Dimension {
  return &(try self.newNode(
    pos, .{.gen_dimension = .{.suffixes = suffixes}},
  )).data.gen_dimension;
}

pub fn tgNumeric(
  self    : Self,
  pos     : Position,
  base    : *Node,
  min     : ?*Node,
  max     : ?*Node,
  exp     : ?*Node,
  rounding: ?*Node,
) !*Node.tg.Numeric {
  return &(try self.newNode(pos, .{.gen_numeric = .{
    .base = base, .min = min, .max = max, .exp = exp, .rounding = rounding,
  }})).data.gen_numeric;
}

pub fn tgOptional(
  self : Self,
  pos  : Position,
  inner: *Node,
) !*Node.tg.Optional {
  return &(try self.newNode(
    pos, .{.gen_optional = .{.inner = inner}})).data.gen_optional;
}

pub fn tgSequence(
  self  : Self,
  pos   : Position,
  direct: ?*Node,
  inner : []Node.Varargs.Item,
  auto  : ?*Node,
) !*Node.tg.Sequence {
  return &(try self.newNode(
    pos, .{.gen_sequence = .{
      .direct = direct,.inner = inner, .auto = auto,
    }},
  )).data.gen_sequence;
}

pub fn tgPrototype(
  self       : Self,
  pos        : Position,
  params     : *Node,
  constructor: ?*Node,
) !*Node.tg.Prototype {
  return &(try self.newNode(
    pos, .{.gen_prototype = .{
      .params      = .{.unresolved = params},
      .constructor = constructor,
    }}
  )).data.gen_prototype;
}

pub fn tgRecord(
  self    : Self,
  pos     : Position,
  embed   : []Node.Varargs.Item,
  abstract: ?*Node,
  fields  : *Node,
) !*Node.tg.Record {
  return &(try self.newNode(pos, .{.gen_record = .{
    .embed    = embed,
    .abstract = abstract,
    .fields   = .{.unresolved = fields},
  }})).data.gen_record;
}

pub fn tgTextual(
  self         : Self,
  pos          : Position,
  categories   : []Node.Varargs.Item,
  include_chars: ?*Node,
  exclude_chars: ?*Node,
) !*Node.tg.Textual {
  return &(try self.newNode(
    pos, .{.gen_textual = .{
      .categories    = categories,
      .include_chars = include_chars,
      .exclude_chars = exclude_chars,
    }})).data.gen_textual;
}

pub fn tgUnique(
  self  : Self,
  pos   : Position,
  params: ?*Node,
) !*Node.tg.Unique {
  return &(try self.newNode(
    pos, .{.gen_unique = .{.constr_params = params}})).data.gen_unique;
}

pub fn uAccess(
  self   : Self,
  pos    : Position,
  subject: *Node,
  name   : *Node,
  ns     : u15,
) !*Node.UnresolvedAccess {
  return &(try self.newNode(
    pos, .{.unresolved_access = .{
      .subject = subject,
      .name    = name,
      .ns      = ns,
    }})).data.unresolved_access;
}

pub fn uCall(
  self   : Self,
  pos    : Position,
  content: Node.UnresolvedCall,
) !*Node.UnresolvedCall {
  return &(try self.newNode(
    pos, .{.unresolved_call = content})).data.unresolved_call;
}

pub fn uSymref(
  self   : Self,
  pos    : Position,
  content: Node.UnresolvedSymref,
) !*Node.UnresolvedSymref {
  return &(try self.newNode(
    pos, .{.unresolved_symref = content})).data.unresolved_symref;
}

pub fn listLiteral(
  self : Self,
  pos  : Position,
  items: []*Node,
) !*Node.ListLiteral {
  return &(try self.newNode(
    pos, .{.list_literal = .{.items = items}})).data.list_literal;
}

pub fn mapLiteral(
  self  : Self,
  pos   : Position,
  keys  : []*Node,
  values: []*Node,
) !*Node.MapLiteral {
  return &(try self.newNode(
    pos, .{.map_literal = .{.keys = keys, .values = values}})).data.map_literal;
}

pub fn varargs(
  self    : Self,
  pos     : Position,
  spec_pos: Position,
  t       : *Type.List,
) !*Node.Varargs {
  return &(try self.newNode(
    pos, .{.varargs = .{.t = t, .spec_pos = spec_pos}})).data.varargs;
}

pub fn varmap(
  self    : Self,
  pos     : Position,
  spec_pos: Position,
  t       : *Type.HashMap,
) !*Node.Varmap {
  return &(try self.newNode(
    pos, .{.varmap = .{.t = t, .spec_pos = spec_pos}})).data.varmap;
}

pub fn varDecl(
  self     : Self,
  pos      : Position,
  defs     : *Node,
  ns       : u15,
  sym_level: ?u16,
) !*Node.VarDecl {
  return &(try self.newNode(
    pos, .{.var_decl = .{
      .defs = defs, .ns = ns, .sym_level = sym_level,
    }})).data.var_decl;
}

/// the iteration of an `\unroll` at `pos`, the position of the `\unroll`.
pub fn unrolled(
  self  : Self,
  pos   : Position,
  inner : *Node,
  names : []const []const u8,
  values: []const *Value,
) !*Node.Unrolled {
  return &(try self.newNode(pos, .{.unrolled = .{
    .inner = inner, .names = names, .values = values,
  }})).data.unrolled;
}

pub fn vtSetter(self: Self, v: *Symbol.Variable, n: *Node) !*Node {
  return try self.newNode(n.pos, .{.vt_setter = .{
    .v = v, .content = n,
  }});
}

pub fn poison(self: Self, pos: Position) !*Node {
  return self.newNode(pos, .poison);
}

pub fn @"void"(self: Self, pos: Position) !*Node {
  return self.newNode(pos, .void);
}

/// converts the node given to a list of varargs items.
pub fn toVarargsItemList(
  self: Self,
  node: *model.Node,
) ![]model.Node.Varargs.Item {
  switch (node.data) {
    .varargs => |*va| {
      const arr =
        try self.allocator.alloc(model.Node.Varargs.Item, va.content.items.len);
      for (va.content.items, 0..) |item, index| {
        arr[index] = .{
          .direct = item.direct,
          .node   = item.node.data.expression.data.value.data.ast.root,
        };
      }
      return arr;
    },
    else => {
      const arr = try self.allocator.alloc(model.Node.Varargs.Item, 1);
      arr[0] = .{.direct = true, .node = node};
      return arr;
    }
  }
}