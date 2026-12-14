# Profiling PostgreSQL itself

The renderer is SQL, but the machine executing it is PostgreSQL's expression,
tuple, join, aggregate, and temporary-relation machinery.  This profile asks a
different question from the other notes: after the SQL has been shaped well,
is there useful work left to remove in PostgreSQL core?

## Method

The profiled workload was the current default scene at commit `bfa0db2`:

- PostgreSQL 17.10, built natively on arm64 macOS with Apple Clang;
- `-O2 -g -fno-omit-frame-pointer`, assertions off, JIT off;
- `work_mem = 512MB`, `shared_buffers = 512MB`;
- 1,118 triangles and one 2x2-sampled softbox;
- `render(240, 160, 1, 4, 1.35, 0.01, p_refine => NULL)`;
- one 48x32 warm-up in the same backend;
- 1 ms samples from `/usr/bin/sample`, attached to that backend only.

The laptop stayed in one power mode.  It was on battery and in Low Power Mode,
so the absolute times are not portable; all decisions below use interleaved
stock/patched runs.

## The first profile found renderer work, not a core problem

The first instrumented render took 14.313 seconds.  The surprising branch was
the explicit `ANALYZE` after each scratch-table build: 1,789 of 11,577 renderer
samples, or 15.4%.

At the default statistics target of 100, PostgreSQL samples up to 30,000 rows
per analyzable column.  The scratch tables include `vec3`, `hit`, and other
composite payloads, so `ANALYZE` was sorting nested records that no useful plan
predicate reads.  The generic `record_cmp` path alone took 1,238 samples.

Two renderer changes came directly from that profile:

1. `render()` now has a function-local `default_statistics_target = 10`.
   Interleaved full renders improved by 13-14%, while target 1 was no faster.
   `ANALYZE` fell from 1,789 to 207 samples in the follow-up profile.
2. `light_rad()` now binds the light contribution to a local before multiplying
   by shadow transmission.  That removes the last non-inlined `v3_mul`, which
   had invoked a complete SQL executor 189,846 times and occupied 294 samples.

The clean follow-up render produced the same rows and image hash.  Its discovery
run took 10.886 seconds instead of 13.314, and `pg_stat_statements` was unloaded
for the final profile.  The two removed branches account for essentially the
entire reduction in sampled CPU.

## The useful core hotspot: physical tuple deformation

After those fixes, the largest contained core cost was
`slot_deform_heap_tuple()` in `src/backend/executor/execTuples.c`.

| clean PG17 path | samples | renderer CPU |
|---|---:|---:|
| `tts_minimal_getsomeattrs` | 496 | 5.11% |
| all physical deformation wrappers | 594 | 6.12% |

Hash joins store rows as minimal tuples.  Many renderer rows are fixed-width
and null-free, and their attribute offsets are already cached after the first
tuple.  The stock deformation loop nevertheless repeats null, alignment,
length, and cache decisions for every requested attribute of every tuple.

The prototype adds a guarded path when:

- the tuple has no null bitmap;
- deformation has not crossed a variable-width or null attribute;
- the requested final attribute has a cached offset and fixed positive length.

It then fetches each attribute directly from its cached offset.  Null-bearing,
variable-width, cold-cache, and incremental slow-path cases retain the existing
loop.  The exact PG17.10 patch is in
[`postgresql-17-slot-deform.patch`](postgresql-17-slot-deform.patch).

## Result

Three interleaved runs of each binary, each with its own warm-up:

| | run 1 | run 2 | run 3 | mean |
|---|---:|---:|---:|---:|
| stock PG 17.10 | 10.773 s | 10.862 s | 10.796 s | 10.811 s |
| patched PG 17.10 | 10.573 s | 10.643 s | 10.608 s | 10.608 s |

That is **202.7 ms, 1.875%, or 1.019x** end to end.  All three patched runs
were faster than all three stock runs and every frame had the same hash.

The patched profile localises the gain to the intended path:

| path | stock | patched | change |
|---|---:|---:|---:|
| minimal-tuple deformation | 5.11% | 3.50% | -31.5% |
| all physical deformation | 6.12% | 4.16% | -32.0% |

The 1.96 percentage-point stack reduction is nearly the 1.88% wall-time gain.
Hash-build ownership fell most, as expected.

Validation completed:

- all 225 PostgreSQL core regression tests passed;
- the project suite was identical under stock and patched PostgreSQL;
- 199 project checks passed under both native binaries;
- the same three exact image hashes differed from their Docker/Linux goldens
  under both binaries, because native scene construction uses platform libm;
- the benchmark frame hash was identical in every A/B run.

This is a credible prototype, not yet an upstream-ready patch.  It still needs
assertion and sanitizer builds, fixed-width deformation microbenchmarks, null
and varlena negative controls, x86-64/GCC coverage, `check-world`, and broader
workloads to rule out instruction-cache or branch regressions.  The inlined
function grows each physical slot wrapper, and the fast path's `memset` itself
was visible in about 0.5% of samples.

## Other core candidates

### A direct path for simple SQL transition functions

`nearest(cand)` calls its SQL transition function `cand_min` through fmgr and a
nested executor for every candidate.  It remains 310 samples, or 3.19% of the
clean profile.  A core facility that compiles a read-only, FROM-less, one-SELECT
SQL function to a cached `ExprState` could remove most of that cost and would
apply beyond aggregates.

The implementation is much larger than its renderer benefit: snapshots,
polymorphic and composite results, invalidation, recursion, security-definer
state, and pass-by-reference lifetime all need handling.  At project level,
`min(ARRAY[t, tri_id::float8])` is a much cheaper experiment because it uses a
built-in C transition function.

### Read-only parallel scans of temporary relations

Temporary relations make one render single-backend.  The existing unlogged
table proxy measured 5-9% potential from workers, but supporting this in core
is not a planner-flag change: workers need a coherent read-only view of the
leader's local buffers, including unflushed current-transaction rows and safe
handling of hint bits.  This is the largest plausible gain and the largest
project.

### Expression specialization

`ExecInterpExpr` owns much of the profile because all successfully inlined ray
math executes there.  It already uses computed-goto dispatch, so its inclusive
share is not removable overhead.  Arity-specialized strict-call opcodes or
built-in `float8` opcodes might save 1-3%, but need a prototype; raw hardware
arithmetic cannot replace PostgreSQL's overflow, underflow, NaN, and division
checks.

### Not worth pursuing first

- Local-buffer and physical temp I/O together were only about 1.5% of samples.
- The executor did not spill (`temp_blks_read = temp_blks_written = 0`).
- CTAS already uses bulk insertion; its destination receiver was about 1.5%.
- Index creation, DROP/catalog work, and planning were small.
- Raising the SQL inlining threshold risks duplicating expensive expressions,
  a failure this renderer has already measured repeatedly.

## Priority

The practical order is:

1. keep the renderer's statistics-target and `light_rad` fixes;
2. broaden and harden the fixed-width tuple-deformation patch;
3. test a built-in aggregate spelling for nearest-hit selection;
4. consider parallel temp reads only if single-frame latency justifies a much
   larger PostgreSQL project.
