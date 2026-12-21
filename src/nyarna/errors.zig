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
        else => null,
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
        .RecordFieldsUnresolvable => self.renderError(
          "the fields of this record cannot be resolved", .{}),
        else => self.renderError("(parse) {s}", .{@tagName(id)}),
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
        .UnknownField          => "unknown field",
        .UnknownResolver       => "unknown resolver",
        .UnknownUnique         => "unknown unique type",
        .UnknownPrototype      => "unknown prototype",
        .UnknownBuiltin        => "unknown builtin",
        .UnknownMemberType     => "unknown prototype member type",
        .DoesntHaveConstructor => "unknown constructor of unique type",
        .InvalidNumber         => "invalid number",
        .NumberTooLarge        => "numeric literal has too many digits",
        .TooManyDecimals       => "numeric literal has too many decimal digits",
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
        .DuplicateBlockVar   => " has been given previously",
        .DuplicateMatchType  => " has been given previously",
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
        .DuplicateBlockVar   => "name for variable",
        .DuplicateMatchType  => "type",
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
        .DuplicateBlockVar   => "previous definition",
        .DuplicateMatchType  => "here",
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
        .IncompatibleTypes => {
          self.renderError("type not compatible with previous types: {f}", .{main});
          for (types[1..]) |item| {
            const prev = item.t.formatter();
            self.writer.print(
              "  {f} previous type: {f}\n", .{item.pos.startFormatter(), prev}
            ) catch unreachable;
          }
        },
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
        .InvalidFloat => self.renderError(
          "cannot parse as {f}: '{s}'", .{t_fmt, repr}),
        .MissingSuffix => self.renderError(
          "'{s}' has no suffix, must have one of the suffixes of type {f}",
          .{repr, t_fmt}),
        .UnknownSuffix => self.renderError(
          "'{s}' is not a known suffix for type {f}", .{repr, t_fmt}),
        .SuffixIsInverse => self.renderError(
          "the suffix used here produces a value of the inverse dimension",
          .{}),
        .DecimalsNotRepresentable => self.renderError(
          "decimal digits given in '{s}' are not representable by type {f}",
          .{repr, t_fmt}),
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
