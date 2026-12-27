const std = @import("std");

const nyarna = @import("../../nyarna.zig");

const model    = nyarna.model;
const Node     = model.Node;
const Type     = model.Type;
const Value    = model.Value;
const Position = model.Position;

const Self = @This();

dummy: u8 = 0, // needed for @fieldParentPtr to work

fn context(self: *const Self) *const nyarna.Context {
  return @alignCast(@fieldParentPtr("values", self));
}

fn allocator(self: *const Self) std.mem.Allocator {
  return self.context().global();
}

fn types(self: *const Self) *nyarna.Types {
  return self.context().types();
}

fn create(self: *const Self) !*Value {
  return self.allocator().create(Value);
}

pub fn ast(
  self      : *const Self,
  root      : *Node,
  container : ?*model.VariableContainer,
  inner_syms: []model.Symbol.Definition,
  capture   : []model.Value.Ast.VarDef,
) !*Value.Ast {
  return &(try self.value(root.pos, .{.ast = .{
    .root         = root,
    .container    = container,
    .inner_syms   = inner_syms,
    .capture      = capture,
  }})).data.ast;
}

pub fn blockHeader(
  self         : *const Self,
  pos          : Position,
  config       : ?model.BlockConfig,
  swallow_depth: ?u21,
) !*Value.BlockHeader {
  return &(try self.value(pos,
    .{.block_header = .{.config = config, .swallow_depth = swallow_depth}}
  )).data.block_header;
}

/// creates a shallow copy of the mutable value `orig`. The copy has a
/// reference counter of 0, and holds a reference to every contained value.
pub fn copy(self: *const Self, orig: *Value) !*Value {
  return self.copyImpl(orig, false);
}

/// like `copy`, but contained values that are `borrowed` are copied as well,
/// recursively, instead of being shared.
pub fn copyBorrowed(self: *const Self, orig: *Value) !*Value {
  return self.copyImpl(orig, true);
}

fn copyChild(
  self : *const Self,
  child: *Value,
  rec  : bool,
) std.mem.Allocator.Error!*Value {
  const ret = if (rec and child.borrowed > 0) (
    try self.copyImpl(child, true)
  ) else child;
  ret.retain();
  return ret;
}

fn copyImpl(
  self: *const Self,
  orig: *Value,
  rec : bool,
) std.mem.Allocator.Error!*Value {
  std.debug.assert(orig.isMutable());
  const alloc = self.allocator();
  const ret = try self.create();
  ret.* = .{.origin = orig.origin, .data = switch (orig.data) {
    .concat => |*con| .{.concat = .{
      .t       = con.t,
      .content = try con.content.clone(alloc),
    }},
    .list => |*lst| .{.list = .{
      .t       = lst.t,
      .content = try lst.content.clone(alloc),
    }},
    .seq => |*sq| .{.seq = .{
      .t       = sq.t,
      .content = try sq.content.clone(alloc),
    }},
    .record => |*rec_val| .{.record = .{
      .t      = rec_val.t,
      .fields = try alloc.dupe(*Value, rec_val.fields),
    }},
    .hashmap => |*map| .{.hashmap = .{
      .t     = map.t,
      .items = try map.items.clone(),
    }},
    else => unreachable,
  }};
  self.context().data.trackValue(ret);
  switch (ret.data) {
    .concat => |*con| for (con.content.items) |*item| {
      item.* = try self.copyChild(item.*, rec);
    },
    .list => |*lst| for (lst.content.items) |*item| {
      item.* = try self.copyChild(item.*, rec);
    },
    .seq => |*sq| for (sq.content.items) |*item| {
      item.content = try self.copyChild(item.content, rec);
    },
    .record => |*rec_val| for (rec_val.fields) |*field| {
      field.* = try self.copyChild(field.*, rec);
    },
    .hashmap => |*map| {
      var iter = map.items.iterator();
      while (iter.next()) |entry| {
        entry.value_ptr.* = try self.copyChild(entry.value_ptr.*, rec);
      }
    },
    else => unreachable,
  }
  return ret;
}

pub fn concat(
  self: *const Self,
  pos : Position,
  t   : *const Type.Concat,
) !*Value.Concat {
  return &(try self.value(pos, .{
    .concat = .{
      .t = t,
      .content = .empty,
    },
  })).data.concat;
}

pub fn definition(
  self       : *const Self,
  pos        : Position,
  name       : *Value.TextScalar,
  content    : @FieldType(Value.Definition, "content"),
  content_pos: Position,
) !*Value.Definition {
  return &(try self.value(pos, .{.definition = .{
    .name = name, .content = content, .content_pos = content_pos,
  }})).data.definition;
}

pub fn @"enum"(
  self : *const Self,
  pos  : Position,
  t    : *const Type.Enum,
  index: usize,
) !*Value.Enum {
  return &(try self.value(
    pos, .{.@"enum" = .{.t = t, .index = index}})).data.@"enum";
}

pub fn funcRef(
  self: *const Self,
  pos : Position,
  func: *model.Function,
) !*Value.FuncRef {
  return &(try self.value(
    pos, .{.funcref = .{.func = func}})).data.funcref;
}

pub fn hashMap(
  self: *const Self,
  pos : Position,
  t   : *const Type.HashMap,
) !*Value.HashMap {
  return &(try self.value(pos, .{
    .hashmap = .{.t = t, .items = Value.HashMap.Items.init(self.allocator())},
  })).data.hashmap;
}

/// generates a value of a Dimension or Numeric type. The value must adhere to
/// the Numeric type's constraints.
pub fn numScalar(
  self    : *const Self,
  pos     : Position,
  dim     : *const Type.Dimension,
  numeric : ?*const Type.Numeric,
  content : model.Num,
  cur_unit: usize,
) !*Value.NumScalar {
  return &(try self.value(pos, .{.num = .{
    .dim = dim, .numeric = numeric, .content = content, .cur_unit = cur_unit,
  }})).data.num;
}

/// Generates an intrinsic location (contained positions are <intrinsic>).
/// The given name must live at least as long as the Context.
pub fn intrinsicLoc(
  self: *const Self,
  name: []const u8,
  t: Type,
) !*Value.Location {
  const name_val = try self.textScalar(Position.intrinsic(),
    self.types().literal(), name);
  return self.location(Position.intrinsic(), name_val, t.predef());
}

pub fn list(
  self: *const Self,
  pos : Position,
  t   : *const Type.List,
) !*Value.List {
  return &(try self.value(pos, .{
    .list = .{.t = t, .content = .empty},
  })).data.list;
}

pub fn location(
  self: *const Self,
  pos : Position,
  name: *Value.TextScalar,
  spec: model.SpecType,
) !*Value.Location {
  const annotations = try self.allocator().create(Value.Annotations);
  annotations.* = .{};
  return &(try self.value(
    pos, .{.location = .{
      .name = name, .spec = spec, .annotations = annotations,
    }})).data.location;
}

pub fn output(
  self  : *const Self,
  pos   : Position,
  name  : *Value.TextScalar,
  sch   : ?*Value.Schema,
  body  : *Value,
) !*Value.Output {
  return &(try self.value(pos, .{
    .output = .{
      .name   = name,
      .schema = sch,
      .body   = body,
    }
  })).data.output;
}

pub fn poison(self: *const Self, pos: Position) !*Value {
  //std.debug.panic("{f}: gen poison", .{pos.formatter()});
  return self.value(pos, .poison);
}

pub fn prototype(
  self: *const Self,
  pos : Position,
  pt  : model.Prototype,
) !*Value.PrototypeVal {
  return &(try self.value(
    pos, .{.prototype = .{.pt = pt}})).data.prototype;
}

pub fn record(
  self: *const Self,
  pos : Position,
  t   : *const Type.Record,
) !*Value.Record {
  const fields =
    try self.allocator().alloc(*Value, t.constructor.sig.parameters.len);
  errdefer self.allocator().free(fields);
  return &(try self.value(
    pos, .{.record = .{.t = t, .fields = fields}})).data.record;
}

pub fn schema(
  self   : *const Self,
  pos    : Position,
  root   : model.SpecType,
  symbols: []*model.Symbol,
  backend: ?*model.Function,
) !*Value.Schema {
  return &(try self.value(pos, .{
    .schema = .{
      .root    = root,
      .symbols = symbols,
      .backend = backend,
    },
  })).data.schema;
}

pub fn schemaDef(
  self    : *const Self,
  pos     : Position,
  defs    : []*Node.Definition,
  root    : *Node,
  backends: []*Node.Definition,
  doc_var : ?Value.Ast.VarDef,
) !*Value.SchemaDef {
  return &(try self.value(pos, .{
    .schema_def = .{
      .defs     = defs,
      .root     = root,
      .backends = backends,
      .doc_var  = doc_var,
    },
  })).data.schema_def;
}

pub fn schemaExt(
  self    : *const Self,
  pos     : Position,
  defs    : []*Node.Definition,
  backends: []*Node.Definition,
  doc_var : ?Value.Ast.VarDef,
) !*Value.SchemaExt {
  return &(try self.value(pos, .{
    .schema_ext = .{
      .defs     = defs,
      .backends = backends,
      .doc_var  = doc_var,
    },
  })).data.schema_ext;
}

pub fn seq(
  self: *const Self,
  pos : Position,
  t   : *const Type.Sequence,
) !*Value.Seq {
  return &(try self.value(pos, .{
    .seq = .{
      .t = t, .content = .empty,
    },
  })).data.seq;
}

pub fn textScalar(
  self: *const Self,
  pos : Position,
  t   : Type,
  content: []const u8,
) !*Value.TextScalar {
  return &(try self.value(
    pos, .{.text = .{.t = t, .content = content}})).data.text;
}

pub fn @"type"(
  self: *const Self,
  pos : Position,
  t   : Type,
) !*Value.TypeVal {
  const ctx = self.context();
  if (try ctx.types().instanceSymsOf(t)) |isyms| {
    try isyms.genConstructor(ctx.*);
  }
  return &(try self.value(
    pos, .{.@"type" = .{.t = t}})).data.@"type";
}

pub fn value(
  self: *const Self,
  pos : Position,
  data: Value.Data,
) !*Value {
  const ret = try self.create();
  ret.* = .{.origin = pos, .data = data};
  if (ret.isMutable()) self.context().data.trackValue(ret);
  return ret;
}

pub fn @"void"(self: *const Self, pos: Position) !*Value {
  return self.value(pos, .void);
}