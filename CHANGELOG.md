# Changelog

Notable changes to Boomkat. Each heading shows the release date and the number
of commits since the previous release. Newest first.

## [Unreleased]

- Smaller inline caches (up to a third less memory, power-of-two entries);
  peak RSS: pdfjs -20%, code-load -15%, mandreel -13%
- Non-interned string `===`/`==` stays in threaded dispatch
- Renamed no-NaN-boxing build to `out/boomkat_nonanbox`

## [0.3.4] - 2026-12-28 · 6 commits

- Calls and returns dispatch without a stack frame: the threaded call gate
  charges the interrupt budget inline and leaves the poll to the switch, the
  way the backward-branch gate already did
- `++` and `--` on a double, and on an integer leaving the fastint range, stay
  in threaded dispatch instead of falling back to the switch

## [0.3.3] - 2026-12-28 · 4 commits

- Fixed a compiler crash when allocating a class binding runs out of memory;
  compilation now reports the allocation error without changing an outer binding

## [0.3.2] - 2026-12-28 · 206 commits

- `BK_CONTEXT_HOST_GLOBAL` and `bk_set_global_class` let a context define its
  global object's class, and that class's parents, in its own realm
- Joint collection with an embedder's tracing collector (`bk_gc_joint_begin`,
  `bk_gc_joint_drain`, `bk_gc_joint_end`, `bk_gc_in_joint_cycle`), so cycles
  between host objects and their wrappers are collected
- `bk_to_string` and `bk_to_number` report exceptions thrown by user
  `toString`, `valueOf` and `Symbol.toPrimitive` instead of returning a bad
  string handle or NaN
- TypeScript 7 is now the baseline for support
- TypeScript namespaces, enums, constructor parameter properties and
  angle-bracket type assertions compile to runtime objects
- TypeScript sources are always compiled as strict code, matching TypeScript 7.
- `Intl.DisplayNames` names languages, regions, scripts, currencies, calendars and
  date-time fields in the full profile's 33 locales.
- `Intl.DateTimeFormat` and the other formatters resolve CLDR region variants
  such as `de-DE` to the requested locale instead of a fallback
- `Intl.DateTimeFormat` formats non-Gregorian calendar eras and field order
  from CLDR in English
- `Intl.RelativeTimeFormat` handles patterns without a number and adds Hebrew,
  Czech and Welsh
- Failed module loads are now retried
- `Array.prototype.toSorted` now shares `.sort` merge sort code path
- Added 32-bit RISCV builds and ESP32 example
- Improved embedding API for managing promises
- Function bodies in classic scripts and `eval` code are compiled on first
  call; a body that cannot be compiled then throws a `SyntaxError`
- Faster lexer: no per-token line and column tracking, quicker integer
  literals and line-start scanning
- Compile time is linear in the number of locals, captures, constants,
  private names and array-pattern elements in a function
- Fixed `+` and `<` on two objects reading a freed string: `[1, 2] + [3, 4]`
  gave `"3,43,4"`
- Fixed `-`, `*`, `/`, `%`, `**`, `++` and `--` throwing on objects that convert
  to a BigInt
- Fixed `++` and `--` overwriting a variable with NaN, or crashing, when its
  conversion throws
- Fixed `for-of`, array destructuring and `using` over a non-array iterable in
  a function with more than 255 constants
- Fixed a use-after-free of private names kept for a later `eval`

## [0.3.0] - 2026-10-30 · 259 commits

- Strings stored as Latin-1 or UTF-16; faster JSON on non-ASCII text.
- C API: breaking cleanup of runtime/context options, handles and callbacks.
- C API: host classes, proxies, weak handles, promises, modules, buffers, GC control.
- C++ `bk::` header-only API with a CMake package.
- Bindings gain compiled scripts and module loaders.
- Multi-agent `Atomics` and `SharedArrayBuffer`; `built-ins/Atomics` 389/389.
- Wider threaded dispatch and megamorphic property read caches.
- GC: heap grows to 3x live set, generation-ordered sweeps, capped slices.
- Compiler: whole-function liveness for move elimination and fusion.
- Smaller TINY runner; macOS executables are dead-stripped.
- `THIRD_PARTY` notices ship with releases.

## [0.2.0] - 2026-10-21 · 111 commits

- Intl and Temporal are explicit build profiles: default, slim and tiny builds
  omit them, `boomkat-full-icu` bundles the data.
- Calendar engine for every CLDR calendar Temporal requires; Temporal and
  `Intl.DateTimeFormat` resolve fields through the calendar.
- Intl: `Collator` with all ICU tailorings, `Locale`, `Segmenter`, `ListFormat`,
  `RelativeTimeFormat`, `DisplayNames`, `DurationFormat`, non-English
  `NumberFormat`/`PluralRules`/`DateTimeFormat` locale rows, compact time zone
  data.
- Shared-runtime realms (`bk_new_context(runtime)`) and redesigned embedding APIs.
- Explicit resource management: `using`, `await using`, disposal stacks,
  `SuppressedError`. Added `Promise.allKeyed` and `Promise.allSettledKeyed`.
- Bytecode: branch, `TRY` and constant-index operands are no longer limited to
  16 bits.
- Collector sources moved to `src/gc`; test262 runs every test in both sloppy
  and strict mode.

## [0.1.0] - 2026-10-20 · 150 commits

- Parser and code generator moved to a flat AST, with early errors resolved over it.
- Compile-time engine providers and portable module bytecode.
- Tiny and slim build profiles with feature flags for trimming builtins.
- Host hooks for promise rejection tracking and watchdog interrupts; C3 binding
  with a pluggable module reader.
- TypeScript type stripping and JSX lowering.
- Release binaries for macOS x64 and Windows.

## [0.0.1] - 2026-10-06 · 3232 commits

First release. Began on 2026-05-22 as a C3 port of Duktape.

- Register-based bytecode VM with threaded dispatch, compiler, and RegExp engine.
- Mark-and-sweep garbage collector, later incremental and generational with
  write barriers and allocation-paced slices.
- Delta shapes for objects with inline caches.
- ES2015+ core: classes, generators, async functions, Proxy, typed arrays,
  BigInt, Symbol, Temporal.
- ES modules, dynamic `import()` and import attributes; the CLI evaluates
  modules by default and runs classic scripts with `--script`.
- Sloppy and strict execution modes; C embedding API.
