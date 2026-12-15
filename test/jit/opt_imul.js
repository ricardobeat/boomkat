function multiply(x, y) { return Math.imul(x, y) | 0; }
var ok = true;
for (var i = 0; i < 3000; i++) {
    if (multiply(i, -7) !== -7 * i) ok = false;
}
ok = ok && multiply(2147483647, 2) === -2 && multiply(-2147483648, -1) === -2147483648;
ok = ok && multiply(4294967297, -3) === -3 && multiply(-3.9, 2.5) === -6;
ok = ok && multiply(NaN, 1) === 0 && multiply(Infinity, 2) === 0;
var log = "";
var x = {valueOf: function () { log += "x"; return 3; }};
var y = {valueOf: function () { log += "y"; return 5; }};
ok = ok && multiply(x, y) === 15 && log === "xy";
var saved = Math.imul;
Math.imul = function () { return 42; };
ok = ok && multiply(1, 2) === 42;
Math.imul = saved;
print(ok ? "opt_imul ok" : "opt_imul FAIL");
var caught = false;
try {
    multiply({valueOf: function () { throw 17; }}, y);
} catch (e) {
    caught = e === 17;
}
if (!caught || log !== "xy") print("imul abrupt conversion FAIL");
