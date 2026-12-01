//! A numeric value, represented as `numerator / denominator * 10 ^ exponent`.
//!
//! This is the content of values of Dimension and Numeric types, and also
//! used for unit factors and bounds of Numeric types. The representation
//! preserves the input: `1.50` is `(150, 1, -2)` while `1.5` is `(15, 1, -1)`.
//! Values with different representations may describe the same number, use
//! order() for comparison.
//!
//! Operations compute exactly with wide intermediates and only lose precision
//! if the result does not fit into the representation. In that case, the
//! result is truncated towards zero and marked as inexact.

const std = @import("std");

const model = @import("../model.zig");

const Num = @This();

numerator  : i64,
denominator: u56 = 1,
exponent   : i8  = 0,

/// result of an operation.
pub const Result = struct {
  num    : Num,
  /// precision has been lost to fit the result into the representation.
  inexact: bool,
};

/// result of rounding to an exponent.
pub const RoundingResult = enum {
  ok,
  /// rounding is necessary, but the policy is `error`.
  inexact,
  /// the result does not fit into the representation.
  overflow,
};

pub fn fromInt(value: i64) Num {
  return .{.numerator = value};
}

pub fn isZero(self: Num) bool {
  return self.numerator == 0;
}

/// returns the value as integer if it is integral and fits into an i64.
pub fn toInt(self: Num) ?i64 {
  var w = Wide.from(self);
  w.reduce();
  if (w.d != 1) return null;
  while (w.e > 0) : (w.e -= 1) {
    const r = @mulWithOverflow(w.n, 10);
    if (r[1] != 0) return null;
    w.n = r[0];
  }
  while (w.e < 0) : (w.e += 1) {
    if (@rem(w.n, 10) != 0) return null;
    w.n = @divTrunc(w.n, 10);
  }
  return std.math.cast(i64, w.n);
}

/// a canonical representation of the value: the fraction is reduced, factors
/// of 10 are moved into the exponent where possible. Values describing the
/// same number have the same canonical representation.
pub fn canonical(self: Num) Num {
  var w = Wide.from(self);
  w.reduce();
  if (w.n == 0) return .{.numerator = 0};
  // convert denominators with only the prime factors 2 and 5 to decimals.
  _ = w.toDecimal();
  while (@rem(w.n, 10) == 0) {
    w.n = @divExact(w.n, 10);
    w.e += 1;
  }
  return (w.narrow() orelse return self).num;
}

pub fn hash(self: Num) u64 {
  const c = self.canonical();
  var hasher = std.hash.Wyhash.init(0);
  std.hash.autoHash(&hasher, c.numerator);
  std.hash.autoHash(&hasher, c.denominator);
  std.hash.autoHash(&hasher, c.exponent);
  return hasher.final();
}

/// compares the numbers described by the two values.
pub fn order(a: Num, b: Num) std.math.Order {
  const x: i128 = @as(i128, a.numerator) * b.denominator;
  const y: i128 = @as(i128, b.numerator) * a.denominator;
  const sx = std.math.sign(x);
  const sy = std.math.sign(y);
  if (sx != sy) return std.math.order(sx, sy);
  if (sx == 0) return .eq;
  const mag = orderMagnitude(@abs(x), a.exponent, @abs(y), b.exponent);
  return if (sx > 0) mag else mag.invert();
}

fn orderMagnitude(x: u128, ex: i32, y: u128, ey: i32) std.math.Order {
  if (ex < ey) return orderMagnitude(y, ey, x, ex).invert();
  var shifted = x;
  var k = ex - ey;
  while (k > 0) : (k -= 1) {
    const r = @mulWithOverflow(shifted, 10);
    // y is less than 2^127, so x is larger.
    if (r[1] != 0) return .gt;
    shifted = r[0];
  }
  return std.math.order(shifted, y);
}

pub fn add(a: Num, b: Num) ?Result {
  var x = Wide{
    .n = @as(i128, a.numerator) * b.denominator,
    .d = @as(i128, a.denominator) * b.denominator,
    .e = a.exponent,
  };
  var y_n: i128 = @as(i128, b.numerator) * a.denominator;
  var y_e: i32 = b.exponent;
  // align the exponents by shifting up the number with the larger exponent.
  // if that would overflow, shift down the other one instead.
  if (x.e < y_e) {
    std.mem.swap(i128, &x.n, &y_n);
    std.mem.swap(i32, &x.e, &y_e);
  }
  while (x.e > y_e) {
    const r = @mulWithOverflow(x.n, 10);
    if (r[1] != 0) break;
    x.n = r[0];
    x.e -= 1;
  }
  while (x.e > y_e) : (y_e += 1) {
    if (@rem(y_n, 10) != 0) x.inexact = true;
    y_n = @divTrunc(y_n, 10);
  }
  while (true) {
    const r = @addWithOverflow(x.n, y_n);
    if (r[1] == 0) {
      x.n = r[0];
      break;
    }
    if (@rem(x.n, 10) != 0 or @rem(y_n, 10) != 0) x.inexact = true;
    x.n = @divTrunc(x.n, 10);
    y_n = @divTrunc(y_n, 10);
    x.e += 1;
  }
  return x.narrow();
}

pub fn neg(self: Num) ?Result {
  var w = Wide.from(self);
  w.n = -w.n;
  return w.narrow();
}

pub fn sub(a: Num, b: Num) ?Result {
  const nb = b.neg() orelse return null;
  const res = add(a, nb.num) orelse return null;
  return .{.num = res.num, .inexact = res.inexact or nb.inexact};
}

/// multiplies a value with any number of factors. Only loses precision if the
/// final result does not fit into the representation.
pub const Product = struct {
  w: Wide,

  pub fn init(value: Num) Product {
    return .{.w = Wide.from(value)};
  }

  pub fn mul(self: *Product, f: Num) void {
    self.mulRaw(f.numerator, f.denominator, f.exponent);
  }

  /// divides by the given value, which must not be zero.
  pub fn div(self: *Product, f: Num) void {
    std.debug.assert(f.numerator != 0);
    const sign: i128 = if (f.numerator < 0) -1 else 1;
    self.mulRaw(
      sign * @as(i128, f.denominator), sign * @as(i128, f.numerator),
      -@as(i32, f.exponent));
  }

  /// multiplies with `f_n / f_d * 10^f_e`, where `f_d` is positive.
  fn mulRaw(self: *Product, f_n_in: i128, f_d_in: i128, f_e: i32) void {
    var f_n = f_n_in;
    var f_d = f_d_in;
    // cross-reduce to keep the numbers small.
    const g1 = gcd(self.w.n, f_d);
    self.w.n = @divExact(self.w.n, g1);
    f_d = @divExact(f_d, g1);
    const g2 = gcd(f_n, self.w.d);
    f_n = @divExact(f_n, g2);
    self.w.d = @divExact(self.w.d, g2);
    self.w.e += f_e;
    while (true) {
      const r = @mulWithOverflow(self.w.n, f_n);
      if (r[1] == 0) {
        self.w.n = r[0];
        break;
      }
      self.w.truncNumerator();
    }
    while (true) {
      const r = @mulWithOverflow(self.w.d, f_d);
      if (r[1] == 0) {
        self.w.d = r[0];
        break;
      }
      self.w.truncDenominator();
    }
  }

  pub fn finish(self: Product) ?Result {
    return self.w.narrow();
  }

  pub const Fitted = union(enum) {
    ok: Num,
    /// rounding was necessary, but the policy is `error`.
    inexact,
    overflow,
  };

  /// like fitDecimal on the result, but rounds the exact product instead of
  /// the one narrowed to the representation, so that rounding only happens
  /// once.
  pub fn finishFitted(
    self  : Product,
    exp   : i8,
    policy: model.RoundingPolicy,
  ) Fitted {
    var w = self.w;
    w.reduce();
    const fits = w.d == 1 and w.e >= exp and !w.inexact and
      w.n >= std.math.minInt(i64) and w.n <= std.math.maxInt(i64);
    if (!fits) {
      var rounded = w;
      switch (rounded.roundToExp(exp, policy)) {
        .ok       => w = rounded,
        .inexact  => return .inexact,
        // the value is too large for the exponent, so the representation
        // loses precision anyway. Narrowing handles that.
        .overflow => {},
      }
    }
    const res = w.narrow() orelse return .overflow;
    if (res.inexact and policy == .@"error") return .inexact;
    var num = res.num;
    return switch (num.fitDecimal(exp, policy)) {
      .ok       => .{.ok = num},
      .inexact  => .inexact,
      .overflow => .overflow,
    };
  }
};

/// rounds the value so that it has denominator 1 and the given exponent, using
/// the given policy. If `force_exp` is false, trailing zeros are removed
/// afterwards, yielding the largest exponent possible without losing
/// precision.
pub fn roundTo(
  self     : *Num,
  exp      : i8,
  policy   : model.RoundingPolicy,
  force_exp: bool,
) RoundingResult {
  var w = Wide.from(self.*);
  w.reduce();
  var res = switch (w.roundToExp(exp, policy)) {
    .ok       => w,
    .inexact  => return .inexact,
    .overflow => return .overflow,
  };
  if (!force_exp) {
    if (res.n == 0) {
      res.e = @max(exp, 0);
    } else while (@rem(res.n, 10) == 0) {
      res.n = @divExact(res.n, 10);
      res.e += 1;
    }
  }
  self.* = (res.narrow() orelse return .overflow).num;
  return .ok;
}

/// adjusts the value for a decimal type with the given minimal exponent: the
/// value must have denominator 1 and an exponent not lesser than `exp`. Values
/// that already fulfill this are left unchanged.
pub fn fitDecimal(
  self  : *Num,
  exp   : i8,
  policy: model.RoundingPolicy,
) RoundingResult {
  if (self.denominator == 1 and self.exponent >= exp) return .ok;
  return self.roundTo(exp, policy, true);
}

//----------------------------------------------------------------------------//
// rendering                                                                  //
//----------------------------------------------------------------------------//

/// the unit with which a value is rendered.
pub const Unit = struct {
  factor : Num,
  suffix : []const u8,
  /// the suffix is a suffix of the inverse dimension, so the value is
  /// rendered with the suffix in the denominator.
  inverse: bool,

  pub const none = Unit{
    .factor = .{.numerator = 1}, .suffix = "", .inverse = false,
  };
};

pub const RenderOptions = struct {
  exp           : ?i8 = null,
  rounding      : model.RoundingPolicy = .half_even,
  force_decimals: bool = true,
};

/// a value prepared for rendering in a specific unit.
pub const Rendered = struct {
  p     : i128,
  q     : i128,
  n     : i32,
  unit  : Unit,

  pub const Result = union(enum) {
    ok      : Rendered,
    inexact,
    overflow,
  };

  /// prepares rendering the value in the given unit, see the spec of `fmt`.
  pub fn init(value: Num, unit: Unit, opts: RenderOptions) Rendered.Result {
    // f = a/b * 10^k; use 1/f for inverse units.
    var a: i128 = unit.factor.numerator;
    var b: i128 = unit.factor.denominator;
    var k: i32 = unit.factor.exponent;
    if (unit.inverse) {
      std.mem.swap(i128, &a, &b);
      k = -k;
    }
    // p/q * 10^n = value / f
    var prod = Product.init(value);
    prod.mulRaw(b, a, -k);
    var w = prod.w;
    w.reduce();
    if (opts.exp) |exp| {
      switch (w.roundToExp(exp, opts.rounding)) {
        .ok       => {},
        .inexact  => return .inexact,
        .overflow => return .overflow,
      }
      if (!opts.force_decimals) w.stripZeros();
    } else {
      _ = w.toDecimal();
      if (!opts.force_decimals) w.stripZeros();
    }
    return .{.ok = .{.p = w.n, .q = w.d, .n = w.e, .unit = unit}};
  }

  pub fn format(
    self  : Rendered,
    writer: *std.Io.Writer,
  ) std.Io.Writer.Error!void {
    // an exponent that cannot be represented is rendered separately.
    const separate =
      self.n < std.math.minInt(i8) or self.n > std.math.maxInt(i8);
    const n: i32 = if (separate) 0 else self.n;
    const suffix = self.unit.suffix;
    if (self.q == 1) {
      try writeDecimal(writer, self.p, n);
      if (self.unit.inverse) try writer.writeAll(" / ");
      try writer.writeAll(suffix);
    } else {
      const x_zeros: usize = if (n > 0) @intCast(n) else 0;
      const y_zeros: usize = if (n < 0) @intCast(-n) else 0;
      try writeInt(writer, self.p, x_zeros);
      try writer.writeAll(if (self.unit.inverse) " // " else " / ");
      try writeInt(writer, self.q, y_zeros);
      try writer.writeAll(suffix);
    }
    if (separate) try writer.print(" * 10 ^ {}", .{self.n});
  }
};

fn writeInt(
  writer: *std.Io.Writer,
  value : i128,
  zeros : usize,
) std.Io.Writer.Error!void {
  try writer.print("{}", .{value});
  for (0..zeros) |_| try writer.writeByte('0');
}

/// writes `value * 10^n` as decimal number.
fn writeDecimal(
  writer: *std.Io.Writer,
  value : i128,
  n     : i32,
) std.Io.Writer.Error!void {
  if (n >= 0) return writeInt(writer, value, @intCast(n));
  var buffer: [40]u8 = undefined;
  const digits = std.mem.print(
    &buffer, "{}", .{@abs(value)}) catch unreachable;
  const decimals: usize = @intCast(-n);
  if (value < 0) try writer.writeByte('-');
  if (digits.len > decimals) {
    try writer.writeAll(digits[0..digits.len - decimals]);
    try writer.writeByte('.');
    try writer.writeAll(digits[digits.len - decimals..]);
  } else {
    try writer.writeAll("0.");
    for (0..decimals - digits.len) |_| try writer.writeByte('0');
    try writer.writeAll(digits);
  }
}

//----------------------------------------------------------------------------//
// wide intermediate representation                                          //
//----------------------------------------------------------------------------//

/// intermediate result with enough room to compute without overflow.
const Wide = struct {
  n: i128,
  /// always positive.
  d: i128,
  e: i32,
  inexact: bool = false,

  fn from(v: Num) Wide {
    return .{.n = v.numerator, .d = v.denominator, .e = v.exponent};
  }

  fn reduce(self: *Wide) void {
    if (self.n == 0) {
      self.d = 1;
      return;
    }
    const g = gcd(self.n, self.d);
    self.n = @divExact(self.n, g);
    self.d = @divExact(self.d, g);
  }

  /// truncates the numerator towards zero by one decimal digit.
  fn truncNumerator(self: *Wide) void {
    if (@rem(self.n, 10) != 0) self.inexact = true;
    self.n = @divTrunc(self.n, 10);
    self.e += 1;
  }

  /// removes one decimal digit from the denominator, rounding it up so that
  /// the value is truncated towards zero.
  fn truncDenominator(self: *Wide) void {
    if (@rem(self.d, 10) != 0) self.inexact = true;
    self.d = std.math.divCeil(i128, self.d, 10) catch unreachable;
    self.e -= 1;
  }

  fn stripZeros(self: *Wide) void {
    if (self.d != 1 or self.n == 0) return;
    while (@rem(self.n, 10) == 0) {
      self.n = @divExact(self.n, 10);
      self.e += 1;
    }
  }

  /// if the denominator only has the prime factors 2 and 5, converts the
  /// value to a decimal. Returns false if that is not possible or overflows.
  fn toDecimal(self: *Wide) bool {
    if (self.d == 1) return true;
    var rest = self.d;
    var twos: i32 = 0;
    var fives: i32 = 0;
    while (@rem(rest, 2) == 0) : (twos += 1) rest = @divExact(rest, 2);
    while (@rem(rest, 5) == 0) : (fives += 1) rest = @divExact(rest, 5);
    if (rest != 1) return false;
    const m = @max(twos, fives);
    // p * 10^m / q = p * 2^(m - twos) * 5^(m - fives)
    var p = self.n;
    for (0..@intCast(m - twos)) |_| {
      const r = @mulWithOverflow(p, 2);
      if (r[1] != 0) return false;
      p = r[0];
    }
    for (0..@intCast(m - fives)) |_| {
      const r = @mulWithOverflow(p, 5);
      if (r[1] != 0) return false;
      p = r[0];
    }
    self.n = p;
    self.d = 1;
    self.e -= m;
    return true;
  }

  /// rounds to denominator 1 and the given exponent.
  fn roundToExp(
    self  : *Wide,
    exp   : i32,
    policy: model.RoundingPolicy,
  ) RoundingResult {
    // value = n / d * 10^e; we want m with value ≈ m * 10^exp, i.e.
    // m ≈ N / D with N = n * 10^(e-exp) and D = d * 10^(exp-e). 256 bits are
    // used since the value may not have been narrowed.
    var num: i256 = self.n;
    var den: i256 = self.d;
    var den_overflow = false;
    if (self.e >= exp) {
      var k = self.e - exp;
      while (k > 0) : (k -= 1) {
        // the result cannot fit into an i64 since d < 2^128.
        num = mul10(num) orelse return .overflow;
      }
    } else {
      var k = exp - self.e;
      while (k > 0) : (k -= 1) {
        den = mul10(den) orelse {
          den_overflow = true;
          break;
        };
      }
    }
    // if the denominator overflows, |value| is far below 10^exp.
    var q: i256 = 0;
    var rem: i256 = num;
    if (!den_overflow) {
      const qr = divRem(@abs(num), @intCast(den));
      q   = @intCast(qr.q);
      rem = @intCast(qr.r);
      if (num < 0) {
        q   = -q;
        rem = -rem;
      }
    }
    if (rem != 0 or self.inexact) {
      // compare the remainder to half the denominator. |rem| < den < 2^255.
      var half: std.math.Order = if (den_overflow) .lt else std.math.order(
        @as(u256, @abs(rem)) << 1, @as(u256, @intCast(den)));
      // if precision has been lost before, the actual value is slightly
      // further from zero, so it is not exactly a tie.
      if (half == .eq and self.inexact) half = .gt;
      // a remainder of zero only happens if inexact; then the actual value is
      // slightly further from zero than the computed one.
      const sign: i256 =
        if (rem != 0) std.math.sign(rem) else std.math.sign(num);
      const away = switch (policy) {
        .@"error"  => return .inexact,
        .zero      => false,
        .floor     => sign < 0,
        .ceil      => sign > 0,
        .half_up   => if (rem == 0) false
          else half == .gt or (half == .eq and sign > 0),
        .half_down => if (rem == 0) false
          else half == .gt or (half == .eq and sign < 0),
        .half_even => if (rem == 0) false
          else half == .gt or (half == .eq and q & 1 != 0),
      };
      if (away) q += sign;
    }
    if (q < std.math.minInt(i64) or q > std.math.maxInt(i64)) {
      return .overflow;
    }
    self.* = .{.n = @intCast(q), .d = 1, .e = exp};
    return .ok;
  }

  /// truncates the value so that it fits into a Num. Returns null if the
  /// exponent is out of range.
  fn narrow(self: Wide) ?Result {
    var w = self;
    w.reduce();
    while (w.d > std.math.maxInt(u56)) {
      w.truncDenominator();
      w.reduce();
    }
    while (w.n > std.math.maxInt(i64) or w.n < std.math.minInt(i64)) {
      w.truncNumerator();
    }
    // move the exponent into range without losing precision, if possible.
    while (w.e > std.math.maxInt(i8)) {
      const r = @mulWithOverflow(w.n, 10);
      if (r[1] == 0 and r[0] <= std.math.maxInt(i64) and
          r[0] >= std.math.minInt(i64)) {
        w.n = r[0];
      } else if (@rem(w.d, 10) == 0) {
        w.d = @divExact(w.d, 10);
      } else return null;
      w.e -= 1;
    }
    while (w.e < std.math.minInt(i8)) {
      if (@rem(w.n, 10) == 0) {
        w.n = @divExact(w.n, 10);
      } else if (w.d * 10 <= std.math.maxInt(u56)) {
        w.d *= 10;
      } else return null;
      w.e += 1;
    }
    return .{
      .num = .{
        .numerator   = @intCast(w.n),
        .denominator = @intCast(w.d),
        .exponent    = @intCast(w.e),
      },
      .inexact = w.inexact,
    };
  }
};

/// multiplies by 10, or returns null on overflow. Avoids @mulWithOverflow,
/// which needs a library call for 256 bits (see divRem).
fn mul10(x: i256) ?i256 {
  const limit = std.math.maxInt(i256) / 10;
  if (x > limit or x < -limit) return null;
  // cannot overflow; the checked multiplication would need a library call.
  return x *% 10;
}

/// truncating division of 256-bit magnitudes. LLVM provides no library
/// implementation of 256-bit division for every target (e.g. wasm32), so it
/// is done via binary long division.
fn divRem(a: u256, b: u256) struct {q: u256, r: u256} {
  var q: u256 = 0;
  var r: u256 = 0;
  var i: usize = 256;
  while (i > 0) {
    i -= 1;
    r = (r << 1) | ((a >> @intCast(i)) & 1);
    if (r >= b) {
      r -= b;
      q |= @as(u256, 1) << @intCast(i);
    }
  }
  return .{.q = q, .r = r};
}

fn gcd(a: i128, b: i128) i128 {
  var x: u128 = @abs(a);
  var y: u128 = @abs(b);
  if (x == 0) return @intCast(y);
  if (y == 0) return @intCast(x);
  while (y != 0) {
    const t = x % y;
    x = y;
    y = t;
  }
  return @intCast(x);
}
