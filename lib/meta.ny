\verse:>

library()

declare {
  params = keyword [
    callable: Ast;
    exclude : List(Ast), {varargs}
  ]

  access = keyword [subject, name: \Ast]

  # Returns the type of the given expression, as a value of type `Type`. The
  # expression is not evaluated.
  typeOf = keyword [expr: \Ast]
}
