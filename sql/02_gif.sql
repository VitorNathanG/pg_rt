-- GIF encoder and decoder: palette construction, ordered dither, LZW and
-- GIF89a framing.  Palette and histogram state lives in session temp tables
-- gif_hist, gif_box, gif_pal, gif_map and gif_meta.

-- 8x8 ordered-dither matrix, values 0..63, built by recursive doubling.
CREATE TABLE gif_bayer (x int, y int, t int, PRIMARY KEY (y, x));

INSERT INTO gif_bayer (x, y, t)
WITH RECURSIVE m (n, x, y, t) AS (
    SELECT 1, 0, 0, 0
  UNION ALL
    SELECT n * 2, x + n * q.dx, y + n * q.dy, t * 4 + q.a
    FROM m CROSS JOIN (VALUES (0,0,0), (1,0,2), (0,1,3), (1,1,1)) AS q(dx, dy, a)
    WHERE n < 8
)
SELECT x, y, t FROM m WHERE n = 8;

-- Accumulated colour histogram.  A sequence adds every frame before choosing
-- one shared palette.
CREATE FUNCTION gif_hist_reset() RETURNS void AS $$
BEGIN
  IF to_regclass('pg_temp.gif_hist') IS NOT NULL THEN
    DROP TABLE gif_hist;
  END IF;
  CREATE TEMP TABLE gif_hist (r int, g int, b int, n bigint,
                              PRIMARY KEY (r, g, b));
END $$ LANGUAGE plpgsql;

-- Add one image table's colour counts to gif_hist.
CREATE FUNCTION gif_hist_add(tbl text) RETURNS bigint AS $$
DECLARE added bigint;
BEGIN
  IF to_regclass('pg_temp.gif_hist') IS NULL THEN
    PERFORM gif_hist_reset();
  END IF;
  EXECUTE format($q$
    INSERT INTO gif_hist (r, g, b, n)
    SELECT r, g, b, count(*) FROM %1$s GROUP BY r, g, b
    ON CONFLICT (r, g, b) DO UPDATE SET n = gif_hist.n + EXCLUDED.n
  $q$, tbl::regclass);
  GET DIAGNOSTICS added = ROW_COUNT;
  RETURN added;
END $$ LANGUAGE plpgsql;

-- Median cut in rounds.  Each round splits up to the remaining palette room,
-- ranked by population times longest colour extent; a box is cut along its
-- longest axis at the available cut closest to halving its population.
-- Rounds the request to a power of two in 2..256 and fills gif_pal and gif_meta.
CREATE FUNCTION gif_palette(p_colors int DEFAULT 256) RETURNS int AS $$
DECLARE
  target  int;
  boxes   int;
  live    int;
  nbox    int;
  room    int;
  entries int;
  mincode int;
  spread  float8;
BEGIN
  IF to_regclass('pg_temp.gif_hist') IS NULL THEN
    RAISE EXCEPTION 'no colour histogram: call gif_hist_add() first';
  END IF;

  target := 1 << greatest(1, least(8,
              floor(log(2.0, greatest(p_colors, 2)::numeric))::int));

  IF to_regclass('pg_temp.gif_box') IS NOT NULL THEN
    DROP TABLE gif_box;
  END IF;
  CREATE TEMP TABLE gif_box AS
  SELECT (row_number() OVER ())::int AS k, 0 AS box, r, g, b, n FROM gif_hist;

  LOOP
    SELECT count(*)::int, count(*) FILTER (WHERE c > 1)::int, max(box) + 1
      INTO boxes, live, nbox
    FROM (SELECT box, count(*) AS c FROM gif_box GROUP BY box) AS q;

    room := target - boxes;
    EXIT WHEN room <= 0 OR live = 0;

    UPDATE gif_box t SET box = p.nb
    FROM (
      SELECT k, box, rn,

             first_value(rn) OVER (
               PARTITION BY box
               ORDER BY CASE WHEN rn < cnt THEN abs(2 * run - tot) END
                        NULLS LAST, rn) AS cut
      FROM (
        SELECT k, box, ext,
               row_number() OVER w                  AS rn,
               count(*)     OVER (PARTITION BY box) AS cnt,
               sum(n)       OVER w                  AS run,
               sum(n)       OVER (PARTITION BY box) AS tot
        FROM (
          SELECT k, box, r, g, b, n, greatest(er, eg, eb) AS ext,
                 CASE WHEN er >= eg AND er >= eb THEN r
                      WHEN eg >= eb              THEN g
                      ELSE                            b END AS key
          FROM (
            SELECT k, box, r, g, b, n,
                   max(r) OVER p - min(r) OVER p AS er,
                   max(g) OVER p - min(g) OVER p AS eg,
                   max(b) OVER p - min(b) OVER p AS eb
            FROM gif_box
            WINDOW p AS (PARTITION BY box)
          ) AS extent
        ) AS axis
        WINDOW w AS (PARTITION BY box ORDER BY key, r, g, b
                     ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
      ) AS running
    ) AS c
    JOIN (
      SELECT z.box, nbox + (row_number() OVER (ORDER BY z.box))::int AS nb
      FROM (
        SELECT box, sum(n) * greatest(max(r) - min(r),
                                      max(g) - min(g),
                                      max(b) - min(b)) AS pri
        FROM gif_box GROUP BY box HAVING count(*) > 1
        ORDER BY pri DESC, box
        LIMIT room
      ) AS z
    ) AS p ON p.box = c.box
    WHERE t.k = c.k AND c.rn > c.cut;
  END LOOP;

  IF to_regclass('pg_temp.gif_pal') IS NOT NULL THEN
    DROP TABLE gif_pal;
  END IF;
  CREATE TEMP TABLE gif_pal AS
  SELECT (row_number() OVER (ORDER BY box) - 1)::int AS i,
         round(sum(r::float8 * n) / sum(n))::int AS r,
         round(sum(g::float8 * n) / sum(n))::int AS g,
         round(sum(b::float8 * n) / sum(n))::int AS b
  FROM gif_box GROUP BY box;
  ALTER TABLE gif_pal ADD PRIMARY KEY (i);

  SELECT count(*) INTO entries FROM gif_pal;
  mincode := greatest(2, ceil(log(2.0, greatest(entries, 2)::numeric))::int);

  IF to_regclass('pg_temp.gif_map') IS NOT NULL THEN
    DROP TABLE gif_map;
  END IF;
  -- Nearest-entry cache, filled on demand by gif_indices().
  CREATE TEMP TABLE gif_map (r int, g int, b int, i int, PRIMARY KEY (r, g, b));

  -- Half the mean distance from a palette entry to its nearest neighbour,
  -- the amplitude base for ordered dithering.
  SELECT coalesce(avg(sqrt(nn2)) / 2.0, 0.0) INTO spread
  FROM (SELECT min((p.r - q.r) * (p.r - q.r)
                 + (p.g - q.g) * (p.g - q.g)
                 + (p.b - q.b) * (p.b - q.b)) AS nn2
        FROM gif_pal p JOIN gif_pal q ON q.i <> p.i
        GROUP BY p.i) AS s;

  IF to_regclass('pg_temp.gif_meta') IS NOT NULL THEN
    DROP TABLE gif_meta;
  END IF;
  CREATE TEMP TABLE gif_meta AS
  SELECT entries AS entries, mincode AS mincode, spread AS spread;

  RETURN entries;
END $$ LANGUAGE plpgsql;

-- Nudge one channel by its ordered-dither cell and clamp to 0..255.
CREATE FUNCTION gif_dither(v int, t int, amp float8) RETURNS int
  AS $$ SELECT least(255, greatest(0, (v + ((t + 0.5) / 64.0 - 0.5) * amp)::int)) $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Map pixels to palette indices, row by row, one byte each.  p_dither scales
-- the palette spread (0 disables dither).  Only unseen colours pay the full
-- comparison against the palette; results stay in gif_map for later frames.
CREATE FUNCTION gif_indices(tbl text, p_dither float8 DEFAULT 0.0) RETURNS bytea AS $$
DECLARE
  amp float8;
  out bytea;
BEGIN
  SELECT spread * p_dither INTO amp FROM gif_meta;
  IF amp IS NULL THEN
    RAISE EXCEPTION 'no palette: call gif_palette() first';
  END IF;

  EXECUTE format($q$
    INSERT INTO gif_map (r, g, b, i)
    SELECT d.r, d.g, d.b,
           (min(((d.r - p.r) * (d.r - p.r)
               + (d.g - p.g) * (d.g - p.g)
               + (d.b - p.b) * (d.b - p.b)) * 256 + p.i) %% 256)::int

    FROM (SELECT dd.r, dd.g, dd.b
          FROM (SELECT DISTINCT gif_dither(t.r, bm.t, $1) AS r,
                                gif_dither(t.g, bm.t, $1) AS g,
                                gif_dither(t.b, bm.t, $1) AS b
                FROM %1$s t
                     JOIN gif_bayer bm ON bm.x = t.x %% 8 AND bm.y = t.y %% 8) AS dd
          -- Check the cache before the cross join so known colours are not paired
          -- with every palette entry.
          WHERE NOT EXISTS (SELECT 1 FROM gif_map m
                             WHERE m.r = dd.r AND m.g = dd.g AND m.b = dd.b)) AS d
         CROSS JOIN gif_pal p
    GROUP BY d.r, d.g, d.b
    ON CONFLICT (r, g, b) DO NOTHING
  $q$, tbl::regclass) USING amp;
  ANALYZE gif_map;

  EXECUTE format($q$
    SELECT coalesce(decode(string_agg(lpad(to_hex(m.i), 2, '0'), ''
                                      ORDER BY t.y, t.x), 'hex'), ''::bytea)
    FROM %1$s t
         JOIN gif_bayer bm ON bm.x = t.x %% 8 AND bm.y = t.y %% 8
         JOIN gif_map m ON m.r = gif_dither(t.r, bm.t, $1)
                       AND m.g = gif_dither(t.g, bm.t, $1)
                       AND m.b = gif_dither(t.b, bm.t, $1)
  $q$, tbl::regclass) INTO out USING amp;

  RETURN out;
END $$ LANGUAGE plpgsql;

-- GIF LZW encoder.  Codes are LSB-first at mincode + 1 bits.  The width grows
-- after assigning when nextc > 1 << bits; reaching 4096 emits a clear code.
-- The dictionary is direct-indexed with generation numbers.
CREATE FUNCTION gif_lzw(data bytea, mincode int) RETURNS bytea AS $$
DECLARE
  n      int := length(data);
  clearc int := 1 << mincode;
  eoic   int := (1 << mincode) + 1;
  nextc  int;
  bits   int;
  dict   int[];
  gen    int := 1;
  key    int; v int; pfx int; k int; i int;
  out    int[]; outn int := 0;
  bitbuf bigint := 0; bitcnt int := 0;
BEGIN
  IF mincode < 2 OR mincode > 8 THEN
    RAISE EXCEPTION 'LZW minimum code size % is outside 2..8', mincode;
  END IF;
  data := detoast(data);
  out  := array_fill(0, ARRAY[greatest(1024, n)]);

  nextc := clearc + 2;
  bits  := mincode + 1;

  bitbuf := clearc::bigint;
  bitcnt := bits;

  IF n > 0 THEN
    dict := array_fill(0, ARRAY[1 << 20]);
    pfx  := get_byte(data, 0);

    FOR i IN 1 .. n - 1 LOOP
      k   := get_byte(data, i);
      key := pfx * 256 + k;
      v   := dict[key + 1];
      IF v >> 12 = gen THEN
        pfx := v & 4095;
      ELSE

        bitbuf := bitbuf | (pfx::bigint << bitcnt);
        bitcnt := bitcnt + bits;
        WHILE bitcnt >= 8 LOOP
          outn := outn + 1; out[outn] := (bitbuf & 255)::int;
          bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
        END LOOP;

        dict[key + 1] := gen * 4096 + nextc;
        nextc := nextc + 1;
        -- Encoder width rule: widen after assigning the code that no longer fits.
        IF nextc > (1 << bits) AND bits < 12 THEN
          bits := bits + 1;
        END IF;

        IF nextc = 4096 THEN
          bitbuf := bitbuf | (clearc::bigint << bitcnt);
          bitcnt := bitcnt + bits;
          WHILE bitcnt >= 8 LOOP
            outn := outn + 1; out[outn] := (bitbuf & 255)::int;
            bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
          END LOOP;
          gen   := gen + 1;
          nextc := clearc + 2;
          bits  := mincode + 1;
        END IF;

        pfx := k;
      END IF;
    END LOOP;

    bitbuf := bitbuf | (pfx::bigint << bitcnt);
    bitcnt := bitcnt + bits;
    WHILE bitcnt >= 8 LOOP
      outn := outn + 1; out[outn] := (bitbuf & 255)::int;
      bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
    END LOOP;
  END IF;

  bitbuf := bitbuf | (eoic::bigint << bitcnt);
  bitcnt := bitcnt + bits;
  WHILE bitcnt > 0 LOOP
    outn := outn + 1; out[outn] := (bitbuf & 255)::int;
    bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
  END LOOP;

  RETURN bytes_of(out, outn);
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- GIF LZW decoder.  The width grows before reading when nextc reaches
-- 1 << bits, one entry behind the encoder.  Code = nextc reconstructs the
-- previous string plus its first byte.  Strings are rebuilt through a stack.
CREATE FUNCTION gif_unlzw(data bytea, mincode int) RETURNS bytea AS $$
DECLARE
  n      int := length(data);
  clearc int := 1 << mincode;
  eoic   int := (1 << mincode) + 1;
  nextc  int;
  bits   int;
  pre    int[]; suf int[];
  stack  int[]; sp int;
  out    int[]; outn int := 0;
  bitbuf bigint := 0; bitcnt int := 0;
  p      int := 0;
  code   int; prev int := -1; fst int; pfst int := -1; t int;
BEGIN
  data := detoast(data);
  out  := array_fill(0, ARRAY[greatest(1024, n * 2)]);
  pre  := array_fill(0, ARRAY[4096]);
  suf  := array_fill(0, ARRAY[4096]);
  stack := array_fill(0, ARRAY[4096]);

  nextc := clearc + 2;
  bits  := mincode + 1;

  LOOP
    IF nextc >= (1 << bits) AND bits < 12 THEN
      bits := bits + 1;
    END IF;
    WHILE bitcnt < bits AND p < n LOOP
      bitbuf := bitbuf | (get_byte(data, p)::bigint << bitcnt);
      p := p + 1; bitcnt := bitcnt + 8;
    END LOOP;
    EXIT WHEN bitcnt < bits;
    code   := (bitbuf & ((1::bigint << bits) - 1))::int;
    bitbuf := bitbuf >> bits;
    bitcnt := bitcnt - bits;

    EXIT WHEN code = eoic;

    IF code = clearc THEN
      nextc := clearc + 2;
      bits  := mincode + 1;
      prev  := -1;
      CONTINUE;
    END IF;

    IF prev = -1 THEN
      IF code >= clearc THEN
        RAISE EXCEPTION 'LZW stream opens with code %, which names nothing', code;
      END IF;
      outn := outn + 1; out[outn] := code;
      prev := code; pfst := code;
      CONTINUE;
    END IF;

    sp := 0;
    IF code = nextc THEN

      sp := sp + 1; stack[sp] := pfst;
      t  := prev;
    ELSIF code < nextc THEN
      t := code;
    ELSE
      RAISE EXCEPTION 'LZW code % is past the dictionary (% entries)', code, nextc;
    END IF;

    WHILE t >= clearc LOOP
      sp := sp + 1; stack[sp] := suf[t + 1];
      t  := pre[t + 1];
    END LOOP;
    fst := t;
    sp := sp + 1; stack[sp] := t;

    WHILE sp > 0 LOOP
      outn := outn + 1; out[outn] := stack[sp];
      sp := sp - 1;
    END LOOP;

    IF nextc < 4096 THEN
      pre[nextc + 1] := prev;
      suf[nextc + 1] := fst;
      nextc := nextc + 1;
    END IF;
    prev := code; pfst := fst;
  END LOOP;

  RETURN bytes_of(out, outn);
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- GIF sub-blocks: runs of at most 255 bytes with a length byte and a final
-- zero terminator.
CREATE FUNCTION gif_blocks(data bytea) RETURNS bytea AS $$
  WITH d AS MATERIALIZED (SELECT detoast(data) AS raw)
  SELECT coalesce(
           string_agg(set_byte('\x00'::bytea, 0, least(255, length(d.raw) - i))
                      || substring(d.raw FROM i + 1 FOR 255), '' ORDER BY i),
           ''::bytea) || '\x00'::bytea
  FROM d LEFT JOIN generate_series(0, length(data) - 1, 255) AS g(i) ON true
$$ LANGUAGE sql STABLE PARALLEL SAFE;

-- One image payload: minimum code size byte followed by LZW data in blocks.
CREATE FUNCTION gif_image(indices bytea) RETURNS bytea AS $$
DECLARE mincode int;
BEGIN
  SELECT m.mincode INTO mincode FROM gif_meta m;
  IF mincode IS NULL THEN
    RAISE EXCEPTION 'no palette: call gif_palette() first';
  END IF;
  RETURN set_byte('\x00'::bytea, 0, mincode)
      || gif_blocks(gif_lzw(indices, mincode));
END $$ LANGUAGE plpgsql;

-- GIF89a container.  images are gif_image() payloads, delays are in
-- centiseconds, p_loop = 0 loops forever.  Uses one global colour table padded
-- to a power of two with black, full-screen opaque frames and disposal 1.
-- The Netscape looping block is written only for more than one frame.
CREATE FUNCTION gif_encode(w int, h int, images bytea[],
                           delays int[] DEFAULT NULL, p_loop int DEFAULT 0)
RETURNS bytea AS $$
DECLARE
  entries int;
  mincode int;
  gctn    int;
  gct     bytea;
  body    bytea;
  nf      int := coalesce(array_length(images, 1), 0);
BEGIN
  SELECT m.entries, m.mincode INTO entries, mincode FROM gif_meta m;
  IF entries IS NULL THEN
    RAISE EXCEPTION 'no palette: call gif_palette() first';
  END IF;
  IF nf = 0 THEN
    RAISE EXCEPTION 'a GIF needs at least one image';
  END IF;

  gctn := 1 << mincode;
  SELECT string_agg(coalesce(decode(lpad(to_hex(p.r), 2, '0')
                                 || lpad(to_hex(p.g), 2, '0')
                                 || lpad(to_hex(p.b), 2, '0'), 'hex'),
                             '\x000000'::bytea), '' ORDER BY s.i)
    INTO gct
  FROM generate_series(0, gctn - 1) AS s(i) LEFT JOIN gif_pal p ON p.i = s.i;

  SELECT string_agg(

           -- Graphic Control Extension (packed byte 0x04: disposal 1, no transparency)
           -- and Image Descriptor for each frame.
           '\x21f904'::bytea || '\x04'::bytea
             || le16(coalesce(delays[k], 0)) || '\x0000'::bytea

           || '\x2c'::bytea || le16(0) || le16(0) || le16(w) || le16(h)
             || '\x00'::bytea
           || images[k], '' ORDER BY k)
    INTO body
  FROM generate_series(1, nf) AS g(k);

  RETURN convert_to('GIF89a', 'SQL_ASCII')

      || le16(w) || le16(h)
      || set_byte('\x00'::bytea, 0, 240 + mincode - 1) || '\x0000'::bytea
      || gct
      || CASE WHEN nf > 1
              THEN '\x21ff0b'::bytea || convert_to('NETSCAPE2.0', 'SQL_ASCII')
                   || '\x0301'::bytea || le16(p_loop) || '\x00'::bytea
              ELSE ''::bytea END
      || body
      || '\x3b'::bytea;
END $$ LANGUAGE plpgsql;

-- Single image start to finish: histogram, palette, indices, GIF.  Sequences
-- use frames_gif() to share one palette across frames.
CREATE FUNCTION gif_of(tbl text, p_colors int DEFAULT 256,
                       p_dither float8 DEFAULT 0.0) RETURNS bytea AS $$
DECLARE w int; h int;
BEGIN
  EXECUTE format('SELECT max(x) + 1, max(y) + 1 FROM %s', tbl::regclass)
    INTO w, h;
  IF w IS NULL THEN
    RAISE EXCEPTION 'nothing to encode: % is empty', tbl;
  END IF;

  PERFORM gif_hist_reset();
  PERFORM gif_hist_add(tbl);
  PERFORM gif_palette(p_colors);

  RETURN gif_encode(w, h, ARRAY[gif_image(gif_indices(tbl, p_dither))]);
END $$ LANGUAGE plpgsql;
