-- Light transport.  Branching is by material.kind only.  A hit spawns child
-- branch k = 0 reflection and k = 1..3 refraction for red, green and blue;
-- a ray's chan is 0 while it represents all wavelengths and 1..3 after
-- dispersion commits it to one channel.  PL/pgSQL is used where an
-- intermediate is reused so SQL expansion does not repeat it.

-- Fresnel reflectance at a dielectric boundary.  eta = n_from / n_into and
-- cosi is the incident cosine; returns 1 under total internal reflection.
-- When leaving a denser medium the transmitted cosine drives Schlick.
CREATE FUNCTION fresnel_dielectric(cosi float8, eta float8) RETURNS float8 AS $$
  SELECT CASE
    WHEN eta * eta * (1.0 - cosi * cosi) >= 1.0 THEN 1.0
    ELSE fresnel_schlick(
           least(cosi, sqrt(greatest(1.0 - eta * eta * (1.0 - cosi * cosi), 0.0))),
           (eta - 1.0) * (eta - 1.0) / ((eta + 1.0) * (eta + 1.0)))
  END $$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Per-channel metal Fresnel term whose normal-incidence value is tint.
-- Component form keeps pow_safe inlineable.
CREATE FUNCTION fresnel_metal(cosi float8, tint vec3) RETURNS vec3 AS $$
  SELECT ROW((tint).x + (1.0 - (tint).x) * pow_safe(1.0 - cosi, 5.0),
             (tint).y + (1.0 - (tint).y) * pow_safe(1.0 - cosi, 5.0),
             (tint).z + (1.0 - (tint).z) * pow_safe(1.0 - cosi, 5.0))::vec3
$$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Index for a committed channel; chan 0 uses the middle channel.
CREATE FUNCTION ior_of(m material, chan int) RETURNS float8
  AS $$ SELECT CASE chan WHEN 1 THEN (m.ior).x WHEN 3 THEN (m.ior).z
                         ELSE (m.ior).y END $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Isolation mask for a refracted channel; chan 0 returns white.
CREATE FUNCTION chan_mask(c int) RETURNS vec3
  AS $$ SELECT CASE c WHEN 1 THEN ROW(1,0,0)::vec3
                      WHEN 2 THEN ROW(0,1,0)::vec3
                      WHEN 3 THEN ROW(0,0,1)::vec3
                      ELSE        ROW(1,1,1)::vec3 END $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Beer-Lambert transmission along t when a glass surface was struck from
-- behind (inside a closed mesh); white otherwise.
CREATE FUNCTION beer(h hit, m material) RETURNS vec3 AS $$
  SELECT CASE WHEN m.kind = mat_glass() AND (h).back
              THEN ROW(exp(-(m.absorb).x * (h).t),
                       exp(-(m.absorb).y * (h).t),
                       exp(-(m.absorb).z * (h).t))::vec3
              ELSE ROW(1, 1, 1)::vec3
         END $$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Contribution of one light sample at point lp, already multiplied by shadow
-- transmission sh.  Diffuse surfaces receive irradiance scaled by pow and
-- inverse-square distance; metal and glass receive the specular lobe toward
-- the light without pow or distance falloff.  The emitter cosine applies when
-- l.nrm is not NULL, and w = 1/samples^2 averages area-light samples.  Locals
-- keep the vector arithmetic inlineable.
CREATE FUNCTION light_rad(d vec3, h hit, m material, l light, lp vec3, sh vec3)
RETURNS vec3 AS $$
DECLARE
  lv   vec3   := lp - (h).p;
  dist float8 := v3_len(lv);
  ld   vec3   := lv * (1.0 / dist);
  w    float8 := 1.0 / (l.samples * l.samples)::float8;
  hv   vec3;
  lit  vec3;
  ndl  float8;
  cs   float8;
BEGIN

  IF l.nrm IS NOT NULL THEN
    w := w * greatest(-v3_dot(ld, l.nrm), 0.0);
  END IF;
  IF m.kind = mat_diffuse() THEN
    ndl := greatest(v3_dot((h).n, ld), 0.0);
    lit := l.col * (l.pow / (dist * dist) * ndl * w);
    RETURN lit * sh;
  END IF;

  hv := v3_unit(ld - d);
  cs := greatest(v3_dot((h).n, hv), 0.0);
  lit := l.col * (pow_safe(cs, m.spec_e) * w);
  RETURN lit * sh;
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Point-light convenience using l.p.
CREATE FUNCTION light_rad(d vec3, h hit, m material, l light, sh vec3)
RETURNS vec3 AS $$
  SELECT light_rad(d, h, m, l, l.p, sh)
$$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Whether a (hit, light) pair can contribute: rejects misses, the back of a
-- panel, diffuse surfaces facing away and specular lobes below 1e-4.
CREATE FUNCTION wants_light(d vec3, h hit, m material, l light, lp vec3)
RETURNS boolean AS $$
DECLARE ld vec3; hv vec3; cs float8;
BEGIN
  IF (h).mat = 0 THEN RETURN false; END IF;
  ld := v3_unit(lp - (h).p);

  IF l.nrm IS NOT NULL AND v3_dot(ld, l.nrm) >= 0.0 THEN RETURN false; END IF;
  IF m.kind = mat_diffuse() THEN RETURN v3_dot((h).n, ld) > 0.0; END IF;
  hv := v3_unit(ld - d);
  cs := greatest(v3_dot((h).n, hv), 0.0);
  RETURN pow_safe(cs, m.spec_e) >= 1e-4;
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Point-light convenience using l.p.
CREATE FUNCTION wants_light(d vec3, h hit, m material, l light)
RETURNS boolean AS $$
  SELECT wants_light(d, h, m, l, l.p)
$$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Local radiance at a hit, weighted by the ray's throughput att.  e is the
-- summed light contribution.  Misses return the sky gradient plus visible
-- discs.  Diffuse hits combine albedo, lights and ambient fill, multiplied
-- by the energy not sent to the reflection child.  Metal and glass add only
-- their local specular term; reflected and refracted energy arrives from
-- child rays.  sky colours arrive as Params so the sky gradient expression
-- stays inlineable.
CREATE FUNCTION shade(d vec3, h hit, att vec3, m material, e vec3,
                      sky_lo vec3, sky_hi vec3, sky_fill float8)
RETURNS vec3 AS $$
DECLARE
  bg   vec3;
  alb  vec3;
  lit  vec3;
  fres float8;
BEGIN

  IF (h).mat = 0 THEN
    bg := sky_bg(d, sky_lo, sky_hi);
    RETURN att * (bg + e);
  END IF;

  IF m.kind = mat_diffuse() THEN

    alb  := mat_albedo(m, (h).p);
    bg   := sky_bg((h).n, sky_lo, sky_hi);
    fres := 1.0 - least(m.kr_max,
                        fresnel_schlick(-v3_dot(d, (h).n), m.f0));
    lit  := att * alb * (e + bg * sky_fill);
    RETURN lit * fres;
  END IF;

  RETURN att * e * m.spec_k;
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- Ray with origin, direction, throughput and channel tag.
CREATE TYPE ray AS (o vec3, d vec3, att vec3, chan int);

-- Ray leaving a hit along branch k, or NULL when the branch carries no
-- energy.  Branch 0 is reflection; branches 1..3 are refraction.  An
-- undispersed ray splits into all three refracted channels at its first
-- dielectric; a committed ray spawns only its own channel.  Fresnel terms
-- land in locals so vector operators keep inlining.
CREATE FUNCTION child_ray(d vec3, h hit, att vec3, chan int, k int, m material)
RETURNS ray AS $$
DECLARE
  cosi float8 := -v3_dot(d, (h).n);
  eta  float8;
  dir  vec3;
  a    vec3;
  kr   float8;
  tint vec3;
BEGIN

  IF k = 0 THEN
    IF m.kind = mat_diffuse() THEN
      kr := least(m.kr_max, fresnel_schlick(cosi, m.f0));
      a  := att * kr;
    ELSIF m.kind = mat_metal() THEN
      tint := fresnel_metal(cosi, m.tint);
      a    := att * tint;
    ELSE
      eta := CASE WHEN (h).back THEN ior_of(m, chan)
                  ELSE 1.0 / ior_of(m, chan) END;
      kr  := fresnel_dielectric(cosi, eta);
      a   := att * kr;
    END IF;
    RETURN ROW((h).p + (h).n * 1e-4, v3_reflect(d, (h).n), a, chan)::ray;
  END IF;

  IF m.kind <> mat_glass() OR NOT (chan = 0 OR chan = k) THEN RETURN NULL; END IF;

  eta := CASE WHEN (h).back THEN ior_of(m, k) ELSE 1.0 / ior_of(m, k) END;
  dir := v3_refract(d, (h).n, eta);
  IF dir IS NULL THEN RETURN NULL; END IF;

  kr := 1.0 - fresnel_dielectric(cosi, eta);
  a  := att * kr;
  IF chan = 0 THEN
    tint := chan_mask(k);
    a    := a * tint;
  END IF;
  RETURN ROW((h).p - (h).n * 1e-4, dir, a, k)::ray;
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;
