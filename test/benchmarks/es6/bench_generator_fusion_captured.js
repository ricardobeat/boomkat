// A captured accumulator keeps lexical environments observable. Each short
// generator invocation exposes any environment setup retained by the compiler.
function sumGenerators(count) {
    function* value(x) { yield x; }
    let sum = 0;
    const read = () => sum;
    for (let i = 0; i < count; i++) {
        for (const x of value(i)) sum += x;
    }
    return read();
}
const count = 1000000;
const expected = count * (count - 1) / 2;
if (sumGenerators(count) !== expected) throw new Error("wrong generator sum");
