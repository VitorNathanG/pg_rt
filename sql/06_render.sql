-- Camera, tone mapping and the render driver.  render() traces one set-based
-- pass per bounce into session-local temp tables, so concurrent sessions do
-- not collide and no scratch state outlives a render.

-- Default camera; render() and frame rows may override it.
CREATE FUNCTION cam_from() RETURNS vec3   AS $$ SELECT ROW(0.55, 2.35, 6.70)::vec3 $$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;
CREATE FUNCTION cam_at()   RETURNS vec3   AS $$ SELECT ROW(0.05, 1.00, 0.00)::vec3 $$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;
CREATE FUNCTION cam_fov()  RETURNS float8 AS $$ SELECT 44.0 $$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Camera basis: w points from target to eye, u is right (world up crossed
-- with w), v is up.  Component forms keep v3_unit inlineable; a camera looking
-- exactly along world up has an undefined basis.
CREATE FUNCTION cam_w(f vec3, a vec3) RETURNS vec3
  AS $$ SELECT v3_unit((f).x - (a).x,
                       (f).y - (a).y,
                       (f).z - (a).z) $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;
CREATE FUNCTION cam_u(w vec3) RETURNS vec3
  AS $$ SELECT v3_unit((v3_cross(ROW(0,1,0)::vec3, w)).x,
                       (v3_cross(ROW(0,1,0)::vec3, w)).y,
                       (v3_cross(ROW(0,1,0)::vec3, w)).z) $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;
CREATE FUNCTION cam_v(w vec3, u vec3) RETURNS vec3
  AS $$ SELECT v3_cross(w, u) $$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Unit ray direction through normalised device coordinates nx, ny in [-1,1]
-- with ny up.  u, v, w are the camera basis and th = tan(fov/2), constant for
-- the frame.
CREATE FUNCTION cam_dir(nx float8, ny float8, aspect float8,
                        u vec3, v vec3, w vec3, th float8) RETURNS vec3 AS $$
  SELECT v3_unit(
    (u).x * (nx * aspect * th) + (v).x * (ny * th) - (w).x,
    (u).y * (nx * aspect * th) + (v).y * (ny * th) - (w).y,
    (u).z * (nx * aspect * th) + (v).z * (ny * th) - (w).z)
$$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Extended Reinhard white point.
CREATE FUNCTION tone_white() RETURNS float8
  AS $$ SELECT 3.4 $$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Exposure, extended Reinhard tone mapping, gamma 2.2 and 8-bit clamp.  The
-- local l keeps pow_safe inlineable.
CREATE FUNCTION quantize(v float8, exposure float8) RETURNS int AS $$
DECLARE l float8 := greatest(v, 0.0) * exposure;
BEGIN
  RETURN least(255, greatest(0, round(255.0 * pow_safe(
           l * (1.0 + l / (tone_white() * tone_white())) / (1.0 + l),
           1.0 / 2.2))::int));
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Trace the current scene into temp table img(x, y, r, g, b) with values
-- 0..255.  aa is samples per axis; maxdepth bounds bounce generations; cutoff
-- drops rays whose throughput falls below it.  p_refine enables a two-pass
-- adaptive render when non-NULL and aa > 1: pass 1 traces one sample per
-- pixel, then pixels whose 8-bit neighbours differ by more than p_refine are
-- re-traced at the full grid.  A refined pixel discards its coarse sample so
-- every output pixel equals either the one-sample or uniform full-grid render.
-- All scratch tables are TEMP and dropped before returning.
CREATE FUNCTION render(img_w int, img_h int, aa int DEFAULT 2, maxdepth int DEFAULT 5,
                       exposure float8 DEFAULT 1.35, cutoff float8 DEFAULT 0.01,
                       p_verbose boolean DEFAULT false,
                       p_from vec3 DEFAULT cam_from(),
                       p_at vec3 DEFAULT cam_at(),
                       p_fov float8 DEFAULT cam_fov(),
                       p_refine int DEFAULT NULL)
RETURNS void AS $$
DECLARE
  dep  int;
  pass int;
  live bigint;
  ts   timestamptz;

  -- Refinement at aa = 1 would repeat the same grid, so treat it as disabled.
  adaptive boolean := p_refine IS NOT NULL AND aa > 1;

  cu   vec3;
  cv   vec3;
  cw   vec3;
  cth  float8;

  sk   sky%ROWTYPE;
BEGIN
  IF img_w IS NULL OR img_h IS NULL OR img_w <= 0 OR img_h <= 0 THEN
    RAISE EXCEPTION 'render: width and height must be positive (got % x %)',
      img_w, img_h;
  END IF;
  IF aa IS NULL OR aa <= 0 THEN
    RAISE EXCEPTION 'render: aa must be at least 1 (got %)', aa;
  END IF;
  IF maxdepth IS NULL OR maxdepth < 0 THEN
    RAISE EXCEPTION 'render: maxdepth must not be negative (got %)', maxdepth;
  END IF;
  IF p_refine IS NOT NULL AND p_refine < 0 THEN
    RAISE EXCEPTION 'render: refine threshold must not be negative (got %)', p_refine;
  END IF;
  IF p_fov IS NULL OR NOT (p_fov > 0.0 AND p_fov < 180.0) THEN
    RAISE EXCEPTION 'render: field of view must be between 0 and 180 degrees (got %)', p_fov;
  END IF;
  IF p_from IS NULL OR p_at IS NULL
     OR ((p_from).x = (p_at).x AND (p_from).y = (p_at).y AND (p_from).z = (p_at).z) THEN
    RAISE EXCEPTION 'render: camera position and target must differ';
  END IF;

  -- Compute camera basis and read sky once per frame; locals reach inlined
  -- functions as cheap Params.
  cw  := cam_w(p_from, p_at);
  cu  := cam_u(cw);
  cv  := cam_v(cw, cu);
  cth := tan(radians(p_fov) / 2.0);

  -- A missing sky row is an error rather than a silent black background.
  SELECT * INTO sk FROM sky;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'the sky table is empty; one row is required (see sky_reset)';
  END IF;

  -- Drop through the catalog to avoid a NOTICE on first render.
  IF to_regclass('pg_temp.img') IS NOT NULL THEN
    DROP TABLE img;
  END IF;
  CREATE TEMP TABLE img (x int, y int, r int, g int, b int);

  -- Linear radiance and sample count per pixel, before the tone curve.
  CREATE TEMP TABLE img_acc (px int, py int, n int, r float8, g float8, b float8);

  CREATE TEMP TABLE rt_todo AS
  -- Pixels to sample in this pass and their grid side; a pixel gets side*side
  -- rays.  Adaptive renders start at 1, uniform renders at aa.
  SELECT gx.px, gy.py, CASE WHEN adaptive THEN 1 ELSE aa END AS side
  FROM generate_series(0, img_w - 1) AS gx(px),
       generate_series(0, img_h - 1) AS gy(py);
  ANALYZE rt_todo;

  -- At most two passes; the same code runs against a different rt_todo.
  FOR pass IN 1 .. 2 LOOP

    -- All hits across all depths, flattened to float8 to keep the largest table
    -- compact.  Narrow columns are grouped before float8 columns to avoid
    -- alignment padding.
    CREATE TEMP TABLE rt_hit (
      hid  bigserial,
      px   int,    py int,
      mat  int,    back boolean,
      dx   float8, dy float8, dz float8,
      ax   float8, ay float8, az float8,
      t    float8,
      hx   float8, hy float8, hz float8,
      nx   float8, ny float8, nz float8);

    CREATE TEMP TABLE rt_ray AS
    -- Camera rays.  The OFFSET 0 LATERALs materialise device coordinates and
    -- direction so v3_unit stays inlineable.  Origin and direction appear as
    -- vec3 and as flat float8 columns for the intersection joins; inverse
    -- direction is a real column because the slab test names it repeatedly.
    SELECT row_number() OVER () AS rid, td.px, td.py,
           p_from AS o, cr.dir AS d,
           (p_from).x AS ox, (p_from).y AS oy, (p_from).z AS oz,
           (cr.dir).x AS dx, (cr.dir).y AS dy, (cr.dir).z AS dz,
           (v3_inv(cr.dir)).x AS ivx, (v3_inv(cr.dir)).y AS ivy,
           (v3_inv(cr.dir)).z AS ivz,
           ROW(1,1,1)::vec3 AS att, 0 AS chan
    FROM rt_todo td,
         generate_series(0, td.side - 1) AS sx(i),
         generate_series(0, td.side - 1) AS sy(j),

         LATERAL (SELECT 2.0 * ((td.px + (sx.i + 0.5) / td.side) / img_w) - 1.0,
                         1.0 - 2.0 * ((td.py + (sy.j + 0.5) / td.side) / img_h)
                  OFFSET 0) AS nd(nx, ny),
         LATERAL (SELECT cam_dir(nd.nx, nd.ny, img_w::float8 / img_h,
                                 cu, cv, cw, cth)
                  OFFSET 0) AS cr(dir);
    ANALYZE rt_ray;

    -- Count samples per pixel before the bounce loop replaces rt_ray.
    CREATE TEMP TABLE rt_spp AS
    SELECT px, py, count(*)::int AS n FROM rt_ray GROUP BY px, py;
    ANALYZE rt_spp;

    -- Intersect every live ray in one join: mesh box in world space, then
    -- object-space leaf box, triangle box and Moller-Trumbore, reduced per ray by
    -- the nearest aggregate.
    FOR dep IN 0 .. maxdepth LOOP
      ts := clock_timestamp();

      IF dep > 0 THEN
        DROP TABLE rt_new;
      END IF;

      -- rt_new holds one row per live ray, preserving misses as sky hits.
      CREATE TEMP TABLE rt_new AS
      -- MATERIALIZED evaluates the ray transform once per (ray, mesh).  A fenced
      -- LATERAL can be pushed below the bvh_node join and run per leaf.
      WITH mray AS MATERIALIZED (
        SELECT r.rid, mb.mesh_id, q.ox, q.oy, q.oz, q.dx, q.dy, q.dz,
               1.0 / nz(q.dx) AS ivx, 1.0 / nz(q.dy) AS ivy, 1.0 / nz(q.dz) AS ivz
        FROM rt_ray r
             JOIN mesh_box mb ON box_hit(r.ox, r.oy, r.oz, r.ivx, r.ivy, r.ivz,
                                         mb.lox, mb.loy, mb.loz,
                                         mb.hix, mb.hiy, mb.hiz)
             JOIN mesh ms     ON ms.mesh_id = mb.mesh_id
             CROSS JOIN LATERAL (
               SELECT ms.ixx * r.ox + ms.ixy * r.oy + ms.ixz * r.oz + ms.itx,
                      ms.iyx * r.ox + ms.iyy * r.oy + ms.iyz * r.oz + ms.ity,
                      ms.izx * r.ox + ms.izy * r.oy + ms.izz * r.oz + ms.itz,
                      ms.ixx * r.dx + ms.ixy * r.dy + ms.ixz * r.dz,
                      ms.iyx * r.dx + ms.iyy * r.dy + ms.iyz * r.dz,
                      ms.izx * r.dx + ms.izy * r.dy + ms.izz * r.dz
               OFFSET 0) AS q(ox, oy, oz, dx, dy, dz)
      ),
      best AS (
        -- Reject whole leaves and triangles before calling tri_hit.
        SELECT mr.rid, nearest(ROW(x.t, t.tri_id)::cand) AS c
        FROM mray mr
             JOIN bvh_node n  ON n.mesh_id = mr.mesh_id
                             AND box_hit(mr.ox, mr.oy, mr.oz,
                                         mr.ivx, mr.ivy, mr.ivz,
                                         n.lox, n.loy, n.loz, n.hix, n.hiy, n.hiz)
             JOIN tri t       ON t.cl = n.cl
                             AND box_hit(mr.ox, mr.oy, mr.oz,
                                         mr.ivx, mr.ivy, mr.ivz,
                                         t.lox, t.loy, t.loz, t.hix, t.hiy, t.hiz)
             CROSS JOIN LATERAL (
               SELECT tri_hit(mr.ox, mr.oy, mr.oz, mr.dx, mr.dy, mr.dz,
                              t.ax, t.ay, t.az, t.e1x, t.e1y, t.e1z,
                              t.e2x, t.e2y, t.e2z, t.gnx, t.gny, t.gnz)
               OFFSET 0) AS x(t)
        WHERE x.t IS NOT NULL
        GROUP BY mr.rid
      )

      SELECT r.px, r.py, r.d, r.att * beer(hh.h, m) AS att, r.chan, hh.h
      FROM rt_ray r
           LEFT JOIN best b   ON b.rid = r.rid
           LEFT JOIN tri t    ON t.tri_id = (b.c).tri_id
           LEFT JOIN mesh ms  ON ms.mesh_id = t.mesh_id
           LEFT JOIN material m ON m.mat_id = ms.mat_id
           CROSS JOIN LATERAL (
             SELECT CASE WHEN ms.mesh_id IS NULL THEN r.o
                         ELSE (m34_ray(ms, r.o, r.d)).oo END,
                    CASE WHEN ms.mesh_id IS NULL THEN r.d
                         ELSE (m34_ray(ms, r.o, r.d)).od END
             OFFSET 0) AS orr(oo, od)
           CROSS JOIN LATERAL (
             SELECT make_hit(r.o, r.d, orr.oo, orr.od, b.c, t, ms,
                             coalesce(m.mat_id, 0)) OFFSET 0) AS hh(h);
      ANALYZE rt_new;

      -- Store this bounce's hits in flattened form for shading after the loop.
      INSERT INTO rt_hit (px, py, mat, back, dx, dy, dz, ax, ay, az,
                          t, hx, hy, hz, nx, ny, nz)
      SELECT px, py, (h).mat, (h).back,
             (d).x, (d).y, (d).z, (att).x, (att).y, (att).z,
             (h).t, ((h).p).x, ((h).p).y, ((h).p).z,
             ((h).n).x, ((h).n).y, ((h).n).z
      FROM rt_new;

      IF p_verbose THEN
        GET DIAGNOSTICS live = ROW_COUNT;
        RAISE NOTICE 'depth % : % hits in % ms', dep, live,
          round(extract(epoch FROM clock_timestamp() - ts)::numeric * 1000);
      END IF;

      EXIT WHEN dep = maxdepth;

      -- Spawn child rays from this bounce's hits.  Dielectrics branch 0..3
      -- (reflection plus three refracted channels); other materials branch only 0.
      -- Drop rays below the throughput cutoff.
      DROP TABLE rt_ray;
      CREATE TEMP TABLE rt_ray AS
      SELECT row_number() OVER () AS rid, s.px, s.py, s.o, s.d,
             (s.o).x AS ox, (s.o).y AS oy, (s.o).z AS oz,
             (s.d).x AS dx, (s.d).y AS dy, (s.d).z AS dz,
             1.0 / nz((s.d).x) AS ivx, 1.0 / nz((s.d).y) AS ivy,
             1.0 / nz((s.d).z) AS ivz,
             s.att, s.chan
      FROM (
        -- Join material drops sky rows, which spawn nothing.
        SELECT h.px, h.py, (c.r).o AS o, (c.r).d AS d,
               (c.r).att AS att, (c.r).chan AS chan
        FROM rt_new h
             JOIN material m ON m.mat_id = (h.h).mat
             CROSS JOIN LATERAL generate_series(
               0, CASE WHEN m.kind = mat_glass() THEN 3 ELSE 0 END) AS br(k)
             CROSS JOIN LATERAL (
               SELECT child_ray(h.d, h.h, h.att, h.chan, br.k, m) OFFSET 0) AS c(r)
        WHERE (c.r).d IS NOT NULL
          AND v3_maxc((c.r).att) > cutoff
      ) AS s;

      GET DIAGNOSTICS live = ROW_COUNT;
      EXIT WHEN live = 0;
      ANALYZE rt_ray;
    END LOOP;

    ts := clock_timestamp();
    -- One shadow ray per (hit, light, sample) triple that wants_light() accepts.
    -- The sampled point is stored and reused for shading so the traced ray and
    -- the shaded light agree.
    CREATE TEMP TABLE rt_sray AS
    SELECT h.hid, l.light_id, g.s AS smp,
           h.hx + h.nx * 1e-3 AS ox,
           h.hy + h.ny * 1e-3 AS oy,
           h.hz + h.nz * 1e-3 AS oz,
           sl.ldx AS dx, sl.ldy AS dy, sl.ldz AS dz,
           1.0 / nz(sl.ldx) AS ivx, 1.0 / nz(sl.ldy) AS ivy,
           1.0 / nz(sl.ldz) AS ivz, dd.dist,
           sp.px AS lpx, sp.py AS lpy, sp.pz AS lpz
    FROM rt_hit h
         JOIN material m ON m.mat_id = h.mat
         CROSS JOIN light l
         CROSS JOIN LATERAL generate_series(0, l.samples * l.samples - 1) AS g(s)

         CROSS JOIN LATERAL (
           -- Stratified jitter matches light_sample(); point lights skip the hash.
           SELECT CASE WHEN l.nrm IS NOT NULL
                       THEN hashint8(hit_seed(h.hx, h.hy, h.hz)
                                     + hit_seed((l.p).x, (l.p).y, (l.p).z)
                                     + g.s)
                       ELSE 0 END OFFSET 0) AS q(w)
         CROSS JOIN LATERAL (
           SELECT 2.0 * ((g.s % l.samples)::float8
                         + ((q.w & 65535)::float8 + 0.5) / 65536.0)
                       / l.samples::float8 - 1.0,
                  2.0 * ((g.s / l.samples)::float8
                         + (((q.w >> 16) & 65535)::float8 + 0.5) / 65536.0)
                       / l.samples::float8 - 1.0
           OFFSET 0) AS a(su, sv)
         CROSS JOIN LATERAL (
           SELECT (l.p).x + (l.u).x * a.su + (l.v).x * a.sv,
                  (l.p).y + (l.u).y * a.su + (l.v).y * a.sv,
                  (l.p).z + (l.u).z * a.su + (l.v).z * a.sv
           OFFSET 0) AS sp(px, py, pz)
         CROSS JOIN LATERAL (SELECT sp.px - h.hx, sp.py - h.hy,
                                    sp.pz - h.hz OFFSET 0) AS lv(vx, vy, vz)
         CROSS JOIN LATERAL (SELECT sqrt(lv.vx * lv.vx + lv.vy * lv.vy
                                         + lv.vz * lv.vz) OFFSET 0) AS dd(dist)
         CROSS JOIN LATERAL (SELECT lv.vx * (1.0 / dd.dist),
                                    lv.vy * (1.0 / dd.dist),
                                    lv.vz * (1.0 / dd.dist)
                             OFFSET 0) AS sl(ldx, ldy, ldz)
    WHERE wants_light(v3(h.dx, h.dy, h.dz),
                      hit_of(h.t, h.mat, h.hx, h.hy, h.hz,
                             h.nx, h.ny, h.nz, h.back), m, l,
                      v3(sp.px, sp.py, sp.pz));
    ANALYZE rt_sray;

    -- Shadow transmission per blocking mesh.  Opaque blockers stop the ray;
    -- dielectric blockers attenuate by Beer-Lambert over the span between first
    -- and last crossing.  Distances compare in object space because ray
    -- directions are unnormalised.
    CREATE TEMP TABLE rt_shadow AS
    WITH smray AS MATERIALIZED (
        SELECT s.hid, s.light_id, s.smp, s.dist, mb.mesh_id, ms.mat_id,
               q.ox, q.oy, q.oz, q.dx, q.dy, q.dz,
               1.0 / nz(q.dx) AS ivx, 1.0 / nz(q.dy) AS ivy, 1.0 / nz(q.dz) AS ivz
        FROM rt_sray s
             JOIN mesh_box mb ON box_hit(s.ox, s.oy, s.oz, s.ivx, s.ivy, s.ivz,
                                         mb.lox, mb.loy, mb.loz,
                                         mb.hix, mb.hiy, mb.hiz)
             JOIN mesh ms     ON ms.mesh_id = mb.mesh_id
             CROSS JOIN LATERAL (
               SELECT ms.ixx * s.ox + ms.ixy * s.oy + ms.ixz * s.oz + ms.itx,
                      ms.iyx * s.ox + ms.iyy * s.oy + ms.iyz * s.oz + ms.ity,
                      ms.izx * s.ox + ms.izy * s.oy + ms.izz * s.oz + ms.itz,
                      ms.ixx * s.dx + ms.ixy * s.dy + ms.ixz * s.dz,
                      ms.iyx * s.dx + ms.iyy * s.dy + ms.iyz * s.dz,
                      ms.izx * s.dx + ms.izy * s.dy + ms.izz * s.dz
               OFFSET 0) AS q(ox, oy, oz, dx, dy, dz)
    ),
    blocker AS (
      SELECT s.hid, s.light_id, s.smp, s.mesh_id, mm.kind, mm.absorb,
             min(x.t) AS t0, max(x.t) AS t1
      FROM smray s
           JOIN bvh_node n  ON n.mesh_id = s.mesh_id
                           AND box_hit(s.ox, s.oy, s.oz, s.ivx, s.ivy, s.ivz,
                                       n.lox, n.loy, n.loz, n.hix, n.hiy, n.hiz)
           JOIN tri t       ON t.cl = n.cl
                           AND box_hit(s.ox, s.oy, s.oz, s.ivx, s.ivy, s.ivz,
                                       t.lox, t.loy, t.loz, t.hix, t.hiy, t.hiz)
           JOIN material mm ON mm.mat_id = s.mat_id
           CROSS JOIN LATERAL (
             SELECT tri_hit(s.ox, s.oy, s.oz, s.dx, s.dy, s.dz,
                            t.ax, t.ay, t.az, t.e1x, t.e1y, t.e1z,
                            t.e2x, t.e2y, t.e2z, t.gnx, t.gny, t.gnz)
             OFFSET 0) AS x(t)
      WHERE x.t IS NOT NULL AND x.t < s.dist
      GROUP BY s.hid, s.light_id, s.smp, s.mesh_id, mm.kind, mm.absorb
    )
    SELECT hid, light_id, smp,
           -- Transparent shadow rays are scaled by 0.82 to soften their contrast.
           CASE WHEN bool_or(kind <> mat_glass()) THEN ROW(0, 0, 0)::vec3
                ELSE ROW(exp(-sum((absorb).x * (t1 - t0))),
                         exp(-sum((absorb).y * (t1 - t0))),
                         exp(-sum((absorb).z * (t1 - t0))))::vec3 * 0.82
           END AS att
    FROM blocker GROUP BY hid, light_id, smp;

    CREATE INDEX ON rt_shadow (hid, light_id, smp);
    ANALYZE rt_shadow;

    IF p_verbose THEN
      RAISE NOTICE 'shadows  : % rays in % ms', (SELECT count(*) FROM rt_sray),
        round(extract(epoch FROM clock_timestamp() - ts)::numeric * 1000);
      ts := clock_timestamp();
    END IF;

    -- Sum light contributions per hit.  Component sums use built-in sum(float8)
    -- because aggregate transition functions cannot inline.  Escaping rays are
    -- lit by visible light discs.
    CREATE TEMP TABLE rt_rad AS
    SELECT hid, ROW(sum((e).x), sum((e).y), sum((e).z))::vec3 AS rad
    FROM (
      SELECT s.hid,
             light_rad(v3(h.dx, h.dy, h.dz),
                       hit_of(h.t, h.mat, h.hx, h.hy, h.hz,
                              h.nx, h.ny, h.nz, h.back),
                       m, l, v3(s.lpx, s.lpy, s.lpz),
                       coalesce(sh.att, ROW(1,1,1)::vec3)) AS e
      FROM rt_sray s
           JOIN rt_hit h    ON h.hid = s.hid
           JOIN material m  ON m.mat_id = h.mat
           JOIN light l     ON l.light_id = s.light_id
           LEFT JOIN rt_shadow sh ON sh.hid = s.hid AND sh.light_id = s.light_id
                                 AND sh.smp = s.smp
      UNION ALL
      -- Sky discs for rays that missed geometry.
      SELECT h.hid, sky_sun(v3(h.dx, h.dy, h.dz), l)
      FROM rt_hit h CROSS JOIN light l
      WHERE h.mat = 0 AND l.sky_k > 0.0
    ) AS p
    GROUP BY hid;
    CREATE INDEX ON rt_rad (hid);
    ANALYZE rt_rad;

    IF p_verbose THEN
      RAISE NOTICE 'lights   : % lit hits in % ms', (SELECT count(*) FROM rt_rad),
        round(extract(epoch FROM clock_timestamp() - ts)::numeric * 1000);
      ts := clock_timestamp();
    END IF;

    -- Shade every accumulated hit once.  shade() is bound once in a LATERAL so
    -- the three component sums do not call it three times.  Pixels with no hits
    -- keep zero radiance and still record their sample count.
    INSERT INTO img_acc (px, py, n, r, g, b)
    SELECT s.px, s.py, s.n,
           coalesce(q.sr, 0), coalesce(q.sg, 0), coalesce(q.sb, 0)
    FROM rt_spp s
         LEFT JOIN (

      SELECT h.px, h.py, sum((sh.c).x), sum((sh.c).y), sum((sh.c).z)
      FROM rt_hit h
           LEFT JOIN material m ON m.mat_id = h.mat
           LEFT JOIN rt_rad e   ON e.hid = h.hid
           CROSS JOIN LATERAL (
             SELECT shade(v3(h.dx, h.dy, h.dz),
                          hit_of(h.t, h.mat, h.hx, h.hy, h.hz,
                                 h.nx, h.ny, h.nz, h.back),
                          v3(h.ax, h.ay, h.az), m,
                          coalesce(e.rad, ROW(0,0,0)::vec3),
                          sk.horizon, sk.zenith, sk.fill)
             OFFSET 0) AS sh(c)
      GROUP BY h.px, h.py
    ) AS q(px, py, sr, sg, sb) ON q.px = s.px AND q.py = s.py;

    -- Release this pass's scratch tables before tone mapping.
    DROP TABLE rt_ray, rt_new, rt_hit, rt_sray, rt_shadow, rt_rad, rt_spp;

    -- Tone map pixels from this pass.  Radiance is averaged linearly before
    -- quantization; pass 2 replaces only the pixels it redrew.
    DELETE FROM img USING rt_todo td WHERE img.x = td.px AND img.y = td.py;
    INSERT INTO img (x, y, r, g, b)
    SELECT a.px, a.py,
           quantize(sum(a.r) / sum(a.n), exposure),
           quantize(sum(a.g) / sum(a.n), exposure),
           quantize(sum(a.b) / sum(a.n), exposure)
    FROM img_acc a JOIN rt_todo td ON td.px = a.px AND td.py = a.py
    GROUP BY a.px, a.py;

    IF p_verbose THEN
      RAISE NOTICE 'shading  : % ms',
        round(extract(epoch FROM clock_timestamp() - ts)::numeric * 1000);
    END IF;

    EXIT WHEN pass = 2 OR NOT adaptive;

    ts := clock_timestamp();
    -- Adaptive selection on displayed 8-bit contrast, after tone mapping.  Four
    -- symmetric offsets cover the eight-way neighbourhood; pixels above p_refine
    -- are re-traced at the full aa grid.
    DROP TABLE rt_todo;
    CREATE TEMP TABLE rt_todo AS
    SELECT DISTINCT e.px, e.py, aa AS side
    FROM img a
         CROSS JOIN (VALUES (1, 0), (0, 1), (1, 1), (-1, 1)) AS o(dx, dy)
         JOIN img b ON b.x = a.x + o.dx AND b.y = a.y + o.dy
         CROSS JOIN LATERAL (VALUES (a.x, a.y), (b.x, b.y)) AS e(px, py)
    WHERE greatest(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b)) > p_refine;
    GET DIAGNOSTICS live = ROW_COUNT;

    IF p_verbose THEN
      RAISE NOTICE 'refine   : % of % px in % ms', live, img_w * img_h,
        round(extract(epoch FROM clock_timestamp() - ts)::numeric * 1000);
    END IF;
    EXIT WHEN live = 0;
    ANALYZE rt_todo;

    -- Discard the coarse accumulation for refined pixels so their final value
    -- comes only from the full grid.
    DELETE FROM img_acc a USING rt_todo td WHERE a.px = td.px AND a.py = td.py;
  END LOOP;

  DROP TABLE rt_todo, img_acc;
END $$ LANGUAGE plpgsql

SET default_statistics_target = 10;

-- Convenience wrapper: render and encode img as PNG (cutoff 0.01, no
-- verbose output).
CREATE FUNCTION render_png(w int DEFAULT 480, h int DEFAULT 320, aa int DEFAULT 2,
                           maxdepth int DEFAULT 5, exposure float8 DEFAULT 1.35,
                           p_from vec3 DEFAULT cam_from(),
                           p_at vec3 DEFAULT cam_at(),
                           p_fov float8 DEFAULT cam_fov(),
                           p_refine int DEFAULT NULL)
RETURNS bytea AS $$
  SELECT render(w, h, aa, maxdepth, exposure, 0.01, false, p_from, p_at, p_fov,
                p_refine);
  SELECT png_encode(w, h, png_scanlines('img'));
$$ LANGUAGE sql;

-- Convenience wrapper: render and encode img as a single-frame GIF.
CREATE FUNCTION render_gif(w int DEFAULT 480, h int DEFAULT 320, aa int DEFAULT 2,
                           maxdepth int DEFAULT 5, exposure float8 DEFAULT 1.35,
                           p_from vec3 DEFAULT cam_from(),
                           p_at vec3 DEFAULT cam_at(),
                           p_fov float8 DEFAULT cam_fov(),
                           p_refine int DEFAULT NULL,
                           p_colors int DEFAULT 256,
                           p_dither float8 DEFAULT 0.0)
RETURNS bytea AS $$
  SELECT render(w, h, aa, maxdepth, exposure, 0.01, false, p_from, p_at, p_fov,
                p_refine);
  SELECT gif_of('img', p_colors, p_dither);
$$ LANGUAGE sql;
