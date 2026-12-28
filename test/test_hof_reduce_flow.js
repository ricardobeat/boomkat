// The accumulator must reach the next present element even when no one
// reads the result of reduce. A hole takes the JUMP past the callback.
var seen = [];
function discarded(a, seed) {
    a.reduce((acc, x) => (seen.push(acc), acc + x), seed);
}
function used(a, seed) {
    return a.reduce((acc, x) => (seen.push(acc), acc + x), seed);
}
function check(expected) {
    if (seen.join() !== expected) throw new Error("accumulators: " + seen.join());
    seen.length = 0;
}
discarded([2, 3], 10);
check("10,12");
discarded([, 2, , 3, 5], 7);
check("7,9,12");
if (used([, 2, , 3, 5], 7) !== 17) throw new Error("reduce result");
check("7,9,12");
// A failed method guard calls the receiver's replacement method.
var replaced = [2, 3];
replaced.reduce = function (callback, seed) { return callback(seed + 1, 4); };
discarded(replaced, 10);
check("11");
// The getter throws before the second callback, outside the reducer's frame.
var marker = {}, values = [2, 3, 4], caught;
Object.defineProperty(values, "1", {get: function () { throw marker; }});
try { discarded(values, 10); } catch (e) { caught = e; }
if (caught !== marker) throw new Error("getter exception");
check("10");
