# pg_rt

A recursive raytracer that runs inside PostgreSQL 19. Scenes are rows: meshes hold triangles, materials and lights are rows, cameras live on frame rows, and `render()` returns a PNG or GIF as `bytea`. The engine needs no extensions or external image libraries. PNG, GIF, DEFLATE, INFLATE, LZW and the colour quantiser are implemented in SQL.

![Suzanne split into glass and gold between two mirrors](examples/hero.png)

## Quick start

Requires Docker with Compose.

```bash
docker compose up -d       # PostgreSQL 19 on port 5433
./load.sh                  # install the engine and build the default scene
./test.sh                  # 269 checks
./render.sh 600 400 2 5    # width height samples-per-axis max-depth -> out.png
```

`render.sh` selects the encoder from the output extension:

```bash
./render.sh 600 400 2 5 1.35 out.gif
```

Render the default scene through SQL directly:

```sql
SELECT render(600, 400, 2, 5);
SELECT png_encode(600, 400, png_scanlines('img'));
```

## Images

| Default scene | Torus scene | Camera orbit |
|---|---|---|
| ![Default scene](examples/default_scene.png) | ![Torus scene](examples/torus_fullhd.png) | ![Camera orbit](examples/orbit.gif) |
| Checker floor, chrome sphere and crown-glass block. | Two copies of one OBJ with copper and crown glass, 1920x1080. | 24 frames assembled as one animated GIF. |

## What is included

- Triangle meshes loaded from Wavefront OBJ or built from primitives, with per-mesh materials, area-weighted smoothing, and affine transforms that move a mesh without rebuilding its triangles or BVH.
- Diffuse, metal and dielectric materials with Fresnel reflection, per-channel refraction (dispersion), total internal reflection and Beer-Lambert absorption.
- Point lights and rectangular softboxes, a two-colour sky gradient with per-light sky discs, and deterministic stratified area-light sampling.
- A set-based bounce loop with a two-level BVH, adaptive antialiasing by neighbour contrast, and a `frame` queue for rendering camera sequences across concurrent sessions.
- PNG and GIF encoders and decoders, including a complete DEFLATE/INFLATE implementation and a median-cut GIF quantiser.

## Documentation

| document | contents |
|---|---|
| [docs/usage.md](docs/usage.md) | Scene authoring, materials, meshes, lights, sky, cameras, rendering, frames and drivers |
| [docs/architecture.md](docs/architecture.md) | Data model, render pipeline, BVH, light transport and frame queue |
| [docs/codecs.md](docs/codecs.md) | DEFLATE, PNG and GIF implementation details |
| [docs/performance.md](docs/performance.md) | Inlining rules, query shapes, memory, parallelism and tuning |
| [docs/limitations.md](docs/limitations.md) | Structural and rendering limits, concurrency caveats |
| [docs/testing.md](docs/testing.md) | Test suite, golden hashes and verification workflow |

## Repository layout

| path | contents |
|---|---|
| `sql/01_vec3.sql` | `vec3` type, operators, reflection, refraction, Fresnel |
| `sql/02_deflate.sql` | Adler-32, LZ77, Huffman, DEFLATE and INFLATE |
| `sql/02_gif.sql` | median-cut quantiser, ordered dither, LZW, GIF framing |
| `sql/02_png.sql` | CRC-32, scanline filters, PNG framing and decoding |
| `sql/03_mesh.sql` | material, mesh and triangle tables, transforms, intersections, BVH, OBJ loader |
| `sql/04_scene.sql` | lights, softboxes, sky and default scene |
| `sql/05_trace.sql` | Fresnel, absorption, direct lighting and child rays |
| `sql/06_render.sql` | camera, tone mapping and the bounce loop |
| `sql/07_frame.sql` | frame table, render queue and animated GIF assembly |
| `examples/` | OBJ meshes, example scenes, orbit and spin scripts, rendered images |
| `test/` | verification suite |
| `docs/` | usage, architecture, codec, performance, limitations and testing guides |

Run `docker compose down -v` to stop the container and remove its data. See [docs/limitations.md](docs/limitations.md) for known limits and [docs/testing.md](docs/testing.md) for the Docker/Linux golden-hash contract.
