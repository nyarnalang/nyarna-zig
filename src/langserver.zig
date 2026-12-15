//! The Nyarna language server, started via `nyarna lsp`. Communicates with
//! the client via stdio.
//!
//! Since Nyarna code can change the syntax (command characters, comment
//! character, …), highlighting requires processing the document. The server
//! currently provides syntax highlighting via semantic tokens and nothing
//! else. Each request processes the whole document from scratch.

const std = @import("std");

const generated = @import("generated");
const lsp       = @import("lsp");
const nyarna    = @import("nyarna.zig");

const Loader = nyarna.Loader;
const model  = nyarna.model;
const types  = lsp.types;

/// the semantic token types reported to the client. The tag names form the
/// legend, so a token's type is encoded as the value's index.
const TokenType = enum(u32) {
  comment, escape, keyword, type, function, variable, parameter, operator,
  property, string, number,

  /// Text does not yield a token.
  fn from(role: nyarna.SyntaxItem.Role) ?TokenType {
    return switch (role) {
      .text     => null,
      .comment  => .comment,
      .escape   => .escape,
      .string   => .string,
      .number   => .number,
      .plain_ref => null,
      .keyword  => .keyword,
      .type_ref => .type,
      .func_ref => .function,
      .symref   => .variable,
      .arg_name => .parameter,
      .special  => .operator,
      .tag      => .property,
    };
  }
};

/// Resolver for the `doc` namespace. Serves the main module from the editor's
/// buffer, and resolves other modules via the file system relative to the
/// main module's directory, if there is one.
const DocResolver = struct {
  api    : Loader.Resolver,
  fs     : ?Loader.FileSystemResolver,
  cursor : Loader.Resolver.Cursor,
  /// must end with four EOT characters.
  content: []const u8,

  fn init(
    io     : std.Io,
    dir    : ?[]const u8,
    name   : []const u8,
    content: []const u8,
  ) DocResolver {
    return .{
      .api     = .{.resolveFn = resolve, .getSourceFn = getSource},
      .fs      = if (dir) |d| Loader.FileSystemResolver.init(io, d) else null,
      .cursor  = .{.name = name},
      .content = content,
    };
  }

  fn resolve(
    res      : *Loader.Resolver,
    allocator: std.mem.Allocator,
    path     : []const u8,
    pos      : model.Position,
    logger   : *nyarna.errors.Handler,
  ) std.mem.Allocator.Error!?*Loader.Resolver.Cursor {
    const self: *DocResolver = @fieldParentPtr("api", res);
    if (std.mem.eql(u8, path, self.cursor.name)) return &self.cursor;
    if (self.fs) |*fs| return fs.api.resolve(allocator, path, pos, logger);
    return null;
  }

  fn getSource(
    res       : *Loader.Resolver,
    allocator : std.mem.Allocator,
    cursor    : *Loader.Resolver.Cursor,
    descriptor: *const model.Source.Descriptor,
    logger    : *nyarna.errors.Handler,
  ) std.mem.Allocator.Error!?*model.Source {
    const self: *DocResolver = @fieldParentPtr("api", res);
    if (cursor != &self.cursor) {
      const fs = &self.fs.?;
      return fs.api.getSourceFn(&fs.api, allocator, cursor, descriptor, logger);
    }
    const ret = try allocator.create(model.Source);
    ret.* = .{
      .meta        = descriptor,
      .content     = self.content,
      .offsets     = .{},
      .locator_ctx = descriptor.genLocatorCtx(),
    };
    return ret;
  }
};

/// A highlighted range of the document.
const Item = struct {
  start: usize,
  end  : usize,
  kind : TokenType,
};

/// processes the main module served by `doc` until its parsing has finished
/// and pushes all highlighted items to `items`. Imported modules are loaded
/// fully, keyword calls in the main module are evaluated. Errors in the
/// processed code are ignored.
///
/// If `system` is true, the main module is processed like system.ny (see
/// Processor.initSystemModule), so that the bootstrapping symbols are known.
///
/// The items pushed before an error is returned are valid.
fn highlight(
  allocator: std.mem.Allocator,
  stdlib   : *Loader.Resolver,
  doc      : *DocResolver,
  system   : bool,
  arena    : std.mem.Allocator,
  items    : *std.ArrayList(Item),
) !void {
  var ignore = nyarna.errors.Ignore.init();
  var proc = try nyarna.Processor.init(
    allocator, nyarna.default_stack_size, &ignore.reporter, stdlib
  );
  defer proc.deinit();
  const main_loader = if (system) (
    try proc.initSystemModule(&doc.api, doc.cursor.name, .out)
  ) else try proc.initMainModule(&doc.api, doc.cursor.name, .out);
  defer main_loader.destroy();
  const globals = main_loader.loader.data;
  // index of the main module in globals.known_modules. Otherwise, index 0 is
  // system.ny.
  const main_index: usize = if (system) 0 else 1;

  const main_ml = switch (globals.known_modules.values()[main_index]) {
    .require_module, .require_options => |ml| ml,
    else => unreachable,
  };

  // items that are references to symbols not known when they were emitted.
  var refs: std.ArrayList(
    struct { index: usize, ref: nyarna.SyntaxItem.Ref }
  ) = .empty;
  var from: usize = 0;
  // set when parsing has been interrupted. If parsing is interrupted again
  // without progress, we bail out instead of looping forever.
  var stalled = false;
  parse: while (true) {
    const ml = while (globals.lastLoadingModule()) |index| {
      const loader = switch (globals.known_modules.values()[index]) {
        .require_options, .require_module => |ml| ml,
        .parsed, .loaded, .pushed_param   => unreachable,
      };
      if (index == main_index) break loader;
      _ = try loader.work();
      switch (loader.state) {
        .finished, .poison => {
          globals.known_modules.values()[index] =
            .{.loaded = try loader.finalize()};
        },
        else => {},
      }
      stalled = false;
    } else break :parse;

    switch (ml.state) {
      .initial => {
        try ml.loader.interpreter.importModuleSyms(
          try ml.implicitModule(), 0
        );
        try ml.parser.start(ml.loader.interpreter, ml.source, false);
        ml.state = .parsing;
      },
      // we have no arguments to give. missing arguments become poison.
      .encountered_options => {
        try ml.finalizeOptions(model.Position.intrinsic());
      },
      .parsing => {
        const item = (
          ml.parser.next(from) catch |err| switch (err) {
            error.referred_module_unavailable, error.encountered_options => {
              if (stalled) break :parse;
              stalled = true;
              continue;
            },
            else => |e| return e,
          }
        ) orelse break :parse;
        stalled = false;
        const start = from;
        from += item.length;
        // a reference that is not highlighted yet may turn out to be a type or
        // function, so it gets a placeholder.
        const kind = TokenType.from(item.role) orelse (
          if (item.ref != null) TokenType.variable else null);
        if (kind) |k| {
          if (item.ref) |ref| {
            try refs.append(arena, .{.index = items.items.len, .ref = ref});
          }
          try items.append(arena, .{.start = start, .end = from, .kind = k});
        }
      },
      .interpreting, .finished, .poison => break :parse,
    }
  }

  // second pass: references that were unknown when emitted, e.g. forward
  // references in \declare, have been resolved by now.
  for (refs.items) |ref| {
    const role = ref.ref.role(main_ml.loader.interpreter);
    const item = &items.items[ref.index];
    if (TokenType.from(role)) |kind| item.kind = kind
    // the placeholder of a reference that stays unhighlighted is dropped.
    else if (role == .plain_ref) item.end = item.start;
  }
}

/// encodes the items as semantic tokens [LSP 3.17]. Items spanning multiple
/// lines are split into one token per line, since we don't require the
/// client to support multiline tokens.
fn encodeTokens(
  arena   : std.mem.Allocator,
  text    : []const u8,
  items   : []const Item,
  encoding: lsp.offsets.Encoding,
) ![]const u32 {
  var data: std.ArrayList(u32) = .empty;
  var line      : u32   = 0;
  var line_start: usize = 0;
  var scanned   : usize = 0;
  var prev_line : u32   = 0;
  var prev_char : u32   = 0;
  for (items) |item| {
    const end = @min(item.end, text.len);
    var start = item.start;
    while (start < end) {
      while (scanned < start) : (scanned += 1) if (text[scanned] == '\n') {
        line += 1;
        line_start = scanned + 1;
      };
      const seg_end = std.mem.findScalarPos(u8, text[0..end], start, '\n')
        orelse end;
      var content_end = seg_end;
      if (content_end > start and text[content_end - 1] == '\r') {
        content_end -= 1;
      }
      if (content_end > start) {
        const char: u32 = @intCast(
          lsp.offsets.countCodeUnits(text[line_start..start], encoding)
        );
        const length: u32 = @intCast(
          lsp.offsets.countCodeUnits(text[start..content_end], encoding)
        );
        try data.appendSlice(arena, &.{
          line - prev_line,
          if (line == prev_line) char - prev_char else char,
          length, @intFromEnum(item.kind), 0,
        });
        prev_line = line;
        prev_char = char;
      }
      start = seg_end + 1;
    }
  }
  return data.items;
}

/// location of a document in the file system, derived from its URI.
const DocLocation = struct {
  /// absolute path of the containing directory. null if the document is not
  /// a file.
  dir : ?[]const u8,
  /// module name of the document. Empty if the document is not a file.
  name: []const u8,

  const none = DocLocation{.dir = null, .name = ""};

  /// whether the document is the system.ny of a stdlib, i.e. a file named
  /// system.ny next to a meta.ny.
  fn isSystemNy(
    self : DocLocation,
    io   : std.Io,
    arena: std.mem.Allocator,
  ) !bool {
    const dir = self.dir orelse return false;
    if (!std.mem.eql(u8, self.name, "system")) return false;
    const meta = try std.fs.path.join(arena, &.{dir, "meta.ny"});
    std.Io.Dir.accessAbsolute(io, meta, .{}) catch return false;
    return true;
  }

  fn fromUri(arena: std.mem.Allocator, uri: []const u8) !DocLocation {
    const parsed = std.Uri.parse(uri) catch return none;
    if (!std.mem.eql(u8, parsed.scheme, "file")) return none;
    var path = try parsed.path.toRawMaybeAlloc(arena);
    // file:///C:/foo on Windows
    if (
      @import("builtin").os.tag == .windows and path.len > 2 and
      path[0] == '/' and path[2] == ':'
    ) path = path[1..];
    if (!std.fs.path.isAbsolute(path)) return none;
    const dir = std.fs.path.dirname(path) orelse return none;
    const base = std.fs.path.basename(path);
    return .{
      .dir  = dir,
      .name = if (std.mem.endsWith(u8, base, ".ny")) (
        base[0..base.len - 3]
      ) else base,
    };
  }
};

pub const Handler = struct {
  gpa      : std.mem.Allocator,
  io       : std.Io,
  stdlib   : *Loader.Resolver,
  /// open documents by URI. Keys and values are owned.
  documents: std.array_hash_map.String([]u8) = .empty,
  /// negotiated in `initialize`.
  encoding : lsp.offsets.Encoding = .@"utf-16",

  fn deinit(self: *Handler) void {
    for (self.documents.keys(), self.documents.values()) |key, value| {
      self.gpa.free(key);
      self.gpa.free(value);
    }
    self.documents.deinit(self.gpa);
  }

  pub fn initialize(
    self  : *Handler,
    _     : std.mem.Allocator,
    params: types.InitializeParams,
  ) types.InitializeResult {
    // prefer UTF-8 since that's what nyarna uses internally.
    if (params.capabilities.general) |general| {
      for (general.positionEncodings orelse &.{}) |encoding| {
        switch (encoding) {
          .@"utf-8" => {
            self.encoding = .@"utf-8";
            break;
          },
          .@"utf-32" => self.encoding = .@"utf-32",
          else       => {},
        }
      }
    }
    const capabilities = types.ServerCapabilities{
      .positionEncoding = switch (self.encoding) {
        .@"utf-8"  => .@"utf-8",
        .@"utf-16" => .@"utf-16",
        .@"utf-32" => .@"utf-32",
      },
      .textDocumentSync = .{.text_document_sync_options = .{
        .openClose = true,
        .change    = .Incremental,
      }},
      .semanticTokensProvider = .{.semantic_tokens_options = .{
        .legend = .{
          .tokenTypes     = @typeInfo(TokenType).@"enum".field_names,
          .tokenModifiers = &.{},
        },
        .full = .{.bool = true},
      }},
    };
    if (@import("builtin").mode == .debug) {
      lsp.basic_server.validateServerCapabilities(Handler, capabilities);
    }
    return .{
      .serverInfo   = .{.name = "nyarna", .version = generated.version},
      .capabilities = capabilities,
    };
  }

  pub fn initialized(
    _: *Handler,
    _: std.mem.Allocator,
    _: types.InitializedParams,
  ) void {}

  pub fn shutdown(_: *Handler, _: std.mem.Allocator, _: void) ?void {
    return null;
  }

  pub fn exit(_: *Handler, _: std.mem.Allocator, _: void) void {}

  /// we don't send requests to the client.
  pub fn onResponse(
    _: *Handler,
    _: std.mem.Allocator,
    _: lsp.JsonRPCMessage.Response,
  ) void {
    std.log.warn("unexpected response from client", .{});
  }

  pub fn @"textDocument/didOpen"(
    self  : *Handler,
    _     : std.mem.Allocator,
    params: types.TextDocument.DidOpenParams,
  ) !void {
    const text = try self.gpa.dupe(u8, params.textDocument.text);
    errdefer self.gpa.free(text);
    const res =
      try self.documents.getOrPut(self.gpa, params.textDocument.uri);
    if (res.found_existing) {
      self.gpa.free(res.value_ptr.*);
    } else {
      errdefer _ = self.documents.swapRemove(params.textDocument.uri);
      res.key_ptr.* = try self.gpa.dupe(u8, params.textDocument.uri);
    }
    res.value_ptr.* = text;
  }

  pub fn @"textDocument/didChange"(
    self  : *Handler,
    _     : std.mem.Allocator,
    params: types.TextDocument.DidChangeParams,
  ) !void {
    const text = self.documents.getPtr(params.textDocument.uri) orelse {
      std.log.warn(
        "change of unknown document: '{s}'", .{params.textDocument.uri}
      );
      return;
    };
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(self.gpa);
    try buffer.appendSlice(self.gpa, text.*);
    for (params.contentChanges) |change| switch (change) {
      .text_document_content_change_whole_document => |whole| {
        buffer.clearRetainingCapacity();
        try buffer.appendSlice(self.gpa, whole.text);
      },
      .text_document_content_change_partial => |partial| {
        const loc =
          lsp.offsets.rangeToLoc(buffer.items, partial.range, self.encoding);
        try buffer.replaceRange(
          self.gpa, loc.start, loc.end - loc.start, partial.text
        );
      },
    };
    const new_text = try buffer.toOwnedSlice(self.gpa);
    self.gpa.free(text.*);
    text.* = new_text;
  }

  pub fn @"textDocument/didClose"(
    self  : *Handler,
    _     : std.mem.Allocator,
    params: types.TextDocument.DidCloseParams,
  ) void {
    const entry =
      self.documents.fetchSwapRemove(params.textDocument.uri) orelse return;
    self.gpa.free(entry.key);
    self.gpa.free(entry.value);
  }

  pub fn @"textDocument/semanticTokens/full"(
    self  : *Handler,
    arena : std.mem.Allocator,
    params: types.semantic_tokens.Params,
  ) !?types.semantic_tokens.Result {
    const uri  = params.textDocument.uri;
    const text = self.documents.get(uri) orelse return null;
    const location = try DocLocation.fromUri(arena, uri);

    const content = try arena.alloc(u8, text.len + 4);
    @memcpy(content[0..text.len], text);
    @memcpy(content[text.len..], "\x04\x04\x04\x04");
    var doc = DocResolver.init(self.io, location.dir, location.name, content);

    var items: std.ArrayList(Item) = .empty;
    const system = try location.isSystemNy(self.io, arena);
    highlight(
      self.gpa, self.stdlib, &doc, system, arena, &items
    ) catch |err| {
      // report what we got so far.
      std.log.err("highlighting '{s}' failed: {s}", .{uri, @errorName(err)});
    };
    return .{
      .data = try encodeTokens(arena, text, items.items, self.encoding),
    };
  }
};

/// runs the language server on stdin/stdout until the client sends `exit`.
pub fn run(
  io    : std.Io,
  gpa   : std.mem.Allocator,
  stdlib: *Loader.Resolver,
) !void {
  var read_buffer: [256]u8 = undefined;
  var transport =
    lsp.Transport.Stdio.init(&read_buffer, .stdin(), .stdout());

  var handler = Handler{
    .gpa    = gpa,
    .io     = io,
    .stdlib = stdlib,
  };
  defer handler.deinit();

  try lsp.basic_server.run(
    io, gpa, &transport.transport, &handler, std.log.err
  );
}
