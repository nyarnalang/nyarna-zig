const std = @import("std");

const nyarna      = @import("../../nyarna.zig");
const unicode     = @import("../unicode.zig");

const EncodedCharacter = unicode.EncodedCharacter;
const Interpreter      = nyarna.Interpreter;
const model            = nyarna.model;
const Token            = model.Token;

const last = @import("../helpers.zig").last;

/// Walks a source and returns Unicode code points.
pub const Walker = struct {
  /// The source.
  source: *const model.Source,
  /// Next character to be read.
  cur: [*]const u8,
  /// Cursor position before recently returned code point.
  before: model.Cursor,
  /// length of the recently returned character (1-4)
  recent_length: u3,
  /// Cursor position that has been marked for backtracking.
  marked: model.Cursor,

  /// Initializes a walker to walk the given source, starting at the beginning
  pub fn init(s: *const model.Source) Walker {
    return .{
      .source = s,
      .cur    = s.content.ptr,
      .before = .{
        .at_line       = s.offsets.line + 1,
        .before_column = s.offsets.column,
        .byte_offset   = 0,
      },
      .recent_length = 0,
      .marked        = undefined
    };
  }

  fn next(w: *Walker) !u21 {
    w.before.byte_offset += w.recent_length;
    w.recent_length = std.unicode.utf8ByteSequenceLength(w.cur[0]) catch |e| {
      w.recent_length = 1;
      w.cur += 1;
      return e;
    };
    defer w.cur += w.recent_length;
    switch (w.recent_length) {
      1    => return @as(u21, @intCast(w.cur[0])),
      2    => return std.unicode.utf8Decode2(w.cur[0..2].*),
      3    => return std.unicode.utf8Decode3(w.cur[0..3].*),
      4    => return std.unicode.utf8Decode4(w.cur[0..4].*),
      else => unreachable,
    }
  }

  /// Call this for the first character or whenever the recent character has
  /// not been CR or LF.
  pub fn nextInline(w: *Walker) !u21 {
    w.before.before_column += 1;
    return w.next();
  }

  /// Return true iff the next character will be CR or LF.
  pub fn peek_line_end(w: *Walker) bool {
    return w.cur.* == '\r' or w.cur.* == '\n';
  }

  /// Call this if the recent character was LF.
  pub fn nextAfterLF(w: *Walker) !u21 {
    w.before.before_column = 1;
    w.before.at_line += 1;
    return w.next();
  }

  /// Call this if the recent character was CR.
  pub fn nextAfterCR(w: *Walker) !u21 {
    w.before.before_column = 1;
    w.before.at_line += 1;
    const c = try w.next();
    if (c == '\n') {
      return w.next();
    } else return c;
  }

  /// Marks the current position so that you can backtrack.
  pub fn mark(w: *Walker) void {
    w.marked = w.before;
  }

  /// Backtracks to the recently marked position.
  /// Behavior undefined if mark() has not been called before.
  pub fn resetToMark(w: *Walker) void {
    w.before = w.marked;
    w.cur = w.source.content.ptr + w.before.byte_offset;
    w.recent_length = std.unicode.utf8ByteSequenceLength(w.cur[0])
      catch unreachable;
    w.cur += w.recent_length;
  }

  pub fn contentFrom(w: *Walker, start: usize) []const u8 {
    const len = w.before.byte_offset - start;
    return (w.cur - len - w.recent_length)[0..len];
  }

  pub fn contentIn(w: *Walker, pos: model.Position) []const u8 {
    return w.source.content[pos.start.byte_offset..pos.end.byte_offset];
  }

  pub fn lastUtf8Unit(w: *Walker) []const u8 {
    return (w.cur - w.recent_length)[0..w.recent_length];
  }

  pub fn posFrom(w: *Walker, start: model.Cursor) model.Position {
    return .{.source = w.source.meta, .start = start, .end = w.before};
  }
};

const State = enum(i8) {
  /// initial state and state at the beginning of a block.
  /// may yields space and comment,
  /// will transition to check_indent when non-empty line is encountered.
  indent_capture,
  /// used after linebreak inside block. Searches for empty lines and if any
  /// exist, yields parsep. transitions to check_indent afterwards.
  /// if there is an '\end' after the empty lines, will yield space instead
  /// of parsep.
  check_parsep,
  /// yields indent if any exists, then transitions to check_block_name.
  check_indent,
  /// yields block_name_sep if exists and transitions to read_block_name then,
  /// else transitions to in_block.
  check_block_name,
  /// reads content of a block, can start commands. Whitespace is emitted as
  /// space, transitions to check_parsep when encountering a line end.
  in_block,
  /// may yield space and identifier.
  /// yields either block_name_sep or missing_block_name_sep and transitions
  /// to indent_capture.
  read_block_name,
  /// Expects an identifier. used after '::'.
  after_access_colons,
  /// Expects either args start or blocks start. used after ':='.
  after_assign,
  /// After a symref or an access. Checks for args or blocks start.
  /// If found, pushes a level with the recent identifier as ID.
  /// Also used after '\end(…)' which employs the same mechanic; the recent
  /// identifier is empty in that case.
  after_id,
  /// yields any encountered space and comments.
  /// optionally yield id_set, then transitions to in_arg.
  arg_start,
  /// used in id setter. may yield space.
  /// yields identifier and transitions to in_arg. identifier may be empty.
  before_id_setter,
  /// guarantees to yield call_id, which may be empty.
  /// transitions to after_end_id.
  before_end_id,
  /// may yield list_end and transitions to after_id.
  after_end_id,
  /// may yield literal, space. can start commands.
  /// can yield sig-br and transitions to check_nonsig then.
  in_arg,
  /// checks for accessor, explicit end, arglist and blocklist, else
  /// transitions to in_block or in_arg.
  after_args,
  /// can yield diamond_open and transitions to config_item_start then.
  /// can yield diamond_close and transitions to at_header.
  /// can yield swallow_depth and transitions to at_swallow then.
  /// else transitions to at_header.
  ///
  /// used for instructing the lexer to read a block header in special syntax.
  /// in that case, the state chain from here returns to special_syntax
  /// instead of eventually transitioning to at_header.
  after_blocks_colon,
  /// line behind blocks start, block name or swallow.
  /// may yield space, comment and illegal_content_at_header.
  /// transitions to indent_capture after newline.
  at_header,
  /// like arg_start, but always yields identifier in the end and
  /// transitions to config_item_arg
  config_item_start,
  /// may yield space.
  /// can yield ns_sym, comment which contains only '#' and block_name_sep.
  /// can yield comma and transitions to config_item_start then.
  /// can yield diamond_close and transitions to after_config then.
  config_item_arg,
  /// can yield blocks_sep and transitions to after_blocks_colon then.
  /// else transitions to at_header or special_syntax.
  after_config,
  /// may yield diamond_close (it's an error if it doesn't), then
  /// transitions to at_header or special_syntax.
  after_depth,
  /// in front of a capture parameter.
  capture_start,
  /// after a capture parameter.
  capture_param,
  /// like indent_capture, but transitions to special_syntax_check_indent
  special_syntax_indent_capture,
  /// like check_parsep, but transitions to special_syntax_check_indent
  special_syntax_check_parsep,
  /// like check_indent, but transitions to special_syntax_check_block_name
  special_syntax_check_indent,
  /// like check_block_name, but transitions to special_syntax
  special_syntax_check_block_name,
  /// emits identifier for text that matches an identifier, space for any
  /// inline whitespace, ws_break for breaks, special for non-identifier
  /// non-whitespace characters (one for each). can start commands.
  special_syntax,
  /// the content of an inline locations argument `[…]`. Emits the same items
  /// as special_syntax, but linebreaks are always whitespace. Yields
  /// locations_end and transitions to after_args at the closing ']'.
  in_locations,
  /// after a '[' that follows a call target. The parser must decide whether
  /// it starts inline locations or an index, see `beginBracket()`.
  pending_bracket,
};

const Level = struct {
  indentation: u16,
  tabs       : ?bool = null,
  id         : []const u8,
  end_char   : u21,
  /// whether the level's content is read by a special syntax: either a block
  /// (linebreaks and indentation are significant) or inline locations `[…]`.
  special    : enum{disabled, @"inline", block},
  /// whether this level is the argument list of an index `[…]`, which is
  /// closed by ']' instead of ')'.
  index      : bool = false,
  /// amount of open swallowing commands at this level
  num_swallow: u8 = 0,
  /// whether this level is a block of prose inside verse content, which a `}`
  /// at the start of a line ends.
  verse_host : bool = false,
  /// the value of `paren_depth` outside of this level, i.e. when the command
  /// that owns the level started.
  parens     : u16 = 0,
  /// the number of `[` of flag lists (see `SymbolDefs`) that are open in the
  /// inline locations that this level is. A `]` that closes one is a normal
  /// special character and does not end the locations.
  flags_depth: u8 = 0,
};

/// describes where a modification was imposed
const ModStart = struct {
  level_index  : usize,
  swallow_count: u8,
};

pub const Lexer = @This();

const newline = @as([]const u8, "\n");

intpr: *Interpreter,
cur_stored: (@typeInfo(@TypeOf(Walker.next)).@"fn".return_type.?),
state: State,
walker: Walker,
paren_depth: u16,
colons_disabled_at: ?ModStart,
comments_disabled_at: ?ModStart,

/// whether the pending bracket directly followed an argument list.
bracket_after_arglist: bool = false,

/// set while recovering from block arguments in inline syntax that are not
/// closed, when the following '\end(…)' ends a parent of the inline syntax.
/// Then, '\end(…)' is recognized as end command although the lexer is inside
/// of inline syntax, and closes that syntax.
closing_inline: bool = false,

/// the end of the recently emitted token
/// (the start equals the end of the previously emitted token)
recent_end: model.Cursor,
/// the recently read id. equals the content for identifier and call_id,
/// equals the name behind the command character for symref,
/// equals the character behind the command character for escape.
recent_id: []const u8,
/// the recently expected id. set when recent_id is not the expected id, i.e.
/// when .wrong_end_command or .skipping_end_command is emitted.
/// used for error reporting.
recent_expected_id: []const u8,
/// for ns_sym and symref, contains the decoded command character.
/// for swallow_depth, contains the parsed depth.
code_point: u21,
/// the namespace of the recently read symref.
ns: u15,

/// stores the start of the current line.
/// necessary since searching for empty lines will read over the indentation
/// of the first non-empty line.
/// we cache this so we know where the line ended.
line_start: model.Cursor,
/// set when a swallowing block header has been read. Swallowing gives a
/// semantic level but no syntactic one, so the block that follows does not
/// define its own indentation but continues the one of the surrounding block.
keep_indentation: bool,
/// Stores which indentation characters have been seen in recent line.
indent_char_seen: struct {
  space: bool, tab: bool,
},
levels: std.ArrayList(Level),
level: Level,
newline_count: u16,

pub fn init(intpr: *Interpreter, source: *model.Source) !Lexer {
  var ret = Lexer{
    .intpr       = intpr,
    .cur_stored  = undefined,
    .state       = .indent_capture,
    .walker      = Walker.init(source),
    .paren_depth = 0,
    .colons_disabled_at   = null,
    .comments_disabled_at = null,
    .levels =
      try std.ArrayList(Level).initCapacity(intpr.allocator(), 32),
    .level = .{
      .indentation = 0,
      .id          = "<root>",
      .end_char    = undefined,
      .special     = .disabled,
    },
    .newline_count      = 0,
    .recent_end         = undefined,
    .recent_id          = undefined,
    .recent_expected_id = undefined,
    .line_start         = undefined,
    .keep_indentation   = false,
    .indent_char_seen   = .{.space = false, .tab = false},
    .code_point         = undefined,
    .ns                 = undefined,
  };
  ret.cur_stored = ret.walker.nextInline();
  ret.recent_end = ret.walker.before;
  return ret;
}

pub fn deinit(_: *Lexer) void {
  // nothing to do – all allocated data managed by upstream Interpreter.
}

/// assumes current character is '#'.
/// Reads comment content according to [7.5.1].
/// Returns true iff comment includes newline character.
fn readComment(self: *Lexer, cur: *u21) bool {
  cur.* = self.walker.nextInline() catch |e| {
    self.cur_stored = e;
    return false;
  };
  while (true) {
    switch (cur.*) {
      '#' => while (true) {
        cur.* = self.walker.nextInline() catch |e| {
          self.cur_stored = e;
          return false;
        };
        switch (cur.*) {
          ' ', '\t' => {},
          '\r', '\n' => {
            self.cur_stored = cur.*;
            return false;
          },
          else => break,
        }
      },
      '\r' => {
        if (self.level.special != .disabled) {
          self.cur_stored = cur.*;
          return false;
        } else {
          self.cur_stored = self.walker.nextAfterCR();
          return true;
        }
      },
      '\n' => {
        if (self.level.special != .disabled) {
          self.cur_stored = cur.*;
          return false;
        } else {
          self.cur_stored = self.walker.nextAfterLF();
          return true;
        }
      },
      else => cur.* = self.walker.nextInline() catch |e| {
        self.cur_stored = e;
        return false;
      },
    }
  }
}

/// starts at cur character. while cur is newline, space or tab,
/// read next character into cur. return number of newlines seen,
/// while storing the beginning of the current line into l.line_start.
fn emptyLines(self: *Lexer, cur: *u21) u16 {
  var newlines_seen: u16 = 0;
  self.line_start = self.walker.before;
  while (true) {
    if (
      self.walker.before.byte_offset - self.line_start.byte_offset ==
      self.level.indentation
    ) self.walker.mark();
    switch (cur.*) {
      '\t' => {
        if (
          self.walker.before.byte_offset - self.line_start.byte_offset <
          self.level.indentation
        ) self.indent_char_seen.tab = true;
      },
      ' '  => {
        if (
          self.walker.before.byte_offset - self.line_start.byte_offset <
          self.level.indentation
        ) self.indent_char_seen.space = true;
      },
      '\r' => {
        newlines_seen += 1;
        self.indent_char_seen = .{.space = false, .tab = false};
        cur.* = self.walker.nextAfterCR() catch |e| {
          self.cur_stored = e;
          self.line_start = self.walker.before;
          return newlines_seen;
        };
        self.line_start = self.walker.before;
        continue;
      },
      '\n' => {
        newlines_seen += 1;
        self.indent_char_seen = .{.space = false, .tab = false};
        cur.* = self.walker.nextAfterLF() catch |e| {
          self.cur_stored = e;
          self.line_start = self.walker.before;
          return newlines_seen;
        };
        self.line_start = self.walker.before;
        continue;
      },
      else => {
        if (
          self.walker.before.byte_offset - self.line_start.byte_offset >
          self.level.indentation
        ) {
          self.walker.resetToMark();
          cur.* = (self.walker.cur - 1)[0];
        }
        break;
      },
    }
    cur.* = self.walker.nextInline() catch |e| {
      self.cur_stored = e;
      return newlines_seen;
    };
  }
  self.cur_stored = cur.*;
  return newlines_seen;
}

/// transition to a new state via the offset between base_from and base_to.
/// used for transparently handling special_syntax transitions.
fn transition(
           self     : *Lexer,
  comptime base_from: State,
           base_to  : State,
) void {
  self.state = @enumFromInt(
    @intFromEnum(self.state) +
    (@intFromEnum(base_to) - @intFromEnum(base_from)));
}

fn procIndentCapture(self: *Lexer, cur: *u21) ?Token {
  switch (cur.*) {
    4 => return .end_source,
    '#' => {
      if (self.newline_count > 0) {
        self.recent_end = self.walker.before;
        self.newline_count = 0;
        return .space;
      }
      _ = self.readComment(cur);
      self.recent_end = self.walker.before;
      return .comment;
    },
    else => {
      if (self.keep_indentation) {
        // behind a swallowing header, the surrounding block's indentation
        // is still in effect.
        self.keep_indentation = false;
        self.newline_count += self.emptyLines(cur);
      } else {
        // tell emptyLines() not to stop at some indentation level.
        self.level.indentation = std.math.maxInt(u16);
        self.newline_count += self.emptyLines(cur);
        self.level.indentation = @intCast(
          self.walker.before.byte_offset - self.line_start.byte_offset);
      }
      self.transition(.indent_capture, .check_indent);
      if (self.newline_count > 0) {
        self.recent_end = self.line_start;
        return .space;
      } else return null;
    }
  }
}

/// whether the current line (which is not empty) has less indentation than
/// the first line of the block, in a way that is not legal. Comment lines are
/// not exempt.
fn insufficientIndentation(self: *Lexer, cur: u21) bool {
  const width =
    self.walker.before.byte_offset - self.line_start.byte_offset;
  if (width >= self.level.indentation) return false;
  // block names switch to another block of the same call.
  if (cur == ':' and self.colons_disabled_at == null) return false;
  // end commands end the block. even if they are invalid, they are
  // processed as end commands and will be reported as such.
  if (
    (self.intpr.command_characters.get(cur) != null or
      cur == self.level.end_char) and
    std.mem.startsWith(u8, self.walker.cur[0..4], "end") and
    !std.ascii.isAlphanumeric(self.walker.cur[3]) and self.walker.cur[3] < 0x80
  ) return false;
  return true;
}

fn procCheckIndent(self: *Lexer, cur: *u21) ?Token {
  if (cur.* == 4) return .end_source;
  if (cur.* == '}' and self.level.verse_host) {
    // the indentation is a token of its own.
    if (self.recent_end.byte_offset != self.walker.before.byte_offset) {
      self.recent_end = self.walker.before;
      return .indent;
    }
    // ends the block of prose, regardless of the indentation.
    self.cur_stored = self.walker.nextInline();
    self.recent_end = self.walker.before;
    self.level = self.levels.pop().?;
    self.state = .in_block;
    return .verse_host_end;
  }
  const short = self.insufficientIndentation(cur.*);
  self.transition(
    .check_indent, if (self.colons_disabled_at == null)
      State.check_block_name else .in_block);
  if (short) {
    // the line becomes the new reference for the rest of the block, so that
    // following lines with the same indentation do not generate the error
    // again, but lines that are indented even less do.
    self.level.indentation = @intCast(
      self.walker.before.byte_offset - self.line_start.byte_offset);
    self.recent_end = self.walker.before;
    return .insufficient_indentation;
  }
  if (self.recent_end.byte_offset != self.walker.before.byte_offset) {
    self.recent_end = self.walker.before;
    if (self.indent_char_seen.tab and self.indent_char_seen.space) {
      return .mixed_indentation;
    } else if (self.level.tabs) |tabs| {
      return if (tabs == self.indent_char_seen.space) .illegal_indentation
      else .indent;
    } else {
      self.level.tabs = self.indent_char_seen.tab;
      return .indent;
    }
  } return null;
}

fn procCheckParsep(self: *Lexer, cur: *u21) ?Token {
  const newlines = self.emptyLines(cur);
  self.recent_end = self.line_start;
  self.transition(.check_parsep, .check_indent);
  if (newlines > 0) {
    self.newline_count += newlines;
    return .parsep;
  } else if (self.newline_count > 0) {
    return .ws_break;
  } else return null;
}

fn procCheckBlockName(self: *Lexer, cur: *u21) !?Token {
  if (cur.* == ':') {
    // if previous block disabled comments, re-enable them. this needs
    // not be done for disabled colons, because if colons are disabled,
    // we would never end up here.
    if (self.comments_disabled_at) |ms| {
      if (ms.level_index == self.levels.items.len) {
        self.comments_disabled_at = null;
      }
    }
    // if previous block had special syntax, disable it.
    self.level.special = .disabled;

    if (self.walker.nextInline()) |next_char| {
      if (next_char == '(') {
        try self.levels.append(self.intpr.allocator(), self.level);
        self.level = .{
          .indentation = undefined,
          .id          = undefined,
          .end_char    = ':',
          .special     = .disabled,
        };
        self.paren_depth += 1;
        self.state = .arg_start;
        self.cur_stored = self.walker.nextInline();
        self.recent_end = self.walker.before;
        return .list_start;
      }
      self.cur_stored = next_char;
    } else |err| self.cur_stored = err;
    self.recent_end = self.walker.before;
    self.state = .read_block_name;
    return .block_name_sep;
  }
  self.transition(.check_block_name, .in_block);
  return null;
}

fn procBlock(self: *Lexer, cur: *u21) !?Token {
  const res =
    if (self.state == .in_block) try self.processContent(.block, cur)
    else try self.processContent(.special, cur);
  if (res.hit_line_end) self.transition(.in_block, .check_parsep);
  if (res.token) |t| {
    self.recent_end = self.walker.before;
    return t;
  } else {
    cur.* = self.cur_stored catch {
      self.recent_end = self.walker.before;
      return .ws_break;
    };
    return null;
  }
}

fn procArg(self: *Lexer, cur: *u21) !Token {
  const res = try self.processContent(.args, cur);
  self.recent_end = self.walker.before;
  return if (res.token) |t| t else .ws_break;
}

fn procLocations(self: *Lexer, cur: *u21) !Token {
  if (cur.* == ']' and self.level.flags_depth == 0) {
    self.cur_stored = self.walker.nextInline();
    self.recent_end = self.walker.before;
    self.paren_depth -= 1;
    self.level.special = .disabled;
    self.state = .after_args;
    return .locations_end;
  }
  const res = try self.processContent(.locations, cur);
  self.recent_end = self.walker.before;
  if (res.token) |t| if (t == .special) switch (self.code_point) {
    '[' => self.level.flags_depth +|= 1,
    ']' => self.level.flags_depth -|= 1,
    // an item ends: a list of flags that has not been closed ends, too.
    ';' => self.level.flags_depth = 0,
    else => {},
  };
  return if (res.token) |t| t else .ws_break;
}

fn procArgStart(self: *Lexer, cur: *u21) !?Token {
  if (try self.readDumpableSpace(cur, true)) {
    self.recent_end = self.walker.before;
    return .space;
  }
  switch (cur.*) {
    4 => return .end_source,
    '=' => {
      self.cur_stored = self.walker.nextInline();
      self.recent_end = self.walker.before;
      self.state = .before_id_setter;
      return .id_set;
    },
    else => {
      self.state = .in_arg;
      return null;
    },
  }
}

fn procBeforeIdSetter(self: *Lexer, cur: *u21) !?Token {
  if (try self.readDumpableSpace(cur, true)) {
    self.recent_end = self.walker.before;
    return .space;
  }
  self.state = .in_arg;
  if (self.readIdentifier(cur)) {
    // while the call ID must be recognized by the lexer to be able to
    // close the command later, we parse additional (illegal) content
    // normally. The parser will produce appropriate errors.
    self.recent_end = self.walker.before;
    self.level.id = self.recent_id;
    return .call_id;
  } else {
    // no proper ID, therefore level ID is not changed. Just emit the
    // rest of the content normally, parser will report an error.
    return null;
  }
}

fn procAfterAccessColons(self: *Lexer, cur: *u21) ?Token {
  if (self.readIdentifier(cur)) {
    self.state = .after_id;
    self.recent_end = self.walker.before;
    return .identifier;
  }
  self.state = self.curBaseState();
  return null;
}

fn procAfterAssign(self: *Lexer, cur: *u21) !?Token {
  if (try self.exprContinuation(cur, false, false)) |t| {
    self.recent_end = self.walker.before;
    return t;
  }
  self.state = self.curBaseState();
  if (self.cur_stored) |_| return null else |e| {
    self.cur_stored = self.walker.nextInline();
    return e;
  }
}

fn procReadBlockName(self: *Lexer, cur: *u21) !Token {
  const res = try self.processContent(.block_name, cur);
  if (res.hit_line_end) {
    std.debug.assert(res.token == null);
    self.newline_count = 1;
    self.state = .indent_capture;
    self.recent_end = self.walker.before;
    return .missing_block_name_sep;
  }
  self.recent_end = self.walker.before;
  return res.token.?;
}

fn procAfterId(self: *Lexer, cur: *u21) !?Token {
  if (try self.exprContinuation(cur, false, true)) |t| {
    self.recent_end = self.walker.before;
    return t;
  } else {
    self.state = self.curBaseState();
    return null;
  }
}

fn procAfterArgs(self: *Lexer, cur: *u21) !?Token {
  if (try self.exprContinuation(cur, true, true)) |t| {
    self.recent_end = self.walker.before;
    return t;
  } else {
    self.level = self.levels.pop().?;
    self.state = self.curBaseState();
    return null;
  }
}

fn procAfterBlocksColon(self: *Lexer, cur: *u21) ?Token {
  switch (cur.*) {
    '<' => {
      self.state = .config_item_start;
      self.cur_stored = self.walker.nextInline();
      self.recent_end = self.walker.before;
      return .diamond_open;
    },
    '>' => {
      self.state = self.afterHeaderState();
      if (self.level.special == .disabled) self.enterSwallow();
      self.cur_stored = self.walker.nextInline();
      self.recent_end = self.walker.before;
      return .diamond_close;
    },
    '0'...'9' => {
      self.readNumber(cur); // assigns to l.cur_stored
      self.state = .after_depth;
      self.recent_end = self.walker.before;
      return .swallow_depth;
    },
    '|' => {
      self.state = .capture_start;
      self.cur_stored = self.walker.nextInline();
      self.recent_end = self.walker.before;
      return .pipe;
    },
    '~' => {
      self.state = self.afterHeaderState();
      self.cur_stored = self.walker.nextInline();
      self.recent_end = self.walker.before;
      return .tilde;
    },
    else => {
      self.state = self.afterHeaderState();
      return null;
    },
  }
}

fn procAtHeader(self: *Lexer, cur: *u21) !?Token {
  const res = try self.processContent(.block, cur);
  if (res.hit_line_end) {
    self.newline_count = 1;
    self.state = .indent_capture;
  } else {
    // ignore proposed state changes, e.g. from encountering a command.
    // anything that would cause a state change is illegal content here.
    self.state = .at_header;
  }
  self.recent_end = self.walker.before;
  if (res.token) |t| {
    return switch (t) {
      .space, .comment, .end_source, .illegal_code_point => t,
      .ws_break => .space,
      else => .illegal_content_at_header,
    };
  } else {
    cur.* = self.cur_stored catch {
      return .space;
    };
    return null;
  }
}

fn procConfigItemStart(self: *Lexer, cur: *u21) !Token {
  if (try self.readDumpableSpace(cur, false)) {
    self.recent_end = self.walker.before;
    return .space;
  }
  if (cur.* == '>') {
    self.cur_stored = self.walker.nextInline();
    self.state = .after_config;
    return .diamond_close;
  }
  if (!self.readIdentifier(cur)) {
    // we always emit .identifier here, even if it has 0 length.
    // if reading an identifier fails, we need to store cur manually
    // while this is done automatically on success.
    self.cur_stored = cur.*;
  }
  self.state = .config_item_arg;
  self.recent_end = self.walker.before;
  return .identifier;
}

fn procConfigItemArg(self: *Lexer, cur: *u21) !?Token {
  const res = try self.processContent(.config, cur);
  self.recent_end = self.walker.before;
  if (res.token) |t| return t
  else if (res.hit_line_end) return .ws_break
  else {
    cur.* = self.cur_stored catch {
      return .space;
    };
    return null;
  }
}

fn procAfterConfig(self: *Lexer, cur: *u21) ?Token {
  if (cur.* == ':') {
    self.state = .after_blocks_colon;
    self.cur_stored = self.walker.nextInline();
    self.recent_end = self.walker.before;
    return .blocks_sep;
  } else {
    self.state = self.afterHeaderState();
    return null;
  }
}

fn procCaptureParam(self: *Lexer, cur: *u21) ?Token {
  const res = try self.processContent(.capture, cur);
  self.recent_end = self.walker.before;
  if (res.token) |t| return t else {
    cur.* = self.cur_stored catch {
      return .space;
    };
    return null;
  }
}

fn procCaptureNext(self: *Lexer, cur: *u21) ?Token {
  const res = switch (cur.*) {
    '|' => self.advanceAndReturn(.pipe, .after_config),
    ',' => self.advanceAndReturn(.comma, .capture_start),
    ' ', '\t' => self.hitWhitespace(cur),
    else => {
      self.state = self.afterHeaderState();
      return null;
    },
  };
  self.recent_end = self.walker.before;
  return res.token;
}

fn mods(self: *Lexer) [2]*?ModStart {
  return [2]*?ModStart{&self.colons_disabled_at, &self.comments_disabled_at};
}

fn enterSwallow(self: *Lexer) void {
  // swallowing gives us a semantic level, but no syntactic level.
  // therefore, do away with the syntactic level of this command.
  if (self.paren_depth == 0) {
    // if mods have been enabled in the block config directly preceding this
    // swallow indicator, they apply to the current level. Modify them
    // accordingly.
    for (self.mods()) |mod| if (mod.*) |*ms| {
      if (ms.level_index == self.levels.items.len) {
        ms.level_index -= 1;
        ms.swallow_count = last(self.levels.items).num_swallow + 1;
      }
    };
    self.level = self.levels.pop().?;
    self.level.num_swallow += 1;
    self.keep_indentation = true;
  }
}

fn procAfterDepth(self: *Lexer, cur: *u21) ?Token {
  self.state = self.afterHeaderState();
  if (cur.* == '>') {
    self.cur_stored = self.walker.nextInline();
    self.recent_end = self.walker.before;
    if (self.level.special == .disabled) self.enterSwallow();
    return .diamond_close;
  } else return null;
}

fn procBeforeEndId(self: *Lexer) Token {
  const closing_inline = self.closing_inline;
  self.closing_inline = false;
  var ended_parens = self.level.parens;
  var res = self.matchEndCommand(true);
  if (res == .call_id) {
    self.level = self.levels.pop().?;
  } else {
    self.recent_expected_id = self.level.id;
    if (res == .wrong_call_id and self.levels.items.len == 0) {
      res = .no_block_call_id;
    }  else {
      var i = @intFromEnum(res) + 1;
      while (i >= @intFromEnum(Token.skipping_call_id)) : (i = i - 1) {
        ended_parens = self.level.parens;
        self.level = self.levels.pop().?;
      }
    }
  }
  // the inline syntax that has been closed by the end command was not closed
  // itself, so the parentheses it opened are still counted.
  if (closing_inline) self.paren_depth = ended_parens;
  for (self.mods()) |mod| if (mod.*) |ms| {
    if (self.levels.items.len < ms.level_index) mod.* = null;
  };
  self.state = .after_end_id;
  self.recent_end = self.walker.before;
  return res;
}

fn procAfterEndId(self: *Lexer, cur: *u21) ?Token {
  if (cur.* == ')') {
    self.cur_stored = self.walker.nextInline();
    self.recent_end = self.walker.before;
    self.state = .after_id;
    self.recent_id = "";
    return .list_end;
  } else {
    // this will be recognized as error by the parser.
    self.state = .in_block;
    return null;
  }
}

pub fn next(self: *Lexer) !Token {
  var cur = self.cur_stored catch |e| {
    self.cur_stored = self.walker.nextInline();
    return e;
  };
  while (true) switch (self.state) {
    .indent_capture, .special_syntax_indent_capture =>
      if (self.procIndentCapture(&cur)) |t| return t,
    .check_indent, .special_syntax_check_indent =>
      if (self.procCheckIndent(&cur)) |t| return t,
    .check_parsep, .special_syntax_check_parsep =>
      if (self.procCheckParsep(&cur)) |t| return t,
    .check_block_name, .special_syntax_check_block_name =>
      if (try self.procCheckBlockName(&cur)) |t| return t,
    .in_block, .special_syntax =>
      if (try self.procBlock(&cur)) |t| return t,
    .in_arg           => return try self.procArg(&cur),
    .arg_start        => if (try self.procArgStart(&cur)) |t| return t,
    .before_id_setter =>
      if (try self.procBeforeIdSetter(&cur)) |t| return t,
    .after_access_colons =>
      if (self.procAfterAccessColons(&cur)) |t| return t,
    .after_assign       => if (try self.procAfterAssign(&cur)) |t| return t,
    .read_block_name    => return try self.procReadBlockName(&cur),
    .after_id           => if (try self.procAfterId(&cur)) |t| return t,
    .after_args         => if (try self.procAfterArgs(&cur)) |t| return t,
    .after_blocks_colon =>
      if (self.procAfterBlocksColon(&cur)) |t| return t,
    .at_header         => if (try self.procAtHeader(&cur)) |t| return t,
    .config_item_start => return try self.procConfigItemStart(&cur),
    .config_item_arg   => if (try self.procConfigItemArg(&cur)) |t| return t,
    .after_config      => if (self.procAfterConfig(&cur)) |t| return t,
    .after_depth       => if (self.procAfterDepth(&cur)) |t| return t,
    .before_end_id     => return self.procBeforeEndId(),
    .after_end_id      => if (self.procAfterEndId(&cur)) |t| return t,
    .capture_start     => if (self.procCaptureParam(&cur)) |t| return t,
    .capture_param     => if (self.procCaptureNext(&cur)) |t| return t,
    .in_locations      => return try self.procLocations(&cur),
    .pending_bracket   => unreachable, // see beginBracket().
  };
}

const Surrounding = enum {
  block, args, config, block_name, special, capture, locations,
};
const ContentResult = struct {
  hit_line_end: bool = false,
  token: ?Token = null
};

fn hitLineEnd(self: *Lexer, cr: bool) ContentResult {
  self.cur_stored =
    if (cr) self.walker.nextAfterCR() else self.walker.nextAfterLF();
  self.newline_count = 1;
  return ContentResult{.hit_line_end = true};
}

fn hitCommentChar(
           self: *Lexer,
  comptime ctx : Surrounding,
           cur : *u21,
) ?ContentResult {
  switch (ctx) {
    .block_name, .capture => return null,
    .config => {
      self.cur_stored = self.walker.nextInline();
      return ContentResult{.token = .comment};
    },
    .special, .locations => {
      if (self.comments_disabled_at != null) {
        self.code_point =  cur.*;
        self.cur_stored = self.walker.nextInline();
        return ContentResult{.token = .special};
      } else {
        const line_end = self.readComment(cur);
        self.newline_count = 0;
        return ContentResult{.hit_line_end = line_end, .token = .comment};
      }
    },
    else => {
      if (self.comments_disabled_at != null) {
        self.readLiteral(ctx, cur);
        return ContentResult{.token = .literal};
      } else {
        const line_end = self.readComment(cur);
        self.newline_count = 0;
        return ContentResult{.hit_line_end = line_end, .token = .comment};
      }
    }
  }
}

fn hitWhitespace(self: *Lexer, cur: *u21) ContentResult {
  while (true) {
    cur.* = self.walker.nextInline() catch |e| {
      self.cur_stored = e;
      return ContentResult{.token = .space};
    };
    if (cur.* != '\t' and cur.* != ' ') break;
  }
  self.cur_stored = cur.*;
  return ContentResult{.token = .space};
}

fn hitColon(
           self: *Lexer,
  comptime ctx : Surrounding,
           cur : *u21,
) ?ContentResult {
  switch (ctx) {
    .block_name =>
      return self.advanceAndReturn(.block_name_sep, .after_blocks_colon),
    .args => {
      cur.* = self.walker.nextInline() catch |e| {
        self.cur_stored = e;
        return ContentResult{.token = .literal};
      };
      if (cur.* == '=') {
        return self.advanceAndReturn(.name_sep, null);
      }
      return null;
    },
    .config => {
      self.cur_stored = self.walker.nextInline();
      return ContentResult{.token = .block_name_sep};
    },
    else => return null,
  }
}

/// return null for an unescaped line end since it may be part of a parsep.
/// hit_line_end is true if the recently processed character was a line break.
fn processContent(
           self: *Lexer,
  comptime ctx : Surrounding,
           cur : *u21,
) !ContentResult {
  switch (cur.*) {
    4 => return ContentResult{.token = .end_source},
    '\r' => return self.hitLineEnd(true),
    '\n' => return self.hitLineEnd(false),
    '#' => if (self.hitCommentChar(ctx, cur)) |res| return res,
    '\t', ' ' => return self.hitWhitespace(cur),
    0...3, 5...8, 11...12, 14...31 => {
      return self.advanceAndReturn(.illegal_code_point, null);
    },
    '>' => if (ctx == .config) {
      return self.advanceAndReturn(.diamond_close, .after_config);
    },
    '|' => if (ctx == .capture) {
      return self.advanceAndReturn(.pipe, .after_config);
    },
    ':' => if (self.hitColon(ctx, cur)) |res| return res,
    ',' => switch (ctx) {
      .args    => return self.advanceAndReturn(.comma, .arg_start),
      .capture => return self.advanceAndReturn(.comma, .capture_start),
      .config  => return self.advanceAndReturn(.comma, .config_item_start),
      else => {},
    },
    '=' => if (ctx == .args) {
      return self.advanceAndReturn(.name_sep, null);
    },
    '(' => if (ctx == .args) {
      return self.advanceAndReturn(.illegal_opening_parenthesis, null);
    },
    ']' => if (ctx == .args and self.level.index) {
      self.paren_depth -= 1;
      return self.advanceAndReturn(.list_end, .after_args);
    },
    ')' => if (ctx == .args and !self.level.index) {
      self.paren_depth -= 1;
      if (self.level.end_char == ':') {
        self.level = self.levels.pop().?;
        if (self.walker.nextInline()) |next_char| {
          if (next_char == ':') {
            self.state = .after_blocks_colon;
            self.cur_stored = self.walker.nextInline();
            return ContentResult{.token = .list_end};
          } else {
            self.state = .at_header;
            self.cur_stored = next_char;
            return ContentResult{.token =  .list_end_missing_colon};
          }
        } else |err| {
          self.cur_stored = err;
          self.state = .at_header;
          return ContentResult{.token = .list_end_missing_colon};
        }
      } else return self.advanceAndReturn(.list_end, .after_args);
    },
    else => {}
  }
  switch (ctx) {
    .config => if (unicode.MPS.contains(unicode.category(cur.*))) {
      self.code_point = cur.*;
      if (self.walker.nextInline()) |next_char| {
        cur.* = next_char;
        if (self.readIdentifier(cur)) {
          return ContentResult{.token = .symref};
        } else {
          self.cur_stored = cur.*;
          return ContentResult{.token = .ns_char};
        }
      } else |err| {
        self.cur_stored = err;
        return ContentResult{.token = .ns_char};
      }
    },
    .block_name => {},
    else => if (self.intpr.command_characters.get(cur.*)) |ns| {
      self.ns = ns;
      if (ctx != .capture) {
        return self.genCommand(cur, self.endAllowed(ctx));
      } else {
        const ret = self.genCommand(cur, false);
        self.state = .capture_param;
        return ret;
      }
    } else if (cur.* == self.level.end_char and self.checkEndCommand()) {
      return self.genCommand(cur, self.endAllowed(ctx));
    },
  }

  switch (ctx) {
    .block_name => {
      if (self.readIdentifier(cur)) {
        return ContentResult{.token = .identifier};
      }
      while (true) {
        cur.* = self.walker.nextInline() catch |e| {
          self.cur_stored = e;
          self.recent_end = self.walker.before;
          return ContentResult{.token = .illegal_characters};
        };
        switch (cur.*) {
          4, ' ', '\t', '\r', '\n', ':' => break,
          else => {
            if (unicode.L.contains(unicode.category(cur.*))) break;
          }
        }
      }
      self.cur_stored = cur.*;
      return ContentResult{.token = .illegal_characters};
    },
    .special, .locations => {
      if (self.readIdentifier(cur)) {
        return ContentResult{.token = .identifier};
      }
      self.code_point = cur.*;
      self.cur_stored = self.walker.nextInline();
      return ContentResult{.token = .special};
    },
    else => {
      self.readLiteral(ctx, cur);
      return ContentResult{.token = .literal};
    },
  }
}

fn advanceAndReturn(
           self     : *Lexer,
           value    : Token,
  comptime new_state: ?State,
) ContentResult {
  self.cur_stored = self.walker.nextInline();
  if (new_state) |state| {
    self.state = state;
  }
  return .{.token = value};
}

fn readLiteral(
           self: *Lexer,
  comptime ctx : Surrounding,
           cur : *u21,
) void {
  while (true) {
    switch (cur.*) {
      0...32 => break,
      '#' => if (self.comments_disabled_at == null) break,
      '>' => if (ctx == .config) break,
      '|' => if (ctx == .capture) break,
      ':' => switch (ctx) {
        .block_name => break,
        .args       => {
          self.walker.mark();
          cur.* = self.walker.nextInline() catch |e| {
            self.cur_stored = e;
            return;
          };
          if (cur.* == '=') {
            self.walker.resetToMark();
            cur.* = ':';
            break;
          } else continue;
        },
        else => {},
      },
      ',' => if (ctx == .args or ctx == .config) break,
      '=', '(' => if (ctx == .args) break,
      ')' => if (ctx == .args and !self.level.index) break,
      ']' => if (ctx == .args and self.level.index) break,
      else => if (self.intpr.command_characters.contains(cur.*)) break,
    }
    cur.* = self.walker.nextInline() catch |e| {
      self.cur_stored = e;
      return;
    };
  }
  self.cur_stored = cur.*;
}

/// whether `\end(…)` is an end command in the given kind of content. It is
/// not inside of arguments, with the exception of recovering from block
/// arguments in inline syntax, see `closing_inline`.
fn endAllowed(self: *Lexer, comptime ctx: Surrounding) bool {
  return (ctx != .args and ctx != .locations) or self.closing_inline;
}

fn genCommand(
  self       : *Lexer,
  cur        : *u21,
  end_allowed: bool,
) ContentResult {
  self.code_point = cur.*;
  cur.* = self.walker.nextInline() catch |e| {
    self.cur_stored = e;
    return .{.token = .illegal_command_char};
  };
  if (self.readIdentifier(cur)) {
    if (std.mem.eql(u8, self.recent_id, "end")) {
      if (cur.* == '(') {
        self.cur_stored = self.walker.nextInline();
        if (end_allowed) {
          self.state = .before_end_id;
          return .{.token = .block_end_open};
        } else {
          cur.* = self.cur_stored
            catch return .{.token = .invalid_end_command};
          while (
            cur.* == ' ' or cur.* == '\t' or
            unicode.L.contains(unicode.category(cur.*))
          ) {
            cur.* = self.walker.nextInline() catch |e| {
              self.cur_stored = e;
              return .{.token = .invalid_end_command};
            };
          }
          self.cur_stored =
            if (cur.* == ')') self.walker.nextInline() else cur.*;
          return .{.token = .invalid_end_command};
        }
      } else {
        return .{.token = .invalid_end_command};
      }
    } else {
      self.state = .after_id;
      self.cur_stored = cur.*;
      return .{.token = .symref};
    }
  } else switch (cur.*) {
    '\r' => {
      self.cur_stored = self.walker.nextAfterCR();
      self.recent_end = self.walker.before;
      self.newline_count = 0;
      self.recent_id = newline;
      return .{.hit_line_end = true, .token = .escape};
    },
    '\n' => {
      self.cur_stored = self.walker.nextAfterLF();
      self.recent_end = self.walker.before;
      self.newline_count = 0;
      self.recent_id = newline;
      return .{.hit_line_end = true, .token = .escape};
    },
    '\t', ' ' => {
      self.recent_id = self.walker.lastUtf8Unit();
      self.walker.mark();
      cur.* = self.walker.nextInline() catch |e| {
        self.cur_stored = e;
        self.recent_end = self.walker.before;
        return .{.token = .escape};
      };
      while (cur.* == '\t' or cur.* == ' ') {
        cur.* = self.walker.nextInline() catch {
          break;
        };
      }
      if (cur.* == '\r') {
        self.cur_stored = self.walker.nextAfterCR();
        self.recent_id = newline;
      } else if (cur.* == '\n') {
        self.cur_stored = self.walker.nextAfterLF();
        self.recent_id = newline;
      } else {
        self.walker.resetToMark();
        self.cur_stored = self.walker.nextInline();
        self.recent_end = self.walker.before;
        return .{.token = .escape};
      }
      self.recent_end = self.walker.before;
      self.newline_count = 0;
      return .{.hit_line_end = true, .token = .escape};
    },
    else => {
      self.recent_id = self.walker.lastUtf8Unit();
      self.cur_stored = self.walker.nextInline();
      self.recent_end = self.walker.before;
      return .{.token = .escape};
    }
  }
}

/// attempts to read an identifier. returns true iff at least one character
/// has been read as identifier. l.cur_stored has been updated if returning
/// true.
fn readIdentifier(self: *Lexer, cur: *u21) bool {
  const name_start = self.walker.before.byte_offset;
  while (unicode.LN.contains(unicode.category(cur.*))) {
    cur.* = self.walker.nextInline() catch |e| {
      self.cur_stored = e;
      const len = self.walker.before.byte_offset - name_start;
      self.recent_id = (self.walker.cur - len)[0..len];
      return true;
    };
  }
  self.recent_id = self.walker.contentFrom(name_start);
  if (self.recent_id.len > 0) {
    self.cur_stored = cur.*;
    return true;
  } else return false;
}

fn readNumber(self: *Lexer, cur: *u21) void {
  self.code_point = cur.* - '0';
  while (true) {
    cur.* = self.walker.nextInline() catch |e| {
      self.cur_stored = e;
      return;
    };
    if (cur.* < '0' or cur.* > '9') break;
    self.code_point = self.code_point * 10 + (cur.* - '0');
  }
  self.cur_stored = cur.*;
}

fn advancing(
  self: *Lexer,
  cur : *u21,
  f   : @TypeOf(Walker.nextInline),
) !bool {
  cur.* = f(&self.walker) catch |e| {
    if (self.recent_end.byte_offset != self.walker.before.byte_offset) {
      self.cur_stored = e;
      return true;
    } else {
      self.cur_stored = self.walker.nextInline();
      return e;
    }
  };
  return false;
}

/// return true iff any space has been read.
/// error is only returned if no space has been read.
fn readDumpableSpace(self: *Lexer, cur: *u21, comptime nl: bool) !bool {
  while(true) {
    switch (cur.*) {
      '\r' => if (nl) {
        if (try self.advancing(cur, Walker.nextAfterCR)) return true;
      } else break,
      '\n' => if (nl) {
        if (try self.advancing(cur, Walker.nextAfterLF)) return true;
      } else break,
      '\t', ' ' => {
        if (try self.advancing(cur, Walker.nextInline)) return true;
      },
      else => break,
    }
  }
  if (self.recent_end.byte_offset != self.walker.before.byte_offset) {
    self.cur_stored = cur.*;
    return true;
  } else return false;
}

fn checkEndCommand(self: *Lexer) bool {
  self.walker.mark();
  defer {
    self.walker.resetToMark();
  }
  var lookahead = self.walker.nextInline() catch return false;
  if (lookahead != 'e') return false;
  lookahead = self.walker.nextInline() catch return false;
  if (lookahead != 'n') return false;
  lookahead = self.walker.nextInline() catch return false;
  if (lookahead != 'd') return false;
  lookahead = self.walker.nextInline() catch return false;
  if (lookahead != '(') return false;
  self.cur_stored = self.walker.nextInline();
  if (self.matchEndCommand(false) != .call_id) return false;
  lookahead = self.cur_stored catch return false;
  return lookahead == ')';
}

fn matchEndCommand(self: *Lexer, search_skipped: bool) Token {
  var cur = self.cur_stored;
  while (cur) |val| {
    if (val != '\t' and val != ' ') break;
    cur = self.walker.nextInline();
  } else |_| {}
  const start = self.walker.before.byte_offset;
  while (true) {
    const val = cur catch break;
    if (!unicode.L.contains(unicode.category(val))) break;
    cur = self.walker.nextInline();
  }
  self.recent_id = self.walker.contentFrom(start);
  while (cur) |val| {
    if (val != '\t' and val != ' ') break;
    cur = self.walker.nextInline();
  } else |_| {}
  var ret: Token = undefined;
  self.cur_stored = cur;
  if (std.mem.eql(u8, self.level.id, self.recent_id)) {
    ret = .call_id;
  } else {
    ret = .skipping_call_id;
    var found = false;
    if (search_skipped) {
      var i = self.levels.items.len;
      while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, self.levels.items[i].id, self.recent_id)) {
          found = true;
          break;
        }
        ret = @as(Token, @enumFromInt(@intFromEnum(ret) + 1));
      }
    }
    if (!found) return .wrong_call_id;
  }
  return ret;
}

fn exprContinuation(
  self          : *Lexer,
  cur           : *u21,
  after_arglist : bool,
  allow_locations: bool,
) !?Token {
  switch (cur.*) {
    '[' => {
      // brackets are not special in the value of an assignment.
      if (!allow_locations) return null;
      self.cur_stored = self.walker.nextInline();
      self.bracket_after_arglist = after_arglist;
      self.state = .pending_bracket;
      return .bracket_open;
    },
    '(' => {
      if (after_arglist) {
        self.level = .{
          .indentation = undefined,
          .id = "",
          .end_char = self.level.end_char,
          .special = .disabled,
          .parens = self.paren_depth,
        };
      } else {
        try self.pushLevel();
      }
      self.paren_depth += 1;
      self.cur_stored = self.walker.nextInline();
      self.state = .arg_start;
      return .list_start;
    },
    ':' => {
      cur.* = self.walker.nextInline() catch |e| {
        self.cur_stored = e;
        if (self.paren_depth == 0) {
          if (!after_arglist) try self.pushLevel();
          return .blocks_sep;
        } else return try self.skipBlockArgs(after_arglist);
      };
      switch (cur.*) {
        ':' => {
          if (after_arglist) self.level = self.levels.pop().?;
          self.cur_stored = self.walker.nextInline();
          self.state = .after_access_colons;
          return .access;
        },
        ',' => {
          if (after_arglist) self.level = self.levels.pop().?;
          self.cur_stored = self.walker.nextInline();
          self.state = self.curBaseState();
          return .closer;
        },
        '=' => {
          if (after_arglist) self.level = self.levels.pop().?;
          self.cur_stored = self.walker.nextInline();
          self.state = .after_assign;
          return .assign;
        },
        else => {
          self.cur_stored = cur.*;
          if (self.paren_depth == 0) {
            if (!after_arglist) try self.pushLevel();
            self.state = .after_blocks_colon;
            return .blocks_sep;
          } else return try self.skipBlockArgs(after_arglist);
        },
      }
    },
    0...3, 5...8, 11...12, 14...31 => {
      self.cur_stored = self.walker.nextInline();
      return .illegal_code_point;
    },
    else => {
      return null;
    }
  }
}

/// Called at the ':' that starts block arguments inside of inline syntax, i.e.
/// an argument list `(…)`, inline locations `[…]` or an index. Block arguments
/// are illegal there. `cur_stored` is the character behind the ':'.
///
/// To report the error with as few follow-up errors as possible, this skips the
/// block arguments. They are lexed as if they were legal (in particular,
/// nested calls with block arguments and named blocks of the call are part of
/// them), and the resulting tokens are discarded, until
///
///  * a ',' or the closing character of the inline syntax is found in the
///    block arguments (not in nested blocks), or
///  * the source ends, or
///  * an `\end(…)` is found that ends the block arguments, i.e. it contains the
///    id of the call, no id that doesn't match any open call, or an id of a
///    call that is nested in the block arguments, or
///  * an `\end(…)` is found that contains the id of a call that encloses the
///    inline syntax.
///
/// In the first two cases and the last one, the block arguments are unclosed
/// and `illegal_unclosed_block_args_in_inline` is returned. The lexer then
/// continues behind the call, in front of the character or `\end(…)` that ended
/// the block arguments. That `\end(…)` ends the enclosing call and closes the
/// inline syntax (see `closing_inline`).
/// In the third case, the `\end(…)` is part of what is skipped, and
/// `illegal_block_args_in_inline` is returned.
fn skipBlockArgs(
  self         : *Lexer,
  after_arglist: bool,
) std.mem.Allocator.Error!Token {
  const alloc = self.intpr.allocator();
  const start_level  = self.level;
  const start_levels = try alloc.dupe(Level, self.levels.items);
  const start_paren  = self.paren_depth;
  const start_mods   = [2]?ModStart{
    self.colons_disabled_at, self.comments_disabled_at,
  };
  const enclosing =
    if (after_arglist) start_levels[start_levels.len - 1] else start_level;
  const opener: u8 = if (enclosing.special == .@"inline" or enclosing.index)
    '[' else '(';
  const closer: u8 = if (opener == '[') ']' else ')';

  if (!after_arglist) try self.pushLevel();
  // our level is the current level if there are this many parent levels.
  const own = self.levels.items.len;
  self.state = .after_blocks_colon;
  // while the block header is read, swallowing must not be entered since
  // swallowing ends the block, which we want to skip. Behind the header, the
  // block content is lexed like a legal block.
  var in_header = true;
  // number of opener characters in the block arguments that are not closed.
  var open: usize = 0;

  const Outcome = union(enum) {
    /// stopped in front of the character that terminates the block arguments.
    terminator,
    /// the source has ended.
    eof,
    /// consumed the '\end(…)' that ends the block arguments.
    own_end,
    /// stopped in front of the '\end(…)' of a parent call, whose start is the
    /// given cursor.
    parent_end: model.Cursor,
  };

  const outcome: Outcome = loop: while (true) {
    if (in_header and !switch (self.state) {
      .after_blocks_colon, .config_item_start, .config_item_arg,
      .after_config, .after_depth, .capture_start, .capture_param,
      .at_header => true,
      else => false,
    }) {
      in_header = false;
      self.paren_depth = 0;
    }
    const tok_start = self.recent_end;
    if (
      self.levels.items.len == own and (
        self.state == .in_block or self.state == .at_header or
        self.state == .after_blocks_colon
      )
    ) if (self.cur_stored) |c| {
      if (c == ',' or (c == closer and open == 0)) break :loop .terminator;
    } else |_| {};
    const tok = self.next() catch continue;
    if (self.levels.items.len < own) {
      // the level of the block arguments has ended without an end command.
      break :loop .terminator;
    }
    switch (tok) {
      .end_source => break :loop .eof,
      .literal => if (self.levels.items.len == own) {
        const text = self.walker.source.content[
          tok_start.byte_offset..self.recent_end.byte_offset];
        for (text, 0..) |c, i| {
          if (c == opener) {
            open += 1;
          } else if (c == closer and open > 0) {
            open -= 1;
          } else if (c == ',' or c == closer) {
            // the literal is read again, up to this character.
            var steps: usize = 0;
            for (text[0..i]) |b| if ((b & 0xC0) != 0x80) {
              steps += 1;
            };
            self.resumeAt(tok_start);
            while (steps > 0) : (steps -= 1) {
              self.cur_stored = self.walker.nextInline();
            }
            break :loop .terminator;
          }
        }
      },
      .block_end_open => {
        const depth = self.levels.items.len;
        const id_tok = self.next() catch continue;
        // index of the ended level, where our level has index `own` (counting
        // from the root, and the current level being the last one).
        const ended = switch (id_tok) {
          .call_id, .wrong_call_id, .no_block_call_id => depth,
          else => if (
            @intFromEnum(id_tok) >= @intFromEnum(Token.skipping_call_id)
          ) depth - id_tok.numSkippedEnds() else depth,
        };
        if (ended > own) continue;
        if (ended < own) break :loop .{.parent_end = tok_start};
        // skip the ')' that ends the end command.
        if (self.cur_stored) |c| if (c == ')') {
          self.cur_stored = self.walker.nextInline();
        } else {} else |_| {}
        break :loop .own_end;
      },
      else => {},
    }
  };

  if (outcome == .own_end) {
    // like after the end of a legal block.
    self.paren_depth = start_paren;
    self.state       = .after_id;
    self.recent_id   = "";
    return .illegal_block_args_in_inline;
  }
  switch (outcome) {
    .parent_end => |at| self.resumeAt(at),
    else => {},
  }
  // restore the state before the block arguments, as if they weren't there.
  self.levels.clearRetainingCapacity();
  try self.levels.appendSlice(alloc, start_levels);
  self.level                = start_level;
  self.paren_depth          = start_paren;
  self.colons_disabled_at   = start_mods[0];
  self.comments_disabled_at = start_mods[1];
  self.state                = if (after_arglist) .after_args else .after_id;
  switch (outcome) {
    .parent_end => self.closing_inline = true,
    else => {},
  }
  return .illegal_unclosed_block_args_in_inline;
}

pub const BracketMode = enum {
  /// the bracket starts an inline locations argument.
  locations,
  /// the bracket starts the arguments of an index. They are lexed like a list
  /// of arguments `(…)`, but closed by ']'.
  index,
};

/// continues after the token `bracket_open`. The parser must call this before
/// requesting the next token.
pub fn beginBracket(self: *Lexer, mode: BracketMode) !void {
  std.debug.assert(self.state == .pending_bracket);
  const after_arglist = self.bracket_after_arglist;
  switch (mode) {
    .locations => {
      if (!after_arglist) try self.pushLevel();
      self.level.special = .@"inline";
      self.level.flags_depth = 0;
      self.paren_depth += 1;
      self.state = .in_locations;
    },
    .index => {
      if (after_arglist) {
        self.level = .{
          .indentation = undefined,
          .id = "",
          .end_char = self.level.end_char,
          .special = .disabled,
          .index = true,
          .parens = self.paren_depth,
        };
      } else {
        try self.pushLevel();
        self.level.index = true;
      }
      self.paren_depth += 1;
      self.state = .arg_start;
    },
  }
}

fn pushLevel(self: *Lexer) !void {
  try self.levels.append(self.intpr.allocator(), self.level);
  self.level = .{
    .indentation = undefined,
    .tabs = null,
    .id = self.recent_id,
    .end_char = self.code_point,
    .special = .disabled,
    .parens = self.paren_depth,
  };
}

fn curBaseState(self: *Lexer) State {
  return if (self.level.special == .@"inline") (
    State.in_locations
  ) else if (self.paren_depth > 0) (
    State.in_arg
  ) else if (self.level.special == .disabled) (
    State.in_block
  ) else State.special_syntax;
}

pub fn disableColons(self: *Lexer) void {
  if (self.colons_disabled_at == null) {
    self.colons_disabled_at = ModStart{
      .level_index   = self.levels.items.len,
      .swallow_count = self.level.num_swallow,
    };
  }
}

pub fn disableComments(self: *Lexer) void {
  if (self.comments_disabled_at == null) {
    self.comments_disabled_at = ModStart{
      .level_index   = self.levels.items.len,
      .swallow_count = self.level.num_swallow,
    };
  }
}

/// the state of the lexer after a block header has ended. Block headers are
/// read in all kinds of content; the lexer continues with that content.
fn afterHeaderState(self: *Lexer) State {
  return switch (self.level.special) {
    .disabled  => .at_header,
    .block     => .special_syntax,
    .@"inline" => .in_locations,
  };
}

pub fn enableSpecialSyntax(self: *Lexer) void {
  // inline locations are already being lexed in their own mode.
  if (self.level.special == .@"inline") return;
  self.level.special = .block;
  if (self.state != .check_indent and (self.cur_stored catch 0) != 4) {
    std.debug.panic(
      "{}: enableSpecialSyntax called in state .{s} (should be .check_indent)",
      .{self.walker.source.at(self.recent_end), @tagName(self.state)});
  }
  self.state = .special_syntax_check_indent;
}

/// continues lexing prose at the given position, which must be the start of a
/// token. This is used when the verse parser hands the walker back to the
/// prose parser: `at` is the namespace character of the `\end(…)` that ends
/// the verse block, or the end of the source.
pub fn resumeAt(self: *Lexer, at: model.Cursor) void {
  self.walker.marked = at;
  self.walker.resetToMark();
  self.cur_stored = std.unicode.utf8Decode(self.walker.lastUtf8Unit());
  self.recent_end = at;
  self.state      = .in_block;
}

/// continues lexing at a block name `:name:` that ends the verse content of a
/// swallowing block. It is the first character of its line.
pub fn resumeAtBlockName(self: *Lexer, at: model.Cursor) void {
  self.resumeAt(at);
  self.state = .check_block_name;
}

/// continues lexing at the start of a block header `<…>`, which the verse
/// parser has found. The prose parser reads it, see `Impl.startBlockHeader`.
pub fn resumeAtHeader(self: *Lexer, at: model.Cursor) void {
  self.resumeAt(at);
  self.state = .after_blocks_colon;
}

/// starts a block of prose inside verse content at `at`, behind the `{` and the
/// header of the block. The content starts in the next line, and the block ends
/// at a `}` that is the first character of a line apart from whitespace.
pub fn beginHostedBlock(self: *Lexer, at: model.Cursor) !void {
  self.resumeAt(at);
  try self.levels.append(self.intpr.allocator(), self.level);
  self.level = .{
    .indentation = undefined,
    .tabs        = null,
    .id          = "}",
    .end_char    = 0x110000,
    .special     = .disabled,
    .verse_host  = true,
  };
  self.state            = .at_header;
  self.newline_count    = 0;
  self.keep_indentation = false;
}

pub fn readBlockHeader(self: *Lexer) void {
  std.debug.assert(
    self.state == .special_syntax or self.state == .in_locations);
  self.state = .after_blocks_colon;
}

/// block headers are aborted on the first error, to avoid parsing large
/// chunks of code as block header if it's not properly closed.
pub fn abortBlockHeader(self: *Lexer, had_newline: bool) void {
  self.state = if (self.level.special == .disabled) (
    if (had_newline) State.indent_capture else State.at_header
  ) else self.afterHeaderState();
}

pub fn abortCaptureList(self: *Lexer) void {
  self.state = self.afterHeaderState();
}

/// must be called when a structure imposes implicit swallowing.
pub fn implicitSwallowOccurred(self: *Lexer) void {
  self.level.num_swallow += 1;
}

/// must be called when a level ends implicitly via swallowing.
/// tells the lexer it must check whether it needs to revert disabled
/// comments or colons.
pub fn swallowEndOccurred(self: *Lexer) void {
  self.level.num_swallow -= 1;
  for (self.mods()) |mod| {
    if (mod.*) |*ms| {
      if (self.levels.items.len == ms.level_index) {
        // this is only called right after another swallow occurred, which ends
        // a previous swallow. any *new* config pushed will have its swallow_count
        // above the current level's swallow and we need to preserve those, but
        // and all configs on the current level since they belong to a previous
        // swallow that has now ended.
        if (self.level.num_swallow == ms.swallow_count) {
          mod.* = null;
        } else if (self.level.num_swallow < ms.swallow_count) {
          // puts the swallow config of the new level on the current level, so
          // that it later can properly end.
          ms.swallow_count -= 1;
        }
      }
    }
  }
}