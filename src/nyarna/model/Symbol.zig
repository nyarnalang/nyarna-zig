//! a symbol that can be referenced by name.

const model = @import("../model.zig");

const Type  = model.Type;
const Value = model.Value;


const Symbol = @This();

/// A variable defined in Nyarna code.
pub const Variable = struct {
  spec: model.SpecType,
  /// the container owning this variable
  container: *model.VariableContainer,
  /// the offset of this variable inside the container in StackItems.
  /// `container.cur_frame + offset + 1` is the location of this variable's
  /// current value. The 1 skips the current frame's header.
  offset: u15,
  kind: enum {
    /// actual variable. can be assigned to and has no restrictions.
    assignable,
    /// mutable argument. cannot be assigned to but can be associated with
    /// mutable parameters in calls.
    mutable,
    /// non-mutable argument. must be copied to get a mutable value.
    given,
    /// static option. references to this variable will be immediately replaced
    /// by the value it points to.
    static,
  },
  /// set if the variable stands for a parameter of a macro (its index among
  /// the macro's parameter variables). References to it in the macro's body
  /// become `Node.MacroArg`.
  macro_param: ?u32 = null,
  /// set for a capture variable whose value depends on a parameter of a
  /// template (see `Node.arg_level`), so that `\match` on it can drop the
  /// branches for other types.
  template_dependent: bool = false,

  pub fn sym(self: *Variable) *Symbol {
    return Symbol.parent(self);
  }

  /// returns a pointer into the stack referencing the current position of
  /// this variable. precondition: variable is currently named on the
  /// stack.
  pub fn curPtr(self: *Variable) **Value {
    return &self.container.cur_frame.?[1 + self.offset].value;
  }
};

pub const Data = union(enum) {
  func     : *model.Function,
  variable : Variable,
  @"type"  : Type,
  prototype: model.Prototype,
  poison,
};

defined_at: model.Position,
name: []const u8,
data: Data,
/// the type in whose namespace this symbol is declared. null if the symbol is
/// not declared in the namespace of a type.
parent_type: ?Type = null,
/// whether this symbol is the `{getter}`, `{setter}` or `{invariant}` of its
/// parent type.
accessor: Accessor = .none,
/// the level (`Node.level`) of the template application that establishes this
/// symbol, 0 for symbols that are not established by one. Symbols of different
/// levels may have the same name in a namespace, see `Namespace.tryRegister`.
level: u16 = 0,

pub const Accessor = enum {none, getter, setter, invariant};

fn parent(it: anytype) *Symbol {
  const t = @typeInfo(@TypeOf(it)).pointer.child;
  const data: *Data = switch (t) {
    *model.Function => @alignCast(@fieldParentPtr("func", it)),
    Variable => @alignCast(@fieldParentPtr("variable", it)),
    Type => @alignCast(@fieldParentPtr("type", it)),
    model.Prototype => @alignCast(@fieldParentPtr("prototype", it)),
    else => unreachable
  };
  return @fieldParentPtr("data", data);
}

/// definition of a symbol in the currently parsed module
pub const Definition = struct {
  /// symbol's namespace
  ns   : u15,
  sym  : *model.Symbol,
  state: State,

  pub const State = enum {
    /// alive, defined in the current module.
    local,
    /// alive, imported from another module.
    imported,
    /// out of scope.
    dead,
  };
};