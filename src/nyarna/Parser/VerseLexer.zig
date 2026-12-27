//! Lexer for verse syntax, started via block argument header `verse`.
//!
//! In contrast to the prose lexer, this lexer is a plain function from the
//! current position to the next token. Which tokens are valid depends on the
//! parser's state, which the parser communicates via `Expect` where it matters.
//! The lexer works on a `Walker`, which it takes over from the prose lexer when
//! a verse block starts and gives back when the block ends.
//!
//! The parser does not care for whitespace and comments, so by default they are
//! skipped. Newlines are returned as tokens since their meaning depends on the
//! surrounding structure. The lexer collapses runs of newlines, whitespace-only
//! lines and comment-only lines into one `newline` token that tells how many
//! blank lines it contains.
//!
//! The highlighter and the language server need every character of the source
//! to belong to a token. They create the lexer with `trivia = true`. Then
//! whitespace (`space`), comments (`comment`) and escaped newlines
//! (`escaped_newline`) are tokens, too, and a `newline` token covers exactly
//! one line break.

const std = @import("std");

const nyarna      = @import("../../nyarna.zig");
const Lexer       = @import("Lexer.zig");
const unicode     = @import("../unicode.zig");

const Interpreter = nyarna.Interpreter;
const model       = nyarna.model;

const VerseLexer = @This();

pub const Walker = Lexer.Walker;

/// what the parser expects next. This only matters for `-`, which is part of a
/// numeric literal where an operand is expected. After a `dslash` token, the
/// parser must call `denominator()` instead of `next()`.
pub const Expect = enum {operand, operator};

pub const Kind = enum {
  end_source,
  /// a word, see `isKeyword()` for `true`, `false` and `null`.
  identifier,
  /// a namespace character directly followed by an identifier.
  ns_identifier,
  /// a numeric literal, optionally signed and with suffix.
  number,
  /// a suffix without number, after `//`.
  suffix,
  /// a quoted text, its decoded content is `stringContent()`.
  string,
  dot, comma, lparen, rparen, lbracket, rbracket, lbrace, rbrace,
  amp, ampamp, pipepipe, assign, colon, colon_assign, semicolon, pipe, qmark, bang, caret,
  /// `~` in front of the `{` of a sorter block.
  tilde,
  plus, minus, star, slash, dslash,
  eqeq, neq, lt, gt, lte, gte,
  /// an unescaped newline, followed by `blank_lines` blank lines. Covers
  /// exactly one line break if the lexer returns trivia.
  newline,
  // ----- only returned if the lexer returns trivia -----
  /// a run of spaces and tabs.
  space,
  /// a comment, up to the end of the line.
  comment,
  /// a namespace character directly followed by a line break.
  escaped_newline,
  // ----- errors -----
  illegal_code_point,
  /// a namespace character that is neither followed by an identifier nor by a
  /// newline.
  illegal_ns_char,
  unterminated_string,
  invalid_escape,
  /// a `.` directly after a numeric literal that is not followed by a digit.
  illegal_dot_after_number,
  /// `//` that is not followed by a suffix.
  missing_suffix,
};

pub const Token = struct {
  kind        : Kind,
  start       : model.Cursor,
  end         : model.Cursor,
  /// whether whitespace, a comment or an escaped newline precedes the token.
  space_before: bool,
  /// whether this is the first token in its line.
  line_start  : bool,
  /// the whitespace at the start of the token's line, if `line_start`.
  indent      : []const u8 = "",
  /// for `ns_identifier`, the namespace character.
  ns          : u21 = 0,
  /// for `newline`, the number of blank lines that follow.
  blank_lines : u32 = 0,
};

/// value of `cur` if the source contains invalid UTF-8.
const invalid_char: u21 = 0x110000;

intpr      : *Interpreter,
walker     : *Walker,
/// the recently read character, which is the one at `walker.before`.
cur        : u21,
/// whether whitespace, comments and escaped newlines are returned as tokens,
/// see the documentation at the top.
trivia     : bool = false,
/// the decoded content of the recent string token.
string_buf : std.ArrayList(u8) = .empty,
/// the suffix of the recent number or suffix token.
suffix_text: []const u8 = "",
/// whether the recent token was a number without suffix that is directly
/// followed by a `.`.
dot_after_number: bool = false,
/// the width of the indentation that no line may be less indented than, once
/// it is known (the width of the first line of the verse content).
indent_ref      : ?usize = null,
/// the position of the first line that is less indented, among the lines that
/// the lexer skips (comment-only and continuation lines). The parser reports
/// and resets it.
indent_violation: ?model.Cursor = null,
/// whether the next token is the first of its line.
at_line_start: bool = true,
/// byte offset at which the current line starts.
line_start_offset: usize = 0,

/// creates a lexer on the given walker, which must be at the start of the
/// content that is to be lexed (no character has been read from it yet).
pub fn init(intpr: *Interpreter, walker: *Walker) VerseLexer {
  var ret = VerseLexer{.intpr = intpr, .walker = walker, .cur = undefined};
  ret.line_start_offset = walker.before.byte_offset;
  ret.advance();
  return ret;
}

/// creates a lexer that continues the given walker at `at`, which is the start
/// of a token. This is used when the prose parser hands a walker over after it
/// has already read the characters at that position.
pub fn initAt(
  intpr : *Interpreter,
  walker: *Walker,
  at    : model.Cursor,
) VerseLexer {
  walker.marked = at;
  walker.resetToMark();
  const content = walker.source.content;
  var line_start = at.byte_offset;
  while (line_start > 0 and !isNewline(content[line_start - 1])) {
    line_start -= 1;
  }
  const only_space = for (content[line_start..at.byte_offset]) |c| {
    if (c != ' ' and c != '\t') break false;
  } else true;
  return .{
    .intpr             = intpr,
    .walker            = walker,
    .cur               = std.unicode.utf8Decode(walker.lastUtf8Unit())
      catch invalid_char,
    .line_start_offset = line_start,
    .at_line_start     = only_space,
  };
}

fn advance(self: *VerseLexer) void {
  self.cur = self.walker.nextInline() catch invalid_char;
}

fn advanceNewline(self: *VerseLexer) void {
  self.cur = (
    if (self.cur == '\r') self.walker.nextAfterCR() else self.walker.nextAfterLF()
  ) catch invalid_char;
  self.line_start_offset = self.walker.before.byte_offset;
}

/// the content of the recent string token.
pub fn stringContent(self: *const VerseLexer) []const u8 {
  return self.string_buf.items;
}

/// the content of a token in the source.
pub fn text(self: *const VerseLexer, tok: Token) []const u8 {
  return self.walker.source.content[
    tok.start.byte_offset..tok.end.byte_offset];
}

/// whether the identifier token is one of the keywords that are not
/// identifiers when used as expressions.
pub fn isKeyword(self: *const VerseLexer, tok: Token) bool {
  if (tok.kind != .identifier) return false;
  const t = self.text(tok);
  return std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "false") or
    std.mem.eql(u8, t, "null");
}

fn isNewline(c: u21) bool {
  return c == '\n' or c == '\r';
}

/// characters that have a special meaning in verse. A suffix cannot start with
/// one of them.
fn isSpecial(c: u21) bool {
  return switch (c) {
    '.', ',', '(', ')', '[', ']', '{', '}', '&', '=', ';', '"', '\'', '?',
    '!', ':', '+', '-', '*', '/', '|', '<', '>', '#', '^' => true,
    else => false,
  };
}

fn isNsChar(self: *const VerseLexer, c: u21) bool {
  return !isSpecial(c) and self.intpr.command_characters.contains(c);
}

fn isDigit(c: u21) bool {
  return c >= '0' and c <= '9';
}

fn isIdentStart(c: u21) bool {
  return c < invalid_char and unicode.L.contains(unicode.category(c));
}

fn isIdentChar(c: u21) bool {
  return c < invalid_char and unicode.LN.contains(unicode.category(c));
}

fn isSpace(c: u21) bool {
  return c == ' ' or c == '\t';
}

/// the complete state of the lexer, for looking ahead.
pub const Checkpoint = struct {
  walker          : Walker,
  cur             : u21,
  at_line_start   : bool,
  line_start_offset: usize,
  dot_after_number: bool,
  suffix_text     : []const u8,
};

pub fn checkpoint(self: *const VerseLexer) Checkpoint {
  return .{
    .walker            = self.walker.*,
    .cur               = self.cur,
    .at_line_start     = self.at_line_start,
    .line_start_offset = self.line_start_offset,
    .dot_after_number  = self.dot_after_number,
    .suffix_text       = self.suffix_text,
  };
}

pub fn rewind(self: *VerseLexer, cp: Checkpoint) void {
  self.walker.* = cp.walker;
  self.cur               = cp.cur;
  self.at_line_start     = cp.at_line_start;
  self.line_start_offset = cp.line_start_offset;
  self.dot_after_number  = cp.dot_after_number;
  self.suffix_text       = cp.suffix_text;
}

/// remembers the current position so that `restore` can backtrack to it.
const Saved = struct {cur: u21};

fn save(self: *VerseLexer) Saved {
  self.walker.mark();
  return .{.cur = self.cur};
}

fn restore(self: *VerseLexer, saved: Saved) void {
  self.walker.resetToMark();
  self.cur = saved.cur;
}

fn skipLine(self: *VerseLexer) void {
  while (!isNewline(self.cur) and self.cur != 4) self.advance();
}

/// the current position is the first non-space character of a line that is
/// not empty: remembers it if it is less indented than allowed.
fn noteShortLine(self: *VerseLexer) void {
  const ref = self.indent_ref orelse return;
  if (self.indent_violation != null) return;
  if (self.walker.before.byte_offset - self.line_start_offset < ref) {
    self.indent_violation = self.walker.before;
  }
}

/// skips whitespace, comments and escaped newlines. returns whether anything
/// was skipped.
fn skipSpace(self: *VerseLexer) bool {
  var skipped = false;
  // at the start of the line behind an escaped newline.
  var continued = false;
  while (true) {
    if (continued and !isSpace(self.cur)) {
      continued = false;
      if (!isNewline(self.cur) and self.cur != 4) self.noteShortLine();
    }
    if (isSpace(self.cur)) {
      self.advance();
    } else if (self.cur == '#') {
      self.skipLine();
    } else if (self.isNsChar(self.cur)) {
      const saved = self.save();
      self.advance();
      if (isNewline(self.cur)) {
        self.advanceNewline();
        continued = true;
      } else {
        self.restore(saved);
        return skipped;
      }
    } else return skipped;
    skipped = true;
  }
}

/// consumes a newline and all following whitespace-only and comment-only
/// lines. returns the number of blank lines.
fn newlineRun(self: *VerseLexer) u32 {
  var blank: u32 = 0;
  self.advanceNewline();
  while (true) {
    while (isSpace(self.cur)) self.advance();
    if (isNewline(self.cur)) {
      blank += 1;
      self.advanceNewline();
    } else if (self.cur == '#') {
      // a line with only a comment is not blank.
      self.noteShortLine();
      self.skipLine();
      if (isNewline(self.cur)) self.advanceNewline() else return blank;
    } else return blank;
  }
}

/// returns the next token if it is trivia (only if `trivia` is set).
fn nextTrivia(self: *VerseLexer) ?Token {
  const start = self.walker.before;
  var tok = Token{
    .kind         = undefined,
    .start        = start,
    .end          = start,
    .space_before = false,
    .line_start   = false,
  };
  if (isSpace(self.cur)) {
    while (isSpace(self.cur)) self.advance();
    tok.kind = .space;
  } else if (self.cur == '#') {
    self.skipLine();
    tok.kind = .comment;
  } else if (isNewline(self.cur)) {
    self.advanceNewline();
    self.at_line_start = true;
    tok.kind = .newline;
  } else if (self.isNsChar(self.cur)) {
    const saved = self.save();
    self.advance();
    if (isNewline(self.cur)) {
      self.advanceNewline();
      tok.kind = .escaped_newline;
    } else {
      self.restore(saved);
      return null;
    }
  } else return null;
  self.dot_after_number = false;
  tok.end = self.walker.before;
  return tok;
}

pub fn next(self: *VerseLexer, expect: Expect) Token {
  if (self.trivia) if (self.nextTrivia()) |tok| return tok;
  const dot_after_number = self.dot_after_number;
  self.dot_after_number = false;
  const space = if (self.trivia) false else self.skipSpace();
  const start = self.walker.before;
  var tok = Token{
    .kind         = undefined,
    .start        = start,
    .end          = start,
    .space_before = space,
    .line_start   = false,
  };
  if (self.at_line_start and !isNewline(self.cur)) {
    self.at_line_start = false;
    tok.line_start = true;
    tok.indent = self.walker.source.content[
      self.line_start_offset..start.byte_offset];
  }
  if (!self.trivia and isNewline(self.cur)) {
    tok.blank_lines = self.newlineRun();
    tok.kind = .newline;
    self.at_line_start = true;
    tok.end = self.walker.before;
    // the newline token starts at the line break, and ends in front of the next
    // content.
    return tok;
  }
  const c = self.cur;
  switch (c) {
    4 => {
      tok.kind = .end_source;
      return tok;
    },
    '0'...'9' => self.lexNumber(&tok),
    '-' => {
      if (expect == .operand) {
        const saved = self.save();
        self.advance();
        while (isSpace(self.cur)) self.advance();
        if (isDigit(self.cur)) {
          self.lexNumber(&tok);
        } else {
          self.restore(saved);
          self.advance();
          tok.kind = .minus;
        }
      } else {
        self.advance();
        tok.kind = .minus;
      }
    },
    '"', '\'' => self.lexString(&tok),
    '.' => {
      self.advance();
      tok.kind = if (dot_after_number) .illegal_dot_after_number else .dot;
    },
    ',' => self.single(&tok, .comma),
    '(' => self.single(&tok, .lparen),
    ')' => self.single(&tok, .rparen),
    '[' => self.single(&tok, .lbracket),
    ']' => self.single(&tok, .rbracket),
    '{' => self.single(&tok, .lbrace),
    '}' => self.single(&tok, .rbrace),
    '&' => self.pair(&tok, .amp, '&', .ampamp),
    ';' => self.single(&tok, .semicolon),
    '|' => self.pair(&tok, .pipe, '|', .pipepipe),
    '?' => self.single(&tok, .qmark),
    '^' => self.single(&tok, .caret),
    '~' => self.single(&tok, .tilde),
    '+' => self.single(&tok, .plus),
    '*' => self.single(&tok, .star),
    '=' => self.pair(&tok, .assign, '=', .eqeq),
    '!' => self.pair(&tok, .bang, '=', .neq),
    '<' => self.pair(&tok, .lt, '=', .lte),
    '>' => self.pair(&tok, .gt, '=', .gte),
    ':' => self.pair(&tok, .colon, '=', .colon_assign),
    '/' => self.pair(&tok, .slash, '/', .dslash),
    else => {
      if (isIdentStart(c)) {
        self.lexIdentifier(&tok, .identifier);
      } else if (self.isNsChar(c)) {
        tok.ns = c;
        self.advance();
        if (isIdentStart(self.cur)) {
          self.lexIdentifier(&tok, .ns_identifier);
        } else {
          tok.kind = .illegal_ns_char;
        }
      } else {
        self.advance();
        tok.kind = .illegal_code_point;
      }
    },
  }
  tok.end = self.walker.before;
  return tok;
}

fn single(self: *VerseLexer, tok: *Token, kind: Kind) void {
  self.advance();
  tok.kind = kind;
}

fn pair(
  self  : *VerseLexer,
  tok   : *Token,
  single_kind: Kind,
  second: u21,
  pair_kind  : Kind,
) void {
  self.advance();
  if (self.cur == second) {
    self.advance();
    tok.kind = pair_kind;
  } else tok.kind = single_kind;
}

fn lexIdentifier(self: *VerseLexer, tok: *Token, kind: Kind) void {
  while (isIdentChar(self.cur)) self.advance();
  tok.kind = kind;
}

/// reads a suffix at the current position, if there is one. Suffixes extend up
/// to whitespace, one of `()[]{},;:`, a namespace character or the end.
fn lexSuffix(self: *VerseLexer) ?[]const u8 {
  const c = self.cur;
  if (
    c == 4 or c == invalid_char or isSpecial(c) or isDigit(c) or isSpace(c) or
    isNewline(c) or self.isNsChar(c) or c < 32
  ) return null;
  const start = self.walker.before.byte_offset;
  while (true) {
    const d = self.cur;
    if (
      d == 4 or d == invalid_char or isSpace(d) or isNewline(d) or
      self.isNsChar(d) or d < 32 or switch (d) {
        '(', ')', '[', ']', '{', '}', ',', ';', ':' => true,
        else => false,
      }
    ) break;
    self.advance();
  }
  return self.walker.source.content[start..self.walker.before.byte_offset];
}

fn lexNumber(self: *VerseLexer, tok: *Token) void {
  tok.kind = .number;
  self.suffix_text = "";
  while (isDigit(self.cur)) self.advance();
  if (self.cur == '.') {
    const saved = self.save();
    self.advance();
    if (isDigit(self.cur)) {
      while (isDigit(self.cur)) self.advance();
    } else {
      self.restore(saved);
    }
  }
  // an optional suffix, which may be separated by spaces.
  const saved = self.save();
  while (isSpace(self.cur)) self.advance();
  if (self.lexSuffix()) |suffix| {
    self.suffix_text = suffix;
  } else {
    self.restore(saved);
  }
  // a member access on a literal is not allowed, see `next()`.
  if (self.suffix_text.len == 0 and self.cur == '.') {
    self.dot_after_number = true;
  }
}

/// lexes the denominator after `//`: a numeric literal with suffix, or a suffix
/// alone. Call this instead of `next` after a `dslash` token.
pub fn denominator(self: *VerseLexer) Token {
  // in trivia mode, the caller calls `denominator()` again after trivia.
  if (self.trivia) if (self.nextTrivia()) |tok| return tok;
  self.dot_after_number = false;
  const space = if (self.trivia) false else self.skipSpace();
  const start = self.walker.before;
  var tok = Token{
    .kind         = undefined,
    .start        = start,
    .end          = start,
    .space_before = space,
    .line_start   = false,
  };
  if (isDigit(self.cur)) {
    self.lexNumber(&tok);
    if (self.suffix_text.len == 0) tok.kind = .missing_suffix;
  } else if (self.lexSuffix()) |suffix| {
    self.suffix_text = suffix;
    tok.kind = .suffix;
  } else {
    tok.kind = .missing_suffix;
  }
  tok.end = self.walker.before;
  return tok;
}

/// at the start of a continuation line of a quoted text: discards the
/// whitespace, which is only the indentation. An escaped space stops that.
/// A line that is not empty must not be less indented than allowed.
fn skipContinuationSpace(self: *VerseLexer) void {
  while (isSpace(self.cur)) self.advance();
  if (!isNewline(self.cur) and self.cur != 4) self.noteShortLine();
}

fn lexString(self: *VerseLexer, tok: *Token) void {
  const quote = self.cur;
  const escapes = quote == '"';
  // if this is the first token of the content, its line defines the minimal
  // indentation that the continuation lines are checked against.
  if (tok.line_start and self.indent_ref == null) {
    self.indent_ref = tok.indent.len;
  }
  self.string_buf.clearRetainingCapacity();
  const alloc = self.intpr.allocator();
  var failed = false;
  self.advance();
  while (true) {
    const c = self.cur;
    if (c == 4) {
      tok.kind = .unterminated_string;
      return;
    } else if (c == quote) {
      self.advance();
      if (!escapes and self.cur == '\'') {
        self.string_buf.append(alloc, '\'') catch {};
        self.advance();
        continue;
      }
      tok.kind = if (failed) .invalid_escape else .string;
      return;
    } else if (isNewline(c)) {
      self.string_buf.append(alloc, '\n') catch {};
      self.advanceNewline();
      self.skipContinuationSpace();
    } else if (escapes and self.isNsChar(c)) {
      self.advance();
      const e = self.cur;
      if (isNewline(e)) {
        self.advanceNewline();
        self.skipContinuationSpace();
      } else switch (e) {
        ' ' => self.escapeChar(' '),
        'n' => self.escapeChar('\n'),
        't' => self.escapeChar('\t'),
        'r' => self.escapeChar('\r'),
        '"' => self.escapeChar('"'),
        'x' => if (!self.escapeHex(2)) {failed = true;},
        'u' => if (!self.escapeHex(4)) {failed = true;},
        'U' => if (!self.escapeHex(8)) {failed = true;},
        else => {
          if (self.isNsChar(e)) {
            self.escapeChar(e);
          } else {
            failed = true;
            if (e != 4) self.advance();
          }
        },
      }
    } else {
      self.appendCodePoint(c);
      self.advance();
    }
  }
}

fn appendCodePoint(self: *VerseLexer, c: u21) void {
  if (c >= invalid_char) return;
  var buf: [4]u8 = undefined;
  const len = std.unicode.utf8Encode(c, &buf) catch return;
  self.string_buf.appendSlice(self.intpr.allocator(), buf[0..len]) catch {};
}

fn escapeChar(self: *VerseLexer, c: u21) void {
  self.appendCodePoint(c);
  self.advance();
}

/// reads `digits` hexadecimal digits that follow the current character (which
/// is the letter of the escape sequence). Returns false if there are not enough.
fn escapeHex(self: *VerseLexer, digits: u8) bool {
  self.advance();
  var value: u32 = 0;
  var i: u8 = 0;
  while (i < digits) : (i += 1) {
    const d: u32 = switch (self.cur) {
      '0'...'9' => self.cur - '0',
      'a'...'f' => self.cur - 'a' + 10,
      'A'...'F' => self.cur - 'A' + 10,
      else => return false,
    };
    value = value *% 16 +% d;
    self.advance();
  }
  if (value > 0x10FFFF) return false;
  self.appendCodePoint(@intCast(value));
  return true;
}
