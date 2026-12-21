const std = @import("std");

const errors = @import("../errors.zig");
const model  = @import("../model.zig");
const Trace  = @import("Trace.zig");

/// the innermost entry of the chain of calls that is being processed, see
/// `Trace`. The chain is passed to `traceFn` after every error.
trace: ?*const Trace = null,

/// called after an error has been reported if there is a chain of calls that
/// led to it. Reporters that don't care about the chain may leave this null.
traceFn: ?*const fn(
  reporter: *@This(),
  trace   : *const Trace,
) void = null,

/// reports a warning. Reporters that do not care about warnings may leave this
/// null.
warningFn: ?*const fn(
  reporter: *@This(),
  id      : errors.Warning,
  pos     : model.Position,
) void = null,

lexerErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.LexerError,
  pos     : model.Position,
) void,

parserErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.GenericParserError,
  pos     : model.Position,
) void,

wrongItemErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.WrongItemError,
  pos     : model.Position,
  expected: []const errors.WrongItemError.ItemDescr,
  got     : errors.WrongItemError.ItemDescr,
) void,

scalarErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.ScalarError,
  pos     : model.Position,
  repr    : []const u8,
) void,

wrongIdErrorFn: *const fn(
  reporter  : *@This(),
  id        : errors.WrongIdError,
  pos       : model.Position,
  expected  : []const u8,
  got       : []const u8,
  defined_at: model.Position,
) void,

previousOccurenceFn: *const fn(
  reporter: *@This(),
  id      : errors.PreviousOccurenceError,
  repr    : []const u8,
  pos     : model.Position,
  previous: model.Position,
) void,

posChainFn: *const fn(
  reporter  : *@This(),
  id        : errors.PositionChainError,
  pos       : model.Position,
  references: []model.Position,
) void,

typeErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.TypeError,
  types   : []const model.SpecType,
) void,

constructionErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.ConstructionError,
  pos     : model.Position,
  t       : model.Type,
  repr    : []const u8,
) void,

runtimeErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.RuntimeError,
  pos     : model.Position,
  msg     : []const u8,
) void,

systemNyErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.SystemNyError,
  pos     : model.Position,
  msg     : []const u8,
) void,

fileErrorFn: *const fn(
  reporter: *@This(),
  id      : errors.FileError,
  pos     : model.Position,
  path    : []const u8,
  message : []const u8,
) void,