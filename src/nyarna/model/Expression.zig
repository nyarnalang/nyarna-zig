const std = @import("std");

const model = @import("../model.zig");

const Node   = model.Node;
const Symbol = model.Symbol;
const Type   = model.Type;
const Value  = model.Value;


const Expression = @This();

/// retrieval of the value of a substructure
pub const Access = struct {
  pub const PathItem = union(enum) {
    field    : struct {
      /// the record as which we see the subject value when accessing it.
      /// important in the case of accessing a record via an embed view.
      t: *model.Type.Record,
      /// index into that type's fields, with 0 being the first_own field.
      index: usize,
    },
    subscript: *Expression,
  };

  subject: *Expression,
  /// list of indexes that identify which part of the value is to be
  /// retrieved.
  path: []const PathItem,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

/// assignment to a variable or one of its inner values
pub const Assignment = struct {
  target: *Symbol.Variable,
  /// list of indexes that identify which part of the variable is to be
  /// assigned.
  path : []const Access.PathItem,
  rexpr: *Expression,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

// if or switch expression that takes an enum expression as input and returns
// the evaluated branch identified by the enum value. Not used for \if on
// optionals (see IfOpt).
pub const Branches = struct {
  condition: *Expression,
  branches : []*Expression,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

/// a call to a function or type constructor.
pub const Call = struct {
  /// only set for calls to keywords, for which it may be relevant.
  ns    : u15,
  target: *Expression,
  exprs : []*Expression,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

pub const Concatenation = []*Expression;

pub const Conversion = struct {
  inner      : *Expression,
  target_type: model.Type,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

/// yields the value of `inner`, typed as the expression's expected type.
/// Used by \mult and \div to pass values of any dimension to `scale`. The
/// value is coerced into a value of the expected dimension, which keeps its
/// content but not its unit.
pub const Reinterpret = struct {
  inner: *Expression,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

/// expression that generates a Location. This is necessary for locations of
/// prototype functions that may contain references to the prototype's params.
pub const Location = struct {
  name       : *Expression,
  @"type"    : ?*Expression,
  default    : ?*Expression,
  additionals: ?*model.Node.Location.Additionals,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

pub const IfOpt = struct {
  condition: *Expression,
  then     : *Expression,
  @"else"  : ?*Expression,
  variable : ?*Symbol.Variable,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

/// A call to \map
pub const Map = struct {
  input: *Expression,
  func : ?*Expression,
  // expected_type defines whether to collect into List, Concat or Seq.

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

pub const Match = struct {
  pub const Body = struct {
    expr     : *Expression,
    container: *model.VariableContainer,
    /// true if a block capture exists.
    has_var  : bool,
  };

  pub const HashMap = std.HashMapUnmanaged(
    model.SpecType, Body, model.SpecType.HashContext,
    std.hash_map.default_max_load_percentage
  );

  subject: *Expression,
  cases  : HashMap,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

pub const Output = struct {
  name  : *Expression,
  schema: ?*Value.Schema,
  body  : *Expression,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

/// part of a Sequence expression.
pub const Paragraph = struct {
  content: *Expression,
  lf_after: usize,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

pub const Sequence = []Paragraph;

/// used to enclose arguments given to a varargs parameter.
/// expected_type will be a List(T).
pub const Varargs = struct {
  pub const Item = struct {
    direct: bool,
    expr  : *Expression,
  };

  items: []Item,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

pub const Varmap = struct {
  pub const Item = struct {
    key: union(enum) {
      expr: *Expression,
      direct,
    },
    value: *Expression,
  };

  items: []Item,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

/// retrieval of a variable's value
pub const VarRetrieval = struct {
  variable: *Symbol.Variable,

  pub fn expr(self: *@This()) *Expression {
    return Expression.parent(self);
  }
};

pub const tg = struct {
  pub const Concat = struct {
    inner: *Expression,

    pub fn expr(self: *@This()) *Expression {
      return Expression.parent(self);
    }
  };

  pub const HashMap = struct {
    key  : *Expression,
    value: *Expression,

    pub fn expr(self: *@This()) *Expression {
      return Expression.parent(self);
    }
  };

  pub const List = struct {
    inner: *Expression,

    pub fn expr(self: *@This()) *Expression {
      return Expression.parent(self);
    }
  };

  pub const Optional = struct {
    inner: *Expression,

    pub fn expr(self: *@This()) *Expression {
      return Expression.parent(self);
    }
  };

  pub const Sequence = struct {
    direct: ?*Expression,
    inner : []Varargs.Item,
    auto  : ?*Expression,

    pub fn expr(self: *@This()) *Expression {
      return Expression.parent(self);
    }
  };
};

pub const Data = union(enum) {
  access       : Access,
  assignment   : Assignment,
  branches     : Branches,
  call         : Call,
  concatenation: Concatenation,
  conversion   : Conversion,
  ifopt        : IfOpt,
  location     : Location,
  map          : Map,
  match        : Match,
  output       : Output,
  reinterpret  : Reinterpret,
  sequence     : Sequence,
  tg_concat    : tg.Concat,
  tg_list      : tg.List,
  tg_map       : tg.HashMap,
  tg_optional  : tg.Optional,
  tg_sequence  : tg.Sequence,
  var_retrieval: VarRetrieval,
  value        : *Value,
  varargs      : Varargs,
  varmap       : Varmap,
  poison, void,
};

pos: model.Position,
data: Data,
/// May be imposed upon it by its context [8.3]. Evaluating this expression
/// will yield a value with a Type in E_{expected_type}.
expected_type: Type,

fn parent(it: anytype) *Expression {
  const t = @typeInfo(@TypeOf(it)).pointer.child;
  const data: *Data = switch (t) {
    Access        => @alignCast(@fieldParentPtr("access", it)),
    Assignment    => @alignCast(@fieldParentPtr("assignment", it)),
    Branches      => @alignCast(@fieldParentPtr("branches", it)),
    Call          => @alignCast(@fieldParentPtr("call", it)),
    Concatenation => @alignCast(@fieldParentPtr("concatenation", it)),
    IfOpt         => @alignCast(@fieldParentPtr("ifopt", it)),
    Location      => @alignCast(@fieldParentPtr("location", it)),
    Map           => @alignCast(@fieldParentPtr("map", it)),
    Match         => @alignCast(@fieldParentPtr("match", it)),
    Output        => @alignCast(@fieldParentPtr("output", it)),
    Reinterpret   => @alignCast(@fieldParentPtr("reinterpret", it)),
    Sequence      => @alignCast(@fieldParentPtr("sequence", it)),
    tg.Concat     => @alignCast(@fieldParentPtr("tg_concat", it)),
    tg.HashMap    => @alignCast(@fieldParentPtr("tg_map", it)),
    tg.List       => @alignCast(@fieldParentPtr("tg_list", it)),
    tg.Optional   => @alignCast(@fieldParentPtr("tg_optional", it)),
    tg.Sequence   => @alignCast(@fieldParentPtr("tg_sequence", it)),
    VarRetrieval  => @alignCast(@fieldParentPtr("var_retrieval", it)),
    Varargs       => @alignCast(@fieldParentPtr("varargs", it)),
    Varmap        => @alignCast(@fieldParentPtr("varmap", it)),
    else => unreachable
  };
  return @fieldParentPtr("data", data);
}