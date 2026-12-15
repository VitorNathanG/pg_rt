# Architecture

## SQL modules

The engine loads in filename order. `sql/00_reset.sql` drops and recreates schema `public`, so `./load.sh` starts from a clean database. The remaining files define independent layers:

| file | role |
|---|---|
| `sql/01_vec3.sql` | `vec3` composite type, operators, reflection, refraction, Fresnel and `sum(vec3)` |
| `sql/02_deflate.sql` | DEFLATE and INFLATE streams plus zlib wrappers |
| `sql/02_png.sql` | CRC-32, PNG filters, chunk framing and PNG decoding |
| `sql/02_gif.sql` | GIF palette construction, dithering, LZW and GIF framing |
| `sql/03_mesh.sql` | materials, meshes, triangles, transforms, intersections, BVH, OBJ loader |
| `sql/04_scene.sql` | lights, softboxes, sky, default scene |
| `sql/05_trace.sql` | Fresnel, absorption, direct lighting and child-ray spawning |
| `sql/06_render.sql` | camera, tone mapping, bounce loop, adaptive sampling |
| `sql/07_frame.sql` | persistent frames, concurrent queue and animated GIF assembly |

Scene state is stored in ordinary tables. Render scratch state uses session-local temporary tables, which allows concurrent renders and keeps each render isolated.

## Geometry and acceleration structure

A mesh row owns a material and an affine transform. Its triangles live in `tri` in the mesh's object space. A transform is applied to rays rather than vertices: the mesh box is tested against the world ray, then the ray is transformed into object space for leaf boxes, triangle boxes and Möller-Trumbore intersection. The transform direction is deliberately left unnormalised so the ray parameter `t` remains world distance under non-uniform scale. Surface normals use the inverse transpose.

`mesh.xform` has generated inverse columns in flat `float8`. An update trigger refreshes the world-space `mesh_box`. Moving a mesh therefore writes one row and does not change `tri` or `bvh_node`.

The BVH has two built levels: one box per mesh and one leaf box per cluster of triangles. Triangles are ordered by Morton code of their centroids, then grouped into runs. `scene_reindex(p_leaf)` assigns every triangle to a leaf, rebuilds `bvh_node`, refreshes mesh boxes and runs `ANALYZE`. The default leaf size is `clamp(ceil(sqrt(n) / 3), 4, 48)` per mesh. Each triangle carries generated flat columns for its first vertex, edge vectors, unnormalised facet normal and bounding box, so the inlined intersection test reads plain `float8` values instead of composite fields.

`nearest(cand)` is a custom aggregate over `(t, tri_id)` that keeps the minimum distance and breaks exact ties on `tri_id`, making parallel reduction order-independent. `scene_hit(o, d)` implements the same two-space test for single rays and returns a miss record with `mat = 0`.

## Render pipeline

`render()` is a PL/pgSQL function with a bounded bounce loop. It validates arguments, computes the camera basis and reads the sky row once, then creates session-local temporary tables:

| table | contents |
|---|---|
| `img` | final 8-bit pixels, `x, y, r, g, b` |
| `img_acc` | linear radiance and sample count per pixel |
| `rt_todo` | pixels to trace in the current pass and their grid side |
| `rt_ray` | live rays for the current bounce |
| `rt_new` | hits produced by the current bounce |
| `rt_hit` | accumulated hits across all depths, flattened to `float8` |
| `rt_spp` | sample count per pixel |
| `rt_sray` | shadow rays for `(hit, light, sample)` triples |
| `rt_shadow` | shadow transmission per (hit, light, sample) |
| `rt_rad` | summed light contribution per hit |

The loop runs `maxdepth + 1` times and stops early when no child rays survive. Every bounce intersects all live rays in one query: join `rt_ray` to `mesh_box`, carry surviving rays into object space in a `MATERIALIZED` CTE, join `bvh_node` and `tri`, call `tri_hit`, and reduce candidates per ray with `nearest`. A `LEFT JOIN` preserves misses, which become sky hits with `mat = 0`. The renderer does not call `scene_hit()` or loop over pixels.

Child rays are spawned set-based from each hit through `child_ray()`. The branch index is `0` for specular reflection and `1`, `2`, `3` for red, green and blue refraction. Dielectrics spawn up to four children; other materials spawn only reflection. Rays with throughput below `cutoff` are dropped.

Shadow rays are generated for each `(hit, light, sample)` triple that `wants_light()` accepts. Each shadow ray is intersected through the same two-level BVH in one pass. Opaque blockers stop the ray; dielectric blockers accumulate Beer-Lambert absorption over the span between first and last crossing. `light_rad()` combines the light contribution with shadow transmission, and `rt_rad` reduces all `(hit, light)` pairs to one vector per hit.

The shading pass calls `shade()` once per hit and reduces radiance per pixel. Each pass then divides by the accumulated sample count, applies exposure, extended Reinhard tone mapping with white point 3.4 and gamma 2.2, and writes 8-bit values into `img`. Linear radiance is averaged before quantization; 8-bit values are never averaged.

## Materials and light transport

Shading branches only on `material.kind`:

- Diffuse: Lambertian albedo (optionally a procedural checker that fades toward the average with distance) plus a Fresnel-weighted specular reflection child. `kr_max` caps grazing reflectance.
- Metal: no diffuse lobe. The specular colour is a per-channel Fresnel term whose normal-incidence value is `tint`.
- Glass: Snell refraction through per-channel `ior`, Schlick-Fresnel reflection, total internal reflection when refraction has no real solution, and Beer-Lambert absorption over the path travelled inside the medium.

A ray carries a `chan` tag. `chan = 0` represents all three wavelengths; `1`, `2` and `3` commit the ray to one channel. At the first dielectric surface an undispersed ray spawns three refracted children, each masked to its own channel and bent by its own index. Later dielectric hits keep that single channel, so the split happens once per path.

`fresnel_dielectric()` returns 1 under total internal reflection and substitutes the transmitted cosine when leaving a denser medium. `pow_safe()` evaluates powers through `exp(e * ln(b))` so subnormal results decay to zero instead of raising an underflow error.

Direct lighting is split at the `(hit, light)` pair. `wants_light()` rejects pairs the light cannot visibly affect, avoiding unnecessary shadow rays. `light_rad()` computes the contribution of one light sample, and `shade()` applies the surface response. Surface-only work such as checker lookup, Fresnel weight and albedo is computed once per hit regardless of light count.

### Area lights

A softbox is one `light` row with half-extents `u` and `v`, a generated normal `nrm` and a `samples` grid side. `nrm` is NULL for a point light; every reader tests for NULL explicitly because `greatest(NULL, 0.0)` is `0.0`.

For each lit hit and sample index, the renderer picks a cell of an `samples x samples` grid, jitters within the cell using a hash of the hit position and light position, and traces a shadow ray to that point. The sampled point is stored in `rt_sray` and reused by shading. The hash is content-based (`hit_seed`) rather than a row id or sequence value, so results do not depend on insertion order and re-tracing the same camera sample produces the same intersection and sample positions. This is what preserves bit-exact adaptive sampling and reproducible frames.

Sampling is stratified within a hit and decorrelated across hits. Samples distributed across `aa` sub-samples are independent and also multiply transport rays, so shadow noise is more efficiently reduced with `samples` than with `aa`. The shadow ray count grows as `samples^2` per lit hit; scenes without area lights skip the sampling arithmetic.

### Sky and visible lights

The `sky` table has one row with horizon colour, zenith colour and diffuse ambient fill. An escaping ray receives the gradient plus the contribution of every light with `sky_k > 0`. Each light's disc is a `cos^sky_e` lobe around the stored direction from the world origin to the light position. `render()` reads the sky row once per frame and passes the values into shading, keeping `shade()` free of table reads and allowing expressions to inline.

## Adaptive sampling

When `p_refine` is non-NULL and `aa > 1`, `render()` performs at most two passes over `rt_todo`.

The first pass traces every pixel at one sample. After tone mapping, neighbouring pixels are compared in 8-bit space across four symmetric offsets, covering the eight-way neighbourhood. Any pixel whose maximum channel difference exceeds `p_refine` is selected for the second pass at the full `aa` grid.

A refined pixel discards its coarse sample and is replaced by the full-grid result. Every pixel in an adaptive frame is therefore bit-for-bit equal to either the one-sample render or the uniform full-grid render. The test suite checks this equality directly.

The contrast metric is measured on displayed values rather than linear radiance because the tone curve determines which differences remain visible. It cannot recover a feature missed by the one-sample pass, such as a sub-pixel highlight, because there is no neighbour contrast to trigger refinement. The refined set tends to contain edges and glass, which have deeper ray trees, so the time saved is smaller than the refined pixel fraction suggests. See [performance.md](performance.md).

## Frame queue and concurrency

`frame` stores render settings, camera, timing and the encoded PNG. `render_frame()` renders a row and updates `png`, `rendered_at` and `elapsed_ms`. `render_next_frame()` claims one pending row with `SELECT ... WHERE png IS NULL ORDER BY frame_id FOR UPDATE SKIP LOCKED LIMIT 1` and renders it in the same transaction. A worker that dies releases its lock and leaves the row uncommitted and pending.

`render_frames.sh` starts several worker shells. Each worker runs one `render_next_frame()` call per `psql` process, so every frame commits independently. Workers hold no shared work list and can be added or killed mid-run.

Because `render()` is `VOLATILE`, under `READ COMMITTED` each statement inside a render gets a fresh snapshot. Concurrent changes to geometry, materials or lights could then be visible to later statements of a render already in progress, producing a frame that mixes scene states. `render.sh` and `render_frames.sh` wrap each render in `BEGIN ISOLATION LEVEL REPEATABLE READ ... COMMIT` so all statements see one snapshot. The direct `render_frame()` path under `REPEATABLE READ` and the queue's locking behavior have narrow serialization-failure cases documented in [limitations.md](limitations.md).

## Codecs

PNG and GIF encoding and decoding live in SQL. Their algorithms and data representations are described in [codecs.md](codecs.md). Image codecs do not depend on scene tables; they operate on tables shaped like `img` and on `bytea` values.
