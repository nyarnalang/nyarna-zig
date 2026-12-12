//! Parses numeric literals. With `x` being a possibly signed decimal number,
//! `y` an unsigned decimal number and `s` a suffix, the forms are:
//!
//!   x s         basic form, the suffix is optional.
//!   x / y s     fraction, the suffix is optional.
//!   x // s      the suffix is the denominator, i.e. `x / (1 s)`.
//!   x // y s    the suffix is part of the denominator, i.e. `x / (y s)`.
//!
//! There may be any number of spaces between the components. Suffixes may not
//! start with a `/`, `.`, `+`, `-` or a digit.

const std = @import("std");

const model = @import("../model.zig");

const LiteralNumber = @This();

/// a decimal number: value * 10^-decimals.
pub const Decimal = struct {
  value   : i64,
  /// number of digits after the decimal point.
  decimals: i64,
};

numerator  : Decimal,
denominator: ?Decimal,
/// the value without the suffix.
num        : model.Num,
suffix     : []const u8,
/// the suffix is part of the denominator.
suffix_in_denominator: bool,
repr       : []const u8,

pub const Result = union(enum) {
  success: LiteralNumber,
  invalid, too_large,
};

/// true iff the literal is an integer without suffix.
pub fn isPlainInt(self: LiteralNumber) bool {
  return self.denominator == null and self.numerator.decimals == 0 and
    self.suffix.len == 0;
}

const Scanner = struct {
  text: []const u8,
  i   : usize = 0,

  fn skipSpace(self: *Scanner) void {
    while (self.i < self.text.len and
      (self.text[self.i] == ' ' or self.text[self.i] == '\t')) self.i += 1;
  }

  fn peek(self: *Scanner) ?u8 {
    return if (self.i < self.text.len) self.text[self.i] else null;
  }

  const DecimalResult = union(enum) {
    success: Decimal,
    invalid, too_large,
  };

  /// parses digits with an optional decimal point. If `signed`, an optional
  /// leading `+` or `-` is accepted.
  fn decimal(self: *Scanner, signed: bool) DecimalResult {
    var neg = false;
    if (signed) if (self.peek()) |c| if (c == '+' or c == '-') {
      neg = c == '-';
      self.i += 1;
    };
    var value: i64 = 0;
    var digits: usize = 0;
    var decimals: ?i64 = null;
    while (self.peek()) |c| : (self.i += 1) {
      if (c == '.') {
        // a decimal point must be preceded and followed by digits.
        if (decimals != null or digits == 0) return .invalid;
        decimals = 0;
      } else if (c >= '0' and c <= '9') {
        const m = @mulWithOverflow(value, 10);
        if (m[1] != 0) return .too_large;
        const a = @addWithOverflow(m[0], @as(i64, c - '0'));
        if (a[1] != 0) return .too_large;
        value = a[0];
        digits += 1;
        if (decimals) |*d| d.* += 1;
      } else break;
    }
    if (digits == 0) return .invalid;
    if (decimals) |d| if (d == 0) return .invalid;
    if (neg) value = -value;
    return .{.success = .{.value = value, .decimals = decimals orelse 0}};
  }

  /// the rest of the text as suffix, without trailing spaces.
  fn rest(self: *Scanner) []const u8 {
    const s = std.mem.trimEnd(u8, self.text[self.i..], " \t");
    self.i = self.text.len;
    return s;
  }
};

pub fn from(text: []const u8) Result {
  var sc = Scanner{.text = text};
  sc.skipSpace();
  const x = switch (sc.decimal(true)) {
    .success => |d| d,
    .invalid => return .invalid,
    .too_large => return .too_large,
  };
  sc.skipSpace();
  if (sc.peek() != '/') return make(text, x, null, sc.rest(), false);
  sc.i += 1;
  if (sc.peek() == '/') {
    sc.i += 1;
    sc.skipSpace();
    if (sc.peek()) |c| if (c < '0' or c > '9') {
      // x // s
      const suffix = sc.rest();
      if (suffix.len == 0) return .invalid;
      return make(text, x, null, suffix, true);
    };
    // x // y s
    const y = switch (sc.decimal(false)) {
      .success => |d| d,
      .invalid => return .invalid,
      .too_large => return .too_large,
    };
    sc.skipSpace();
    const suffix = sc.rest();
    if (suffix.len == 0) return .invalid;
    return make(text, x, y, suffix, true);
  }
  sc.skipSpace();
  // x / y s
  const y = switch (sc.decimal(false)) {
    .success => |d| d,
    .invalid => return .invalid,
    .too_large => return .too_large,
  };
  sc.skipSpace();
  return make(text, x, y, sc.rest(), false);
}

fn make(
  text       : []const u8,
  x          : Decimal,
  y          : ?Decimal,
  suffix     : []const u8,
  suffix_in_d: bool,
) Result {
  if (suffix.len > 0) switch (suffix[0]) {
    '/', '0'...'9', '.', '+', '-' => return .invalid,
    else => {},
  };
  var exp: i64 = -x.decimals;
  var den: i64 = 1;
  if (y) |d| {
    if (d.value == 0) return .invalid;
    if (d.value > std.math.maxInt(u56)) return .too_large;
    den = d.value;
    exp += d.decimals;
  }
  if (exp < std.math.minInt(i8) or exp > std.math.maxInt(i8)) {
    return .too_large;
  }
  return .{.success = .{
    .numerator   = x,
    .denominator = y,
    .num         = .{
      .numerator   = x.value,
      .denominator = @intCast(den),
      .exponent    = @intCast(exp),
    },
    .suffix                = suffix,
    .suffix_in_denominator = suffix_in_d,
    .repr                  = text,
  }};
}
