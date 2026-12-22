const std = @import("std");

const LiteralNumber = @import("../Parser.zig").LiteralNumber;
const nyarna        = @import("../../nyarna.zig");

const errors = nyarna.errors;
const model  = nyarna.model;
const Types  = nyarna.Types;

const totalOrderLess = @import("helpers.zig").totalOrderLess;

pub const EnumBuilder = struct {
  const Self = @This();

  ctx: nyarna.Context,
  ret: *model.Type.Enum,

  pub fn init(ctx: nyarna.Context, pos: model.Position) !Self {
    const named = try ctx.global().create(model.Type.Named);
    named.* = .{
      .at   = pos,
      .name = .none,
      .data = .{.@"enum" = .{.values = .empty}},
    };
    return Self{.ctx = ctx, .ret = &named.data.@"enum"};
  }

  /// adds a value. It is an error if the enum has the value already, which
  /// stays as it is.
  pub fn add(self: *Self, value: []const u8, pos: model.Position) !void {
    const res = try self.ret.values.getOrPut(self.ctx.global(), value);
    if (res.found_existing) {
      self.ctx.logger.DuplicateEnumValue(value, pos, res.value_ptr.*);
    } else res.value_ptr.* = pos;
  }

  pub fn finish(self: *Self) *model.Type.Enum {
    return self.ret;
  }
};

/// Offers facilities to generate Intersection types. Assumes all given types
/// are either Record or Scalar types, and at most one Scalar type is given.
///
/// Types are to be given as list of `[]const model.Type`, where the types in
/// each slices are ordered according to the artificial type order. This API is
/// designed so that Record and Scalar types can be put in as single-value
/// slice, while referred Intersections will get the scalar part figured out
/// externally while the non-scalar part is a slice that fulfills our
/// precondition and can therefore be put in directly.
pub const IntersectionBuilder = struct {
  const Self = @This();
  const Source = struct {
    pos: model.Position,
    types: []const model.Type,
  };

  fn Static(comptime size: usize) type {
    return struct {
      sources: [size]Source,
      indexes: [size]usize,

      pub fn init(sources: anytype) @This() {
        var ret: @This() = undefined;
        inline for (
          @typeInfo(@TypeOf(sources)).@"struct".field_names, 0..
        ) |name, index| {
          const value = @field(sources, name);
          switch (@typeInfo(@TypeOf(value)).pointer.size) {
            .one => ret.sources[index] = .{
              .pos   = undefined, // never used for static
              .types = @as([*]const model.Type, @ptrCast(value))[0..1],
            },
            .slice => ret.sources[index] = .{.pos = undefined, .types = value},
            else => unreachable,
          }
          ret.indexes[index] = 0;
        }
        return ret;
      }
    };
  }

  pub fn staticSources(sources: anytype) Static(sources.len) {
    return Static(sources.len).init(sources);
  }

  sources  : []Source,
  indexes  : []usize,
  filled   : usize,
  allocator: ?std.mem.Allocator,

  pub fn init(
    max_sources: usize,
    allocator  : std.mem.Allocator,
  ) !Self {
    return Self{
      .sources   = try allocator.alloc(Source, max_sources),
      .indexes   = try allocator.alloc(usize, max_sources),
      .filled    = 0,
      .allocator = allocator,
    };
  }

  pub fn calcFrom(types: *Types, input: anytype) !model.Type {
    var static = Static(input.len).init(input);
    var self = Self.initStatic(&static);
    return self.finish(types);
  }

  fn initStatic(static: anytype) Self {
    return Self{
      .sources   = &static.sources,
      .indexes   = &static.indexes,
      .filled    = static.sources.len,
      .allocator = null,
    };
  }

  /// makes room for another source. A match with intersections as keys has
  /// more sources than branches.
  fn grow(self: *Self) !void {
    if (self.filled < self.sources.len) return;
    const alloc = self.allocator.?;
    const len = @max(4, self.sources.len * 2);
    self.sources = try alloc.realloc(self.sources, len);
    self.indexes = try alloc.realloc(self.indexes, len);
  }

  pub fn push(self: *Self, item: []const model.Type) !void {
    for (item) |t| std.debug.assert(t.isScalar() or t.isNamed(.record));
    try self.grow();
    self.sources[self.filled] = .{
      .pos   = undefined, // push used only in non-unique context
      .types = item,
    };
    self.indexes[self.filled] = 0;
    self.filled += 1;
  }

  /// returns position of previously given type if it already exists
  pub fn pushUnique(
    self: *Self,
    t   : *const model.Type,
    pos : model.Position,
  ) !?model.Position {
    for (self.sources[0..self.filled]) |prev| {
      for (prev.types) |pt| {
        if (t.eql(pt)) return prev.pos;
      }
    }
    try self.push(@as([*]const model.Type, @ptrCast(t))[0..1]);
    self.sources[self.filled - 1].pos = pos;
    return null;
  }

  pub fn finish(self: *Self, types: *Types) !model.Type {
    var iter = Types.TreeNode(void).Iter{
      .cur = &types.prefix_trees.intersection, .types = types,
    };
    var tcount = @as(usize, 0);
    var scalar: ?model.Type = null;
    const input = self.sources[0..self.filled];
    while (true) {
      var cur_type: ?model.Type = null;
      for (input, 0..) |item, index| {
        const list = item.types;
        if (list.len > self.indexes[index]) {
          const next = list[self.indexes[index]];
          if (cur_type) |previous| {
            if (totalOrderLess(undefined, next, previous)) cur_type = next;
          } else cur_type = next;
        }
      }
      if (cur_type) |next_type| {
        for (input, 0..) |item, index| {
          const list = item.types;
          const list_index = self.indexes[index];
          if (list_index < list.len and list[list_index].eql(next_type)) {
            self.indexes[index] += 1;
          }
        }
        try iter.descend(next_type, {});
        if (next_type.isScalar()) {
          std.debug.assert(scalar == null);
          scalar = next_type;
        } else tcount += 1;
      } else break;
    }
    switch (tcount) {
      0 => return scalar orelse types.every(),
      1 => if (scalar == null) return input[0].types[0],
      else => {},
    }

    defer if (self.allocator) |allocator| {
      allocator.free(self.sources);
      allocator.free(self.indexes);
    };

    return model.Type{.structural = iter.cur.value orelse blk: {
      var new = try types.allocator.create(model.Type.Structural);
      new.* = .{.intersection = undefined};
      const new_in = &new.intersection;
      new_in.* = .{
        .scalar = scalar,
        .types = try types.allocator.alloc(model.Type, tcount),
      };
      var target_index = @as(usize, 0);
      for (input, 0..) |_, index| self.indexes[index] = 0;
      while (true) {
        var cur_type: ?model.Type = null;
        for (input, 0..) |item, index| {
          const vals = item.types;
          if (self.indexes[index] < vals.len) {
            const next_in_list = vals[self.indexes[index]];
            if (cur_type) |previous| {
              if (totalOrderLess(undefined, next_in_list, previous))
                cur_type = next_in_list;
            } else cur_type = next_in_list;
          }
        }
        if (cur_type) |next_type| {
          for (input, 0..) |item, index| {
            const vals = item.types;
            const list_index = self.indexes[index];
            if (list_index < vals.len and vals[list_index].eql(next_type)) {
              self.indexes[index] += 1;
            }
          }
          if (next_type.isScalar()) {
            new_in.scalar = next_type;
          } else {
            new_in.types[target_index] = next_type;
            target_index += 1;
          }
        } else break;
      }
      iter.cur.value = new;
      break :blk new;
    }};
  }
};

pub const DimensionBuilder = struct {
  const Self = @This();

  ctx          : nyarna.Context,
  private      : std.mem.Allocator,
  ret          : *model.Type.Dimension,
  positions    : std.StringHashMapUnmanaged(model.Position) = .empty,
  units        : std.ArrayList(model.Type.Dimension.Unit) = .empty,
  inverse_units: std.ArrayList(model.Type.Dimension.Unit) = .empty,

  pub fn init(
    ctx    : nyarna.Context,
    private: std.mem.Allocator,
    pos    : model.Position,
  ) !Self {
    const named = try ctx.global().create(model.Type.Named);
    named.* = .{
      .at   = pos,
      .name = .none,
      .data = .{.dimension = .{.suffixes = undefined}},
    };
    return Self{
      .ctx = ctx, .private = private, .ret = &named.data.dimension,
    };
  }

  /// Suffixes must be recognizable in both prose and verse: they may not
  /// contain whitespace or any of `()[]{},;:` (which end a suffix in verse),
  /// and may not start with a digit or a verse special character (so that an
  /// infix operator can be told apart from a suffix).
  fn validSuffix(suffix: []const u8) bool {
    if (suffix.len == 0) return false;
    const special = ".,()[]{}&=;\"'?!:+-*/|<>#^";
    if (std.mem.indexOfScalar(u8, special, suffix[0]) != null) return false;
    if (suffix[0] >= '0' and suffix[0] <= '9') return false;
    for (suffix) |c| switch (c) {
      '(', ')', '[', ']', '{', '}', ',', ';', ':', ' ', '\t', '\n', '\r' =>
        return false,
      else => {},
    };
    return true;
  }

  /// adds a unit. The factor is a numeric literal with the placeholder suffix
  /// `u` for the (possibly non-existing) unit with factor 1, e.g. `60u`. If
  /// `u` is in the denominator, e.g. `1000//u`, the unit is a unit of the
  /// inverse dimension.
  pub fn unit(
    self  : *Self,
    pos   : model.Position,
    factor: LiteralNumber,
    suffix: []const u8,
  ) !void {
    if (!std.mem.eql(u8, factor.suffix, "u")) {
      self.ctx.logger.InvalidFactor(pos, factor.repr);
      return;
    }
    if (factor.num.numerator <= 0) {
      self.ctx.logger.FactorMustBePositive(pos, factor.repr);
      return;
    }
    if (!validSuffix(suffix)) {
      self.ctx.logger.InvalidSuffix(pos, suffix);
      return;
    }
    const res = try self.positions.getOrPut(self.private, suffix);
    if (res.found_existing) {
      self.ctx.logger.DuplicateSuffix(suffix, pos, res.value_ptr.*);
      return;
    }
    res.value_ptr.* = pos;
    const list =
      if (factor.suffix_in_denominator) &self.inverse_units else &self.units;
    try list.append(self.ctx.global(), .{
      .suffix = suffix, .factor = factor.num.canonical(),
    });
  }

  pub fn finish(self: *Self) *model.Type.Dimension {
    self.ret.suffixes = self.units.items;
    self.ret.inverse_suffixes = self.inverse_units.items;
    self.positions.deinit(self.private);
    return self.ret;
  }

  pub fn abort(self: *Self) void {
    self.ctx.global().destroy(self.ret.named());
  }
};

pub const NumericBuilder = struct {
  const Self = @This();

  ctx         : nyarna.Context,
  ret         : *model.Type.Numeric,
  pos         : model.Position,
  failed      : bool = false,
  rounding_pos: ?model.Position = null,

  pub fn init(
    ctx      : nyarna.Context,
    pos      : model.Position,
    dimension: *const model.Type.Dimension,
  ) !Self {
    const named = try ctx.global().create(model.Type.Named);
    named.* = .{
      .at   = pos,
      .name = .none,
      .data = .{.numeric = .{.dimension = dimension}},
    };
    return Self{.ctx = ctx, .ret = &named.data.numeric, .pos = pos};
  }

  fn bound(self: *Self, input: LiteralNumber, pos: model.Position) ?model.Num {
    const lit = self.ctx.literalNum(
      pos, input, self.ret.dimension, self.ret.typedef()) orelse return null;
    return lit.num;
  }

  pub fn min(self: *Self, num: LiteralNumber, pos: model.Position) void {
    self.ret.min = self.bound(num, pos);
  }

  pub fn max(self: *Self, num: LiteralNumber, pos: model.Position) void {
    self.ret.max = self.bound(num, pos);
  }

  pub fn exp(self: *Self, num: LiteralNumber, pos: model.Position) void {
    const value = num.numerator.value;
    if (
      !num.isPlainInt() or
      value < std.math.minInt(i8) or value > std.math.maxInt(i8)
    ) {
      self.ctx.logger.InvalidExponent(pos, num.repr);
      self.failed = true;
    } else self.ret.exp = @intCast(value);
  }

  pub fn rounding(
    self  : *Self,
    policy: model.RoundingPolicy,
    pos   : model.Position,
  ) void {
    self.ret.rounding = policy;
    self.rounding_pos = pos;
  }

  pub fn finish(self: *Self) ?*model.Type.Numeric {
    if (self.rounding_pos) |pos| if (self.ret.exp == null) {
      self.ctx.logger.RoundingWithoutExp(pos);
      self.failed = true;
    };
    if (self.ret.min) |lower| if (self.ret.max) |upper| {
      if (lower.order(upper) == .gt) {
        self.ctx.logger.IllegalNumericInterval(self.pos);
        self.failed = true;
      }
    };
    if (self.failed) {
      self.abort();
      return null;
    }
    return self.ret;
  }

  pub fn abort(self: *Self) void {
    self.ctx.global().destroy(self.ret.named());
  }
};

pub const SequenceBuilder = struct {
  const Self = @This();

  pub const TypeAt = struct {
    t  : model.Type,
    pos: model.Position,
  };

  pub const PushResult = union(enum) {
    not_disjoint    : model.SpecType,
    not_compatible  : model.SpecType,
    invalid_non_void: model.SpecType,
    invalid_direct, invalid_inner, success,

    pub fn report(
      self  : PushResult,
      cur   : model.SpecType,
      logger: *errors.Handler,
    ) void {
      switch (self) {
        .not_disjoint => |t| logger.TypesNotDisjoint(&.{cur, t}),
        .not_compatible => |t| logger.IncompatibleTypes(&.{cur, t}),
        .invalid_non_void => |t|
          logger.NonEmptyAfterNonSequentiable(&.{cur, t}),
        .invalid_direct => logger.InvalidDirectSequenceType(&.{cur}),
        .invalid_inner => logger.InvalidInnerSequenceType(&.{cur}),
        .success => {},
      }
    }
  };

  pub const BuildResult = struct {
    t: model.Type,
    auto: union(enum) {
      not_disjoint: model.SpecType,
      non_optional: model.SpecType,
      with_direct : model.SpecType,
      success, invalid_inner, no_primary,
    },

    pub fn report(
      self     : BuildResult,
      auto_type: ?model.SpecType,
      logger   : *errors.Handler,
    ) void {
      switch (self.auto) {
        .not_disjoint  => |t| logger.TypesNotDisjoint(&.{auto_type.?, t}),
        .non_optional  => |t|
          logger.AutoTypeParamNotOptional(&.{auto_type.?, t}),
        .with_direct   => |t|
          logger.AutoTypeWithDirectType(&.{auto_type.?, t}),
        .invalid_inner => logger.InvalidInnerSequenceType(&.{auto_type.?}),
        .no_primary    => logger.AutoTypeNeedsPrimary(&.{auto_type.?}),
        .success       => {},
      }
    }
  };

  types     : *Types,
  temp_alloc: std.mem.Allocator,
  direct    : ?model.SpecType = null,
  single    : ?model.SpecType = null,
  list      : std.ArrayList(*model.Type.Record) = .empty,
  positions : std.ArrayList(model.Position) = .empty,
  non_voids : u21 = 0,
  /// if true, a \Sequence type will always be created. Also errors will be
  /// logged if pushed types are merged into previously given types.
  force: bool,
  poison: bool = false,

  pub fn init(
    types     : *Types,
    temp_alloc: std.mem.Allocator,
    force     : bool,
  ) Self {
    return .{
      .types      = types,
      .temp_alloc = temp_alloc,
      .force      = force,
      .poison     = false,
    };
  }

  fn errorIfForced(self: *Self, force_direct: bool) PushResult {
    if (self.force) {
      return if (force_direct)
        PushResult.invalid_direct else PushResult.invalid_inner;
    } else return PushResult.success;
  }

  fn mergeType(
    self        : *Self,
    spec        : model.SpecType,
    force_direct: bool,
  ) std.mem.Allocator.Error!PushResult {
    const to_add = switch (spec.t) {
      .named => |named| switch (named.data) {
        .void, .space => return self.errorIfForced(force_direct),
        .poison => {
          self.poison = true;
          return PushResult.success;
        },
        .record => |*rec| {
          // OPPORTUNITY: sort this list here?
          for (self.list.items, 0..) |item, i| {
            if (item.typedef().eql(spec.t)) {
              return if (force_direct) PushResult{
                .not_disjoint = item.typedef().at(self.positions.items[i])
              } else PushResult.success;
            }
          }
          try self.list.append(self.types.allocator, rec);
          try self.positions.append(self.temp_alloc, spec.pos);
          self.non_voids += 1;
          return PushResult.success;
        },
        .textual, .location, .definition, .literal, .every => spec,
        .@"enum" => blk: {
          const res = self.errorIfForced(force_direct);
          if (res != .success) return res;
          break :blk self.types.system.identifier.at(spec.pos);
        },
        .dimension, .numeric => blk: {
          const res = self.errorIfForced(force_direct);
          if (res != .success) return res;
          break :blk self.types.text().at(spec.pos);
        },
        else => {
          const res = self.errorIfForced(force_direct);
          if (res == .success) {
            self.non_voids += 1;
            if (self.direct) |direct| return PushResult{.not_disjoint = direct};
            if (self.list.items.len > 0) {
              return PushResult{.not_disjoint =
                self.list.items[0].typedef().at(self.positions.items[0])};
            }
            self.single = spec;
          }
          return res;
        },
      },
      .structural => |struc| switch (struc.*) {
        .optional => |*opt| {
          const res = self.errorIfForced(force_direct);
          if (res != .success) return res;
          return try self.mergeType(opt.inner.at(spec.pos), force_direct);
        },
        .callable, .list, .hashmap => {
          const res = self.errorIfForced(force_direct);
          if (res == .success) {
            self.non_voids += 1;
            if (self.direct) |direct| return PushResult{.not_disjoint = direct};
            if (self.list.items.len > 0) {
              return PushResult{.not_disjoint =
                self.list.items[0].typedef().at(self.positions.items[0])};
            }
            self.single = spec;
          }
          return res;
        },
        .concat => spec,
        .intersection => |*inter| blk: {
          // an intersection of records only is a set of alternatives that
          // are paragraphs of their own, so its records are inner types.
          // Making the intersection the direct type would make it
          // impossible to combine it with an auto type.
          if (inter.scalar != null) break :blk spec;
          for (inter.types) |t| {
            const res = try self.push(t.at(spec.pos), force_direct);
            if (res != .success) return res;
          }
          return PushResult.success;
        },
        .sequence => |*seq| {
          self.non_voids += 1;
          if (seq.direct) |other_direct| {
            const res = try self.push(other_direct.at(spec.pos), true);
            if (res != .success) return res;
          }
          for (seq.inner) |inner| {
            const res = try self.push(inner.typedef().at(spec.pos), false);
            if (res != .success) return res;
          }
          return PushResult.success;
        },
      },
    };
    self.non_voids += 1;
    if (self.direct) |direct| {
      const sup = try self.types.sup(direct.t, to_add.t);
      std.debug.assert(!sup.isNamed(.poison));
      self.direct = sup.at(direct.pos.span(to_add.pos));
    } else {
      self.direct = to_add;
    }
    return PushResult.success;
  }

  /// returns the previous type the pushed type is incompatible with, if any.
  pub fn push(
    self        : *Self,
    input       : model.SpecType,
    force_direct: bool,
  ) std.mem.Allocator.Error!PushResult {
    const spec = if (input.t.isStruc(.optional)) blk: {
      const res = self.errorIfForced(force_direct);
      if (res != .success) return res;
      break :blk input.t.structural.optional.inner.at(input.pos);
    } else input;

    if (self.single) |single| {
      switch (spec.t) {
        .named => |named| switch (named.data) {
          .void, .space => return PushResult.success,
          .poison => {
            self.poison = true;
            return PushResult.success;
          },
          else => {},
        },
        else => {},
      }
      return PushResult{.invalid_non_void = single};
    }
    if (self.direct) |*direct| {
      if (force_direct) {
        if (
          switch (spec.t) {
            .named => |named| switch (named.data) {
              .textual, .location, .definition, .literal, .every, .record =>
                false,
              .poison => {
                self.poison = true;
                return PushResult.success;
              },
              else => true,
            },
            .structural => |struc| switch (struc.*) {
              .concat, .intersection => false,
              else => true,
            },
          }
        ) {
          return self.errorIfForced(true);
        }
        const new = try self.types.sup(direct.t, spec.t);
        if (new.isNamed(.poison)) return PushResult{.not_compatible = direct.*};
        direct.t = new;
        self.non_voids += 1;
        return PushResult.success;
      } else if (self.types.lesserEqual(spec.t, direct.t)) {
        self.non_voids += 1;
        return PushResult.success;
      } else if (
        !spec.t.isStruc(.sequence) and !spec.t.isNamed(.poison) and
        self.types.greater(spec.t, direct.t)
      ) {
        self.direct = spec;
        self.non_voids += 1;
        return PushResult.success;
      }
    }
    return try self.mergeType(spec, force_direct);
  }

  pub fn finish(
    self     : *Self,
    auto     : ?model.SpecType,
    generated: ?*model.Type.Sequence,
  ) !BuildResult {
    var res = BuildResult{.t = undefined, .auto = .success};
    const processed_auto = if (auto) |at| switch (at.t) {
      .structural => blk: {
        res.auto = .invalid_inner;
        break :blk null;
      },
      .named => |named| switch (named.data) {
        .record => |*rec| blk: {
          if (self.direct) |direct| {
            // the evaluator converts into either the direct or the auto
            // type, never both.
            res.auto = .{.with_direct = direct};
            break :blk null;
          }
          for (self.list.items, 0..) |item, i| {
            if (item == rec) {
              res.auto = .{
                .not_disjoint = item.typedef().at(self.positions.items[i]),
              };
              break :blk null;
            }
          }
          const sig = rec.constructor.sig;
          if (sig.primary == null) {
            res.auto = .no_primary;
            break :blk null;
          }
          for (sig.parameters, 0..) |param, index| if (index != sig.primary.?) {
            if (
              !switch (param.spec.t) {
                .structural => |strct| switch (strct.*) {
                  .concat, .optional, .sequence => true,
                  .list    => param.capture == .varargs,
                  .hashmap => if (sig.varmap) |vi| (
                    vi == @as(u21, @intCast(index))
                  ) else false,
                  else     => false,
                },
                .named => |n| n.data == .void,
              }
            ) {
              res.auto = .{.non_optional = param.spec};
              break :blk null;
            }
          };

          try self.list.append(self.types.allocator, rec);
          break :blk rec;
        },
        else => blk: {
          res.auto = .invalid_inner;
          break :blk null;
        }
      },
    } else null;

    if (self.force) self.non_voids += 2;
    self.positions.deinit(self.temp_alloc);
    if (self.poison) {
      res.t = self.types.poison();
      return res;
    } else if (self.single) |single| {
      res.t = single.t;
      return res;
    } else switch (self.non_voids) {
      0 => {
        res.t = self.types.void();
        return res;
      },
      1 => {
        res.t = if (self.direct) |direct|
          direct.t else self.list.items[0].typedef();
        return res;
      },
      else => {},
    }

    if (processed_auto) |at| {
      const repr = try self.types.calcSequence(
        if (self.direct) |direct| direct.t else null, self.list.items);
      const ret = if (generated) |gt| gt else blk: {
        const struc = try self.types.allocator.create(model.Type.Structural);
        struc.* = .{.sequence = undefined};
        break :blk &struc.sequence;
      };
      const index = for (repr.structural.sequence.inner, 0..) |item, i| {
        if (item == at) break i;
      } else unreachable;
      ret.* = .{
        .direct = if (self.direct) |direct| direct.t else null,
        .inner = repr.structural.sequence.inner,
        .auto = .{
          .index = @as(u21, @intCast(index)),
          .repr = &repr.structural.sequence,
        },
      };
      res.t = ret.typedef();
      return res;
    } else {
      if (generated) |gt| {
        try self.types.registerSequence(
          if (self.direct) |direct| direct.t else null, self.list.items, gt);
        res.t = gt.typedef();
        return res;
      } else {
        res.t = try self.types.calcSequence(
          if (self.direct) |direct| direct.t else null, self.list.items);
        return res;
      }
    }
  }
};