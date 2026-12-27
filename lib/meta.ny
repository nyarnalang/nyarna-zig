\verse:>

library()

declare {
  params = keyword [
    callable: Ast;
    include : List(Ast), {varargs};
    exclude : List(Ast), {varargs}
  ]

  # statically adds annotations to parameters of a callable: the argument names
  # are parameter names, the values records or lists of records.
  annotate = keyword[callable: Ast; annotations: HashMap(Ast, Ast), {varmap}]

  # statically returns the annotation of the given record type on the given
  # parameter, as `Optional(type)`.
  annotation = keyword[subject, name, type: Ast]

  access = keyword [subject, name: \Ast]

  # Returns the type of the given expression, as a value of type `Type`. The
  # expression is not evaluated.
  typeOf = keyword [expr: \Ast]
}
