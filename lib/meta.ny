\verse:>

library()

declare {
  params = keyword [
    callable: Ast;
    exclude : List(Ast), {varargs}
  ]

  access = keyword [subject, name: \Ast]
}
