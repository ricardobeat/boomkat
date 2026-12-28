// Repeated one-element fused loops with no observable lexical environment.
// Compare with bench_generator_fusion_captured.js to expose scope setup cost.
function sumGenerators(count) {
    function* value(x) { yield x; }
    let sum = 0;
    for (let i = 0; i < count; i++) {
        for (const x of value(i)) sum += x;
    }
    return sum;
}
const count = 1000000;
const expected = count * (count - 1) / 2;
if (sumGenerators(count) !== expected) throw new Error("wrong generator sum");
