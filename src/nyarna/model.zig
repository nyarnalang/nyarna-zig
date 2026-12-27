const std = @import("std");

pub const locations      = @import("model/locations.zig");
pub const Expression     = @import("model/Expression.zig");
pub const Iterator       = @import("model/Iterator.zig");
pub const Node           = @import("model/Node.zig");
pub const NodeGenerator  = @import("model/NodeGenerator.zig");
pub const Num            = @import("model/Num.zig");
pub const Relationship   = @import("model/Relationship.zig");
pub const Type           = @import("model/types.zig").Type;
pub const Symbol         = @import("model/Symbol.zig");
pub const Value          = @import("model/Value.zig");
pub const ValueGenerator = @import("model/ValueGenerator.zig");

const fmt       = @import("fmt.zig");
const Globals   = @import("Globals.zig");
const highlight = @import("highlight.zig");
const lexing    = @import("model/lexing.zig");
const unicode   = @import("unicode.zig");

pub const Token = lexing.Token;

/// an item on the call stack.
pub const StackItem = extern union {
  /// a value on the stack
  value: *Value,
  /// reference to a stackframe. this is the header of a stackframe, where
  /// the entity owning this frame stores its previous frame.
  frame_ref: ?[*]StackItem
};

/// A cursor inside a source file
pub const Cursor = struct {
  /// The line of the position, 1-based.
  at_line: usize,
  /// The column in front of which the cursor is positioned, 1-based.
  before_column: usize,
  /// Number of bytes in front of this position.
  byte_offset: usize,

  pub fn unknown() Cursor {
    return .{.at_line = 0, .before_column = 0, .byte_offset = 0};
  }

  /// format the cursor in the form "<line>:<column>", without byte offset.
  pub fn format(
    self  : Cursor,
    writer: *std.Io.Writer
  ) std.Io.Writer.Error!void {
    try writer.print("{}:{}", .{self.at_line, self.before_column});
  }

  pub fn formatter(self: Cursor) std.fmt.Alt(Cursor, format) {
    return .{.data = self};
  }
};

/// A token annotated with its starting position
pub const TokenAt = struct {
  token: lexing.Token,
  start: Cursor,

  pub fn isIn(self: TokenAt, comptime expected: anytype) bool {
    inline for (expected) |item| if (self.token == item) return true;
    return false;
  }
};

/// Describes the origin of a construct. Usually start and end cursor are in a
/// source file, but can also come from command line parameters.
pub const Position = struct {
  source: *const Source.Descriptor,
  start : Cursor,
  end   : Cursor,

  const intrinsic_source = Source.Descriptor{
    .name     = "<intrinsic>",
    .locator  = Locator.parse(".std.intrinsic") catch unreachable,
    .argument = false
  };

  /// source of the positions of symbols predefined via \magic in
  /// system.ny. Those symbols are the only ones that may be overridden, which
  /// is detected via this descriptor.
  const predefined_source = Source.Descriptor{
    .name     = "system.ny",
    .locator  = Locator.parse(".std.system") catch unreachable,
    .argument = false
  };

  /// Creates a new position starting at the start of left and ending at the end
  /// of right. Nodes that come from the expansion of a macro defined in another
  /// module keep their position in the macro's source, so the positions of a
  /// node and its neighbors may have different sources. Then, `left` is the
  /// result.
  pub fn span(left: Position, right: Position) Position {
    if (left.source != right.source) return left;
    return .{.source = left.source, .start = left.start, .end = right.end};
  }

  pub fn intrinsic() Position {
    return .{
      .start  = Cursor.unknown(),
      .end    = Cursor.unknown(),
      .source = &intrinsic_source,
    };
  }

  pub fn trimFrontChar(self: Position, byte_len: u3) Position {
    const nstart = Cursor{
      .at_line       = self.start.at_line,
      .before_column = self.start.before_column + 1,
      .byte_offset   = self.start.byte_offset + byte_len,
    };
    return Position{
      .source = self.source, .start = nstart, .end = self.end,
    };
  }

  /// returns the zero-length position at the start of the given position.
  pub fn before(self: Position) Position {
    return .{
      .source = self.source, .start = self.start, .end = self.start,
    };
  }

  /// returns the zero-length position at the end of the given position.
  pub fn after(self: Position) Position {
    return .{
      .source = self.source, .start = self.end, .end = self.end,
    };
  }

  /// returns the position of a predefined symbol, given the position in
  /// system.ny at which it has been predefined.
  pub fn predefined(at: Position) Position {
    return .{
      .start  = at.start,
      .end    = at.end,
      .source = &predefined_source,
    };
  }

  /// true iff this is the position of a predefined symbol.
  pub fn isPredefined(self: Position) bool {
    return self.source == &predefined_source;
  }

  /// formats the position in the form
  ///
  ///   <path/to/file>(<start> - <end>)
  ///
  /// Positions in command-line arguments emit
  ///
  ///   argument "<name>"(<start> - <end>)
  ///
  /// instead. Use formatStart if you only want the <start>.
  pub fn format(
    self  : Position,
    writer: *std.Io.Writer
  ) std.Io.Writer.Error!void {
    try self.formatSource(writer);
    try writer.print(
      "({f} - {f})", .{self.start.formatter(), self.end.formatter()});
  }

  /// like format, but only emits the start cursor.
  pub fn formatStart(
    self  : Position,
    writer: *std.Io.Writer
  ) std.Io.Writer.Error!void {
    try self.formatSource(writer);
    try writer.print("({f})", .{self.start.formatter()});
  }

  fn formatSource(
    self  : Position,
    writer: *std.Io.Writer
  ) std.Io.Writer.Error!void {
    if (self.source.argument) {
      try writer.print("argument \"{s}\"", .{self.source.name});
    } else {
      try writer.writeAll(self.source.name);
    }
  }

  pub fn formatter(self: Position) std.fmt.Alt(Position, format) {
    return .{.data = self};
  }

  pub fn startFormatter(self: Position) std.fmt.Alt(Position, formatStart) {
    return .{.data = self};
  }
};

/// A source provides content to be parsed. This is either a source file or a
/// (command-line) argument
pub const Source = struct {
  /// A source's descriptor specifies metadata about the source. This is used to
  /// refer to the source in position data of nodes and expressions.
  pub const Descriptor = struct {
    /// for files, the path to the file. for command line arguments, the name of
    /// the argument.
    name: []const u8,
    /// the absolute locator that identifies this source.
    locator: Locator,
    /// true iff the source has been given as command-line argument
    argument: bool,

    /// generates the value that should go into Source.locator_ctx from the
    /// absolute locator.
    pub fn genLocatorCtx(self: *const Descriptor) []const u8 {
      const index = std.mem.findLast(u8, self.locator.repr, ".").?;
      return self.locator.repr[0..index + 1]; // include the '.'
    }
  };

  /// This source's metadata. The metadata will live longer than the source
  /// itself, which will be deallocated once it has been parsed completely.
  /// Therefore it is a pointer and is owned by the context.
  meta: *const Descriptor,
  /// the content of the source that is to be parsed
  content: []const u8,
  /// offsets if the source is part of a larger file.
  /// these will be added to line/column reporting.
  /// this feature is exists to support the testing framework.
  offsets: struct {
    line  : usize = 0,
    column: usize = 0,
  },
  /// the locator minus its final element, used for resolving relative locators
  /// inside this source. See Descriptor.genLocatorCtx().
  locator_ctx: []const u8,

  /// returns the position inside the source at the given cursor
  /// (starts & ends there)
  pub fn at(s: *const Source, cursor: Cursor) Position {
    return s.between(cursor, cursor);
  }

  /// returns the position inside the source between start and end
  pub fn between(s: *const Source, start: Cursor, end: Cursor) Position {
    return .{.source = s.meta, .start = start, .end = end};
  }
};

pub const Locator = struct {
  const Error = error {
    parse_error
  };

  repr    : []const u8,
  resolver: ?[]const u8,
  path    : []const u8,

  pub fn parse(input: []const u8) !Locator {
    if (input.len == 0) return Error.parse_error;
    var ret = Locator{.repr = input, .resolver = null, .path = undefined};
    if (input[0] == '.') {
      const end = (std.mem.findScalar(u8, input[1..], '.') orelse
        return Error.parse_error) + 1;
      ret.resolver = input[1..end];
      ret.path = input[end+1..];
    } else {
      ret.path = input;
    }
    return ret;
  }

  pub fn parent(self: Locator) Locator {
    if (self.path.len == 0) return null;
    const end = std.mem.findScalarLast(u8, self.path, '.') orelse 0;
    return if (self.resolver) |res| Locator{
      .repr     = self.repr[0..res.len + 2 + end],
      .resolver = res,
      .path     = self.path[0..end],
    } else Locator{
      .repr     = self.repr[0..end],
      .resolver = null,
      .path     = self.path[0..end],
    };
  }
};

/// BlockConfig describes the syntactic configuration of a block. [7.11]
/// this configuration specifies how to modify parser state when entering the
/// block.
pub const BlockConfig = struct {
  /// Describes changes in command characters. Each .from and .to may be 0.
  /// If both are 0, all command characters will be disabled.
  /// If .from is 0, .to gets to be a new command character with an empty ns.
  /// If .to is 0, .from is to be a command character that gets disabled.
  /// If neither is 0, the command character .from will be disabled and .to
  /// will take its place, referring to .from's namespace.
  pub const Map = struct {
    /// mappings are not defined by intrinsic functions, therefore position is
    /// always in some Input.
    pos : Position,
    from: u21,
    to  : u21
  };

  pub const SyntaxDef = struct {
    pos  : Position,
    index: usize,
  };

  /// custom syntax to use in this block.
  syntax: ?SyntaxDef = null,
  /// see doc of Map
  map: []Map = &.{},
  /// whether begin-of-line colon shall be disabled
  off_colon: ?Position = null,
  /// whether comments shall be disabled
  off_comment: ?Position = null,
  /// whether keyword calls shall *not* be evaluated in this block.
  /// this requires the block being used in a context where it can return an
  /// Ast value.
  full_ast: ?Position = null,
  /// the block's content is given in verse syntax (header item `verse`).
  verse: ?Position = null,
  /// the block's content is given in prose syntax (header item `prose`).
  prose: ?Position = null,
  /// whether warnings are issued in this block and its nested blocks (header
  /// item `warn silent` or `warn loud`). null if not given.
  warn: ?Warn = null,

  pub const Warn = struct {
    pos  : Position,
    loud : bool,
  };

  pub fn formatter(
    self: BlockConfig,
  ) std.fmt.Alt(BlockConfig, fmt.formatBlockConfig) {
    return .{.data = self};
  }
};

/// a type that has been specified at a certain position as target type.
/// usually a type of a location such as a parameter or variable.
pub const SpecType = struct {
  t  : Type,
  pos: Position,

  /// this content ignores the position.
  pub const HashContext = struct {
    pub fn hash(_: HashContext, st: SpecType) u64 {
      return switch (st.t) {
        .structural => |s|  @as(u64, @intCast(@intFromPtr(s))),
        .named      => |in| @as(u64, @intCast(@intFromPtr(in))),
      };
    }

    pub fn eql(_: HashContext, a: SpecType, b: SpecType) bool {
      return a.t.eql(b.t);
    }
  };
};

/// a callable function.
pub const Function = struct {
  /// externally defined function, pre-defined by the Nyarna processor or
  /// registered via Nyarna's API.
  pub const External = struct {
    /// tells the interpreter under which index to look up the implementation.
    impl_index: usize,
    /// whether the implementation depends on the namespace by which the it is
    /// called. This is used for for intrinsic keywords such as \declare,
    /// \import or \func.
    ns_dependent: bool,
  };
  /// Function defined in Nyarna code.
  pub const Nyarna = struct {
    body: *Expression,
  };

  pub const Highlighter = struct {
    syntax    : *highlight.Syntax,
    processors: []*Expression,
  };

  /// A macro. Its body is a template, which is copied when the macro is
  /// called, with references to the macro's parameters replaced by the
  /// arguments. The copy replaces the call. The template lives in global
  /// storage, since the macro may be called from other modules.
  pub const Macro = struct {
    body  : *Node,
    /// the variables that stand for the parameters inside of the body, in the
    /// order of the parameters. A macro with an invalid parameter has no
    /// parameter variable for it.
    params: []const *Symbol.Variable,
    /// results of previous expansions, for macros without `Ast` parameters.
    /// See `Interpreter.expandMacro`.
    memo  : std.ArrayList(Memo) = .empty,
    /// true once the template has been checked, see `Interpreter.probeMacro`.
    probed: bool = false,

    pub const Memo = struct {
      /// the argument values, in global storage.
      args  : []const *Value,
      /// null while the expansion is in progress.
      result: ?*Value,
      /// the record type that the expansion generates, if it generates one.
      /// Calls with the same arguments within the expansion refer to it.
      generated: ?*Type.Named = null,
      /// true while the call is being expanded. Calls with the same arguments
      /// then are recursive calls, also if they originate from another macro.
      active: bool = true,
    };
  };

  pub const Data = union(enum) {
    ny   : Nyarna,
    ext  : External,
    hl   : Highlighter,
    macro: Macro,
  };

  callable: *Type.Callable,
  /// if the function is named, this is the reference to the symbol naming the
  /// function.
  name      : ?*Symbol,
  data      : Data,
  defined_at: Position,
  /// contains the pointer to the function's current stack frame.
  /// referenced by the variables that represent the arguments of the invocation
  /// of this function.
  variables: *VariableContainer,

  pub fn sig(self: *const Function) *const Signature {
    return self.callable.sig;
  }

  /// returns the pointer to the first argument in the given stack frame.
  /// the stack frame will usually be `self.variables.cur_frame.?`. The frame
  /// must be given so that this function can also be used on a new stack frame
  /// that is currently being filled and is not yet the current stack frame.
  pub fn argStart(self: *const Function, frame: [*]StackItem) [*]StackItem {
    // arguments are at the *end* of the function's frame
    // (because their variables are generated after those inside the
    // function's body).
    return
      frame + 1 + self.variables.num_values - self.callable.sig.parameters.len;
  }
};

/// part of any structure that defines variables.
/// variables reference this to access their current value.
pub const VariableContainer = struct {
  /// base pointer from which the variables' values can be accessed via offset.
  cur_frame: ?[*]StackItem = null,
  /// number of values in this frame. This does not necessarily equal the number
  /// of variables since variables can share a slot if their lifetimes to not
  /// overlap.
  num_values: u15,
  /// set if a `\var` has generated a `Node.VarDecl` in this frame. The owner
  /// of the frame establishes its variables, which needs the types of their
  /// annotations, so it must not do that before the names they refer to are
  /// known.
  has_decls: bool = false,
};

/// the signature of a callable entity.
pub const Signature = struct {
  pub const Parameter = struct {
    pos    : Position,
    name   : []const u8,
    spec   : SpecType,
    capture: enum {default, varargs, mut},
    default: ?*Expression,
    config : ?BlockConfig,
    /// whether the parameter has been flagged `{sortable}`: a sorter block
    /// argument may assign expressions to it.
    sortable: bool = false,
  };

  parameters  : []Parameter,
  primary     : ?u21,
  /// true iff the primary parameter has been flagged `{implicit}`: the call's
  /// single unnamed argument is mapped to it, and arguments of other
  /// parameters must be named.
  implicit    : bool = false,
  /// true iff the primary parameter has the default header `:~`: a primary
  /// block that has no header of its own is a sorter block.
  sorter      : bool = false,
  varmap      : ?u21,
  auto_swallow: ?struct{
    param_index: u21,
    depth      : u21,
  },
  returns: Type,

  pub fn isKeyword(sig: *const Signature) bool {
    return sig.returns.isNamed(.ast);
  }

  pub fn typedef(self: *const @This()) Type {
    return Type.Structural.typedef(self);
  }
};


pub const Prototype = enum {
  textual, dimension, numeric, @"enum", optional, concat, list, sequence,
  hashmap, record, intersection,

  /// the name of the prototype as declared in system.ny.
  pub fn name(self: Prototype) []const u8 {
    return switch (self) {
      .textual      => "Textual",
      .dimension    => "Dimension",
      .numeric      => "Numeric",
      .@"enum"      => "Enum",
      .optional     => "Optional",
      .concat       => "Concat",
      .list         => "List",
      .sequence     => "Sequence",
      .hashmap      => "HashMap",
      .record       => "Record",
      .intersection => "Intersection",
    };
  }
};

/// how values are rounded. The order must match the values of the
/// RoundingPolicy enum in system.ny.
pub const RoundingPolicy = enum {
  floor, ceil, halfUp, halfDown, halfEven, zero, @"error",
};

/// A module represents a loaded file.
pub const Module = struct {
  /// exported symbols
  symbols: []*Symbol,
  /// exported relationships
  relationships: []const *const Relationship = &.{},
  /// a module's root is a function that, when called with arguments for the
  /// module's parameters, returns the module's content value. libraries have
  /// no root function.
  root: ?*Function,
  /// true iff this module is standalone
  standalone: bool,
  /// only relevant if standalone == true. holds the module's schema, or null
  /// if the output schema is used.
  schema: ?*Value.Schema,

  pub fn locator(self: *Module) Locator {
    return self.root.pos.source.locator;
  }
};