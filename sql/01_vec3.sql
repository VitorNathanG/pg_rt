-- 3D vector type and operators.  Leaf functions are single FROM-less SELECTs
-- so PostgreSQL can inline them into callers; component forms keep arguments
-- below the inlining cost threshold.
CREATE TYPE vec3 AS (x float8, y float8, z float8);

CREATE FUNCTION v3(x float8, y float8, z float8) RETURNS vec3
  AS $$ SELECT ROW(x, y, z)::vec3 $$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_add(a vec3, b vec3) RETURNS vec3
  AS $$ SELECT ROW(a.x + b.x, a.y + b.y, a.z + b.z)::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_sub(a vec3, b vec3) RETURNS vec3
  AS $$ SELECT ROW(a.x - b.x, a.y - b.y, a.z - b.z)::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_neg(a vec3) RETURNS vec3
  AS $$ SELECT ROW(-a.x, -a.y, -a.z)::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE OPERATOR + (LEFTARG = vec3, RIGHTARG = vec3, FUNCTION = v3_add,
                   COMMUTATOR = +);
CREATE OPERATOR - (LEFTARG = vec3, RIGHTARG = vec3, FUNCTION = v3_sub);
CREATE OPERATOR - (RIGHTARG = vec3, FUNCTION = v3_neg);

CREATE FUNCTION v3_scale(a vec3, s float8) RETURNS vec3
  AS $$ SELECT ROW(a.x * s, a.y * s, a.z * s)::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_scale(s float8, a vec3) RETURNS vec3
  AS $$ SELECT ROW(a.x * s, a.y * s, a.z * s)::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_mul(a vec3, b vec3) RETURNS vec3
  AS $$ SELECT ROW(a.x * b.x, a.y * b.y, a.z * b.z)::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE OPERATOR * (LEFTARG = vec3, RIGHTARG = float8, FUNCTION = v3_scale);
CREATE OPERATOR * (LEFTARG = float8, RIGHTARG = vec3, FUNCTION = v3_scale);
CREATE OPERATOR * (LEFTARG = vec3, RIGHTARG = vec3, FUNCTION = v3_mul,
                   COMMUTATOR = *);

CREATE FUNCTION v3_dot(a vec3, b vec3) RETURNS float8
  AS $$ SELECT a.x * b.x + a.y * b.y + a.z * b.z $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_cross(a vec3, b vec3) RETURNS vec3
  AS $$ SELECT ROW(a.y * b.z - a.z * b.y,
                   a.z * b.x - a.x * b.z,
                   a.x * b.y - a.y * b.x)::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE OPERATOR <*> (LEFTARG = vec3, RIGHTARG = vec3, FUNCTION = v3_dot,
                     COMMUTATOR = <*>);

CREATE FUNCTION v3_len(a vec3) RETURNS float8
  AS $$ SELECT sqrt(a.x * a.x + a.y * a.y + a.z * a.z) $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Component form avoids naming a composite argument repeatedly in callers.
CREATE FUNCTION v3_unit(x float8, y float8, z float8) RETURNS vec3
  AS $$ SELECT ROW(x / nullif(sqrt(x * x + y * y + z * z), 0),
                   y / nullif(sqrt(x * x + y * y + z * z), 0),
                   z / nullif(sqrt(x * x + y * y + z * z), 0))::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_unit(a vec3) RETURNS vec3
  AS $$ SELECT ROW(a.x / nullif(sqrt(a.x * a.x + a.y * a.y + a.z * a.z), 0),
                   a.y / nullif(sqrt(a.x * a.x + a.y * a.y + a.z * a.z), 0),
                   a.z / nullif(sqrt(a.x * a.x + a.y * a.y + a.z * a.z), 0))::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Mirror reflection of incident direction d about unit normal n.  Written per
-- component so the expression stays inlineable in the renderer.
CREATE FUNCTION v3_reflect(d vec3, n vec3) RETURNS vec3
  AS $$ SELECT ROW((d).x - (n).x * (2.0 * v3_dot(d, n)),
                   (d).y - (n).y * (2.0 * v3_dot(d, n)),
                   (d).z - (n).z * (2.0 * v3_dot(d, n)))::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Snell refraction of unit d through unit n with eta = n_from / n_into.
-- Returns NULL on total internal reflection.  The local binds the scalar
-- factor so v3_unit's arguments stay cheap to inline.
CREATE FUNCTION v3_refract(d vec3, n vec3, eta float8) RETURNS vec3 AS $$
DECLARE
  dn float8 := v3_dot(d, n);
  k  float8;
  s  float8;
BEGIN
  k := 1.0 - eta * eta * (1.0 - dn * dn);
  IF k < 0.0 THEN RETURN NULL; END IF;
  s := eta * (-dn) - sqrt(k);
  RETURN v3_unit((d).x * eta + (n).x * s,
                 (d).y * eta + (n).y * s,
                 (d).z * eta + (n).z * s);
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- power() raises underflow for subnormal results; exp(e * ln(b)) decays to zero.
CREATE FUNCTION pow_safe(b float8, e float8) RETURNS float8
  AS $$ SELECT CASE WHEN b <= 0.0 THEN 0.0
                    WHEN e * ln(b) < -700.0 THEN 0.0
                    ELSE exp(e * ln(b))
               END $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Schlick reflectance for incident cosine cosi and normal-incidence value r0.
CREATE FUNCTION fresnel_schlick(cosi float8, r0 float8) RETURNS float8
  AS $$ SELECT r0 + (1.0 - r0) * pow_safe(1.0 - cosi, 5.0) $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_clamp01(a vec3) RETURNS vec3
  AS $$ SELECT ROW(least(greatest(a.x, 0.0), 1.0),
                   least(greatest(a.y, 0.0), 1.0),
                   least(greatest(a.z, 0.0), 1.0))::vec3 $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

CREATE FUNCTION v3_maxc(a vec3) RETURNS float8
  AS $$ SELECT greatest(a.x, a.y, a.z) $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Aggregate transition functions cannot inline; the renderer sums components
-- on per-ray paths and uses this for scene-sized reductions.
CREATE AGGREGATE sum(vec3) (
  SFUNC = v3_add,
  STYPE = vec3,
  INITCOND = '(0,0,0)',
  COMBINEFUNC = v3_add,
  PARALLEL = SAFE
);
