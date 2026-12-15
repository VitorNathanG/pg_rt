-- PNG encoder and decoder for 8-bit truecolour, non-interlaced images.
CREATE TABLE crc32_table (i int PRIMARY KEY, v bigint NOT NULL);

INSERT INTO crc32_table (i, v)
WITH RECURSIVE shift (i, k, c) AS (
    SELECT i, 0, i::bigint FROM generate_series(0, 255) AS g(i)
  UNION ALL
    SELECT i, k + 1,
           CASE WHEN c & 1 = 1 THEN (c >> 1) # 3988292384 ELSE c >> 1 END
    FROM shift WHERE k < 8
)
SELECT i, c FROM shift WHERE k = 8;

-- Table-driven CRC-32 over IEEE 802.3 polynomial 0xEDB88320.
CREATE FUNCTION crc32(b bytea) RETURNS bigint AS $$
DECLARE
  tab bigint[];
  c   bigint := 4294967295;
  k   int;
  n   int := length(b);
BEGIN
  b := detoast(b);
  SELECT array_agg(t.v ORDER BY t.i) INTO tab FROM crc32_table t;
  FOR k IN 0 .. n - 1 LOOP
    c := (c >> 8) # tab[((c # get_byte(b, k)) & 255) + 1];
  END LOOP;
  RETURN c # 4294967295;
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- Length, type, payload and CRC-32 for one PNG chunk.
CREATE FUNCTION png_chunk(typ text, data bytea) RETURNS bytea AS $$
  SELECT be32(length(data)) || body || be32(crc32(body))
  FROM (SELECT convert_to(typ, 'SQL_ASCII') || data) AS q(body)
$$ LANGUAGE sql STABLE PARALLEL SAFE;

-- Paeth predictor with distances reduced to |b-c|, |a-c| and |a+b-2c|.
CREATE FUNCTION paeth(a int, b int, c int) RETURNS int AS $$
  SELECT CASE WHEN abs(b - c) <= abs(a - c) AND abs(b - c) <= abs(a + b - 2 * c) THEN a
              WHEN abs(a - c) <= abs(a + b - 2 * c) THEN b
              ELSE c END
$$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Filtered scanlines from a table shaped (x, y, r, g, b).  p_filter 0..4
-- forces one filter, -2 chooses per scanline by residual magnitude, and -1
-- (default) compresses all-None and all-Sub at level 1 and keeps the shorter.
-- tbl is text because img is created at runtime.  Filters depend only on the
-- original pixels, so all five are computed set-based.
CREATE FUNCTION png_scanlines(tbl text, p_filter int DEFAULT -1) RETURNS bytea AS $$
DECLARE
  raw    bytea;
  none   bytea;
  sub    bytea;
  stride int;
BEGIN
  EXECUTE format('SELECT (max(x) + 1) * 3 FROM %s', tbl::regclass) INTO stride;
  IF stride IS NULL THEN
    RETURN ''::bytea;
  END IF;

  IF p_filter = -1 THEN
    none := png_scanlines(tbl, 0);
    sub  := png_scanlines(tbl, 1);
    IF length(deflate(sub, 1)) <= length(deflate(none, 1)) THEN
      RETURN sub;
    END IF;
    RETURN none;
  END IF;

  EXECUTE format($q$
    WITH b AS (
      SELECT y, x * 3 + ch.c AS i,
             CASE ch.c WHEN 0 THEN r WHEN 1 THEN g ELSE b END AS v
      FROM %1$s CROSS JOIN generate_series(0, 2) AS ch(c)
    ),
    nb AS (
      SELECT y, i, v,
             CASE WHEN i < 3 THEN 0
                  ELSE lag(v, 3) OVER wo END AS la,
             coalesce(lag(v, %2$s) OVER wo, 0) AS up,
             CASE WHEN i < 3 THEN 0
                  ELSE coalesce(lag(v, %3$s) OVER wo, 0) END AS ul
      FROM b
      WINDOW wo AS (ORDER BY y, i)
    ),
    f AS (
      SELECT y, i, v,
             (v - la + 256) %% 256                    AS f1,
             (v - up + 256) %% 256                    AS f2,
             (v - ((la + up) / 2) + 256) %% 256       AS f3,
             (v - paeth(la, up, ul) + 256) %% 256     AS f4
      FROM nb
    ),
    row AS (
      SELECT y,
             sum(least(v,  256 - v ))::bigint AS c0,
             sum(least(f1, 256 - f1))::bigint AS c1,
             sum(least(f2, 256 - f2))::bigint AS c2,
             sum(least(f3, 256 - f3))::bigint AS c3,
             sum(least(f4, 256 - f4))::bigint AS c4,
             string_agg(lpad(to_hex(v),  2, '0'), '' ORDER BY i) AS s0,
             string_agg(lpad(to_hex(f1), 2, '0'), '' ORDER BY i) AS s1,
             string_agg(lpad(to_hex(f2), 2, '0'), '' ORDER BY i) AS s2,
             string_agg(lpad(to_hex(f3), 2, '0'), '' ORDER BY i) AS s3,
             string_agg(lpad(to_hex(f4), 2, '0'), '' ORDER BY i) AS s4
      FROM f GROUP BY y
    )
    SELECT decode(string_agg(
             CASE ft WHEN 0 THEN '00' || s0 WHEN 1 THEN '01' || s1
                     WHEN 2 THEN '02' || s2 WHEN 3 THEN '03' || s3
                     ELSE '04' || s4 END, '' ORDER BY y), 'hex')
    FROM row
         CROSS JOIN LATERAL (
           SELECT CASE
             WHEN %4$s >= 0                       THEN %4$s
             WHEN c0 <= least(c1, c2, c3, c4)     THEN 0
             WHEN c1 <= least(c2, c3, c4)         THEN 1
             WHEN c2 <= least(c3, c4)             THEN 2
             WHEN c3 <= c4                        THEN 3
             ELSE                                      4 END) AS pick(ft)
  $q$, tbl::regclass, stride, stride + 3, p_filter) INTO raw;

  RETURN raw;
END $$ LANGUAGE plpgsql STABLE;

-- Reverse the five scanline filters.  Sequential because each predictor reads
-- bytes reconstructed earlier in the same pass.
CREATE FUNCTION png_unfilter(scanlines bytea, w int, h int) RETURNS bytea AS $$
DECLARE
  stride int := w * 3;
  out int[];
  y int; i int; ft int; base int; obase int;
  x int; la int; up int; ul int;
BEGIN
  scanlines := detoast(scanlines);
  IF length(scanlines) <> h * (stride + 1) THEN
    RAISE EXCEPTION 'scanlines are % bytes, expected % for %x%',
                    length(scanlines), h * (stride + 1), w, h;
  END IF;
  out := array_fill(0, ARRAY[h * stride]);

  FOR y IN 0 .. h - 1 LOOP
    base  := y * (stride + 1);
    obase := y * stride;
    ft    := get_byte(scanlines, base);
    IF ft > 4 THEN
      RAISE EXCEPTION 'scanline % has filter type %', y, ft;
    END IF;
    FOR i IN 0 .. stride - 1 LOOP
      x  := get_byte(scanlines, base + 1 + i);
      la := CASE WHEN i >= 3 THEN out[obase + i - 2] ELSE 0 END;
      up := CASE WHEN y > 0 THEN out[obase - stride + i + 1] ELSE 0 END;
      ul := CASE WHEN i >= 3 AND y > 0 THEN out[obase - stride + i - 2] ELSE 0 END;
      out[obase + i + 1] := (x + CASE ft
                                   WHEN 0 THEN 0
                                   WHEN 1 THEN la
                                   WHEN 2 THEN up
                                   WHEN 3 THEN (la + up) / 2
                                   ELSE paeth(la, up, ul) END) & 255;
    END LOOP;
  END LOOP;

  RETURN bytes_of(out, h * stride);
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- Write signature, IHDR (8-bit truecolour), one IDAT and IEND.
CREATE FUNCTION png_encode(w int, h int, scanlines bytea, level int DEFAULT 6)
RETURNS bytea AS $$
  SELECT '\x89504e470d0a1a0a'::bytea
      || png_chunk('IHDR', be32(w) || be32(h) || '\x0802000000'::bytea)
      || png_chunk('IDAT', zlib_deflate(scanlines, level))
      || png_chunk('IEND', ''::bytea)
$$ LANGUAGE sql STABLE PARALLEL SAFE;

-- Concatenate all IDAT payloads up to IEND.
CREATE FUNCTION png_idat(png bytea) RETURNS bytea AS $$
DECLARE
  n   int := length(png);
  p   int := 8;
  len int;
  typ text;
  acc bytea := ''::bytea;
BEGIN
  png := detoast(png);
  IF n < 8 OR substring(png FROM 1 FOR 8) <> '\x89504e470d0a1a0a'::bytea THEN
    RAISE EXCEPTION 'not a PNG';
  END IF;
  WHILE p + 8 <= n LOOP
    len := (get_byte(png, p)     << 24) | (get_byte(png, p + 1) << 16)
         | (get_byte(png, p + 2) <<  8) |  get_byte(png, p + 3);
    typ := convert_from(substring(png FROM p + 5 FOR 4), 'SQL_ASCII');
    IF typ = 'IDAT' THEN
      acc := acc || substring(png FROM p + 9 FOR len);
    ELSIF typ = 'IEND' THEN
      EXIT;
    END IF;
    p := p + 12 + len;
  END LOOP;
  RETURN acc;
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Read dimensions from the 33-byte header prefix without inflating.  Rejects
-- anything other than 8-bit truecolour, non-interlaced PNG.
CREATE FUNCTION png_size(png bytea, OUT w int, OUT h int) AS $$
DECLARE hdr bytea := substring(png FROM 1 FOR 33);
BEGIN
  IF substring(hdr FROM 1 FOR 8) <> '\x89504e470d0a1a0a'::bytea THEN
    RAISE EXCEPTION 'not a PNG';
  END IF;
  IF substring(hdr FROM 13 FOR 4) <> convert_to('IHDR', 'SQL_ASCII') THEN
    RAISE EXCEPTION 'first chunk is not IHDR';
  END IF;
  w := (get_byte(hdr, 16) << 24) | (get_byte(hdr, 17) << 16)
     | (get_byte(hdr, 18) <<  8) |  get_byte(hdr, 19);
  h := (get_byte(hdr, 20) << 24) | (get_byte(hdr, 21) << 16)
     | (get_byte(hdr, 22) <<  8) |  get_byte(hdr, 23);
  IF get_byte(hdr, 24) <> 8 OR get_byte(hdr, 25) <> 2 THEN
    RAISE EXCEPTION 'PNG is depth % colour type %, expected 8-bit truecolour',
                    get_byte(hdr, 24), get_byte(hdr, 25);
  END IF;
  IF get_byte(hdr, 28) <> 0 THEN
    RAISE EXCEPTION 'PNG is interlaced';
  END IF;
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Decoded RGB bytes, three per pixel, row by row.
CREATE FUNCTION png_raw(png bytea) RETURNS bytea AS $$
DECLARE sz record;
BEGIN
  SELECT * INTO sz FROM png_size(png);
  RETURN png_unfilter(zlib_inflate(png_idat(png)), sz.w, sz.h);
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- Decoded pixels shaped like img.  raw is a local so get_byte reads a
-- materialised value rather than resolving a TOAST pointer per call.
CREATE FUNCTION png_pixels(png bytea)
RETURNS TABLE (x int, y int, r int, g int, b int) AS $$
DECLARE
  sz  record;
  raw bytea;
BEGIN
  SELECT * INTO sz FROM png_size(png);
  raw := png_raw(png);
  RETURN QUERY
  SELECT (i % sz.w)::int, (i / sz.w)::int,
         get_byte(raw, i * 3), get_byte(raw, i * 3 + 1), get_byte(raw, i * 3 + 2)
  FROM generate_series(0, sz.w * sz.h - 1) AS g(i);
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;
