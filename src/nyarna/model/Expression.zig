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
  pub const Arg = union(enum) {
    /// this argument has been given as inline, block, or locations expression
    assigned: *Expression,
    /// this argument's parameter has a non-concat type and only a single
    /// expression in the sorter entries will reference it.
    single_from_sorter,
    /// this argument's parameter has a concat type and any number of sorter
    /// entries may reference it. each of the entries may either evaluate to a
    /// concat value or an item, and either must be concatenated to the values
    /// of the other entries referencing the same argument.
    concat_from_sorter,
  };

  /// expression entry in the sorter block
  pub const SorterEntry = struct {
    /// index of the argument that collects the evaluated value of this entry.
    /// not set for arguments of void or poison type, which are not collected.
    target: ?u15,
    /// the expression from the sorter block.
    expr  : *Expression,
  };

  pub const Args = struct {
    /// list of arguments, matches in lengh the parameters declared by the
    /// callee.
    items         : []Arg,
    /// empty if the call doesn't have a sorter block argument.
    sorter_entries: []SorterEntry,

    /// arguments that have all been given as expressions.
    pub fn fromExprs(
      alloc: std.mem.Allocator,
      exprs: []const *Expression,
    ) std.mem.Allocator.Error!Args {
      const items = try alloc.alloc(Arg, exprs.len);
      for (exprs, items) |e, *item| item.* = .{.assigned = e};
      return .{.items = items, .sorter_entries = &.{}};
    }

    /// the expression of an argument that has not been taken from the sorter
    /// block.
    pub fn at(self: Args, index: usize) *Expression {
      return self.items[index].assigned;
    }
  };

  /// only set for calls to keywords, for which it may be relevant.
  ns    : u15,
  target: *Expression,
  args  : Args,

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
  /// statically evaluable expressions of the location's annotations. Each
  /// evaluates to a record, or a list or concatenation of records.
  annotations: []*Expression = &.{},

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

/// variables that an expression may read when it is evaluated at compile time,
/// because the expression defines them itself.
const InnerVars = struct {
  variable : ?*Symbol.Variable,
  container: ?*model.VariableContainer,
  next     : ?*const InnerVars,

  fn contains(self: ?*const InnerVars, v: *Symbol.Variable) bool {
    var cur = self;
    while (cur) |c| : (cur = c.next) {
      if (c.variable == v) return true;
      if (c.container) |cont| if (cont == v.container) return true;
    }
    return false;
  }
};

/// An expression can be evaluated while the module is still being loaded, i.e.
/// in a static context, if it neither reads nor assigns variables of the
/// module: they do not have a value yet. This logs
/// `VariableInStaticContext` for every subexpression that prevents the
/// expression from being evaluated in such a context. Returns true if at least
/// one such subexpression has been found.
pub fn containsNonStatic(self: *Expression, logger: anytype) bool {
  return nonStatic(self, null, logger);
}

fn nonStatic(
  expr  : *Expression,
  inner : ?*const InnerVars,
  logger: anytype,
) bool {
  var found = false;
  switch (expr.data) {
    .access => |*acc| found = nonStatic(acc.subject, inner, logger),
    .assignment => |*ass| {
      logger.VariableInStaticContext(expr.pos);
      found = true;
      _ = nonStatic(ass.rexpr, inner, logger);
    },
    .branches => |*br| {
      if (nonStatic(br.condition, inner, logger)) found = true;
      for (br.branches) |b| if (nonStatic(b, inner, logger)) {found = true;};
    },
    .call => |*call| {
      if (nonStatic(call.target, inner, logger)) found = true;
      for (call.args.items) |item| switch (item) {
        .assigned => |e| if (nonStatic(e, inner, logger)) {found = true;},
        .single_from_sorter, .concat_from_sorter => {},
      };
      for (call.args.sorter_entries) |entry| {
        if (nonStatic(entry.expr, inner, logger)) found = true;
      }
    },
    .concatenation => |items| {
      for (items) |e| if (nonStatic(e, inner, logger)) {found = true;};
    },
    .conversion  => |*conv| found = nonStatic(conv.inner, inner, logger),
    .reinterpret => |*re| found = nonStatic(re.inner, inner, logger),
    .ifopt => |*ifopt| {
      if (nonStatic(ifopt.condition, inner, logger)) found = true;
      const scope = InnerVars{
        .variable = ifopt.variable, .container = null, .next = inner,
      };
      if (nonStatic(ifopt.then, &scope, logger)) found = true;
      if (ifopt.@"else") |e| {
        if (nonStatic(e, inner, logger)) found = true;
      }
    },
    .location => |*loc| {
      if (nonStatic(loc.name, inner, logger)) found = true;
      if (loc.@"type") |t| {
        if (nonStatic(t, inner, logger)) found = true;
      }
      if (loc.default) |d| {
        if (nonStatic(d, inner, logger)) found = true;
      }
    },
    .map => |*map| {
      if (nonStatic(map.input, inner, logger)) found = true;
      if (map.func) |f| {
        if (nonStatic(f, inner, logger)) found = true;
      }
    },
    .match => |*match| {
      if (nonStatic(match.subject, inner, logger)) found = true;
      var iter = match.cases.iterator();
      while (iter.next()) |entry| {
        const scope = InnerVars{
          .variable = null, .container = entry.value_ptr.container,
          .next = inner,
        };
        if (nonStatic(entry.value_ptr.expr, &scope, logger)) found = true;
      }
    },
    .output => |*out| {
      if (nonStatic(out.name, inner, logger)) found = true;
      if (nonStatic(out.body, inner, logger)) found = true;
    },
    .sequence => |paras| {
      for (paras) |para| {
        if (nonStatic(para.content, inner, logger)) found = true;
      }
    },
    .tg_concat   => |*gen| found = nonStatic(gen.inner, inner, logger),
    .tg_list     => |*gen| found = nonStatic(gen.inner, inner, logger),
    .tg_optional => |*gen| found = nonStatic(gen.inner, inner, logger),
    .tg_map      => |*gen| {
      if (nonStatic(gen.key, inner, logger)) found = true;
      if (nonStatic(gen.value, inner, logger)) found = true;
    },
    .tg_sequence => |*gen| {
      if (gen.direct) |d| {
        if (nonStatic(d, inner, logger)) found = true;
      }
      if (gen.auto) |a| {
        if (nonStatic(a, inner, logger)) found = true;
      }
      for (gen.inner) |item| {
        if (nonStatic(item.expr, inner, logger)) found = true;
      }
    },
    .var_retrieval => |*vr| {
      if (!InnerVars.contains(inner, vr.variable)) {
        logger.VariableInStaticContext(expr.pos);
        found = true;
      }
    },
    .varargs => |*va| {
      for (va.items) |item| {
        if (nonStatic(item.expr, inner, logger)) found = true;
      }
    },
    .varmap => |*vm| {
      for (vm.items) |item| {
        switch (item.key) {
          .expr   => |e| if (nonStatic(e, inner, logger)) {found = true;},
          .direct => {},
        }
        if (nonStatic(item.value, inner, logger)) found = true;
      }
    },
    .value, .poison, .void => {},
  }
  return found;
}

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
