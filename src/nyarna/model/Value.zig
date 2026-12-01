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

pub const Location = struct {
  name   : *Value.TextScalar,
  spec   : model.SpecType,
  default: ?*Expression    = null,
  primary: ?model.Position = null,
  varargs: ?model.Position = null,
  varmap : ?model.Position = null,
  borrow : ?model.Position = null,
  header : ?*BlockHeader   = null,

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
      else => unreachable,
    };
  }
};

origin: model.Position,
data  : Data,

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