//! The Evaluator implements evaluation of expressions, which returns values.

const builtin = @import("builtin");
const std     = @import("std");

const highlight   = @import("highlight.zig");
const nyarna      = @import("../nyarna.zig");

const Interpreter = nyarna.Interpreter;
const model       = nyarna.model;
const Types       = nyarna.Types;

const Evaluator = @This();

ctx: nyarna.Context,
// current type that is being called. used by type constructors that need to
// behave depending on the target type

/// current context type. This is used for:
/// - type constructors that need to behave depending on the returned type
/// - builtin functions in the namespace of a type, which could result from
///   prototype functions and thus might not know the type they're called on.
target_type: model.Type = undefined,

const line_feeds = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n";

fn lineFeeds(self: *Evaluator, num: usize) ![]const u8 {
  if (num <= line_feeds.len) return line_feeds[0..num];
  const ret = try self.ctx.global().alloc(u8, num);
  @memset(ret, '\n');
  return ret;
}

pub fn allocateStackFrame(
  self         : *Evaluator,
  num_variables: usize,
  prev_frame   : ?[*]model.StackItem
) ![*]model.StackItem {
  const data = self.ctx.data;
  if (
    (@intFromPtr(data.stack_ptr) - @intFromPtr(data.stack.ptr))
    / @sizeOf(model.StackItem) + num_variables > data.stack.len
  ) {
    return nyarna.Error.nyarna_stack_overflow;
  }
  const ret = data.stack_ptr;
  data.stack_ptr += num_variables + 1;
  ret[0] = .{.frame_ref = prev_frame};
  // empty slots are null, so that releasing the frame's variables can tell
  // whether a variable has been assigned.
  for (ret[1..1 + num_variables]) |*slot| slot.* = .{.frame_ref = null};
  return ret;
}

/// the value held by a stack slot, or null if the slot is empty.
fn slotValue(slot: *const model.StackItem) ?*model.Value {
  const raw: ?*anyopaque = @ptrCast(slot.frame_ref);
  return if (raw) |ptr| @ptrCast(@alignCast(ptr)) else null;
}

/// releases the references held by the variables of a frame, that is, all slots
/// that are not parameters.
fn releaseVariables(slots: []const model.StackItem) void {
  for (slots) |*slot| if (slotValue(slot)) |val| val.release();
}

/// releases the references held by non-`{mut}` parameters.
/// `{mut}` parameters do not hold a reference.
fn releaseParameters(
  args  : [*]const model.StackItem,
  params: []const model.Signature.Parameter,
) void {
  for (params, 0..) |param, i| if (param.capture != .mut) {
    if (slotValue(&args[i])) |val| val.release();
  };
}

/// releases the references held by a function frame. `frame` points to the
/// frame's header, the parameters are at its end.
fn releaseFrame(
  frame     : [*]const model.StackItem,
  num_values: usize,
  params    : []const model.Signature.Parameter,
) void {
  const num_vars = num_values - params.len;
  releaseVariables(frame[1..1 + num_vars]);
  releaseParameters(frame + 1 + num_vars, params);
}

/// makes the result of a call to a builtin an owned value (the evaluation of a
/// call increases the reference counter of its result). Keywords return nodes.
fn ownResult(impl_ctx: anytype, result: anytype) void {
  if (comptime @TypeOf(impl_ctx) == *Evaluator) result.retain();
}

fn setupParameterStackFrame(
  self        : *Evaluator,
  num_values  : usize,
  ns_dependent: bool,
  prev_frame  : ?[*]model.StackItem,
) ![*]model.StackItem {
  const num_params = num_values + if (ns_dependent) @as(usize, 1) else 0;
  return self.allocateStackFrame(num_params, prev_frame);
}

pub fn resetStackFrame(
  self         : *Evaluator,
  frame_ptr    : *?[*]model.StackItem,
  num_variables: usize,
  ns_dependent : bool,
) void {
  frame_ptr.* = frame_ptr.*.?[0].frame_ref;
  self.ctx.data.stack_ptr -= num_variables + 1;
  if (ns_dependent) self.ctx.data.stack_ptr -= 1;
}

/// the values that are `borrowed` by a call, because they are in the chain of
/// the argument given to its `{mut}` parameter. Also holds the steps of the
/// chain that go through user-defined accessors, which must be written back
/// after the call. Must be ended after the call.
pub const Borrowed = struct {
  /// a step of the chain through a user-defined `{getter}`. The result of the
  /// getter is held by `cell` and may be mutated by the call. Afterwards, the
  /// `{setter}` is called to write the value back.
  const Step = struct {
    setter: *model.Function,
    parent: *model.Value,
    /// the index arguments given to the getter and to be given to the setter.
    args  : []*model.Value,
    cell  : **model.Value,
  };

  values: std.ArrayList(*model.Value) = .empty,
  /// position of the argument of the `{mut}` parameter, at which violations of
  /// invariants are reported.
  arg_pos: ?model.Position = null,
  steps : std.ArrayList(Step) = .empty,
  /// index arguments, which are released at the end.
  owned : std.ArrayList(*model.Value) = .empty,
  arena : ?std.heap.ArenaAllocator = null,

  fn allocator(self: *Borrowed, backing: std.mem.Allocator) std.mem.Allocator {
    if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(backing);
    return self.arena.?.allocator();
  }

  /// writes the values back via the user-defined setters, bottom-up. Must be
  /// called after a successful call, before `release()`.
  pub fn finish(self: *Borrowed, eval: *Evaluator) nyarna.Error!void {
    var i = self.steps.items.len;
    while (i > 0) {
      i -= 1;
      try eval.applySetter(self, self.steps.items[i]);
    }
    try eval.endBorrows(self);
  }

  /// ends the borrows and releases everything.
  pub fn release(self: *Borrowed, eval: *Evaluator) void {
    const backing = eval.ctx.data.backing_allocator;
    for (self.values.items) |val| val.unborrow();
    for (self.steps.items) |step| step.cell.*.release();
    for (self.owned.items) |val| val.release();
    self.values.deinit(backing);
    self.steps.deinit(backing);
    self.owned.deinit(backing);
    if (self.arena) |*arena| arena.deinit();
  }
};

/// ends the borrows of the call, innermost value first. A value whose `borrowed`
/// counter reaches 0 while it is still alive is checked against the
/// `{invariant}` of its type, if any. If it is violated, the value is replaced
/// with poison. Borrows that have been ended are removed from `borrowed`, so
/// that `release()` doesn't end them again.
fn endBorrows(self: *Evaluator, borrowed: *Borrowed) nyarna.Error!void {
  while (borrowed.values.pop()) |val| {
    val.unborrow();
    if (!val.isMutable() or val.borrowed > 0 or val.refs == 0) continue;
    const t = try self.ctx.types().valueType(val);
    if (
      try self.violatesInvariant(val, t, borrowed.arg_pos orelse val.origin)
    ) val.replaceWithPoison();
  }
}

/// calls the `{invariant}` of the type `t` with the given value, if the type
/// has one. If the invariant is violated (i.e. it does not return void), logs
/// a runtime error with the returned text and returns true.
pub fn violatesInvariant(
  self: *Evaluator,
  val : *model.Value,
  t   : model.Type,
  pos : model.Position,
) nyarna.Error!bool {
  if (val.data == .poison) return false;
  const pair = try self.ctx.types().accessorsOf(self.ctx, t);
  const sym = pair.invariant orelse return false;
  var borrowed = Borrowed{};
  defer borrowed.release(self);
  const res = try self.callWithValues(&borrowed, sym.data.func, &.{val});
  defer res.release();
  switch (res.data) {
    .text => |*txt| {
      self.ctx.logger.InvariantViolated(pos, txt.content);
      return true;
    },
    // errors inside of the invariant have already been logged.
    .void, .poison => return false,
    else => unreachable,
  }
}

/// the result of a constructor call is checked against the type's
/// `{invariant}`. A violating value is replaced by poison.
fn checkConstructed(
  self    : *Evaluator,
  impl_ctx: anytype,
  val     : RetTypeForCtx(@TypeOf(impl_ctx)),
  t       : model.Type,
  pos     : model.Position,
) nyarna.Error!RetTypeForCtx(@TypeOf(impl_ctx)) {
  if (@TypeOf(impl_ctx) != *Evaluator) return val;
  // values of textual types are checked when they are created, see
  // `Context.textFromString`.
  if (t == .named and t.named.data == .textual) return val;
  if (!(try self.violatesInvariant(val, t, pos))) return val;
  val.release();
  return try self.ctx.values.poison(pos);
}

/// calls the given function with the given values as arguments. Returns the
/// owned result.
fn callWithValues(
  self    : *Evaluator,
  borrowed: *Borrowed,
  func    : *model.Function,
  values  : []const *model.Value,
) !*model.Value {
  const arena = borrowed.allocator(self.ctx.data.backing_allocator);
  const items = try arena.alloc(model.Expression.Call.Arg, values.len);
  const saved = try arena.alloc(bool, values.len);
  for (values, 0..) |val, i| {
    // the values are not constants. Evaluating them must not give them a base
    // reference.
    saved[i] = val.constant;
    val.constant = true;
    const expr = try arena.create(model.Expression);
    expr.* = .{
      .pos           = val.origin,
      .data          = .{.value = val},
      .expected_type = try self.ctx.types().valueType(val),
    };
    items[i] = .{.assigned = expr};
  }
  defer for (values, 0..) |val, i| {
    val.constant = saved[i];
  };
  const pos = if (values.len > 0) values[0].origin else model.Position.intrinsic();
  const fval = try arena.create(model.Value);
  fval.* = .{.origin = pos, .data = .{.funcref = .{.func = func}}};
  const target = try arena.create(model.Expression);
  target.* = .{
    .pos           = pos,
    .data          = .{.value = fval},
    .expected_type = func.callable.typedef(),
  };
  const call = try arena.create(model.Expression);
  call.* = .{
    .pos  = pos,
    .data = .{.call = .{
      .ns = 0, .target = target,
      .args = .{.items = items, .sorter_entries = &.{}},
    }},
    .expected_type = func.sig().returns,
  };
  return try self.evalCall(self, &call.data.call);
}

/// calls the setter that writes back the child of a user-defined getter.
fn applySetter(
  self    : *Evaluator,
  borrowed: *Borrowed,
  step    : Borrowed.Step,
) !void {
  const arena = borrowed.allocator(self.ctx.data.backing_allocator);
  const values = try arena.alloc(*model.Value, step.args.len + 2);
  values[0] = step.parent;
  @memcpy(values[1..1 + step.args.len], step.args);
  values[values.len - 1] = step.cell.*;
  const result = try self.callWithValues(borrowed, step.setter, values);
  result.release();
}

pub fn fillParameterStackFrame(
  self    : *Evaluator,
  args    : model.Expression.Call.Args,
  params  : []const model.Signature.Parameter,
  frame   : [*]model.StackItem,
  borrowed: *Borrowed,
) !bool {
  std.debug.assert(args.items.len == params.len);
  var seen_poison = false;
  var mut_index: ?usize = null;
  // the collectors of the arguments that are taken from a sorter block and
  // have a concat type.
  const alloc = self.ctx.data.backing_allocator;
  const collectors: []?ConcatBuilder = if (args.sorter_entries.len > 0) (
    try alloc.alloc(?ConcatBuilder, params.len)
  ) else &.{};
  defer if (collectors.len > 0) alloc.free(collectors);
  for (collectors) |*c| c.* = null;
  for (args.items, params, 0..) |item, param, i| switch (item) {
    .assigned => |expr| {
      if (param.capture == .mut) {
        mut_index = i;
        continue;
      }
      // the evaluated value is owned. The parameter takes over that reference.
      const val = try self.evaluate(expr);
      frame[i] = .{.value = val};
      if (val.data == .poison) seen_poison = true;
    },
    .single_from_sorter => {},
    .concat_from_sorter => collectors[i] = ConcatBuilder.init(
      self.ctx, model.Position.intrinsic(), param.spec.t),
  };
  // the entries of the sorter block are evaluated in source order, whichever
  // argument they are collected by.
  for (args.sorter_entries) |entry| {
    const val = try self.evaluate(entry.expr);
    if (entry.target) |target| {
      switch (args.items[target]) {
        .single_from_sorter => {
          frame[target] = .{.value = val};
          if (val.data == .poison) seen_poison = true;
        },
        .concat_from_sorter => {
          if (val.data == .poison) seen_poison = true
          else try collectors[target].?.push(val);
          val.release();
        },
        .assigned => unreachable,
      }
    } else {
      if (val.data == .poison) seen_poison = true;
      val.release();
    }
  }
  for (collectors, 0..) |*maybe, i| if (maybe.*) |*collector| {
    const val = try collector.finish();
    val.retain();
    frame[i] = .{.value = val};
  };
  // the argument for the `{mut}` parameter is evaluated after all others.
  if (mut_index) |i| {
    const val = try self.bindMutArgument(
      args.items[i].assigned, frame, params, i, borrowed);
    frame[i] = .{.value = val};
    if (val.data == .poison) seen_poison = true;
  }
  return !seen_poison;
}

/// returns whether the value `v`, or any value reachable from it via
/// `borrowed` values, is one of `targets`.
fn holdsBorrowed(v: *model.Value, targets: []const *model.Value) bool {
  if (v.borrowed == 0) return false;
  for (targets) |target| if (target == v) return true;
  const Search = struct {
    targets: []const *model.Value,
    found  : *bool,
    fn check(ctx: @This(), child: *model.Value) void {
      if (!ctx.found.* and holdsBorrowed(child, ctx.targets)) ctx.found.* = true;
    }
  };
  var found = false;
  v.eachChild(Search{.targets = targets, .found = &found}, Search.check);
  return found;
}

/// evaluates the argument for a `{mut}` parameter. If it is a chain of field
/// accesses anchored on a variable, the value is made unique (copying it and
/// its predecessors in the chain if necessary) so that it may be mutated in
/// place by the callee, and all values in the chain are borrowed during the
/// call. Otherwise, the argument is not observable and is evaluated as
/// temporary value.
fn bindMutArgument(
  self    : *Evaluator,
  expr    : *model.Expression,
  frame   : [*]model.StackItem,
  params  : []const model.Signature.Parameter,
  mut_i   : usize,
  borrowed: *Borrowed,
) !*model.Value {
  const alloc = self.ctx.data.backing_allocator;
  borrowed.arg_pos = expr.pos;
  if (!isChain(expr)) return try self.bindTemporary(expr, borrowed);

  // determine the chain. This does not change anything. The part of the chain
  // behind a user-defined getter cannot be determined without calling it, so
  // it is not considered.
  var chain: std.ArrayList(*model.Value) = .empty;
  defer chain.deinit(alloc);
  const first_slot = (
    try self.chainSlot(lowestUserParent(expr) orelse expr, false, &chain, null)
  ) orelse return try self.ctx.values.poison(expr.pos);
  try chain.append(alloc, first_slot.*);
  // a value that is borrowed by an enclosing call may be held by other
  // arguments. They get a copy, so that the callee's mutations don't show.
  for (chain.items) |val| if (val.borrowed > 0) {
    for (params, 0..) |param, j| {
      if (j == mut_i or param.capture == .mut) continue;
      const arg = slotValue(&frame[j]) orelse continue;
      if (holdsBorrowed(arg, chain.items)) {
        const copied = try self.ctx.values.copyBorrowed(arg);
        copied.retain();
        frame[j] = .{.value = copied};
        arg.release();
      }
    }
    break;
  };

  // make the chain unique.
  chain.clearRetainingCapacity();
  const slot = (
    try self.chainSlot(expr, true, &chain, borrowed)
  ) orelse return try self.ctx.values.poison(expr.pos);
  try self.makeUnique(slot);
  try chain.append(alloc, slot.*);
  const val = slot.*;
  // the argument is coerced if its type does not match exactly. That is not
  // observable, so it is treated like a temporary.
  const target = self.ctx.types().expectedType(
    try self.ctx.types().valueType(val), expr.expected_type);
  if (!(try self.ctx.types().valueType(val)).eql(target)) {
    return try self.bindTemporary(expr, borrowed);
  }
  for (chain.items) |item| {
    item.borrow();
    try borrowed.values.append(alloc, item);
  }
  return val;
}

fn bindTemporary(
  self    : *Evaluator,
  expr    : *model.Expression,
  borrowed: *Borrowed,
) !*model.Value {
  const val = try self.evaluate(expr);
  // the temporary is held by the borrow only.
  val.borrow();
  val.dropRef();
  try borrowed.values.append(self.ctx.data.backing_allocator, val);
  return val;
}

fn RetTypeForCtx(comptime ImplCtx: type) type {
  return switch (ImplCtx) {
    *Evaluator => *model.Value,
    *Interpreter => *model.Node,
    else => unreachable
  };
}

fn FnTypeForCtx(comptime ImplCtx: type) type {
  return switch (ImplCtx) {
    *Evaluator => nyarna.lib.Provider.BuiltinWrapper,
    *Interpreter => nyarna.lib.Provider.KeywordWrapper,
    else => unreachable
  };
}

fn registeredFnForCtx(
           self   : *Evaluator,
  comptime ImplCtx: type,
           index  : usize,
) FnTypeForCtx(ImplCtx) {
  return switch (ImplCtx) {
    *Evaluator => self.ctx.data.builtin_registry.items[index],
    *Interpreter => self.ctx.data.keyword_registry.items[index],
    else => unreachable
  };
}

fn poison(
  impl_ctx: anytype,
  pos     : model.Position,
) nyarna.Error!RetTypeForCtx(@TypeOf(impl_ctx)) {
  switch (@TypeOf(impl_ctx)) {
    *Evaluator => return try impl_ctx.ctx.values.poison(pos),
    *Interpreter => return impl_ctx.node_gen.poison(pos),
    else => unreachable,
  }
}

fn callConstructor(
  self    : *Evaluator,
  impl_ctx: anytype,
  pos     : model.Position,
  args    : model.Expression.Call.Args,
  constr  : Types.Constructor,
  t       : model.Type,
) nyarna.Error!RetTypeForCtx(@TypeOf(impl_ctx)) {
  const callable = constr.callable.?;
  const target_impl =
    self.registeredFnForCtx(@TypeOf(impl_ctx), constr.impl_index);
  std.debug.assert(args.items.len == callable.sig.parameters.len);
  var frame: ?[*]model.StackItem = try self.setupParameterStackFrame(
    callable.sig.parameters.len, false, null);
  defer self.resetStackFrame(&frame, callable.sig.parameters.len, false);
  defer releaseParameters(frame.? + 1, callable.sig.parameters);
  var borrowed = Borrowed{};
  defer borrowed.release(self);
  if (try self.fillParameterStackFrame(
    args, callable.sig.parameters, frame.? + 1, &borrowed)
  ) {
    self.target_type = t;
    const ret = try target_impl(impl_ctx, pos, frame.? + 1);
    ownResult(impl_ctx, ret);
    try borrowed.finish(self);
    return ret;
   } else {
    return poison(impl_ctx, pos);
   }
}

fn evalExtFuncCall(
  self    : *Evaluator,
  impl_ctx: anytype,
  pos     : model.Position,
  func    : *model.Function,
  ns      : u15,
  args    : model.Expression.Call.Args,
) nyarna.Error!RetTypeForCtx(@TypeOf(impl_ctx)) {
  const ef = &func.data.ext;
  const target_impl =
    self.registeredFnForCtx(@TypeOf(impl_ctx), ef.impl_index);
  std.debug.assert(args.items.len == func.sig().parameters.len);
  const target_frame = try self.setupParameterStackFrame(
    func.variables.num_values, ef.ns_dependent, func.variables.cur_frame);
  var frame_ptr = func.argStart(target_frame);
  var ns_val: model.Value = undefined;
  if (ef.ns_dependent) {
    ns_val = .{
      .data = .{
        .num = .{
          .dim      = undefined, // not accessed, since the wrapper assumes
          .numeric  = undefined, // that the value adheres to the target
                                 // type's constraints
          .content  = .{.numerator = ns},
          .cur_unit = undefined,
        },
      },
      .origin = undefined,
    };
    frame_ptr[0] = .{.value = &ns_val};
    frame_ptr += 1;
  }
  defer self.resetStackFrame(
    &func.variables.cur_frame, func.variables.num_values, ef.ns_dependent);
  defer releaseParameters(frame_ptr, func.sig().parameters);
  var borrowed = Borrowed{};
  defer borrowed.release(self);
  if (
    try self.fillParameterStackFrame(
      args, func.sig().parameters, frame_ptr, &borrowed)
  ) {
    func.variables.cur_frame = target_frame;
    if (func.name) |fname| if (fname.parent_type) |ptype| {
      self.target_type = ptype;
    };
    const ret = try target_impl(impl_ctx, pos, func.argStart(target_frame));
    ownResult(impl_ctx, ret);
    try borrowed.finish(self);
    return ret;
  } else {
    // required for resetStackFrame to work properly
    func.variables.cur_frame = target_frame;
    return poison(impl_ctx, pos);
  }
}

fn evalHighlightCall(
  self    : *Evaluator,
  pos     : model.Position,
  func    : *model.Function,
  ret     : model.Type,
  args    : model.Expression.Call.Args,
) nyarna.Error!*model.Value {
  const target_frame = try self.setupParameterStackFrame(
    func.variables.num_values, false, func.variables.cur_frame);
  defer self.resetStackFrame(
    &func.variables.cur_frame, func.variables.num_values, false);
  defer releaseParameters(func.argStart(target_frame), func.sig().parameters);
  var borrowed = Borrowed{};
  defer borrowed.release(self);
  if (try self.fillParameterStackFrame(
      args, func.sig().parameters, func.argStart(target_frame), &borrowed)) {
    func.variables.cur_frame = target_frame;
    var code = target_frame[3].value.data.text.content;
    const proc = highlight.Syntax.Processor.create(
      self.ctx.data.backing_allocator, func.data.hl.syntax,
      switch (target_frame[2].value.data) {
        .text   => |txt| txt.content,
        .void   => null,
        else    => unreachable,
      }, code,
    ) catch |err| switch (err) {
      error.syntax_parser_error => {
        self.ctx.logger.ErrorInHighlighter(pos);
        return try self.ctx.values.poison(pos);
      },
      error.OutOfMemory => return error.OutOfMemory,
    };
    defer proc.destroy();

    var builder = ConcatBuilder.init(self.ctx, pos, ret);
    while (
      proc.next() catch |err| switch (err) {
        error.syntax_parser_error => {
          self.ctx.logger.ErrorInHighlighter(pos);
          return try self.ctx.values.poison(pos);
        },
        error.OutOfMemory => return error.OutOfMemory,
      }
    ) |item| {
      target_frame[1] = .{
        .value = (
          try self.ctx.values.textScalar(
            args.at(1).pos, self.ctx.types().system.text, code[0..item.length])
        ).value(),
      };
      code = code[item.length..];
      const processed =
        try self.evaluate(func.data.hl.processors[item.token_index]);
      try builder.push(processed);
      processed.release();
    }
    const result = try builder.finish();
    result.retain();
    return result;
  } else {
    // required for resetStackFrame to work correctly
    func.variables.cur_frame = target_frame;
    return try self.ctx.values.poison(pos);
  }
}

fn evalCall(
  self    : *Evaluator,
  impl_ctx: anytype,
  call    : *model.Expression.Call,
) nyarna.Error!RetTypeForCtx(@TypeOf(impl_ctx)) {
  const target = try self.evaluate(call.target);
  switch (target.data) {
    .funcref => |fr| {
      switch (fr.func.data) {
        .ext => return self.evalExtFuncCall(
          impl_ctx, call.expr().pos, fr.func, call.ns, call.args),
        .ny => |*nf| {
          const target_frame = try self.setupParameterStackFrame(
            fr.func.variables.num_values, false, fr.func.variables.cur_frame);
          defer self.resetStackFrame(
            &fr.func.variables.cur_frame, fr.func.variables.num_values, false
          );
          // runs before the frame is reset, i.e. after the result of the body
          // has been evaluated, which increased its reference counter.
          defer releaseFrame(
            target_frame, fr.func.variables.num_values, fr.func.sig().parameters);
          var borrowed = Borrowed{};
          defer borrowed.release(self);
          if (try self.fillParameterStackFrame(
              call.args, fr.func.sig().parameters,
              fr.func.argStart(target_frame), &borrowed)) {
            fr.func.variables.cur_frame = target_frame;
            // the arguments are all set, they can be shown if an error occurs.
            var trace = nyarna.errors.Trace{
              .kind = .call, .pos = call.expr().pos,
              .callee = .{.func = fr.func},
              .args = .{.frame = .{
                .params = fr.func.sig().parameters,
                .items  = fr.func.argStart(target_frame),
              }},
            };
            const shown = !nyarna.errors.Trace.isInternal(trace.pos);
            if (shown) trace.push(&self.ctx.logger.reporter.trace);
            defer if (shown) trace.pop(&self.ctx.logger.reporter.trace);
            const val = try self.evaluate(nf.body);
            try borrowed.finish(self);
            return switch (@TypeOf(impl_ctx)) {
              *Evaluator => val,
              *Interpreter => val.data.ast.root,
              else => unreachable,
            };
          } else {
            // required for resetStackFrame to work correctly
            fr.func.variables.cur_frame = target_frame;
            return poison(impl_ctx, call.expr().pos);
          }
        },
        // macros are expanded when they are called, no call is generated.
        .macro => unreachable,
        .hl => return try self.evalHighlightCall(
          call.expr().pos, fr.func, call.expr().expected_type, call.args),
      }
    },
    .@"type" => |tv| {
      if (@TypeOf(impl_ctx) == *Evaluator) switch (tv.t) {
        .named => |named| switch (named.data) {
          .record => |*rec| {
            std.debug.assert(
              call.args.items.len == rec.constructor.sig.parameters.len);
            var frame: ?[*]model.StackItem =
              try self.setupParameterStackFrame(
                rec.constructor.sig.parameters.len, false, null);
            defer self.resetStackFrame(
              &frame, rec.constructor.sig.parameters.len, false);
            defer releaseParameters(frame.? + 1, rec.constructor.sig.parameters);
            var borrowed = Borrowed{};
            defer borrowed.release(self);
            if (
              try self.fillParameterStackFrame(
                call.args, rec.constructor.sig.parameters, frame.? + 1,
                &borrowed)
            ) {
              const ret = try self.ctx.values.record(call.expr().pos, rec);
              const first_value = frame.? + 1;
              for (ret.fields, 0..) |*field, index| {
                field.* = first_value[index].value;
                field.*.retain();
              }
              ret.value().retain();
              try borrowed.finish(self);
              return try self.checkConstructed(
                impl_ctx, ret.value(), tv.t, call.expr().pos);
            } else return poison(impl_ctx, call.expr().pos);
          },
          else => {},
        },
        else => {},
      } else unreachable;
      return try self.checkConstructed(
        impl_ctx,
        try self.callConstructor(
          impl_ctx, call.expr().pos, call.args,
          try self.ctx.types().typeConstructor(tv.t), tv.t),
        tv.t, call.expr().pos);
    },
    .poison => return switch (@TypeOf(impl_ctx)) {
      *Evaluator => self.ctx.values.poison(call.expr().pos),
      *Interpreter => impl_ctx.node_gen.poison(call.expr().pos),
      else => unreachable,
    },
    else => unreachable
  }
}

pub fn evaluateKeywordCall(
  self  : *Evaluator,
  intpr : *Interpreter,
  pos   : model.Position,
  ns    : u15,
  target: *model.Symbol,
  exprs : []*model.Expression,
) !*model.Node {
  const args =
    try model.Expression.Call.Args.fromExprs(intpr.allocator(), exprs);
  switch (target.data) {
    .func => |func| {
      return self.evalExtFuncCall(intpr, pos, func, ns, args);
    },
    .prototype => |pt| {
      return self.callConstructor(
        intpr, pos, args, self.ctx.types().prototypeConstructor(pt),
        undefined); // self.target_type unused for prototype constructors
    },
    .@"type" => |t| {
      const constr = try self.ctx.types().typeConstructor(t);
      if (constr.callable.?.sig.isKeyword()) {
        return self.callConstructor(intpr, pos, args, constr, t);
      } else {
        std.debug.panic("type {f} is not called as keyword!", .{t.formatter()});
      }
    },
    else => std.debug.panic("{s} is not a keyword!", .{@tagName(target.data)})
  }
}

/// returns the zero-based index into subject given by the one-based index
/// value, or null if it is out of range.
fn checkRange(
  self   : *Evaluator,
  value  : *model.Value,
  subject: anytype,
) !?usize {
  // the index is a Positive, which is integral.
  const index = value.data.num.content.toInt().?;
  if (index <= 0 or index > subject.content.items.len) {
    const str = try self.ctx.global().print("{}", .{index});
    self.ctx.logger.OutOfRange(
      value.origin, subject.t.typedef(), str);
    return null;
  } else return @intCast(index - 1);
}

/// makes sure that the value in the given slot is not shared, i.e. can be
/// mutated. If it is shared, it is replaced by a copy.
fn makeUnique(self: *Evaluator, slot: **model.Value) !void {
  const orig = slot.*;
  if (!orig.isShared()) return;
  const copy = try self.ctx.values.copy(orig);
  copy.retain();
  slot.* = copy;
  orig.release();
}

/// walks the path and returns the slot of the value it ends at. If `mutate` is
/// true, the value is to be mutated, so every value along the path is made
/// unique (copy-on-write), and the returned slot lies in an unshared value.
/// If `collect` is given, the values along the path are appended to it, except
/// for the last one.
fn walkPath(
           self   : *Evaluator,
           base   : **model.Value,
           path   : []const model.Expression.Access.PathItem,
  comptime mutate : bool,
           collect: ?*std.ArrayList(*model.Value),
) !**model.Value {
  var cur = base;
  for (path) |item| {
    if (mutate) try self.makeUnique(cur);
    if (collect) |list| {
      try list.append(self.ctx.data.backing_allocator, cur.*);
    }
    switch (item) {
      .field => |field| {
        const rval = &cur.*.data.record;
        cur = if (rval.t == field.t) (
          &rval.fields[rval.t.first_own + field.index]
        ) else for (rval.t.embeds) |embed| {
          if (embed.t == field.t) {
            break &rval.fields[embed.first_field + field.index];
          }
        } else unreachable;
      },
    }
  }
  return cur;
}

/// returns the function if the call is a call of a `{getter}` accessor.
fn getterOf(call: *const model.Expression.Call) ?*model.Function {
  if (call.args.items.len == 0) return null;
  const func = switch (call.target.data) {
    .value => |val| switch (val.data) {
      .funcref => |fr| fr.func,
      else => return null,
    },
    else => return null,
  };
  const sym = func.name orelse return null;
  return if (sym.accessor == .getter) func else null;
}

/// whether the call is a call of a `{getter}` that is implemented natively
/// for lists, concats, sequences and hashmaps. Their values can be accessed as
/// slots.
fn isBuiltinGetterCall(call: *const model.Expression.Call) bool {
  const func = getterOf(call) orelse return false;
  if (call.args.items.len != 2 or func.data != .ext) return false;
  return switch (func.name.?.parent_type orelse return false) {
    .structural => |strct| switch (strct.*) {
      .list, .concat, .hashmap, .sequence => true,
      else => false,
    },
    else => false,
  };
}

/// whether the expression is a chain of field accesses and indexing that is
/// anchored on a variable, i.e. denotes a place that can be mutated.
pub fn isChain(expr: *const model.Expression) bool {
  return switch (expr.data) {
    .var_retrieval => true,
    .access        => |a| isChain(a.subject),
    .call          => |*c| getterOf(c) != null and isChain(c.args.at(0)),
    else           => false,
  };
}

/// returns the expression that is the subject of the first user-defined getter
/// in the chain (counted from the variable the chain is anchored on), or null
/// if there is none.
fn lowestUserParent(expr: *const model.Expression) ?*model.Expression {
  switch (expr.data) {
    .access => |a| return lowestUserParent(a.subject),
    .call   => |*c| {
      if (c.args.items.len == 0) return null;
      return lowestUserParent(c.args.at(0)) orelse (
        if (getterOf(c) != null and !isBuiltinGetterCall(c)) c.args.at(0)
        else null
      );
    },
    else => return null,
  }
}

/// returns the slot of the value denoted by the chain. If `mutate` is true, all
/// values on the way to the slot are made unique. `collect` is handled like in
/// `walkPath`. returns null (after logging an error) if an index is invalid.
/// If `mutate` is true, `borrowed` must be given, which receives the steps
/// through user-defined accessors. Otherwise, the chain must not contain such.
fn chainSlot(
           self    : *Evaluator,
           expr    : *model.Expression,
  comptime mutate  : bool,
           collect : ?*std.ArrayList(*model.Value),
           borrowed: ?*Borrowed,
) nyarna.Error!?**model.Value {
  switch (expr.data) {
    .var_retrieval => |*retr| return retr.variable.curPtr(),
    .access => |*access| {
      const base = (
        try self.chainSlot(access.subject, mutate, collect, borrowed)
      ) orelse return null;
      return try self.walkPath(base, access.path, mutate, collect);
    },
    .call => |*call| {
      const parent = (
        try self.chainSlot(call.args.at(0), mutate, collect, borrowed)
      ) orelse return null;
      if (mutate) try self.makeUnique(parent);
      if (collect) |list| {
        try list.append(self.ctx.data.backing_allocator, parent.*);
      }
      if (!isBuiltinGetterCall(call)) {
        if (!mutate) unreachable;
        return try self.userGetterStep(call, parent, borrowed.?);
      }
      const index = try self.evaluate(call.args.at(1));
      defer index.release();
      switch (parent.*.data) {
        .concat => |*con| {
          if (try self.checkRange(index, con)) |i| return &con.content.items[i];
        },
        .list => |*lst| {
          if (try self.checkRange(index, lst)) |i| return &lst.content.items[i];
        },
        .seq => |*seq| {
          if (try self.checkRange(index, seq)) |i| {
            return &seq.content.items[i].content;
          }
        },
        .hashmap => |*map| {
          if (map.items.getPtr(index)) |slot| return slot;
          self.ctx.logger.IndexError(call.args.at(1).pos, "<HashMap>: key");
        },
        else => unreachable,
      }
      return null;
    },
    else => unreachable,
  }
}

/// calls the user-defined getter for a chain that is to be mutated. The result
/// is held by a cell that serves as slot for the rest of the chain. The
/// setter is registered to be called after the call that gets the chain.
fn userGetterStep(
  self    : *Evaluator,
  call    : *model.Expression.Call,
  parent  : **model.Value,
  borrowed: *Borrowed,
) nyarna.Error!?**model.Value {
  const getter = getterOf(call).?;
  const subject_type = getter.name.?.parent_type.?;
  const accessors = try self.ctx.types().accessorsOf(self.ctx, subject_type);
  const setter_sym = accessors.setter orelse {
    self.ctx.logger.NoSetter(&.{subject_type.at(call.expr().pos)});
    return null;
  };
  const arena = borrowed.allocator(self.ctx.data.backing_allocator);
  const backing = self.ctx.data.backing_allocator;
  const args = try arena.alloc(*model.Value, call.args.items.len - 1);
  for (call.args.items[1..], 0..) |arg_item, i| {
    args[i] = try self.evaluate(arg_item.assigned);
    try borrowed.owned.append(backing, args[i]);
  }
  const values = try arena.alloc(*model.Value, args.len + 1);
  values[0] = parent.*;
  @memcpy(values[1..], args);
  const result = try self.callWithValues(borrowed, getter, values);
  // the cell takes over the reference of the result.
  const cell = try arena.create(*model.Value);
  cell.* = result;
  try borrowed.steps.append(backing, .{
    .setter = setter_sym.data.func,
    .parent = parent.*,
    .args   = args,
    .cell   = cell,
  });
  return cell;
}

fn evalAccess(
  self  : *Evaluator,
  access: *model.Expression.Access,
) nyarna.Error!*model.Value {
  var cur = try self.evaluate(access.subject);
  defer cur.release();
  if (cur.data == .poison) return cur;
  const res = try self.walkPath(&cur, access.path, false, null);
  // the result is owned. The subject is released only afterwards since it may
  // be the only holder of the result.
  res.*.retain();
  return res.*;
}

fn evalAssignment(
  self: *Evaluator,
  ass : *model.Expression.Assignment,
) nyarna.Error!*model.Value {
  // evaluated first so that the right-hand side sees the value before it is
  // mutated. The evaluated value is owned and is taken over by the target.
  const new_val = try self.evaluate(ass.rexpr);
  var cur_ptr = ass.target.curPtr();
  if (ass.path.len > 0) {
    cur_ptr = try self.walkPath(cur_ptr, ass.path, true, null);
  }
  const old: *?*model.Value = @ptrCast(cur_ptr);
  const prev = old.*;
  cur_ptr.* = new_val;
  if (prev) |prev_val| prev_val.release();
  return self.ctx.values.@"void"(ass.expr().pos);
}

fn evalBranches(
  self: *Evaluator,
  br  : *model.Expression.Branches,
) nyarna.Error!*model.Value {
  const condition = try self.evaluate(br.condition);
  if ((try self.ctx.types().valueType(condition)).isNamed(.poison)) {
    return self.ctx.values.poison(br.expr().pos);
  }
  return self.evaluate(br.branches[condition.data.@"enum".index]);
}

fn evalConcatenation(
  self  : *Evaluator,
  expr  : *model.Expression,
  concat: model.Expression.Concatenation,
) nyarna.Error!*model.Value {
  var builder = ConcatBuilder.init(
    self.ctx, expr.pos, expr.expected_type);
  for (concat) |item| {
    const val = try self.evaluate(item);
    try builder.push(val);
    val.release();
  }
  const ret = try builder.finish();
  ret.retain();
  return ret;
}

fn convertIntoConcat(
  self : *Evaluator,
  value: *model.Value,
  into : *ConcatBuilder,
) nyarna.Error!void {
  switch (value.data) {
    .concat => |*vcon| {
      for (vcon.content.items) |item| try self.convertIntoConcat(item, into);
    },
    .text, .num, .@"enum", .void => {
      if (into.scalar_type) |stype| {
        try into.push(try self.doConvert(value, stype));
      } else {
        std.debug.assert(value.data.text.t.isNamed(.space));
      }
    },
    .record => try into.push(value),
    .seq => |*seq| {
      for (seq.content.items, 0..) |p, index| {
        try self.convertIntoConcat(p.content, into);
        if (index != seq.content.items.len - 1) {
          try into.pushSpace(p.lf_after);
        }
      }
    },
    else => unreachable,
  }
}

const NonRecordTarget = union(enum) {
  direct: model.Type,
  auto  : u21,
};

fn convertIntoSequence(
  self    : *Evaluator,
  value   : *model.Value,
  lf_after: usize,
  into    : *SequenceBuilder,
  non_rec : NonRecordTarget,
  others  : []*model.Type.Record,
) nyarna.Error!void {
  switch (value.data) {
    .seq => |*seq| {
      for (seq.content.items) |item| {
        try self.convertIntoSequence(
          item.content, item.lf_after, into, non_rec, others);
      }
      return;
    },
    .record => |*rec| for (others) |other_rec| if (rec.t == other_rec) {
      try into.push(value, lf_after);
      return;
    },
    .poison, .void => return,
    else => {},
  }
  const t = try self.ctx.types().valueType(value);
  switch (non_rec) {
    .direct => |direct| {
      if (self.ctx.types().lesserEqual(t, direct)) {
        try into.push(value, lf_after);
        return;
      }
      try into.push(try self.doConvert(value, direct), lf_after);
    },
    .auto => |index| {
      const rec = others[index];
      const rec_val = try self.ctx.values.record(value.origin, rec);
      for (rec_val.fields, 0..) |*field, i| {
        const param = rec.constructor.sig.parameters[i];
        field.* = if (i == rec.constructor.sig.primary.?) (
          try self.doConvert(value, param.spec.t)
        ) else if (param.default) |expr| blk: {
          // the record's field takes its own reference below.
          const default_val = try self.evaluate(expr);
          default_val.dropRef();
          break :blk default_val;
        } else switch (param.spec.t) {
          .structural => |strct| switch (strct.*) {
            .concat, .optional, .sequence => (
              try self.ctx.values.@"void"(param.spec.pos)
            ),
            .hashmap => |*hm| (
              try self.ctx.values.hashMap(param.spec.pos, hm)
            ).value(),
            .list    => |*lst| (
              try self.ctx.values.list(param.spec.pos, lst)
            ).value(),
            else => unreachable,
          },
          .named => |named| switch (named.data) {
            .void => try self.ctx.values.@"void"(param.spec.pos),
            else  => unreachable,
          }
        };
        field.*.retain();
      }
      try into.push(rec_val.value(), lf_after);
    }
  }
}

fn doConvert(
  self : *Evaluator,
  value: *model.Value,
  to   : model.Type,
) nyarna.Error!*model.Value {
  const from = try self.ctx.types().valueType(value);
  if (from.isNamed(.poison)) return value;
  if (self.ctx.types().lesserEqual(from, to)) {
    return try self.coerce(value, to);
  }
  switch (to) {
    .named => |named| switch (named.data) {
      .literal, .space => {
        std.debug.assert(from.isNamed(.void));
        return (try self.ctx.values.textScalar(value.origin, to, "")).value();
      },
      // this is a conversion from a record to one of its embeds. We *will* need
      // the original value for accessing it since fields may be reordered.
      .record => return value,
      .schema  => {
        std.debug.assert(from.isNamed(.schema_def));
        const sd = &value.data.schema_def;
        const backend_name = if (sd.backends.len == 1) (
          try self.ctx.values.textScalar(
            model.Position.intrinsic(), self.ctx.types().text(),
            sd.backends[0].name.content)
        ) else null;
        var builder = try nyarna.Loader.SchemaBuilder.create(
          &value.data.schema_def, self.ctx.data, backend_name);
        const schema = (
          try builder.finalize(value.origin)
        ) orelse return try self.ctx.values.poison(value.origin);
        return schema.value();
      },
      .textual => |*txt| {
        const input = switch (value.data) {
          .void => "",
          .text => |*intxt| intxt.content,
          .@"enum" => |*e| e.t.values.keys()[e.index],
          .seq => |*seq| blk: {
            var builder: std.ArrayList(u8) = .empty;
            for (seq.content.items, 0..) |item, i| {
              switch (item.content.data) {
                .void => {},
                .text => |*intxt| {
                  try builder.appendSlice(self.ctx.global(), intxt.content);
                },
                .@"enum" => |*e| try builder.appendSlice(
                  self.ctx.global(), e.t.values.keys()[e.index]),
                .num => |*num_val| try builder.appendSlice(
                  self.ctx.global(), try self.toString(num_val)),
                else => unreachable,
              }
              if (i < seq.content.items.len) {
                try builder.appendNTimes(
                  self.ctx.global(), '\n', item.lf_after);
              }
            }
            break :blk builder.items;
          },
          .num   => |*num_val| try self.toString(num_val),
          else   => unreachable,
        };
        return if (
          try self.ctx.textFromString(value.origin, input, txt)
        ) |nv| nv.value() else try self.ctx.values.poison(value.origin);
      },
      // conversion from a value of the same dimension. Since all Numeric
      // types of a dimension share its units, the unit is kept.
      .numeric => {
        const num = &value.data.num;
        return try self.ctx.numAsValue(
          value.origin, .{.num = num.content, .inexact = false},
          num.cur_unit, to);
      },
      else => std.debug.panic("{f}: invalid target type for conversion: {f}", .{
        value.origin, to
      }),
    },
    .structural => |struc| switch (struc.*) {
      .callable => unreachable,
      .concat   => {
        var builder = ConcatBuilder.init(self.ctx, value.origin, to);
        try self.convertIntoConcat(value, &builder);
        return try builder.finish();
      },
      .hashmap => |*map| {
        const ret = try self.ctx.values.hashMap(value.origin, map);
        var iter = value.data.hashmap.items.iterator();
        while (iter.next()) |entry| {
          const res = try ret.items.getOrPut(
            try self.doConvert(entry.key_ptr.*, map.key));
          std.debug.assert(!res.found_existing);
          res.value_ptr.* = try self.doConvert(entry.value_ptr.*, map.value);
          res.value_ptr.*.retain();
        }
        return ret.value();
      },
      // a record that embeds one of the intersection's records. The value
      // stays unchanged so that the original is available later.
      .intersection => return value,
      .list         => |*lst| {
        const ret = try self.ctx.values.list(value.origin, lst);
        for (value.data.list.content.items) |item| {
          const converted = try self.doConvert(item, lst.inner);
          converted.retain();
          try ret.content.append(self.ctx.global(), converted);
        }
        return ret.value();
      },
      .optional => |*opt| return self.doConvert(value, opt.inner),
      .sequence => |*seq| {
        var builder = SequenceBuilder.init(self.ctx);
        try self.convertIntoSequence(
          value, 0, &builder,
          if (seq.direct) |d| .{.direct = d} else .{.auto = seq.auto.?.index},
          seq.inner);
        return try builder.finish(value.origin);
      }
    }
  }
}

fn evalConversion(
  self   : *Evaluator,
  convert: *model.Expression.Conversion,
) nyarna.Error!*model.Value {
  const inner_val = try self.evaluate(convert.inner);
  defer inner_val.release();
  const ret = try self.doConvert(inner_val, convert.target_type);
  ret.retain();
  return ret;
}

fn evalIfOpt(
  self : *Evaluator,
  ifopt: *model.Expression.IfOpt,
) nyarna.Error!*model.Value {
  const cond = try self.evaluate(ifopt.condition);
  switch (cond.data) {
    .void   => if (ifopt.@"else") |en| {
      return try self.evaluate(en);
    } else return try self.ctx.values.void(ifopt.expr().pos),
    .poison => return cond,
    else    => {
      // the variable, if any, takes over the owned reference. It is released
      // after the result has been evaluated.
      defer if (ifopt.variable) |v| {
        releaseVariables(v.container.cur_frame.?[1..2]);
        self.resetStackFrame(&v.container.cur_frame, 1, false);
      } else cond.release();
      if (ifopt.variable) |v| {
        const frame = try self.allocateStackFrame(1, v.container.cur_frame);
        v.container.cur_frame = frame;
        frame[1] = .{.value = cond};
      }
      return try self.evaluate(ifopt.then);
    }
  }
}

/// evaluates the annotations of a location, which must be static, and stores
/// them in the location.
fn addAnnotations(
  self : *Evaluator,
  loc  : *model.Value.Location,
  exprs: []*model.Expression,
) nyarna.Error!void {
  if (exprs.len == 0) return;
  var given: std.ArrayList(*model.Value) = .empty;
  for (exprs) |expr| {
    if (expr.containsNonStatic(self.ctx.logger)) continue;
    const val = try self.evaluate(expr);
    try self.collectAnnotations(&given, val, expr.pos);
  }
  try self.storeAnnotations(loc, given.items);
}

/// stores the given record values as annotations of the location. Two
/// annotations of the same record type given at once are an error. The
/// annotations must have been retained by the caller.
pub fn storeAnnotations(
  self : *Evaluator,
  loc  : *model.Value.Location,
  given: []*model.Value,
) nyarna.Error!void {
  const alloc = self.ctx.global();
  for (given, 0..) |val, i| {
    var dup = false;
    for (given[0..i]) |prev| {
      if (prev.data.record.t == val.data.record.t) dup = true;
    }
    if (dup) {
      self.ctx.logger.DuplicateAnnotation(val.origin);
      continue;
    }
    try loc.annotations.set(alloc, val);
  }
}

/// collects the record values in `val`, which is a record or a list or
/// concatenation of them. Each collected value is retained.
pub fn collectAnnotations(
  self : *Evaluator,
  into : *std.ArrayList(*model.Value),
  val  : *model.Value,
  pos  : model.Position,
) nyarna.Error!void {
  switch (val.data) {
    .record => {
      val.retain();
      try into.append(self.ctx.global(), val);
    },
    .list   => |*lst| for (lst.content.items) |item| {
      try self.collectAnnotations(into, item, pos);
    },
    .concat => |*con| for (con.content.items) |item| {
      try self.collectAnnotations(into, item, pos);
    },
    .poison => {},
    else => self.ctx.logger.AnnotationNotARecord(pos),
  }
}

fn evalLocation(
  self: *Evaluator,
  loc : *model.Expression.Location,
) nyarna.Error!*model.Value {
  const spec: model.SpecType = if (loc.@"type") |t| blk: {
    const eval_t = switch ((try self.evaluate(t)).data) {
      .@"type" => |tv| tv.t,
      .poison => self.ctx.types().poison(),
      else => unreachable
    };
    break :blk eval_t.at(t.pos);
  } else if (loc.default) |default| blk: {
    if (default.expected_type.isNamed(.enum_literal)) {
      // an enum literal has no type to store.
      self.ctx.logger.UnboundEnumLiteral(default.pos);
      break :blk self.ctx.types().poison().at(default.pos);
    }
    // the type of a Literal default is Text, see `Types.withoutLiteral`.
    break :blk (
      try self.ctx.types().withoutLiteral(default.expected_type)
    ).at(default.pos);
  } else blk: {
    self.ctx.logger.MissingSymbolType(loc.expr().pos);
    break :blk self.ctx.types().poison().predef();
  };
  if (loc.additionals) |add| {
    // an implicit parameter takes the single unnamed argument.
    if (add.implicit) |implicit| {
      if (add.varargs) |varargs| {
        self.ctx.logger.IncompatibleFlag("implicit", implicit, varargs);
        add.implicit = null;
      } else if (add.varmap) |varmap| {
        self.ctx.logger.IncompatibleFlag("implicit", implicit, varmap);
        add.implicit = null;
      }
    }
    if (add.varmap) |varmap| {
      if (add.varargs) |varargs| {
        self.ctx.logger.IncompatibleFlag("varmap", varmap, varargs);
        add.varmap = null;
      } else if (add.mut) |mut| {
        self.ctx.logger.IncompatibleFlag("varmap", varmap, mut);
        add.varmap = null;
      }
    } else if (add.varargs) |varargs| if (add.mut) |mut| {
      self.ctx.logger.IncompatibleFlag("mut", mut, varargs);
      add.mut = null;
    };
    if (!spec.t.isNamed(.poison)) {
      if (add.varmap != null) if (!spec.t.isStruc(.hashmap)) {
        self.ctx.logger.VarmapRequiresMap(&[_]model.SpecType{spec});
        add.varmap = null;
      };
      if (add.varargs != null) if (!spec.t.isStruc(.list)) {
        self.ctx.logger.VarargsRequiresList(&[_]model.SpecType{spec});
        add.varargs = null;
      };
      if (add.mut != null) if (
        !switch (spec.t) {
          .structural => |struc| switch (struc.*) {
            .list, .concat, .sequence, .hashmap => true,
            else => false,
          },
          .named => |named| switch (named.data) {
            .record => true,
            else => false,
          },
        }
      ) {
        self.ctx.logger.MutRequiresMutable(&[_]model.SpecType{spec});
        add.mut = null;
      };
    }
  }
  const name = switch ((try self.evaluate(loc.name)).data) {
    .text => |*txt| txt,
    .poison => return try self.ctx.values.poison(loc.expr().pos),
    else => unreachable,
  };
  const loc_val = try self.ctx.values.location(loc.expr().pos, name, spec);
  loc_val.default = loc.default;
  loc_val.primary = if (loc.additionals) |add| add.primary else null;
  loc_val.implicit = if (loc.additionals) |add| add.implicit else null;
  loc_val.sortable = if (loc.additionals) |add| add.sortable else null;
  loc_val.varargs = if (loc.additionals) |add| add.varargs else null;
  loc_val.varmap  = if (loc.additionals) |add| add.varmap  else null;
  loc_val.mut     = if (loc.additionals) |add| add.mut     else null;
  loc_val.header  = if (loc.additionals) |add| add.header  else null;
  try self.addAnnotations(loc_val, loc.annotations);
  return loc_val.value();
}

// helper for calling a given target multiple times with one arg
const Caller = struct {
  call_expr  : ?*model.Expression.Call,
  eval       : *Evaluator,
  tmp_expr   : ?*model.Expression = null,
  takes_index: bool,

  fn init(
    eval    : *Evaluator,
    func    : ?*model.Expression,
    pos     : model.Position,
    ret_type: model.Type,
  ) !?Caller {
    if (func) |target| {
      var t_val     : *model.Value      = undefined;
      var t_val_expr: *model.Expression = undefined;
      switch (target.data) {
        .value => |val| {
          t_val = val;
          t_val_expr = target;
        },
        else => {
          t_val = try eval.evaluate(target);
          t_val_expr = try eval.ctx.createValueExpr(t_val);
        }
      }
      const t_type = try eval.ctx.types().valueType(t_val);
      const has_index = switch (t_type) {
        .structural => |strct| switch (strct.*) {
          .callable => |*c| c.sig.parameters.len == 2,
          else => unreachable,
        },
        .named => |named| switch (named.data) {
          .poison => return null,
          else => unreachable,
        },
      };

      const expr = try eval.ctx.global().create(model.Expression);
      expr.* = .{
        .pos  = pos,
        .data = .{.call = .{
          .ns     = undefined,
          .target = t_val_expr,
          .args   = undefined,
        }},
        .expected_type = ret_type,
      };
      return Caller{
        .eval        = eval,
        .call_expr   = &expr.data.call,
        .takes_index = has_index,
      };
    } else return Caller{
      .eval        = eval,
      .call_expr   = null,
      .takes_index = false,
    };
  }

  fn call(self: @This(), input: *model.Expression, index: usize) !*model.Value {
    if (self.call_expr) |expr| {
      var args: [2]model.Expression.Call.Arg =
        .{.{.assigned = input}, undefined};
      const items = if (self.takes_index) blk: {
        const index_val = try self.eval.ctx.intValue(
          input.pos, &self.eval.ctx.types().system.positive.named.data.numeric,
          @as(i64, @intCast(index + 1)));
        args[1] = .{
          .assigned = try self.eval.ctx.createValueExpr(index_val.value()),
        };
        break :blk args[0..2];
      } else args[0..1];
      expr.args = .{.items = items, .sorter_entries = &.{}};
      return try self.eval.evalCall(self.eval, expr);
    } else return try self.eval.evaluate(input);
  }

  fn map(
             self  : *@This(),
             input : *model.Value,
             index : usize,
             target: anytype,
    comptime pusher: anytype,
  ) !void {
    const expr = if (self.tmp_expr) |existing| existing else blk: {
      const new = try self.eval.ctx.global().create(model.Expression);
      self.tmp_expr = new;
      break :blk new;
    };
    expr.* = .{
      .pos = input.origin,
      .data = .{.value = input},
      .expected_type = try self.eval.ctx.types().valueType(input),
    };
    // input is not a constant, so the evaluation of the temporary expression
    // must not give it a base reference.
    const was_constant = input.constant;
    input.constant = true;
    defer input.constant = was_constant;
    const result = try self.call(expr, index);
    // the pusher takes its own reference.
    defer result.release();
    try pusher(target, self.eval.ctx.global(), result);
  }

  fn mapEach(
             self  : *@This(),
             input : *model.Value,
             target: anytype,
    comptime pusher: anytype,
  ) !void {
    // when mapping a concat, the input may be a single value already (?).
    switch (input.data) {
      .concat => |*con| {
        for (con.content.items, 0..) |item, index| {
          try self.map(item, index, target, pusher);
        }
      },
      .list => |*lst| {
        for (lst.content.items, 0..) |item, index| {
          try self.map(item, index, target, pusher);
        }
      },
      // an optional without value has no item.
      .poison, .void => {},
      .seq => |*seq| {
        for (seq.content.items, 0..) |item, index| {
          try self.map(item.content, index, target, pusher);
        }
      },
      else => try self.map(input, 0, target, pusher),
    }
  }
};

fn pushIntoSeq(
  arr      : *std.ArrayList(model.Value.Seq.Item),
  allocator: std.mem.Allocator,
  item     : *model.Value,
) std.mem.Allocator.Error!void {
  item.retain();
  return arr.append(allocator, .{.content = item, .lf_after = 2});
}

fn pushIntoList(
  arr      : *std.ArrayList(*model.Value),
  allocator: std.mem.Allocator,
  item     : *model.Value,
) std.mem.Allocator.Error!void {
  item.retain();
  return arr.append(allocator, item);
}

fn pushIntoConcat(
  builder: *ConcatBuilder,
  _      : std.mem.Allocator,
  item   : *model.Value,
) nyarna.Error!void {
  return builder.push(item);
}

fn evalMap(
  self: *Evaluator,
  map : *model.Expression.Map,
) nyarna.Error!*model.Value {
  const input = try self.evaluate(map.input);
  // the input is held during the iteration and released afterwards.
  defer input.release();
  if (input.data == .poison) {
    return try self.ctx.values.poison(map.expr().pos);
  }
  var ret_inner_type: model.Type = undefined;
  var gen: enum{concat, list, sequence} = undefined;
  switch (map.expr().expected_type) {
    .structural => |strct| switch (strct.*) {
      .concat   => |con| {
        ret_inner_type = con.inner;
        gen = .concat;
      },
      .list     => |lst| {
        ret_inner_type = lst.inner;
        gen = .list;
      },
      .sequence => |seq| {
        // map always generates a sequence with only a direct type.
        std.debug.assert(seq.inner.len == 0);
        ret_inner_type = seq.direct.?;
        gen = .sequence;
      },
      else      => {
        ret_inner_type = map.expr().expected_type;
        gen = .concat;
      },
    },
    .named => {
      ret_inner_type = map.expr().expected_type;
      gen = .concat;
    }
  }
  var caller = (
    try Caller.init(self, map.func, map.expr().pos, ret_inner_type)
  ) orelse return try self.ctx.values.poison(map.expr().pos);
  switch (gen) {
    .concat => {
      var builder =
        ConcatBuilder.init(self.ctx, map.expr().pos, map.expr().expected_type);
      try caller.mapEach(input, &builder, pushIntoConcat);
      const ret = try builder.finish();
      ret.retain();
      return ret;
    },
    .list => {
      const target = try self.ctx.values.list(
        map.expr().pos, &map.expr().expected_type.structural.list);
      try caller.mapEach(
        input, &target.content, pushIntoList);
      target.value().retain();
      return target.value();
    },
    .sequence => {
      const target = try self.ctx.values.seq(
        map.expr().pos, &map.expr().expected_type.structural.sequence);
      try caller.mapEach(
        input, &target.content, pushIntoSeq);
      target.value().retain();
      return target.value();
    },
  }
}

/// selects the branch of a match for a value of the given type.
///
/// An exact match is always the most specific. Otherwise, if the type is a
/// record, the candidates are the branches for records it embeds. Of these,
/// those that embed another candidate are less specific and dropped. If more
/// than one remains (the embedding record embeds unrelated records that have
/// branches), the first in the embedding record's embed list wins. Scalar
/// values select the match's only scalar branch since scalar subtypes are not
/// accepted by the static check.
/// the body of the case whose key is the given record, or an intersection that
/// contains it.
fn caseOfRecord(
  match: *model.Expression.Match,
  rec  : *const model.Type.Record,
) ?*model.Expression.Match.Body {
  if (match.cases.getPtr(rec.typedef().predef())) |case| return case;
  var iter = match.cases.iterator();
  while (iter.next()) |entry| {
    switch (entry.key_ptr.t) {
      .structural => |strct| switch (strct.*) {
        .intersection => |*inter| for (inter.types) |t| {
          if (&t.named.data.record == rec) return entry.value_ptr;
        },
        else => {},
      },
      .named => {},
    }
  }
  return null;
}

fn findMatchCase(
  match : *model.Expression.Match,
  s_type: model.Type,
) ?*model.Expression.Match.Body {
  if (s_type.isNamed(.record)) {
    const rec = &s_type.named.data.record;
    if (caseOfRecord(match, rec)) |case| return case;
    for (rec.embeds) |cand| {
      const case = caseOfRecord(match, cand.t) orelse continue;
      const minimal = for (rec.embeds) |other| {
        if (other.t != cand.t and caseOfRecord(match, other.t) != null and
            other.t.isOrEmbeds(cand.t)) break false;
      } else true;
      if (minimal) return case;
    }
    return null;
  }
  if (match.cases.getPtr(s_type.predef())) |case| return case;
  // the branch with the scalar type: a key that is not a record, or an
  // intersection that has a scalar part.
  var iter = match.cases.iterator();
  while (iter.next()) |entry| {
    switch (entry.key_ptr.t) {
      .structural => |strct| switch (strct.*) {
        .intersection => |*inter| if (inter.scalar != null) {
          return entry.value_ptr;
        },
        else => return entry.value_ptr,
      },
      .named => |named| switch (named.data) {
        .record => {},
        else    => return entry.value_ptr,
      },
    }
  }
  return null;
}

fn evalMatch(
  self : *Evaluator,
  match: *model.Expression.Match,
) nyarna.Error!*model.Value {
  const subject = try self.evaluate(match.subject);
  const s_type = try self.ctx.types().valueType(subject);
  if (s_type.isNamed(.poison)) {
    subject.origin = match.expr().pos;
    return subject;
  }
  if (findMatchCase(match, s_type)) |case| {
    const frame = try self.setupParameterStackFrame(
      case.container.num_values, case.has_var, case.container.cur_frame);
    case.container.cur_frame = frame;
    defer self.resetStackFrame(
      &case.container.cur_frame, case.container.num_values, case.has_var);
    // the capture variable takes over the owned reference of the subject.
    defer if (case.has_var) {
      releaseVariables(frame[1..2 + case.container.num_values]);
    } else {
      releaseVariables(frame[1..1 + case.container.num_values]);
      subject.release();
    };
    if (case.has_var) {
      frame[1 + case.container.num_values] = .{.value = subject};
    }
    return self.evaluate(case.expr);
  } else {
    std.debug.panic(
      "unexpected type for match subject: {f}", .{s_type.formatter()});
  }
}

fn evalOutput(
  self: *Evaluator,
  out : *model.Expression.Output,
) nyarna.Error!*model.Value {
  const name = try self.evaluate(out.name);
  const value = try self.evaluate(out.body);
  if (name.data == .poison or value.data == .poison) {
    return try self.ctx.values.poison(out.expr().pos);
  }
  return (
    try self.ctx.values.output(
      out.expr().pos, &name.data.text, out.schema, value)
  ).value();
}

fn evalSequence(
  self : *Evaluator,
  expr : *model.Expression,
  paras: model.Expression.Sequence,
) nyarna.Error!*model.Value {
  const gen_para = switch (expr.expected_type) {
    .structural => |strct| switch (strct.*) {
      .sequence => true,
      else      => false
    },
    else => false
  };
  if (gen_para) {
    var builder = SequenceBuilder.init(self.ctx);
    for (paras) |para| {
      const val = try self.evaluate(para.content);
      try builder.push(val, para.lf_after);
      val.release();
    }
    const ret = try builder.finish(expr.pos);
    ret.retain();
    return ret;
  } else {
    var builder = ConcatBuilder.init(self.ctx, expr.pos, expr.expected_type);
    for (paras, 0..) |para, index| {
      const value = try self.evaluate(para.content);
      defer value.release();
      if (!(try self.ctx.types().valueType(value)).isNamed(.void)) {
        try builder.push(value);
        if (
          index != paras.len - 1 and
          !paras[index + 1].content.expected_type.isNamed(.void)
        ) try builder.pushSpace(para.lf_after);
      }
    }
    const ret = try builder.finish();
    ret.retain();
    return ret;
  }
}

fn evalVarargs(
  self   : *Evaluator,
  varargs: *model.Expression.Varargs,
) nyarna.Error!*model.Value {
  const list = try self.ctx.values.list(
    varargs.expr().pos, &varargs.expr().expected_type.structural.list);
  for (varargs.items) |*item| {
    const val = try self.evaluate(item.expr);
    if (item.direct) {
      switch (val.data) {
        .poison => {},
        .list => |*inner| {
          for (inner.content.items) |inner_item| {
            inner_item.retain();
            try list.content.append(self.ctx.global(), inner_item);
          }
          val.release();
        },
        else => unreachable,
      }
    } else switch (val.data) {
      .poison => {},
      // the list takes over the owned reference.
      else => try list.content.append(self.ctx.global(), val),
    }
  }
  list.value().retain();
  return list.value();
}

fn pushIntoMap(
  self : *Evaluator,
  map  : *model.Value.HashMap,
  key  : *model.Value,
  value: *model.Value,
) !void {
  const res = try map.items.getOrPut(key);
  if (res.found_existing) {
    var buffer: [64]u8 = undefined;
    const repr = switch (key.data) {
      .text => |*txt| txt.content,
      .num  => |*num| blk: {
        const fmt = num.formatter();
        break :blk std.mem.print(&buffer, "{f}", .{fmt}) catch unreachable;
      },
      .@"enum" => |*en| en.t.values.entries.items(.key)[en.index],
      else => unreachable,
    };
    self.ctx.logger.DuplicateMappingKey(
      repr, key.origin, res.key_ptr.*.origin);
  } else {
    value.retain();
    res.value_ptr.* = value;
  }
}

fn evalVarmap(
  self  : *Evaluator,
  varmap: *model.Expression.Varmap,
) nyarna.Error!*model.Value {
  const map = try self.ctx.values.hashMap(
    varmap.expr().pos, &varmap.expr().expected_type.structural.hashmap);
  for (varmap.items) |item| {
    const val = try self.evaluate(item.value);
    defer val.release();
    if (val.data == .poison) continue;
    switch (item.key) {
      .direct => {
        var iter = val.data.hashmap.items.iterator();
        while (iter.next()) |entry| {
          try self.pushIntoMap(map, entry.key_ptr.*, entry.value_ptr.*);
        }
      },
      .expr => |key_expr| {
        try self.pushIntoMap(map, try self.evaluate(key_expr), val);
      },
    }
  }
  map.value().retain();
  return map.value();
}

/// true if `t` is a record type and `target` is a record or intersection
/// containing a record that `t` is or embeds.
fn recordFitsType(t: model.Type, target: model.Type) bool {
  if (!t.isNamed(.record)) return false;
  const rec = &t.named.data.record;
  return switch (target) {
    .named => |named| switch (named.data) {
      .record => |*trec| rec.isOrEmbeds(trec),
      else    => false,
    },
    .structural => |strct| switch (strct.*) {
      .intersection => |*inter| for (inter.types) |it| {
        if (it.isNamed(.record) and rec.isOrEmbeds(&it.named.data.record)) {
          break true;
        }
      } else false,
      else => false,
    },
  };
}

fn evalVarRetr(
  self: *Evaluator,
  retr: *model.Expression.VarRetrieval,
) nyarna.Error!*model.Value {
  const ret = retr.variable.curPtr().*;
  // a variable may hold poison, e.g. after its value violated an invariant.
  // The error has been logged already.
  if (ret.data == .poison) return ret;
  const v_type = try self.ctx.types().valueType(ret);
  if (
    !self.ctx.types().lesserEqual(v_type, retr.variable.spec.t) and
    !recordFitsType(v_type, retr.variable.spec.t)
  ) {
    if (comptime builtin.cpu.arch != .wasm32 and builtin.cpu.arch != .wasm64) {
      std.debug.print("{f}: corrupted stack at {}! stack contents:\n", .{
        retr.expr().pos.formatter(),
        @intFromPtr(retr.variable.container.cur_frame.?) + 1 +
        retr.variable.offset - @intFromPtr(self.ctx.data.stack.ptr)
      });
      const stack_len = (
        @intFromPtr(self.ctx.data.stack_ptr) -
        @intFromPtr(self.ctx.data.stack.ptr)
      ) / @sizeOf(model.StackItem);
      for (self.ctx.data.stack[0..stack_len], 0..) |item, index| {
        std.debug.print("{}: ", .{index});
        if (
          if (item.frame_ref) |ptr| (
            @intFromPtr(ptr) >= @intFromPtr(self.ctx.data.stack.ptr) and
            @intFromPtr(ptr) < @intFromPtr(self.ctx.data.stack_ptr)
          ) else true
        ) {
          if (item.frame_ref) |ptr| {
            std.debug.print("[ header -> {} ]\n", .{
              @divExact(
                @intFromPtr(ptr) - @intFromPtr(self.ctx.data.stack.ptr),
                @sizeOf(model.StackItem)
              )
            });
          } else {
            std.debug.print("[ header -> null ]\n", .{});
          }
        } else {
          const pos = item.value.origin.formatter();
          const fmt = (try self.ctx.types().valueType(item.value)).formatter();
          std.debug.print("[ {f}: {f} ]\n", .{pos, fmt});
        }
      }
    }
    std.debug.panic("aborting due to stack corruption", .{});
  }
  ret.retain();
  return ret;
}

fn evalGenUnary(
           self      : *Evaluator,
  comptime name      : []const u8,
           input     : anytype,
  comptime error_name: []const u8,
) nyarna.Error!*model.Value {
  switch ((try self.evaluate(input.inner)).data) {
    .@"type" => |tv| return try self.ctx.unaryTypeVal(
      name, input.expr().pos, tv.t, input.inner.pos, error_name),
    .poison => return self.ctx.values.poison(input.expr().pos),
    else => unreachable,
  }
}

fn evalGenMap(
  self : *Evaluator,
  input: *model.Expression.tg.HashMap,
) nyarna.Error!*model.Value {
  var t: [2]model.Type = undefined;
  var seen_poison = false;
  for ([_]*model.Expression{input.key, input.value}, 0..) |item, index| {
    switch ((try self.evaluate(item)).data) {
      .@"type" => |tv| t[index] = tv.t,
      .poison => seen_poison = true,
      else => unreachable,
    }
  }
  if (!seen_poison) if (try self.ctx.types().hashMap(t[0], t[1])) |mt| {
    return (try self.ctx.values.@"type"(input.expr().pos, mt)).value();
  } else {
    self.ctx.logger.InvalidMappingKeyType(&.{t[0].at(input.key.pos)});
  };
  return self.ctx.values.poison(input.expr().pos);
}

fn evalGenSequence(
  self : *Evaluator,
  input: *model.Expression.tg.Sequence,
) nyarna.Error!*model.Value {
  var builder = Types.SequenceBuilder.init(
    self.ctx.types(), self.ctx.global(), true);
  if (input.direct) |direct| {
    switch ((try self.evaluate(direct)).data) {
      .@"type" => |tv| {
        const st = tv.t.at(direct.pos);
        const res = try builder.push(st, true);
        res.report(st, self.ctx.logger);
      },
      .poison => {},
      else => unreachable,
    }
  }
  for (input.inner) |item| {
    const value = try self.evaluate(item.expr);
    switch (value.data) {
      .poison => {},
      .@"type" => |tv| {
        std.debug.assert(!item.direct);
        const st = tv.t.at(item.expr.pos);
        const res = try builder.push(st, false);
        res.report(st, self.ctx.logger);
      },
      .list => |*lst| {
        std.debug.assert(item.direct);
        for (lst.content.items) |li| {
          const st = li.data.@"type".t.at(li.origin);
          const res = try builder.push(st, false);
          res.report(st, self.ctx.logger);
        }
      },
      else => unreachable,
    }
  }
  const auto_type = if (input.auto) |auto| switch (
    (try self.evaluate(auto)).data
  ) {
    .@"type" => |tv| tv.t.at(auto.pos),
    .poison => null,
    else => unreachable,
  } else null;
  const res = try builder.finish(auto_type, null);
  res.report(auto_type, self.ctx.logger);
  return (try self.ctx.values.@"type"(input.expr().pos, res.t)).value();
}

/// actual evaluation of expressions.
fn doEvaluate(
  self: *Evaluator,
  expr: *model.Expression,
) nyarna.Error!*model.Value {
  return switch (expr.data) {
    .access        => |*access|     self.evalAccess(access),
    .assignment    => |*assignment| self.evalAssignment(assignment),
    .branches      => |*branches|   self.evalBranches(branches),
    .call          => |*call|       return self.evalCall(self, call),
    .concatenation => |concat|      self.evalConcatenation(expr, concat),
    .conversion    => |*convert|    self.evalConversion(convert),
    .ifopt         => |*ifopt|      self.evalIfOpt(ifopt),
    .location      => |*loc|        self.evalLocation(loc),
    .map           => |*map|        self.evalMap(map),
    .match         => |*match|      self.evalMatch(match),
    .output        => |*output|     self.evalOutput(output),
    // the value is coerced into the expected type by evaluate().
    .reinterpret   => |*r|          self.doEvaluate(r.inner),
    .sequence      => |seq|         self.evalSequence(expr, seq),
    .tg_concat     => |*tgc|
      self.evalGenUnary("concat", tgc, "InvalidInnerConcatType"),
    .tg_list       => |*tgl|
      self.evalGenUnary("list", tgl, "InvalidInnerListType"),
    .tg_map        => |*tgm| self.evalGenMap(tgm),
    .tg_optional   => |*tgo|
      self.evalGenUnary("optional", tgo, "InvalidInnerOptionalType"),
    .tg_sequence   => |*tsq|        self.evalGenSequence(tsq),
    .value         => |value|       {
      // literals are constants, which hold a base reference.
      if (!value.constant) {
        value.constant = true;
        value.retain();
      }
      value.retain();
      return value;
    },
    .varargs       => |*varargs|    self.evalVarargs(varargs),
    .varmap        => |*varmap|     self.evalVarmap(varmap),
    .var_retrieval => |*var_retr|   self.evalVarRetr(var_retr),
    .void          =>               return self.ctx.values.void(expr.pos),
    .poison        =>               return self.ctx.values.poison(expr.pos),
  };
}

fn toString(self: *Evaluator, input: anytype) ![]u8 {
  const fmt = input.formatter();
  return self.ctx.global().print("{f}", .{fmt});
}

fn coerce(
  self         : *Evaluator,
  value        : *model.Value,
  expected_type: model.Type,
) nyarna.Error!*model.Value {
  const value_type = try self.ctx.types().valueType(value);
  if (
    value_type.eql(expected_type) or value_type.isNamed(.poison) or
    Types.containsAst(expected_type)
  ) return value;
  switch (expected_type) {
    .structural => |strct| switch (strct.*) {
      .callable => unreachable, // TODO: implement callable wrapper.
      .concat => |*concat| {
        var cv = try self.ctx.values.concat(value.origin, concat);
        switch (value.data) {
          .void   => {},
          .concat => |*con| for (con.content.items) |item| {
            const coerced = try self.coerce(item, concat.inner);
            coerced.retain();
            try cv.content.append(self.ctx.global(), coerced);
          },
          .definition, .location, .output, .record, .text, .@"type" => {
            const coerced = try self.coerce(value, concat.inner);
            coerced.retain();
            try cv.content.append(self.ctx.global(), coerced);
          },
          else => unreachable,
        }
        return cv.value();
      },
      .hashmap => |*map| {
        const coerced = try self.ctx.values.hashMap(value.origin, map);
        var iter = value.data.hashmap.items.iterator();
        while (iter.next()) |entry| {
          const key = try self.coerce(entry.key_ptr.*, map.key);
          const val = try self.coerce(entry.value_ptr.*, map.value);
          val.retain();
          try coerced.items.put(key, val);
        }
        return coerced.value();
      },
      // can never directly be the expected type but can exist as inner type.
      .intersection => |*inter| {
        if (value_type.isScalar()) {
          return try self.coerce(value, inter.scalar.?);
        }
        std.debug.assert(
          for (inter.types) |t| {
            if (value_type.eql(t)) break true;
            // the value may be a record that embeds one of the types. It stays
            // unchanged.
            if (value_type.isNamed(.record) and t.isNamed(.record) and
                value_type.named.data.record.isOrEmbeds(
                  &t.named.data.record)) break true;
          } else false
        );
        return value;
      },
      // can never be the expected type of a coercion.
      .optional => unreachable,
      .list => |*list| {
        const coerced = try self.ctx.values.list(value.origin, list);
        for (value.data.list.content.items) |item| {
          const coerced_item = try self.coerce(item, list.inner);
          coerced_item.retain();
          try coerced.content.append(self.ctx.global(), coerced_item);
        }
        return coerced.value();
      },
      .sequence => |*seq| {
        var lv = try self.ctx.values.seq(value.origin, seq);
        if (!value_type.isNamed(.void)) {
          switch (value.data) {
            .seq => |input_seq| {
              for (input_seq.content.items) |item| {
                const item_type = try self.ctx.types().valueType(item.content);
                if (seq.direct) |direct| if (
                  self.ctx.types().lesserEqual(item_type, direct)
                ) {
                  const coerced = try self.coerce(item.content, direct);
                  coerced.retain();
                  try lv.content.append(self.ctx.global(), .{
                    .content  = coerced,
                    .lf_after = item.lf_after,
                  });
                  continue;
                };
                std.debug.assert(for (seq.inner) |cur| {
                  if (cur.typedef().eql(item_type)) break true;
                } else false);
                item.content.retain();
                try lv.content.append(self.ctx.global(), item);
              }
            },
            else => {
              const seq_value = blk: {
                if (seq.direct) |direct| {
                  if (self.ctx.types().lesserEqual(value_type, direct)) {
                    break :blk try self.coerce(value, direct);
                  }
                }
                std.debug.assert(for (seq.inner) |cur| {
                  if (cur.typedef().eql(value_type)) break true;
                } else false);
                break :blk value;
              };
              seq_value.retain();
              try lv.content.append(
                self.ctx.global(), .{.content = seq_value, .lf_after = 0});
            }
          }
        }
        return lv.value();
      },
    },
    .named => |named| switch (named.data) {
      .poison => return value,
      // for .literal, this can only be a coercion from .space.
      // for .textual, this could be a coercion from any scalar type.
      .literal, .textual => {
        const content = switch (value.data) {
          .text    => |*text_val|  text_val.content,
          .num     => |*num_val|   try self.toString(num_val),
          .@"enum" => |ev|         ev.t.values.entries.items(.key)[ev.index],
          .void    => "",
          // type checking ensures this never happens
          else => unreachable,
        };
        return (
          switch (named.data) {
            .textual => |*txt| (
              try self.ctx.textFromString(value.origin, content, txt)
            ) orelse return self.ctx.values.poison(value.origin),
            else =>
              try self.ctx.values.textScalar(
                value.origin, expected_type, content)
          }
        ).value();
      },
      // an enum literal that has not been coerced statically, e.g. because it
      // is the result of an `\if`.
      .@"enum" => |*enum_type| {
        std.debug.assert(value_type.isNamed(.enum_literal));
        return if (
          try self.ctx.enumFrom(
            value.origin, value.data.text.content, enum_type)
        ) |ev| ev.value() else try self.ctx.values.poison(value.origin);
      },
      .record => |*rec| {
        std.debug.assert(for (value_type.named.data.record.embeds) |embed| {
          if (embed.t == rec) break true;
        } else false);
        return value;
      },
      // if coercion to a numeric type has been generated, it is guaranteed that
      // the target type contains all values of the input type, or the value is
      // reinterpreted (see Expression.Reinterpret) and will be checked by the
      // consumer (`scale`). The unit only applies to values of the same
      // dimension.
      .numeric => |*numeric| {
        const num  = &value.data.num;
        const unit = if (num.dim == numeric.dimension) num.cur_unit
          else numeric.dimension.baseUnit();
        return (
          try self.ctx.values.numScalar(value.origin, numeric.dimension,
            numeric, num.content, unit)
        ).value();
      },
      // coercion from a Numeric type to its dimension, or reinterpretation
      // of a value of another dimension (see Expression.Reinterpret). The
      // unit only applies to values of the same dimension.
      .dimension => |*dim| {
        const num = &value.data.num;
        const unit = if (num.dim == dim) num.cur_unit else dim.baseUnit();
        return (
          try self.ctx.values.numScalar(
            value.origin, dim, null, num.content, unit)
        ).value();
      },
      // other coercions can never happen.
      else => {
        const p = value.origin.formatter();
        const v = value_type.formatter();
        const e = expected_type.formatter();
        std.debug.panic(
          "{f}: coercion from {f} to {f} requested, which is illegal",
          .{p, v, e});
      }
    },
  }
}

/// evaluate the expression, and coerce the resulting value according to the
/// expression's expected type [8.3].
pub fn evaluate(
  self: *Evaluator,
  expr: *model.Expression,
) nyarna.Error!*model.Value {
  // doEvaluate returns an owned value, i.e. its reference counter has been
  // increased for the evaluation.
  const res = try self.doEvaluate(expr);
  const expected_type = self.ctx.types().expectedType(
    try self.ctx.types().valueType(res), expr.expected_type);
  const coerced = try self.coerce(res, expected_type);
  if (coerced != res) {
    // the coerced value replaces the evaluated one, which was only held for
    // the evaluation.
    coerced.retain();
    res.release();
  }
  return coerced;
}

pub fn processBackends(
  self     : *Evaluator,
  container: *nyarna.DocumentContainer,
) !void {
  const call_expr = try self.ctx.global().create(model.Expression);
  call_expr.* = .{
    .pos = model.Position.intrinsic(),
    .data = .{.call = .{
      .ns = 0,
      .target = undefined,
      .args = undefined,
    }},
    .expected_type = undefined,
  };
  const call = &call_expr.data.call;
  var i: usize = 0;
  while (i < container.documents.items.len) : (i += 1) {
    const doc = container.documents.items[i];
    if (doc.schema) |schema| if (schema.backend) |backend| {
      // generate the record value holding the input document's content and
      // metadata.
      const doc_val = try self.ctx.values.record(model.Position.intrinsic(),
        &backend.callable.sig.parameters[0].spec.t.named.data.record);
      doc_val.fields[0] = doc.name.value();
      doc_val.fields[1] = doc.body;
      doc.body.retain();

      // now, call the backend
      call.target = try self.ctx.createValueExpr((
        try self.ctx.values.funcRef(model.Position.intrinsic(), backend)
      ).value());
      var args = [_]model.Expression.Call.Arg{
        .{.assigned = try self.ctx.createValueExpr(doc_val.value())},
      };
      call.args = .{.items = &args, .sorter_entries = &.{}};
      call_expr.expected_type = backend.callable.sig.returns;
      const outputs = try self.evalCall(self, call);

      switch (outputs.data) {
        .concat => |*con| for (con.content.items) |item| switch (item.data) {
          .output => |*o| try container.documents.append(self.ctx.global(), o),
          .poison => {},
          else    => std.debug.panic(
            "{f}: unexpected content in output concat: {s}",
            .{item.origin, @tagName(item.data)}),
        },
        .poison => {},
        else    => std.debug.panic("{f}: unexpected content in outputs: {s}",
            .{outputs.origin, @tagName(outputs.data)}),
      }
    };
  }
}

const ConcatBuilder = struct {
  const MoreText = struct {
    pos    : model.Position,
    content: std.ArrayList(u8) = .empty,
  };

  cur          : ?*model.Value                = null,
  cur_items    : ?std.ArrayList(*model.Value) = null,
  ctx          : nyarna.Context,
  pos          : model.Position,
  inner_type   : model.Type,
  expected_type: model.Type,
  scalar_type  : ?model.Type,
  state: union(enum) {
    initial,
    first_text: *model.Value,
    more_text: MoreText,
  },

  fn init(
    ctx          : nyarna.Context,
    pos          : model.Position,
    expected_type: model.Type,
  ) ConcatBuilder {
    return .{
      .ctx           = ctx,
      .pos           = pos,
      .inner_type    = ctx.types().every(),
      .expected_type = expected_type,
      .scalar_type   = nyarna.Types.containedScalar(expected_type) orelse null,
      .state = .initial,
    };
  }

  fn emptyConcat(self: *ConcatBuilder) !*model.Value.Concat {
    return self.ctx.values.concat(
      self.pos, &self.expected_type.structural.concat);
  }

  fn concatWith(
    self     : *ConcatBuilder,
    first_val: *model.Value,
  ) !*model.Value.Concat {
    const cval = try self.emptyConcat();
    try cval.content.append(first_val);
    return cval;
  }

  fn initList(self: *ConcatBuilder, first_val: *model.Value) !void {
    self.cur_items = blk: {
      var list: std.ArrayList(*model.Value) = .empty;
      try list.append(self.ctx.global(), first_val);
      break :blk list;
    };
  }

  fn enqueue(self: *ConcatBuilder, item: *model.Value) !void {
    std.debug.assert(item.data != .seq);
    if (self.cur) |first_val| {
      try self.initList(first_val);
      self.cur = null;
    }
    const vt = try self.ctx.types().valueType(item);
    const new_type = try self.ctx.types().sup(self.inner_type, vt);
    self.inner_type = new_type;

    // the builder holds a reference to every item it stores. A resulting
    // concat takes it over.
    item.retain();
    if (self.cur_items) |*content| try content.append(self.ctx.global(), item)
    else self.cur = item;
  }

  fn finishText(self: *ConcatBuilder, more: *const MoreText) !void {
    const scalar_val = try self.ctx.values.textScalar(
      more.pos, self.scalar_type.?, more.content.items);
    try self.enqueue(scalar_val.value());
  }

  pub fn push(self: *ConcatBuilder, item: *model.Value) nyarna.Error!void {
    if (item.data == .void) return;
    var eval = self.ctx.evaluator();
    const value = switch (item.data) {
      .text => |*txt| if (self.scalar_type) |stype| (
        try eval.coerce(item, stype)
      ) else {
        std.debug.assert(txt.t.isNamed(.space));
        return;
      },
      .num, .@"enum" =>
        try eval.coerce(item, self.scalar_type.?),
      .concat => |*inner| {
        for (inner.content.items) |inner_item| try self.push(inner_item);
        return;
      },
      else => item,
    };
    switch (self.state) {
      .initial => {
        if (value.data == .text) {
          self.state = .{.first_text = value};
        } else try self.enqueue(value);
      },
      .first_text => |start| {
        if (value.data == .text) {
          self.state = .{.more_text = .{.pos = start.origin}};
          try self.state.more_text.content.appendSlice(
            self.ctx.global(), start.data.text.content);
          try self.state.more_text.content.appendSlice(
            self.ctx.global(), value.data.text.content);
          self.state.more_text.pos.end = value.origin.end;
        } else {
          try self.enqueue(start);
          try self.enqueue(value);
          self.state = .initial;
        }
      },
      .more_text => |*more| {
        if (value.data == .text) {
          try more.content.appendSlice(
            self.ctx.global(), value.data.text.content);
          more.pos.end = value.origin.end;
        } else {
          try self.finishText(more);
          try self.enqueue(value);
          self.state = .initial;
        }
      }
    }
  }

  pub fn pushSpace(self: *ConcatBuilder, lf_count: usize) !void {
    if (self.scalar_type == null) return;
    switch (self.state) {
      .initial => {
        var eval = self.ctx.evaluator();
        const content = try eval.lineFeeds(lf_count);
        self.state = .{.first_text = (
          try self.ctx.values.textScalar(
            model.Position.intrinsic(), self.ctx.types().space(), content
          )).value()
        };
      },
      .first_text => |start| {
        self.state = .{.more_text = .{.pos = start.origin}};
        const content = &self.state.more_text.content;
        try content.appendSlice(self.ctx.global(), start.data.text.content);
        try content.resize(self.ctx.global(), content.items.len + lf_count);
        @memset(content.items[content.items.len - lf_count..], '\n');
      },
      .more_text => |*more| {
        const content = &more.content;
        try content.resize(self.ctx.global(), content.items.len + lf_count);
        @memset(content.items[content.items.len - lf_count..], '\n');
      },
    }
  }

  fn finish(self: *ConcatBuilder) !*model.Value {
    switch (self.state) {
      .initial => {},
      .first_text => |first| try self.enqueue(first),
      .more_text => |*more| try self.finishText(more),
    }
    if (self.cur) |single| if (self.expected_type.isStruc(.concat)) {
      try self.initList(single);
    };
    if (self.cur_items) |cval| {
      if (self.inner_type.isNamed(.poison)) {
        return try self.ctx.values.poison(self.pos);
      }
      const t = (try self.ctx.types().concat(self.inner_type)).?;
      std.debug.assert(t.isStruc(.concat));
      return try self.ctx.values.value(self.pos, .{.concat = .{
        .t       = &t.structural.concat,
        .content = cval,
      }});
    } else if (self.cur) |single| {
      // the builder's reference is not needed anymore, but the value must stay
      // alive since it is returned.
      single.dropRef();
      return single;
    } else {
      return if (self.expected_type.isStruc(.concat)) (
        try self.ctx.values.concat(
          self.pos, &self.expected_type.structural.concat)
      ).value() else if (self.expected_type.isNamed(.void)) (
        try self.ctx.values.void(self.pos)
      ) else (
        try self.ctx.values.textScalar(self.pos, self.scalar_type.?, "")
      ).value();
    }
  }
};

const SequenceBuilder = struct {
  content  : std.ArrayList(model.Value.Seq.Item),
  t_builder: Types.SequenceBuilder,
  ctx      : nyarna.Context,
  is_poison: bool = false,

  pub fn init(ctx: nyarna.Context) SequenceBuilder {
    return .{
      .content   = .empty,
      .t_builder = Types.SequenceBuilder.init(ctx.types(), ctx.global(), true),
      .ctx       = ctx,
    };
  }

  fn enqueue(self: *@This(), item: model.Value.Seq.Item) !void {
    item.content.retain();
    try self.content.append(self.ctx.global(), item);
    const item_type = try self.ctx.types().valueType(item.content);
    const res =
      try self.t_builder.push(item_type.at(item.content.origin), false);
    std.debug.assert(res == .success);
  }

  pub fn push(
    self: *@This(),
    value: *model.Value,
    lf_after: usize,
  ) nyarna.Error!void {
    switch (value.data) {
      .seq => |*children| {
        for (children.content.items) |*item| {
          try self.push(item.content, item.lf_after);
        }
      },
      .void => {},
      .poison => self.is_poison = true,
      else => try self.enqueue(.{.content = value, .lf_after = lf_after})
    }
  }

  pub fn finish(self: *@This(), pos: model.Position) !*model.Value {
    const res = try self.t_builder.finish(null, null);
    return try self.ctx.values.value(
      pos, if (res.t.isNamed(.poison)) .poison else .{
        .seq = .{
          .content = self.content,
          .t = &res.t.structural.sequence,
        },
      });
  }
};