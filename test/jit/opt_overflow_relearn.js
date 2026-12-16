// A loop whose body is compiled INT32 from values that never overflow, then meets values that do:
// the first OVERFLOW exit's FB_OVF feedback rebuilds the node FLOAT64 at once (opt_relearn), rather
// than exiting the same way up to OPT_EXIT_MAX times before a reoptimization is charged. Every
// phase's result is checked by value; --jit-stats (in the harness, not here) checks the policy.
function addMul(a, b) { return (a + b) * 2; }
var total = 0;
for (var i = 0; i < 4000; i++) total += addMul(1000, 1); // stays int32: compiles INT32.
var big = 0;
for (var i = 0; i < 4000; i++) big += addMul(2147483000, 1000); // overflows int32 at once.
print(total, big);
