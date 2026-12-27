//! The parser creates AST nodes.
//! Whenever an AST node is created, the parser checks whether it needs to be
//! evaluated immediately, and if so, asks the interpreter to do so, which will
//! yield the replacement for the original node.

const std = @import("std");

const Impl        = @import("Parser/Impl.zig");
const Lexer       = @import("Parser/Lexer.zig");
const VerseLexer  = @import("Parser/VerseLexer.zig");
const VerseParser = @import("Parser/VerseParser.zig");
const highlight   = @import("highlight.zig");
const nyarna      = @import("../nyarna.zig");

const errors      = nyarna.errors;
const Interpreter = nyarna.Interpreter;
const model       = nyarna.model;

pub const LiteralNumber = @import("Parser/LiteralNumber.zig");
pub const Mapper        = @import("Parser/Mapper.zig");

/// The parser can return one of these if outside action is required before
/// resuming parsing.
pub const UnwindReason = error {
  /// emitted when an \import is encountered, but the referred module has not
  /// been processed far enough.
  ///
  /// if arguments are given to the import, the referred module needs only to
  /// be processed up until its parameter declaration.
  ///
  /// if arguments have been processed or none have been given, the referred
  /// module needs tob e fully loaded.
  referred_module_unavailable,
  /// emitted when a module's options declaration has been encountered. Caller
  /// may inspect declared parameters, push available arguments, then resume
  /// parsing.
  ///
  /// Caller is not required to check whether all parameters get an argument or
  /// whether pushed arguments can be bound. This will be checked and handled by
  /// the parser, errors will be logged.
  encountered_options,
};

pub const Error = nyarna.Error || UnwindReason;

/// parser implementation. mustn't be accessed from outside.
impl: Impl,
/// stored token in case of a referred_module_unavailable error
stored: ?model.TokenAt = null,
/// items computed by next() but not yet returned.
hl_queue : [4]SyntaxItem = undefined,
hl_queued: usize = 0,
hl_next  : usize = 0,
/// set when next() has reached the end of the source.
hl_done  : bool = false,
/// items for the tokens of verse content that are not returned yet.
hl_verse     : [3]VerseItem = undefined,
hl_verse_len : usize = 0,
hl_verse_next: usize = 0,
/// the first token of an argument in verse content, which may be the name of
/// the argument, and what it is if it is not. It is queued when the next
/// token is known.
hl_held      : ?struct{
  tok      : VerseLexer.Token,
  highlight: VerseParser.Highlight,
} = null,
/// whether the previous token of verse content was a `.`.
hl_after_dot : bool = false,

/// the highlighted part of verse content. The characters in front of it that
/// are not part of a token (whitespace, comments and escaped newlines) are
/// found by `verseGap()`.
const VerseItem = struct {
  start: usize,
  end  : usize,
  role : SyntaxItem.Role,
  ref  : ?SyntaxItem.Ref = null,
};

pub fn init() @This() {
  return @This(){.impl = .{
    .block_header     = undefined,
    .levels           = .empty,
    .ns_mapping_stack = .empty,
    .lexer            = undefined,
    .state            = .start,
    .text             = undefined,
    .special          = undefined,
  }};
}

/// Start parsing the given source. Must be called after init().
pub fn start(
  self: *@This(),
  intpr: *Interpreter,
  source: *model.Source,
  fullast: bool,
) !void {
  self.impl.lexer = try Lexer.init(intpr, source);
  try self.impl.procRootStart(fullast);
}

/// Attempts to build the syntax tree. Must have called start() before.
/// When .referred_module_unavailable or .encountered_options is returned,
/// parsing can be continued by calling build() again later. Other errors are
/// not recoverable.
///
/// .referred_module_unavailable requires the referred module to be loaded
/// before continuing. .encountered_options requires pushing option values
/// and finalizing options before continuing.
///
/// General parsing errors are not returned as errors of this function.
/// Instead, they are handed to the loader's errors.Handler. To check whether
/// errors have occurred, check for an increase of the handler's error_count.
pub fn build(self: *@This()) Error!*model.Node {
  var cur = if (self.stored) |stored| blk: {
    self.stored = null;
    break :blk stored;
  } else advance(&self.impl);
  while (true) {
    const res = self.impl.push(cur) catch |err| {
      self.stored = cur;
      return err;
    };
    if (res) break;
    cur = advance(&self.impl);
  }
  std.debug.assert(self.impl.levels.items.len == 1);
  return try self.impl.levels.items[0].finalize(&self.impl);
}

pub const SyntaxItem = struct {
  /// the kinds distinguished by \highlighter. Their names are the names of
  /// the renderers.
  pub const Kind = enum { text, comment, escape, keyword, symref, special, tag};

  /// a finer classification than Kind, e.g. for the language server.
  pub const Role = enum {
    text, comment, escape, keyword,
    /// reference to a type or prototype
    type_ref,
    /// reference to a function that is not a keyword
    func_ref,
    /// reference to any other symbol, or to a symbol not yet resolved
    symref,
    /// the name of a named argument, e.g. `name` in `\f(name = …)`
    arg_name,
    /// a quoted text and a numeric literal in verse.
    string, number,
    /// a reference to a variable in verse, which is the most basic construct
    /// there and is not highlighted.
    plain_ref,
    special, tag,

    pub fn kind(self: Role) Kind {
      return switch (self) {
        .type_ref, .func_ref, .symref => .symref,
        // \highlighter does not highlight argument names (yet), and verse
        // literals are text.
        .arg_name, .string, .number, .plain_ref => .text,
        inline else => |r| @field(Kind, @tagName(r)),
      };
    }
  };

  role  : Role,
  length: usize,
  /// for .symref items: the reference, if the referenced symbol was not known
  /// when the item was emitted (e.g. a forward reference in \declare). Once
  /// processing has finished, Ref.role() classifies it.
  ref   : ?Ref = null,

  pub const Ref = struct {
    node: *model.Node,
    ns  : u15,
    name: []const u8,
    /// whether the reference is in verse, where variables are not highlighted.
    verse: bool = false,

    /// The node may have been resolved in the meantime, or may have been
    /// replaced by what it refers to (definitions in \declare) or by an
    /// expression. If that says nothing, the symbol is looked up by name.
    pub fn role(self: Ref, intpr: *Interpreter) Role {
      const r = self.nodeRole(intpr);
      return if (self.verse and r == .symref) .plain_ref else r;
    }

    fn nodeRole(self: Ref, intpr: *Interpreter) Role {
      return switch (self.node.data) {
        .resolved_symref => |*rs| symRole(rs.sym),
        .expression => |expr| switch (expr.data) {
          .value => |value| switch (value.data) {
            .@"type", .prototype => .type_ref,
            .funcref => |*fr| (
              if (fr.func.sig().isKeyword()) .keyword else .func_ref
            ),
            else => self.byName(intpr),
          },
          else => self.byName(intpr),
        },
        .gen_concat, .gen_enum, .gen_intersection, .gen_list, .gen_map,
        .gen_dimension, .gen_numeric, .gen_optional, .gen_sequence,
        .gen_prototype, .gen_record, .gen_textual, .gen_unique => .type_ref,
        .funcgen, .builtingen => .func_ref,
        else => self.byName(intpr),
      };
    }

    fn byName(self: Ref, intpr: *Interpreter) Role {
      return if (
        intpr.namespace(self.ns).data.get(self.name)
      ) |sym| symRole(sym) else .symref;
    }
  };

  /// the role of a reference to the given symbol.
  pub fn symRole(sym: *model.Symbol) Role {
    return switch (sym.data) {
      .func => |f| if (f.sig().isKeyword()) .keyword else .func_ref,
      .@"type", .prototype => .type_ref,
      .variable, .poison   => .symref,
    };
  }
};

/// Interface for syntax highlighting. Returns the next item, or null if the
/// parser has finished. `from` is an index into the source and tells the
/// highlighter where the next item should start, which must be the end of the
/// previous item. Initially, it can be used to ignore a certain part of the
/// input at the beginning.
///
/// Consecutive text is returned as a single item, which is only emitted when
/// the following token is known, since it may turn out to contain the name of
/// a named argument.
pub fn next(self: *@This(), from: usize) !?SyntaxItem {
  if (self.hl_next < self.hl_queued) {
    defer self.hl_next += 1;
    return self.hl_queue[self.hl_next];
  }
  if (self.nextVerseItem(from)) |item| return item;
  if (self.hl_done) return null;
  var cur = if (self.stored) |stored| blk: {
    self.stored = null;
    break :blk stored;
  } else advance(&self.impl);
  while (true) : (cur = advance(&self.impl)) {
    const had_verse = self.impl.verse != null;
    const res = self.impl.push(cur) catch |err| {
      self.stored = cur;
      return err;
    };
    const end = self.impl.lexer.recent_end.byte_offset;
    if (cur.token == .verse_token) {
      try self.verseTokenDone(cur);
      if (self.nextVerseItem(from)) |item| return item;
      continue;
    }
    // the token that starts verse content is not used by the prose parser, the
    // verse parser lexes it again.
    if (!had_verse and self.impl.verse != null) continue;
    if (res) {
      self.hl_done = true;
      // remaining text before the end of the source
      const text_end = @min(cur.start.byte_offset, end);
      return if (text_end > from) (
        SyntaxItem{.role = .text, .length = text_end - from}
      ) else null;
    }
    if (end <= from) continue;
    // text is accumulated until the next token that is not text.
    const role = self.tokenRole(cur.token) orelse continue;
    // reference whose symbol is not known yet
    const ref: ?SyntaxItem.Ref = if (cur.token == .symref and role == .symref) (
      switch (self.impl.curLevel().command.info) {
        .unknown => |u| switch (u.data) {
          .unresolved_symref => |*us| .{
            .node = u, .ns = us.ns, .name = us.name,
          },
          else => null,
        },
        else => null,
      }
    ) else null;

    const tok_start = @max(cur.start.byte_offset, from);
    self.hl_queued = 0;
    self.hl_next   = 0;
    if (tok_start > from) {
      if (cur.token == .name_sep) {
        // the last word of the text is the argument's name.
        const content = self.impl.source().content;
        var name_end = tok_start;
        while (name_end > from and isSpace(content[name_end - 1])) {
          name_end -= 1;
        }
        var name_start = name_end;
        while (name_start > from and !isSpace(content[name_start - 1])) {
          name_start -= 1;
        }
        self.queueItem(.text,     name_start - from);
        self.queueItem(.arg_name, name_end - name_start);
        self.queueItem(.text,     tok_start - name_end);
      } else self.queueItem(.text, tok_start - from);
    }
    self.queueItem(role, end - tok_start);
    if (end > tok_start) self.hl_queue[self.hl_queued - 1].ref = ref;
    // happens with empty tokens, e.g. a call_id in an empty \end().
    if (self.hl_queued == 0) continue;
    self.hl_next = 1;
    return self.hl_queue[0];
  }
}

/// queues the items for the verse token that has just been pushed.
fn verseTokenDone(self: *@This(), cur: model.TokenAt) !void {
  self.hl_verse_len  = 0;
  self.hl_verse_next = 0;
  const impl = &self.impl;
  // does the verse parser still have this token? If not, it has handed over to
  // the prose parser (for the end of the content, or for a block header), which
  // lexes the token again.
  const verse: ?*VerseParser = if (impl.verse) |*v| (
    if (
      !v.paused and v.pending_resume == null and
      v.tok.start.byte_offset == cur.start.byte_offset
    ) v else null
  ) else null;
  if (self.hl_held) |held| {
    self.hl_held = null;
    const is_name = if (verse) |v| (
      (v.tok.kind == .assign or v.tok.kind == .colon_assign) and v.argIsNamed()
    ) else false;
    self.queueVerse(
      held.tok, if (is_name) .{.role = .arg_name} else held.highlight);
  }
  const v = verse orelse {
    // the verse content ends here: classify what is in front of the prose
    // parser's next token.
    self.hl_after_dot = false;
    const at = impl.lexer.recent_end.byte_offset;
    self.hl_verse[self.hl_verse_len] = .{.start = at, .end = at, .role = .text};
    self.hl_verse_len += 1;
    return;
  };
  const tok = v.tok;
  const after_dot = self.hl_after_dot;
  self.hl_after_dot = tok.kind == .dot;
  switch (tok.kind) {
    .newline, .end_source => return,
    else => {},
  }
  const hl = try v.highlight(impl, tok, after_dot);
  if (tok.kind == .identifier and v.mayBeArgName(tok)) {
    self.hl_held = .{.tok = tok, .highlight = hl};
  } else self.queueVerse(tok, hl);
}

fn queueVerse(
  self: *@This(),
  tok : VerseLexer.Token,
  hl  : VerseParser.Highlight,
) void {
  self.hl_verse[self.hl_verse_len] = .{
    .start = tok.start.byte_offset, .end = tok.end.byte_offset,
    .role = hl.role, .ref = hl.ref,
  };
  self.hl_verse_len += 1;
}

/// returns the next queued item of verse content. Characters between the tokens
/// that are not part of a token are classified on the way.
fn nextVerseItem(self: *@This(), from: usize) ?SyntaxItem {
  while (self.hl_verse_next < self.hl_verse_len) {
    const it = self.hl_verse[self.hl_verse_next];
    if (it.end <= from) {
      self.hl_verse_next += 1;
      continue;
    }
    if (from < it.start) return self.verseGap(from, it.start);
    self.hl_verse_next += 1;
    return .{.role = it.role, .length = it.end - from, .ref = it.ref};
  }
  return null;
}

/// the next item in the characters between `from` and `to`, which verse
/// skips: whitespace, comments and escaped newlines.
fn verseGap(self: *@This(), from: usize, to: usize) SyntaxItem {
  const content = self.impl.source().content[from..to];
  switch (content[0]) {
    ' ', '\t', '\r', '\n' => {
      var len: usize = 1;
      while (len < content.len and isSpace(content[len])) len += 1;
      return .{.role = .text, .length = len};
    },
    '#' => {
      var len: usize = 1;
      while (
        len < content.len and content[len] != '\r' and content[len] != '\n'
      ) len += 1;
      return .{.role = .comment, .length = len};
    },
    else => {},
  }
  // a namespace character that escapes a newline.
  const cp_len = std.unicode.utf8ByteSequenceLength(content[0]) catch 1;
  const len = @min(cp_len, content.len);
  const cp = std.unicode.utf8Decode(content[0..len]) catch 0;
  if (self.impl.intpr().command_characters.contains(cp)) {
    var nl = len;
    if (nl < content.len and content[nl] == '\r') nl += 1;
    if (nl < content.len and content[nl] == '\n') nl += 1;
    if (nl > len) return .{.role = .escape, .length = nl};
  }
  return .{.role = .text, .length = len};
}

fn queueItem(self: *@This(), role: SyntaxItem.Role, length: usize) void {
  if (length == 0) return;
  self.hl_queue[self.hl_queued] = .{.role = role, .length = length};
  self.hl_queued += 1;
}

fn isSpace(c: u8) bool {
  return switch (c) {
    ' ', '\t', '\r', '\n' => true,
    else                  => false,
  };
}

/// the role of the given token for highlighting. null for text.
fn tokenRole(self: *@This(), token: model.Token) ?SyntaxItem.Role {
  return switch (token) {
    .comment => .comment,
    .escape  => .escape,
    .closer, .ns_char, .access, .assign, .list_start, .list_end, .comma,
    .bracket_open, .locations_end, .name_sep, .id_set, .blocks_sep, .block_name_sep, .diamond_open,
    .diamond_close, .pipe, .tilde, .special, .verse_host_end => .special,
    .symref => self.symrefRole(),
    .identifier, .call_id, .swallow_depth => .tag,
    .block_end_open => .keyword,
    else => null,
  };
}

/// the role of the symref token that has just been pushed.
fn symrefRole(self: *@This()) SyntaxItem.Role {
  const processed = switch (self.impl.curLevel().command.info) {
    .unknown => |u| u,
    // happens in capture lists
    else => return .symref,
  };
  return switch (processed.data) {
    .resolved_symref => |*rs| SyntaxItem.symRole(rs.sym),
    else => .symref,
  };
}

const LexerErrorFn = *const fn(*errors.Handler, model.Position) void;

/// retrieves the next valid token from the lexer.
/// emits errors for any invalid token along the way.
fn advance(impl: *Impl) model.TokenAt {
  if (impl.verse) |*verse| if (!verse.paused) return verse.lexNext(impl);
  while (true) {
    const at = impl.lexer.recent_end;
    @as(LexerErrorFn, switch (impl.lexer.next() catch blk: {
      const first = at;
      const token = while (true) {
        break impl.lexer.next() catch continue;
      } else unreachable;
      impl.logger().InvalidUtf8Encoding(impl.lexer.walker.posFrom(first));
      break :blk token;
    }) {
      // the following errors are not handled here since they indicate
      // structure:
      //   missing_block_name_sep (ends block name)
      //   wrong_call_id, skipping_call_id (end a call)
      //
      .illegal_code_point => errors.Handler.IllegalCodePoint,
      .illegal_opening_parenthesis =>
        errors.Handler.IllegalOpeningParenthesis,
      .illegal_block_args_in_inline =>
        errors.Handler.IllegalBlockArgumentsInInlineSyntax,
      .illegal_unclosed_block_args_in_inline =>
        errors.Handler.IllegalUnclosedBlockArgumentsInInlineSyntax,
      .illegal_command_char      => errors.Handler.IllegalCommandChar,
      .illegal_characters        => errors.Handler.IllegalCharacters,
      .mixed_indentation         => errors.Handler.MixedIndentation,
      .illegal_indentation       => errors.Handler.IllegalIndentation,
      .insufficient_indentation  => errors.Handler.InsufficientIndentation,
      .illegal_content_at_header => errors.Handler.IllegalContentAtHeader,
      .invalid_end_command       => errors.Handler.InvalidEndCommand,
      else => |t| {
        return .{.start = at, .token = t};
      }
    })(impl.logger(), impl.lexer.walker.posFrom(at));
  }
}

/// retrieves the next token from the lexer. true iff that token is valid.
/// if false is returned, self.cur is to be considered undefined.
/// NOT SURE IF STILL NEEDED
pub fn getNext(self: *@This()) bool {
  self.cur_start = self.lexer.recent_end;
  (switch (self.lexer.next() catch {
    self.logger().InvalidUtf8Encoding(
      self.lexer.walker.posFrom(self.cur_start));
    return false;
  }) {
    .missing_block_name_sep       => errors.Handler.MissingBlockNameEnd,
    .illegal_code_point           => errors.Handler.IllegalCodePoint,
    .illegal_opening_parenthesis  => errors.Handler.IllegalOpeningParenthesis,
    .illegal_block_args_in_inline =>
      errors.Handler.IllegalBlockArgumentsInInlineSyntax,
    .illegal_unclosed_block_args_in_inline =>
      errors.Handler.IllegalUnclosedBlockArgumentsInInlineSyntax,
    .illegal_command_char         => errors.Handler.IllegalCommandChar,
    .illegal_characters           => errors.Handler.IllegalCharacters,
    .mixed_indentation            => errors.Handler.MixedIndentation,
    .illegal_indentation          => errors.Handler.IllegalIndentation,
    .insufficient_indentation     => errors.Handler.InsufficientIndentation,
    .illegal_content_at_header    => errors.Handler.IllegalContentAtHeader,
    .invalid_end_command          => errors.Handler.InvalidEndCommand,
    .no_block_call_id => unreachable,
    .wrong_call_id    => unreachable,
    .skipping_call_id => unreachable,
    else => |t| {
      if (@intFromEnum(t) > @intFromEnum(model.Token.skipping_call_id))
        unreachable;
      self.cur = t;
      return true;
    }
  })(self.logger(), self.lexer.walker.posFrom(self.cur_start));
  return false;
}