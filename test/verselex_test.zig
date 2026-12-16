const std = @import("std");
const testing = @import("testing");

test "Verse lexer basic" {
  var resolver = try testing.TestDataResolver.init("test/data/verse-lexer-basic.tml");
  defer resolver.deinit();
  try testing.verseLexTest(&resolver);
}
test "Verse lexer numbers" {
  var resolver = try testing.TestDataResolver.init("test/data/verse-lexer-numbers.tml");
  defer resolver.deinit();
  try testing.verseLexTest(&resolver);
}
test "Verse lexer boolean operators" {
  var resolver = try testing.TestDataResolver.init("test/data/verse-lexer-boolean-operators.tml");
  defer resolver.deinit();
  try testing.verseLexTest(&resolver);
}
test "Verse lexer strings" {
  var resolver = try testing.TestDataResolver.init("test/data/verse-lexer-strings.tml");
  defer resolver.deinit();
  try testing.verseLexTest(&resolver);
}
test "Verse lexer newlines" {
  var resolver = try testing.TestDataResolver.init("test/data/verse-lexer-newlines.tml");
  defer resolver.deinit();
  try testing.verseLexTest(&resolver);
}
test "Verse lexer operators" {
  var resolver = try testing.TestDataResolver.init("test/data/verse-lexer-operators.tml");
  defer resolver.deinit();
  try testing.verseLexTest(&resolver);
}
