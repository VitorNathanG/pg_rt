# Testing

## Running the suite

```bash
docker compose up -d
./load.sh
./test.sh
```

`./load.sh` runs every `sql/*.sql` file in name order through `psql` with `ON_ERROR_STOP=1` and quiet output. `sql/00_reset.sql` drops and recreates schema `public`, so loading always produces a clean engine and the default scene.

`./test.sh` pipes `test/tests.sql` into `psql` with `ON_ERROR_STOP=1`, prints the output and checks three failure conditions: a non-zero psql exit status, any line starting with `FAIL`, or zero `pass` lines. The current suite has 269 checks. The pass count is also stated in the README; update it when adding or removing checks.

`test/tests.sql` sets `ON_ERROR_STOP on`, `tuples_only on` and `format unaligned`. Each check calls `ok(condition, label)`, which returns a line starting with `pass` or `FAIL`. The suite restores the default scene at the end.

Helper functions in the suite:

| helper | purpose |
|---|---|
| `ok(cond, label)` | Print a pass/FAIL line for one assertion. |
| `near(a, b, tol => 1e-9)` | Null-safe floating comparison. |
| `raises(stmt)` | Execute dynamic SQL and return true only if it raises. The failed statement rolls back within the block. |
| `raises_matching(stmt, pattern)` | Same as `raises`, and require `SQLERRM` to match a regular expression. |
| `plan_of(q)` | Return `EXPLAIN (VERBOSE, COSTS OFF)` output for a query. |
| `cam_dir_plan()` | Run the camera expression in the same `LATERAL` shape the renderer uses and return its plan. |
| `m_glass()`, `m_metal()`, `m_floor()`, `l_key()`, `l_pt()`, `h_glass()`, `h_metal()` | Read the current default-scene rows and probe hits so tests exercise the same values the renderer uses. |

## What is covered

The suite is organized into labelled sections printed with `\echo`:

- **Encoders and decoders.** CRC-32 and Adler-32 against standard vectors and a recursive reference; Adler-32 deferred modulo on a long buffer; stored-block LEN/NLEN framing; DEFLATE streams produced by zlib decoded by this implementation; round trips at every level over empty, one-byte, run-heavy, prose and incompressible input; the 258-byte match code, the 32768-byte window edge, Huffman code completeness and the 15-bit depth cap, `huff_decode_table` canonical ordering, the block chooser on incompressible data and malformed-stream rejection; `detoast` behavior under a statement timeout; PNG Paeth cases, all five filters reconstructing identical pixels, both filter selection modes, IHDR fields, chunk CRC, PNG decode back to exact pixels, and rejection of non-PNG data and wrong scanline lengths; GIF LZW hand-derived vector, code sizes 2..8, dictionary clears, empty stream, invalid minimum code size, sub-block framing, exact four-colour palette and rounding, histogram accumulation, container header layout, decoded indices, looping extension and empty-GIF rejection.
- **Geometry and scene.** Vector arithmetic, Möller-Trumbore intersection, barycentrics, slab tests, winding and normals, smooth versus faceted shading, material switching and material constraints, OBJ parsing including negative indices, comments, tabs, malformed lines and out-of-range references, primitive placement, smoothing, BVH containment and agreement with brute-force hits, idempotent reindexing, inverse transforms, singular transform rejection, pitch/yaw order, ray-transform distances and inverse-transpose normals, and renderer transform agreement with baked geometry.
- **Optics and transport.** Snell refraction per channel, dispersion separation, total internal reflection, Schlick Fresnel, metal tint, Beer-Lambert absorption, child-ray energy conservation and masks, shadow-ray visibility, inverse-square falloff, shadow transmission, linearity in light power, sky discs, sky gradient and single-row sky constraint, sky changes reaching rendered frames, softbox validation, orientation, extent, stratification, reproducibility, decorrelation, point-light equivalence, foreshortening, sample averaging and shadow softening.
- **Render output and camera.** Golden image hashes for area-light, one-sample and four-sample frames; image dimensions and value range; PNG round trips; filter selection and IHDR fields; a zero-colour light leaving every pixel unchanged and an added blue fill light lifting the blue channel in more than 20 pixels; adaptive sampling exactness against coarse and fine uniform renders, threshold bounds and monotonicity, and `aa = 1` no-op; camera movement along the view axis, explicit defaults, field-of-view changes; render argument validation; frame storage, provenance, equality with direct rendering, camera differences and refine settings.
- **Frames and queue.** `frames_gif()` size, loop block, per-frame delays, frame count and mixed-size rejection; `render_next_frame()` order, empty queue, pending selection and rendered frames leaving the queue.
- **Regression sections.** Additional checks for renderer transform agreement, rotated mesh boxes, optics formulas, shadow seams, PNG byte layout, camera basis handedness, hit reconstruction, distance tie-breaking and depth effects.

Tests avoid tolerances for properties with exact answers. Adaptive frames are compared pixel-for-pixel against the two uniform renders they come from. Golden hashes are taken over the `img` table rather than the encoded PNG, so codec changes do not change renderer hashes and renderer changes are isolated from encoder tests.

## Golden hashes

Three checks compare `md5` over ordered pixel values from `img`:

- the default scene with a 4x4-unit softbox replacing the key light, 48x32, one sample, depth 3;
- the default scene at 48x32, one sample, depth 3;
- the default scene at 48x32, 2x2 samples, depth 3.

These hashes are the Docker/Linux contract. Scene construction uses libm trigonometric functions, and native builds on other platforms, including macOS, have produced different hashes for all three golden images. Exact libm-dependent checks outside the hashes, such as `fresnel_schlick(0.5, 0.0)` and `quantize()` against `exp`/`ln` versus `power`, can also differ on non-glibc builds. Run `./test.sh` in the Docker image for canonical values.

## Driver behavior

`render.sh` accepts width, height, samples per axis, max depth, exposure and output path, defaulting to `480 320 2 5 1.35 out.png`. It selects PNG or GIF from the output extension, runs `BEGIN ISOLATION LEVEL REPEATABLE READ`, `render()`, encoding and `COMMIT` on one `psql` connection with `ON_ERROR_STOP=1`, validates that the returned hex payload is non-empty and even-length, writes to a temporary file and moves it into place only after validation. A SQL error leaves an existing output file untouched.

`render_frames.sh` accepts a positive integer session count (default 4), rejects non-numeric or non-positive values, reads the pending count, starts that many workers, waits on their explicit PIDs and reports remaining pending frames. Each worker calls `render_next_frame()` in its own `psql` process under `REPEATABLE READ`, so every frame commits independently. A worker treats an empty result as drained, rejects non-numeric output, and fails if a psql invocation fails.

`test.sh` treats a psql failure, any `FAIL` line or zero passes as failure. It counts `pass` lines and `FAIL` lines from the combined output.
