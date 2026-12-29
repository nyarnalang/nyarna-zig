//! Parser for verse syntax, started via the block header `verse`.
//!
//! This is a push parser like the prose parser (`Impl.zig`): it is fed token by
//! token and keeps all of its state in its own fields, never on the call stack.
//! That is what allows unwinding: when the parser needs outside action (an
//! `\import` needs another module to be loaded, a module's `:params:` need
//! values), a handler returns an `UnwindReason` before it has changed anything,
//! `Parser.build()` stores the current token, and the token is pushed again
//! after the action has been taken.
//!
//! The prose parser hands over when a block with verse content starts
//! (`Impl.startVerse`): `Impl.verse` is set, `Parser.advance()` lexes with the
//! `VerseLexer` (`lexNext()`) and `Impl.push()` forwards the tokens to `push()`
//! as long as `Impl.verse` is set. When the `\end(…)` that ends the block, or
//! the end of the source, is reached, the parser closes all structures that are
//! still open, tells the prose lexer to continue at that position
//! (`Lexer.resumeAt`) and resets `Impl.verse`.
//!
//! Like the prose parser, this parser works on the level stack `Impl.levels`:
//! every argument and block is a `ContentLevel` whose finished content is
//! pushed to the `ContentLevel.Command` of its parent level, which maps it to
//! the parameters of the call. Calls, indexes and assignments use `Command` as
//! well, so they behave exactly like in prose.
//!
//! The expressions in between are handled by an operator precedence parser
//! (shunting-yard) with an explicit stack: `vals` are the operands, `ops` the
//! pending operators. `frames` are the open structures that start a new
//! expression (items of a block, arguments, groups, list and hashmap literals,
//! the value of an assignment); each frame owns the part of `vals` and `ops`
//! above its `vals_base` / `ops_base`. The lexer needs to know whether an
//! operand or an operator is expected, which is the field `expect`.
//!
//! A call stays open on the command of the current level (`Frame.call_open`)
//! while suffixes follow, and is closed (`Command.shift`) by the first token
//! that is not a suffix. If the result is an import or a root definition, it is
//! checked for unwinding at the next token (`Frame.pending_cmd`), like the
//! prose parser does in `procCommand`.
//!
//! Implemented so far: literals (numbers, strings, enum literals, `true`,
//! `false`, `null`), symbol references, member access, groups, unary minus,
//! the arithmetic and comparison operators, `&`, list and hashmap literals, the
//! concatenation of lines and paragraphs, calls with inline arguments (named,
//! direct, positional) and block arguments (primary and named, with capture
//! variables), indexes and assignments. Not implemented yet: inline locations
//! and the special syntaxes, block headers `{<…>`, blocks with `prose` syntax,
//! block name expressions `:(expr) {…}`.

const std = @import("std");

const ContentLevel = @import("ContentLevel.zig");
const Impl         = @import("Impl.zig");
const nyarna       = @import("../../nyarna.zig");
const Parser       = @import("../Parser.zig");
const Resolver     = @import("../Interpreter/Resolver.zig");
const syntaxes     = @import("syntaxes.zig");
const VerseLexer   = @import("VerseLexer.zig");

const model = nyarna.model;

const SpecialSyntax = syntaxes.SpecialSyntax;

const Token = VerseLexer.Token;

const VerseParser = @This();

const Error = Parser.Error;

/// an operand. `chain` is set on the result of a chained `+`, `*` or `&`, which
/// further operators of the same kind extend.
const Val = struct {
  node : *model.Node,
  chain: bool = false,
};

/// `ddiv` is the `//` of `x // y s`, which divides by a suffixed number.
const OpKind = enum {neg, not, mul, div, ddiv, add, sub, cmp, bool_op, amp};

const Op = struct {
  kind: OpKind,
  /// the kind of intrinsic op for `.cmp`.
  cmp : model.Node.IntrinsicOp.Kind = .eq,
  /// the function of `Bool` for `.bool_op`.
  func: []const u8 = "",
  pos : model.Position,

  /// binding strength, higher binds stronger.
  fn prec(self: Op) u8 {
    return switch (self.kind) {
      .neg, .not => 7,
      .mul, .div, .ddiv => 6,
      .add, .sub => 5,
      .cmp       => 4,
      .bool_op   => 3,
      .amp       => 2,
    };
  }
};

const BlockName = struct {pos: model.Position, name: []const u8};

const Frame = struct {
  const Kind = enum {
    /// the items of a block: the root of the verse content, or a block `{…}`.
    /// Lines are concatenated, newlines end items.
    item,
    /// an argument of a call or index. Owns a level once it has content.
    arg,
    /// the value of an assignment. Owns a level. Ends like an item.
    assign,
    /// `( expr )`
    group,
    /// `[ … ]` at an operand position: list or hashmap literal.
    coll,
    /// the part between a block's name and its `{`: captures.
    block_head,
    /// a block of prose. The prose parser reads it while this parser is
    /// paused.
    prose_block,
    /// the expression of a block name `:(expr) {…}`. Owns a level, but its
    /// result is not an argument: it names the block that follows.
    name_expr,
    /// a block or inline argument with special syntax (locations, definitions,
    /// relations). Owns a level whose `syntax_proc` receives the items.
    syntax,
    /// an expression inside of special syntax: the type or default of a
    /// location, the content of a definition, a side of a relationship.
    syntax_expr,
  };

  kind     : Kind,
  /// the token that opened the structure, for error messages.
  open     : Token,
  vals_base: usize,
  ops_base : usize,
  /// a call is open on the command of the current level. Its target and
  /// arguments are not on `vals`.
  call_open: bool = false,
  /// the node that was produced by closing a call. Checked for unwinding
  /// before the next token is processed.
  pending_cmd: ?*model.Node = null,

  // .item
  /// whether this is a block `{…}` (otherwise: the root of the verse content).
  brace      : bool = false,
  /// the command that was on the level before a block expression `{…}` used it.
  block_expr : ?ContentLevel.Command = null,

  // .arg
  square      : bool = false,
  /// whether the level of the argument (or block) has been pushed. For
  /// arguments, this is done when the first token of the argument is read, so
  /// that empty arguments (`f()`, `f(a,)`) do not exist.
  level_pushed: bool = false,
  /// the first token of the argument if it is an identifier: it may be the
  /// name of the argument.
  pending_name: ?Token = null,
  named       : bool = false,

  // .coll
  is_map      : ?bool = null,
  items       : std.ArrayList(*model.Node) = .empty,
  values      : std.ArrayList(*model.Node) = .empty,
  expect_value: bool = false,

  // .item and .syntax
  /// a block header has just been read: the block's content must start in the
  /// next line.
  need_newline: bool = false,

  // .block_head
  head    : enum {name, start, captures, brace, after_brace} = .start,
  /// the `{` of the block.
  open_brace: Token = undefined,
  captures: std.ArrayList(model.Value.Ast.VarDef) = .empty,
  config  : ?*const model.BlockConfig = null,

  // .prose_block
  /// the index of the block's level in `Impl.levels`.
  level_index: usize = 0,

  // .syntax and .syntax_expr
  /// whether this is an inline argument `[…]`, in which newlines are
  /// whitespace.
  inline_mode: bool = false,

  // .syntax
  /// inside of the flags `{…}` of an item.
  in_flags : bool = false,
  /// the number of `[` of flag lists that are open (`SymbolDefs`).
  flags_depth: u8 = 0,
  /// the index of the syntax in `Interpreter.syntax_registry`.
  variant  : u8 = 0,
  /// the kind of expression that starts at the next operand.
  want     : enum {none, expr, postfix} = .none,
  /// the number of sides of the current line of a relations block that have
  /// been read.
  rel_sides: u8 = 0,
  /// the syntax has asked for a block header, which must follow.
  await_header: bool = false,

  // .syntax_expr
  /// only member accesses and calls are read, operators end the expression
  /// (the sides of a relationship).
  postfix_only: bool = false,
  /// the open call has just received its inline arguments. Only then is a `{`
  /// a block argument; otherwise, it starts flags.
  after_args  : bool = false,
};

lexer      : VerseLexer,
/// the current token: the one that has been lexed last.
tok        : Token,
/// the end of the token before the current one.
prev_end   : model.Cursor,
/// the standard namespace, i.e. the namespace that unprefixed identifiers are
/// resolved in.
ns         : u15,
/// what the lexer is told to expect next.
expect     : VerseLexer.Expect = .operand,
frames     : std.ArrayList(Frame) = .empty,
vals       : std.ArrayList(Val) = .empty,
ops        : std.ArrayList(Op) = .empty,
/// the `.` of a member access: the next token is the member's name.
dot_pending: ?Token = null,
/// the `.` of an enum literal: the next token is the value's name.
enum_dot   : ?Token = null,
/// the next token is the denominator behind a `//`.
expect_denom: bool = false,
/// the `//` that `expect_denom` is for belongs to the literal `num_node`, which
/// takes the denominator. Else it is the operator `ddiv`, whose right operand
/// is the denominator.
denom_merge : bool = false,
/// the width of the indentation of the first line of the content: no line may
/// be less indented.
indent_ref : ?usize = null,
/// the indentation of the line of the most recent token that started a line.
line_indent: []const u8 = "",
/// after a newline that is a concatenation operator: the indentation of the
/// line before it, which the next token is compared to for a warning.
concat_ref : ?[]const u8 = null,
/// the prose parser reads a block header, see `beginBlockHeader()`.
paused     : bool = false,
/// the pause is for a header.
header_active: bool = false,
/// the header has been read: the next token is lexed behind it.
pending_resume: ?model.Cursor = null,
/// what the header that the prose parser reads belongs to.
header_for : enum {block, syntax} = .block,

/// the most recent numeric literal, to which a `// y s` may be appended.
num_node   : ?*model.Node = null,
num_start  : model.Cursor = undefined,
num_suffix : bool = false,
/// the most recent node generated for an identifier, see `symrefNode()`.
symref_cache: ?struct{start: usize, node: *model.Node} = null,
/// the node generated from the most recent suffixed literal. Used to reject
/// `x / y s`.
last_suffixed: ?*model.Node = null,

/// starts parsing at `at`, which is the start of the first token of the content.
/// The content is appended to the current level of `impl`.
pub fn init(impl: *Impl, at: model.Cursor, ns: u15) !VerseParser {
  const start = Token{
    .kind = .end_source, .start = at, .end = at, .space_before = false,
    .line_start = false,
  };
  var ret = VerseParser{
    .lexer = VerseLexer.initAt(impl.intpr(), &impl.lexer.walker, at),
    .tok      = start,
    .prev_end = at,
    .ns       = ns,
  };
  try ret.frames.append(impl.allocator(), .{
    .kind = .item, .open = start, .vals_base = 0, .ops_base = 0,
  });
  return ret;
}

/// lexes the next token. Called by `Parser.advance()` after the previous token
/// has been consumed.
pub fn lexNext(self: *VerseParser, impl: *Impl) model.TokenAt {
  if (self.pending_resume) |at| {
    // behind a block header.
    self.pending_resume = null;
    self.lexer    = VerseLexer.initAt(impl.intpr(), &impl.lexer.walker, at);
    self.prev_end = at;
    self.tok      = .{
      .kind = .end_source, .start = at, .end = at, .space_before = false,
      .line_start = false,
    };
    self.lexer.indent_ref = self.indent_ref;
  }
  self.prev_end = self.tok.end;
  self.tok = if (self.expect_denom) (
    self.lexer.denominator()
  ) else self.lexer.next(self.expect);
  impl.lexer.recent_end = self.tok.end;
  self.checkIndentation(impl);
  return .{.start = self.tok.start, .token = .verse_token};
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

/// no line of the content may be less indented than its first line, including
/// comment-only lines and continuation lines. `\end(…)` and block names that
/// end a swallowing block are exempt, like in prose. The reference becomes the
/// width of a line that is less indented, so that the lines behind it do not
/// repeat the error.
fn checkIndentation(self: *VerseParser, impl: *Impl) void {
  const source = self.lexer.walker.source;
  if (self.lexer.indent_violation) |at| {
    impl.logger().InsufficientIndentation(source.between(at, at));
    self.lexer.indent_violation = null;
    self.indent_ref = at.before_column - 1;
    self.lexer.indent_ref = self.indent_ref;
  }
  const tok = self.tok;
  if (!tok.line_start) return;
  switch (tok.kind) {
    .newline, .end_source => return,
    // a block name of the enclosing prose call.
    .colon => return,
    else => if (self.atEnd()) return,
  }
  const width = tok.indent.len;
  if (self.indent_ref) |ref| {
    if (width < ref) {
      impl.logger().InsufficientIndentation(source.between(tok.start, tok.start));
    } else return;
  }
  self.indent_ref = width;
  self.lexer.indent_ref = width;
}

/// whether the token starts a structure that continues the previous line if
/// the newline in front of it is escaped: a call, an index, a member access or
/// a subtraction.
fn continuesLine(self: *VerseParser, tok: Token) bool {
  return switch (tok.kind) {
    .lparen, .lbracket, .dot, .minus => true,
    .number => self.lexer.text(tok)[0] == '-',
    else => false,
  };
}

pub fn top(self: *VerseParser) *Frame {
  return &self.frames.items[self.frames.items.len - 1];
}

fn posOf(self: *VerseParser, tok: Token) model.Position {
  return self.lexer.walker.source.between(tok.start, tok.end);
}

/// whether the current token is the `ns end` of the `\end(…)` command.
fn atEnd(self: *VerseParser) bool {
  if (self.tok.kind != .ns_identifier) return false;
  const nslen = std.unicode.utf8CodepointSequenceLength(self.tok.ns)
    catch return false;
  return std.mem.eql(u8, self.lexer.text(self.tok)[nslen..], "end") and
    self.lexer.cur == '(';
}

fn exprEmpty(self: *VerseParser, f: *const Frame) bool {
  return !f.call_open and f.pending_name == null and
    f.pending_cmd == null and self.vals.items.len == f.vals_base and
    self.ops.items.len == f.ops_base;
}

fn startsOperand(kind: VerseLexer.Kind) bool {
  return switch (kind) {
    .number, .string, .identifier, .ns_identifier, .dot, .minus, .bang,
    .lparen, .lbracket, .lbrace => true,
    else => false,
  };
}

fn isLexError(kind: VerseLexer.Kind) bool {
  return switch (kind) {
    .illegal_code_point, .illegal_ns_char, .unterminated_string,
    .invalid_escape, .illegal_dot_after_number, .missing_suffix => true,
    else => false,
  };
}

fn reportLexError(self: *VerseParser, impl: *Impl, tok: Token) void {
  const pos = self.posOf(tok);
  const logger = impl.logger();
  switch (tok.kind) {
    .illegal_code_point       => logger.IllegalCodePoint(pos),
    .illegal_ns_char          => logger.VerseIllegalNsChar(pos),
    .unterminated_string      => logger.VerseUnterminatedString(pos),
    .invalid_escape           => logger.VerseInvalidEscape(pos),
    .illegal_dot_after_number => logger.VerseDotAfterNumber(pos),
    .missing_suffix           => logger.VerseMissingSuffix(pos),
    else => unreachable,
  }
}

fn unexpected(self: *VerseParser, impl: *Impl, tok: Token) void {
  impl.logger().VerseUnexpectedToken(self.posOf(tok));
}

fn pushVal(self: *VerseParser, impl: *Impl, node: *model.Node) !void {
  try self.vals.append(impl.allocator(), .{.node = node});
}

fn pushPoison(self: *VerseParser, impl: *Impl, tok: Token) !void {
  try self.pushVal(impl, try impl.intpr().node_gen.poison(self.posOf(tok)));
}

/// `true`, `false` and `null` are keywords, they cannot be used where an
/// identifier is required.
fn checkName(self: *VerseParser, impl: *Impl, tok: Token) void {
  if (self.lexer.isKeyword(tok)) {
    impl.logger().VerseKeywordAsName(self.posOf(tok));
  }
}

/// the node that references the symbol that the identifier token names. The
/// highlighter needs the node that is part of the tree, so a node is reused for
/// the same token.
fn symrefNode(self: *VerseParser, impl: *Impl, tok: Token) !*model.Node {
  if (self.symref_cache) |cached| {
    if (cached.start == tok.start.byte_offset) return cached.node;
  }
  const pos = self.posOf(tok);
  const node = if (tok.kind == .ns_identifier) blk: {
    const nslen: u3 = @intCast(
      std.unicode.utf8CodepointSequenceLength(tok.ns) catch unreachable);
    const ns = impl.intpr().command_characters.get(tok.ns).?;
    break :blk try impl.intpr().resolveSymbol(
      pos, ns, nslen, self.lexer.text(tok)[nslen..]);
  } else try impl.intpr().resolveSymbol(
    pos, self.ns, 0, self.lexer.text(tok));
  self.symref_cache = .{.start = tok.start.byte_offset, .node = node};
  return node;
}

/// resolves an identifier token and pushes the symbol reference as operand. The
/// keywords `true`, `false` and `null` become their values.
fn pushSymref(self: *VerseParser, impl: *Impl, tok: Token) !void {
  if (self.lexer.isKeyword(tok)) return self.pushKeyword(impl, tok);
  try self.pushVal(impl, try self.symrefNode(impl, tok));
}

// ---------------------------------------------------------------------------
// highlighting
// ---------------------------------------------------------------------------

pub const Highlight = struct {
  role: Parser.SyntaxItem.Role,
  /// for symbol references that are not known yet.
  ref : ?Parser.SyntaxItem.Ref = null,
};

/// whether the token, which has just been pushed, is the first one of an
/// argument and may thus turn out to be the name of the argument. Its role
/// depends on the next token.
pub fn mayBeArgName(self: *VerseParser, tok: Token) bool {
  const f = self.top();
  const name = f.pending_name orelse return false;
  return name.start.byte_offset == tok.start.byte_offset;
}

/// whether the argument that is read has been given a name.
pub fn argIsNamed(self: *VerseParser) bool {
  return self.top().named;
}

/// the role of the token for highlighting. Must be called right after the token
/// has been pushed, since it depends on the state of the parser. `after_dot` is
/// whether the previous token was a `.`.
pub fn highlight(
  self     : *VerseParser,
  impl     : *Impl,
  tok      : Token,
  after_dot: bool,
) !Highlight {
  switch (tok.kind) {
    .identifier, .ns_identifier => {
      if (self.lexer.isKeyword(tok)) return .{.role = .keyword};
      // member names and enum values
      if (after_dot) return .{.role = .tag};
      const f = self.top();
      switch (f.kind) {
        .syntax => return .{.role = .tag},
        .block_head => return .{
          .role = if (f.head == .start) .tag else .plain_ref,
        },
        else => {},
      }
      if (
        tok.kind == .ns_identifier and
        impl.intpr().command_characters.get(tok.ns) == null
      ) return .{.role = .plain_ref};
      const node = try self.symrefNode(impl, tok);
      switch (node.data) {
        .resolved_symref => |*rs| {
          const role = Parser.SyntaxItem.symRole(rs.sym);
          // variables are not highlighted.
          return .{.role = if (role == .symref) .plain_ref else role};
        },
        // symbols that are not known yet may be resolved later, e.g. forward
        // references in `declare`.
        .unresolved_symref => |*us| return .{
          .role = .plain_ref,
          .ref  = .{
            .node = node, .ns = us.ns, .name = us.name, .verse = true,
          },
        },
        else => return .{.role = .plain_ref},
      }
    },
    .number, .suffix => return .{.role = .number},
    .string => return .{.role = .string},
    .newline, .end_source, .illegal_code_point, .illegal_ns_char,
    .unterminated_string, .invalid_escape, .illegal_dot_after_number,
    .missing_suffix => return .{.role = .text},
    else => return .{.role = .special},
  }
}

// ---------------------------------------------------------------------------
// the main loop
// ---------------------------------------------------------------------------

/// pushes the current token. Returns false, like `Impl.push()`, since the
/// parsing of the source is never finished by verse.
pub fn push(self: *VerseParser, impl: *Impl) Error!bool {
  // the header has just ended while the prose parser was processing a token:
  // that token is discarded.
  if (self.pending_resume != null) return false;
  while (true) {
    const tok = self.tok;
    // the verse content ends where the enclosing call continues with a block
    // name: a line that starts with a colon, behind an unescaped newline.
    const at_block_name = tok.kind == .colon and tok.line_start and
      impl.lexer.colons_disabled_at == null and self.frames.items.len == 1 and
      self.expect == .operand and self.exprEmpty(self.top());
    if (tok.kind == .end_source or self.atEnd() or at_block_name) {
      if (try self.finish(impl, at_block_name)) return false;
      continue;
    }
    if (try self.step(impl, tok)) return false;
    if (self.paused) return false;
  }
}

/// processes the token. Returns true if it has been consumed.
fn step(self: *VerseParser, impl: *Impl, tok: Token) Error!bool {
  if (tok.kind != .newline) {
    if (self.concat_ref) |ref| {
      // the first token of the line behind a newline concatenation.
      self.concat_ref = null;
      if (
        impl.warn_loud and tok.line_start and self.continuesLine(tok) and
        !std.mem.endsWith(u8, ref, tok.indent)
      ) impl.logger().SuspiciousNewlineConcatenation(self.posOf(tok));
    }
    if (tok.line_start) self.line_indent = tok.indent;
  }
  if (self.expect_denom) {
    self.expect_denom = false;
    self.expect = .operator;
    switch (tok.kind) {
      .number, .suffix => if (self.denom_merge) {
        const node = self.num_node.?;
        const source = self.lexer.walker.source;
        node.data.literal.content =
          source.content[self.num_start.byte_offset..tok.end.byte_offset];
        node.pos = source.between(self.num_start, tok.end);
        self.num_suffix    = true;
        self.last_suffixed = node;
      } else {
        // a suffix alone stands for a number 1 with that suffix.
        const content = if (tok.kind == .number) self.lexer.text(tok) else (
          try impl.allocator().print("1{s}", .{self.lexer.text(tok)})
        );
        const node = (
          try impl.intpr().node_gen.literal(self.posOf(tok), .text, content)
        ).node();
        try self.pushVal(impl, node);
      },
      else => {
        if (isLexError(tok.kind)) self.reportLexError(impl, tok)
        else self.unexpected(impl, tok);
        // the operator needs its right operand.
        if (!self.denom_merge) try self.pushPoison(impl, tok);
      },
    }
    return true;
  }
  if (self.dot_pending) |_| {
    self.dot_pending = null;
    self.expect      = .operator;
    if (tok.kind != .identifier) {
      self.unexpected(impl, tok);
      return false;
    }
    const subject = self.vals.pop().?.node;
    const name = try impl.intpr().node_gen.literal(
      self.posOf(tok), .text, self.lexer.text(tok));
    const access = try impl.intpr().node_gen.uAccess(
      subject.pos.span(name.node().pos), subject, name.node(), self.ns);
    try self.pushVal(impl, access.node());
    return true;
  }
  if (self.enum_dot) |dot| {
    self.enum_dot = null;
    self.expect   = .operator;
    switch (tok.kind) {
      .identifier, .string => {
        const name = if (tok.kind == .string) (
          try impl.allocator().dupe(u8, self.lexer.stringContent())
        ) else self.lexer.text(tok);
        const lit = try impl.intpr().node_gen.literal(
          self.posOf(dot).span(self.posOf(tok)), .enum_literal, name);
        try self.pushVal(impl, lit.node());
        return true;
      },
      else => {
        self.unexpected(impl, tok);
        try self.pushPoison(impl, tok);
        return false;
      },
    }
  }
  if (isLexError(tok.kind)) {
    self.reportLexError(impl, tok);
    return true;
  }
  if (self.top().need_newline) {
    self.top().need_newline = false;
    if (tok.kind != .newline) self.unexpected(impl, tok);
  }
  switch (self.top().kind) {
    .block_head => return self.blockHeadToken(impl, tok),
    .syntax     => return self.syntaxToken(impl, tok),
    else        => {},
  }
  return if (self.expect == .operand) (
    try self.operandToken(impl, tok)
  ) else try self.operatorToken(impl, tok);
}

// ---------------------------------------------------------------------------
// operands
// ---------------------------------------------------------------------------

fn operandToken(self: *VerseParser, impl: *Impl, tok: Token) Error!bool {
  var f = self.top();
  if (f.kind == .syntax_expr and isTerminator(f, tok, true)) {
    if (!self.exprEmpty(f)) {
      // an operand is missing.
      self.unexpected(impl, tok);
      try self.pushPoison(impl, tok);
    }
    try self.endSyntaxExpr(impl);
    return false;
  }
  if (f.kind == .arg and !f.level_pushed and startsOperand(tok.kind)) {
    try impl.pushLevel(impl.curLevel().fullast);
    f = self.top();
    f.level_pushed = true;
  }
  const alloc = impl.allocator();
  const gen   = impl.intpr().node_gen;
  switch (tok.kind) {
    .number => {
      const node = (try gen.literal(
        self.posOf(tok), .text, self.lexer.text(tok))).node();
      try self.pushVal(impl, node);
      self.num_node   = node;
      self.num_start  = tok.start;
      self.num_suffix = self.lexer.suffix_text.len > 0;
      if (self.num_suffix) self.last_suffixed = node;
      self.expect = .operator;
      return true;
    },
    .string => {
      const content = try alloc.dupe(u8, self.lexer.stringContent());
      const lit = try gen.literal(self.posOf(tok), .text, content);
      lit.verse = true;
      try self.pushVal(impl, lit.node());
      self.expect = .operator;
      return true;
    },
    .identifier => {
      if (f.kind == .arg and !f.named and self.exprEmpty(f)) {
        // this may be the name of the argument.
        f.pending_name = tok;
      } else try self.pushSymref(impl, tok);
      self.expect = .operator;
      return true;
    },
    .ns_identifier => {
      try self.pushSymref(impl, tok);
      self.expect = .operator;
      return true;
    },
    .dot => {
      self.enum_dot = tok;
      self.expect   = .operator;
      return true;
    },
    .minus => {
      try self.ops.append(alloc, .{.kind = .neg, .pos = self.posOf(tok)});
      return true;
    },
    .bang => {
      try self.ops.append(alloc, .{.kind = .not, .pos = self.posOf(tok)});
      return true;
    },
    .lparen => {
      try self.frames.append(alloc, .{
        .kind = .group, .open = tok, .vals_base = self.vals.items.len,
        .ops_base = self.ops.items.len,
      });
      return true;
    },
    .lbracket => {
      try self.frames.append(alloc, .{
        .kind = .coll, .open = tok, .vals_base = self.vals.items.len,
        .ops_base = self.ops.items.len,
      });
      return true;
    },
    .lbrace => {
      try self.startBlockExpr(impl, tok);
      return false;
    },
    .newline => {
      switch (f.kind) {
        .item => if (self.exprEmpty(f)) {
          if (tok.blank_lines > 0) {
            try impl.curLevel().pushParagraph(
              impl.intpr(), tok.blank_lines + 1);
          }
          return true;
        },
        .assign => {},
        else => return true,
      }
      // an operand is missing.
      self.unexpected(impl, tok);
      try self.pushPoison(impl, tok);
      self.expect = .operator;
      return false;
    },
    .colon => {
      if (
        f.kind == .coll and f.is_map == null and f.items.items.len == 0 and
        self.exprEmpty(f)
      ) {
        // `[:]`
        f.is_map = true;
        self.expect = .operator;
      } else self.unexpected(impl, tok);
      return true;
    },
    .rparen, .rbracket, .rbrace, .comma => {
      if (!self.exprEmpty(f)) {
        // an operand is missing.
        self.unexpected(impl, tok);
        try self.pushPoison(impl, tok);
      }
      self.expect = .operator;
      return false;
    },
    else => {
      self.unexpected(impl, tok);
      return true;
    },
  }
}

/// `true`, `false` and `null`.
fn pushKeyword(self: *VerseParser, impl: *Impl, tok: Token) !void {
  const pos = self.posOf(tok);
  const t   = self.lexer.text(tok);
  if (std.mem.eql(u8, t, "null")) {
    try self.pushVal(impl, try impl.intpr().node_gen.@"void"(pos));
    return;
  }
  const index: usize = if (std.mem.eql(u8, t, "true")) 1 else 0;
  if (!impl.intpr().ctx.types().system_loaded) {
    // while system.ny is processed, the type Bool is not known to the
    // interpreter yet. The call `Bool(true)` finds it as soon as it is
    // declared.
    const gen = impl.intpr().node_gen;
    const target = try impl.intpr().resolveSymbol(pos, self.ns, 0, "Bool");
    const args = try impl.allocator().dupe(
      model.Node.UnresolvedCall.ProtoArg, &.{.{
        .kind    = .position,
        .content = (try gen.literal(pos, .text, t)).node(),
        .had_explicit_block_config = false,
      }});
    try self.pushVal(impl, (try gen.uCall(pos, .{
      .target = target, .proto_args = args, .first_block_arg = 1,
    })).node());
    return;
  }
  const value = try impl.intpr().ctx.values.@"enum"(
    pos, &impl.intpr().ctx.types().system.boolean.named.data.@"enum", index);
  try self.pushVal(impl, try impl.intpr().genValueNode(value.value()));
}

/// a block at an operand position: a call of `\block`.
fn startBlockExpr(self: *VerseParser, impl: *Impl, tok: Token) !void {
  const lvl   = impl.curLevel();
  const saved = lvl.command;
  const block = try impl.intpr().resolveSymbol(self.posOf(tok), 0, 0, "block");
  self.startCommand(impl, block);
  try impl.startCall();
  try self.frames.append(impl.allocator(), .{
    .kind = .block_head, .open = tok, .vals_base = self.vals.items.len,
    .ops_base = self.ops.items.len, .block_expr = saved,
  });
  try self.commitBlock(impl, null, null, .{});
}

// ---------------------------------------------------------------------------
// operators
// ---------------------------------------------------------------------------

fn binaryOp(kind: VerseLexer.Kind, pos: model.Position) ?Op {
  return switch (kind) {
    .plus  => .{.kind = .add, .pos = pos},
    .minus => .{.kind = .sub, .pos = pos},
    .star  => .{.kind = .mul, .pos = pos},
    .slash => .{.kind = .div, .pos = pos},
    .amp   => .{.kind = .amp, .pos = pos},
    .ampamp   => .{.kind = .bool_op, .func = "and", .pos = pos},
    .pipepipe => .{.kind = .bool_op, .func = "or",  .pos = pos},
    .caret    => .{.kind = .bool_op, .func = "xor", .pos = pos},
    .eqeq  => .{.kind = .cmp, .cmp = .eq,  .pos = pos},
    .neq   => .{.kind = .cmp, .cmp = .neq, .pos = pos},
    .lt    => .{.kind = .cmp, .cmp = .lt,  .pos = pos},
    .gt    => .{.kind = .cmp, .cmp = .gt,  .pos = pos},
    .lte   => .{.kind = .cmp, .cmp = .lte, .pos = pos},
    .gte   => .{.kind = .cmp, .cmp = .gte, .pos = pos},
    else   => null,
  };
}

/// whether the token continues the open call of the frame.
fn isSuffix(impl: *Impl, f: *const Frame, tok: Token) bool {
  return switch (tok.kind) {
    .lbracket => impl.curLevel().command.locationsParam() != null,
    .lbrace, .pipe => f.kind != .syntax_expr or f.after_args,
    .tilde => f.kind != .syntax_expr,
    .colon => f.kind != .coll,
    else => false,
  };
}

/// whether the token ends the expression in special syntax.
fn isTerminator(f: *const Frame, tok: Token, operand: bool) bool {
  return switch (tok.kind) {
    .semicolon, .assign, .comma, .rparen, .rbracket, .rbrace => true,
    .newline => !f.inline_mode,
    .lbrace, .pipe => !operand and !f.after_args,
    .colon => !operand and !f.call_open,
    .plus, .minus, .star, .slash, .amp, .ampamp, .pipepipe, .caret, .eqeq, .neq,
    .lt, .gt, .lte, .gte, .dslash => f.postfix_only,
    else => false,
  };
}

fn operatorToken(self: *VerseParser, impl: *Impl, tok: Token) Error!bool {
  var f = self.top();
  if (f.pending_name) |name| {
    if (tok.kind == .assign or tok.kind == .colon_assign) {
      f.pending_name = null;
      f.named        = true;
      self.checkName(impl, name);
      const parent = &impl.levels.items[impl.levels.items.len - 2];
      try parent.command.pushName(
        self.posOf(name), self.lexer.text(name), tok.kind == .colon_assign,
        .flow);
      self.expect = .operand;
      return true;
    }
    f.pending_name = null;
    try self.pushSymref(impl, name);
    return false;
  }
  if (f.call_open and !isSuffix(impl, f, tok)) {
    try self.shiftCall(impl);
    return false;
  }
  if (f.pending_cmd) |node| {
    try self.checkPending(impl, node, tok);
    f = self.top();
    f.pending_cmd = null;
  }
  if (f.kind == .syntax_expr and isTerminator(f, tok, false)) {
    try self.endSyntaxExpr(impl);
    return false;
  }
  if (!f.call_open and self.vals.items.len == f.vals_base) {
    // there is no operand that the token could continue.
    switch (tok.kind) {
      .dot, .dslash, .lparen, .lbracket, .lbrace, .pipe, .tilde, .plus, .minus,
      .star, .slash, .amp, .ampamp, .pipepipe, .caret, .eqeq, .neq, .lt, .gt, .lte,
      .gte => {
        self.unexpected(impl, tok);
        self.expect = .operand;
        return true;
      },
      else => {},
    }
  }
  if (binaryOp(tok.kind, self.posOf(tok))) |op| {
    try self.pushOp(impl, op);
    self.expect = .operand;
    return true;
  }
  switch (tok.kind) {
    .dot => {
      self.dot_pending = tok;
      return true;
    },
    // `//` has the precedence of `/`. If the left operand is a number without
    // suffix that no operator of that precedence has been applied to, they
    // form a literal. Else it divides the left operand by the denominator.
    .dslash => {
      const op = Op{.kind = .ddiv, .pos = self.posOf(tok)};
      const binds_left = self.ops.items.len > f.ops_base and
        self.ops.items[self.ops.items.len - 1].prec() >= op.prec();
      self.denom_merge = (
        self.num_node != null and !self.num_suffix and !binds_left and
        self.vals.items.len > f.vals_base and
        self.vals.items[self.vals.items.len - 1].node == self.num_node.?
      );
      if (!self.denom_merge) try self.pushOp(impl, op);
      self.expect_denom = true;
      return true;
    },
    .lparen => {
      const subject = self.vals.pop().?.node;
      self.startCommand(impl, subject);
      try impl.startCall();
      self.top().call_open = true;
      try self.pushArgFrame(impl, tok, false);
      return true;
    },
    .lbracket => {
      if (f.call_open) {
        try self.startInlineSyntax(impl, tok);
        return true;
      }
      const subject = self.vals.items[self.vals.items.len - 1].node;
      _ = self.vals.pop();
      if (try impl.bracketStartsLocations(subject)) {
        self.startCommand(impl, subject);
        try impl.startCall();
        self.top().call_open = true;
        try self.startInlineSyntax(impl, tok);
      } else {
        const name = try impl.intpr().node_gen.literal(
          self.posOf(tok), .text, Resolver.getter_name);
        const access = try impl.intpr().node_gen.uAccess(
          subject.pos, subject, name.node(), self.ns);
        self.startCommand(impl, access.node());
        try impl.curLevel().command.startUnresolvedCall(impl.intpr());
        self.top().call_open = true;
        try self.pushArgFrame(impl, tok, true);
      }
      return true;
    },
    .lbrace, .pipe => {
      if (!f.call_open) {
        const subject = self.vals.pop().?.node;
        self.startCommand(impl, subject);
        try impl.startCall();
        self.top().call_open = true;
      }
      try self.frames.append(impl.allocator(), .{
        .kind = .block_head, .open = tok, .vals_base = self.vals.items.len,
        .ops_base = self.ops.items.len,
      });
      try self.commitBlock(impl, null, null, .{
        .explicit_header = tok.kind == .pipe,
      });
      return false;
    },
    .tilde => {
      // `~{` starts a sorter block.
      if (!f.call_open) {
        const subject = self.vals.pop().?.node;
        self.startCommand(impl, subject);
        try impl.startCall();
        self.top().call_open = true;
      }
      try self.frames.append(impl.allocator(), .{
        .kind = .block_head, .open = tok, .vals_base = self.vals.items.len,
        .ops_base = self.ops.items.len,
      });
      try self.commitBlock(impl, null, null, .{.sorter = true});
      return true;
    },
    .colon => {
      if (f.kind == .coll) return self.collSeparator(impl, tok);
      if (!f.call_open) {
        self.unexpected(impl, tok);
        return true;
      }
      try self.frames.append(impl.allocator(), .{
        .kind = .block_head, .open = tok, .vals_base = self.vals.items.len,
        .ops_base = self.ops.items.len, .head = .name,
      });
      return true;
    },
    .assign => {
      if (f.kind == .assign) {
        // `a = b = c`
        impl.logger().VerseNonAssociative(self.posOf(tok));
        return true;
      }
      if (f.kind != .item) {
        self.unexpected(impl, tok);
        return true;
      }
      try self.startAssignment(impl, tok);
      return true;
    },
    .comma => return self.comma(impl, tok),
    .rparen, .rbracket, .rbrace => return self.closer(impl, tok),
    .newline => {
      if (f.kind == .item or f.kind == .assign) {
        self.concat_ref = if (tok.blank_lines == 0) self.line_indent else null;
      }
      switch (f.kind) {
        .item => {
          try self.finishItem(impl);
          self.expect = .operand;
          return false;
        },
        .assign => {
          try self.closeFrame(impl, false);
          self.expect = .operand;
          return false;
        },
        else => return true,
      }
    },
    else => {
      self.unexpected(impl, tok);
      return true;
    },
  }
}

/// pushes a binary operator, reducing the operators that bind stronger first.
fn pushOp(self: *VerseParser, impl: *Impl, op: Op) !void {
  const base = self.top().ops_base;
  while (self.ops.items.len > base) {
    const prev = self.ops.items[self.ops.items.len - 1];
    if (prev.prec() < op.prec()) break;
    if (op.kind == .cmp and prev.kind == .cmp) {
      // comparisons are not associative.
      impl.logger().VerseNonAssociative(op.pos);
    }
    try self.reduceTop(impl);
  }
  try self.ops.append(impl.allocator(), op);
}

/// applies the topmost operator to the topmost operands.
fn reduceTop(self: *VerseParser, impl: *Impl) !void {
  const op    = self.ops.pop().?;
  const gen   = impl.intpr().node_gen;
  const alloc = impl.allocator();
  if (op.kind == .neg) {
    const operand   = self.vals.pop().?.node;
    const minus_one = (try gen.literal(op.pos, .text, "-1")).node();
    try self.pushVal(
      impl, try self.intrinsic(impl, .mult, &.{operand, minus_one}));
    return;
  }
  if (op.kind == .not) {
    const operand = self.vals.pop().?.node;
    try self.pushVal(impl, try self.boolCall(impl, op, "not", &.{operand}));
    return;
  }
  const rhs_val = self.vals.pop().?;
  const lhs_val = self.vals.pop().?;
  const rhs = rhs_val.node;
  const lhs = lhs_val.node;
  var res: Val = undefined;
  switch (op.kind) {
    .neg, .not => unreachable,
    .bool_op => res = .{
      .node = try self.boolCall(impl, op, op.func, &.{lhs, rhs}),
    },
    .amp => {
      if (lhs_val.chain) {
        const old   = lhs.data.concat.items;
        const items = try alloc.alloc(*model.Node, old.len + 1);
        @memcpy(items[0..old.len], old);
        items[old.len] = rhs;
        lhs.data.concat.items = items;
        lhs.pos = lhs.pos.span(rhs.pos);
        res = .{.node = lhs, .chain = true};
      } else {
        const items = try alloc.dupe(*model.Node, &.{lhs, rhs});
        res = .{
          .node  = (try gen.concat(lhs.pos.span(rhs.pos), items)).node(),
          .chain = true,
        };
      }
    },
    .add, .mul => {
      const kind: model.Node.IntrinsicOp.Kind =
        if (op.kind == .add) .add else .mult;
      if (
        lhs_val.chain and lhs.data == .intrinsic_op and
        lhs.data.intrinsic_op.kind == kind
      ) {
        const old      = lhs.data.intrinsic_op.operands;
        const operands = try alloc.alloc(*model.Node, old.len + 1);
        @memcpy(operands[0..old.len], old);
        operands[old.len] = rhs;
        lhs.data.intrinsic_op.operands = operands;
        lhs.pos = lhs.pos.span(rhs.pos);
        res = .{.node = lhs, .chain = true};
      } else {
        res = .{
          .node  = try self.intrinsic(impl, kind, &.{lhs, rhs}),
          .chain = true,
        };
      }
    },
    .sub => res = .{.node = try self.intrinsic(impl, .sub, &.{lhs, rhs})},
    .ddiv => res = .{.node = try self.intrinsic(impl, .div, &.{lhs, rhs})},
    .div => {
      if (self.last_suffixed == rhs) {
        // `x / y s` is a syntax error, since it could be read as `(x / y) s`.
        impl.logger().VerseDivisionBySuffixedLiteral(rhs.pos);
      }
      res = .{.node = try self.intrinsic(impl, .div, &.{lhs, rhs})};
    },
    .cmp => res = .{.node = try self.intrinsic(impl, op.cmp, &.{lhs, rhs})},
  }
  try self.vals.append(alloc, res);
}

/// a call of the function `name` in the namespace of `Bool`.
fn boolCall(
  self    : *VerseParser,
  impl    : *Impl,
  op      : Op,
  name    : []const u8,
  operands: []const *model.Node,
) !*model.Node {
  _ = self;
  const intpr = impl.intpr();
  const args  = try impl.allocator().alloc(
    model.Node.UnresolvedCall.ProtoArg, operands.len);
  for (operands, args) |node, *arg| arg.* = .{
    .kind = .position, .content = node, .had_explicit_block_config = false,
  };
  const pos = op.pos.span(operands[0].pos).span(operands[operands.len - 1].pos);
  return try intpr.typeFuncCall(
    pos, intpr.ctx.types().system.boolean, name, args);
}

fn intrinsic(
  self    : *VerseParser,
  impl    : *Impl,
  kind    : model.Node.IntrinsicOp.Kind,
  operands: []const *model.Node,
) !*model.Node {
  _ = self;
  const ops = try impl.allocator().dupe(*model.Node, operands);
  return (try impl.intpr().node_gen.intrinsicOp(
    ops[0].pos.span(ops[ops.len - 1].pos), kind, ops, null, null)).node();
}

// ---------------------------------------------------------------------------
// calls
// ---------------------------------------------------------------------------

/// starts a command on the current level for a call on `target`.
fn startCommand(self: *VerseParser, impl: *Impl, target: *model.Node) void {
  impl.curLevel().command = .{
    .start      = target.pos.start,
    .ns         = self.ns,
    .info       = .{.unknown = target},
    .cur_cursor = undefined,
  };
}

/// closes the open call of the current frame. The result becomes an operand.
fn shiftCall(self: *VerseParser, impl: *Impl) !void {
  const lvl = impl.curLevel();
  try lvl.command.shift(
    impl.intpr(), impl.source(), self.prev_end, lvl.fullast);
  const node = lvl.command.info.unknown;
  try self.pushVal(impl, node);
  const f = self.top();
  f.call_open   = false;
  f.after_args  = false;
  f.pending_cmd = node;
}

/// the result of a call may need outside action before the parser can go on, see
/// `Impl.importCheck`.
fn checkPending(
  self: *VerseParser,
  impl: *Impl,
  node: *model.Node,
  tok : Token,
) !void {
  const lvl = impl.curLevel();
  if (lvl.command.info != .unknown or lvl.command.info.unknown != node) return;
  try impl.importCheck(tok.kind == .lparen or tok.kind == .lbrace);
  if (self.vals.items.len > 0) {
    self.vals.items[self.vals.items.len - 1].node = lvl.command.info.unknown;
  }
}

fn pushArgFrame(
  self  : *VerseParser,
  impl  : *Impl,
  tok   : Token,
  square: bool,
) !void {
  try self.frames.append(impl.allocator(), .{
    .kind = .arg, .open = tok, .vals_base = self.vals.items.len,
    .ops_base = self.ops.items.len, .square = square,
  });
  self.expect = .operand;
}

/// `: name`, `{` or `|` after a call target: starts the argument that the block
/// is mapped to. Pushes the level of the block.
fn commitBlock(
  self     : *VerseParser,
  impl     : *Impl,
  name     : ?BlockName,
  name_expr: ?*model.Node,
  mode     : struct {
    /// the block has captures, so it has a header of its own.
    explicit_header: bool = false,
    /// the block is a sorter block, given with `~`.
    sorter: bool = false,
  },
) !void {
  const f      = self.top();
  const parent = impl.curLevel();
  var is_sorter = false;
  if (name) |n| {
    try parent.command.pushName(n.pos, n.name, false, .block_no_config);
  } else if (name_expr) |node| {
    try parent.command.pushNameExpr(node, false);
  } else if (mode.sorter) {
    is_sorter = try parent.command.pushSorter(self.posOf(f.open));
  } else is_sorter = try parent.command.pushPrimary(
    self.posOf(f.open), false, mode.explicit_header);
  const fullast =
    if (parent.command.choseFrameRootParam()) false else parent.fullast;
  const config = parent.implicitBlockConfig();
  try impl.pushLevel(fullast);
  impl.curLevel().sorter = is_sorter;
  const nf = self.top();
  nf.level_pushed = true;
  nf.config       = config;
  nf.head         = .start;
}

fn blockHeadToken(self: *VerseParser, impl: *Impl, tok: Token) !bool {
  const f = self.top();
  switch (f.head) {
    .name => {
      if (tok.kind == .lparen) {
        // the name is the result of an expression. It is read in a level of
        // its own, since the expression may contain calls.
        try impl.pushLevel(impl.curLevel().fullast);
        try self.frames.append(impl.allocator(), .{
          .kind = .name_expr, .open = tok, .vals_base = self.vals.items.len,
          .ops_base = self.ops.items.len, .level_pushed = true,
        });
        self.expect = .operand;
        return true;
      }
      if (tok.kind != .identifier) {
        impl.logger().VerseNotImplemented(self.posOf(tok));
        _ = self.frames.pop();
        self.expect = .operator;
        return true;
      }
      self.checkName(impl, tok);
      const name = BlockName{
        .pos  = self.posOf(f.open).span(self.posOf(tok)),
        .name = self.lexer.text(tok),
      };
      try self.commitBlock(impl, name, null, .{});
      return true;
    },
    .start, .brace => switch (tok.kind) {
      .pipe => if (f.head == .start) {
        f.head = .captures;
        return true;
      },
      .lbrace => {
        f.head       = .after_brace;
        f.open_brace = tok;
        return true;
      },
      else => {},
    },
    .after_brace => {
      if (tok.kind == .lt) {
        try self.beginBlockHeader(impl, tok);
        return true;
      }
      // the block has no header: its content starts.
      _ = try self.openBrace(impl, f.open_brace, f.open_brace.end);
      return false;
    },
    .captures => switch (tok.kind) {
      .identifier => {
        self.checkName(impl, tok);
        try f.captures.append(impl.allocator(), .{
          .ns   = self.ns,
          // this will become a variable name, which must be global
          .name = try impl.intpr().ctx.global().dupe(
            u8, self.lexer.text(tok)),
          .pos  = self.posOf(tok),
        });
        return true;
      },
      .comma => return true,
      .pipe => {
        f.head = .brace;
        return true;
      },
      else => {},
    },
  }
  // anything else: the block is missing.
  impl.logger().VerseExpectedBlock(self.posOf(tok));
  try self.dropBlockHead(impl);
  return false;
}

/// removes the topmost frame, which is a block head, together with its level.
fn dropBlockHead(self: *VerseParser, impl: *Impl) !void {
  const fr = self.frames.pop().?;
  if (fr.level_pushed) try impl.leaveLevel();
  if (fr.block_expr) |saved| impl.curLevel().command = saved;
  self.expect = .operator;
}

/// opens the block whose head is the topmost frame. `after` is the first
/// position behind its `{` and header.
fn openBrace(
  self : *VerseParser,
  impl : *Impl,
  tok  : Token,
  after: model.Cursor,
) !bool {
  const f = self.top();
  if (f.config) |c| try impl.applyBlockConfig(self.posOf(tok), c);
  impl.curLevel().capture = f.captures.items;
  f.open      = tok;
  f.vals_base = self.vals.items.len;
  f.ops_base  = self.ops.items.len;
  if (f.config) |c| if (c.prose != null) {
    // the prose parser reads the block.
    f.kind        = .prose_block;
    f.level_index = impl.levels.items.len - 1;
    self.paused   = true;
    impl.in_verse = false;
    try impl.lexer.beginHostedBlock(after);
    impl.state = .start;
    return true;
  };
  if (f.config) |c| if (c.syntax) |syntax| {
    f.kind    = .syntax;
    f.variant = @intCast(syntax.index);
    f.want    = if (syntax.index == 2) .postfix else .none;
    // the syntax is read in the block's own level.
    self.expect = .operand;
    return true;
  };
  f.kind      = .item;
  f.brace     = true;
  self.expect = .operand;
  return true;
}

// ---------------------------------------------------------------------------
// special syntaxes
// ---------------------------------------------------------------------------

/// starts the inline locations argument `[…]` of the open call. It is mapped to
/// the first parameter that uses the locations syntax, and its content is given
/// to that syntax. See `Impl.startInlineLocations`.
fn startInlineSyntax(self: *VerseParser, impl: *Impl, tok: Token) !void {
  const pos = self.posOf(tok);
  {
    const parent = impl.curLevel();
    if (parent.command.locationsParam()) |name| {
      try parent.command.pushName(pos, name, false, .block_no_config);
    } else {
      impl.logger().NoInlineLocationsParameter(pos);
      parent.command.cur_cursor = .failed;
    }
  }
  const fullast = blk: {
    const parent = impl.curLevel();
    break :blk if (parent.command.choseFrameRootParam()) false else parent.fullast;
  };
  try impl.pushLevel(fullast);
  const parent = &impl.levels.items[impl.levels.items.len - 2];
  const lvl    = impl.curLevel();
  lvl.syntax_inline = true;
  if (parent.implicitBlockConfig()) |c| try impl.applyBlockConfig(pos, c);
  if (lvl.syntax_proc == null) {
    // the argument cannot be mapped. we still parse its content as locations
    // to skip it.
    lvl.syntax_proc =
      try impl.intpr().syntax_registry[0].init(impl.intpr(), impl.source());
  }
  lvl.syntax_proc.?.inline_mode = true;
  const variant: u8 = if (lvl.block_config) |c| (
    if (c.syntax) |s| @intCast(s.index) else 0
  ) else 0;
  try self.frames.append(impl.allocator(), .{
    .kind = .syntax, .open = tok, .vals_base = self.vals.items.len,
    .ops_base = self.ops.items.len, .level_pushed = true, .inline_mode = true,
    .variant = variant, .want = if (variant == 2) .postfix else .none,
  });
  self.expect = .operand;
}

/// the header of a block `{<…>`: the prose parser reads it, using its own
/// header states, and tells the verse parser when it is done.
fn beginBlockHeader(self: *VerseParser, impl: *Impl, tok: Token) !void {
  self.paused        = true;
  self.header_active = true;
  self.header_for    = .block;
  impl.lexer.resumeAtHeader(tok.start);
  impl.startBlockHeader(.verse);
}

/// the header of a location or definition, after its flags: `x: T {…}:<…>`.
fn beginSyntaxHeader(self: *VerseParser, impl: *Impl, tok: Token) !void {
  const value = try impl.intpr().ctx.global().create(model.Value);
  value.origin.start = tok.start;
  value.data = .{.block_header = .{}};
  self.paused        = true;
  self.header_active = true;
  self.header_for    = .syntax;
  impl.lexer.resumeAtHeader(tok.start);
  impl.startBlockHeader(.{.push_to_syntax = &value.data.block_header});
}

/// called by the prose parser when the header has been read, `at` being the
/// first position behind it. For a block header, `config` is the config it
/// has given. The block's content starts in the next line.
pub fn resumeAfterHeader(
  self  : *VerseParser,
  impl  : *Impl,
  at    : model.Cursor,
  config: ?*const model.BlockConfig,
) !void {
  self.paused         = false;
  self.header_active  = false;
  self.pending_resume = at;
  self.expect         = .operand;
  if (self.header_for == .block) {
    const f = self.top();
    // an explicit header replaces the block's default header.
    f.config = config;
    _ = try self.openBrace(impl, f.open_brace, at);
    self.top().need_newline = true;
  }
}

/// if the level with the given index is the content of a block of prose that
/// this (paused) parser waits for, the position of the block's `{`.
pub fn hostedBlock(self: *VerseParser, level_index: usize) ?model.Position {
  if (!self.paused) return null;
  const f = &self.frames.items[self.frames.items.len - 1];
  if (f.kind != .prose_block or f.level_index != level_index) return null;
  return self.posOf(f.open);
}

/// called by the prose parser when the block of prose has ended with a `}`,
/// which ends right before `at`.
pub fn resumeAfterProse(
  self: *VerseParser,
  impl: *Impl,
  at  : model.Cursor,
) !void {
  self.paused         = false;
  self.pending_resume = at;
  try self.closeFrame(impl, false);
}

/// the characters that a token stands for, if it is passed to a special syntax
/// as special characters.
fn specialChars(kind: VerseLexer.Kind) []const u21 {
  return switch (kind) {
    .dot       => &.{'.'},
    .comma     => &.{','},
    .lparen    => &.{'('},
    .rparen    => &.{')'},
    .lbracket  => &.{'['},
    .rbracket  => &.{']'},
    .lbrace    => &.{'{'},
    .rbrace    => &.{'}'},
    .amp       => &.{'&'},
    .ampamp    => &.{'&', '&'},
    .pipepipe  => &.{'|', '|'},
    .assign    => &.{'='},
    .colon     => &.{':'},
    .colon_assign => &.{':', '='},
    .semicolon => &.{';'},
    .pipe      => &.{'|'},
    .qmark     => &.{'?'},
    .bang      => &.{'!'},
    .caret     => &.{'^'},
    .tilde     => &.{'~'},
    .plus      => &.{'+'},
    .minus     => &.{'-'},
    .star      => &.{'*'},
    .slash     => &.{'/'},
    .dslash    => &.{'/', '/'},
    .eqeq      => &.{'=', '='},
    .neq       => &.{'!', '='},
    .lt        => &.{'<'},
    .gt        => &.{'>'},
    .lte       => &.{'<', '='},
    .gte       => &.{'>', '='},
    else       => &.{},
  };
}

/// gives an item to the syntax of the current level.
fn feed(
  self: *VerseParser,
  impl: *Impl,
  tok : Token,
  item: SpecialSyntax.Item,
) !void {
  const proc = impl.curLevel().syntax_proc.?;
  const action = try proc.push(proc, self.posOf(tok), item);
  if (action == .read_block_header) self.top().await_header = true;
}

/// converts the verse tokens to the items of a special syntax. The syntax reads
/// names, flags and separators. Expressions (types, defaults, definitions,
/// the sides of relationships) are read by `syntax_expr` frames and given to
/// the syntax as nodes.
fn syntaxToken(self: *VerseParser, impl: *Impl, tok: Token) Error!bool {
  var f = self.top();
  if (f.await_header) {
    f.await_header = false;
    try self.beginSyntaxHeader(impl, tok);
    return true;
  }
  if (
    f.want != .none and startsOperand(tok.kind) and
    !(f.want == .postfix and tok.kind == .minus)
  ) {
    const postfix = f.want == .postfix;
    f.want = .none;
    try self.frames.append(impl.allocator(), .{
      .kind = .syntax_expr, .open = tok, .vals_base = self.vals.items.len,
      .ops_base = self.ops.items.len, .inline_mode = f.inline_mode,
      .postfix_only = postfix,
    });
    self.expect = .operand;
    return false;
  }
  // an annotation in the flags: a call that is introduced by a namespace
  // character. It is read like the sides of a relationship.
  if (
    (f.in_flags or f.flags_depth > 0) and tok.kind == .ns_identifier
  ) {
    f.want = .none;
    try self.frames.append(impl.allocator(), .{
      .kind = .syntax_expr, .open = tok, .vals_base = self.vals.items.len,
      .ops_base = self.ops.items.len, .inline_mode = f.inline_mode,
      .postfix_only = true,
    });
    self.expect = .operand;
    return false;
  }
  const relations = f.variant == 2;
  if (!(relations and tok.kind == .newline)) f.want = .none;
  self.expect = .operand;
  switch (tok.kind) {
    .newline => {
      if (!f.inline_mode) {
        try self.feed(impl, tok, .{.newlines = tok.blank_lines + 1});
      }
      if (relations) {
        f = self.top();
        f.want = .postfix;
        f.rel_sides = 0;
      }
      return true;
    },
    .rbrace => if (!f.in_flags and !f.inline_mode) {
      try self.closeFrame(impl, false);
      return true;
    },
    .rbracket => if (f.flags_depth == 0 and !f.in_flags and f.inline_mode) {
      try self.closeFrame(impl, false);
      return true;
    },
    .identifier, .number, .suffix => if (relations and f.rel_sides == 3 or tok.kind == .identifier) {
      self.checkName(impl, tok);
      try self.feed(impl, tok, .{.literal = self.lexer.text(tok)});
      return true;
    } else {
      // not valid at this position: the syntax reports it.
      try self.feed(impl, tok, .{
        .node = try impl.intpr().node_gen.poison(self.posOf(tok)),
      });
      return true;
    },
    .string, .ns_identifier => {
      try self.feed(impl, tok, .{
        .node = try impl.intpr().node_gen.poison(self.posOf(tok)),
      });
      return true;
    },
    else => {},
  }
  const chars = specialChars(tok.kind);
  if (chars.len == 0) {
    self.unexpected(impl, tok);
    return true;
  }
  for (chars) |c| {
    try self.feed(impl, tok, .{.special_char = c});
  }
  f = self.top();
  if (f.await_header) return true;
  switch (tok.kind) {
    .lbrace => f.in_flags = true,
    .rbrace => f.in_flags = false,
    .lbracket => f.flags_depth +|= 1,
    .rbracket => f.flags_depth -|= 1,
    .colon => if (f.variant == 0 and !f.in_flags and f.flags_depth == 0) {
      f.want = .expr;
    },
    .assign => if (!f.in_flags and f.flags_depth == 0) {
      if (!relations) f.want = .expr
      else if (f.rel_sides == 1) f.want = .postfix;
    },
    .star => if (relations and f.rel_sides == 2 and !f.in_flags) {
      f.want = .postfix;
    },
    .semicolon => {
      // an item ends: a list of flags that has not been closed ends, too.
      f.flags_depth = 0;
      if (relations) {
        f.want = .postfix;
        f.rel_sides = 0;
      }
    },
    else => {},
  }
  return true;
}

/// ends the expression in special syntax and gives it to the syntax.
fn endSyntaxExpr(self: *VerseParser, impl: *Impl) !void {
  const node = try self.finishExpr(impl);
  _ = self.frames.pop();
  self.expect = .operand;
  if (node) |n| {
    try impl.curLevel().append(impl.intpr(), n);
    const f = self.top();
    if (f.variant == 2) f.rel_sides += 1;
  }
}

// ---------------------------------------------------------------------------
// assignments
// ---------------------------------------------------------------------------

fn startAssignment(self: *VerseParser, impl: *Impl, tok: Token) !void {
  const target = (try self.finishExpr(impl)) orelse {
    self.unexpected(impl, tok);
    return;
  };
  const lvl = impl.curLevel();
  lvl.command = .{
    .start      = target.pos.start,
    .ns         = self.ns,
    .info       = .{.unknown = target},
    .cur_cursor = undefined,
  };
  lvl.command.startAssignment(impl.intpr());
  try impl.pushLevel(lvl.fullast);
  try self.frames.append(impl.allocator(), .{
    .kind = .assign, .open = tok, .vals_base = self.vals.items.len,
    .ops_base = self.ops.items.len, .level_pushed = true,
  });
  self.expect = .operand;
}

// ---------------------------------------------------------------------------
// separators and closers
// ---------------------------------------------------------------------------

fn comma(self: *VerseParser, impl: *Impl, tok: Token) !bool {
  const f = self.top();
  switch (f.kind) {
    .arg => {
      try self.finishArg(impl);
      const nf = self.top();
      nf.level_pushed = false;
      nf.pending_name = null;
      nf.named        = false;
      self.expect     = .operand;
    },
    .coll => {
      const node = try self.finishExpr(impl);
      try self.collElement(impl, node, tok);
      self.expect = .operand;
    },
    .group => impl.logger().VerseCommaInGroup(self.posOf(tok)),
    else => self.unexpected(impl, tok),
  }
  return true;
}

/// the `:` between key and value of a hashmap literal.
fn collSeparator(self: *VerseParser, impl: *Impl, tok: Token) !bool {
  const node = try self.finishExpr(impl);
  const f = self.top();
  if (f.expect_value or f.is_map == false) {
    impl.logger().VerseMixedCollection(self.posOf(tok));
    return true;
  }
  f.is_map = true;
  try f.items.append(impl.allocator(), node orelse blk: {
    self.unexpected(impl, tok);
    break :blk try impl.intpr().node_gen.poison(self.posOf(tok));
  });
  f.expect_value = true;
  self.expect    = .operand;
  return true;
}

/// adds a finished element of a list or hashmap literal.
fn collElement(
  self: *VerseParser,
  impl: *Impl,
  node: ?*model.Node,
  tok : Token,
) !void {
  const f     = self.top();
  const alloc = impl.allocator();
  if (f.expect_value) {
    try f.values.append(alloc, node orelse blk: {
      self.unexpected(impl, tok);
      break :blk try impl.intpr().node_gen.poison(self.posOf(tok));
    });
    f.expect_value = false;
  } else if (node) |n| {
    if (f.is_map == true) {
      // a key without value
      impl.logger().VerseMixedCollection(n.pos);
    } else {
      f.is_map = false;
      try f.items.append(alloc, n);
    }
  } else if (f.items.items.len == 0 and f.is_map == null) {
    // a comma in front of the first item
    self.unexpected(impl, tok);
  }
}

/// whether the closing token ends the frame.
fn closedBy(f: *const Frame, kind: VerseLexer.Kind) bool {
  return switch (f.kind) {
    .arg   => kind == if (f.square) VerseLexer.Kind.rbracket else .rparen,
    .group, .name_expr => kind == .rparen,
    .coll  => kind == .rbracket,
    .item  => f.brace and kind == .rbrace,
    else   => false,
  };
}

fn closer(self: *VerseParser, impl: *Impl, tok: Token) !bool {
  var i = self.frames.items.len;
  while (i > 0) {
    i -= 1;
    if (closedBy(&self.frames.items[i], tok.kind)) break;
  } else {
    self.unexpected(impl, tok);
    return true;
  }
  if (i + 1 == self.frames.items.len) {
    try self.closeFrame(impl, false);
    return true;
  }
  // the frames on top of the matching one are not closed.
  try self.closeFrame(impl, true);
  return false;
}

/// completes the item of an `item` frame.
fn finishItem(self: *VerseParser, impl: *Impl) !void {
  if (try self.finishExpr(impl)) |node| {
    try impl.curLevel().append(impl.intpr(), node);
  }
}

/// completes the argument of an `arg` frame and pushes it to the call.
fn finishArg(self: *VerseParser, impl: *Impl) !void {
  const node = try self.finishExpr(impl);
  if (self.top().level_pushed) {
    if (node) |n| try impl.curLevel().append(impl.intpr(), n);
    try impl.leaveLevel();
  }
}

/// closes the topmost frame. If `forced`, it is closed without its closing
/// token and an error is reported.
fn closeFrame(self: *VerseParser, impl: *Impl, forced: bool) !void {
  const f        = self.top();
  const logger   = impl.logger();
  const open_pos = self.posOf(f.open);
  switch (f.kind) {
    .item => {
      if (forced) logger.VerseUnclosedBlock(open_pos);
      try self.finishItem(impl);
      try impl.leaveLevel();
      try self.endBlock(impl, self.frames.pop().?);
    },
    .arg => {
      if (forced) logger.VerseUnclosedBracket(open_pos);
      try self.finishArg(impl);
      const fr = self.frames.pop().?;
      if (!fr.square) self.top().after_args = true;
      self.expect = .operator;
    },
    .assign => {
      const node = try self.finishExpr(impl);
      if (node) |n| try impl.curLevel().append(impl.intpr(), n);
      try impl.leaveLevel();
      _ = self.frames.pop();
      // the assignment is finished.
      const lvl = impl.curLevel();
      try lvl.command.shift(
        impl.intpr(), impl.source(), self.prev_end, lvl.fullast);
      try lvl.append(impl.intpr(), lvl.command.info.unknown);
      self.expect = .operand;
    },
    .group => {
      if (forced) logger.VerseUnclosedBracket(open_pos);
      const node = try self.finishExpr(impl);
      _ = self.frames.pop();
      if (node) |n| {
        // the result is not a chain, and no longer a suffixed literal.
        if (self.last_suffixed == n) self.last_suffixed = null;
        try self.pushVal(impl, n);
      } else {
        if (!forced) logger.VerseEmptyGroup(open_pos);
        try self.pushVal(impl, try impl.intpr().node_gen.poison(open_pos));
      }
      self.expect = .operator;
    },
    .coll => {
      if (forced) logger.VerseUnclosedBracket(open_pos);
      const last = try self.finishExpr(impl);
      try self.collElement(impl, last, self.tok);
      const fr   = self.frames.pop().?;
      const pos  = open_pos.span(self.posOf(self.tok));
      const gen  = impl.intpr().node_gen;
      const node = if (fr.is_map == true) (
        (try gen.mapLiteral(pos, fr.items.items, fr.values.items)).node()
      ) else (
        (try gen.listLiteral(pos, fr.items.items)).node()
      );
      try self.pushVal(impl, node);
      self.expect = .operator;
    },
    .block_head => {
      logger.VerseExpectedBlock(open_pos);
      try self.dropBlockHead(impl);
    },
    .syntax => {
      if (forced) {
        if (f.inline_mode) logger.VerseUnclosedBracket(open_pos)
        else logger.VerseUnclosedBlock(open_pos);
      }
      try impl.leaveLevel();
      _ = self.frames.pop();
      self.top().after_args = true;
      self.expect = .operator;
    },
    .syntax_expr => try self.endSyntaxExpr(impl),
    .prose_block => {
      try impl.leaveLevel();
      try self.endBlock(impl, self.frames.pop().?);
    },
    .name_expr => {
      if (forced) logger.VerseUnclosedBracket(open_pos);
      const node = try self.finishExpr(impl);
      _ = self.frames.pop();
      // the level only served to hold the expression.
      const lvl = impl.levels.pop().?;
      impl.intpr().resetSyms(lvl.sym_start);
      try self.commitBlock(
        impl, null,
        node orelse try impl.intpr().node_gen.poison(open_pos), .{});
      self.expect = .operator;
    },
  }
}

/// a block has ended and its frame has been removed. If it was a block
/// expression, the call of `\block` is completed and becomes an operand.
fn endBlock(self: *VerseParser, impl: *Impl, fr: Frame) !void {
  if (fr.block_expr) |saved| {
    const lvl = impl.curLevel();
    try lvl.command.shift(
      impl.intpr(), impl.source(), self.prev_end, lvl.fullast);
    const node = lvl.command.info.unknown;
    lvl.command = saved;
    try self.pushVal(impl, node);
  }
  self.expect = .operator;
}

/// completes the expression of the topmost frame and returns its node, if it has
/// one.
fn finishExpr(self: *VerseParser, impl: *Impl) !?*model.Node {
  var f = self.top();
  if (f.pending_name) |name| {
    f.pending_name = null;
    try self.pushSymref(impl, name);
    f = self.top();
  }
  if (f.call_open) {
    try self.shiftCall(impl);
    f = self.top();
  }
  f.pending_cmd = null;
  if (self.expect == .operand and self.ops.items.len > f.ops_base) {
    // an operand is missing.
    impl.logger().VerseUnexpectedToken(self.posOf(self.tok));
    try self.pushPoison(impl, self.tok);
  }
  while (self.ops.items.len > f.ops_base) try self.reduceTop(impl);
  if (self.vals.items.len > f.vals_base) {
    const val = self.vals.pop().?;
    // there is exactly one operand if all operators have been reduced.
    self.vals.shrinkRetainingCapacity(f.vals_base);
    return val.node;
  }
  return null;
}

// ---------------------------------------------------------------------------
// the end of the verse content
// ---------------------------------------------------------------------------

/// ends the verse content at the current token (the end of the source or the
/// `\end(…)`). Closes everything that is still open one step at a time, since
/// unwinding may be necessary in between. Returns true if the content has been
/// closed and the prose parser has taken over again.
fn finish(self: *VerseParser, impl: *Impl, at_block_name: bool) !bool {
  const f = self.top();
  if (f.pending_name) |name| {
    f.pending_name = null;
    try self.pushSymref(impl, name);
  }
  if (f.call_open) {
    try self.shiftCall(impl);
    return false;
  }
  if (f.pending_cmd) |node| {
    try self.checkPending(impl, node, self.tok);
    self.top().pending_cmd = null;
    return false;
  }
  if (self.frames.items.len > 1) {
    switch (f.kind) {
      .assign => try self.closeFrame(impl, false),
      else    => try self.closeFrame(impl, true),
    }
    return false;
  }
  self.expect = .operator;
  try self.finishItem(impl);
  const at = self.tok.start;
  impl.in_verse = false;
  if (at_block_name) impl.lexer.resumeAtBlockName(at)
  else impl.lexer.resumeAt(at);
  impl.verse = impl.verse_stack.pop();
  return true;
}
