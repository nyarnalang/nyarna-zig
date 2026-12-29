const std = @import("std");

const model = @import("../model/lexing.zig");

pub const LexerError = enum {
  UnknownConfigDirective, MissingClosingParenthesis, InvalidUtf8Encoding,
  IllegalCodePoint, IllegalOpeningParenthesis,
  IllegalBlockArgumentsInInlineSyntax,
  IllegalUnclosedBlockArgumentsInInlineSyntax,
  IllegalCommandChar, MixedIndentation, IllegalIndentation,
  InsufficientIndentation,
  IllegalContentAtHeader, IllegalCharacters, InvalidEndCommand,
  InvalidLocator, IllegalNameSep, AssignmentWithoutExpression,
  MissingId, IllegalContentAfterId, IllegalContentInBlockName, MissingColon,
  // errors of the verse lexer and parser
  VerseUnexpectedToken, VerseEmptyGroup, VerseCommaInGroup,
  VerseDotAfterNumber, VerseUnterminatedString, VerseInvalidEscape,
  VerseMissingSuffix, VerseIllegalNsChar, VerseDivisionBySuffixedLiteral,
  VerseMixedCollection, VerseUnclosedBracket, VerseNonAssociative,
  VerseKeywordAsName, VerseSwallowInHeader,
  VerseNotImplemented, VerseUnclosedBlock, VerseExpectedBlock,
};

/// Warnings are advisory: they do not count as errors and can be silenced by
/// the block header item `warn silent`.
pub const Warning = enum {
  /// an unescaped newline that is a concatenation operator in verse syntax,
  /// in front of a line that is indented more than the line before and starts
  /// with a structure that would continue that line if the newline was escaped.
  SuspiciousNewlineConcatenation,
  /// a record that embeds records with `{sortable}` parameters cannot inherit
  /// the flags, since they would conflict with each other or with the primary
  /// parameter.
  SortableNotInherited,
};

pub const GenericParserError = enum {
  MissingBlockNameEnd, NonLocationFlag,
  UnboundEnumLiteral, ExpectedEnumLiteral, MutArgumentNotAPlace, AccessorOutsideType, AccessorNotAFunction, AccessorMissingParameters,
  AccessorMissingThisMutability, AccessorForbiddenMutability,
  AccessorParametersMismatch,
  InvariantParameterCount, InvariantWrongReturnType,
  SortableWithBlockHeader, SorterIndicatorNotAllowed, SorterScalarContent,
  NoSortableParameters, SorterStatementInStaticCall, SortableMutParameter,
  FlagsInBraces, WhenCaptureOnBool, GenericNeedsInput, GenericNeverUsed, AnnotationNotACall, AnnotationOnDefinition, AnnotationNotARecord,
  DuplicateAnnotation, AnnotateInheritedParameter, AnnotateKeyNotText,
  AnnotateValueNotRecords, AnnotateNoParameters,
  NonDefinitionFlag, BlockHeaderNotAllowedForDefinition, MissingSymbolName,
  MissingSymbolType, MissingSymbolEntity, PrefixedSymbolMustBeCalled,
  AstNodeInNonKeyword, CannotResolveImmediately, InvalidLvalue,
  TooManyArguments, UnexpectedPrimaryBlock, InvalidPositionalArgument,
  BlockNeedsConfig, InvalidNamedArg, NotAType,
  FailedToCalculateReturnType, FieldAccessWithoutInstance,
  CannotResolveLocator, ErrorInHighlighter,
  MissingInitialValue, IllegalNumericInterval, EntityCannotBeNamed,
  SurplusFlags, TypeInMagic, NyFuncInMagic, BuiltinMustBeNamed, NoBlockToEnd,
  ConstructorUnavailable, NoBuiltinProvider, IllegalContentInProtosyms,
  BuiltinTypeOutsideProtosyms, RoundingWithoutExp,
  BlockNameAtTopLevel, KeywordMustBeCalled, NotAllowedForOption,
  CannotCallLibraryImport, UnexpectedBlockNameExpr, NotABackend, EmptyBackend,
  BackendOutsideSchemaDef, InvalidCollector, UnexpectedCaptureVars,
  MergeNotAllowedHere, CannotMergeThisDefinitionKind,  MultipleBlockConfigs,
  MissingBlockName, InvalidRelationOperand, RelationOnNumber,
  NothingToOverride,
  MultWithoutFactors, AddWithoutSummands, NoInlineLocationsParameter,
  /// the lexer returned a token that cannot be part of a special syntax, e.g.
  /// the text that follows a block start in an argument list (which has been
  /// reported as error) while the content of inline locations is read. The
  /// token is skipped.
  UnexpectedTokenInSpecialSyntax,
  /// an expression that is evaluated while the module is loaded, e.g. the type
  /// of a variable or the argument of a keyword, reads a variable. Variables
  /// have no value then.
  VariableInStaticContext,
  /// `\var` has been used in a place where no variables can be established,
  /// because the frame it is in does not establish them.
  VariablesNotEstablished,
  /// the expansion of a macro contains a call of the macro with the same
  /// arguments, and the macro does not generate a record: the result of the
  /// call would depend on itself.
  RecursiveMacroCall,
  /// macro expansions are nested too deeply, probably because the macro calls
  /// itself with ever changing arguments.
  MacroExpansionTooDeep,
  /// the field types of a record in a \declare could not be resolved, and no
  /// error explaining why has been logged.
  RecordFieldsUnresolvable,
  /// a definition calls a macro that is defined in the same \declare and
  /// depends on the definition, because the names in its template lead back to
  /// it. The macro cannot be expanded before the types in the cycle exist,
  /// and they cannot exist before it has been expanded.
  MacroCallInDependencyCycle,
  /// a ',' in the default value of a location. Locations are separated by
  /// ';', and a comma that is part of the value must be escaped.
  UnescapedCommaInDefaultValue,
};

pub const WrongItemError = enum {
  pub const ItemDescr = union(enum) {
    token: model.Token,
    character: u21,
    node,

    pub fn format(
      self  : ItemDescr,
      writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
      switch (self) {
        .token     => |t| try writer.writeAll(@tagName(t)),
        .character => |c| {
          try writer.writeByte('\'');
          try writer.printUnicodeCodepoint(c);
          try writer.writeByte('\'');
        },
        .node => try writer.writeAll("<node>"),
      }
    }

    /// formats a list of items in braces.
    pub fn formatAll(
      data  : []const ItemDescr,
      writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
      for (data, 0..) |cur, index| {
        try if (index == 0) writer.writeByte('{')
        else writer.writeAll(", ");
        try cur.format(writer);
      }
      try writer.writeByte('}');
    }

    /// like formatAll, but a single item is formatted without braces.
    pub fn formatAllCollapsed(
      data  : []const ItemDescr,
      writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
      if (data.len == 1) try data[0].format(writer)
      else try formatAll(data, writer);
    }

    pub fn formatter(self: ItemDescr) std.fmt.Alt(ItemDescr, format) {
      return .{.data = self};
    }

    pub fn formatterAll(
      data: []const ItemDescr,
    ) std.fmt.Alt([]const ItemDescr, formatAll) {
      return .{.data = data};
    }

    pub fn formatterAllCollapsed(
      data: []const ItemDescr,
    ) std.fmt.Alt([]const ItemDescr, formatAllCollapsed) {
      return .{.data = data};
    }
  };

  ExpectedXGotY, MissingToken, PrematureToken, IllegalItem,
};

pub const ScalarError = enum {
  UnknownFlag, UnknownSyntax, UnknownParameter, UnknownSymbol,
  UnknownResolver, UnknownUnique, UnknownBuiltin,
  UnknownMemberType, DoesntHaveConstructor, InvalidNumber, NumberTooLarge,
  FactorMustBePositive, InvalidFactor, InvalidSuffix, InvalidExponent,
  UnknownBackend, CircularImport, NoDimensionForSuffix,
  UnknownMergeTarget, UnknownSyntaxToken, MissingTokenHandler,
};

pub const WrongIdError = enum {
  WrongCallId, SkippingCallId,
};

pub const PreviousOccurenceError = enum {
  IsNotANamespaceCharacter, AlreadyANamespaceCharacter, DuplicateFlag,
  DuplicateBlockHeader, IncompatibleFlag, DuplicateAutoSwallow,
  DuplicateParameterArgument, MissingParameterArgument, DuplicateSymbolName,
  MissingEndCommand, CannotAssignToConst, DuplicateEnumValue,
  MultipleModuleKinds, DuplicateMappingKey, DuplicateSuffix,
  DuplicateMatchType, SortableOverlap, SorterExplicitArgument,
  MergeSubjectsIncompatible, DuplicateProtosyms, RelationshipConflict,
  OverrideInSameBlock, OverriddenLivesShorter, OutlivesHidingRelationship,
  ExportedRelationshipConflict,
  RelationHidden, DuplicateMutParam, DuplicateAccessor,
};

pub const PositionChainError = enum {
  /// emitted when types in \declare reference each other in a chain that
  /// cannot be made into a set of types.
  CircularType,
  /// emitted when a literal's suffix is used by multiple dimensions in scope.
  /// gives the positions of all of them.
  AmbiguousSuffix,
};

pub const TypeError = enum {
   /// gives two types: first actual, then expected type.
   ExpectedExprOfTypeXGotY,
   /// gives two types: the `input` of a `\matcher` that has no `generic`
   /// branch, then the intersection of its branch types, which it must equal.
   MatcherInputMismatch,
   /// gives two scalar types: first actual, then expected type.
   ScalarTypesMismatch,
   /// gives two types: first the current, then the previous type.
   IncompatibleTypes,
   /// gives one type.
   InvalidInnerConcatType,
   /// gives one type.
   InvalidInnerOptionalType,
   /// gives one type.
   InvalidInnerIntersectionType,
   /// gives one type.
   InvalidInnerListType,
   /// gives one type.
   InvalidInnerSequenceType,
   /// gives one type: the type of a parameter that receives the content of a
   /// sorter block but isn't a Record, an Intersection, or a Concat or
   /// Optional of one.
   NotSortableType,
   /// gives one type: the type of an expression in a sorter block that no
   /// parameter can receive.
   SorterNoParameter,
   /// gives one type: the type of an expression in a sorter block whose
   /// parameter does not take optional values or concatenations.
   SorterNeedsCollection,
   /// gives one type.
   InvalidDirectSequenceType,
   /// gives one type
   AutoTypeNeedsPrimary,
   /// gives two types
   AutoTypeParamNotOptional,
   /// gives two types: first the auto type, then the direct type.
   AutoTypeWithDirectType,
   /// gives one type.
   InvalidMappingKeyType,
   /// gives two types: first the one currently given, then the previous one.
   NonEmptyAfterNonSequentiable,
   /// gives one type.
   InvalidDefinitionValue,
   /// gives one type.
   InvalidIfCondType,
   /// gives one type.
   VarmapRequiresMap,
   /// gives one type.
   VarargsRequiresList,
   /// gives one type.
   MutRequiresMutable,
   /// gives two types: first the one currently given, then the expected one.
   MutArgumentTypeMismatch,
   /// gives two types: first the one currently given, then the previous one.
   TypesNotDisjoint,
   /// gives two types: first the one currently given, then the previous one.
   MultipleScalarTypes,
   /// gives one type.
   InvalidMatchType,
   /// gives one type: a match branch that can never be selected since the
   /// subject has no value of that type.
   UnreachableMatchBranch,
   /// gives one type: a type the subject may have that no match branch accepts.
   UncoveredMatchType,
   /// gives one type.
   NotCallable,
   /// gives one type.
   UnfitForMapFunction,
   /// gives one type.
   NotIterable,
   /// gives one type.
   InvalidEmbed,
   /// gives one type.
   HasNoParameters,
   /// gives one type: the type of the condition of a `\when`, which is neither
   /// `Bool` nor can be the inner type of an optional.
   WhenConditionType,
   /// gives one type: the type whose name has been requested.
   TypeHasNoName,
   /// gives one type: the type of the subject of a `\match` with a `generic`
   /// template, which is not a record, textual, or an intersection of those.
   GenericSubjectType,
   /// gives one type.
   NotADimension,
   /// gives two types: the dimensions for which no relation exists.
   NoRelation,
   /// gives two types: first the type of the first parameter of an accessor,
   /// then the type it must have (the type whose namespace the accessor is
   /// defined in), at the position of the accessor.
   AccessorWrongThisType,
   /// gives two types: first the type of the value parameter of a setter, then
   /// the type that the getter returns, at the getter's position.
   AccessorValueTypeMismatch,
   /// gives one type: a dimension that occurs on both sides of a relation of a
   /// relationship.
   DimensionOnBothSides,
   /// gives one type: a dimension whose inverse is defined as the product of
   /// the dimension with itself (`T::Inverse = T * T`).
   InverseIsSquare,
   /// gives one type: the type of an expression that is called but has a type
   /// that cannot be called. (Keywords and macros are callable.)
   CantBeCalled,
   /// gives one type: a type whose values are indexed, but which has no
   /// `{getter}`.
   NoGetter,
   /// gives one type: a type whose indexed element is assigned (or passed as
   /// `{mut}` argument), but which has no `{setter}`.
   NoSetter,
   /// gives two types: the dimension of the first operand of \add or \sub,
   /// and the first dimension of another operand that differs from it.
   DimensionMismatch,
};

pub const ConstructionError = enum {
  NotInEnum, OutOfRange, TooManyDecimalsForType, CharacterNotAllowed,
  MissingSuffix, UnknownSuffix, SuffixIsInverse,
};

pub const RuntimeError = enum {
  IndexError, NodePrematurelyProcessed, MismatchedListLengths, InvalidEmptyArg,
  RoundingNecessary, DivisionByZero, InvariantViolated, InternalError,
};

pub const SystemNyError = enum {
  MissingType, MissingPrototype, MissingKeyword, MissingBuiltin,
  ShouldBeType, ShouldBePrototype, ShouldBeKeyword, ShouldBeBuiltin,
  WrongType, UnknownSystemSymbol, MissingConstructor, WrongNumberOfEnumValues,
  CannotFindSystemNy, UnknownPredefinedSymbol, InvalidPredefineArg,
  ImplSignatureMismatch,
};

pub const FileError = enum {
  FailedToOpen, NotAFile, FailedToRead,
};
