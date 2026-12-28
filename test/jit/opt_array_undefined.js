/*---
flags: [noStrict]
---*/
// A boxed undefined is a present element, not the dense hole sentinel.
function overwrite(a, o) { a[0] = o.v; return o.n + 0.5; }
var object = {v: 2, n: 3}, holey = new Array(1);
holey[0] = 1;
for (var i = 0; i < 5000; i++) {
    if (overwrite(holey, object) !== 3.5) throw new Error("warm result");
}
object.v = undefined;
if (overwrite(holey, object) !== 3.5 || !(0 in holey) ||
    Object.keys(holey).join() !== "0" || holey[0] !== undefined) {
    throw new Error("undefined lost the element");
}
var descriptor = Object.getOwnPropertyDescriptor(holey, "0");
if (!descriptor || !descriptor.writable || !descriptor.enumerable || !descriptor.configurable) {
    throw new Error("undefined changed the descriptor");
}
print("array undefined: OK");
