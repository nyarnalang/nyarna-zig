const std = @import("std");

const fmt     = @import("../fmt.zig");
const Globals = @import("../Globals.zig");
const model   = @import("../model.zig");

const Expression = model.Expression;
const Node       = model.Node;
const Type       = model.Type;


const Value = @This();

pub const Ast = struct {
  /// a capture variable defined on this block.
  pub const VarDef = struct {
    ns  : u15,
    /// always allocated in global storage.
    name: []const u8,
    pos : model.Position,
  };

  root      : *Node,
  container : ?*model.VariableContainer,
  /// slice into the interpreters' list of symbols declarations.
  /// used for checking name collisions of variables that are introduced after
  /// parsing, e.g. function parameters or captures.
  inner_syms: []model.Symbol.Definition,
  capture   : []VarDef,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

/// This value type is used to read in block headers within SpecialSyntax,
/// e.g. the default block configuration of function parameters.
pub const BlockHeader = struct {
  config       : ?model.BlockConfig = null,
  swallow_depth: ?u21 = null,
  /// set if the header is `~`, which makes the block a sorter block. Only
  /// valid in the default header of a primary parameter.
  sorter       : bool = false,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }

  pub fn formatter(
    self: *const BlockHeader,
  ) std.fmt.Alt(*const BlockHeader, fmt.formatBlockHeader) {
    return .{.data = self};
  }
};

/// a Concat value
pub const Concat = struct {
  t      : *const Type.Concat,
  content: std.ArrayList(*Value),

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const Definition = struct {
  name       : *Value.TextScalar,
  content_pos: model.Position,
  content    : union(enum) {
    /// might be a keyword function, which is why content is not simply a Value.
    func   : *model.Function,
    @"type": model.Type,
  },
  merge: ?model.Position = null,
  /// position of the `{getter}` / `{setter}` / `{invariant}` flag, see
  /// Node.Definition.
  getter   : ?model.Position = null,
  setter   : ?model.Position = null,
  invariant: ?model.Position = null,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

/// an Enum value
pub const Enum = struct {
  t    : *const Type.Enum,
  index: usize,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const FuncRef = struct {
  func: *model.Function,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const HashMap = struct {
  pub const Items = std.HashMap(*Value, *Value, Value.HashContext, 50);

  t: *const Type.HashMap,
  items: Items,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

/// a value of a Dimension or Numeric type.
pub const NumScalar = struct {
  /// the dimension of the value.
  dim     : *const Type.Dimension,
  /// the Numeric type of the value. null if the value's type is the dimension.
  numeric : ?*const Type.Numeric,
  /// the value in terms of the dimension's unit with factor 1.
  content : model.Num,
  /// index of the unit with which the value is rendered, see
  /// Type.Dimension.unitAt(). Irrelevant if the dimension has no suffixes.
  cur_unit: usize,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }

  /// the type of the value, which is either the Numeric type or the dimension.
  pub fn typedef(self: *const @This()) Type {
    return if (self.numeric) |num| num.typedef() else self.dim.typedef();
  }

  /// the current unit of the value, for rendering.
  pub fn unit(self: *const @This()) model.Num.Unit {
    return self.dim.unitAt(self.cur_unit);
  }

  /// renders the value in its current unit as it would be by coercion to
  /// Text. This never fails since no rounding is involved.
  fn format(
    self  : *const @This(),
    writer: *std.Io.Writer,
  ) std.Io.Writer.Error!void {
    switch (model.Num.Rendered.init(self.content, self.unit(), .{})) {
      .ok => |r| try r.format(writer),
      .inexact, .overflow => unreachable,
    }
  }

  pub fn formatter(
    self: *const @This(),
  ) std.fmt.Alt(*const @This(), format) {
    return .{.data = self};
  }
};

/// a List value
pub const List = struct {
  t      : *const Type.List,
  content: std.ArrayList(*Value),

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

/// the user-defined annotations of a location (see
/// `nyarna-spec/annotation-spec.md`). At most one annotation per record type.
/// Allocated separately and shared: the locations that a record inherits from
/// an embedded record use the list of the embedded record's location, so that
/// annotations added to that later apply to both.
pub const Annotations = struct {
  /// record values. Always allocated in global storage.
  items: std.ArrayList(*Value) = .empty,

  /// the annotation of exactly this record type, if any.
  pub fn find(self: *const Annotations, t: *const Type.Record) ?*Value {
    for (self.items.items) |item| {
      if (item.data.record.t == t) return item;
    }
    return null;
  }

  /// adds the annotation, replacing the one of the same record type if there
  /// is one. Takes over the caller's reference to `v`.
  pub fn set(
    self : *Annotations,
    alloc: std.mem.Allocator,
    v    : *Value,
  ) std.mem.Allocator.Error!void {
    for (self.items.items) |*item| {
      if (item.*.data.record.t == v.data.record.t) {
        item.* = v;
        return;
      }
    }
    try self.items.append(alloc, v);
  }
};

pub const Location = struct {
  name   : *Value.TextScalar,
  spec   : model.SpecType,
  default: ?*Expression    = null,
  primary: ?model.Position = null,
  implicit: ?model.Position = null,
  sortable: ?model.Position = null,
  varargs: ?model.Position = null,
  varmap : ?model.Position = null,
  mut    : ?model.Position = null,
  header : ?*BlockHeader   = null,
  annotations: *Annotations,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }

  pub fn withDefault(self: *Location, v: *Expression) *Location {
    std.debug.assert(self.default == null);
    self.default = v;
    return self;
  }

  pub fn withHeader(self: *Location, v: *BlockHeader) *Location {
    std.debug.assert(self.header == null);
    self.header = v;
    return self;
  }

  pub fn withPrimary(self: *Location, v: model.Position) *Location {
    std.debug.assert(self.primary == null);
    self.primary = v;
    return self;
  }

  pub fn withVarargs(self: *Location, v: model.Position) *Location {
    std.debug.assert(self.varargs == null);
    self.varargs = v;
    return self;
  }
};

pub const Output = struct {
  name  : *TextScalar,
  schema: ?*Schema,
  body  : *Value,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const PrototypeVal = struct {
  pt: model.Prototype,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

/// a Record value
pub const Record = struct {
  t     : *const Type.Record,
  fields: []*Value,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const Schema = struct {
  root   : model.SpecType,
  symbols: []*model.Symbol,
  /// relationships between the schema's dimensions.
  relationships: []const *const model.Relationship = &.{},
  /// The backend, if it exists, is a function that takes a value of type `root`
  /// as argument and returns a concatenation of \Output.
  ///
  /// Even if the SchemaDef had multiple backends, the Schema has at most one,
  /// this being the one that was selected during compilation of the SchemaDef.
  /// No more than one backend will be compiled into a schema.
  backend: ?*model.Function,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const SchemaDef = struct {
  defs     : []*Node.Definition,
  root     : *Node,
  backends : []*Node.Definition,
  relations: []Node.Relations.Item = &.{},
  /// This is the `val` capture on the backends block, if any.
  doc_var : ?Ast.VarDef,
  /// if this SchemaDef has already been instaniated, this is its instance.
  instance: ?*Schema = null,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const SchemaExt = struct {
  defs     : []*Node.Definition,
  backends : []*Node.Definition,
  relations: []Node.Relations.Item = &.{},
  /// see SchemaDef
  doc_var : ?Ast.VarDef,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

/// a Sequence value
pub const Seq = struct {
  pub const Item = struct {
    content : *Value,
    lf_after: usize,
  };
  t      : *const Type.Sequence,
  content: std.ArrayList(Item),

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};


/// a Space, Literal, Raw or Textual value
pub const TextScalar = struct {
  t      : Type,
  content: []const u8,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const TypeVal = struct {
  t: Type,

  pub fn value(self: *@This()) *Value {
    return Value.parent(self);
  }
};

pub const Data = union(enum) {
  ast         : Ast,
  block_header: BlockHeader,
  concat      : Concat,
  definition  : Definition,
  @"enum"     : Enum,
  funcref     : FuncRef,
  hashmap     : HashMap,
  num         : NumScalar,
  list        : List,
  location    : Location,
  output      : Output,
  prototype   : PrototypeVal,
  record      : Record,
  schema      : Schema,
  schema_def  : SchemaDef,
  schema_ext  : SchemaExt,
  seq         : Seq,
  text        : TextScalar,
  @"type"     : TypeVal,
  void, poison
};

const HashContext = struct {
  pub fn hash(_: HashContext, v: *Value) u64 {
    return switch (v.data) {
      .text    => |ts|  std.hash_map.hashString(ts.content),
      .num     => |num| num.content.hash(),
      .@"enum" => |ev|  @as(u64, @intCast(ev.index)),
      .@"type" => |tv|  model.Type.HashContext.hash(undefined, tv.t),
      // nodes are keys of the arguments of keywords, they are identified by
      // their position in the tree.
      .ast     => |*ast| @as(u64, @intCast(@intFromPtr(ast.root))),
      else => unreachable,
    };
  }

  pub fn eql(_: HashContext, a: *Value, b: *Value) bool {
    return switch (a.data) {
      .text    => |ts|  std.hash_map.eqlString(ts.content, b.data.text.content),
      .num     => |num| num.content.order(b.data.num.content) == .eq,
      .@"enum" => |ev|  ev.index    == b.data.@"enum".index,
      .@"type" => |tv|
        model.Type.HashContext.eql(undefined, tv.t, b.data.@"type".t),
      .ast     => |*ast| ast.root == b.data.ast.root,
      else => unreachable,
    };
  }
};

origin  : model.Position,
data    : Data,
/// reference counter of mutable values (i.e. isMutable() == true).
/// used for implementing copy-on-write.
/// immutable values never change it. use `retain`/`release`, not the field.
refs    : u32 = 0,
/// number of active `{mut}` bindings of this value. Every borrow also holds a
/// reference, i.e. `refs >= borrowed` for mutable values.
borrowed: u32 = 0,
/// true once the value has been evaluated as a literal expression. Such a
/// constant holds a base reference (spec: "constant values have a base
/// reference counter of 1"), which is added when the flag is set.
constant: bool = false,

/// whether this value is of a type that is mutable and thus has value
/// semantics via copy-on-write. if not, `refs` is unused.
pub fn isMutable(self: *const Value) bool {
  return switch (self.data) {
    .concat, .hashmap, .list, .record, .seq => true,
    else => false,
  };
}

/// increases the reference counter. No-op on immutable values.
pub fn retain(self: *Value) void {
  if (self.isMutable()) self.refs += 1;
}

/// decreases the reference counter without releasing contained values, even if
/// it reaches 0. Used to hand over a reference to the caller of a function that
/// returns the value, which must stay alive.
pub fn dropRef(self: *Value) void {
  if (!self.isMutable()) return;
  std.debug.assert(self.refs > 0);
  self.refs -= 1;
}

/// decreases the reference counter. If it reaches 0, the reference counters of
/// all contained values are decreased. No-op on immutable values.
pub fn release(self: *Value) void {
  if (!self.isMutable()) return;
  std.debug.assert(self.refs > 0);
  self.refs -= 1;
  if (self.refs == 0) self.releaseChildren();
}

/// calls `f(ctx, child)` for every contained value that is mutable.
pub fn eachChild(
           self: *Value,
           ctx : anytype,
  comptime f   : fn (@TypeOf(ctx), *Value) void,
) void {
  switch (self.data) {
    .concat => |*con| for (con.content.items) |item| {
      if (item.isMutable()) f(ctx, item);
    },
    .list => |*lst| for (lst.content.items) |item| {
      if (item.isMutable()) f(ctx, item);
    },
    .seq => |*seq| for (seq.content.items) |item| {
      if (item.content.isMutable()) f(ctx, item.content);
    },
    .record => |*rec| for (rec.fields) |field| {
      if (field.isMutable()) f(ctx, field);
    },
    .hashmap => |*map| {
      var iter = map.items.iterator();
      while (iter.next()) |entry| {
        if (entry.value_ptr.*.isMutable()) f(ctx, entry.value_ptr.*);
      }
    },
    else => {},
  }
}

/// replaces the value with poison, in place. Used if the value has been found
/// to violate the invariant of its type: everything that holds the value will
/// see poison. The value must not be shared, so that no holder expects it to be
/// unchanged.
pub fn replaceWithPoison(self: *Value) void {
  if (self.isMutable() and self.refs > 0) self.releaseChildren();
  self.data = .poison;
}

fn releaseChildren(self: *Value) void {
  switch (self.data) {
    .concat => |*con| for (con.content.items) |item| item.release(),
    .list   => |*lst| for (lst.content.items) |item| item.release(),
    .seq    => |*seq| for (seq.content.items) |item| item.content.release(),
    .record => |*rec| for (rec.fields) |field| field.release(),
    .hashmap => |*map| {
      var iter = map.items.iterator();
      while (iter.next()) |entry| entry.value_ptr.*.release();
    },
    else => unreachable,
  }
}

/// starts a `{mut}` binding: increases `borrowed` together with `refs`.
/// No-op on immutable values.
pub fn borrow(self: *Value) void {
  if (!self.isMutable()) return;
  self.borrowed += 1;
  self.refs += 1;
}

/// ends a `{mut}` binding, releasing the reference held by `borrow()`.
pub fn unborrow(self: *Value) void {
  if (!self.isMutable()) return;
  std.debug.assert(self.borrowed > 0);
  self.borrowed -= 1;
  self.release();
}

/// whether the value must be copied before it is mutated: its reference
/// counter, without the references held by borrows, is greater than 1.
pub fn isShared(self: *const Value) bool {
  return self.isMutable() and self.refs - self.borrowed > 1;
}

fn parent(it: anytype) *Value {
  const t = @typeInfo(@TypeOf(it)).pointer.child;
  const data: *Data = switch (t) {
    Ast          => @alignCast(@fieldParentPtr("ast", it)),
    BlockHeader  => @alignCast(@fieldParentPtr("block_header", it)),
    Concat       => @alignCast(@fieldParentPtr("concat", it)),
    Definition   => @alignCast(@fieldParentPtr("definition", it)),
    Enum         => @alignCast(@fieldParentPtr("enum", it)),
    FuncRef      => @alignCast(@fieldParentPtr("funcref", it)),
    HashMap      => @alignCast(@fieldParentPtr("hashmap", it)),
    NumScalar    => @alignCast(@fieldParentPtr("num", it)),
    List         => @alignCast(@fieldParentPtr("list", it)),
    Location     => @alignCast(@fieldParentPtr("location", it)),
    Output       => @alignCast(@fieldParentPtr("output", it)),
    PrototypeVal => @alignCast(@fieldParentPtr("prototype", it)),
    Record       => @alignCast(@fieldParentPtr("record", it)),
    Schema       => @alignCast(@fieldParentPtr("schema", it)),
    SchemaDef    => @alignCast(@fieldParentPtr("schema_def", it)),
    SchemaExt    => @alignCast(@fieldParentPtr("schema_ext", it)),
    Seq          => @alignCast(@fieldParentPtr("seq", it)),
    TextScalar   => @alignCast(@fieldParentPtr("text", it)),
    TypeVal      => @alignCast(@fieldParentPtr("type", it)),
    else => unreachable,
  };
  return @fieldParentPtr("data", data);
}

test "reference counters" {
  const alloc = std.testing.allocator;
  var inner = Value{
    .origin = model.Position.intrinsic(),
    .data   = .{.list = .{.t = undefined, .content = .empty}},
  };
  defer inner.data.list.content.deinit(alloc);
  var outer = Value{
    .origin = model.Position.intrinsic(),
    .data   = .{.list = .{.t = undefined, .content = .empty}},
  };
  defer outer.data.list.content.deinit(alloc);
  try outer.data.list.content.append(alloc, &inner);
  inner.retain(); // held by outer
  outer.retain(); // held by a variable
  try std.testing.expect(!inner.isShared());
  inner.borrow();
  try std.testing.expectEqual(@as(u32, 2), inner.refs);
  try std.testing.expect(!inner.isShared()); // borrow reference is not counted
  inner.retain();
  try std.testing.expect(inner.isShared());
  inner.release();
  inner.unborrow();
  try std.testing.expectEqual(@as(u32, 1), inner.refs);
  // releasing the outer value releases its children
  outer.release();
  try std.testing.expectEqual(@as(u32, 0), outer.refs);
  try std.testing.expectEqual(@as(u32, 0), inner.refs);
  // immutable values ignore the counters
  var text = Value{
    .origin = model.Position.intrinsic(),
    .data   = .{.text = .{.t = undefined, .content = "x"}},
  };
  text.retain();
  text.borrow();
  try std.testing.expectEqual(@as(u32, 0), text.refs);
  try std.testing.expect(!text.isShared());
}
