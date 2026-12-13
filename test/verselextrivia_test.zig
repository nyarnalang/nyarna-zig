const std = @import("std");
const testing = @import("testing");

test "Verse lexer trivia" {
  var resolver = try testing.TestDataResolver.init("test/data/verse-lexer-trivia.tml");
  defer resolver.deinit();
  try testing.verseLexTriviaTest(&resolver);
}
