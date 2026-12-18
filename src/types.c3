// Core engine types: the tagged value representation (TVal), the heap object
// header every collected allocation starts with (HeapHeader), portable type
// aliases, numeric constants, and fault codes.
module boomkat::types;

import boomkat::features;
import std::math;

// ============================================================================
// Portable type aliases
// ============================================================================

// 32-bit signed integer used throughout the API.
alias BkInt       = int;
// 32-bit unsigned integer.
alias BkUint      = uint;
// Platform-native size type.
alias BkSize      = usz;
alias BkIdx       = int;
// Signed so negative indices work.
alias BkSmallInt  = short;
// Compact unsigned integer.
alias BkSmallUint = ushort;
// Boolean (mirrors the built-in bool).
alias BkBool      = bool;
// IEEE 754 double precision float.
alias BkDouble    = double;
// Unicode codepoint (U+0000 .. U+10FFFF).
alias BkCodepoint = uint;

// ============================================================================
// Common constants
// ============================================================================

// Maximum safe integer representable in a double (2^53 - 1).
const long   MAX_SAFE_INT    = 9007199254740991;
// Minimum safe integer representable in a double -(2^53 - 1).
const long   MIN_SAFE_INT    = -9007199254740991;

// ============================================================================
// Fault codes (used with C3's faultdef / optional error handling)
// ============================================================================

faultdef ALLOC_ERROR;
faultdef TYPE_ERROR;
faultdef RANGE_ERROR;
faultdef SYNTAX_ERROR;
faultdef REFERENCE_ERROR;
faultdef URI_ERROR;
faultdef EVAL_ERROR;
// Internal engine error (bug or unrecoverable condition).
faultdef INTERNAL_ERROR;
// Public C API misuse.
faultdef API_ERROR;

// ============================================================================
// TVal, the tagged value representation
// ============================================================================

// Discriminator for the payload stored inside a TVal.
enum TValTag : char {
    UNDEFINED,
    NULL_VAL,
    BOOLEAN,
    // IEEE 754 double, the general ECMAScript number type.
    NUMBER,
    // 48-bit integer optimisation path.
    FASTINT,
    // Pointer to a heap-allocated HString.
    STRING,
    // Pointer to a heap-allocated HObject.
    OBJECT,
    // Pointer to a heap-allocated HBuffer.
    BUFFER,
    // Raw void* exposed to user code.
    POINTER,
    // Lightweight function pointer (no heap allocation).
    LIGHTFUNC,
    // Pointer to a heap-allocated BigInt (interned HString digit string).
    BIGINT,
    // Internal sentinel marking a deleted array_part slot, which a stored
    // undefined must not be confused with. Never a valid ECMAScript value.
    DELETED,
    // Internal reference to an EnvRecord saved in a register snapshot. Not a
    // valid ECMAScript value; escapes into public values are rejected.
    ENVREF,
    // Fill pattern for freed scanned state under SCAN_POISON. Not a valid
    // ECMAScript value and never produced by evaluation.
    POISON,
}

// 48-bit range fits the NaN-box payload.
const long FASTINT_MIN = -140737488355328L;  // -2^47
const long FASTINT_MAX =  140737488355327L;  //  2^47 - 1

// Toggle for NaN-boxing representation. When true, TVal is an 8-byte
// NaN-boxed ulong. When false, TVal is the 16-byte tagged union.
// Default is true. Pass `-D NONANBOX` to c3c to disable.
const bool USE_NANBOX = !$feat(NONANBOX);

// When true, the VM traps if a function with needs_env=false touches its own
// environment bindings, which catches bugs in the register-local optimization.
// Default is false. Pass `-D ENV_STRICT` to c3c to enable.
const bool ENV_STRICT = $feat(ENV_STRICT);

// When true, the compiler traps if the recorded member-expression operands
// (CompilerContext.member) are read while no member is recorded, or while the
// saved registers have already fallen out of the live register window. Catches
// stale-lookback bugs in the member tracking at the read site instead of via a
// miscompile far downstream.
// Default is false. Pass `-D MEMBER_STRICT` to c3c to enable.
const bool MEMBER_STRICT = $feat(MEMBER_STRICT);

// Maximum length of a formatted error-message string (160 bytes).
const int ERROR_MSG_BUF = 160;
// Maximum length of a number/date-to-string temporary buffer (32 bytes).
const int FORMAT_BUF = 32;

// ============================================================================
// NaN-boxing constants and helpers (used when USE_NANBOX = true)
// ============================================================================

const ulong NANBOX_PAYLOAD_MASK = 0x0000FFFFFFFFFFFF;  // bits 47-0

// Tag values for NaN-boxed representation. These are full 16-bit values
// stored in bits 63-48. All doubles must
// have bits 63-48 <= 0xFFF0 (achieved by NaN normalization in set_number).
//
// The tags that point into the heap or hold a collector reference are
// contiguous, STRING through ENVREF, so every "does this need a release, a
// retain or a trace" question is one range compare, and a value below STRING
// is inert.
const ulong TAG_FASTINT    = 0xFFF1;  // embed: 48-bit signed integer
const ulong TAG_UNDEFINED  = 0xFFF3;  // embed: nothing
const ulong TAG_NULL_VAL   = 0xFFF4;  // embed: nothing
const ulong TAG_BOOLEAN    = 0xFFF5;  // embed: 0 or 1
const ulong TAG_POINTER    = 0xFFF6;  // embed: void* ptr
const ulong TAG_LIGHTFUNC  = 0xFFF7;  // embed: func ptr
const ulong TAG_STRING     = 0xFFF8;  // embed: HString* ptr
const ulong TAG_OBJECT     = 0xFFF9;  // embed: HObject* ptr
const ulong TAG_BUFFER     = 0xFFFA;  // embed: buffer ptr
const ulong TAG_BIGINT     = 0xFFFB;  // embed: HBigInt* ptr (limb-vector box)
const ulong TAG_ENVREF     = 0xFFFC;  // embed: EnvRecord* ptr (internal, not a JS value)
const ulong TAG_POISON     = 0xFFFD;  // embed: nothing (SCAN_POISON fill only, never a JS value)
const ulong TAG_DELETED    = 0xFFFF;  // embed: nothing (Set/Map deletion sentinel)

// Byte pattern for blocks the collector must never see: SCAN_POISON fills freed
// scanned state with it, so a slot no writer reached is distinguishable from one
// holding a real value. The 48-bit payload is not a valid heap address.
const ulong POISON_PAYLOAD = 0x0D0D0D0D0D0D;

macro ulong nanbox_encode_tagged(ulong tag, ulong payload) {
    return (tag << 48) | (payload & NANBOX_PAYLOAD_MASK);
}

// Returns true when the value is a regular double (bits 63-48 <= 0xFFF0);
// tagged values are >= 0xFFF1.
macro bool nanbox_is_double(ulong v) {
    return (v >> 48) <= 0xFFF0;
}

macro ulong nanbox_get_tag(ulong v) {
    return v >> 48;
}

// Whether the tag lies in `lo..hi`, inclusive, as one unsigned compare.
macro bool nanbox_tag_in(ulong v, ulong lo, ulong hi) {
    return (v >> 48) - lo <= hi - lo;
}

macro ulong nanbox_get_payload(ulong v) {
    return v & NANBOX_PAYLOAD_MASK;
}

// A tagged value. Every register, property, and stack slot holds one.
struct TVal @feat(!NONANBOX) {
    // NaN-boxed: 8-byte representation.
    ulong bits;
}

struct TVal @feat(NONANBOX) {
    // Explicit tag + union: 16-byte representation.
    TValTag tag;
    union {
        bool    boolean;
        double  number;
        long    fastint;
        void*   pointer;
    }
}

// ---------------------------------------------------------------------------
// TVal: tag query
// ---------------------------------------------------------------------------

// Returns the TValTag discriminator. In the NaN-box path, this decodes
// from the NaN-box tag bits.
macro TValTag TVal.get_tag(&self) {
$if USE_NANBOX:
    if (nanbox_is_double(self.bits)) return NUMBER;
    switch (nanbox_get_tag(self.bits)) {
        case TAG_UNDEFINED:  return UNDEFINED;
        case TAG_NULL_VAL:   return NULL_VAL;
        case TAG_BOOLEAN:    return BOOLEAN;
        case TAG_FASTINT:    return FASTINT;
        case TAG_STRING:     return STRING;
        case TAG_OBJECT:     return OBJECT;
        case TAG_BUFFER:     return BUFFER;
        case TAG_POINTER:    return POINTER;
        case TAG_LIGHTFUNC:  return LIGHTFUNC;
        case TAG_BIGINT:     return BIGINT;
        case TAG_ENVREF:     return ENVREF;
        case TAG_DELETED:    return DELETED;
        default:             return UNDEFINED;
    }
$else
    return self.tag;
$endif
}

// ---------------------------------------------------------------------------
// TVal: raw bits, for hashing and constant-pool dedup
// ---------------------------------------------------------------------------

// Returns a 64-bit representation of the TVal suitable for hashing.
// In NaN-box mode this is the raw bits field. In tagged-union mode we
// pack the tag into the high byte and reinterpret the payload as ulong.
macro ulong TVal.get_raw_bits(&self) {
$if USE_NANBOX:
    return self.bits;
$else
    // Pack tag in the high byte, payload in the low 56 bits.
    // For doubles, bitcast to ulong; for pointers/fastints, reinterpret.
    TValTag t = self.tag;
    switch (t) {
        case NUMBER:
            return ((ulong)t << 56) | (ulong)(bitcast(self.number, ulong));
        case FASTINT:
            return ((ulong)t << 56) | ((ulong)(self.fastint) & 0x00FFFFFFFFFFFFFF);
        default:
            return ((ulong)t << 56) | (ulong)(self.pointer);
    }
$endif
}

// ---------------------------------------------------------------------------
// TVal: type predicates
// ---------------------------------------------------------------------------

macro bool TVal.is_undefined(&self) {
$if USE_NANBOX:
    return self.bits == (TAG_UNDEFINED << 48);
$else
    return self.tag == UNDEFINED;
$endif
}

macro bool TVal.is_null(&self) {
$if USE_NANBOX:
    return self.bits == (TAG_NULL_VAL << 48);
$else
    return self.tag == NULL_VAL;
$endif
}

macro bool TVal.is_deleted(&self) {
$if USE_NANBOX:
    return self.bits == (TAG_DELETED << 48);
$else
    return self.tag == DELETED;
$endif
}


macro bool TVal.is_boolean(&self) {
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_BOOLEAN;
$else
    return self.tag == BOOLEAN;
$endif
}

macro bool TVal.is_number(&self) {
$if USE_NANBOX:
    return nanbox_is_double(self.bits);
$else
    return self.tag == NUMBER;
$endif
}

macro bool TVal.is_fastint(&self) {
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_FASTINT;
$else
    return self.tag == FASTINT;
$endif
}

macro bool TVal.is_string(&self) {
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_STRING;
$else
    return self.tag == STRING;
$endif
}

macro bool TVal.is_object(&self) {
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_OBJECT;
$else
    return self.tag == OBJECT;
$endif
}

macro bool TVal.is_buffer(&self) {
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_BUFFER;
$else
    return self.tag == BUFFER;
$endif
}

macro bool TVal.is_bigint(&self) {
    $if !features::BIGINT: return false; $endif
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_BIGINT;
$else
    return self.tag == BIGINT;
$endif
}

macro bool TVal.is_pointer(&self) {
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_POINTER;
$else
    return self.tag == POINTER;
$endif
}

// Internal EnvRecord reference stored in a register snapshot. Not a JS value;
// only the VM's snapshot slots and the GC marker read it.
macro bool TVal.is_envref(&self) {
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_ENVREF;
$else
    return self.tag == ENVREF;
$endif
}

// True when the value must be traced or cleared during register cleanup: a
// heap value, or an internal ENVREF. Kept separate from is_heap_allocated,
// which must never see ENVREF as heap memory.
macro bool TVal.needs_gc_scan(&self) {
$if USE_NANBOX:
    return nanbox_tag_in(self.bits, TAG_STRING, TAG_ENVREF);
$else
    return self.is_heap_allocated() || self.is_envref();
$endif
}

// True for a value with no heap reference and no collector role: a number,
// fastint, undefined (not a TDZ marker, whose payload is set), null, boolean,
// pointer or lightfunc. Copying or overwriting one needs no retain, release or
// tracking.
macro bool TVal.is_inert(&self) {
$if USE_NANBOX:
    return (self.bits >> 48) < TAG_STRING;
$else
    return !self.needs_gc_scan();
$endif
}

// True when both values carry the same tag and payload. For a non-number that is
// value identity; a bit-equal NaN is still unequal to itself, so callers rule
// numbers out first. The non-NaN-boxed form can miss an identical pair whose
// unused payload bytes differ, which only costs the caller a slower path.
macro bool TVal.same_bits(&self, TVal* other) {
$if USE_NANBOX:
    return self.bits == other.bits;
$else
    return self.tag == other.tag && self.fastint == other.fastint;
$endif
}

macro bool TVal.is_lightfunc(&self) {
$if USE_NANBOX:
    return nanbox_get_tag(self.bits) == TAG_LIGHTFUNC;
$else
    return self.tag == LIGHTFUNC;
$endif
}

macro bool TVal.is_nullish(&self) {
$if USE_NANBOX:
    // UNDEFINED (0xFFF3) and NULL_VAL (0xFFF4) are consecutive tags, and both
    // carry a zero payload, so one range check covers them.
    ulong tag = self.bits >> 48;
    return tag >= TAG_UNDEFINED && tag <= TAG_NULL_VAL && (self.bits & NANBOX_PAYLOAD_MASK) == 0;
$else
    return self.tag == UNDEFINED || self.tag == NULL_VAL;
$endif
}

macro bool TVal.is_numeric(&self) {
$if USE_NANBOX:
    return (self.bits >> 48) <= TAG_FASTINT;
$else
    return self.tag == NUMBER || self.tag == FASTINT;
$endif
}

macro bool TVal.is_heap_allocated(&self) {
$if USE_NANBOX:
    return nanbox_tag_in(self.bits, TAG_STRING, TAG_BIGINT);
$else
    return self.tag == STRING || self.tag == OBJECT || self.tag == BUFFER || self.tag == BIGINT;
$endif
}

// True when the value points at a node the collector traces: an object,
// buffer or BigInt, or an internal ENVREF. A store of such a value into an
// object passes the incremental insertion barrier; strings are counted.
macro bool TVal.is_traced(&self) {
$if USE_NANBOX:
    return nanbox_tag_in(self.bits, TAG_OBJECT, TAG_ENVREF);
$else
    return self.tag == OBJECT || self.tag == BUFFER || self.tag == BIGINT || self.tag == ENVREF;
$endif
}

// True when the value holds a reference count: a string. Objects, buffers and
// BigInts are reclaimed only by the collector.
macro bool TVal.is_refcounted(&self) {
$if USE_NANBOX:
    return (self.bits >> 48) == TAG_STRING;
$else
    return self.tag == STRING;
$endif
}

macro void TVal.set_temproot(&self) {
    if (self.is_heap_allocated()) {
        HeapHeader* hdr = (HeapHeader*)self.get_heapptr();
        if (hdr != null) {
            hdr.set_temproot();
        }
    }
}

// Take a reference for this value when it is a reference-counted heap value
// (a string). Used where a slot is overwritten with a copy: the incref must
// happen before the old value is released.
fn void TVal.incref_if_heap(&self) {
    if (self.is_heap_allocated()) {
        void* ptr = self.get_heapptr();
        if (ptr != null) ((HeapHeader*)ptr).incref();
    }
}

// ---------------------------------------------------------------------------
// TVal: getters
// ---------------------------------------------------------------------------

macro bool TVal.get_boolean(&self) {
$if USE_NANBOX:
    return nanbox_get_payload(self.bits) != 0;
$else
    return self.boolean;
$endif
}

macro double TVal.get_number(&self) {
$if USE_NANBOX:
    return bitcast(self.bits, double);
$else
    return self.number;
$endif
}

macro long TVal.get_fastint(&self) {
$if USE_NANBOX:
    // Branchless sign extension from 48-bit two's complement.
    // Shift left 16 to put sign bit at bit 63, then arithmetic right shift.
    long payload = (long)nanbox_get_payload(self.bits);
    return (payload << 16) >> 16;
$else
    return self.fastint;
$endif
}

macro void* TVal.get_heapptr(&self) {
$if USE_NANBOX:
    return (void*)(uptr)nanbox_get_payload(self.bits);
$else
    return self.pointer;
$endif
}

macro double TVal.get_number_or_fastint(&self) {
$if USE_NANBOX:
    if (self.is_fastint()) {
        return (double)self.get_fastint();
    }
    return bitcast(self.bits, double);
$else
    if (self.tag == FASTINT) {
        return (double)self.fastint;
    }
    return self.number;
$endif
}

// True when both values are FASTINTs, in one branch. In the NaN-box build, each
// top-16-bit tag is XORed with TAG_FASTINT (zero only for a FASTINT) and the
// two results are ORed, with no dependency between the two tests. The
// non-NaN-box build calls is_fastint() twice.
// The quotient of two fastints when it is an integer a fastint holds, as
// `values.length / times.length` is: kept as an integer, it indexes elements
// and feeds integer arithmetic without leaving their fast paths. A zero
// dividend over a negative divisor is -0, which only a double holds.
macro bool exact_fastint_quotient(TVal* b, TVal* c, long* out) {
    if (!both_fastint(b, c)) return false;
    long x = b.get_fastint();
    long y = c.get_fastint();
    if (y == 0 || x % y != 0 || (x == 0 && y < 0)) return false;
    long q = x / y;
    if (!fits_fastint(q)) return false;
    *out = q;
    return true;
}

macro bool both_fastint(TVal* b, TVal* c) {
$if USE_NANBOX:
    return (((b.bits ^ (TAG_FASTINT << 48)) | (c.bits ^ (TAG_FASTINT << 48))) >> 48) == 0;
$else
    return b.is_fastint() && c.is_fastint();
$endif
}

// True when either value is heap-allocated, in one branch. Overwriting a
// property or array slot with a number or boolean, the common case, needs
// neither an incref nor a decref, so one test covers both sides.
macro bool either_heap_allocated(TVal* b, TVal* c) {
    return b.is_heap_allocated() || c.is_heap_allocated();
}

// ---------------------------------------------------------------------------
// TVal: mutating setters
// ---------------------------------------------------------------------------

macro void TVal.set_undefined(&self) {
$if USE_NANBOX:
    self.bits = TAG_UNDEFINED << 48;
$else
    self.tag     = UNDEFINED;
    self.pointer = null;
$endif
}

macro void TVal.set_deleted(&self) {
$if USE_NANBOX:
    self.bits = TAG_DELETED << 48;
$else
    self.tag     = DELETED;
    self.pointer = null;
$endif
}

// Write the fill pattern SCAN_POISON uses for freed scanned state. Callers loop
// it over whole TVal slots; see Heap.free_scanned.
macro void TVal.set_poison(&self) {
$if USE_NANBOX:
    self.bits = (TAG_POISON << 48) | POISON_PAYLOAD;
$else
    self.tag     = POISON;
    self.pointer = (void*)POISON_PAYLOAD;
$endif
}

macro bool TVal.is_poison(&self) {
$if USE_NANBOX:
    return self.bits == ((TAG_POISON << 48) | POISON_PAYLOAD);
$else
    return self.tag == POISON;
$endif
}

macro void TVal.set_null(&self) {
$if USE_NANBOX:
    self.bits = TAG_NULL_VAL << 48;
$else
    self.tag     = NULL_VAL;
    self.pointer = null;
$endif
}

macro void TVal.set_boolean(&self, bool val) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_BOOLEAN, val ? 1 : 0);
$else
    self.tag     = BOOLEAN;
    self.boolean = val;
$endif
}

macro void TVal.set_number(&self, double val) {
$if USE_NANBOX:
    ulong bits = bitcast(val, ulong);
    // NaN normalization: negative NaNs have bits 63-48 >= 0xFFF8, which
    // would collide with tagged values. Normalize to canonical positive NaN.
    if (bits >> 48 >= TAG_FASTINT) {
        bits = 0x7FF8000000000000;
    }
    self.bits = bits;
$else
    self.tag    = NUMBER;
    self.number = val;
$endif
}

macro void TVal.set_fastint(&self, long val) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_FASTINT, (ulong)val);
$else
    self.tag     = FASTINT;
    self.fastint = val;
$endif
}

// Whether an integer result is representable as a fastint.
macro bool fits_fastint(long val) => val >= FASTINT_MIN && val <= FASTINT_MAX;

// Store an integer result as a fastint when it fits that range, and as a double
// otherwise. Integer arithmetic opcodes such as ADD, SUB, ADDI and SUBI write
// their results through here rather than open-coding the range check.
macro void TVal.set_fastint_or_number(&self, long val) {
    if (fits_fastint(val)) {
        self.set_fastint(val);
    } else {
        self.set_number((double)val);
    }
}

// An owned string value takes a reference; the caller releases or transfers it.
macro void TVal.set_string(&self, void* ptr) {
    self.set_string_borrowed(ptr);
    if (ptr != null) { ((HeapHeader*)ptr).incref(); }
}

// A temporary argument view borrows its string from the caller or native scope.
// Persistent destinations acquire their own reference through a copy operation.
macro void TVal.set_string_borrowed(&self, void* ptr) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_STRING, (usz)ptr);
$else
    self.tag     = STRING;
    self.pointer = ptr;
$endif
}

macro void TVal.set_object(&self, void* ptr) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_OBJECT, (usz)ptr);
$else
    self.tag     = OBJECT;
    self.pointer = ptr;
$endif
}

// Store an object without taking a reference, for a slot that some other
// owner keeps alive for as long as the slot is read and that is never
// released through.
macro void TVal.set_object_borrowed(&self, void* ptr) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_OBJECT, (usz)ptr);
$else
    self.tag     = OBJECT;
    self.pointer = ptr;
$endif
}

macro void TVal.set_buffer(&self, void* ptr) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_BUFFER, (usz)ptr);
$else
    self.tag     = BUFFER;
    self.pointer = ptr;
$endif
}

macro void TVal.set_pointer(&self, void* ptr) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_POINTER, (usz)ptr);
$else
    self.tag     = POINTER;
    self.pointer = ptr;
$endif
}

// Store an internal EnvRecord reference. No refcount is touched: an ENVREF is
// a traced GC edge, not an owned pointer, so neither the setter nor the
// accessor performs header access.
macro void TVal.set_envref(&self, void* ptr) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_ENVREF, (usz)ptr);
$else
    self.tag     = ENVREF;
    self.pointer = ptr;
$endif
}

macro void TVal.set_lightfunc(&self, void* ptr) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_LIGHTFUNC, (usz)ptr);
$else
    self.tag     = LIGHTFUNC;
    self.pointer = ptr;
$endif
}

macro void TVal.set_bigint(&self, void* ptr) {
$if USE_NANBOX:
    self.bits = nanbox_encode_tagged(TAG_BIGINT, (usz)ptr);
$else
    self.tag     = BIGINT;
    self.pointer = ptr;
$endif
}

// ---------------------------------------------------------------------------
// TVal: static constructors
// ---------------------------------------------------------------------------

macro TVal make_undefined() {
$if USE_NANBOX:
    TVal tv;
    tv.bits = TAG_UNDEFINED << 48;
    return tv;
$else
    return (TVal){ .tag = UNDEFINED };
$endif
}

macro TVal make_null() {
$if USE_NANBOX:
    TVal tv;
    tv.bits = nanbox_encode_tagged(TAG_NULL_VAL, 0);
    return tv;
$else
    return (TVal){ .tag = NULL_VAL };
$endif
}

macro TVal make_boolean(bool val) {
    TVal tv;
$if USE_NANBOX:
    tv.bits = nanbox_encode_tagged(TAG_BOOLEAN, val ? 1 : 0);
$else
    tv.tag     = BOOLEAN;
    tv.boolean = val;
$endif
    return tv;
}

macro TVal make_number(double val) {
    TVal tv;
$if USE_NANBOX:
    ulong bits = bitcast(val, ulong);
    if (bits >> 48 >= TAG_FASTINT) {
        bits = 0x7FF8000000000000;
    }
    tv.bits = bits;
$else
    tv.tag    = NUMBER;
    tv.number = val;
$endif
    return tv;
}

macro TVal make_fastint(long val) {
    TVal tv;
$if USE_NANBOX:
    tv.bits = nanbox_encode_tagged(TAG_FASTINT, (ulong)val);
$else
    tv.tag     = FASTINT;
    tv.fastint = val;
$endif
    return tv;
}

macro TVal make_string(void* ptr) {
    TVal tv;
$if USE_NANBOX:
    tv.bits = nanbox_encode_tagged(TAG_STRING, (usz)ptr);
$else
    tv.tag     = STRING;
    tv.pointer = ptr;
$endif
    if (ptr != null) { ((HeapHeader*)ptr).incref(); }
    return tv;
}

macro TVal make_object(void* ptr) {
    TVal tv;
$if USE_NANBOX:
    tv.bits = nanbox_encode_tagged(TAG_OBJECT, (usz)ptr);
$else
    tv.tag     = OBJECT;
    tv.pointer = ptr;
$endif
    if (ptr != null) { ((HeapHeader*)ptr).incref(); }
    return tv;
}

macro TVal make_buffer(void* ptr) {
    TVal tv;
$if USE_NANBOX:
    tv.bits = nanbox_encode_tagged(TAG_BUFFER, (usz)ptr);
$else
    tv.tag     = BUFFER;
    tv.pointer = ptr;
$endif
    if (ptr != null) { ((HeapHeader*)ptr).incref(); }
    return tv;
}

macro TVal make_pointer(void* ptr) {
    TVal tv;
$if USE_NANBOX:
    tv.bits = nanbox_encode_tagged(TAG_POINTER, (usz)ptr);
$else
    tv.tag     = POINTER;
    tv.pointer = ptr;
$endif
    return tv;
}

macro TVal make_lightfunc(void* ptr) {
    TVal tv;
$if USE_NANBOX:
    tv.bits = nanbox_encode_tagged(TAG_LIGHTFUNC, (usz)ptr);
$else
    tv.tag     = LIGHTFUNC;
    tv.pointer = ptr;
$endif
    return tv;
}

// ============================================================================
// HeapHeader, the common header on every collected allocation
// ============================================================================

// Discriminator for the heap-allocated object families.
// Stored in a 2-bit field (see HeapFlags.htype), so at most 4 values.
enum HType : char {
    STRING,
    OBJECT,
    BUFFER,
    BIGINT,
}

// Bit-packed flags stored at the front of every heap header.
//
// Bits 0-1:  heap type (HType)
// Bit  2:    unused (traced nodes keep their mark in GcBits.mark)
// Bit  3:    temporary root during incremental GC
// Bit  4:    has a C finalizer attached
// Bit  5:    the finalizer has already run
// Bit  6:    the object is read-only
// Bits 7-31: available for subtype-specific flags (see HObject's ObjFlags
//            and HString's HStringFlags, which reinterpret this same word)
bitstruct HeapFlags : uint {
    HType htype        : 0..1;
    bool  temproot     : 3;
    bool  finalizable  : 4;
    bool  finalized    : 5;
    bool  readonly     : 6;
}

// Traced-node bookkeeping shares a word with the refcount, which only
// strings use.
bitstruct GcBits : uint {
    bool verify_live : 0; // independent liveness oracle in GC_VERIFY builds
    bool old : 1;
    bool remembered : 2;
    // A variable inline cache holds a pointer into this object's property
    // storage; see HObject.layout_moved.
    bool ic_bound : 3;
    bool compact_props : 4; // original allocation has two inline property slots
    // An inherited read depends on this ordinary object's layout/prototype.
    bool prototype_observed : 5;
    bool computed_names : 6; // has added a non-interned input string key
    bool weak_target : 7;    // a weak handle refers to this object (gc_weak.c3)
    uint shaped_props : 8..10; // original trailing capacity minus four, or zero
    // Offset of an object's inline property slots, in eight-byte words; see
    // HObject.inline_props_ptr.
    uint inline_words : 11..15;
    // Optimized code holds this object as a constant; its death moves Heap.folded_epoch.
    bool folded : 16;
    // An array with no holes below its length, so a dense `undefined` is an
    // element rather than a hole; see HObject.unpack.
    bool packed : 17;
    // A store into this object's slots, or a change to its properties, clears
    // Heap.regexp_pristine; see builtins::regexp_guard_arm.
    bool watched : 18;
    // Optimized code folds bindings of this object (jit::OptWatch): a store into its slots or a
    // change to its properties re-checks them.
    bool bindings_watched : 19;
    // An ordinary object whose properties optimized code read as constants (jit::opt_watch_holder),
    // not an environment's bindings. A store into a slot no watch covers ends that for good
    // (jit::opt_watch_store): its bindings_watched clears and its store caches fill again.
    bool constant_holder : 20;
    // The collection epoch (Heap.gc_epoch) of the cycle that last marked this
    // node; see Heap.gc_is_marked.
    char mark : 24..31;
}

// Sentinel refcount for a pinned string, where incref and decref do nothing
// (see HeapHeader.incref and Heap.decref). Pinned strings (builtin strings,
// well-known symbols, the small-integer cache) live as long as the heap, so a
// transient borrow needs no release. Test with is_string() first: other headers
// reuse this word for collector metadata.
const uint STRING_PINNED_REFCOUNT = 0x7FFF_FFFF;

// Traced nodes are registered in heap-owned vectors. Strings share this
// prefix and use separate registries.
struct HeapHeader {
    HeapFlags    flags;
    union {
        uint     refcount;  // strings
        GcBits   gc;        // every other node
    }
}

// ---------------------------------------------------------------------------
// HeapHeader: type queries
// ---------------------------------------------------------------------------

// Returns the HType stored in the flags word.
fn HType HeapHeader.get_type(&self)  { return self.flags.htype; }
fn bool  HeapHeader.is_object(&self) { return self.flags.htype == HType.OBJECT; }
fn bool  HeapHeader.is_string(&self) { return self.flags.htype == HType.STRING; }
fn bool  HeapHeader.is_buffer(&self) { return self.flags.htype == HType.BUFFER; }
fn bool  HeapHeader.is_bigint(&self) { return self.flags.htype == HType.BIGINT; }

// Take a reference to this heap object. Pinned strings keep their sentinel
// refcount, so this does nothing for them. See STRING_PINNED_REFCOUNT.
fn void HeapHeader.incref(&self) @inline {
    // Only strings are counted; see TVal.is_refcounted.
    if (!self.is_string() || self.refcount == STRING_PINNED_REFCOUNT) return;
    self.refcount++;
}

// ---------------------------------------------------------------------------
// HeapHeader: flag accessors
// ---------------------------------------------------------------------------

fn void HeapHeader.set_temproot(&self)      { self.flags.temproot = true; }
fn void HeapHeader.clear_temproot(&self)    { self.flags.temproot = false; }
fn bool HeapHeader.is_temproot(&self)       { return self.flags.temproot; }
fn void HeapHeader.set_finalizable(&self)   { self.flags.finalizable = true; }
fn void HeapHeader.clear_finalizable(&self) { self.flags.finalizable = false; }
fn void HeapHeader.set_finalized(&self)     { self.flags.finalized = true; }
// Re-arms the finalizer.
fn void HeapHeader.clear_finalized(&self)   { self.flags.finalized = false; }
fn void HeapHeader.set_readonly(&self)      { self.flags.readonly = true; }
fn void HeapHeader.clear_readonly(&self)    { self.flags.readonly = false; }

// Pin a string's refcount, so incref and decref do nothing and no sweep ever
// frees it. Strings only; see STRING_PINNED_REFCOUNT for which ones and why.
fn void HeapHeader.set_pinned(&self)        { self.refcount = STRING_PINNED_REFCOUNT; }
// Returns true when this is a string with a pinned refcount.
fn bool HeapHeader.is_pinned(&self)         { return self.refcount == STRING_PINNED_REFCOUNT && self.is_string(); }

// ---------------------------------------------------------------------------
// HeapHeader: initialization
// ---------------------------------------------------------------------------

fn void HeapHeader.init(&self, HType htype) {
    self.flags = {};
    self.flags.htype = htype;
    self.refcount = htype == HType.STRING ? 1 : 0;
}

// ECMA-262 ToInt32: https://tc39.es/ecma262/#sec-toint32
fn int toint32(double d) @inline {
    // Fast path for values that fit in int32. The range check must precede the cast:
    // (int)d is undefined for out-of-range d, and at -O2 LLVM may fold away the
    // `(double)i == d` guard.
    if (d >= -2147483648.0 && d <= 2147483647.0) {
        int i = (int)d;
        if ((double)i == d) return i;
    }
    // NaN / ±Infinity → 0
    if (math::is_nan(d) || !math::is_finite(d)) return 0;
    // Spec: posInt = sign(d) * floor(abs(d)); int32bit = posInt mod 2^32
    double abs_d = math::abs(d);
    double pos_int = math::floor(abs_d);
    if (d < 0.0) pos_int = -pos_int;
    double q = pos_int * (1.0 / 4294967296.0);
    q = math::floor(q);
    double r = pos_int - q * 4294967296.0;   // r in [0, 2^32)
    if (r >= 2147483648.0) r -= 4294967296.0;
    return (int)r;
}
