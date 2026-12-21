const std = @import("std");

pub const Evaluator    = @import("nyarna/Evaluator.zig");
pub const errors       = @import("nyarna/errors.zig");
pub const Globals      = @import("nyarna/Globals.zig");
pub const Interpreter  = @import("nyarna/Interpreter.zig");
pub const lib          = @import("nyarna/lib.zig");
pub const Loader       = @import("nyarna/Loader.zig");
pub const VerseLexer   = @import("nyarna/Parser/VerseLexer.zig");
pub const VerseParser  = @import("nyarna/Parser/VerseParser.zig");
pub const model        = @import("nyarna/model.zig");
pub const Types        = @import("nyarna/Types.zig");
pub const unicode      = @import("nyarna/unicode.zig");

const Parser = @import("nyarna/Parser.zig");

/// an item emitted by the parser for syntax highlighting.
pub const SyntaxItem = Parser.SyntaxItem;

const gcd         = @import("nyarna/helpers.zig").gcd;
const mulOverflow = @import("nyarna/helpers.zig").mulOverflow;

pub const default_stack_size = 1024 * 1024; // 1MB

pub const Error = error {
  /// occurs when any allocation failed during processing.
  OutOfMemory,
  /// occurs when the given stack size has been exceeded.
  nyarna_stack_overflow,
  /// occurs when there are more than 2^15-1 namespaces declared in a single
  /// module.
  too_many_namespaces,
  /// An unexpected error occurred during initialization. This problem is
  /// independent from user code. It can occur when the system.ny file
  /// does not have expected content or doesn't exist at the stdlib search path.
  ///
  /// Details about the error are reported to the logger.
  init_error,
};

/// The Context is a public API for accessing global values and logging. This
/// API is useful for external code that implements external functions for
/// Nyarna.
///
/// External code shall not directly interface with the data field and only use
/// the accessors defined in Context. This both provides a more stable external
/// API, and prevents external callers from bringing the data into an invalid
/// state.
pub const Context = struct {
  /// private, do not access outside of Nyarna source code.
  data: *Globals,
  /// public, used for reporting errors and warnings.
  logger: *errors.Handler,
  /// public interface for generating values.
  values: model.ValueGenerator = .{},

  /// The allocator used for any global data. All data allocated with this
  /// will be owned by Globals, though you are allowed (but not required)
  /// to deallocate it again using this allocator. Globals will deallocate
  /// all remaining data at the end of its lifetime.
  pub fn global(self: Context) std.mem.Allocator {
    return self.data.storage.allocator();
  }

  /// Interface to the type lattice. It allows you to create and compare types.
  pub fn types(self: Context) *Types {
    return &self.data.types;
  }

  pub fn createValueExpr(
    self   : Context,
    content: *model.Value,
  ) !*model.Expression {
    const e = try self.global().create(model.Expression);
    e.* = .{
      .pos           = content.origin,
      .data          = .{.value = content},
      .expected_type = try self.types().valueType(content),
    };
    return e;
  }

  pub fn createValueExprWithType(
    self   : Context,
    content: *model.Value,
    @"type": model.Type,
  ) !*model.Expression {
    const e = try self.global().create(model.Expression);
    e.* = .{
      .pos           = content.origin,
      .data          = .{.value = content},
      .expected_type = @"type",
    };
    return e;
  }

  pub fn evaluator(self: *const Context) Evaluator {
    return Evaluator{.ctx = self.*};
  }

  /// shorthand for evaluating the given expression with a new Evaluator. The
  /// expression is evaluated while the module is being loaded, in a static
  /// context, in which variables have no value. It is an error if it uses
  /// variables, and the result is poison.
  pub fn evaluate(
    self: *const Context,
    expr: *model.Expression,
  ) Error!*model.Value {
    if (expr.containsNonStatic(self.logger)) {
      return try self.values.poison(expr.pos);
    }
    var eval = self.evaluator();
    return eval.evaluate(expr);
  }

  /// Create an enum value from a given text. If unsuccessful, logs error and
  /// returns null.
  pub fn enumFrom(
    self: Context,
    pos : model.Position,
    text: []const u8,
    t   : *const model.Type.Enum,
  ) !?*model.Value.Enum {
    const index = t.values.getIndex(text) orelse {
      self.logger.NotInEnum(pos, t.typedef(), text);
      return null;
    };
    return try self.values.@"enum"(pos, t, index);
  }

  /// a literal number converted into a value of a dimension.
  pub const LiteralNum = struct {
    num    : model.Num,
    /// precision has been lost when applying the suffix's factor.
    inexact: bool,
    /// index of the suffix used in the literal.
    unit   : usize,
  };

  /// converts the parsed literal into a value of the given dimension, using
  /// its suffixes. `t` is the target type shown in error messages.
  pub fn literalNum(
    self  : Context,
    pos   : model.Position,
    parsed: Parser.LiteralNumber,
    dim   : *const model.Type.Dimension,
    t     : model.Type,
  ) ?LiteralNum {
    const base = parsed.num;
    const inv_suffixes = dim.inverseSuffixes();
    if (parsed.suffix.len == 0) {
      if (dim.suffixes.len > 0 or inv_suffixes.len > 0) {
        self.logger.MissingSuffix(pos, t, parsed.repr);
        return null;
      }
      return .{.num = base, .inexact = false, .unit = 0};
    }
    // a suffix in the denominator must be a suffix of the inverse dimension.
    const units =
      if (parsed.suffix_in_denominator) inv_suffixes else dim.suffixes;
    for (units, 0..) |unit, index| {
      if (!std.mem.eql(u8, unit.suffix, parsed.suffix)) continue;
      var prod = model.Num.Product.init(base);
      if (parsed.suffix_in_denominator) {
        prod.div(unit.factor);
      } else prod.mul(unit.factor);
      const res = prod.finish() orelse {
        self.logger.NumberTooLarge(pos, parsed.repr);
        return null;
      };
      return .{
        .num     = res.num,
        .inexact = res.inexact,
        // see Type.Dimension.unitAt()
        .unit    = if (parsed.suffix_in_denominator) (
          dim.suffixes.len + index
        ) else index,
      };
    }
    // a suffix of the other direction would produce a value of the inverse
    // dimension.
    const other =
      if (parsed.suffix_in_denominator) dim.suffixes else inv_suffixes;
    for (other) |unit| if (std.mem.eql(u8, unit.suffix, parsed.suffix)) {
      self.logger.SuffixIsInverse(pos, t, parsed.suffix);
      return null;
    };
    self.logger.UnknownSuffix(pos, t, parsed.suffix);
    return null;
  }

  /// fits the value to the given Numeric type: rounds it if the type is
  /// decimal and checks min and max. Errors are logged, showing `repr` as the
  /// value. Returns false on error.
  pub fn fitNumeric(
    self   : Context,
    pos    : model.Position,
    num    : *model.Num,
    inexact: bool,
    t      : *const model.Type.Numeric,
    repr   : []const u8,
  ) bool {
    const tt = t.typedef();
    if (t.exp) |exp| {
      // precision loss is forbidden for decimal types with rounding policy
      // `error`.
      if (inexact and t.rounding == .@"error") {
        self.logger.TooManyDecimalsForType(pos, tt, repr);
        return false;
      }
      switch (num.fitDecimal(exp, t.rounding)) {
        .ok       => {},
        .inexact  => {
          self.logger.TooManyDecimalsForType(pos, tt, repr);
          return false;
        },
        .overflow => {
          self.logger.NumberTooLarge(pos, repr);
          return false;
        },
      }
    }
    if (t.min) |min| if (num.order(min) == .lt) {
      self.logger.OutOfRange(pos, tt, repr);
      return false;
    };
    if (t.max) |max| if (num.order(max) == .gt) {
      self.logger.OutOfRange(pos, tt, repr);
      return false;
    };
    return true;
  }

  /// parses a value of the given dimension from the given text. If `numeric`
  /// is given, the value is to be of that Numeric type, which must be based on
  /// `dim`, and its constraints are checked.
  fn numFromText(
    self   : Context,
    pos    : model.Position,
    text   : []const u8,
    dim    : *const model.Type.Dimension,
    numeric: ?*const model.Type.Numeric,
  ) !?*model.Value.NumScalar {
    const t = if (numeric) |n| n.typedef() else dim.typedef();
    const parsed = switch (Parser.LiteralNumber.from(text)) {
      .invalid => {
        self.logger.InvalidNumber(pos, text);
        return null;
      },
      .too_large => {
        self.logger.NumberTooLarge(pos, text);
        return null;
      },
      .success => |parsed| parsed,
    };
    var lit = self.literalNum(pos, parsed, dim, t) orelse return null;
    if (numeric) |n| {
      if (!self.fitNumeric(pos, &lit.num, lit.inexact, n, text)) return null;
    }
    return try self.values.numScalar(pos, dim, numeric, lit.num, lit.unit);
  }

  pub fn numericFromText(
    self: Context,
    pos : model.Position,
    text: []const u8,
    t   : *const model.Type.Numeric,
  ) !?*model.Value.NumScalar {
    return self.numFromText(pos, text, t.dimension, t);
  }

  pub fn dimFromText(
    self: Context,
    pos : model.Position,
    text: []const u8,
    t   : *const model.Type.Dimension,
  ) !?*model.Value.NumScalar {
    return self.numFromText(pos, text, t, null);
  }

  /// creates a value of the given Numeric type from an integer, which must
  /// adhere to the type's constraints.
  pub fn intValue(
    self : Context,
    pos  : model.Position,
    t    : *const model.Type.Numeric,
    value: i64,
  ) !*model.Value.NumScalar {
    return try self.values.numScalar(
      pos, t.dimension, t, model.Num.fromInt(value), 0);
  }

  /// renders the value in the given unit of the dimension, for error messages.
  fn numRepr(
    self: Context,
    num : model.Num,
    dim : *const model.Type.Dimension,
    unit: usize,
  ) ![]const u8 {
    return switch (model.Num.Rendered.init(num, dim.unitAt(unit), .{})) {
      .ok => |r| try self.global().print("{f}", .{r}),
      .inexact, .overflow => unreachable,
    };
  }

  /// creates a value of the given Dimension or Numeric type from the result of
  /// an operation. For Numeric types, the value is fit to the type. Reports an
  /// error and returns poison if the operation overflowed or the value
  /// violates the type's constraints.
  pub fn numAsValue(
    self  : Context,
    pos   : model.Position,
    result: ?model.Num.Result,
    unit  : usize,
    t     : model.Type,
  ) !*model.Value {
    const res = result orelse {
      self.logger.OutOfRange(pos, t, "<overflow>");
      return try self.values.poison(pos);
    };
    var num = res.num;
    switch (t.named.data) {
      .numeric => |*n| {
        const repr = try self.numRepr(num, n.dimension, unit);
        if (!self.fitNumeric(pos, &num, res.inexact, n, repr)) {
          return try self.values.poison(pos);
        }
        return (
          try self.values.numScalar(pos, n.dimension, n, num, unit)
        ).value();
      },
      .dimension => |*d| return (
        try self.values.numScalar(pos, d, null, num, unit)
      ).value(),
      else => unreachable,
    }
  }

  pub fn textFromString(
    self : Context,
    pos  : model.Position,
    input: []const u8,
    t    : *const model.Type.Textual,
  ) !?*model.Value.TextScalar {
    var seen_error = false;
    const include_all =
      t.include.categories.content == unicode.CategorySet.all().content and
      t.exclude.count() == 0;
    if (!include_all) {
      var iter = std.unicode.Utf8Iterator{.bytes = input, .i = 0};
      while (iter.nextCodepoint()) |cp| if (!t.includes(cp)) {
        const e = unicode.EncodedCharacter.init(cp);
        self.logger.CharacterNotAllowed(pos, t.typedef(), e.repr());
        seen_error = true;
      };
    }
    if (seen_error) return null;
    const scalar = try self.values.textScalar(pos, t.typedef(), input);
    // all conversions to a textual type end up here: literals converted
    // statically, values coerced at runtime, and constructor calls. The
    // type's `{invariant}`, if any, is checked for each of them.
    var eval = self.evaluator();
    if (try eval.violatesInvariant(scalar.value(), t.typedef(), pos)) {
      return null;
    }
    return scalar;
  }

  pub fn unaryTypeVal(
             self      : Context,
    comptime name      : []const u8,
             pos       : model.Position,
             inner     : model.Type,
             inner_pos : model.Position,
    comptime error_name: []const u8,
  ) !*model.Value {
    if (try @field(Types, name)(self.types(), inner)) |t| {
      if (t.isStruc(@field(model.Type.Structural, name))) {
        return (try self.values.@"type"(pos, t)).value();
      }
    }
    @field(errors.Handler, error_name)(self.logger, &.{inner.at(inner_pos)});
    return try self.values.poison(pos);
  }
};

/// This type is the API's entry point.
pub const Processor = struct {
  allocator : std.mem.Allocator,
  stack_size: usize,
  reporter  : *errors.Reporter,
  resolvers : std.ArrayList(Globals.ResolverEntry) = .empty,

  const Self = @This();

  pub fn init(
    allocator : std.mem.Allocator,
    stack_size: usize,
    reporter  : *errors.Reporter,
    stdlib    : *Loader.Resolver,
  ) !Processor {
    var ret = Processor{
      .allocator = allocator, .stack_size = stack_size, .reporter = reporter,
    };
    try ret.resolvers.append(allocator, .{
      .name = "doc",
      .implicit = false,
      .resolver = undefined, // given in startLoading()
    });
    try ret.resolvers.append(allocator, .{
      .name = "std",
      .implicit = true,
      .resolver = stdlib,
    });
    return ret;
  }

  pub fn deinit(self: *Processor) void {
    self.resolvers.deinit(self.allocator);
  }

  fn loadSystemNy(
    self   : *Processor,
    logger : *errors.Handler,
    globals: *Globals,
  ) !void {
    // load system.ny.
    const system_ny = (
      try self.resolvers.items[1].resolver.resolve(
        globals.storage.allocator(), "system", model.Position.intrinsic(),
        logger)
    ) orelse {
      logger.CannotFindSystemNy(model.Position.intrinsic(),
        "unable to find system.ny. Check your NYARNA_STDLIB_PATH.");
      globals.seen_error = true;
      return;
    };
    const system_loader = try Loader.Module.create(
      globals, system_ny, self.resolvers.items[1].resolver,
      model.Locator.parse(".std.system") catch unreachable,
      .none, &lib.system.instance.provider);
    _ = system_loader.work() catch |err| {
      system_loader.destroy();
      return err;
    };
    const source = system_loader.source.meta;
    const module = try system_loader.finalize();
    try globals.known_modules.put(
      globals.storage.allocator(), system_ny.name, .{.loaded = module});

    var checker = lib.system.Checker.init(globals, logger);
    for (module.symbols) |sym| checker.check(sym);
    checker.finish(source, globals.types);
    globals.types.system_loaded = true;
  }

  /// initialize loading of the given main module. should only be used for
  /// low-level access (useful for testing). The returned Loader has not
  /// started any loading yet, and thus you can't push arguments
  /// (but can finalize()).
  ///
  /// This is used for testing.
  pub fn initMainModule(
    self        : *Self,
    doc_resolver: *Loader.Resolver,
    main_module : []const u8,
    ast         : Loader.Module.Ast,
  ) !*Loader.Main {
    self.resolvers.items[0].resolver = doc_resolver;
    const ret = try Loader.Main.create(
      try Globals.create(
        self.allocator, self.reporter, self.stack_size, self.resolvers.items),
      main_module,
    );
    errdefer ret.destroy();
    const globals = ret.loader.data;

    try self.loadSystemNy(&ret.loader.logger, ret.loader.data);
    if (globals.seen_error or ret.loader.logger.count > 0) {
      return Error.init_error;
    }

    // now setup loading of the main module
    const desc = (
      try doc_resolver.resolve(
        globals.storage.allocator(), main_module, model.Position.intrinsic(),
        &ret.loader.logger)
    ) orelse std.debug.panic("unknown main module: '{s}'", .{main_module});
    const locator =
      try globals.storage.allocator().alloc(u8, main_module.len + 5);
    @memcpy(locator[0..5], ".doc.");
    @memcpy(locator[5..][0..main_module.len], main_module);
    const ml = try Loader.Module.create(
      globals, desc, doc_resolver,
      model.Locator.parse(locator) catch unreachable, ast, null);
    // the main module is keyed by its absolute locator like all other
    // modules, so that imports of it are recognized.
    if (ast != .none) {
      try globals.known_modules.put(
        globals.storage.allocator(), locator, .{.require_module = ml});
    } else {
      try globals.known_modules.put(
        globals.storage.allocator(), locator, .{.require_options = ml});
    }
    return ret;
  }

  /// like initMainModule(), but treats the main module like system.ny: it
  /// is not preceded by system.ny, instead it gets the symbols of the magic
  /// bootstrapping module, and its builtins are bound to the implementations
  /// for system.ny. The main module is at index 0 of the known modules.
  ///
  /// This is used for processing system.ny itself, e.g. for highlighting.
  pub fn initSystemModule(
    self        : *Self,
    doc_resolver: *Loader.Resolver,
    main_module : []const u8,
    ast         : Loader.Module.Ast,
  ) !*Loader.Main {
    self.resolvers.items[0].resolver = doc_resolver;
    const ret = try Loader.Main.create(
      try Globals.create(
        self.allocator, self.reporter, self.stack_size, self.resolvers.items),
      main_module,
    );
    errdefer ret.destroy();
    const globals = ret.loader.data;

    const desc = (
      try doc_resolver.resolve(
        globals.storage.allocator(), main_module, model.Position.intrinsic(),
        &ret.loader.logger)
    ) orelse std.debug.panic("unknown main module: '{s}'", .{main_module});
    // the interpreter recognizes system.ny by its locator.
    const locator = ".std.system";
    const ml = try Loader.Module.create(
      globals, desc, doc_resolver,
      model.Locator.parse(locator) catch unreachable, ast,
      &lib.system.instance.provider
    );
    try globals.known_modules.put(
      globals.storage.allocator(), locator, .{.require_module = ml}
    );
    return ret;
  }

  /// start loading a document. preconditions:
  ///   * doc_resolver must be the resolver which provides the main module.
  ///   * main_module must be a relative locator to be resolved by doc_resolver.
  /// not fulfilling the preconditions will result in undefined behavior.
  ///
  /// the main module's source is loaded until a declaration of module
  /// parameters is encountered.
  ///
  /// use the returned Main loader's pushArg() to push arguments.
  /// use the returned Main loader's finalize() to finish loading.
  ///
  /// caller must either destroy() or finalize() the returned Main loader.
  pub fn startLoading(
    self        : *Self,
    doc_resolver: *Loader.Resolver,
    main_module : []const u8,
  ) !*Loader.Main {
    const ret = try self.initMainModule(doc_resolver, main_module, .none);
    try ret.loader.data.work();
    return ret;
  }
};

/// A DocumentContainer is created by loading a main module.
/// Initially, it holds the single document generated from the main module.
/// Processing Schema backends can extend the number of documents.
pub const DocumentContainer = struct {
  /// all documents are allocated within the globals' storage.
  /// after processing with backends, all documents that either do not have a
  /// schema or whose schema does not have a backend are considered outputs.
  documents: std.ArrayList(*model.Value.Output),
  globals  : *Globals,
  result   : ?bool = null,

  /// returns true if processing did not generate any errors.
  pub fn process(self: *DocumentContainer) !bool {
    if (self.result) |res| return res;
    var logger = errors.Handler{.reporter = self.globals.reporter};
    var ctx = Context{.data = self.globals, .logger = &logger};
    var eval = ctx.evaluator();
    try eval.processBackends(self);
    self.result = logger.count == 0;
    return logger.count == 0;
  }

  pub fn destroy(self: DocumentContainer) void {
    self.globals.destroy();
  }
};