# This module bootstraps Nyarna's commands and types.
# To facilitate this, it needs pre-defined commands that are only available
# when parsing this file. Those commands are:
#
# \magic
#   establishes the symbols given as `predef` in this module, before its
#   primary block is parsed, since the content of the block needs them in order
#   to be parsed. Each predefined symbol must later be properly defined, and
#   only the proper definition will be exported. The established symbols have
#   the same semantics as the properly defined ones will have. This file is the
#   (swallowed) content of a call of \magic.
# \allNamespaces
#   establishes symbols that are available in all namespaces.
# \unique
#   declares unique types. Their names define their semantics.
#   The argument defines the parameters of its constructor, if any.
# \prototype
#   declares a prototype. The primary argument is the prototype's parameter(s).
#   an optional secondary argument 'constructor' defines the parameters of the
#   constructor of the prototype's instances.
# \protosyms
#   declares the symbols available in the namespace of every instance of the
#   given prototype: functions via \builtin and types via \builtinType.
#   Each prototype can have at most one \protosyms block.
# \builtinType
#   declares a type inside \protosyms that is created by the implementation
#   for each instance of the prototype. The argument is the prototype of which
#   the created type is an instance.
# \This
#   Placeholder symbol for the instance type in a prototype's constructor and
#   symbols. For every instance of the prototype, the symbols will be
#   available with \This being replaced by the instance type. Some prototypes
#   provide additional placeholders for the arguments of the instantiation,
#   e.g. \Inner for \List, and for types derived from the instance, e.g.
#   \Inverse for \Dimension. The latter are not available in the
#   constructor.

\magic(predef=Ast, FrameRoot, HashMap, List, Optional, Type, keyword):<verse>:>

allNamespaces {
  # This keyword declares symbols that reference functions or types.
  #
  # If a `namespace` is given, the symbols are declared inside of it.
  # For example, `declare(Ze) { hir = func[] { 42 } }` declares `Ze.hir`.
  #
  # If no `namespace` is given, the symbols are declared in the namespace to
  # which the `declare` call belongs, i.e. `declare {…}` uses the standard
  # namespace of the current verse block, `@declare {…}` would use the
  # namespace of `@`, and in prose syntax, it's always the namespace of the
  # character introducing the `declare` keyword.
  #
  # All symbols defined in `public` will be exported by the current module;
  # another module importing it will see those symbols. All symbols defined in
  # `private` will only be available in this module. All symbols in both
  # arguments will only be visible in this module until the block surrounding
  # the call to `declare` ends.
  #
  # `relations` declare relationships between Dimension types. For example,
  #
  #     declare {
  #       Length   = \Dimension(m=1u)
  #       Duration = \Dimension(sec=1u)
  #       Speed    = \Dimension(mps=1u)
  #     } :relations {
  #       Length = Speed * Duration
  #     }
  #
  # `relations` can refer to types declared in `public` or `private`, as shown.
  # The lifetime of a relationship is bound to the referenced type with the
  # shortest lifetime. It is exported if all participating types are exported.
  # Relationships are used by the `mult` and `div`, and the corresponding
  # `*` and `/` / `//` operators.
  declare = keyword[
    namespace: Optional(Type);
    public   : Optional(Ast), {primary}:<syntax definitions>;
    private  : Optional(Ast), {}:<syntax definitions>;
    relations: Optional(Ast), {}:<syntax relations>;
  ]

  # This keyword defines a runtime function. The function's canonical name is
  # the name to which it is assigned in a `declare` block, if any.
  #
  # The return type can be explicitly specified in `return`; if it isn't, it
  # will be inferred from the given `body`. The function's parameters are
  # specified in `params` and will be available in the `body` as symbol in the
  # namespace from which `func` was called.
  func = keyword[
    return: Optional(Ast);
    params: Optional(Ast), {}:<syntax locations>;
    body  : FrameRoot {primary};
  ]

  # This keyword defines a macro. A macro's canonical name is defined like that
  # of a function, and macros are callable like functions, but calls to them
  # resolve statically. Resolving a macro call will replace it with the macro's
  # body at the call site, with parameter references being replaced by the
  # given arguments.
  #
  # A macro's body is thus a template, and even constructs that are evaluated
  # statically, like calls to keywords or other macros, are evaluated at the
  # macro's call sites. However, referenced names in a macro (symbols, record
  # fields, ...) are resolved in the context where the macro is defined.
  #
  # Macros may have parameters with the type Ast. An argument to such a
  # parameter is not evaluated statically; instead, references that parameter
  # are replaced by the given expression during macro call resolution.
  #
  # All macro parameters that do not have the type Ast are evaluated statically
  # and thus must not contain references to variables, but may contain other
  # constructs that can be evaluated statically.
  #
  # A macro is not a first-class value like functions and types are. Macros may
  # only be used as callee in a call, or as right-hand side of a definition.
  macro = keyword[
    params: Optional(Ast), {}:<syntax locations>;
    body  : Ast {primary}:<fullast>;
  ]

  # This keyword imports another module into the current one. All exported
  # symbols of the referenced module will be established in the namespace
  # from which `import` was called.
  import = keyword[locator: Ast]

  # This keyword defines a set of variables defined in `defs`.
  # The variable symbols will be visible until block surrounding the call to
  # `var` ends; the variables are established in the current FrameRoot (e.g. a
  # function body).
  var = keyword[defs: Ast {primary}:<syntax locations>]
}

# This initial `declare` block defines symbols whose block configurations must
# be available inside the following main `declare` block.
declare {
  # This type describes the abstract syntax tree and will take any content.
  # It is used for compile-time keyword signatures; usually, the keyword's
  # semantics restrict the possible contents, which might not be describable
  # via the type system. It might also be that using the proper type is not
  # possible since it would introduce a bootstrapping loop.
  #
  # This is a virtual type, no value will have this type.
  Ast = unique()

  # This keyword defines a keyword. The keyword's canonical name is the name
  # to which it is assigned in a `declare` block, and it may only be used
  # that way – defining a keyword not directly inside a `declare` block is
  # not allowed.
  #
  # The keyword must be backed in the implementation, be it defined by the base
  # implementation or via the implementation's API, if any. The canonical name
  # of the keyword and the namespace it is defined in will be used to look up
  # its native implementation.
  #
  # The return type of the keyword is always Ast. A call to a keyword will
  # always be evaluated statically upon encountering it, unless it is part of
  # a block with `fullast` header. The actual result of the evaluation will
  # replace the keyword call in the static Ast. Keywords may have side effects,
  # for example `declare` will establish symbols.
  keyword = keyword[params: Ast {primary}:<syntax locations>]

  # This keyword defines a builtin function. It works like a function, but must
  # be backed by the implementation like a keyword, and may only be used
  # directly inside of a `declare` block.
  #
  # The `return` type must be explicitly given since it cannot be inferred.
  builtin = keyword[
    return: Ast;
    params: Ast {primary}:<syntax locations>;
  ]
}

declare {
  # the following definitions must come first to make the implementation
  # happy. There are some circular references in our type definitions here and
  # the order of types tells the interpreter in which order to resolve them so
  # that everything works.

  # This prototype defines an enumeration type. `values` must be a list of
  # either literal text (e.g. `"xe"`) or enum literals (e.g. `.xem`). Each
  # given value will also be available inside the type's namespace, e.g.
  # `declare { Xers = Enum(.fae, .faer) }` would define `Xers.fae` and
  # `Xers.faer`.
  Enum = prototype[values: List(Ast), {varargs}] :constructor {
    input: Literal {primary}
  }

  # This prototype defines a dimension type. Dimension types can hold numeric
  # values. Each dimension type may define any number of suffices, and each
  # suffix will have a factor. The suffixes may be used to write numeric
  # literals of the dimension type.
  Dimension = prototype[suffixes: HashMap(Literal, Ast), {varmap}] :constructor {
    input: Literal {primary}
  }

  # This prototype defines a numeric type. Numeric types have as `base` a
  # dimension type, and restrain it:
  #
  #  * `min` and `max` are the inclusive minimal and maximal allowed value.
  #  * `exp`, if given, is the minimal decimal exponent to which values are
  #    rounded. e.g. `exp=-2` will round `1.234` to `1.23`.
  #    `rounding`, which must be a RoundingPolicy if given, will define how
  #    this rounding is implemented – if not given, RoundingPolicy.halfEven
  #    will be used.
  Numeric = prototype[
    base         : Ast;
    min, max     : Optional(Ast);
    exp, rounding: Optional(Ast);
  ] :constructor {
    input: Literal {primary}
  }

  # A Type describes any Nyarna type. Types are first-class values.
  Type = unique()

  # The Void type is used to describe the abscense of a value. `null` is its
  # only value, which can be generated by calling `Void()` (useful in prose).
  Void = unique() {
    # has a constructor that takes no parameters
  }

  # A Location describes a variable, parameter, or record field. It is usually
  # defined in locations syntax, though it may also be constructed
  # programatically via its constructor.
  Location = unique [
    name    : Literal;
    type    : Type;
    primary = false;
    implicit = false;
    sortable = false;
    varargs = false;
    varmap  = false;
    mut     = false;
    # annotations: record values (or concatenations of them) that are
    # statically evaluable.
    annotations: List(Ast), {varargs};
    header  : Optional(BlockHeader);
    default : Optional(Ast), {primary};
  ]

  # A Definition describes a function or type symbol. It is usually defined
  # in definitions syntax, though it may also be constructed programatically
  # via its constructor.
  Definition = \unique[
    name     : Literal;
    merge    = false;
    accessor = Accessor.none;
    item     : Ast {primary};
  ]

  Schema = unique()

  SchemaDef = unique [
    root     : Ast;
    public   : Optional(Ast), {primary}:<syntax definitions, fullast>;
    private  : Optional(Ast), {}:<syntax definitions, fullast>;
    relations: Optional(Ast), {}:<syntax relations, fullast>;
    backends : Optional(Ast), {}:<syntax definitions>;
  ]

  SchemaExt = unique [
    public   : Optional(Ast), {primary}:<syntax definitions, fullast>;
    private  : Optional(Ast), {}:<syntax definitions, fullast>;
    relations: Optional(Ast), {}:<syntax relations, fullast>;
    backends : Optional(Ast), {}:<syntax definitions>;
  ]

  backend = keyword [
    vars    : Optional(Ast), {primary}:<syntax locations>;
    funcs   : Optional(Ast), {}:<syntax definitions, fullast>;
    body    : Optional(FrameRoot);
  ]

  Output = unique [
    name  : Ast;
    schema: Optional(Ast);
    body  : Ast            {primary};
  ]

  Concat = prototype [inner: Ast {primary}]

  Optional = prototype[inner: \Ast {primary}]

  List = prototype [Inner: \Ast {primary}] :constructor {
    items: List(Inner), {varargs}
  }

  Sequence = prototype [
    inner: List(Ast), {varargs};
    direct, auto: Optional(Ast);
  ]

  HashMap = prototype[key, value: \Ast] :constructor {
    items: HashMap(Key, Value), {varmap}
  }

  Record = prototype [
    embed    : List(Ast)    , {varargs};
    abstract : Optional(Ast);
    fields   : Optional(Ast), {primary}:<syntax locations>;
  ]

  Intersection = prototype [types: List(Ast), {varargs}]

  Textual = prototype [
    cats            : List(Ast)    , {varargs};
    include, exclude: Optional(Ast);
  ] :constructor {
    input: Literal {primary}
  }

  library    = keyword[
    options: Optional(Ast), {primary}:<syntax locations>
  ]

  standalone = keyword[
    options: Optional(Ast), {primary}:<syntax locations>;
    params : Optional(Ast), {}:<syntax locations>;
    schema : Optional(Ast);
  ]

  fragment = keyword[
    root   : Ast;
    options: Optional(Ast), {primary}:<syntax locations>;
    params : Optional(Ast), {}:<syntax locations>;
  ]

  # a conditional expression that evaluates the condition at runtime and
  # returns either the `then` branch or the `else` branch. Only the chosen
  # branch is evaluated at runtime.
  #
  # If the condition has type `Bool`, the `then` branch is returned if it is
  # true, and the `else` branch if not.
  #
  # If the condition has an `Optional` type, the `then` branch may have a
  # capture variable whose type is the inner type of that `Optional` type.
  # if the condition is not `Void`, the `then` branch is then evaluated and
  # returned with the capture variable holding the condition value; if the
  # condition is `Void`, the `else` branch is evaluated and returned instead.
  #
  # A missing `else` branch will return `Void()` when selected.
  if = keyword[
    condition: Ast;
    then     : Ast            {primary};
    else     : Optional(Ast);
  ]

  # selects one of its branches at compile time. The condition must be
  # evaluable statically.
  #
  # A `Bool` condition will select the `then` branch if it is true; the `else`
  # branch if not. A non-`Bool` condition will select the `then` branch unless
  # it is `Void`, in which case it will select the `else` branch. Non-`Bool`
  # conditions allow a capture variable on `then` which holds the condition.
  # Apart from `Bool` and `Void`, only conditions are accepted whose type can
  # be the inner type of `Optional`.
  #
  # The branch that is not selected is dropped without being interpreted and
  # may be semantically invalid. A missing `else` branch will return `Void()`
  # when selected.
  when = keyword[
    condition: Ast;
    then     : Ast            {primary}:<fullast>;
    else     : Optional(Ast), {}:<fullast>;
  ]

  map = keyword[
    input    : Ast            {primary};
    func     : Optional(Ast);
    collector: Optional(Ast);
  ]

  for = keyword[
    input    : Ast;
    collector: Optional(Ast);
    body     : FrameRoot      {primary};
  ]

  unroll = keyword[
    input    : Ast;
    collector: Optional(Ast);
    body     : Ast            {primary}:<fullast>;
  ]

  # `generic` is a template for the types of the subject that no case accepts.
  # For each such type, a case is generated from a copy of the template, with
  # the capture of `generic` as capture variable. Since the variable has the
  # type of its case, the template can reflect on it, e.g. via `typeOf`.
  match = keyword[
    subject: Ast;
    generic: Optional(Ast), {}:<fullast>;
    cases: HashMap(Type, FrameRoot), {primary, varmap};
  ]

  # A matcher is a function that dispatches on the type of its argument. Its
  # input type is the intersection of the types of its cases. If `generic` is
  # given (see `match`), `input` must be, and is the type that the matcher
  # accepts: `generic` is instantiated for the types of `input` that no case
  # accepts, and it is an error if there are none. Without `generic`, `input`
  # is optional and must equal the intersection of the case types.
  matcher = keyword[
    input  : Optional(Ast);
    generic: Optional(Ast), {}:<fullast>;
    cases  : HashMap(Type, FrameRoot), {primary, varmap};
  ]

  # adds values of the same dimension. The result has that dimension, or is of
  # the expected Numeric type if that is based on the dimension. It is an error
  # if the dimensions of the operands differ. Literals without a suffix have
  # the dimension Number.
  add = keyword[summands: List(Ast), {varargs}]

  # subtracts values of the same dimension, see `add`.
  sub = keyword[minuend, subtrahend: Ast]

  # multiplies values of possibly different dimensions. The result's dimension
  # is calculated from the relationships between the factors' dimensions.
  # `exp` and `rounding` are forwarded to `scale` of the result.
  mult = keyword[
    factors      : List(Ast)    , {varargs};
    exp, rounding: Optional(Ast);
  ]

  # divides values of possibly different dimensions. The result's dimension is
  # calculated from the relationship between the operands' dimensions.
  # `exp` and `rounding` are forwarded to `scale` of the result.
  div = keyword[
    numerator, denominator: Ast;
    exp, rounding         : Optional(Ast);
  ]

  # compare values of the same dimension (including Numeric types), or, for
  # \eq and \neq, textual values. Literals without a suffix have the dimension
  # Number, literals are typed by the other operand if that is textual. The
  # result is a Bool.
  eq  = keyword[left, right: Ast]
  neq = keyword[left, right: Ast]
  lt  = keyword[left, right: Ast]
  gt  = keyword[left, right: Ast]
  lte = keyword[left, right: Ast]
  gte = keyword[left, right: Ast]

  # literal list: the inner type is the intersection of the items' types unless
  # the context expects a list.
  listOf = keyword[items: List(Ast), {varargs}]
  # literal hashmap, see `listOf`. Keys are given as names (`\mapOf(a=1)`) or
  # as expressions in block names (`:(\expr):`).
  mapOf = keyword[items: HashMap(Ast, Ast), {varmap}]

  Bool = Enum(.false, .true)
  Accessor = Enum(.none, .getter, .setter, .invariant)
  RoundingPolicy = Enum(
    .floor, .ceil, .halfUp, .halfDown, .halfEven, .zero, .error
  )
  # the dimension of dimensionless numbers. It has no suffixes.
  Number = Dimension()
  Integer = Numeric(Number, exp=0)
  Natural = Numeric(Number, min=0, exp=0)
  Positive = Numeric(Number, min=1, exp=0)
  # type of decimal exponents.
  Exp = Numeric(Number, min=-128, max=127, exp=0)
  UnicodeCategory = Enum(
    .Lu, .Ll, .Lt, .Lm, .Lo, .Lut, .LC, .L, .Mn, .Mc, .Me, .Nd, .Nl, .No, .M,
    .Pc, .Pd, .Ps, .Pe, .Pi, .Pf, .Po, .P, .Sm, .Sc, .Sk, .So, .S, 3MPS,
    .Zs, .Zl, .Zp, .Cc, .Cf, .Co, .Cn
  )
  Text = Textual()
  Identifier = Textual(cats = .L, .Nd, include = "_")
  OutputName = \Textual(cats = .L, .Nd, include = "\\ /-_.!~*'()")

  block = keyword[content: Ast {primary}]
  verse = keyword[content: Ast {primary}:<verse>:>]

  # Returns a callable that can syntax highlight input of the given syntax.
  # The returned callable has the following signature:
  #   content: Text            {primary}:<off>
  #   before : Optional(Text), {       }:<off>
  # `content` is the text to be highlighted, `before` can be additional text
  # that should be parsed before `content` to set up the correct syntax context.
  # the return type is inferred from the given renderers.
  highlighter = keyword[
    # name of the syntax to highlight.
    syntax    : Ast;
    # Renderers for each of the items occurring in the syntax.
    # These are defined by the syntax. Each renderer may have a capture that
    # will contain the rendered content of the entity that should be rendered.
    # The type of this capture will be the inferred return type of the
    # whole highlighting function.
    renderers : HashMap(Literal, Ast), {varmap};
  ]
} :private {
  FrameRoot   = unique()
  Literal     = unique()
  BlockHeader = unique()
  Space       = unique()
}

# the symbols of the prototypes' instances are declared after all types exist,
# so that they can reference each other freely.

protosyms(Dimension) {
  # the inverse dimension, whose values are the reciprocals of this
  # dimension's values. Number is its own inverse.
  Inverse = builtinType(Dimension)
  # enum of the suffixes of this dimension and its inverse.
  Suffix  = builtinType(Enum)

  add = builtin(This)[values: List(This), {varargs}]
  sub = builtin(This)[minuend, subtrahend: This]
  # multiplies the base value with each of the factors. If `exp` is given, or
  # the result is of a decimal Numeric type, the result is rounded via
  # `rounding` (default: the Numeric type's rounding, else halfEven). The
  # result keeps the unit of `base` if it has the result's dimension.
  scale = builtin(This)[
    base    : This;
    factors : List(Number) , {varargs};
    exp     : Optional(Exp);
    rounding: Optional(RoundingPolicy);
  ]
  # the reciprocal of the value. Keeps the value's unit, which will then be in
  # the denominator.
  invert = builtin(Inverse)[value: This]
  lt  = builtin(\Bool)[left, right: This]
  gt  = builtin(Bool)[left, right: This]
  lte = builtin(Bool)[left, right: This]
  gte = builtin(Bool)[left, right: This]
  eq  = builtin(Bool)[left, right: This]
  neq = builtin(Bool)[left, right: This]
  # the value in units of factor 1 as Number. If `exp` is given, the value is
  # rounded to it. If `forceDecimals` is true, the result has exactly that
  # exponent; else, the largest exponent possible without losing precision.
  value = builtin(Number)[
    value          : This;
    exp            : Optional(Exp);
    rounding       = RoundingPolicy.halfEven;
    forceDecimals  = false;
  ]
  # renders the value with the given suffix, or with the value's current
  # unit. `exp` and `rounding` work like for `value`. If `forceDecimals` is
  # false, trailing zeros after the decimal point are removed.
  fmt = builtin(Text)[
    value          : This;
    suffix         : Optional(Suffix);
    exp            : Optional(Exp);
    rounding       = RoundingPolicy.halfEven;
    forceDecimals  = false;
  ]
}

# \Base is the dimension of the Numeric type. The functions take values of
# that dimension so that a Numeric type's constraints are only checked on the
# result.
protosyms(Numeric) {
  add = builtin(This)[values: List(Base), {varargs}]
  sub = builtin(This)[minuend, subtrahend: Base]
  # see \Dimension::scale.
  scale = builtin(This)[
    base    : This;
    factors : List(Number) , {varargs};
    exp     : Optional(Exp);
    rounding: Optional(RoundingPolicy);
  ]
  lt  = builtin(Bool)[left, right: Base]
  gt  = builtin(Bool)[left, right: Base]
  lte = builtin(Bool)[left, right: Base]
  gte = builtin(Bool)[left, right: Base]
  eq  = builtin(Bool)[left, right: Base]
  neq = builtin(Bool)[left, right: Base]
  # the value in units of factor 1 as Number. If `exp` is given, the value is
  # rounded to it. If `forceDecimals` is true, the result has exactly that
  # exponent; else, the largest exponent possible without losing precision.
  value = builtin(Number)[
    value          : This;
    exp            : Optional(Exp);
    rounding       = RoundingPolicy.halfEven;
    forceDecimals  = false;
  ]
  # renders the value with the given suffix, or with the value's current
  # unit. `exp` and `rounding` work like for `value`. If `forceDecimals` is
  # false, trailing zeros after the decimal point are removed.
  fmt = builtin(Text)[
    value          : This;
    suffix         : Optional(Suffix);
    exp            : Optional(Exp);
    rounding       = RoundingPolicy.halfEven;
    forceDecimals  = false;
  ]
}

protosyms(Concat) {
  len = builtin(Natural)[this: This]
  # equal if both have the same length and equal items at every position.
  eq  = builtin(Bool)[self, other: This]
  neq = builtin(Bool)[self, other: This]
  item {getter} = builtin(Inner)[this : This; index: Positive]
  set {setter} = builtin(Void)[
    this : This {mut};
    index: Positive;
    value: Inner;
  ]
}

protosyms(List) {
  len           = builtin(Natural)[this: This]
  # appends the items.
  push   = builtin(Void)[self: This {mut}; items: List(Inner), {varargs}]
  # removes the last `amount` items.
  pop    = builtin(Void)[self: This {mut}; amount = Natural(1)]
  # inserts the items in front of the item at index `before`. `before` may be
  # the list's length + 1, which appends.
  insert = builtin(Void)[
    self  : This {mut};
    before: Positive;
    items : List(Inner), {varargs};
  ]
  # removes `amount` items starting at index `start`.
  remove = builtin(Void)[
    self  : This {mut};
    start : Positive;
    amount = Natural(1);
  ]
  clear  = builtin(Void)[self: This {mut}]
  eq     = builtin(Bool)[self, other: This]
  neq    = builtin(Bool)[self, other: This]
  item {getter} = builtin(Inner)[this : This; index: Positive]
  set  {setter} = builtin(Void)[
    this : This      {mut};
    index: Positive;
    value: Inner;
  ]
}

protosyms(Sequence) {
  len = builtin(Natural)[self: This]
  eq  = builtin(Bool)[self, other: This]
  neq = builtin(Bool)[self, other: This]
  item {getter} = builtin(Inner)[this : This; index: Positive]
  set  {setter} = builtin(Void)[
    this : This      {mut};
    index: Positive;
    value: Inner
  ]
}

protosyms(HashMap) {
  len    = builtin(Natural)[self: This]
  # removes the item with the given key. returns whether there was one.
  remove = builtin(Bool)[self: This {mut}; key: Key]
  # equal if both have the same keys, with equal values.
  eq     = builtin(Bool)[self, other: This]
  neq    = builtin(Bool)[self, other: This]
  item {getter} = builtin(Value)[this: This; key: Key]
  set  {setter} = builtin(Void)[
    this: This {mut};
    key : Key;
    value: Value;
  ]
}

protosyms(Enum) {
  eq    = builtin(Bool)[self, other: This]
  neq   = builtin(Bool)[self, other: This]
  # number of values of the enum.
  len   = builtin(Natural)[self: This]
  # the value at the given position, counting from 1.
  item  = builtin(This)[index: Positive]
  # the position of the value, counting from 1.
  index = builtin(Positive)[self: This]
}

protosyms(Record) {
  eq  = builtin(Bool)[self, other: This]
  neq = builtin(Bool)[self, other: This]
}

protosyms(Textual) {
  len   = builtin(Natural)[self: This]
  eq    = builtin(Bool)[self, other: This]
  neq   = builtin(Bool)[self, other: This]
  slice = builtin(This)[self: This; start, end: Optional(Positive)]
  # replaces every occurrence of an item in `old` with the item at the same
  # position in `new`. `old` is ordered by precedence, meaning that later
  # items are only checked after earlier items failed to match. the value
  # on which this is called is processed left-to-right. replacements will
  # not be done on the result of other replacements.
  replace = builtin(This)[
    self: This;
    # these two lists must have the same size, and `old` must not contain
    # empty values.
    old, new: List(This), {varargs};
  ]
}

\library()

declare(SchemaDef) {
  use = keyword[
    base      : SchemaDef;
    backend   : Optional(Identifier);
    extensions: List(SchemaExt),       {varargs};
  ]
}

declare(Bool) {
  not  = builtin(Bool)[self: Bool]
  # true if at least one item is true. false for no items.
  or   = builtin(Bool)[items: List(Bool), {varargs}]
  # true if all items are true. true for no items.
  and  = builtin(Bool)[items: List(Bool), {varargs}]
  nor  = builtin(Bool)[items: List(Bool), {varargs}]
  nand = builtin(Bool)[items: List(Bool), {varargs}]
  xor  = builtin(Bool)[self, other: Bool]
}

declare(Type) {
  # the name of a named type. It is an error to ask for the name of a type
  # that has none, e.g. a list type.
  name = builtin(Text)[this: Type]
  # comparison of types by their position in the type lattice: `a < b` iff a
  # value of type `a` can be used where `b` is expected and the types are not
  # equal. The lattice is a partial order: of two types, none of `<`, `==` and
  # `>` may be true. A record that embeds another record is not lesser than it.
  eq  = builtin(Bool)[self, other: Type]
  neq = builtin(Bool)[self, other: Type]
  lt  = builtin(Bool)[self, other: Type]
  lte = builtin(Bool)[self, other: Type]
  gt  = builtin(Bool)[self, other: Type]
  gte = builtin(Bool)[self, other: Type]
}

declare(Location) {
  name = builtin(Identifier)[this: Location]
  type = builtin(Type)[this: Location]
  # returns the annotations of the location as a static list of record values.
  annotations = keyword[this: Ast]
}
