const std   = @import("std");
const ids   = @import("errors/ids.zig");
const model = @import("model.zig");

pub const Warning                = ids.Warning;
pub const LexerError             = ids.LexerError;
pub const GenericParserError     = ids.GenericParserError;
pub const WrongItemError         = ids.WrongItemError;
pub const ScalarError            = ids.ScalarError;
pub const WrongIdError           = ids.WrongIdError;
pub const PreviousOccurenceError = ids.PreviousOccurenceError;
pub const PositionChainError     = ids.PositionChainError;
pub const TypeError              = ids.TypeError;
pub const ConstructionError      = ids.ConstructionError;
pub const RuntimeError           = ids.RuntimeError;
pub const SystemNyError          = ids.SystemNyError;
pub const FileError              = ids.FileError;

pub const Reporter = @import("errors/Reporter.zig");
pub const Trace    = @import("errors/Trace.zig");
pub const Handler  = @import("errors/Handler.zig");

const Style = enum(u8) {
  reset      = 0,
  bold       = 1,
  underline  = 4,
  fg_black   = 30,
  fg_red     = 31,
  fg_green   = 32,
  fg_yellow  = 33,
  fg_blue    = 34,
  fg_magenta = 35,
  fg_cyan    = 36,
  fg_white   = 37,
};

pub fn Terminal(comptime Writer: type, comptime do_style: bool) type {
  return struct {
    reporter: Reporter,
    writer  : Writer,

    pub fn init(writer: Writer) @This() {
      return .{
        .reporter = .{
          .warningFn           = warning,
          .lexerErrorFn        = lexerError,
          .parserErrorFn       = parserError,
          .previousOccurenceFn = previousOccurence,
          .posChainFn          = posChain,
          .wrongItemErrorFn    = wrongItemError,
          .scalarErrorFn       = scalarError,
          .wrongIdErrorFn      = wrongIdError,
          .typeErrorFn         = typeError,
          .constructionErrorFn = constructionError,
          .runtimeErrorFn      = runtimeError,
          .systemNyErrorFn     = systemNyError,
          .fileErrorFn         = fileError,
          .traceFn             = trace,
        },
        .writer = writer,
      };
    }

    fn style(
               self  : *@This(),
               styles: anytype,
      comptime fmt   : []const u8,
               args  : anytype,
    ) void {
      if (do_style) {
        inline for (styles) |s| {
          self.writer.print("\x1b[{}m", .{@intFromEnum(@as(Style, s))})
            catch unreachable;
        }
      }
      self.writer.print(fmt, args) catch unreachable;
      if (do_style) self.writer.writeAll("\x1b[m") catch unreachable;
    }

    fn renderError(
               self: *@This(),
      comptime fmt : []const u8,
               args: anytype,
    ) void {
      self.style(.{.bold, .fg_red}, "[error] ", .{});
      self.style(.{.bold}, fmt, args);
      self.writer.writeByte('\n') catch unreachable;
    }

    fn renderInfo(
               self: *@This(),
      comptime fmt : []const u8,
               args: anytype,
    ) void {
      self.style(.{.bold, .fg_white}, "[info] ", .{});
      self.style(.{.bold}, fmt, args);
      self.writer.writeByte('\n') catch unreachable;
    }

    fn renderWarning(
               self: *@This(),
      comptime fmt : []const u8,
               args: anytype,
    ) void {
      self.style(.{.bold, .fg_yellow}, "[warning] ", .{});
      self.style(.{.bold}, fmt, args);
      self.writer.writeByte('\n') catch unreachable;
    }

    fn renderTraceEntry(self: *@This(), entry: *const Trace) void {
      var buf: [512]u8 = undefined;
      var w = std.Io.Writer.fixed(&buf);
      // a call that is too long is cut off.
      entry.writeCall(&w) catch {};
      const phrase = switch (entry.kind) {
        .call        => "in call of",
        .macro_call  => "in expansion of",
        .unroll      => "in",
      };
      self.style(.{.bold}, "  {f}", .{entry.pos.startFormatter()});
      self.writer.print(" {s} {s}\n", .{phrase, w.buffered()})
        catch unreachable;
    }

    /// shows the calls that led to the error, innermost first. Long chains,
    /// e.g. from recursion, are shortened in the middle.
    fn trace(reporter: *Reporter, innermost: *const Trace) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      var iter = Trace.Iterator.init(innermost);
      while (iter.next()) |item| switch (item) {
        .entry   => |entry| self.renderTraceEntry(entry),
        .skipped => |count| self.writer.print(
          "  … {} more calls …\n", .{count}) catch unreachable,
      };
    }

    fn warning(
      reporter: *Reporter,
      id      : ids.Warning,
      pos     : model.Position,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      switch (id) {
        .SuspiciousNewlineConcatenation => self.renderWarning(
          "this line is concatenated to the previous one; escape the newline " ++
          "or use `&` if it is meant to continue it", .{}),
        .SortableNotInherited => self.renderWarning(
          "the `{{sortable}}` parameters of the embedded records are not " ++
          "inherited, since they conflict with each other or with the " ++
          "primary parameter", .{}),
      }
    }

    fn lexerError(
      reporter: *Reporter,
      id      : ids.LexerError,
      pos     : model.Position,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      if (lexerMessage(id)) |msg| self.renderError("{s}", .{msg})
      else self.renderError("(lex) {s}", .{@tagName(id)});
    }

    /// the message for the given error, null for errors that don't have one
    /// (yet). They are rendered as their id.
    fn lexerMessage(id: ids.LexerError) ?[]const u8 {
      return switch (id) {
        .UnknownConfigDirective =>
          "unknown item in block header",
        .MissingClosingParenthesis =>
          "missing closing parenthesis or bracket",
        .InvalidUtf8Encoding =>
          "source is not valid UTF-8",
        .IllegalCodePoint =>
          "this character is not allowed in Nyarna source",
        .IllegalOpeningParenthesis =>
          "'(' is not allowed here, except at the start of a call's arguments",
        .IllegalBlockArgumentsInInlineSyntax =>
          "block arguments are not allowed inside of an argument list or " ++
          "inline locations; they are ignored up to the end command that " ++
          "closes them",
        .IllegalUnclosedBlockArgumentsInInlineSyntax =>
          "block arguments are not allowed inside of an argument list or " ++
          "inline locations; they are ignored up to here, where the " ++
          "surrounding syntax continues",
        .IllegalCommandChar =>
          "illegal command character",
        .MixedIndentation =>
          "this line's indentation mixes tabs and spaces",
        .IllegalIndentation =>
          "this line is indented with other characters than the block's " ++
          "first line",
        .InsufficientIndentation =>
          "this line is indented less than the first line of its block",
        .IllegalContentAtHeader =>
          "no content is allowed behind a block start in the same line",
        .IllegalCharacters =>
          "these characters are not allowed here",
        .InvalidEndCommand =>
          "invalid end command; it must look like `\\end(id)` and may only " ++
          "end a block",
        .IllegalNameSep =>
          "unexpected '=': the name of an argument must stand at its start",
        .AssignmentWithoutExpression =>
          "this assignment has no value",
        .MissingId =>
          "missing id behind '='",
        .IllegalContentAfterId =>
          "unexpected content behind the id of the call",
        .IllegalContentInBlockName =>
          "this is not a valid block name",
        .MissingColon =>
          "missing ':' behind the arguments of a block name",
        .InvalidLocator =>
          "this is not a valid locator",
        .VerseUnexpectedToken =>
          "unexpected token in verse content",
        .VerseEmptyGroup =>
          "empty parentheses",
        .VerseCommaInGroup =>
          "',' not allowed in a group",
        .VerseDotAfterNumber =>
          "'.' behind a number must be followed by a digit",
        .VerseUnterminatedString =>
          "unclosed string literal",
        .VerseInvalidEscape =>
          "invalid string escape sequence",
        .VerseMissingSuffix =>
          "'//' must be followed by a suffix or suffixed number",
        .VerseIllegalNsChar =>
          "missing identifier or line break after command character",
        .VerseDivisionBySuffixedLiteral =>
          "ambiguous: to divide by a suffixed number, write `x // y s`",
        .VerseMixedCollection =>
          "a list or map cannot mix items with and without values",
        .VerseUnclosedBracket =>
          "unclosed bracket or parenthesis",
        .VerseNonAssociative =>
          "this operator cannot be chained; use parentheses",
        .VerseKeywordAsName =>
          "this keyword cannot be used as name",
        .VerseSwallowInHeader =>
          "verse blocks don't support swallowing",
        .VerseNotImplemented =>
          "this is not supported in verse yet",
        .VerseUnclosedBlock =>
          "missing '}' for this block",
        .VerseExpectedBlock =>
          "a block is expected here",
      };
    }

    fn parserError(
      reporter: *Reporter,
      id      : ids.GenericParserError,
      pos     : model.Position,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      switch (id) {
        .UnexpectedTokenInSpecialSyntax => self.renderError(
          "unexpected content; this is a follow-up of a previous error", .{}),
        .VariableInStaticContext => self.renderError(
          "variables cannot be accessed in a static context", .{}),
        .RecursiveMacroCall => self.renderError(
          "this call of a macro expands to itself: the macro can only " ++
          "refer to itself with the same arguments if it generates a " ++
          "record", .{}),
        .MacroExpansionTooDeep => self.renderError(
          "macro expansions are nested too deeply", .{}),
        .VariablesNotEstablished => self.renderError(
          "variables cannot be declared here", .{}),
        .KeywordMustBeCalled => self.renderError(
          "a keyword cannot be used as a value, it must be called", .{}),
        .MacroCallInDependencyCycle => self.renderError(
          "this call of a macro is part of a dependency cycle: the names in " ++
          "the macro's template lead back to this definition", .{}),
        .RecordFieldsUnresolvable => self.renderError(
          "the fields of this record cannot be resolved", .{}),
        .UnescapedCommaInDefaultValue => self.renderError("{s}", .{
          "',' in a default value must be escaped"
        }),
        .MissingBlockNameEnd => self.renderError("{s}", .{
          "missing ':' at the end of the block name"
        }),
        .NonLocationFlag => self.renderError("{s}", .{
          "this flag is not supported on a location"
        }),
        .UnboundEnumLiteral => self.renderError("{s}", .{
          "enum literal not inside a context that takes an enum"
        }),
        .ExpectedEnumLiteral => self.renderError("{s}", .{
          "text should be enum literal"
        }),
        .MutArgumentNotAPlace => self.renderError("{s}", .{
          "argument for `{mut}` parameter must reference a variable, field," ++
          " or indexed element"
        }),
        .AccessorOutsideType => self.renderError("{s}", .{
          "flag can only be used for definitions in the namespace of a type"
        }),
        .AccessorNotAFunction => self.renderError("{s}", .{
          "entity flagged with this must be a function"
        }),
        .AccessorMissingParameters => self.renderError("{s}", .{
          "not enough parameters in function for this flag"
        }),
        .AccessorMissingThisMutability => self.renderError("{s}", .{
          "the instance parameter of a `{setter}` must be `{mut}`"
        }),
        .AccessorForbiddenMutability => self.renderError("{s}", .{
          "this parameter may not be `{mut}` for this accessor function"
        }),
        .AccessorParametersMismatch => self.renderError("{s}", .{
          "getter/setter: parameter types excluding setter's value don't match"
        }),
        .InvariantParameterCount => self.renderError("{s}", .{
          "`{invariant}` function must have exactly one parameter"
        }),
        .InvariantWrongReturnType => self.renderError("{s}", .{
          "`{invariant}` must return `Optional(Text)`: void if the value is " ++
          "valid, else a text that describes the violation"
        }),
        .SortableWithBlockHeader => self.renderError("{s}", .{
          "a parameter that can receive the content of a sorter block cannot " ++
          "have a block header or auto-swallow"
        }),
        .SorterIndicatorNotAllowed => self.renderError("{s}", .{
          "`:~` is only allowed behind a `{primary}` or `{implicit}` flag"
        }),
        .SorterScalarContent => self.renderError("{s}", .{
          "a sorter block cannot have text as content (use `\\block` to give a " ++
          "text as expression)"
        }),
        .NoSortableParameters => self.renderError("{s}", .{
          "the callee has no parameter that a sorter block can assign to"
        }),
        .SortableMutParameter => self.renderError("{s}", .{
          "a parameter that can receive the content of a sorter block cannot " ++
          "be `{mut}`"
        }),
        .SorterStatementInStaticCall => self.renderError("{s}", .{
          "a sorter block of a keyword or macro call cannot contain " ++
          "statements, since its arguments are evaluated when the module " ++
          "is loaded"
        }),
        .FlagsInBraces => self.renderError("{s}", .{
          "flags are given in brackets, behind a comma: `, [primary]`"
        }),
        .GenericNeedsInput => self.renderError("{s}", .{
          "a matcher with a `generic` branch needs an `input` type"
        }),
        .GenericNeverUsed => self.renderError("{s}", .{
          "no type of the `input` is left for the `generic` branch, since " ++
          "the other branches accept all of them"
        }),
        .WhenCaptureOnBool => self.renderError("{s}", .{
          "the `then` branch of a `when` with a `Bool` condition cannot have " ++
          "a capture variable"
        }),
        .AnnotationNotACall => self.renderError("{s}", .{
          "an annotation must be a call of a record type"
        }),
        .AnnotationOnDefinition => self.renderError("{s}", .{
          "annotations are only allowed on locations, not on definitions"
        }),
        .AnnotationNotARecord => self.renderError("{s}", .{
          "an annotation must be a record value (or a list or " ++
          "concatenation of record values)"
        }),
        .DuplicateAnnotation => self.renderError("{s}", .{
          "a location can have at most one annotation of each record type " ++
          "per annotation list"
        }),
        .AnnotateInheritedParameter => self.renderError("{s}", .{
          "a parameter that has been inherited from an embedded record cannot " ++
          "be annotated via the embedding record; annotate the embedded " ++
          "record instead"
        }),
        .AnnotateKeyNotText => self.renderError("{s}", .{
          "the keys of `annotate` must be the names of parameters"
        }),
        .AnnotateValueNotRecords => self.renderError("{s}", .{
          "the value of an annotation must be a record value (or a list or " ++
          "concatenation of record values)"
        }),
        .AnnotateNoParameters => self.renderError("{s}", .{
          "the subject of `annotate` is not a callable with parameters, or " ++
          "has no parameter of this name"
        }),
        .NonDefinitionFlag => self.renderError("{s}", .{
          "this flag cannot be used on a definition"
        }),
        .BlockHeaderNotAllowedForDefinition => self.renderError("{s}", .{
          "a definition cannot have a block header"
        }),
        .MissingSymbolName => self.renderError("{s}", .{
          "missing symbol name"
        }),
        .MissingSymbolType => self.renderError("{s}", .{
          "missing type or default value in location"
        }),
        .MissingSymbolEntity => self.renderError("{s}", .{
          "missing entity in definition"
        }),
        .PrefixedSymbolMustBeCalled => self.renderError("{s}", .{
          "function bound via prefix notation must be called"
        }),
        .AstNodeInNonKeyword => self.renderError("{s}", .{
          "`Ast` can only be used as parameter type on keywords and macros"
        }),
        .CannotResolveImmediately => self.renderError("{s}", .{
          "name cannot be resolved immediately"
        }),
        .InvalidLvalue => self.renderError("{s}", .{
          "cannot assign to this expression"
        }),
        .TooManyArguments => self.renderError("{s}", .{
          "too many arguments"
        }),
        .UnexpectedPrimaryBlock => self.renderError("{s}", .{
          "callee has no parameter that takes a primary block"
        }),
        .InvalidPositionalArgument => self.renderError("{s}", .{
          "positional arguments must come before named arguments and the " ++
          "primary block"
        }),
        .BlockNeedsConfig => self.renderError("{s}", .{
          "this block argument needs an explicit block header: its " ++
          "parameter has a default configuration that does not apply here"
        }),
        .InvalidNamedArg => self.renderError("{s}", .{
          "named arguments are not allowed here"
        }),
        .NotAType => self.renderError("{s}", .{
          "this is not a type"
        }),
        .FailedToCalculateReturnType => self.renderError("{s}", .{
          "cannot infer this function's return type"
        }),
        .FieldAccessWithoutInstance => self.renderError("{s}", .{
          "a field can only be accessed on a value, not on a type"
        }),
        .CannotResolveLocator => self.renderError("{s}", .{
          "could not resolve this locator"
        }),
        .ErrorInHighlighter => self.renderError("{s}", .{
          "error in syntax highlighter's input"
        }),
        .MissingInitialValue => self.renderError("{s}", .{
          "variable requires initial value since its type has no default value"
        }),
        .IllegalNumericInterval => self.renderError("{s}", .{
          "lower bound is greater than upper bound"
        }),
        .EntityCannotBeNamed => self.renderError("{s}", .{
          "this value cannot be given a name"
        }),
        .SurplusFlags => self.renderError("{s}", .{
          "surplus flags (this definition already has flags)"
        }),
        .TypeInMagic => self.renderError("{s}", .{
          "types cannot be declared in `allNamespaces`"
        }),
        .NyFuncInMagic => self.renderError("{s}", .{
          "invalid function in `allNamespaces`; only builtins are allowed"
        }),
        .BuiltinMustBeNamed => self.renderError("{s}", .{
          "a builtin must be given a name"
        }),
        .NoBlockToEnd => self.renderError("{s}", .{
          "no block to end"
        }),
        .ConstructorUnavailable => self.renderError("{s}", .{
          "the constructor of this prototype is not available yet"
        }),
        .NoBuiltinProvider => self.renderError("{s}", .{
          "there is no builtin provider for the current module"
        }),
        .IllegalContentInProtosyms => self.renderError("{s}", .{
          "`protosyms` can only contain definitions"
        }),
        .BuiltinTypeOutsideProtosyms => self.renderError("{s}", .{
          "`builtinType` can only be used inside of `protosyms`"
        }),
        .RoundingWithoutExp => self.renderError("{s}", .{
          "only numeric types with `exp` may have a rounding policy"
        }),
        .BlockNameAtTopLevel => self.renderError("{s}", .{
          "invalid block name at root level"
        }),
        .NotAllowedForOption => self.renderError("{s}", .{
          "a module parameter cannot have a block header"
        }),
        .CannotCallLibraryImport => self.renderError("{s}", .{
          "a library cannot be called"
        }),
        .UnexpectedBlockNameExpr => self.renderError("{s}", .{
          "callee doesn't consume blocks with expressions as names"
        }),
        .NotABackend => self.renderError("{s}", .{
          "this is not a backend"
        }),
        .EmptyBackend => self.renderError("{s}", .{
          "this backend has no content"
        }),
        .BackendOutsideSchemaDef => self.renderError("{s}", .{
          "`backend` can only be used inside of `SchemaDef`"
        }),
        .InvalidCollector => self.renderError("{s}", .{
          "a collector must be `Concat`, `List` or `Sequence`"
        }),
        .UnexpectedCaptureVars => self.renderError("{s}", .{
          "capture variables are not accepted here"
        }),
        .MergeNotAllowedHere => self.renderError("{s}", .{
          "`|=` can only be used in `SchemaExt`"
        }),
        .CannotMergeThisDefinitionKind => self.renderError("{s}", .{
          "only intersections, matchers and backends can be merged"
        }),
        .MultipleBlockConfigs => self.renderError("{s}", .{
          "block header can only contain one block configuration"
        }),
        .MissingBlockName => self.renderError("{s}", .{
          "missing block name"
        }),
        .InvalidRelationOperand => self.renderError("{s}", .{
          "this operand does not evaluate statically to a dimension"
        }),
        .RelationOnNumber => self.renderError("{s}", .{
          "relationships on `Number` are implicit and cannot be defined"
        }),
        .NothingToOverride => self.renderError("{s}", .{
          "`[override]` is given, but relationship doesn't override anything"
        }),
        .MultWithoutFactors => self.renderError("{s}", .{
          "`mult` needs at least one factor"
        }),
        .AddWithoutSummands => self.renderError("{s}", .{
          "`add` needs at least one summand"
        }),
        .NoInlineLocationsParameter => self.renderError("{s}", .{
          "callee has no parameter that takes inline locations `[…]`"
        }),
      }
    }

    fn wrongItemError(
      reporter: *Reporter,
      id      : ids.WrongItemError,
      pos     : model.Position,
      expected: []const ids.WrongItemError.ItemDescr,
      got     : ids.WrongItemError.ItemDescr,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      const arr = ids.WrongItemError.ItemDescr.formatterAllCollapsed(expected);
      const single = got.formatter();
      switch (id) {
        .ExpectedXGotY => self.renderError(
          "syntax error: expected {f}, got {f}", .{arr, single}),
        .MissingToken => {
          const missing = expected[0].formatter();
          self.renderError("inserted missing item: {f}", .{missing});
        },
        .PrematureToken => self.renderError(
          "missing token: {f}", .{arr}),
        .IllegalItem => self.renderError(
          "token not allowed here: {f} (expected {f})", .{single, arr}),
      }
    }

    fn scalarError(
      reporter: *Reporter,
      id      : ids.ScalarError,
      pos     : model.Position,
      repr    : []const u8,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      const entity: []const u8 = switch (id) {
        .UnknownFlag           => "unknown flag",
        .UnknownSyntax         => "unknown syntax",
        .UnknownParameter      => "unknown parameter",
        .UnknownSymbol         => "unknown symbol",
        .UnknownResolver       => "unknown resolver",
        .UnknownUnique         => "unknown unique type",
        .UnknownBuiltin        => "unknown builtin",
        .UnknownMemberType     => "unknown prototype member type",
        .DoesntHaveConstructor => "unknown constructor of unique type",
        .InvalidNumber         => "invalid number",
        .NumberTooLarge        => "numeric literal has too many digits",
        .FactorMustBePositive  => "factor must be positive",
        .InvalidFactor         =>
          "factor must have the unit placeholder suffix `u`",
        .InvalidSuffix         =>
          "suffix must not be empty, contain whitespace or any of " ++
          "`()[]{},;:`, nor start with a digit or any of `.,()[]{}&=;\"'?!:+-*/|<>#^`",
        .InvalidExponent       =>
          "exponent must be an integer between -128 and 127",
        .UnknownBackend        => "unknown backend",
        .CircularImport        => "circular import of module",
        .NoDimensionForSuffix  => "no dimension in scope has this suffix",
        .UnknownMergeTarget    => "unknown merge target",
        .UnknownSyntaxToken    => "unknown syntax token",
        .MissingTokenHandler   => "missing handler for token",
      };
      self.renderError("{s}: '{s}'", .{entity, repr});
    }

    fn wrongIdError(
      reporter  : *Reporter,
      id        : ids.WrongIdError,
      pos       : model.Position,
      expected  : []const u8,
      got       : []const u8,
      defined_at: model.Position,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      const kind: []const u8 = switch (id) {
        .WrongCallId => "wrong",
        .SkippingCallId => "skipping"
      };
      self.renderError("{s} id: expected '{s}', got '{s}'", .{kind, expected, got});
      self.writer.print(
        "  {f} command started here\n", .{defined_at.startFormatter()})
        catch unreachable;
    }

    fn previousOccurence(
      reporter: *Reporter,
      id      : ids.PreviousOccurenceError,
      repr    : []const u8,
      pos     : model.Position,
      previous: model.Position,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});

      const msg: []const u8 = switch (id) {
        .IsNotANamespaceCharacter   => " is not a namespace character",
        .AlreadyANamespaceCharacter => " is already a namespace character",
        .DuplicateFlag        => " has been seen previously",
        .DuplicateBlockHeader => " can only be given once per definition",
        .IncompatibleFlag     =>  " is incompatible with previously declared flag",
        .DuplicateAutoSwallow =>
          " conflicts with another auto-swallow definition",
        .DuplicateParameterArgument =>
          " has already been given an argument",
        .MissingParameterArgument =>
          " has not been given an argument",
        .DuplicateSymbolName => " hides existing symbol",
        .MissingEndCommand   => " is missing an explicit end",
        .CannotAssignToConst => " is constant and cannot be assigned to",
        .DuplicateEnumValue  => " occurs multiple times",
        .MultipleModuleKinds => " has already been set",
        .DuplicateMappingKey => " has been seen previously",
        .DuplicateSuffix     => " is already a suffix",
        .DuplicateMatchType  => " has been given previously",
        .SortableOverlap     =>
          " can receive the same type in a sorter block as another parameter",
        .SorterExplicitArgument =>
          " is given an argument although a sorter block assigns to it",
        .MergeSubjectsIncompatible => " is not the same kind as the merge target",
        .DuplicateProtosyms  => " already has its symbols declared",
        .RelationshipConflict =>
          " conflicts with an existing relationship",
        .ExportedRelationshipConflict =>
          " conflicts with another exported relationship",
        .OverrideInSameBlock =>
          " overrides a relationship of the same block",
        .OverriddenLivesShorter =>
          " overrides a relationship that does not live as long",
        .OutlivesHidingRelationship =>
          " would outlive the relationship that hides one of its relations",
        .RelationHidden => " has been hidden by an overriding relationship",
        .DuplicateMutParam => " cannot be `mut`, only one parameter may be",
        .DuplicateAccessor =>
          " is a second accessor of this kind in the type's namespace",
      };

      const entity_name: []const u8 = switch (id) {
        .IsNotANamespaceCharacter, .AlreadyANamespaceCharacter => "character",
        .DuplicateFlag, .IncompatibleFlag => "flag",
        .DuplicateBlockHeader => "block header",
        .DuplicateAutoSwallow => "swallow def",
        .DuplicateParameterArgument, .MissingParameterArgument => "parameter",
        .DuplicateSymbolName => "symbol",
        .MissingEndCommand   => "command",
        .CannotAssignToConst => "variable",
        .DuplicateEnumValue  => "enum value",
        .MultipleModuleKinds => "module kind",
        .DuplicateMappingKey => "key",
        .DuplicateSuffix     => "suffix",
        .DuplicateMatchType  => "type",
        .SortableOverlap, .SorterExplicitArgument => "parameter",
        .MergeSubjectsIncompatible => "merge input",
        .DuplicateProtosyms  => "prototype",
        .RelationshipConflict, .OverrideInSameBlock, .OverriddenLivesShorter,
        .OutlivesHidingRelationship, .ExportedRelationshipConflict =>
          "relationship",
        .RelationHidden => "relation",
        .DuplicateMutParam => "parameter",
        .DuplicateAccessor => "definition",
      };

      const prev_kind: []const u8 = switch (id) {
        .IsNotANamespaceCharacter, .AlreadyANamespaceCharacter, .DuplicateFlag,
        .DuplicateBlockHeader, .DuplicateAutoSwallow => "given",
        .IncompatibleFlag => "other flag",
        .DuplicateParameterArgument => "previous argument",
        .MissingParameterArgument => "parameter definition",
        .DuplicateSymbolName => "symbol definition",
        .MissingEndCommand => "here",
        .CannotAssignToConst => "variable definition",
        .DuplicateEnumValue, .DuplicateMappingKey => "first seen",
        .MultipleModuleKinds => "set",
        .DuplicateSuffix     => "suffix defined",
        .DuplicateMatchType  => "here",
        .SortableOverlap     => "other parameter",
        .SorterExplicitArgument => "explicit argument",
        .MergeSubjectsIncompatible => "merge target",
        .DuplicateProtosyms  => "previous declaration",
        .RelationshipConflict, .OverrideInSameBlock,
        .OverriddenLivesShorter => "other relationship",
        .ExportedRelationshipConflict => "other exported relationship",
        .OutlivesHidingRelationship, .RelationHidden =>
          "overriding relationship",
        .DuplicateMutParam => "other `mut` parameter",
        .DuplicateAccessor => "other accessor",
      };

      self.renderError("{s} '{s}'{s}", .{entity_name, repr, msg});
      self.writer.print(
        "  {f} {s} here\n", .{previous.startFormatter(), prev_kind})
        catch unreachable;
    }

    fn posChain(
      reporter  : *Reporter,
      id        : ids.PositionChainError,
      pos       : model.Position,
      referenced: []model.Position,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      const ref_kind: []const u8 = switch (id) {
        .CircularType => blk: {
          self.renderError("{s}", .{@tagName(id)});
          break :blk "referenced";
        },
        .AmbiguousSuffix => blk: {
          self.renderError(
            "the suffix of this literal is used by all of the following " ++
            "dimensions in scope", .{});
          break :blk "dimension defined";
        },
      };
      for (referenced) |ref| {
        self.writer.print(
          "  {f} {s} here\n", .{ref.startFormatter(), ref_kind}
        ) catch unreachable;
      }
    }

    fn typeError(
      reporter: *Reporter,
      id      : ids.TypeError,
      types   : []const model.SpecType,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{types[0].pos.startFormatter()});
      const main = types[0].t.formatter();
      switch (id) {
        .ExpectedExprOfTypeXGotY => {
          self.renderError("incompatible type: {f}", .{main});
          const spec = types[1].t.formatter();
          self.writer.print(
            "  {f} specified type: {f}\n",
            .{types[1].pos.startFormatter(), spec}
          ) catch unreachable;
        },
        .ScalarTypesMismatch => {
          self.renderError("incompatible scalar type: {f}", .{main});
          const spec = types[1].t.formatter();
          self.writer.print(
            "  {f} specified scalar type: {f}\n",
            .{types[1].pos.startFormatter(), spec}
          ) catch unreachable;
        },
        .MatcherInputMismatch => {
          self.renderError(
            "the `input` of a matcher without `generic` branch must be the " ++
            "intersection of its branch types ({f}), but is {f}",
            .{types[1].t.formatter(), main});
        },
        .IncompatibleTypes => {
          self.renderError("type not compatible with previous types: {f}", .{main});
          for (types[1..]) |item| {
            const prev = item.t.formatter();
            self.writer.print(
              "  {f} previous type: {f}\n", .{item.pos.startFormatter(), prev}
            ) catch unreachable;
          }
        },
        .NoGetter => self.renderError(
          "invalid indexing expression: {f} has no `{{getter}}`",
          .{main}),
        .NoSetter => self.renderError(
          "invalid indexing assignment: {f} has no `{{setter}}`",
          .{main}),
        .AccessorWrongThisType => {
          self.renderError(
            "invalid accessor subject type: expected {f}, got {f}",
            .{types[1].t.formatter(), main}
          );
        },
        .AccessorValueTypeMismatch => {
          self.renderError(
            "invalid value parameter type in setter: {f} (expected {f} " ++
            "which is returned from getter)", .{main, types[1].t.formatter()});
        },
        .CantBeCalled => self.renderError(
          "expression of type {f} cannot be called", .{main}),
        .DimensionOnBothSides => self.renderError(
          "dimension {f} cannot appear on both sides of the relationship",
          .{main}),
        .InverseIsSquare => self.renderError(
          "relationship would make inverse of {f} equal to its square",
          .{main}),
        .InvalidInnerConcatType => {
          self.renderError("invalid inner type for Concat: '{f}'", .{main});
        },
        .InvalidInnerOptionalType => {
          self.renderError("invalid inner type for Optional: '{f}'", .{main});
        },
        .InvalidInnerIntersectionType => {
          self.renderError("invalid inner type for Intersection: '{f}'", .{main});
        },
        .InvalidInnerListType => {
          self.renderError("invalid inner type for List: '{f}'", .{main});
        },
        .InvalidInnerSequenceType => {
          self.renderError(
            "invalid inner type for Sequence (must be record): '{f}'", .{main});
        },
        .NotSortableType => {
          self.renderError(
            "a parameter for a sorter block must have a Record or Intersection " ++
            "type, or a Concat or Optional of one, not '{f}'", .{main});
        },
        .SorterNoParameter => {
          self.renderError(
            "no parameter can receive an expression of type '{f}' in a " ++
            "sorter block", .{main});
        },
        .SorterNeedsCollection => {
          self.renderError(
            "an expression of type '{f}' needs a parameter that takes " ++
            "Concat or Optional values", .{main});
        },
        .InvalidDirectSequenceType => {
          self.renderError("invalid direct type for Sequence: '{f}'", .{main});
        },
        .AutoTypeNeedsPrimary => {
          self.renderError(
            "Sequence auto type needs a primary parameter: '{f}'", .{main});
        },
        .AutoTypeParamNotOptional => {
          self.renderError(
            "Sequence auto type has non-primary field that is not optional: '{f}'",
            .{main});
          const field = types[1].t.formatter();
          self.writer.print(
            "  {f} field defined here with type '{f}'\n",
            .{types[1].pos.startFormatter(), field}) catch unreachable;
        },
        .AutoTypeWithDirectType => {
          self.renderError(
            "Sequence cannot have both a direct type and an auto type: '{f}'",
            .{main});
          const direct = types[1].t.formatter();
          self.writer.print(
            "  {f} direct type is '{f}'\n",
            .{types[1].pos.startFormatter(), direct}) catch unreachable;
        },
        .InvalidMappingKeyType => {
          self.renderError("cannot use type as mapping key: '{f}'", .{main});
        },
        .NonEmptyAfterNonSequentiable => {
          self.renderError("expression would force a sequence", .{});
          const prev = types[1].t.formatter();
          self.writer.print(
            "  {f} previous expression of type '{f}' cannot be part of a sequence\n",
            .{types[1].pos.startFormatter(), prev}) catch unreachable;
        },
        .InvalidDefinitionValue => {
          self.renderError(
            "given value for symbol definition is a {f} " ++
            "which cannot be made into a symbol", .{main});
        },
        .InvalidIfCondType => {
          self.renderError(
            "invalid type for `if` condition " ++
            "(expected optional or bool): '{f}'",
            .{main});
        },
        .VarmapRequiresMap => {
          self.renderError(
            "`varmap` requires mapping type, got '{f}'", .{main});
        },
        .VarargsRequiresList => {
          self.renderError("`varargs` requires list type, got '{f}'", .{main});
        },
        .MutArgumentTypeMismatch => {
          self.renderError(
            "argument for `mut` parameter must have exactly the type " ++
            "of the parameter: got '{f}'", .{main});
          const spec = types[1].t.formatter();
          self.writer.print(
            "  {f} specified type: {f}\n",
            .{types[1].pos.startFormatter(), spec}
          ) catch unreachable;
        },
        .MutRequiresMutable => {
          self.renderError(
            "`mut` requires mutable type " ++
            "(concat, hashmap, list, record, sequence), got '{f}'", .{main});
        },
        .TypesNotDisjoint => {
          self.renderError("type is not disjoint: {f}", .{main});
          const prev = types[1].t.formatter();
          self.writer.print(
            "  {f} with type: {f}\n", .{types[1].pos.startFormatter(), prev}
          ) catch unreachable;
        },
        .MultipleScalarTypes => {
          self.renderError("multiple scalar types: {f}", .{main});
          const prev = types[1].t.formatter();
          self.writer.print(
            "  {f} previous scalar type: {f}\n",
            .{types[1].pos.startFormatter(), prev}
          ) catch unreachable;
        },
        .InvalidMatchType => {
          self.renderError("invalid match type: {f}", .{main});
        },
        .UnreachableMatchBranch => {
          self.renderError(
            "unreachable match branch for type {f}: the subject has no " ++
            "value of this type", .{main});
        },
        .UncoveredMatchType => {
          self.renderError(
            "no match branch accepts values of type {f}", .{main});
        },
        .NotCallable => {
          self.renderError("expression of type {f} is not callable", .{main});
        },
        .NotADimension => {
          self.renderError("not a dimension: {f}", .{main});
        },
        .NoRelation => {
          self.renderError("no relation defined between {f} and {f}",
            .{main, types[1].t.formatter()});
        },
        .DimensionMismatch => {
          self.renderError(
            "operands must have the same dimension, but got {f} and {f}",
            .{main, types[1].t.formatter()});
        },
        .UnfitForMapFunction => {
          self.renderError(
            "expected callable that takes either a single argument or " ++
            "two arguments with the second one taking a Positive value. " ++
            "Got {f}",
            .{main});
        },
        .NotIterable => {
          self.renderError("expression of type {f} is not iterable", .{main});
        },
        .InvalidEmbed => {
          self.renderError("invalid embedded type (must be Record): {f}", .{main});
        },
        .HasNoParameters => {
          self.renderError("this type has no parameters: {f}", .{main});
        },
        .WhenConditionType => {
          self.renderError(
            "the condition of `when` must be a Bool, or its type must be " ++
            "optional or usable inside of an optional, got {f}", .{main});
        },
        .TypeHasNoName => {
          self.renderError("this type has no name: {f}", .{main});
        },
        .GenericSubjectType => {
          self.renderError(
            "a `generic` template needs a subject whose type is a record, " ++
            "textual, or an intersection of those, got {f}", .{main});
        },
      }
    }

    fn constructionError(
      reporter: *Reporter,
      id      : ids.ConstructionError,
      pos     : model.Position,
      t       : model.Type,
      repr    : []const u8,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      const t_fmt = t.formatter();
      switch (id) {
        .NotInEnum => self.renderError(
          "given value '{s}' is not part of enum {f}", .{repr, t_fmt}),
        .OutOfRange => self.renderError(
          "given value '{s}' is outside of the range of type {f}", .{repr, t_fmt}),
        .TooManyDecimalsForType => self.renderError(
          "given value '{s}' has too many decimal digits for type {f}",
          .{repr, t_fmt}),
        .CharacterNotAllowed => self.renderError(
          "character '{s}' is not allowed in type {f}", .{repr, t_fmt}),
        .MissingSuffix => self.renderError(
          "'{s}' has no suffix, must have one of the suffixes of type {f}",
          .{repr, t_fmt}),
        .UnknownSuffix => self.renderError(
          "'{s}' is not a known suffix for type {f}", .{repr, t_fmt}),
        .SuffixIsInverse => self.renderError(
          "the suffix used here produces a value of the inverse dimension",
          .{}),
      }
    }

    fn runtimeError(
      reporter: *Reporter,
      id      : ids.RuntimeError,
      pos     : model.Position,
      msg     : []const u8,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      switch (id) {
        .IndexError => self.renderError("index error: {s}", .{msg}),
        .RoundingNecessary => self.renderError(
          "rounding policy set to `error`, but {s} must be rounded", .{msg}),
        .DivisionByZero => self.renderError("division by zero: {s}", .{msg}),
        .InvariantViolated => self.renderError(
          "invariant violated: {s}", .{msg}),
        .InternalError => self.renderError(
          "internal error: {s} (this is a bug in the implementation)",
          .{msg}),
        .NodePrematurelyProcessed =>
          self.renderError(
            "Node of kind {s} is either not a valid definition subject at all or" ++
            " was given without :<fullast>", .{msg}),
        .MismatchedListLengths, .InvalidEmptyArg =>
          self.renderError("{s}", .{msg}),
      }
    }

    fn systemNyError(
      reporter: *Reporter,
      id      : ids.SystemNyError,
      pos     : model.Position,
      msg     : []const u8,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      self.renderError("(system.ny) {s}: {s}", .{@tagName(id), msg});
    }

    fn fileError(
      reporter: *Reporter,
      id      : ids.FileError,
      pos     : model.Position,
      path    : []const u8,
      message : []const u8,
    ) void {
      const self: *@This() = @fieldParentPtr("reporter", reporter);
      self.style(.{.bold}, "{f}", .{pos.startFormatter()});
      switch (id) {
        .FailedToOpen =>
          self.renderError("cannot open {s}: {s}", .{path, message}),
        .NotAFile =>
          self.renderError("{s} is not a file, but a {s}", .{path, message}),
        .FailedToRead =>
          self.renderError(
            "failed to read content of file {s}: {s}", .{path, message}),
      }
    }
  };
}

/// reporter that doesn't do anything.
pub const Ignore = struct {
  reporter: Reporter,

  pub fn init() @This() {
    return .{
      .reporter = .{
        .lexerErrorFn        = lexerError,
        .parserErrorFn       = parserError,
        .previousOccurenceFn = previousOccurence,
        .posChainFn          = posChain,
        .wrongItemErrorFn    = wrongItemError,
        .scalarErrorFn       = scalarError,
        .wrongIdErrorFn      = wrongIdError,
        .typeErrorFn         = typeError,
        .constructionErrorFn = constructionError,
        .runtimeErrorFn      = runtimeError,
        .systemNyErrorFn     = systemNyError,
        .fileErrorFn         = fileError,
      },
    };
  }

  fn lexerError(_: *Reporter, _ : ids.LexerError, _ : model.Position) void {}
  fn parserError(
    _ : *Reporter,
    _ : ids.GenericParserError,
    _ : model.Position,
  ) void {}
  fn wrongItemError(
    _: *Reporter,
    _: ids.WrongItemError,
    _: model.Position,
    _: []const ids.WrongItemError.ItemDescr,
    _: ids.WrongItemError.ItemDescr,
  ) void {}
  fn scalarError(
    _: *Reporter,
    _: ids.ScalarError,
    _: model.Position,
    _: []const u8,
  ) void {}
  fn wrongIdError(
    _: *Reporter,
    _: ids.WrongIdError,
    _: model.Position,
    _: []const u8,
    _: []const u8,
    _: model.Position,
  ) void {}
  fn previousOccurence(
    _: *Reporter,
    _: ids.PreviousOccurenceError,
    _: []const u8,
    _: model.Position,
    _: model.Position,
  ) void {}
  fn posChain(
    _: *Reporter,
    _: ids.PositionChainError,
    _: model.Position,
    _: []model.Position,
  ) void {}
  fn typeError(
    _: *Reporter,
    _: ids.TypeError,
    _: []const model.SpecType,
  ) void {}
  fn constructionError(
    _: *Reporter,
    _: ids.ConstructionError,
    _: model.Position,
    _: model.Type,
    _: []const u8,
  ) void {}
  fn runtimeError(
    _: *Reporter,
    _: ids.RuntimeError,
    _: model.Position,
    _: []const u8,
  ) void {}
  fn systemNyError(
    _: *Reporter,
    _: ids.SystemNyError,
    _: model.Position,
    _: []const u8,
  ) void {}
  fn fileError(
    _: *Reporter,
    _: ids.FileError,
    _: model.Position,
    _: []const u8,
    _: []const u8,
  ) void {}
};
