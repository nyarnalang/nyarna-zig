const std = @import("std");

const CycleResolution = @import("Interpreter/CycleResolution.zig");
const nyarna            = @import("../nyarna.zig");
const unicode           = @import("unicode.zig");

const Context     = nyarna.Context;
const Evaluator   = nyarna.Evaluator;
const Interpreter = nyarna.Interpreter;
const model       = nyarna.model;

pub const magic        = @import("lib/magic.zig");
pub const system       = @import("lib/system.zig");
pub const constructors = @import("lib/constructors.zig");
pub const meta         = @import("lib/meta.zig");

const last = @import("helpers.zig").last;

/// A provider implements all external functions for a certain Nyarna module.
pub const Provider = struct {
  pub const KeywordWrapper = *const fn(
    ctx        : *Interpreter,
    pos        : model.Position,
    stack_frame: [*]model.StackItem,
  ) nyarna.Error!*model.Node;
  pub const BuiltinWrapper = *const fn(
    ctx        : *Evaluator,
    pos        : model.Position,
    stack_frame: [*]model.StackItem,
  ) nyarna.Error!*model.Value;

  getKeyword: *const fn(name: []const u8) ?KeywordWrapper,
  getBuiltin: *const fn(name: []const u8) ?BuiltinWrapper,
  /// number of parameters the implementation with the given name takes from
  /// the stack frame, i.e. without the leading Interpreter / Evaluator and
  /// Position parameters. null if there is no such implementation.
  getParamCount: *const fn(name: []const u8, keyword: bool) ?usize,

  fn Params(comptime fn_decl: std.lang.Type.Fn) type {
    var types: [fn_decl.param_types.len]type = undefined;
    for (fn_decl.param_types, 0..) |param_type, index| {
      types[index] = param_type.?;
    }
    const final = types;
    return @Tuple(&final);
  }

  /// Wrapper takes a struct containing only function definitions, and returns
  /// a type that has an init() function and a `provider` field.
  /// init() will fill provider.functions with wrapper functions that unwrap
  /// the given args and calls the original function.
  pub fn Wrapper(comptime impls: type) type {
    comptime {
      std.debug.assert(@typeInfo(impls) == .@"struct");
    }

    const decls = @typeInfo(impls).@"struct".decl_names;

    return struct {
      const Self = @This();

      provider: Provider,

      fn getTypedValue(
        comptime T    : type,
                 v    : *model.Value,
                 intpr: anytype,
      ) T {
        return switch (T) {
          model.Type => v.data.@"type".t,
          else => switch (@typeInfo(T)) {
            .int      => @as(T, @intCast(v.data.num.content.toInt().?)),
            .optional => |opt| if (v.data == .void) null
                               else getTypedValue(opt.child, v, intpr),
            .pointer  => |ptr| switch (ptr.child) {
              model.Node              => blk: {
                reportCaptures(intpr, &v.data.ast, 0);
                break :blk v.data.ast.root;
              },
              model.Node.Varmap       => blk: {
                reportCaptures(intpr, &v.data.ast, 0);
                break :blk &v.data.ast.root.data.varmap;
              },
              model.Value             => v,
              model.Value.Ast         => &v.data.ast,
              model.Value.BlockHeader => &v.data.block_header,
              model.Value.Concat      => &v.data.concat,
              model.Value.Definition  => &v.data.definition,
              model.Value.Enum        => &v.data.@"enum",
              model.Value.FuncRef     => &v.data.funcref,
              model.Value.NumScalar   => &v.data.num,
              model.Value.List        => &v.data.list,
              model.Value.Location    => &v.data.location,
              model.Value.HashMap     => &v.data.hashmap,
              model.Value.Record      => &v.data.record,
              model.Value.Seq         => &v.data.seq,
              model.Value.SchemaDef   => &v.data.schema_def,
              model.Value.TextScalar  => &v.data.text,
              model.Value.TypeVal     => &v.data.@"type",
              u8 =>
                if (ptr.attrs.@"const" and ptr.size == .slice)
                  v.data.text.content
                else std.debug.panic(
                  "invalid native parameter type: {s}", .{@typeName(T)}),
              else => std.debug.panic(
                "invalid native parameter type: {s}", .{@typeName(T)}),
            },
            else   => unreachable,
          },
        };
      }

      fn SingleWrapper(
        comptime FirstArg: type,
        comptime name    : []const u8,
        comptime Ret     : type,
      ) type {
        const item = @typeInfo(@TypeOf(@field(impls, name)));
        return struct {
          fn wrapper(
            ctx        : FirstArg,
            pos        : model.Position,
            stack_frame: [*]model.StackItem,
          ) nyarna.Error!*Ret {
            var unwrapped: Params(item.@"fn") = undefined;
            inline for (item.@"fn".param_types, 0..) |param_type, index| {
              unwrapped[index] = switch (index) {
                0 => ctx,
                1 => pos,
                else =>
                  getTypedValue(
                    param_type.?, stack_frame[index - 2].value, ctx),
              };
            }
            return @call(.auto, @field(impls, name), unwrapped);
          }
        };
      }

      fn ImplWrapper(comptime keyword: bool, comptime F: type) type {
        const FirstArg = if (keyword) *Interpreter else *Evaluator;
        return struct {
          fn getImpl(name: []const u8) ?F {
            inline for (decls) |decl| {
              const item = @typeInfo(@TypeOf(@field(impls, decl)));
              if (item != .@"fn") {
                std.debug.panic("unexpected item in provider " ++
                  "(expected only fn decls): {s}", .{@tagName(item)});
                unreachable;
              }
              if (
                item.@"fn".param_types[0].? != FirstArg
              ) continue;
              if (std.hash_map.eqlString(name, decl)) {
                return SingleWrapper(FirstArg, decl,
                  if (keyword) model.Node else model.Value).wrapper;
              }
            }
            return null;
          }

          fn getParamCount(name: []const u8) ?usize {
            inline for (decls) |decl| {
              const item = @typeInfo(@TypeOf(@field(impls, decl)));
              if (
                item.@"fn".param_types[0].? == FirstArg and
                std.hash_map.eqlString(name, decl)
              ) return item.@"fn".param_types.len - 2;
            }
            return null;
          }
        };
      }

      fn getParamCount(name: []const u8, keyword: bool) ?usize {
        return if (keyword)
          ImplWrapper(true, KeywordWrapper).getParamCount(name)
        else ImplWrapper(false, BuiltinWrapper).getParamCount(name);
      }

      fn getKeyword(name: []const u8) ?KeywordWrapper {
        return ImplWrapper(true, KeywordWrapper).getImpl(name);
      }

      fn getBuiltin(name: []const u8) ?BuiltinWrapper {
        return ImplWrapper(false, BuiltinWrapper).getImpl(name);
      }

      pub fn init() Self {
        return .{
          .provider = .{
            .getKeyword    = getKeyword,
            .getBuiltin    = getBuiltin,
            .getParamCount = getParamCount,
          },
        };
      }
    };
  }
};

/// result of binding a declaration to its native implementation.
pub fn BindResult(comptime T: type) type {
  return union(enum) {
    found: T,
    /// there is no implementation with the given name.
    unknown,
    /// the implementation's parameters do not match the declaration. This has
    /// already been reported.
    mismatch,
  };
}

/// registers the native implementation with the given name. `num_params` is
/// the number of parameters the declaration puts on the stack frame,
/// including the namespace for namespace-dependent functions.
pub fn registerExtImpl(
  ctx       : Context,
  p         : *const Provider,
  name      : []const u8,
  is_keyword: bool,
  num_params: usize,
  pos       : model.Position,
) !BindResult(usize) {
  const actual = p.getParamCount(name, is_keyword) orelse return .unknown;
  if (actual != num_params) {
    // the implementation would read the wrong stack items.
    ctx.logger.ImplSignatureMismatch(pos, try ctx.global().print(
      "implementation of '{s}' takes {} arguments, declaration gives {}",
      .{name, actual, num_params}));
    return .mismatch;
  }
  if (is_keyword) {
    try ctx.data.keyword_registry.append(ctx.global(), p.getKeyword(name).?);
    return .{.found = ctx.data.keyword_registry.items.len - 1};
  } else {
    try ctx.data.builtin_registry.append(ctx.global(), p.getBuiltin(name).?);
    return .{.found = ctx.data.builtin_registry.items.len - 1};
  }
}

fn registerGenericImpl(
  ctx : Context,
  p   : *const Provider,
  name: []const u8,
) !usize {
  const impl = p.getBuiltin(name) orelse (
    std.debug.panic("don't know generic builtin: {s}\n", .{name})
  );
  try ctx.data.builtin_registry.append(ctx.global(), impl);
  return ctx.data.builtin_registry.items.len - 1;
}

pub fn extFunc(
  ctx         : Context,
  impl_name   : []const u8,
  bres        : nyarna.Types.SigBuilderResult,
  ns_dependent: bool,
  p           : *const Provider,
  pos         : model.Position,
) !BindResult(*model.Function) {
  const num_params =
    bres.sig.parameters.len + @as(usize, if (ns_dependent) 1 else 0);
  const index = switch (
    try registerExtImpl(
      ctx, p, impl_name, bres.sig.isKeyword(), num_params, pos)
  ) {
    .found    => |i| i,
    .unknown  => return .unknown,
    .mismatch => return .mismatch,
  };
  const container = try ctx.global().create(model.VariableContainer);
  container.* = .{
    .num_values = @as(u15, @intCast(bres.sig.parameters.len)),
  };
  const ret = try ctx.global().create(model.Function);
  ret.* = .{
    .callable   = try bres.createCallable(ctx.global(), .function),
    .defined_at = model.Position.intrinsic(),
    .data       = .{.ext = .{
      .ns_dependent = ns_dependent,
      .impl_index   = index,
    }},
    .name      = null,
    .variables = container,
  };
  return .{.found = ret};
}

pub fn reportCaptures(
  intpr: *Interpreter,
  ast: *model.Value.Ast,
  allowed: usize,
) void {
  if (ast.capture.len > allowed) {
    intpr.ctx.logger.UnexpectedCaptureVars(
      ast.capture[allowed].pos.span(last(ast.capture).pos));
    ast.capture = ast.capture[0..allowed];
  }
}