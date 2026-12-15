# This module bootstraps Nyarna's commands and types.
# To facilitate this, it needs pre-defined commands that are only available
# when parsing this file. Those commands are:
#
# \predefine
#   establishes symbols in this module that are needed in symbol definitions.
#   Each predefined symbol must later be properly defined, and only the proper
#   definition will be exported. The established symbols have the same
#   semantics as the properly defined ones will have.
# \magic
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

\predefine(Ast, FrameRoot, HashMap, List, Optional, Type, keyword)

\magic:
  declare = \keyword[
    namespace: \Optional(\Type);
    public   : \Optional(\Ast) {primary}:<syntax definitions>;
    private  : \Optional(\Ast) {}:<syntax definitions>;
    relations: \Optional(\Ast) {}:<syntax relations>;
  ]

  func = \keyword[
    return: \Optional(\Ast);
    params: \Optional(\Ast) {}:<syntax locations>;
    body  : \FrameRoot {primary};
  ]

  import = \keyword[locator: \Ast]

  var = \keyword[defs: \Ast {primary}:<syntax locations>]
\end(magic)

# These symbols are defined in an initial declare block so that their block
# configurations are available in the following declare block.
\declare:
  Ast = \unique()
  keyword = \keyword[params: \Ast {primary}:<syntax locations>]

  builtin = \keyword[
    return: \Ast;
    params: \Ast {primary}:<syntax locations>;
  ]
\end(declare)

\declare:
  # the following definitions must come first to make the implementation
  # happy. There are some circular references in our type definitions here and
  # the order of types tells the interpreter in which order to resolve them so
  # that everything works.

  Enum = \prototype:
    values: \List(\Ast) {varargs}
  :constructor:
    input: \Literal {primary}
  \end(prototype)

  # a dimension is the base of Numeric types and a type of its own. Its
  # suffixes are the units with which its values can be written.
  Dimension = \prototype:
    suffixes: \HashMap(\Literal, \Ast) {varmap}
  :constructor:
    input: \Literal {primary}
  \end(prototype)

  # `exp` is the minimal exponent of a decimal type, whose values are rounded
  # to it via `rounding`. Without `exp`, values may be arbitrary fractions.
  Numeric = \prototype:
    base         : \Ast
    min, max     : \Optional(\Ast)
    exp, rounding: \Optional(\Ast)
  :constructor:
    input: \Literal {primary}
  \end(prototype)

  Type = \unique()
  Void = \unique:
    # has a constructor that takes no parameters
  \end(unique)

  Location = \unique:
    name    : \Literal
    type    : \Type
    primary = \Bool(false)
    varargs = \Bool(false)
    varmap  = \Bool(false)
    mut     = \Bool(false)
    header  : \Optional(\BlockHeader)
    default : \Optional(\Ast) {primary}
  \end(unique)

  Definition = \unique:
    name     : \Literal
    merge    = \Bool(false)
    accessor = \Accessor(none)
    item     : \Ast {primary}
  \end(unique)

  Schema = \unique()

  SchemaDef = \unique:
    root     : \Ast
    public   : \Optional(\Ast) {primary}:<syntax definitions, fullast>
    private  : \Optional(\Ast) {}:<syntax definitions, fullast>
    relations: \Optional(\Ast) {}:<syntax relations, fullast>
    backends : \Optional(\Ast) {}:<syntax definitions>
  \end(unique)

  SchemaExt = \unique:
    public   : \Optional(\Ast) {primary}:<syntax definitions, fullast>
    private  : \Optional(\Ast) {}:<syntax definitions, fullast>
    relations: \Optional(\Ast) {}:<syntax relations, fullast>
    backends : \Optional(\Ast) {}:<syntax definitions>
  \end(unique)

  backend = \keyword:
    vars    : \Optional(\Ast) {primary}:<syntax locations>
    funcs   : \Optional(\Ast) {}:<syntax definitions, fullast>
    body    : \Optional(\FrameRoot)
  \end(keyword)

  Output = \unique:
    name  : \Ast
    schema: \Optional(\Ast)
    body  : \Ast {primary}
  \end(unique)

  Concat = \prototype:
    inner: \Ast {primary}
  \end(prototype)

  Optional = \prototype:
    inner: \Ast {primary}
  \end(prototype)

  List = \prototype:
    Inner: \Ast {primary}
  :constructor:
    items: \List(\Inner) {varargs}
  \end(prototype)

  Sequence = \prototype:
    inner: \List(\Ast) {varargs}
    direct, auto: \Optional(\Ast)
  \end(prototype)

  HashMap = \prototype:
    key, value: \Ast
  :constructor:
    items: \HashMap(\Key, \Value) {varmap}
  \end(prototype)

  Record = \prototype:
    embed    : \List(\Ast) {varargs}
    abstract : \Optional(\Ast)
    fields   : \Optional(\Ast) {primary}:<syntax locations>
  \end(prototype)

  Intersection = \prototype:
    types: \List(\Ast) {varargs}
  \end(prototype)

  Textual = \prototype:
    cats: \List(\Ast) {varargs}
    include, exclude: \Optional(\Ast)
  :constructor:
    input: \Literal {primary}
  \end(prototype)

  library    = \keyword[
    options: \Optional(\Ast) {primary}:<syntax locations>
  ]

  standalone = \keyword[
    options: \Optional(\Ast) {primary}:<syntax locations>;
    params : \Optional(\Ast) {}:<syntax locations>;
    schema : \Optional(\Ast);
  ]

  fragment = \keyword[
    root   : \Ast;
    options: \Optional(\Ast) {primary}:<syntax locations>;
    params : \Optional(\Ast) {}:<syntax locations>;
  ]

  if = \keyword[
    condition: \Ast;
    then     : \Ast            {primary};
    else     : \Optional(\Ast);
  ]

  map = \keyword[
    input    : \Ast            {primary};
    func     : \Optional(\Ast);
    collector: \Optional(\Ast);
  ]

  for = \keyword[
    input    : \Ast;
    collector: \Optional(\Ast);
    body     : \FrameRoot      {primary};
  ]

  unroll = \keyword[
    input    : \Ast;
    collector: \Optional(\Ast);
    body     : \Ast            {primary}:<fullast>;
  ]

  match = \keyword[
    subject: \Ast;
    cases: \HashMap(\Type, \FrameRoot) {primary, varmap};
  ]

  matcher = \keyword[
    cases: \HashMap(\Type, \FrameRoot) {primary, varmap}
  ]

  # adds values of the same dimension. The result has that dimension, or is of
  # the expected Numeric type if that is based on the dimension. It is an error
  # if the dimensions of the operands differ. Literals without a suffix have
  # the dimension Number.
  add = \keyword[summands: \List(\Ast) {varargs}]

  # subtracts values of the same dimension, see `add`.
  sub = \keyword[minuend, subtrahend: \Ast]

  # multiplies values of possibly different dimensions. The result's dimension
  # is calculated from the relationships between the factors' dimensions.
  # `exp` and `rounding` are forwarded to `scale` of the result.
  mult = \keyword[
    factors      : \List(\Ast) {varargs};
    exp, rounding: \Optional(\Ast);
  ]

  # divides values of possibly different dimensions. The result's dimension is
  # calculated from the relationship between the operands' dimensions.
  # `exp` and `rounding` are forwarded to `scale` of the result.
  div = \keyword[
    numerator, denominator: \Ast;
    exp, rounding         : \Optional(\Ast);
  ]

  # compare values of the same dimension (including Numeric types), or, for
  # \eq and \neq, textual values. Literals without a suffix have the dimension
  # Number, literals are typed by the other operand if that is textual. The
  # result is a Bool.
  eq  = \keyword[left, right: \Ast]
  neq = \keyword[left, right: \Ast]
  lt  = \keyword[left, right: \Ast]
  gt  = \keyword[left, right: \Ast]
  lte = \keyword[left, right: \Ast]
  gte = \keyword[left, right: \Ast]

  # literal list: the inner type is the intersection of the items' types unless
  # the context expects a list.
  listOf = \keyword[items: \List(\Ast) {varargs}]
  # literal hashmap, given as alternating keys and values, see `listOf`.
  mapOf = \keyword[items: \List(\Ast) {varargs}]

  Bool = \Enum(false, true)
  Accessor = \Enum(none, getter, setter)
  RoundingPolicy = \Enum(
    floor, ceil, halfUp, halfDown, halfEven, zero, error
  )
  # the dimension of dimensionless numbers. It has no suffixes.
  Number = \Dimension()
  Integer = \Numeric(\Number, exp=0)
  Natural = \Numeric(\Number, min=0, exp=0)
  Positive = \Numeric(\Number, min=1, exp=0)
  # type of decimal exponents.
  Exp = \Numeric(\Number, min=-128, max=127, exp=0)
  UnicodeCategory = \Enum(
    Lu, Ll, Lt, Lm, Lo, Lut, LC, L, Mn, Mc, Me, Nd, Nl, No, M,
    Pc, Pd, Ps, Pe, Pi, Pf, Po, P, Sm, Sc, Sk, So, S, MPS,
    Zs, Zl, Zp, Cc, Cf, Co, Cn
  )
  Text = \Textual()
  Identifier = \Textual(cats = L, Nd, include = _)
  OutputName = \Textual(cats = L, Nd, include = \ /-_.!~*'\(\))

  block = \keyword[content: \Ast {primary}]
  verse = \keyword[content: \Ast {primary}:<verse>:>]

  # Returns a callable that can syntax highlight input of the given syntax.
  # The returned callable has the following signature:
  #   content: \Text            {primary}:<off>
  #   before : \Optional(\Text) {       }:<off>
  # `content` is the text to be highlighted, `before` can be additional text
  # that should be parsed before `content` to set up the correct syntax context.
  # the return type is inferred from the given renderers.
  highlighter = \keyword:
    # name of the syntax to highlight.
    syntax    : \Ast
    # Renderers for each of the items occurring in the syntax.
    # These are defined by the syntax. Each renderer may have a capture that
    # will contain the rendered content of the entity that should be rendered.
    # The type of this capture will be the inferred return type of the
    # whole highlighting function.
    renderers : \HashMap(\Literal, \Ast) {varmap}
  \end(keyword)
:private:
  FrameRoot   = \unique()
  Literal     = \unique()
  BlockHeader = \unique()
  Space       = \unique()
\end(declare)

# the symbols of the prototypes' instances are declared after all types exist,
# so that they can reference each other freely.

\protosyms(\Dimension):
  # the inverse dimension, whose values are the reciprocals of this
  # dimension's values. Number is its own inverse.
  Inverse = \builtinType(\Dimension)
  # enum of the suffixes of this dimension and its inverse.
  Suffix  = \builtinType(\Enum)

  add = \builtin(return=\This)[values: \List(\This) {varargs}]
  sub = \builtin(return=\This)[minuend, subtrahend: \This]
  # multiplies the base value with each of the factors. If `exp` is given, or
  # the result is of a decimal Numeric type, the result is rounded via
  # `rounding` (default: the Numeric type's rounding, else halfEven). The
  # result keeps the unit of `base` if it has the result's dimension.
  scale = \builtin(return=\This)[
    base    : \This;
    factors : \List(\Number) {varargs};
    exp     : \Optional(\Exp);
    rounding: \Optional(\RoundingPolicy);
  ]
  # the reciprocal of the value. Keeps the value's unit, which will then be in
  # the denominator.
  invert = \builtin(return=\Inverse)[value: \This]
  lt = \builtin(return=\Bool)[left, right: \This]
  gt = \builtin(return=\Bool)[left, right: \This]
  lte = \builtin(return=\Bool)[left, right: \This]
  gte = \builtin(return=\Bool)[left, right: \This]
  eq = \builtin(return=\Bool)[left, right: \This]
  neq = \builtin(return=\Bool)[left, right: \This]
  # the value in units of factor 1 as Number. If `exp` is given, the value is
  # rounded to it. If `forceDecimals` is true, the result has exactly that
  # exponent; else, the largest exponent possible without losing precision.
  value = \builtin(return=\Number)[
    value          : \This;
    exp            : \Optional(\Exp);
    rounding       = \RoundingPolicy(halfEven);
    forceDecimals  = \Bool(false);
  ]
  # renders the value with the given suffix, or with the value's current
  # unit. `exp` and `rounding` work like for `value`. If `forceDecimals` is
  # false, trailing zeros after the decimal point are removed.
  fmt = \builtin(return=\Text)[
    value          : \This;
    suffix         : \Optional(\Suffix);
    exp            : \Optional(\Exp);
    rounding       = \RoundingPolicy(halfEven);
    forceDecimals  = \Bool(false);
  ]
\end(protosyms)

# \Base is the dimension of the Numeric type. The functions take values of
# that dimension so that a Numeric type's constraints are only checked on the
# result.
\protosyms(\Numeric):
  add = \builtin(return=\This)[values: \List(\Base) {varargs}]
  sub = \builtin(return=\This)[minuend, subtrahend: \Base]
  # see \Dimension::scale.
  scale = \builtin(return=\This)[
    base    : \This;
    factors : \List(\Number) {varargs};
    exp     : \Optional(\Exp);
    rounding: \Optional(\RoundingPolicy);
  ]
  lt = \builtin(return=\Bool)[left, right: \Base]
  gt = \builtin(return=\Bool)[left, right: \Base]
  lte = \builtin(return=\Bool)[left, right: \Base]
  gte = \builtin(return=\Bool)[left, right: \Base]
  eq = \builtin(return=\Bool)[left, right: \Base]
  neq = \builtin(return=\Bool)[left, right: \Base]
  # the value in units of factor 1 as Number. If `exp` is given, the value is
  # rounded to it. If `forceDecimals` is true, the result has exactly that
  # exponent; else, the largest exponent possible without losing precision.
  value = \builtin(return=\Number)[
    value          : \This;
    exp            : \Optional(\Exp);
    rounding       = \RoundingPolicy(halfEven);
    forceDecimals  = \Bool(false);
  ]
  # renders the value with the given suffix, or with the value's current
  # unit. `exp` and `rounding` work like for `value`. If `forceDecimals` is
  # false, trailing zeros after the decimal point are removed.
  fmt = \builtin(return=\Text)[
    value          : \This;
    suffix         : \Optional(\Suffix);
    exp            : \Optional(\Exp);
    rounding       = \RoundingPolicy(halfEven);
    forceDecimals  = \Bool(false);
  ]
\end(protosyms)

\protosyms(\Concat):
  len = \builtin(return=\Natural)[this: \This]
  item {getter} = \builtin(return=\Inner)[this : \This; index: \Positive]
  set {setter} = \builtin(return=\Void)[
    this : \This {mut};
    index: \Positive;
    value: \Inner;
  ]
\end(protosyms)

\protosyms(\List):
  len           = \builtin(return=\Natural)[this: \This]
  item {getter} = \builtin(return=\Inner)[this : \This; index: \Positive]
  set  {setter} = \builtin(return=\Void)[
    this : \This {mut};
    index: \Positive;
    value: \Inner;
  ]
\end(protosyms)

\protosyms(\Sequence):
  item {getter} = \builtin(return=\Inner)[this : \This; index: \Positive]
  set {setter} = \builtin(return=\Void)[
    this: \This {mut}; index: \Positive; value: \Inner
  ]
\end(protosyms)

\protosyms(\HashMap):
  item {getter} = \builtin(return=\Value)[this: \This; key: \Key]
  set  {setter} = \builtin(return=\Void)[
    this: \This {mut};
    key : \Key;
    value: \Value;
  ]
\end(protosyms)

\protosyms(\Textual):
  len   = \builtin(return=\Natural)[self: \This]
  eq    = \builtin(return=\Bool)[self, other: \This]
  neq   = \builtin(return=\Bool)[self, other: \This]
  slice = \builtin(return=\This)[self: \This; start, end: \Optional(\Positive)]
  # replaces every occurrence of an item in `old` with the item at the same
  # position in `new`. `old` is ordered by precedence, meaning that later
  # items are only checked after earlier items failed to match. the value
  # on which this is called is processed left-to-right. replacements will
  # not be done on the result of other replacements.
  replace = \builtin(return=\This)[
    self: \This;
    # these two lists must have the same size, and `old` must not contain
    # empty values.
    old, new: \List(\This) {varargs};
  ]
\end(protosyms)

\library()

\declare(\SchemaDef):
  use = \keyword[
    base      : \SchemaDef;
    backend   : \Optional(\Identifier);
    extensions: \List(\SchemaExt)      {varargs};
  ]
\end(declare)

\declare(\Location):
  name = \builtin(return=\Identifier)[this: \Location]
  type = \builtin(return=\Type)[this: \Location]
\end(declare)
