# Limitations

## Geometry and scene model

- The BVH has two built levels: one box per mesh and one box per triangle leaf. The number of join levels is written into the intersection query, so an arbitrary-depth tree would need recursive traversal. A scene with roughly 100k triangles would require that change.
- `scene_reindex()` must run after geometry is added or changed. New triangles have no leaf assignment and are invisible to the renderer until the index is rebuilt. Moving a mesh with `mesh_place()` does not need a reindex because the trigger updates its world-space mesh box.
- Vertex baking in `mesh_load_obj()`, `v3_place()` and `m34_place()` supports uniform scale, pitch, yaw and translation. A sheared or per-axis scaled placement requires `m34_scale()` or another `mat34` passed to `mesh_place()`.
- There is no mesh instancing. Every copy of a mesh stores its own triangles, so storage and reindex cost scale with the copy count. Rendering cost scales with the number of mesh boxes and traversals.
- Materials support only diffuse, metal and dielectric models. There are no texture maps, roughness maps or anisotropic models. The checker is procedural and uses world position rather than UVs.
- The OBJ loader reads `v`, `vt`, `vn` and `f` records only. Texture coordinate indices are validated but texture coordinates are not used for shading. Other records, material libraries and groups are ignored. Polygons are fan-triangulated, which assumes a convex or star-shaped face. Coordinate lines `v` and `vn` must contain at least three values; malformed faces, zero indices and out-of-range indices are rejected.
- A camera has no roll control and uses world up `(0, 1, 0)`. A camera looking exactly along the vertical axis has an undefined camera basis.

## Frames and concurrency

- A `frame` row records the camera and render settings but not the scene state. Camera-only animation can be queued across sessions; geometry animation must interleave `mesh_place()` and `render_frame()` in one ordered session. `examples/spin.sql` shows that pattern.
- `render()` is `VOLATILE`, so under `READ COMMITTED` each statement inside a render sees a fresh snapshot. A concurrent update to geometry, a material or a light can affect later statements of a render already in progress, producing a frame that mixes scene states. `render.sh` and `render_frames.sh` wrap each render in `REPEATABLE READ` so the render sees one snapshot; direct SQL callers must do the same if other sessions can modify the scene.
- Under `REPEATABLE READ`, `render_next_frame()` claims pending rows with `FOR UPDATE SKIP LOCKED`. If another session commits an update to the same pending row after the worker's snapshot is taken and before its lock attempt, PostgreSQL can raise a serialization failure (`40001`). The frame remains pending and rerunning `render_frames.sh` resumes the queue. `render_next_frame()` holds the row lock until the frame commits; a killed worker releases the lock and its uncommitted update.
- Calling `render_frame(frame_id)` directly under `REPEATABLE READ` can raise a serialization failure if another session updates the same frame row during the render.
- Render scratch tables are `TEMP` and private to the connection. `img` is recreated by every `render()` call and the render plus encoder must run on the same connection. A render is single-threaded because queries reading temporary tables are not parallelized.
- Reloading the engine with `./load.sh` drops schema `public`, including all scene data and stored frames, then rebuilds the default scene.

## Memory and scale

- Full HD rendering keeps all hits at every depth in `rt_hit`. At 1920x1080, one sample, depth 5, it held about 1.36 GB in flat form; at 2x2 samples the intermediates quadruple. High-resolution renders are bounded by memory and disk space for temporary tables.
- There is no streaming or tiled rendering. A frame is built in temporary tables and encoded in memory before being stored or returned.
- `frames_gif()` decodes every stored PNG and keeps frame data in temporary tables while assembling the animation. Sequences are limited by memory and temporary storage.

## Sampling and lighting

- Softboxes are rectangular lights sampled uniformly over the panel area. For a large panel close to the surface, far corners contribute little while consuming a quarter of the samples; sampling the solid angle instead would reduce noise at the same ray count.
- The specular response to an area light is averaged over samples rather than importance-sampled. A large panel dims a tight highlight instead of broadening it smoothly.
- Softbox sampling noise falls with `samples` and shadow rays grow with `samples^2`. Increasing `aa` samples different hits but those draws are independent and multiply transport rays too.
- A point light has no extent or orientation. A softbox lights only the hemisphere it faces and applies its own foreshortening.
- Direct specular highlights on metal and glass use the light's `col` and `spec_e` without `pow` scaling or inverse-square distance attenuation. The lobe still depends on light position, emitter orientation and shadow visibility. Changing a light's `pow` does not scale the direct specular lobe, and a light with `pow = 0` and nonzero `col` still contributes specular highlights.
- The sky is a two-colour vertical gradient plus per-light `cos^sky_e` discs. There is no image-based lighting, sun geometry, horizon detail or textured sky.
- A light's sky disc is computed from its direction relative to the world origin. A nearby softbox can therefore light the scene from its actual position while its reflection appears in the direction of that position from the origin.
- Emitters have no geometry or material of their own. A light does not appear as a shaped object in reflections except through its sky disc.
- Shadow rays through dielectric meshes are attenuated by Beer-Lambert absorption over the traversed span and scaled by a fixed factor; there is no refracted shadow transport or caustic path through glass.
- The default floor material caps diffuse Fresnel reflectance with `kr_max = 0.17`. An uncapped grazing mirror floor reflects the bright sky across the lower frame and erases its own shadows. Other materials can set `kr_max` up to 1.0.
- Glass dispersion is deliberately exaggerated. The default `crown-glass` uses indices `(1.500, 1.530, 1.560)`, an Abbe number of 8.8 against about 64 for BK7, so colour fringing survives 8-bit output. Glass can also show coloured speckle at one sample per pixel where dispersed channels land on different checker cells; more samples or antialiasing reduce it.
- Tone mapping uses fixed extended Reinhard with white point 3.4 and gamma 2.2. Exposure scales radiance before that curve; there are no alternate transfer functions or colour spaces.

## Adaptive sampling

- `p_refine` is ignored when `aa = 1`, because refinement and base sampling would use the same grid.
- The refinement metric compares neighbouring 8-bit pixels after tone mapping. It cannot recover a feature missed by the one-sample pass, such as a sub-pixel highlight or thin feature that the coarse sample did not hit, because there is no neighbour contrast to trigger refinement.
- A refined pixel discards its coarse sample and is replaced by the full-grid render. This gives an exact relation to the one-sample and uniform full-grid renders, but it also costs one traced coarse ray per refined pixel.
- The cost saving depends on the scene. Edges and glass dominate the refined set and have deeper ray trees, so scenes with more glass save less than the refined pixel fraction predicts. Fit the cost on a small render before relying on a large-resolution estimate.

## Codecs

- `deflate()` emits one fixed or dynamic Huffman block for the entire input and does not split those blocks to adapt trees to local statistics. Stored output is split at the 65535-byte block limit, and incompressible input falls back to stored output. The block chooser costs stored, fixed and dynamic blocks exactly and picks the smallest.
- The Huffman length cap uses frequency halving and rebuild; it can produce trees shorter than necessary, though the measured size penalty on a worst-case distribution was 0.02%.
- `inflate()` is sequential because back-references read earlier output. `zlib_inflate()` validates the minimum length, CM = 8, the header checksum modulo 31 and the Adler-32 trailer, and rejects preset dictionaries; it does not verify other zlib options.
- The PNG encoder writes 8-bit truecolour, non-interlaced images only. `png_size()` rejects palette, grayscale, 16-bit and interlaced PNGs. `png_idat()` concatenates `IDAT` chunks but does not validate chunk CRCs.
- GIF uses one global 256-colour palette per file, full-screen opaque frames and disposal method 1. There is no transparency, partial-frame update, inter-frame optimisation or per-frame local palette. `frames_gif()` requires all frames to have identical dimensions.
- GIF delays are stored in centiseconds; `delay_ms` is rounded to the nearest centisecond. Many viewers clamp delays below about 20 ms, so very short delays play slower than requested.
- Ordered dithering is off by default. It improves perceived gradients at small palettes but adds noise and file size at 256 colours on rendered images. Error diffusion is not implemented because it is sequential and would flicker across animation frames.
- GIF quantisation changes colours past the 256th. A 256-colour GIF of the default scene has a mean worst-channel error of about 1.3 of 255 levels, with larger errors on isolated highlights.

## Testing portability

- Golden image hashes are the Docker/Linux contract. Scene construction calls libm trigonometric functions, and native builds on other platforms, including macOS, can produce different exact values for libm-dependent checks. Run `./test.sh` in the Docker image for canonical results.
