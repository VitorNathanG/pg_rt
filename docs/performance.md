# Performance

Timings in this repository were measured back-to-back on one machine inside Docker on Linux. Absolute times vary with CPU, memory and power profile; the same binary has measured 1.9x faster after a power-profile change. Ratios measured in the same session are the portable part.

`render(..., p_verbose => true)` prints per-phase row counts and elapsed times. Use it to see where a specific scene spends time before tuning.

## Inlining rules

Most performance decisions in the SQL code follow from how PostgreSQL inlines SQL functions.

PostgreSQL inlines a SQL function when its body is a single `SELECT` with no `FROM` clause. Inlining substitutes the body into the caller's expression tree, removing the function call. A function that does not inline costs a full executor run.

Two consequences shape the code:

- **Textual substitution repeats work.** An inlined function that names a parameter `n` times evaluates its argument `n` times. A `LATERAL ... OFFSET 0` or a `MATERIALIZED` CTE evaluates an expression once and exposes it as a column or variable. A real column is needed when the planner can pull a single-row expression into a join filter and evaluate it at every reference.
- **Expensive arguments disable inlining.** `inline_function` refuses when a parameter named more than once receives an expression costing more than `10 * cpu_operator_cost`. The function then runs as a real call with no visible change in `EXPLAIN` shape. The engine uses two escapes: bind the argument to a PL/pgSQL local so it arrives as a cheap `Param`, or write the function in component form so each scalar parameter has its own budget.

`v3_unit` names its argument many times, so vector operators and leaf math are often written component-wise or take scalar arguments. `tri_hit` and `box_hit` are FROM-less SQL over flat `float8` columns. A composite field access such as `(v).x` is a `FieldSelect` over an embedded tuple, while a plain `float8` column is a direct read; measured on candidate pairs, the flat slab test cost 106 ns against 387 ns for the composite form, and the flat triangle test 290 ns against 1601 ns. `tri`, `bvh_node`, `mesh_box` and ray tables carry generated flat mirrors of stored vectors for this reason.

`OFFSET 0` stops subquery pull-up but does not stop a node being pushed below a join and re-executed per row. `WITH ... AS MATERIALIZED` fixes evaluation count. The per-mesh transform in the intersection join uses a materialized CTE; as a fenced `LATERAL` inside the join it was evaluated once per `(ray, mesh, leaf)` instead of once per `(ray, mesh)`, taking a 160x120 frame from 9.1 s to 18.0 s. A temporary table per bounce fixed the count too but added catalog and analyze overhead, giving 10.9 s.

`adler32` uses `WITH d AS MATERIALIZED (SELECT detoast(b))` for the same reason: without materialising, the planner substitutes the detoast into every row reference.

### Other planner rules

- **CTAS versus INSERT.** PostgreSQL does not parallelize statements that write, except `CREATE TABLE AS`. With temporary scratch tables, queries reading those tables are not parallel anyway, so the renderer is single-threaded by design. The ray tables still use CTAS because it is shorter.
- **`PARALLEL SAFE` is not implicit.** A single function without the marking disables parallel execution for the whole query. Functions intended for parallel queries are marked explicitly.
- **JIT is off.** The default JIT thresholds add about 5% to a render; threshold zero made it 68x slower, and after the inlining work the default thresholds made it about 3x slower because the inlined kernels became large enough to trigger JIT compilation. The cost is a roughly constant 4.5-5 s per render regardless of resolution, with no crossover where it pays back.
- **`auto_explain` finds inlining failures.** `LOAD 'auto_explain'`, `log_nested_statements = on` and `log_min_duration = 0` log every nested SQL function execution. A function body appearing as its own statement did not inline. Aggregate transition functions such as `cand_min` under `nearest` and vector sum transitions cannot inline and form a floor.

## Render costs

The default scene has 1118 triangles. Reference times from the Docker laptop:

| frame | settings | time |
|---|---|---|
| 240x160 | 2x2 samples, depth 5 | about 15 s |
| 480x320 | 2x2 samples, depth 5 | 144 s |
| 600x400 | 2x2 samples, depth 5 | 243 s |
| 1920x1080 | 1 sample, depth 5 | 262.8 s |

Per-phase costs at 240x160, one sample, depth 4: bounces account for roughly 2 s, shadow rays 0.5 s, direct lighting 0.2 s, shading and tone mapping 0.4 s, with child-ray spawning between timers. Shadow cost scales with light count; shading stays nearly constant because surface work is computed once per hit.

The shadow pass scales linearly with the number of lights each hit can reach and with `samples^2` for area lights. A scene with one light fires one shadow ray per reachable hit; a softbox with `samples = n` fires `n * n` per reachable hit. Measured on an eight-unit softbox at 320x200, shadow rays rose from 80,146 at `samples = 1` to 1,282,768 at `samples = 4` and 5,131,251 at `samples = 8`, with shadow time from 1.0 s to 15.1 s and 61.9 s. Sampling costs 12-19% more per shadow ray than an equivalent grid of point lights because of the hash and stratified arithmetic. Scenes with no area light skip that arithmetic; the machinery cost about 2% of a frame.

`render()` keeps every hit at every depth in `rt_hit` so shading runs once over all hits. At 1920x1080, one sample, depth 5, `rt_hit` held 8,649,154 rows and about 1.36 GB after flattening, down from about 2.42 GB with nested composite records. Peak `rt_ray` and `rt_new` were about 0.55 GB each, `rt_rad` 0.46 GB, `rt_sray` 0.30 GB and `img` 0.10 GB. `rt_hit` dominates because it accumulates across bounces while other scratch tables hold one bounce. At 2x2 samples a full HD frame's intermediates quadruple.

Flat `float8` columns in `rt_hit` reduce row size from 279.5 bytes to 157.5 bytes at 240x160, 2x2 samples, depth 5 (190 MB to 107 MB). Narrow columns are grouped before wide columns to avoid alignment padding. Rebuilding hit records per row costs about 8% of the shading phase and 1.8% of the frame, which is accepted to raise the memory ceiling. Floating-point output stays bit-identical; `v3_scale` multiplies by a reciprocal so shadow directions use the same rounding.

## Adaptive sampling

Adaptive sampling costs one coarse ray per pixel plus a second pass over selected pixels. The selected set is biased toward edges and glass, where ray trees branch most. At 400x260, threshold 16, pass 1 fired 104,000 primary rays and produced 473,898 hits in 9.1 s; pass 2 fired 99,768 primary rays and produced 896,667 hits in 19.4 s. Pass 2 did 1.9x the work with 4% fewer primary rays.

On the default scene at 400x260:

| render | time | pixels differing from true 2x2 | worst channel |
|---|---|---|---|
| uniform 2x2 | 46.1 s | 0 | 0 |
| uniform 1x | 11.7 s | 19,996 (19.2%) | 206 |
| adaptive threshold 8 | 38.3 s | 4,591 (4.4%) | 59 |
| adaptive threshold 16 | 35.6 s | 6,671 (6.4%) | 59 |
| adaptive threshold 32 | 33.0 s | 9,185 (8.8%) | 60 |

Threshold 16 saves 23% at 400x260. At 800x520 the same scene and threshold take 151.5 s against 250.2 s for uniform 2x2, saving 39%. The refined pixel fraction falls with resolution because edges scale with width while pixels scale with area. It is about `width^-0.56` over 200x130 to 1200x780.

A rough cost model is:

```text
adaptive / uniform = 0.26 + k * refined_fraction
```

`k` is the cost of a refined pixel relative to its share of a uniform frame. It measured 2.13-2.19 on the default scene. On the torus scene at 1920x1080, pass 1 traced 2,073,600 pixels in 279 s; pass 2 traced 217,694 pixels (10.5%) and took 455 s, firing 42% of pass 1's primary rays but producing more total hits than pass 1. There `k` was about 4.7 and the total frame cost was 76% of a uniform 2x2 render, a 24% saving. Fit `k` on the actual scene at a small resolution before estimating large-frame savings.

Adaptive sampling is aimed at resolutions where uniform antialiasing is expensive. At full HD the difference is between a render started interactively and one scheduled.

## Parallelism and frame queues

Render scratch tables are `TEMP`, which makes them private to a session and lets multiple sessions render concurrently. The cost is that PostgreSQL will not parallelize a query reading a temporary table, so one render is single-threaded. Measured on the default scene at 160x120, 2x2 samples, depth 4, four workers took 7.90 s, zero workers 8.71 s and temporary tables 8.57 s; at 320x240, 2x2 samples, depth 5, the values were 30.4 s, 33.0 s and 32.8 s. The loss is about 9%, because writes are never parallel and only CTAS ray builds could previously get a Gather.

Running frames concurrently recovers far more than 9%. On the same scene at 160x120, rendering 1, 2, 4 and 8 frames with that many sessions took 8.76 s, 9.38 s, 11.68 s and 17.33 s in wall clock, speedups of 1.87x, 3.00x and 4.04x relative to one session. End-to-end on the 24-frame orbit at 320x200, serial rendering took 144 s, two sessions 80 s, four 50 s and eight 37 s (3.9x), with byte-identical frames. The curve flattened between four and eight because the test machine had ten cores.

A per-backend schema on `search_path` would keep unlogged tables and intra-render workers, but requires garbage collection for abandoned schemas. `DROP SCHEMA` holds an exclusive lock until transaction end, and a render is one transaction, so concurrent sweepers can serialize for a full render. The scheme needs an elected sweeper, a lock timeout and cleanup of leaked schemas to recover about 9%, so the engine uses temporary tables instead.

There is no mesh instancing: `tri.mesh_id` owns geometry directly, so N copies of a mesh store N copies of its triangles. Duplicating the default scene's 1104-triangle ball seven times increased `tri` rows from 1118 to 8846, disk from 1240 kB to 9864 kB, `scene_reindex()` from 30 ms to 148 ms, and a 160x120 depth-3 render from 3496 ms to 4263 ms (22%). The render cost is eight mesh boxes and eight BVH traversals, which instancing would not remove; instancing would reduce storage and reindex time for large repeated scenes.

## Area-light sampling

Shadow quality should be bought with `samples`, not `aa`. At 16 shadow rays per pixel on the default scene:

| configuration | median roughness | frame |
|---|---|---|
| 16 point lights in a grid | 1 | 22.1 s |
| area, samples 4, aa 1 | 4 | 24.8 s |
| area, samples 2, aa 2 | 6 | 39.6 s |
| area, samples 1, aa 4 | 10 | 98.6 s |

The three area configurations average sixteen points on the emitter per pixel. Within a hit, samples are stratified over the grid; across `aa` sub-samples they are independent because a hit does not carry its sub-sample index. Increasing `aa` also multiplies transport rays. Stratifying across `aa` would require carrying a sub-sample index on every ray at every depth; `samples` is both cheaper and better.

## Codec costs

On the default scene at 480x320, PNG encoding took about 1.5 s against roughly 150 s to trace. Stored DEFLATE blocks were 461,223 bytes; filtered and compressed output was 81,748 bytes (5.64x). At 1920x1080, stored blocks were 6,222,418 bytes and compressed output 428,773 bytes (14.5x), with encoding about 14 s against 193 s to trace. About 4 s of the full-HD encode is the level-1 filter probe that selects between None and Sub. Because PNG bytes live in a `bytea` column, TOAST also compressed stored-block PNGs; on disk the full-HD change was 957,543 bytes to 428,773 bytes (2.23x), while the file sent out of the database shrank 14.5x.

PNG compression levels on filtered 480x320 scanlines: level 1 produced 96,527 bytes in 0.24 s, level 6 87,859 bytes in 0.68 s, and level 9 85,288 bytes in 2.52 s. Level 6 is the default; level 9 buys 2.9% for 3.7x the time. Decoding a full-HD 6.2 MB stored-block PNG through `png_idat`, `zlib_inflate` and `png_unfilter` took 3.5 s.

GIF wins on both size and encode time for one frame because a pixel is one byte instead of three. At 480x320 on the default scene, PNG was 80,287 bytes and 2,761 ms; a 256-colour GIF was 41,363 bytes and 1,687 ms. Inside GIF encoding, histogram 52 ms, median cut 393 ms, indexing 1,104 ms, LZW 71 ms and container framing 66 ms. The quantiser dominates; the compressor is small. A 256-colour GIF had mean error 1.33 of 255 levels on the worst channel.

For a 24-frame 640x400 orbit, the stored PNGs totalled 2,488,412 bytes and the animated GIF 1,193,494 bytes. Assembly took 38.4 s: 15.9 s decoding PNGs, 1.7 s choosing 256 colours from 125,814 distinct colours, and 20.8 s indexing frames against the shared palette. Decoding stored PNGs is the cost of keeping frames compressed in the database.

## Configuration and tuning

`docker-compose.yml` sets `work_mem=512MB`, `shared_buffers=512MB`, `max_parallel_workers_per_gather=4`, `jit=off` and `shm_size: 1g`. Parallel workers exchange tuples through shared memory; ad-hoc parallel queries against scene tables can exceed Docker's default 64 MB shared memory without the larger `shm_size`.

Useful runtime controls:

- `samples` on softboxes for shadow noise; `aa` for edge aliasing.
- `p_refine` threshold for adaptive antialiasing at high resolutions; measure the refined fraction and cost on the scene.
- `p_leaf` on `scene_reindex()` to override the per-mesh default leaf size globally for all meshes when a specific machine or scene benefits.
- `level` on PNG encoding (default 6) and `p_colors`/`p_dither` on GIF encoding.
- `p_verbose` on `render()` and `frames_gif()` for phase timings.
