# Using pg_rt

## Setup and drivers

The container runs PostgreSQL 19 with the database `rt`, user `rt`, password `rt`, exposed on port 5433. `docker-compose.yml` sets `work_mem=512MB`, `shared_buffers=512MB`, `max_parallel_workers_per_gather=4`, `jit=off` and `shm_size: 1g`.

| command | behavior |
|---|---|
| `docker compose up -d` | Start the database container `pg_rt`. |
| `./load.sh` | Run every `sql/*.sql` file in name order with `ON_ERROR_STOP=1`. Loading resets the engine and rebuilds the default scene. |
| `./test.sh` | Run `test/tests.sql` and check the psql exit status, the failure count and the pass count. |
| `./render.sh [width] [height] [aa] [maxdepth] [exposure] [out]` | Render the current scene and write a PNG, or a GIF when `out` ends in `.gif`. Defaults: 480, 320, 2, 5, 1.35, `out.png`. Runs the render and encode statements on one connection under `REPEATABLE READ`, validates the hex payload and replaces the output file only after the payload is complete. |
| `./render_frames.sh [sessions]` | Run worker sessions against `frame WHERE png IS NULL`. Default: 4 sessions. Each claimed frame runs in its own transaction under `REPEATABLE READ`. |

Direct SQL sessions can call the same functions. A render creates a session-local temporary table `img (x, y, r, g, b)` containing 8-bit output values, so `render()` and the encoder that reads `img` must run on the same connection.

## Scene model

A scene consists of rows in `material`, `mesh`, `tri`, `light` and `sky`, with derived acceleration rows in `bvh_node` and `mesh_box`.

`scene_clear()` deletes all rows from `tri`, `mesh_box`, `bvh_node` and `mesh`. It leaves materials, lights, the sky and stored frames untouched.

`scene_default(sphere_seg => 24)` clears geometry, deletes all materials and lights, resets the sky, and installs the default checker floor, chrome sphere, crown-glass block and key softbox. It calls `scene_reindex()` at the end.

After adding or changing geometry, call `scene_reindex()`. Moving a mesh with `mesh_place()` does not require a reindex because only the world-space mesh box changes.

## Materials

A material is one row in `material`. `kind` selects the shading model:

| function | kind | model |
|---|---|---|
| `mat_diffuse()` | 0 | Lambertian diffuse with optional checker and Fresnel-weighted reflection |
| `mat_metal()` | 1 | Conductor with per-channel tint and specular lobe; no diffuse term |
| `mat_glass()` | 2 | Dielectric with per-channel refraction, Schlick-Fresnel reflection, total internal reflection and Beer-Lambert absorption |

| column | default | meaning |
|---|---|---|
| `albedo`, `albedo2` | `(0.8, 0.8, 0.8)` | diffuse colours; `albedo2` is the second checker colour |
| `checker` | `0` | checker cell size in world units; `0` disables the checker |
| `tint` | `(1, 1, 1)` | metal reflectance at normal incidence, per channel |
| `ior` | `(1.5, 1.5, 1.5)` | per-channel index of refraction for glass |
| `absorb` | `(0, 0, 0)` | per-channel Beer-Lambert absorption coefficient |
| `spec_e` | `260` | specular exponent for metal and glass; must be greater than 0 |
| `spec_k` | `2` | specular strength for metal and glass; must be non-negative |
| `f0` | `0.045` | diffuse surface normal-incidence reflectance in `[0, 1]` |
| `kr_max` | `1.0` | diffuse surface reflectance ceiling in `[0, 1]` |

The table rejects non-positive `ior` components, negative `absorb` components, negative `checker`, non-positive `spec_e`, negative `spec_k`, and `f0` or `kr_max` outside `[0, 1]`. `spec_e` and `spec_k` are not read for diffuse materials; diffuse surfaces use Lambertian lighting plus the Fresnel-weighted reflection child.

```sql
INSERT INTO material (name, kind, ior, absorb, spec_e, spec_k)
VALUES ('flint-glass', mat_glass(),
        ROW(1.60, 1.68, 1.79)::vec3,
        ROW(0.20, 0.10, 0.12)::vec3,
        420.0, 1.6);
```

Dispersion comes from the three `ior` components. Each channel follows its own refraction path; the default `crown-glass` uses `(1.500, 1.530, 1.560)`. The spread is exaggerated relative to real crown glass so the fringing survives 8-bit output.

## Meshes and transforms

Meshes are rows in `mesh`, each referencing one material by `mat_id`; their triangles live in `tri`. Changing a mesh's material changes its appearance without touching geometry:

```sql
SELECT mesh_set_material('ball', 'crown-glass');
```

### Primitive builders

| function | result |
|---|---|
| `mesh_add_quad(p_name, p_material, half, p_at => ...)` | Square of half-extent `half` in the XZ plane, two triangles, no vertex normals. |
| `mesh_add_box(p_name, p_material, half, p_at => ..., p_yaw => 0)` | Cube of half-extent `half`, 12 triangles, no vertex normals, rotated by `p_yaw` around Y. |
| `mesh_add_sphere(p_name, p_material, radius, p_at => ..., seg => 24)` | UV sphere with analytic unit vertex normals and `2 * seg * (seg - 1)` triangles after degenerate pole slivers are dropped. |

`mesh_new(p_name, p_material)` creates an empty mesh and returns its id for custom triangle inserts. `mesh_smooth(p_mesh)` computes area-weighted vertex normals averaged over every face meeting a vertex, matching vertices by position.

### Loading Wavefront OBJ

```sql
SELECT mesh_load_obj('bunny', 'crown-glass', :'obj_text',
                     0.9, radians(30), ROW(1.4, 0.9, 0.6)::vec3,
                     false, radians(15));
```

Signature:

```sql
mesh_load_obj(p_name, p_material, p_obj, p_scale => 1.0, p_yaw => 0.0,
              p_at => ROW(0,0,0)::vec3, p_smooth => false, p_pitch => 0.0)
```

The loader reads `v`, `vt`, `vn` and `f` records. Faces may be polygons of any size and are fan-triangulated. Corner references may use `v`, `v/vt`, `v//vn` or `v/vt/vn`. Positive indices are absolute against the whole file. Negative indices resolve against the definitions that appeared before the face line. Lines are split on CRLF, CR or LF; surrounding whitespace, tabs and `#` comments are stripped. Malformed `v` or `vn` coordinate lines, faces with fewer than three corners, malformed corners and vertex, texture or normal indices that are zero or out of range raise an error and roll back the mesh row. A file with no faces is rejected. Texture index references in face corners are validated, but `vt` record values are not parsed or used for shading. Other OBJ records are ignored.

When `p_smooth` is true and the file contains no normals, the loader calls `mesh_smooth()`.

### Placement

A mesh carries an affine transform in `mesh.xform`. The engine never rewrites triangle vertices when a mesh moves. Instead, each ray is transformed into the mesh's object space, and the mesh box is refreshed in world space by trigger.

| function | transform |
|---|---|
| `m34_identity()` | identity |
| `m34_place(s, yaw, at, pitch => 0)` | uniform scale `s`, then pitch about X, then yaw about Y, then translation to `at` |
| `m34_scale(sx, sy, sz, at)` | independent per-axis scale and translation to `at` |
| `m34_inverse(m)` | inverse affine transform; singular transforms raise an error |
| `m34_point(m, x, y, z)` | transform a point |

`mesh_place(mesh, matrix)` stores the transform. The same scale, pitch, yaw, translate order is used by `mesh_load_obj`, `v3_place` and `m34_place`, so placement can be baked at load time or applied later; both compose in that order.

Object-space ray directions stay unnormalised so the ray parameter `t` represents the same world distance on both sides of the transform. Surface normals are transformed by the inverse transpose, which keeps them perpendicular to the surface under non-uniform scale.

```sql
SELECT mesh_place('block', m34_place(1.0, radians(30), ROW(1.35, 0, 0.55)::vec3));
```

### Acceleration structure

`scene_reindex(p_leaf => NULL)` builds the BVH. Leaves are runs of triangles sorted by Morton code of their centroids. The default leaf size per mesh is `clamp(ceil(sqrt(n) / 3), 4, 48)`; a non-NULL `p_leaf` overrides that default for every mesh. The structure has two built levels: one box per mesh (`mesh_box`) and one box per leaf (`bvh_node`). Each triangle also carries generated flat columns for its edges, facet normal and own bounding box.

`scene_hit(o, d)` returns the nearest `hit` for a single ray, or a miss record with `mat = 0`. It is intended for inspection and single-ray tests; the renderer performs intersections set-based.

## Lights

Lights are rows in `light`. `p` is the world position, `col` is colour, `pow` scales diffuse direct lighting with inverse-square distance falloff, and `sky_k` and `sky_e` control the sky disc painted where the light stands. `sky_dir` is generated as the unit direction from the origin to `p`, and the position must not be the origin. The direct specular lobe on metal and glass currently uses `col` and `spec_e` without `pow` or distance falloff; see [limitations.md](limitations.md).

```sql
INSERT INTO light (name, p, col, pow) VALUES
  ('fill', ROW(-4.8, 2.6,  5.2)::vec3, ROW(0.42, 0.55, 1.00)::vec3, 55.0),
  ('rim',  ROW(-2.2, 3.4, -6.5)::vec3, ROW(1.00, 0.55, 0.30)::vec3, 90.0);
```

`sky_k = 0` makes the light invisible in reflections and background; `sky_e` controls the tightness of its sky disc.

### Rectangular softboxes

```sql
light_softbox(p_name, p_p, p_at, p_w, p_h,
              p_samples => 2, p_pow => 100.0,
              p_col => ROW(1,1,1)::vec3,
              p_sky_k => 0.0, p_sky_e => 420.0)
```

`p_w` and `p_h` must be positive, and `p_p` and `p_at` must differ. The function orients a rectangle of half-extents `p_w/2` and `p_h/2` around `p_p` so that its normal points toward `p_at`. It inserts the row and returns `light_id`.

The rectangle is one light row. Each hit chooses one sample per grid cell; `samples = n` fires `n * n` shadow rays per lit hit. Sample positions are stratified over an `n x n` grid and jittered deterministically by a hash of the hit position and light position. Neighbouring pixels and sub-samples therefore cover different parts of the panel, while re-rendering the same scene produces the same bytes.

Increase `samples` to reduce shadow noise. Increasing `aa` also samples different hits across a pixel, but those samples are independent rather than stratified, and antialiasing multiplies transport rays as well as shadow rays. The default scene uses a 2x2-unit panel with `samples = 2`.

## Sky

The `sky` table holds exactly one row: `horizon`, `zenith` and `fill`. An escaping ray sees a vertical gradient between `zenith` at `d.y >= 1` and `horizon` at `d.y <= 0`, plus any light sky discs. `fill` is the ambient term a diffuse surface receives.

```sql
SELECT sky_set(ROW(0.085, 0.092, 0.115)::vec3,
               ROW(0.022, 0.026, 0.045)::vec3,
               0.34);
SELECT sky_reset();
```

`sky_set()` updates only non-NULL arguments, so a scene can change one field at a time. `sky_reset()` restores daylight defaults: horizon `(0.62, 0.76, 0.94)`, zenith `(0.20, 0.40, 0.86)`, fill `0.09`. `render()` reads the sky row once per frame.

## Camera and rendering

Default camera helpers: `cam_from() = (0.55, 2.35, 6.70)`, `cam_at() = (0.05, 1.00, 0.00)`, `cam_fov() = 44.0` degrees.

```sql
render(img_w, img_h, aa => 2, maxdepth => 5, exposure => 1.35,
       cutoff => 0.01, p_verbose => false,
       p_from => cam_from(), p_at => cam_at(), p_fov => cam_fov(),
       p_refine => NULL)
```

`render()` validates positive dimensions, positive `aa`, non-negative `maxdepth`, non-negative `p_refine`, `p_fov` strictly between 0 and 180 degrees, and distinct camera position and target. It fills the session-local temporary table `img(x, y, r, g, b)` with values in 0-255.

`aa` is samples per axis: `aa = 2` traces four samples per pixel. `maxdepth` bounds bounce generations. Rays whose throughput falls below `cutoff` are dropped between bounces. `exposure` scales linear radiance before tone mapping. Tone mapping uses extended Reinhard with white point 3.4 followed by gamma 2.2.

`p_refine` enables adaptive antialiasing when it is not NULL and `aa > 1`. The renderer traces the frame at one sample per pixel, compares 8-bit neighbours, and retraces pixels whose contrast exceeds `p_refine` levels at the full `aa` grid. A refined pixel discards its coarse sample, so every pixel equals the corresponding pixel from either the one-sample render or the uniform full-grid render. `p_verbose => true` emits per-phase notices with row counts and timings.

Convenience wrappers return encoded bytes:

```sql
render_png(w => 480, h => 320, aa => 2, maxdepth => 5,
           exposure => 1.35, p_from => cam_from(), p_at => cam_at(),
           p_fov => cam_fov(), p_refine => NULL)

render_gif(w => 480, h => 320, aa => 2, maxdepth => 5,
           exposure => 1.35, p_from => cam_from(), p_at => cam_at(),
           p_fov => cam_fov(), p_refine => NULL,
           p_colors => 256, p_dither => 0.0)
```

Both call `render()` with `cutoff = 0.01` and `p_verbose = false`, then encode `img`.

## Frames and animation

A `frame` row stores the render settings, camera and encoded PNG together:

| column | default | notes |
|---|---|---|
| `frame_id` | identity | primary key |
| `name` | NULL | unique when present; used by `frames_gif` patterns |
| `w`, `h` | required | positive |
| `aa` | 2 | positive |
| `maxdepth` | 5 | non-negative |
| `exposure` | 1.35 | linear multiplier before tone mapping |
| `cutoff` | 0.01 | throughput cutoff |
| `refine` | NULL | NULL disables adaptive sampling; otherwise non-negative threshold |
| `delay_ms` | 40 | frame delay in milliseconds for GIF assembly; non-negative |
| `cam_from`, `cam_at`, `cam_fov` | default camera | camera position, target and field of view; position and target must differ |
| `rendered_at`, `elapsed_ms`, `png` | NULL | filled by `render_frame()` |

```sql
INSERT INTO frame (name, w, h, aa, maxdepth, refine)
VALUES ('hero', 600, 400, 2, 5, 16);
SELECT render_frame('hero');
```

`render_frame(p_frame_id, p_verbose => false)` and `render_frame(p_name, p_verbose => false)` render the row and store `png`, `rendered_at` and `elapsed_ms`. `render_next_frame(p_verbose => false)` selects the first row with `png IS NULL` using `FOR UPDATE SKIP LOCKED`, renders it and returns its id, or NULL when no pending row exists.

A camera sequence is data: insert all frame rows first, then render them with any number of sessions:

```sql
INSERT INTO frame (name, w, h, cam_from)
SELECT format('orbit-%s', i), 480, 320,
       v3(6.7 * cos(radians(i * 6)), 2.35, 6.7 * sin(radians(i * 6)))
FROM generate_series(0, 59) i;

SELECT render_frame(frame_id) FROM frame WHERE png IS NULL;
```

The frame rows are independent camera views, so the result does not depend on evaluation order. `./render_frames.sh 8` runs eight workers against the same queue. Each worker claims one row per transaction, so a killed worker's uncommitted frame returns to the queue. Camera-only animation does not touch geometry or the BVH.

A frame row records the camera but not the scene state. A geometry animation must interleave `mesh_place()` and `render_frame()` in one ordered session, as `examples/spin.sql` does. See [limitations.md](limitations.md) for the snapshot and concurrency caveats.

### Animated GIF

```sql
SELECT frames_gif('orbit-%', p_colors => 256, p_dither => 0.0,
                  p_loop => 0, p_verbose => false);
```

`frames_gif()` selects rendered frames whose name matches the SQL `LIKE` pattern, orders them by `frame_id`, requires equal dimensions, decodes each PNG, builds one palette over the whole sequence and encodes one GIF. Each frame uses its own `delay_ms`, rounded to GIF centiseconds. `p_loop = 0` loops forever; the Netscape looping block is omitted for a single-frame result. The palette is shared across frames so flat areas keep the same colour throughout the animation. Ordered dithering is available but defaults to 0; it helps at small palettes and usually hurts at 256 colours.

## Examples

The files in `examples/` are runnable psql scripts.

- `examples/torus_scene.sql` loads `examples/torus.obj` twice with copper and crown-glass materials.
- `examples/hero_scene.sql` loads the two sealed Suzanne halves with glass and gold materials between mirrors.
- `examples/orbit.sql` inserts 24 camera frames and renders them; `examples/spin.sql` animates two meshes across 12 frames.

When passing an OBJ through `docker exec`, copy the OBJ into the container and use psql's backtick command substitution. Putting a large OBJ in `-v` exceeds argument limits:

```bash
docker cp examples/torus.obj pg_rt:/tmp/
docker cp examples/torus_scene.sql pg_rt:/tmp/
printf '\\set obj `cat /tmp/torus.obj`\n\\i /tmp/torus_scene.sql\n' \
  | docker exec -i pg_rt psql -U rt -d rt
```

From a host psql session in the repository root:

```text
\set obj `cat examples/torus.obj`
\i examples/torus_scene.sql
SELECT render(480, 320, 2, 5, p_refine => 16);
```
