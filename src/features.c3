// Compile-time capabilities shared by the builtin registry and value boundaries.
module boomkat::features;

// Every feature a @feat or $feat checks. A target enables one through
// project.json "features" or a -D flag.
$featdef BYTECODE_GENERATOR;
$featdef BYTECODE_ONLY;
$featdef CONSOLE;
$featdef CORE_BUILTINS_ONLY;
$featdef ENV_STRICT;
$featdef FRONTEND_STATS;
$featdef GC_PROFILE;
$featdef GC_STRESS;
$featdef GC_VERIFY;
$featdef HEAP_VERIFY;
$featdef INTL;
$featdef INTL_COLLATOR;
$featdef INTL_FULL;
$featdef MEMBER_STRICT;
$featdef NONANBOX;
$featdef NO_ASYNC_GENERATORS;
$featdef NO_BIGINT;
$featdef NO_BUFFERS;
$featdef NO_COLLECTIONS;
$featdef NO_INSPECT;
$featdef NO_INTL_DATE;
$featdef NO_INTL_NAMES;
$featdef NO_ITERATOR_HELPERS;
$featdef NO_JSX;
$featdef NO_MODULE_LOADING;
$featdef NO_NORMALIZE;
$featdef NO_PROXY;
$featdef NO_REGEXP;
$featdef NO_SHARED_MEMORY;
$featdef NO_TYPESCRIPT;
$featdef NO_WEAKREF;
$featdef OP_PROFILE;
$featdef POOL_BYPASS;
$featdef PRINT;
$featdef RELEX_STATS;
$featdef SCAN_POISON;
$featdef SLJIT;
$featdef SLJIT_EXTRA_FUNCTION_SCRATCH;
$featdef SLJIT_NO_EXTRA_FUNCTION_SCRATCH;
$featdef SMALL_VM;
$featdef STRICT_ONLY;
$featdef TEMPORAL;
$featdef TEST262_HELPERS;
$featdef THREADED_DISPATCH;
$featdef TRACE_VM;

const bool ITERATOR_HELPERS = !$feat(NO_ITERATOR_HELPERS);
const bool BIGINT = !$feat(NO_BIGINT);
const bool WEAKREF = !$feat(NO_WEAKREF);
const bool SHARED_MEMORY = !$feat(NO_SHARED_MEMORY);
const bool TYPESCRIPT = !$feat(NO_TYPESCRIPT);
const bool JSX = !$feat(NO_JSX);
const bool MODULE_LOADING = !$feat(NO_MODULE_LOADING);
const bool ASYNC_GENERATORS = !$feat(NO_ASYNC_GENERATORS);
const bool SOURCE_COMPILER = !$feat(BYTECODE_ONLY);
// The test262 host globals ($262, __evalScript, __detachArrayBuffer) are a
// runtime opt-in, but only a source-evaluating profile or the harness can turn
// them on. Bytecode-only runners never do, so they leave the host, its agent
// threads and its source-evaluating globals out of the link.
const bool TEST262_HOST = SOURCE_COMPILER || $feat(TEST262_HELPERS);
const bool PORTABLE_BYTECODE = $feat(BYTECODE_GENERATOR);
const bool REGEXP = !$feat(NO_REGEXP);
const bool COLLECTIONS = !$feat(NO_COLLECTIONS);
const bool BUFFERS = !$feat(NO_BUFFERS);
const bool PROXY = !$feat(NO_PROXY);
const bool NORMALIZE = !$feat(NO_NORMALIZE);
const bool STRICT_ONLY = $feat(STRICT_ONLY);
const bool EXTENDED_BUILTINS = !$feat(CORE_BUILTINS_ONLY);
const bool ALL_OPTIONAL = EXTENDED_BUILTINS && ITERATOR_HELPERS && BIGINT && WEAKREF && SHARED_MEMORY && MODULE_LOADING && ASYNC_GENERATORS && REGEXP && COLLECTIONS && BUFFERS && PROXY && NORMALIZE;

macro validate_dependencies() {
    $assert SOURCE_COMPILER || !MODULE_LOADING : "BYTECODE_ONLY requires NO_MODULE_LOADING";
    $assert BIGINT || !$feat(TEMPORAL) : "TEMPORAL requires BigInt";
}
