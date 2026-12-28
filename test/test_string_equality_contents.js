// Strict and loose (in)equality between strings that are not interned is decided
// by content, in value position and in fused compare-and-branch position.
var failures = 0;
function check(name, got, want) {
  if (got !== want) { failures++; print("FAIL " + name + ": " + got + " != " + want); }
}

function same(a, b, want, name) {
  check(name + " ===", a === b, want);
  check(name + " !==", a !== b, !want);
  check(name + " ==", a == b, want);
  check(name + " !=", a != b, !want);
  var r;
  if (a === b) r = true; else r = false;
  check(name + " if ===", r, want);
  if (a !== b) r = true; else r = false;
  check(name + " if !==", r, !want);
  if (a == b) r = true; else r = false;
  check(name + " if ==", r, want);
  if (a != b) r = true; else r = false;
  check(name + " if !=", r, !want);
  check(name + " switch", (function () { switch (a) { case b: return true; default: return false; } })(), want);
}

function build(s) { var out = ""; for (var i = 0; i < s.length; i++) out += s.charAt(i); return out; }

var long = "abcdefgh".repeat(100);
var wide = "\u0100bcdefgh".repeat(20);
var cases = [
  [build("hello world"), "hello world", true, "built/literal"],
  [build(long), build(long), true, "built/built"],
  [build(long), long.slice(0, -1) + "x", false, "last unit differs"],
  [build(long), long + "a", false, "length differs"],
  [build(wide), wide, true, "wide"],
  [build(wide), wide.slice(0, -1) + "\u0101", false, "wide differs"],
  [("\u0100" + long).slice(1), long, true, "narrow slice of wide"],
  [("x" + long).substring(1), long, true, "substring"],
  [build(long), "", false, "empty"],
  [build("123"), "123", true, "index-like"],
];
for (var k = 0; k < 3; k++) {
  for (var i = 0; i < cases.length; i++) {
    var c = cases[i];
    same(c[0], c[1], c[2], c[3]);
    same(c[1], c[0], c[2], c[3] + " swapped");
  }
}

// Backward branches, and a result register that holds the last reference to a
// heap value.
var a = build(long), b = build(long), n = 0, r;
do { n++; r = [n]; r = a === b; } while (a === b && n < 50000);
check("do-while ===", n, 50000);
check("overwritten result", r, true);
n = 0;
var d = build(long) + "!";
do { n++; } while (a !== d && n < 50000);
check("do-while !==", n, 50000);

var sym = Symbol(long);
check("symbol/string", sym === build(long), false);
check("symbol/symbol", Symbol(long) === Symbol(long), false);
check("symbol/self", sym === sym, true);
check("string/number loose", build("12") == 12, true);
check("string/number strict", build("12") === 12, false);

print(failures === 0 ? "PASS" : "FAILURES: " + failures);
