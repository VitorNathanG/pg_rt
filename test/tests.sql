-- ---------------------------------------------------------------------------
-- Checks for the parts that are easy to get subtly wrong and hard to see:
-- the byte-level encoders and the optics.  A wrong Fresnel term still renders
-- a plausible picture, so the physics is checked against closed forms rather
-- than against how the output looks.
-- ---------------------------------------------------------------------------

\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned

CREATE OR REPLACE FUNCTION ok(cond boolean, label text) RETURNS text
  AS $$ SELECT CASE WHEN cond THEN 'pass  ' ELSE 'FAIL  ' END || label $$
  LANGUAGE sql;

CREATE OR REPLACE FUNCTION near(a float8, b float8, tol float8 DEFAULT 1e-9) RETURNS boolean
  AS $$ SELECT a IS NOT NULL AND b IS NOT NULL AND abs(a - b) <= tol $$
  LANGUAGE sql;

-- The verbose plan of a query, as one string.  Inlining leaves no trace in the
-- shape of a plan, but it does leave one in the expressions: a function that
-- folded into its caller stops appearing by name in the Output line.
CREATE OR REPLACE FUNCTION plan_of(q text) RETURNS text AS $$
DECLARE r text; acc text := '';
BEGIN
  FOR r IN EXECUTE 'EXPLAIN (VERBOSE, COSTS OFF) ' || q LOOP
    acc := acc || r || E'\n';
  END LOOP;
  RETURN acc;
END $$ LANGUAGE plpgsql;

-- For checking that bad input is refused rather than quietly accepted.  The
-- failed statement rolls back to this block, so nothing it wrote survives.
CREATE OR REPLACE FUNCTION raises(stmt text) RETURNS boolean AS $$
BEGIN
  EXECUTE stmt;
  RETURN false;
EXCEPTION WHEN others THEN RETURN true;
END $$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION raises_matching(stmt text, pattern text) RETURNS boolean AS $$
BEGIN
  EXECUTE stmt;
  RETURN false;
EXCEPTION WHEN others THEN RETURN SQLERRM ~ pattern;
END $$ LANGUAGE plpgsql;

-- The default scene's materials, by name.  The optics used to be checked
-- against global constants; now they are properties of a row, so the tests
-- read the same row the renderer does.
CREATE OR REPLACE FUNCTION m_glass() RETURNS material
  AS $$ SELECT * FROM material WHERE name = 'crown-glass' $$ LANGUAGE sql STABLE;
CREATE OR REPLACE FUNCTION m_metal() RETURNS material
  AS $$ SELECT * FROM material WHERE name = 'chrome' $$ LANGUAGE sql STABLE;
CREATE OR REPLACE FUNCTION m_floor() RETURNS material
  AS $$ SELECT * FROM material WHERE name = 'checker-tile' $$ LANGUAGE sql STABLE;
CREATE OR REPLACE FUNCTION l_key() RETURNS light
  AS $$ SELECT * FROM light WHERE name = 'key' $$ LANGUAGE sql STABLE;

-- The same light as a point, for the handful of checks that are about a point
-- specifically.  The default scene's key is a panel, so l_key() carries an
-- extent, a facing and a sample count, and a check that wants to say something
-- about a light with none of those has to say which light it means.
CREATE OR REPLACE FUNCTION l_pt() RETURNS light AS $$
  SELECT ROW(1, 'pt', v3(5.2, 4.6, -2.4), v3(1.00, 0.96, 0.88), 125.0,
             22.0, 420.0, v3_unit(v3(5.2, 4.6, -2.4)),
             v3(0,0,0), v3(0,0,0), 1, NULL)::light
$$ LANGUAGE sql IMMUTABLE;

-- A hit on the glass block and one on the metal ball, straight down onto the
-- top of each, so the transport checks have real geometry underneath them.
CREATE OR REPLACE FUNCTION h_glass() RETURNS hit
  AS $$ SELECT scene_hit(v3(1.35, 6.0, 0.55), v3(0,-1,0)) $$ LANGUAGE sql STABLE;
CREATE OR REPLACE FUNCTION h_metal() RETURNS hit
  AS $$ SELECT scene_hit(v3(-1.15, 6.0, -0.20), v3(0,-1,0)) $$ LANGUAGE sql STABLE;

\echo == encoders ==

SELECT ok(crc32('123456789'::bytea) = x'cbf43926'::bigint,
          'CRC-32 matches the standard check vector');
SELECT ok(crc32(''::bytea) = 0, 'CRC-32 of the empty string is 0');
SELECT ok(adler32('Wikipedia'::bytea) = x'11e60398'::bigint,
          'Adler-32 matches the standard check vector');
SELECT ok(adler32(''::bytea) = 1, 'Adler-32 of the empty string is 1');

-- The closed-form Adler-32 must agree with the definition on a long buffer,
-- where the deferred modulo has the most room to go wrong.
SELECT ok(adler32(b) = (
            WITH RECURSIVE step(i, a, s) AS (
              SELECT 0, 1::bigint, 0::bigint
              UNION ALL
              SELECT i + 1, (a + get_byte(b, i)) % 65521,
                            (s + (a + get_byte(b, i)) % 65521) % 65521
              FROM step WHERE i < length(b)
            )
            SELECT a | (s << 16) FROM step ORDER BY i DESC LIMIT 1),
          'Adler-32 closed form agrees with the iterative definition')
FROM (SELECT decode(string_agg(lpad(to_hex((g * 37 + 11) % 256), 2, '0'), ''), 'hex')
      FROM generate_series(1, 2000) g) AS q(b);

-- Every DEFLATE stored block must carry LEN and its one's complement.
SELECT ok(get_byte(z, 2) = 1
          AND get_byte(z, 3) + get_byte(z, 4) * 256
              + get_byte(z, 5) + get_byte(z, 6) * 256 = 65535,
          'DEFLATE stored block header has LEN = ~NLEN')
FROM (SELECT zlib_stored(decode(repeat('a5', 300), 'hex'))) AS q(z);

SELECT ok(substring(p FROM 1 FOR 8) = '\x89504e470d0a1a0a'::bytea, 'PNG signature')
FROM (SELECT png_encode(2, 2, decode('00' || repeat('ff0000', 2)
                                  || '00' || repeat('0000ff', 2), 'hex'))) AS q(p);

SELECT ok(substring(p FROM 13 FOR 4) = 'IHDR'::bytea
          AND substring(p FROM length(p) - 7 FOR 4) = 'IEND'::bytea,
          'PNG begins with IHDR and ends with IEND')
FROM (SELECT png_encode(2, 2, decode('00' || repeat('ff0000', 2)
                                  || '00' || repeat('0000ff', 2), 'hex'))) AS q(p);

\echo
\echo == deflate ==

-- Four streams produced by a real zlib, decoded here.
--
-- These are the only checks in the file with an oracle outside this repository,
-- and that is the whole point of them.  Everything else about the codec is
-- verified by compressing and then decompressing, which passes just as happily
-- when the encoder and the decoder are wrong in the same direction -- a
-- mirrored bit order, a mis-numbered code table.  A byte string this
-- repository did not produce cannot agree with a private mistake.
SELECT ok(inflate('\x2bc94855282ccd4cce56482aca2fcf5348cbaf50c82acd2d2856c82f4b2d5228014ae72456552aa4e4a75b8379e88a8b7352530b8af500'::bytea)
          = convert_to('the quick brown fox jumps over the lazy dog; '
                    || 'the quick brown fox sleeps.', 'SQL_ASCII'),
          'inflate reads a dynamic-Huffman block written by zlib');
SELECT ok(inflate('\x4b4c048224100000'::bytea) = 'aaaaabbbbb'::bytea,
          'inflate reads a fixed-Huffman block written by zlib');
SELECT ok(inflate('\x010400fbff00010203'::bytea) = '\x00010203'::bytea,
          'inflate reads a stored block written by zlib');
SELECT ok(zlib_inflate('\x78da0bc82f2e492f4a0d0ef4010015f403d5'::bytea) = 'PostgreSQL'::bytea,
          'zlib_inflate reads a real zlib stream, checksum and all');

-- Every level must round-trip every shape.  The shapes are chosen for the
-- branches they reach rather than for variety: an empty and a one-byte buffer
-- for the degenerate trees, a long run for the 258-byte match cap, prose for
-- ordinary matching, zeroes for a single dominant symbol, and md5 output for
-- input with nothing in it to find.
SELECT ok(bool_and(inflate(deflate(b, lvl)) = b),
          'deflate round-trips through inflate at every level')
FROM (VALUES (''::bytea), ('A'::bytea), ('AB'::bytea),
             (decode(repeat('61', 1000), 'hex')),
             (convert_to(repeat('the quick brown fox jumps over the lazy dog. ', 50),
                         'SQL_ASCII')),
             (decode(repeat('00', 5000), 'hex')),
             ((SELECT decode(string_agg(md5(g::text), ''), 'hex')
               FROM generate_series(1, 500) AS g))) AS v(b),
     generate_series(0, 9) AS lvl;

SELECT ok(bool_and(zlib_inflate(zlib_deflate(b, lvl)) = b),
          'the zlib wrapper round-trips at every level')
FROM (VALUES (''::bytea), ('A'::bytea),
             (convert_to(repeat('abcabcabd', 200), 'SQL_ASCII'))) AS v(b),
     generate_series(0, 9) AS lvl;

SELECT ok(length(deflate(convert_to(repeat('the quick brown fox. ', 400), 'SQL_ASCII'), 6)) * 20
          < 8400,
          'a repetitive buffer compresses by more than 20x');

-- 20000 bytes of one value is 77 matches at the 258-byte cap, and 258 is the
-- length that has its own code.  Reaching it the other way -- code 284 with
-- all five extra bits set -- also decodes to 258, so nothing round-trips
-- differently and only the size says which was used: 37 bytes against 85.
SELECT ok(length(deflate(decode(repeat('61', 20000), 'hex'), 6)) < 50,
          'the longest match uses length code 285 rather than 284 plus extra bits');

-- The property the block chooser exists to guarantee, and the one that caught
-- the cost model leaving out extra bits: incompressible input must never come
-- back bigger than a stored block, however tempting the Huffman estimate
-- looks.  70000 bytes also puts it over the 65535 stored-block limit, so the
-- multi-block path is on the same check.
SELECT ok(length(deflate(b, 6)) <= length(b) + 5 * (length(b) / 65535 + 1),
          'incompressible input never grows past a stored block')
FROM (SELECT decode(string_agg(md5(g::text), ''), 'hex')
      FROM generate_series(1, 4375) AS g) AS q(b);

-- Twenty symbols with Fibonacci frequencies, shuffled by md5 so the match
-- finder has nothing to collapse.  That distribution wants a 19-deep tree and
-- DEFLATE allows 15, so this is the input that makes the cap load-bearing
-- rather than theoretical -- and it has to reach the encoder through deflate()
-- itself, because a tree deep enough to be illegal is emitted as a legal-
-- looking stream that decodes to rubbish.
SELECT ok(inflate(deflate(v, 6)) = v AND length(deflate(v, 6)) < length(v),
          'a distribution that wants codes longer than 15 bits still round-trips')
FROM (WITH RECURSIVE fib(i, a, b) AS (
        SELECT 0, 1::bigint, 1::bigint
        UNION ALL SELECT i + 1, b, a + b FROM fib WHERE i < 19)
      SELECT decode(string_agg(lpad(to_hex(i), 2, '0'), ''
                               ORDER BY md5((i * 99991 + k)::text)), 'hex')
      FROM fib, generate_series(1, a) AS k) AS q(v);

-- The far edge of the window, from both sides.  A 64-byte block is repeated at
-- distance 32768, which is the largest DEFLATE can encode, and again at 32769,
-- which it cannot.  The first must be found and the second must be passed over
-- -- and getting the boundary wrong by one is not a missed byte of ratio, it
-- is a distance with no code to write it in.
SELECT ok(bool_and(inflate(d) = v)
          AND bool_or(gap = 32768 AND length(d) < length(v))
          AND bool_or(gap = 32769 AND length(d) > length(v)),
          'a match at distance 32768 is used and one at 32769 is not')
FROM (SELECT gap, p || substring(fill FROM 1 FOR gap - 64) || p
      FROM generate_series(32768, 32769) AS gap,
           (SELECT decode(string_agg(md5((g * 7)::text), ''), 'hex')
            FROM generate_series(1, 4) AS g) AS a(p),
           (SELECT decode(string_agg(md5((g * 13 + 1)::text), ''), 'hex')
            FROM generate_series(1, 2100) AS g) AS b(fill)) AS q(gap, v),
     LATERAL (SELECT deflate(v, 6)) AS z(d);

-- Reading a bytea out of a table is the case that goes quadratic if anyone
-- forgets to detoast: the argument arrives as a pointer, and `get_byte`
-- resolves it again on every call.  The timeout is what makes this a test
-- rather than a comment, because both answers are *correct* and only one of
-- them finishes -- 1.6 s here against about two minutes without, on 512 kB.
-- The gap is wide enough that the threshold is not delicate.
-- Both columns are stored, so both directions are exercised against a pointer
-- rather than against a value that happens to still be in memory.
CREATE TEMP TABLE toasty AS
SELECT b, deflate(b, 6) AS z
FROM (SELECT decode(string_agg(md5(s.g::text), ''), 'hex')
      FROM generate_series(1, 32768) AS s(g)) AS q(b);

SET statement_timeout = '20s';
SELECT ok(deflate((SELECT b FROM toasty), 6) = (SELECT z FROM toasty)
          AND inflate((SELECT z FROM toasty)) = (SELECT b FROM toasty)
          AND adler32((SELECT b FROM toasty)) > 0
          AND crc32((SELECT b FROM toasty)) > 0,
          'a bytea read from a table is read once, not once per byte');
RESET statement_timeout;

SELECT ok(raises($$SELECT zlib_inflate('\x78da0bc82f2e492f4a0d0ef4010015f403d6'::bytea)$$),
          'zlib_inflate rejects a stream whose Adler-32 does not match');
SELECT ok(raises($$SELECT zlib_inflate('\x0000'::bytea)$$),
          'zlib_inflate rejects a header that is not deflate');
SELECT ok(raises($$SELECT inflate('\x07'::bytea)$$),
          'inflate rejects the reserved block type');

-- A stored block repeats its length inverted, and that is the only integrity
-- check DEFLATE has before the zlib trailer.  The same block with the last
-- NLEN byte changed from ff to fe still has a length that looks perfectly
-- reasonable, so a decoder that skips the comparison copies four bytes and
-- reports success.
SELECT ok(inflate('\x010400fbff00010203'::bytea) = '\x00010203'::bytea
          AND raises($$SELECT inflate('\x010400fbfe00010203'::bytea)$$),
          'inflate rejects a stored block whose NLEN is not ~LEN');

-- Kraft equality: a prefix code is complete exactly when its lengths use up
-- all the code space.  Short of decoding something, this is the strongest
-- statement that can be made about a set of code lengths, and it fails for
-- every off-by-one a tree builder can make.  The sum is exact in float8 --
-- every term is a power of two no smaller than 2^-15.
SELECT ok(sum(2.0 ^ (-len)) = 1.0, 'huff_lengths produces a complete code')
FROM unnest(huff_lengths((SELECT array_agg((g * 37 + 11) % 97 + 1)
                          FROM generate_series(1, 286) AS g))) AS u(len)
WHERE len > 0;

-- Fibonacci weights are the worst case for tree depth -- each merge is only
-- just heavier than the next leaf -- so 40 of them build a 39-deep tree that
-- DEFLATE cannot express.  The cap has to bite here, and the result has to
-- still be a complete code.
SELECT ok(max(len) <= 15 AND sum(2.0 ^ (-len)) = 1.0,
          'code lengths stay within 15 bits on a Fibonacci-shaped distribution')
FROM (WITH RECURSIVE fib(i, a, b) AS (
        SELECT 1, 1::bigint, 1::bigint
        UNION ALL SELECT i + 1, b, a + b FROM fib WHERE i < 40)
      SELECT unnest(huff_lengths((SELECT array_agg(a ORDER BY i) FROM fib)))) AS u(len)
WHERE len > 0;

-- The decoder walks `sym` in canonical order and uses `cnt` to know where each
-- length's run ends, so those two have to agree with each other and with the
-- lengths: every used symbol listed exactly once, sorted by length, and
-- counted.  A symbol dropped or transposed here decodes into plausible
-- rubbish rather than failing.
SELECT ok(array_length(t.sym, 1) = (SELECT count(*) FROM unnest(q.lens) AS x(v) WHERE v > 0)
          AND (SELECT sum(c) FROM unnest(t.cnt) AS u(c)) = array_length(t.sym, 1)
          AND (SELECT bool_and(q.lens[t.sym[i] + 1] <= q.lens[t.sym[i + 1] + 1])
               FROM generate_series(1, array_length(t.sym, 1) - 1) AS i),
          'huff_decode_table lists every used symbol once, in canonical order')
FROM (SELECT array_agg((g * 37 + 11) % 9 + (g % 4) ORDER BY g)
      FROM generate_series(1, 100) AS g) AS q(lens),
     LATERAL huff_decode_table(q.lens) AS t;

\echo
\echo == png filters ==

-- The Paeth predictor picks whichever neighbour is closest to the linear
-- estimate a + b - c.  The three cases have to be checked separately because
-- the cancelled form this file uses -- |b-c|, |a-c|, |a+b-2c| -- shares no
-- subexpression with the definition it replaces.
SELECT ok(paeth(10, 20, 30) = 10, 'Paeth picks left when it is nearest');
SELECT ok(paeth(0, 100, 0) = 100, 'Paeth picks above');
SELECT ok(paeth(100, 0, 50) = 50, 'Paeth picks upper-left');
SELECT ok(paeth(7, 7, 7) = 7, 'Paeth on three equal neighbours is that value');

\echo
\echo == png decoding ==

-- Reading a PNG back exercises the three pieces that had never been run in
-- this direction -- png_idat, zlib_inflate, png_unfilter -- and a mistake in
-- any of them produces pixels rather than an error.  So the check is an
-- identity against the table the PNG was made from, not a plausibility test.
CREATE TEMP TABLE t_img AS
SELECT x, y, (x * 7 + y * 3) % 256 AS r, (x * x + y) % 256 AS g,
       (x + y * y * 5) % 256 AS b
FROM generate_series(0, 23) AS gx(x), generate_series(0, 17) AS gy(y);

SELECT ok(w = 24 AND h = 18, 'png_size reads the dimensions out of IHDR')
FROM png_size(png_encode(24, 18, png_scanlines('t_img')));

SELECT ok(length(png_raw(png_encode(24, 18, png_scanlines('t_img')))) = 24 * 18 * 3,
          'png_raw returns three bytes a pixel');

SELECT ok(count(*) = 0, 'a PNG decodes back to exactly the pixels it was made from')
FROM png_pixels(png_encode(24, 18, png_scanlines('t_img'))) AS d
     FULL JOIN t_img i ON i.x = d.x AND i.y = d.y
WHERE d.r IS DISTINCT FROM i.r OR d.g IS DISTINCT FROM i.g
   OR d.b IS DISTINCT FROM i.b;

-- The same, through every filter, because the decoder undoes all five and only
-- the one the encoder happened to choose is covered above.
SELECT ok(bool_and(png_raw(png_encode(24, 18, png_scanlines('t_img', f)))
                   = png_raw(png_encode(24, 18, png_scanlines('t_img', 0)))),
          'all five scanline filters reconstruct the same pixels')
FROM generate_series(0, 4) AS g(f);

SELECT ok(raises($$SELECT png_size('\x00010203'::bytea)$$),
          'something that is not a PNG is refused rather than decoded');

\echo
\echo == gif ==

-- ## The codec
--
-- A hand-derived vector, because a round trip only proves the two halves agree
-- with each other.  Six copies of byte 1 at a minimum code size of 2 emit the
-- codes 4 (clear), 1, 6, 7, 5 (end), all three bits wide, packed
-- least-significant-bit first: 0x8c 0x5f.
SELECT ok(gif_lzw('\x010101010101'::bytea, 2) = '\x8c5f'::bytea,
          'LZW emits the bytes worked out by hand from the format');

-- Round trips at every legal code size and past the point where the dictionary
-- fills and has to be cleared.  Code-width growth is the mistake this catches:
-- an encoder that widens one code early or late produces a stream that decodes
-- into plausible rubbish rather than failing.
SELECT ok(bool_and(gif_unlzw(gif_lzw(b, mc), mc) = b),
          'LZW round trips at every minimum code size')
FROM generate_series(2, 8) AS m(mc),
     LATERAL (SELECT decode(string_agg(lpad(to_hex(i % (1 << mc)), 2, '0'), ''), 'hex')
              FROM generate_series(1, 9000) AS g(i)) AS q(b);

-- Long, and deliberately incompressible: a stream with no repeated pairs
-- invents a dictionary entry per byte, so this fills all 4096 and clears them
-- dozens of times.  It is also the case where LZW comes out larger than it went
-- in, which is legal and worth having pass through unharmed.
SELECT ok(gif_unlzw(gif_lzw(b, 8), 8) = b AND length(gif_lzw(b, 8)) > length(b),
          'LZW round trips input long enough to fill and reset the dictionary')
FROM (SELECT decode(string_agg(md5(g::text), ''), 'hex')
      FROM generate_series(1, 7500) AS g) AS q(b);

SELECT ok(gif_unlzw(gif_lzw(''::bytea, 8), 8) = ''::bytea,
          'an empty image is a clear and an end code');

SELECT ok(raises($$SELECT gif_lzw('\x00'::bytea, 1)$$),
          'a minimum code size below 2 is refused');

-- Sub-blocks: runs of 255 with their own length byte, and a zero to finish.
SELECT ok(length(gif_blocks(b)) = 604
      AND get_byte(gif_blocks(b), 0)   = 255
      AND get_byte(gif_blocks(b), 256) = 255
      AND get_byte(gif_blocks(b), 512) = 90
      AND get_byte(gif_blocks(b), 603) = 0,
          'sub-block framing splits at 255 and terminates')
FROM (SELECT decode(repeat('aa', 600), 'hex')) AS q(b);

SELECT ok(gif_blocks(''::bytea) = '\x00'::bytea,
          'no data is still a terminator');

-- ## The quantiser
--
-- An image with few enough colours to fit the palette must come back exactly.
-- This is the check that the whole chain -- histogram, median cut, weighted
-- means, nearest-entry lookup -- is lossless when it has no reason not to be,
-- and it is worth more than a tolerance because the failure modes here (a
-- dropped box, a wrong mean, an off-by-one index) all survive a tolerance.
CREATE TEMP TABLE t_four AS
SELECT x, y,
       CASE WHEN x < 8 AND y < 8 THEN 255 WHEN x < 8 THEN 0
            WHEN y < 8 THEN 17 ELSE 200 END AS r,
       CASE WHEN x < 8 AND y < 8 THEN 0   WHEN x < 8 THEN 128
            WHEN y < 8 THEN 240 ELSE 200 END AS g,
       CASE WHEN x < 8 AND y < 8 THEN 0   WHEN x < 8 THEN 64
            WHEN y < 8 THEN 9 ELSE 200 END AS b
FROM generate_series(0, 15) AS gx(x), generate_series(0, 15) AS gy(y);

SELECT gif_hist_reset();
SELECT gif_hist_add('t_four');
SELECT ok((SELECT count(*) FROM gif_hist) = 4
      AND (SELECT sum(n) FROM gif_hist) = 256,
          'the histogram is one row a colour and accounts for every pixel');

SELECT ok(gif_palette(256) = 4,
          'a four-colour image needs four palette entries, not 256');

SELECT ok(count(*) = 4, 'and they are that image''s colours, exactly')
FROM gif_pal p JOIN (SELECT DISTINCT r, g, b FROM t_four) s
  ON s.r = p.r AND s.g = p.g AND s.b = p.b;

SELECT ok(bool_and(p.r = t.r AND p.g = t.g AND p.b = t.b) AND count(*) = 256,
          'with no dither every pixel maps back to its own colour')
FROM (SELECT gs AS k, get_byte(gif_indices('t_four', 0.0), gs) AS i
      FROM generate_series(0, 255) AS gs) AS ix
     JOIN gif_pal p ON p.i = ix.i
     JOIN t_four t ON t.x = ix.k % 16 AND t.y = ix.k / 16;

-- A colour table is a power of two long, so asking for a size that is not one
-- has to mean something definite rather than being rejected or rounded twice.
SELECT ok(gif_palette(100) <= 64, 'a palette size rounds down to a power of two');

-- The histogram is what makes one palette serve a whole animation, so adding a
-- second image has to accumulate rather than replace.
SELECT gif_hist_add('t_img');
SELECT ok((SELECT sum(n) FROM gif_hist) = 256 + 24 * 18,
          'a second image folds into the histogram rather than replacing it');

-- ## The container
--
-- The header is fixed-width up to the first sub-block, so its length is
-- arithmetic: 6 signature + 7 screen descriptor + 3 * 4 colour table
-- + 8 graphic control + 10 image descriptor + 1 code size.  Checking the
-- offset pins the layout; decoding from it proves the pixels survived.
SELECT gif_hist_reset();
SELECT gif_hist_add('t_four');
SELECT gif_palette(4);

CREATE TEMP TABLE t_gif AS SELECT gif_of('t_four', 4, 0.0) AS g;

SELECT ok(substring(g from 1 for 6) = convert_to('GIF89a', 'SQL_ASCII')
      AND substring(g from length(g) for 1) = '\x3b'::bytea
      AND get_byte(g, 10) = 241            -- global table, 8-bit source, 4 entries
      AND get_byte(g, 6) = 16 AND get_byte(g, 8) = 16,
          'the header says GIF89a, 16x16, four colours, and the file ends')
FROM t_gif;

SELECT ok(gif_unlzw(substring(g from 46 for get_byte(g, 44)), 2)
          = gif_indices('t_four', 0.0),
          'the image data decodes back to the indices that went in')
FROM t_gif;

-- A single image has nothing to loop, so the Netscape block is only written
-- when there is more than one frame to loop over.
SELECT ok(position(convert_to('NETSCAPE2.0', 'SQL_ASCII') in g) = 0,
          'a one-frame GIF carries no loop extension')
FROM t_gif;

SELECT ok(position(convert_to('NETSCAPE2.0', 'SQL_ASCII') in
                   gif_encode(16, 16, ARRAY[gif_image(gif_indices('t_four', 0.0)),
                                            gif_image(gif_indices('t_four', 0.0))],
                              ARRAY[7, 7])) > 0,
          'a two-frame GIF carries one');

SELECT ok(raises($$SELECT gif_encode(16, 16, ARRAY[]::bytea[])$$),
          'a GIF with no images is refused');

DROP TABLE t_gif, t_four, t_img;

\echo
\echo == vector algebra ==

SELECT ok(near(v3_dot(v3(1,2,3), v3(4,-5,6)), 12), 'dot product');
SELECT ok(v3_cross(v3(1,0,0), v3(0,1,0)) = v3(0,0,1), 'cross product is right-handed');
SELECT ok(near(v3_len(v3_unit(v3(3,-4,12))), 1.0), 'normalisation yields unit length');
SELECT ok(near(v3_dot(v3_reflect(v3_unit(v3(1,-1,0)), v3(0,1,0)), v3(0,1,0)),
               -v3_dot(v3_unit(v3(1,-1,0)), v3(0,1,0))),
          'reflection flips the normal component and keeps the tangent');

\echo
\echo == geometry ==

-- Moller-Trumbore against a triangle whose answer is obvious by inspection.
SELECT ok(near(tri_hit(v3(0.25,0.25,3), v3(0,0,-1),
                       v3(0,0,0), v3(1,0,0), v3(0,1,0)), 3.0),
          'ray/triangle distance');
SELECT ok(tri_hit(v3(0.8,0.8,3), v3(0,0,-1),
                  v3(0,0,0), v3(1,0,0), v3(0,1,0)) IS NULL,
          'ray/triangle miss outside the u+v<=1 edge');
SELECT ok(tri_hit(v3(0.25,0.25,3), v3(0,0,1),
                  v3(0,0,0), v3(1,0,0), v3(0,1,0)) IS NULL,
          'ray/triangle miss when pointing away');
SELECT ok(tri_hit(v3(0.25,0.25,0), v3(1,0,0),
                  v3(0,0,0), v3(1,0,0), v3(0,1,0)) IS NULL,
          'a ray in the triangle plane does not intersect it');
-- A back-facing hit must still register: refracted rays leave through one.
SELECT ok(near(tri_hit(v3(0.25,0.25,-3), v3(0,0,1),
                       v3(0,0,0), v3(1,0,0), v3(0,1,0)), 3.0),
          'ray/triangle hits from behind too');

-- Barycentrics must reproduce the point they describe.
SELECT ok(near((bc).x, 0.5) AND near((bc).y, 0.25) AND near((bc).z, 0.25),
          'barycentric coordinates weight the vertices correctly')
FROM (SELECT tri_bary(v3(0.5,0.25,3), v3(0,0,-1),
                      v3(0,0,0), v3(1,0,0), v3(0,1,0))) AS q(bc);

SELECT ok(tri_normal(v3(0,0,0), v3(1,0,0), v3(0,1,0)) = v3(0,0,1),
          'facet normal follows the winding, right-handed');

-- The slab test, including the two cases the epsilon guard exists for.
SELECT ok(box_hit(v3(0,0,5), v3_inv(v3(0,0,-1)), v3(-1,-1,-1), v3(1,1,1)),
          'ray/box hit');
SELECT ok(NOT box_hit(v3(0,9,5), v3_inv(v3(0,0,-1)), v3(-1,-1,-1), v3(1,1,1)),
          'ray/box miss');
SELECT ok(NOT box_hit(v3(0,0,-5), v3_inv(v3(0,0,-1)), v3(-1,-1,-1), v3(1,1,1)),
          'ray/box miss when the box is behind the ray');
SELECT ok(box_hit(v3(0,0,0), v3_inv(v3(1,0,0)), v3(-1,-1,-1), v3(1,1,1)),
          'a ray starting inside the box hits it');
SELECT ok(box_hit(v3(0,0,5), v3_inv(v3(0,0,-1)), v3(-1,-1,-1), v3(1,1,1))
      AND NOT box_hit(v3(3,0,5), v3_inv(v3(0,0,-1)), v3(-1,-1,-1), v3(1,1,1)),
          'an axis-parallel ray is classified by the epsilon guard, not NULL');

\echo
\echo == meshes and materials ==

SELECT ok((SELECT count(*) FROM tri) > 1000, 'the default scene is a real mesh');
SELECT ok((SELECT count(*) FROM tri WHERE mesh_id =
             (SELECT mesh_id FROM mesh WHERE name = 'block')) = 12,
          'a box is twelve triangles');

-- Winding: a facet normal that disagrees with the vertex normal makes every
-- hit read as a back face, which renders the object as a black silhouette.
SELECT ok(bool_and(v3_dot(tri_normal(a,b,c), na) > 0),
          'every triangle is wound so its facet normal agrees with its vertex normals')
FROM tri WHERE na IS NOT NULL;

SELECT ok(bool_and(near(v3_len(na), 1.0) AND near(v3_len(nb), 1.0)
                   AND near(v3_len(nc), 1.0)),
          'stored vertex normals are unit length')
FROM tri WHERE na IS NOT NULL;

-- Smooth shading has to actually interpolate, or the sphere renders faceted.
SELECT ok(NOT (n1 = n2) AND near(v3_len(n1), 1.0),
          'the shading normal varies across a triangle with vertex normals')
FROM (SELECT * FROM tri WHERE na IS NOT NULL LIMIT 1) t,
     LATERAL (SELECT tri_shading_normal(t, v3(0.1, 0.1, 0.8))) AS a(n1),
     LATERAL (SELECT tri_shading_normal(t, v3(0.8, 0.1, 0.1))) AS b(n2);

-- ...and a mesh without vertex normals must fall back to the facet normal.
SELECT ok(tri_shading_normal(t, v3(0.3,0.3,0.4)) = tri_normal(t.a, t.b, t.c),
          'a mesh without vertex normals is shaded flat')
FROM (SELECT * FROM tri WHERE na IS NULL LIMIT 1) t;

-- Materials are selectable: the same geometry, a different look.
SELECT ok((SELECT mt.kind FROM mesh m JOIN material mt USING (mat_id)
           WHERE m.name = 'ball') = mat_metal(),
          'the ball mesh resolves to its material');

DO $x$ BEGIN PERFORM mesh_set_material('ball', 'crown-glass'); END $x$;
SELECT ok((SELECT mt.kind FROM mesh m JOIN material mt USING (mat_id)
           WHERE m.name = 'ball') = mat_glass()
          AND (SELECT count(*) FROM tri WHERE mesh_id =
                 (SELECT mesh_id FROM mesh WHERE name = 'ball')) > 1000,
          'a mesh can be reassigned to another material without touching geometry');
DO $x$ BEGIN PERFORM mesh_set_material('ball', 'chrome'); END $x$;
SELECT ok((SELECT mt.kind FROM mesh m JOIN material mt USING (mat_id)
           WHERE m.name = 'ball') = mat_metal(), 'and reassigned back');

-- Material parameters are validated at the row, where a bad value would
-- otherwise surface as NaN pixels or silently absorbed light.
SELECT ok(raises($$INSERT INTO material (name, kind, ior)
                   VALUES ('bad-ior', mat_glass(), ROW(0,1.5,1.5)::vec3)$$),
          'a material with a non-positive index of refraction is refused');
SELECT ok(raises($$INSERT INTO material (name, kind, absorb)
                   VALUES ('bad-absorb', mat_glass(), ROW(0,-0.1,0)::vec3)$$),
          'a material with negative absorption is refused');
SELECT ok(raises($$INSERT INTO material (name, kind, checker)
                   VALUES ('bad-checker', mat_diffuse(), -1.0)$$),
          'a material with a negative checker size is refused');
SELECT ok(raises($$INSERT INTO material (name, kind, spec_e)
                   VALUES ('bad-spec-e', mat_metal(), 0)$$),
          'a material with a non-positive specular exponent is refused');
SELECT ok(raises($$INSERT INTO material (name, kind, spec_k)
                   VALUES ('bad-spec-k', mat_metal(), -1)$$),
          'a material with negative specular strength is refused');
SELECT ok(raises($$INSERT INTO material (name, kind, f0)
                   VALUES ('bad-f0', mat_metal(), 1.1)$$)
      AND raises($$INSERT INTO material (name, kind, kr_max)
                   VALUES ('bad-kr', mat_metal(), 1.1)$$),
          'material reflectance parameters stay within [0, 1]');

-- Wavefront OBJ: a quad face, explicit normals, and a negative (relative)
-- index, which are the three spellings most likely to be got wrong.
--
-- Each load is its own statement: a function's INSERTs are not visible to the
-- snapshot of the statement that called it, so loading and counting in one
-- SELECT always reports zero.
DO $x$ BEGIN PERFORM mesh_load_obj('t_quad', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nvn 0 0 -1\nf 1//1 2//1 3//1 4//1');
END $x$;
SELECT ok(count(*) = 2, 'an OBJ quad fan-triangulates into two triangles')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_quad');
SELECT ok(bool_and(na = v3(0,0,-1)), 'OBJ vertex normals are read')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_quad');

DO $x$ BEGIN PERFORM mesh_load_obj('t_slash', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvn 0 0 1\nf 1/1/1 2/1/1 3/1/1');
END $x$;
SELECT ok(count(*) = 1 AND bool_and(na = v3(0,0,1)),
          'the v/vt/vn corner spelling is parsed')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_slash');

DO $x$ BEGIN PERFORM mesh_load_obj('t_neg', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nf -3 -2 -1'); END $x$;
SELECT ok(count(*) = 1 AND bool_and(a = v3(0,0,0)),
          'an OBJ negative index counts back from the last vertex')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_neg');

-- Placement: scale, yaw and translate must all reach the stored geometry.
DO $x$ BEGIN PERFORM mesh_load_obj('t_place', 'chrome',
  E'v 1 0 0\nv 1 1 0\nv 0 1 0\nf 1 2 3', 2.0, 0.0, v3(0,3,0)); END $x$;
SELECT ok(near((a).x, 2.0) AND near((a).y, 3.0),
          'a loaded mesh is scaled and translated into place')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_place');

DO $x$ BEGIN PERFORM mesh_load_obj('t_yaw', 'chrome',
  E'v 1 0 0\nv 1 1 0\nv 0 1 0\nf 1 2 3', 1.0, radians(90.0), v3(0,0,0));
END $x$;
SELECT ok(near((a).x, 0.0, 1e-12) AND near((a).z, -1.0, 1e-12),
          'a loaded mesh is yawed about Y')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_yaw');

-- A closed tetrahedron with no normals: smoothing must produce unit normals
-- averaged over the faces meeting each vertex.
DO $x$ BEGIN PERFORM mesh_load_obj('t_smooth', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nv 0 0 1\nf 1 3 2\nf 1 2 4\nf 1 4 3\nf 2 3 4',
  1.0, 0.0, v3(0,0,0), true); END $x$;
SELECT ok(count(*) = 4 AND bool_and(near(v3_len(na), 1.0)),
          'mesh_smooth generates unit vertex normals from bare geometry')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_smooth');

-- A mesh with no faces is a silent way to render nothing; it must complain.
SELECT ok(raises($q$SELECT mesh_load_obj('t_bad', 'chrome', 'v 0 0 0')$q$),
          'an OBJ with no faces is rejected rather than loaded empty');
SELECT ok(raises($q$SELECT mesh_new('t_nomat', 'no-such-material')$q$),
          'an unknown material name is rejected');

-- Negative indices are relative to the counts defined before the face line,
-- not to the totals at the end of the file.  The later vertex and normal make
-- the two resolutions disagree.
DO $x$ BEGIN PERFORM mesh_load_obj('t_inter', 'chrome',
  E'v 0 0 0 # origin\nv 1 0 0\nv 0 1 0\nvn 0 0 1 # facing\nf -3//-1 -2//-1 -1//-1 # first\nv 5 5 5\nvn 0 1 0\n');
END $x$;
SELECT ok(count(*) = 1 AND bool_and(a = v3(0,0,0) AND b = v3(1,0,0)
               AND c = v3(0,1,0) AND na = v3(0,0,1)),
          'OBJ negative indices resolve against definitions before the face line')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_inter');

-- Inline comments and surrounding tabs must not become face tokens.
DO $x$ BEGIN PERFORM mesh_load_obj('t_comment', 'chrome',
  E'\tv 0 0 0\t\nv 1 0 0\nv 0 1 0\t\nf 1 2 3 # triangle\t'); END $x$;
SELECT ok(count(*) = 1, 'an inline comment and tabs on OBJ lines are ignored')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_comment');

-- A malformed short coordinate line must report the line and its keyword
-- rather than failing with a subscript error on the record.
SELECT ok(raises_matching($q$SELECT mesh_load_obj('t_shortv', 'chrome', E'v 0 0')$q$,
                          'OBJ v line 1 needs three coordinates')
      AND raises_matching($q$SELECT mesh_load_obj('t_shortvn', 'chrome',
                          E'v 0 0 0\nvn 0 1')$q$,
                          'OBJ vn line 2 needs three coordinates'),
          'a short OBJ vertex or normal line reports the malformed line');

-- Positive indices are absolute and may name vertices defined later in the
-- file; only negative indices depend on the line.
DO $x$ BEGIN PERFORM mesh_load_obj('t_fwd', 'chrome',
  E'v 0 0 0\nv 1 0 0\nf 1 2 3\nv 0 1 0'); END $x$;
SELECT ok(count(*) = 1 AND bool_and(c = v3(0,1,0)),
          'OBJ positive indices may reference a later vertex')
FROM tri WHERE mesh_id = (SELECT mesh_id FROM mesh WHERE name = 't_fwd');

SELECT ok(raises($q$SELECT mesh_load_obj('t_oob', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 4')$q$),
          'an OBJ face referencing a vertex past the file is refused');
SELECT ok(raises($q$SELECT mesh_load_obj('t_zero', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 0')$q$),
          'an OBJ face with a zero vertex index is refused');
SELECT ok(raises($q$SELECT mesh_load_obj('t_neg_oob', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nf -4 -3 -2')$q$),
          'an OBJ negative index past the vertices defined so far is refused');
SELECT ok(raises($q$SELECT mesh_load_obj('t_short', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2')$q$),
          'an OBJ face with fewer than three corners is refused');
SELECT ok(raises($q$SELECT mesh_load_obj('t_badcorner', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1/ 2 3')$q$)
      AND raises($q$SELECT mesh_load_obj('t_badcorner2', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nf 1/1/ 2 3')$q$)
      AND raises($q$SELECT mesh_load_obj('t_badcorner3', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1// 2 3')$q$),
          'an OBJ malformed corner is refused');
SELECT ok(raises($q$SELECT mesh_load_obj('t_badnorm', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nvn 0 0 1\nf 1//2 2//2 3//2')$q$)
      AND raises($q$SELECT mesh_load_obj('t_zeronorm', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nvn 0 0 1\nf 1//0 2//0 3//0')$q$)
      AND raises($q$SELECT mesh_load_obj('t_negnorm', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nvn 0 0 1\nf 1//-2 2//-2 3//-2')$q$),
          'an OBJ face referencing an invalid normal is refused');
SELECT ok(raises($q$SELECT mesh_load_obj('t_badvt', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1/1 2 3')$q$)
      AND raises($q$SELECT mesh_load_obj('t_zerovt', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nf 1/0 2 3')$q$)
      AND raises($q$SELECT mesh_load_obj('t_negvt_oob', 'chrome',
  E'v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 1\nf -3/-3 -2/-1 -1/-1\nvt 2 2')$q$),
          'an OBJ face referencing an invalid texture coordinate is refused');
SELECT ok(NOT EXISTS (SELECT 1 FROM mesh WHERE name = 't_oob'),
          'a refused OBJ leaves no mesh row');

-- New geometry is invisible to the renderer until the index is rebuilt.
SELECT ok(count(*) > 0, 'a freshly loaded mesh has no BVH leaf until reindex')
FROM tri WHERE cl IS NULL;

-- Take the probe meshes back out: several of them sit at the origin, in the
-- middle of the scene the checks below trace through.
DELETE FROM tri WHERE mesh_id IN (SELECT mesh_id FROM mesh WHERE name LIKE 't\_%');
DELETE FROM mesh WHERE name LIKE 't\_%';
DO $x$ BEGIN PERFORM scene_reindex(); END $x$;

\echo
\echo == acceleration ==

-- Every triangle must lie inside its own box, inside the leaf box that claims
-- it, and every leaf inside its mesh box.  A box that does not contain its
-- contents silently drops geometry from the render.
--
-- The triangle's box is a generated column, so it cannot drift from the
-- vertices -- but least/greatest transposed would still compile, and would
-- reject every ray that ought to hit.
SELECT ok(bool_and((v).x >= t.lox AND (v).x <= t.hix
               AND (v).y >= t.loy AND (v).y <= t.hiy
               AND (v).z >= t.loz AND (v).z <= t.hiz),
          'every triangle lies inside its own box')
FROM tri t, LATERAL (SELECT unnest(ARRAY[t.a, t.b, t.c])) AS q(v);

SELECT ok(bool_and((v).x >= (n.lo).x - 1e-9 AND (v).x <= (n.hi).x + 1e-9
               AND (v).y >= (n.lo).y - 1e-9 AND (v).y <= (n.hi).y + 1e-9
               AND (v).z >= (n.lo).z - 1e-9 AND (v).z <= (n.hi).z + 1e-9),
          'every triangle lies inside its BVH leaf box')
FROM tri t JOIN bvh_node n ON n.cl = t.cl,
     LATERAL (SELECT unnest(ARRAY[t.a, t.b, t.c])) AS q(v);

-- Across a coordinate change, so the corners are transformed before they are
-- compared: leaf boxes are in the mesh's own space and the mesh box is in the
-- world.  Written naively this passes for the wrong reason whenever every
-- transform happens to be the identity, and starts failing the moment one is
-- not -- which is exactly when it would be worth having.
SELECT ok(bool_and((w).x >= (mb.lo).x - 1e-9 AND (w).x <= (mb.hi).x + 1e-9
               AND (w).y >= (mb.lo).y - 1e-9 AND (w).y <= (mb.hi).y + 1e-9
               AND (w).z >= (mb.lo).z - 1e-9 AND (w).z <= (mb.hi).z + 1e-9),
          'every leaf box lies inside its mesh box')
FROM bvh_node n
     JOIN mesh_box mb USING (mesh_id)
     JOIN mesh m USING (mesh_id),
     LATERAL (SELECT m34_point(m.xform, cx.x, cy.y, cz.z)
              FROM (VALUES ((n.lo).x), ((n.hi).x)) AS cx(x),
                   (VALUES ((n.lo).y), ((n.hi).y)) AS cy(y),
                   (VALUES ((n.lo).z), ((n.hi).z)) AS cz(z)) AS corner(w);

SELECT ok(count(*) = 0, 'every triangle is assigned to a leaf')
FROM tri WHERE cl IS NULL;

-- The point of the whole structure: it must not change any answer.  Compare
-- the accelerated nearest hit against a brute-force scan over every triangle,
-- for a fan of rays chosen to cross all three meshes.
SELECT ok(bool_and(near(fast, brute, 1e-9)),
          'the BVH returns exactly what a brute-force scan returns')
FROM (
  SELECT v3_unit(v3(gx.i / 6.0 - 1.0, gy.j / 6.0 - 0.55, -1)) AS d
  FROM generate_series(0, 12) gx(i), generate_series(0, 12) gy(j)
) AS r,
-- A miss is a sky record with t = 0, not a NULL, so it is compared on the
-- material flag rather than on the distance.
LATERAL (SELECT CASE WHEN (z.h).mat = 0 THEN -1 ELSE (z.h).t END
         FROM (SELECT scene_hit(v3(0.55,2.35,6.70), r.d)) AS z(h)) AS f(fast),
-- The brute-force side transforms the ray per mesh too.  It has to: without
-- it this would compare an accelerated hit that respects mesh.xform against a
-- scan that does not, and the check would fail on any moved scene while the
-- renderer was perfectly correct.
LATERAL (SELECT coalesce(min(x.t), -1)
         FROM tri t
              JOIN mesh m USING (mesh_id)
              CROSS JOIN LATERAL m34_ray(m, v3(0.55,2.35,6.70), r.d) AS o,
              LATERAL (SELECT tri_hit(o.oo, o.od, t.a, t.b, t.c)) AS x(t)
         WHERE x.t IS NOT NULL) AS s(brute);

-- Rebuilding the index must be idempotent, or repeated edits drift.
SELECT ok(before = after, 'scene_reindex is idempotent')
FROM (SELECT count(*) FROM bvh_node) AS a(before),
     LATERAL (SELECT scene_reindex()) x,
     LATERAL (SELECT count(*) FROM bvh_node) AS b(after);

-- Normals returned by the tracer must always oppose the incoming ray.
SELECT ok(bool_and(v3_dot(d, (scene_hit(v3(0.55,2.35,6.70), d)).n) <= 1e-12),
          'the returned normal always faces the incoming ray')
FROM (SELECT v3_unit(v3(gx.i / 6.0 - 1.0, gy.j / 6.0 - 0.55, -1))
      FROM generate_series(0,12) gx(i), generate_series(0,12) gy(j)) AS q(d);

\echo
\echo == transforms ==

SELECT ok(m34_inverse(m34_identity()) = m34_identity(),
          'the identity transform inverts to itself');

-- A transform composed with its own inverse has to be the identity map, and
-- checking it on points rather than on the matrix is what catches the affine
-- mistake: inverting the linear part and negating the translation separately
-- looks right and is wrong, because the translation has to go through the
-- inverted linear part as well.
SELECT ok(bool_and(near((rt).x, (p).x, 1e-12)
              AND near((rt).y, (p).y, 1e-12)
              AND near((rt).z, (p).z, 1e-12)),
          'a transform composed with its inverse is the identity on points')
FROM (VALUES (v3(1,2,3)), (v3(-4,0.5,7)), (v3(0,0,0))) AS q(p),
     (VALUES (m34_place(2.0, 0.7, v3(3,-1,4))),
             (m34_place(1.3, -0.4, v3(0,2,-1), 0.9)),
             (m34_scale(0.5, 3.0, 2.0, v3(-2,1,0)))) AS x(m),
     LATERAL (SELECT m34_point(m34_inverse(x.m), (f).x, (f).y, (f).z)
              FROM (SELECT m34_point(x.m, (q.p).x, (q.p).y, (q.p).z)) AS s(f))
       AS r(rt);

-- A mesh scaled to nothing has no object space to carry a ray into, and the
-- failure is far easier to read here than as a frame full of NaN.
SELECT ok(raises($$SELECT m34_inverse(m34_scale(1.0, 0.0, 1.0, v3(0,0,0)))$$),
          'a singular transform is refused rather than returning infinities');

-- A scene may state a placement either way -- as a transform carried on the
-- mesh, or baked into the vertices at load -- so the two spellings have to be
-- the same map.  Pitch is the argument that makes the order observable: about
-- X and then about Y is not the map the reverse order gives, so a disagreement
-- here moves a mesh depending only on how its placement was written.  The
-- cases below include a zero pitch, a zero yaw, and both turned on together,
-- because it is the composition that is easy to get backwards.
SELECT ok(bool_and(near((r.m).x, (c.b).x, 1e-12)
              AND near((r.m).y, (c.b).y, 1e-12)
              AND near((r.m).z, (c.b).z, 1e-12)),
          'm34_place pitches and yaws in the order v3_place bakes')
FROM (VALUES (v3(1,2,3)), (v3(-4,0.5,7)), (v3(0.3,-2,0))) AS q(p),
     (VALUES (1.0, 0.0, 0.0), (2.0, 0.7, 0.0), (0.5, 0.0, 1.1),
             (1.3, -0.4, 0.9), (1.0, 2.0, -1.5)) AS x(s, yaw, pitch),
     LATERAL (SELECT m34_point(m34_place(x.s, x.yaw, v3(3,-1,4), x.pitch),
                               (q.p).x, (q.p).y, (q.p).z)) AS r(m),
     LATERAL (SELECT v3_place(q.p, x.s, x.yaw, v3(3,-1,4), x.pitch)) AS c(b);

-- Left out, the new argument has to rebuild exactly the matrix this function
-- returned before it existed, or every scene and animation written against the
-- old three-argument spelling moves the first time it is loaded.
SELECT ok(bool_and(n.m = o.m), 'an omitted pitch builds the matrix it always did')
FROM (VALUES (2.0, 0.7), (1.0, 0.0), (0.5, -1.3)) AS x(s, yaw),
     LATERAL (SELECT m34_place(x.s, x.yaw, v3(3,-1,4))) AS n(m),
     LATERAL (SELECT ROW( x.s * cos(x.yaw), 0.0, x.s * sin(x.yaw),  3.0,
                          0.0,              x.s, 0.0,              -1.0,
                         -x.s * sin(x.yaw), 0.0, x.s * cos(x.yaw),  4.0)::mat34)
       AS o(m);

-- What the pitch is for.  mesh_add_quad builds in the XZ plane, so a quarter
-- turn about X is the difference between a floor and a wall -- and a wall is
-- what a mirror needs.  Every corner has to land in the z = 0 plane, and the
-- quad has to keep its size while it gets there.
SELECT ok(bool_and(near((c.q).z, 0.0, 1e-12))
      AND near(max(abs((c.q).y)), 2.0, 1e-12)
      AND near(max(abs((c.q).x)), 2.0, 1e-12),
          'a quarter turn of pitch stands a ground quad up into a wall')
FROM (VALUES (v3(-2,0,-2)), (v3(-2,0,2)), (v3(2,0,2)), (v3(2,0,-2))) AS p(v),
     LATERAL (SELECT m34_point(m34_place(1.0, 0.0, v3(0,0,0), radians(90.0)),
                               (p.v).x, (p.v).y, (p.v).z)) AS c(q);

-- make_hit normalises the transformed normal itself, so it takes the raw one.
-- If these two ever disagree in direction the renderer and every other caller
-- are shading different surfaces.
SELECT ok(bool_and(near(v3_len(tri_shading_normal(t, bc)
                              - v3_unit(tri_shading_normal_raw(t, bc))), 0.0, 1e-12)),
          'the raw shading normal points where the normalised one does')
FROM tri t, (VALUES (v3(0.2,0.3,0.5)), (v3(0.7,0.2,0.1))) AS q(bc);

-- The claim that makes this feature worth having: a move is one row.  If
-- either of these changed, an animation would be paying to rebuild the
-- acceleration structure at every frame, which is the thing being avoided.
CREATE TEMP TABLE geom_before AS
SELECT (SELECT count(*) FROM tri) AS ntri,
       (SELECT md5(string_agg(tri_id || ':' || cl || ':' || ax || ',' || ay || ',' || az,
                              ',' ORDER BY tri_id)) FROM tri) AS trihash,
       (SELECT md5(string_agg(cl || ':' || lox || ',' || hiz, ',' ORDER BY cl))
          FROM bvh_node) AS bvhhash,
       (SELECT (mb.lo).y FROM mesh_box mb JOIN mesh m USING (mesh_id)
         WHERE m.name = 'ball') AS ball_lo_y;

SELECT mesh_place('ball', m34_place(1.0, 0.0, v3(0, 0.5, 0)));

SELECT ok((SELECT md5(string_agg(tri_id || ':' || cl || ':' || ax || ',' || ay || ',' || az,
                                 ',' ORDER BY tri_id)) FROM tri) = trihash
      AND (SELECT count(*) FROM tri) = ntri,
          'moving a mesh rewrites no triangle')
FROM geom_before;

SELECT ok((SELECT md5(string_agg(cl || ':' || lox || ',' || hiz, ',' ORDER BY cl))
             FROM bvh_node) = bvhhash,
          'moving a mesh rebuilds no BVH node')
FROM geom_before;

-- ... and the one thing it must change, or the mesh gets culled against where
-- it used to be and vanishes with nothing to say so.
SELECT ok(near((SELECT (mb.lo).y FROM mesh_box mb JOIN mesh m USING (mesh_id)
                 WHERE m.name = 'ball'), ball_lo_y + 0.5, 1e-12),
          'moving a mesh moves its world box, without a reindex')
FROM geom_before;

-- Against the ground truth: a mesh moved by transform must be in the same
-- place as a mesh whose vertices were built there.  Distances agree to about
-- one ULP, which is what says the transform is exact rather than merely close.
SELECT ok(near((scene_hit(v3(-1.15, 1.5, 6.0), v3(0,0,-1))).t, 5.2, 1e-9),
          'a translated mesh is hit where the translation says it is');

SELECT mesh_place('ball', m34_identity());

-- Non-uniform scale is the case that separates a correct normal from a
-- plausible one.  Under a scale of (1, 3, 1) the surface tilts one way and a
-- normal carried by the transform itself tilts the other; only the inverse
-- transpose stays perpendicular.  Checked against the transformed triangle's
-- own geometric normal, which is ground truth by construction.
SELECT ok(bool_and(near(abs(v3_dot(v3_unit(nt), v3_unit(ng))), 1.0, 1e-9)),
          'a normal under non-uniform scale rides the inverse transpose')
FROM (SELECT m34_scale(1.0, 3.0, 1.0, v3(0,0,0)) AS m) AS x,
     LATERAL (SELECT m34_inverse(x.m) AS im) AS y,
     (VALUES (v3(0,0,0), v3(1,0,0), v3(0,1,0)),
             (v3(1,2,3), v3(0,1,1), v3(2,0,1)),
             (v3(-1,0.5,2), v3(1,1,0), v3(0,2,1))) AS t(a, b, c),
     -- the object-space facet normal, put through the inverse transpose
     LATERAL (SELECT tri_normal(t.a, t.b, t.c)) AS o(n),
     LATERAL (SELECT v3((y.im).xx * (o.n).x + (y.im).yx * (o.n).y + (y.im).zx * (o.n).z,
                        (y.im).xy * (o.n).x + (y.im).yy * (o.n).y + (y.im).zy * (o.n).z,
                        (y.im).xz * (o.n).x + (y.im).yz * (o.n).y + (y.im).zz * (o.n).z))
       AS p(nt),
     -- and the facet normal of the triangle after it has actually been moved
     LATERAL (SELECT tri_normal(m34_point(x.m, (t.a).x, (t.a).y, (t.a).z),
                                m34_point(x.m, (t.b).x, (t.b).y, (t.b).z),
                                m34_point(x.m, (t.c).x, (t.c).y, (t.c).z))) AS g(ng);

-- Leaving the object-space direction unnormalised is what keeps `t` meaning
-- world distance on both sides of the transform.  Normalise it and a mesh
-- scaled by 2 reports half the distance to itself -- which would not look
-- wrong, it would just put every shadow and every glass thickness in the
-- wrong units.
SELECT mesh_place('ball', m34_scale(2.0, 2.0, 2.0, v3(0,0,0)));
SELECT scene_reindex();
SELECT ok(near((scene_hit(v3(-2.30, 2.0, 6.0), v3(0,0,-1))).t, 6.0 - (-0.4 + 2.0), 1e-6),
          'ray distance stays in world units through a scaled mesh');
SELECT mesh_place('ball', m34_identity());
SELECT scene_reindex();
DROP TABLE geom_before;

-- The above proves m34_inverse transposes correctly.  It does not prove the
-- *renderer* uses it, and that gap is not hypothetical: make_hit rebuilt to
-- carry the normal through mesh.xform instead of through the inverse passes
-- every other check in this file, because every mesh in the default scene is
-- at the identity where the two agree exactly.
--
-- So this fires a real ray at a real mesh whose transform tells the two
-- apart.  One triangle with corners at (0,0,0), (1,0,0) and (0,1,1) has an
-- object-space normal along (0,-1,1); scaled by three in y its surface tilts
-- to (0,-1,3) normalised, while the same normal pushed through the transform
-- would come back as (0,-3,1) normalised.  Those are 71 degrees apart, so a
-- renderer that confuses them is not subtly wrong.
SELECT scene_clear();
SELECT mesh_load_obj('tilt', 'chrome', E'v 0 0 0\nv 1 0 0\nv 0 1 1\nf 1 2 3\n');
SELECT scene_reindex();
SELECT mesh_place('tilt', m34_scale(1.0, 3.0, 1.0, v3(0,0,0)));

SELECT ok((q.h).mat <> 0
      AND near(((q.h).n).x, 0.0,               1e-9)
      AND near(((q.h).n).y, -1.0 / sqrt(10.0), 1e-9)
      AND near(((q.h).n).z,  3.0 / sqrt(10.0), 1e-9),
          'the tracer transforms normals by the inverse transpose')
FROM (SELECT scene_hit(v3(1.0/3.0, 1.0, 10.0), v3(0,0,-1))) AS q(h);

-- and the hit itself must be on the transformed surface, not the original
SELECT ok(near((scene_hit(v3(1.0/3.0, 1.0, 10.0), v3(0,0,-1))).t, 10.0 - 1.0/3.0, 1e-9),
          'a non-uniformly scaled surface is hit where the scale puts it');

-- Both checks above go through scene_hit(), which carries its own copy of the
-- transform.  The renderer's copy is spelled out inline over flat columns and
-- is the one that actually draws the picture, so it needs its own check --
-- normalising the object-space direction there breaks every distance in the
-- frame and passes everything else in this file.
--
-- The comparison is exact rather than approximate, which is available only
-- because the scale is 2.0: a power of two moves the exponent and leaves every
-- mantissa alone, so a sphere built at radius 2 and a sphere built at radius 1
-- and scaled are the same numbers, not merely close ones.  Any other factor
-- would need a tolerance and would test less.
SELECT scene_clear();
SELECT mesh_add_quad('ground', 'checker-tile', 40.0);
SELECT mesh_add_sphere('ball', 'checker-tile', 2.00, v3(0, 2.0, 0), 16);
SELECT scene_reindex();
SELECT render(48, 32, 1, 2);
CREATE TEMP TABLE scaled_baked AS SELECT * FROM img;

SELECT scene_clear();
SELECT mesh_add_quad('ground', 'checker-tile', 40.0);
SELECT mesh_add_sphere('ball', 'checker-tile', 1.00, v3(0, 1.0, 0), 16);
SELECT scene_reindex();
SELECT mesh_place('ball', m34_scale(2.0, 2.0, 2.0, v3(0,0,0)));
SELECT render(48, 32, 1, 2);

SELECT ok(count(*) = 0, 'the renderer draws a scaled mesh exactly as a built one')
FROM img i JOIN scaled_baked b USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (b.r, b.g, b.b);

DROP TABLE scaled_baked;
SELECT scene_clear();
SELECT scene_default();

\echo
\echo == optics ==

-- Snell's law, independently per wavelength.  The ratio of the sines must
-- equal the index of refraction exactly.
SELECT ok(bool_and(near(sin(radians(45.0))
                        / sin(acos(-v3_dot(v3_refract(v3_unit(v3(1,-1,0)), v3(0,1,0),
                                                      1.0 / ior_of(m_glass(), k)), v3(0,1,0)))),
                        ior_of(m_glass(), k), 1e-12)),
          'refraction satisfies Snell''s law for every channel')
FROM generate_series(1,3) k;

-- ...and the three channels must actually separate, or there is no dispersion.
--
-- The ordering is a property of any dielectric and holds whatever the indices
-- are.  The one-degree floor is not: it is a claim about the *shipped* glass
-- being dispersive enough to see, so it is deliberately coupled to
-- sql/04_scene.sql and has to move when that material is retuned.  At the
-- current spread of 0.060 this separation is 1.17 degrees; it was 2.61 before,
-- and the threshold was 1.5, which is how this check announced the change.
SELECT ok(red_out > green_out AND green_out > blue_out AND red_out - blue_out > 1.0,
          'red, green and blue refract to measurably different angles')
FROM (SELECT degrees(acos(-v3_dot(v3_refract(v3_unit(v3(1,-1,0)), v3(0,1,0),
                                             1.0 / ior_of(m_glass(), k)), v3(0,1,0))))
      FROM generate_series(1,1) k) AS r(red_out),
     LATERAL (SELECT degrees(acos(-v3_dot(v3_refract(v3_unit(v3(1,-1,0)), v3(0,1,0),
                                          1.0 / ior_of(m_glass(), 2)), v3(0,1,0))))) AS g(green_out),
     LATERAL (SELECT degrees(acos(-v3_dot(v3_refract(v3_unit(v3(1,-1,0)), v3(0,1,0),
                                          1.0 / ior_of(m_glass(), 3)), v3(0,1,0))))) AS b(blue_out);

-- Total internal reflection must begin exactly at the critical angle.
SELECT ok(v3_refract(v3_unit(v3(sin(crit - 0.01), -cos(crit - 0.01), 0)),
                     v3(0,1,0), ior_of(m_glass(), 2)) IS NOT NULL
          AND v3_refract(v3_unit(v3(sin(crit + 0.01), -cos(crit + 0.01), 0)),
                         v3(0,1,0), ior_of(m_glass(), 2)) IS NULL,
          'total internal reflection starts at the critical angle')
FROM (SELECT asin(1.0 / ior_of(m_glass(), 2))) AS q(crit);

SELECT ok(near(fresnel_dielectric(cos(asin(1.0/ior_of(m_glass(), 2)) + 0.05), ior_of(m_glass(), 2)), 1.0),
          'reflectance is 1 beyond the critical angle');

-- Schlick at normal incidence must reduce to the exact Fresnel value.
SELECT ok(near(fresnel_dielectric(1.0, 1.0 / 1.53),
               power((1.53 - 1.0) / (1.53 + 1.0), 2.0), 1e-12),
          'normal-incidence reflectance matches ((n1-n2)/(n1+n2))^2');

SELECT ok(bool_and(fresnel_dielectric(c, 1.0/1.53) BETWEEN 0.0 AND 1.0),
          'dielectric reflectance stays within [0,1]')
FROM (SELECT g / 100.0 FROM generate_series(0,100) g) AS q(c);

-- Reflectance must rise monotonically from normal towards grazing incidence.
-- This is the property that makes glass look like glass: nearly transparent
-- face-on, mirror-like at a glancing angle.
SELECT ok(bool_and(hi >= lo) AND max(hi) > 0.9 AND min(lo) < 0.05,
          'reflectance grows monotonically towards grazing incidence')
FROM (SELECT fresnel_dielectric(g / 100.0, 1.0/1.53),
             fresnel_dielectric((g - 1) / 100.0, 1.0/1.53)
      FROM generate_series(1,100) g) AS q(lo, hi);

-- Beer-Lambert must attenuate, never amplify, and must do so monotonically.
SELECT ok((beer(ROW(2.0, 0, v3(0,0,0), v3(0,1,0), true)::hit, m_glass())).x
          < (beer(ROW(1.0, 0, v3(0,0,0), v3(0,1,0), true)::hit, m_glass())).x
          AND (beer(ROW(1.0, 0, v3(0,0,0), v3(0,1,0), true)::hit, m_glass())).x < 1.0,
          'absorption grows with path length inside the glass');
SELECT ok(beer(ROW(9.0, 0, v3(0,0,0), v3(0,1,0), false)::hit, m_glass()) = v3(1,1,1),
          'no absorption on a front face -- the ray was outside the medium');
SELECT ok(beer(ROW(9.0, 0, v3(0,0,0), v3(0,1,0), true)::hit, m_metal()) = v3(1,1,1),
          'no absorption in an opaque material');

\echo == transport ==

-- The probe rays must actually land where the checks below assume.
SELECT ok((h_glass()).mat = (m_glass()).mat_id AND NOT (h_glass()).back,
          'the probe ray lands on the front face of the glass block');
SELECT ok((h_metal()).mat = (m_metal()).mat_id,
          'the probe ray lands on the metal ball');

-- A glass hit must spawn a reflection plus one refraction per channel.
SELECT ok(count(*) = 4, 'an undispersed ray entering glass spawns 4 children')
FROM generate_series(0,3) k,
     LATERAL (SELECT child_ray(v3(0,-1,0), h_glass(), v3(1,1,1), 0, k,
                               m_glass()) OFFSET 0) AS c(r)
WHERE (c.r).d IS NOT NULL;

-- Energy is conserved per wavelength, not across the split: the reflected
-- child carries all three channels while each refracted child carries one.
-- Green uses the same index as the achromatic reflection, so for that channel
-- R + T must come to exactly 1.
SELECT ok(near(refl + trans, 1.0, 1e-12),
          'reflected + transmitted weights sum to 1 for the green channel')
FROM (SELECT v3_maxc((child_ray(v3(0,-1,0), h_glass(), v3(1,1,1), 0, 0,
                                m_glass())).att)) AS a(refl),
     LATERAL (SELECT v3_maxc((child_ray(v3(0,-1,0), h_glass(), v3(1,1,1), 0, 2,
                                        m_glass())).att)) AS b(trans);

SELECT ok(bool_and(v3_maxc((c.r).att) BETWEEN 0.0 AND 1.0),
          'no child ray amplifies the throughput it was given')
FROM generate_series(0,3) k,
     LATERAL (SELECT child_ray(v3(0,-1,0), h_glass(), v3(1,1,1), 0, k,
                               m_glass()) OFFSET 0) AS c(r)
WHERE (c.r).d IS NOT NULL;

-- A ray already committed to one wavelength must not split again.
SELECT ok(count(*) = 2, 'a dispersed ray spawns only its own channel plus the mirror')
FROM generate_series(0,3) k,
     LATERAL (SELECT child_ray(v3(0,-1,0), h_glass(), v3(1,1,1), 2, k,
                               m_glass()) OFFSET 0) AS c(r)
WHERE (c.r).d IS NOT NULL;

-- An opaque surface spawns its mirror ray and nothing else.
SELECT ok(count(*) = 1, 'a metal hit spawns only a reflection')
FROM generate_series(0,3) k,
     LATERAL (SELECT child_ray(v3(0,-1,0), h_metal(), v3(1,1,1), 0, k,
                               m_metal()) OFFSET 0) AS c(r)
WHERE (c.r).d IS NOT NULL;

-- The dispersed children must leave along measurably different directions,
-- which is the whole point of splitting them.
SELECT ok(NOT ((child_ray(v3(0,-1,0), h_glass(), v3(1,1,1), 0, 1, m_glass())).d
             = (child_ray(v3(0,-1,0), h_glass(), v3(1,1,1), 0, 3, m_glass())).d)
          OR near(v3_dot(v3(0,-1,0), (h_glass()).n), -1.0),
          'red and blue refract apart unless the hit is exactly head-on');

-- Shadow rays are only worth firing where the light could show at all.
SELECT ok(wants_light(v3(0,-1,0),
                      ROW(1.0, (m_floor()).mat_id, v3(-6,0,4), v3(0,1,0), false)::hit,
                      m_floor(), l_key()),
          'open floor facing the light wants a shadow ray');
SELECT ok(NOT wants_light(v3(0,-1,0),
                          ROW(1.0, (m_floor()).mat_id, v3(-6,0,4), v3(0,-1,0), false)::hit,
                          m_floor(), l_key()),
          'a surface facing away from the light does not');
SELECT ok(NOT wants_light(v3(0,-1,0), ROW(0.0, 0, v3(0,0,0), v3(0,1,0), false)::hit,
                          NULL::material, l_key()),
          'a ray that escaped to the sky wants nothing');

-- A light behind a surface is rejected for that surface alone: the same hit
-- can want one light and not another, which is what makes lights independent.
SELECT ok(wants_light(v3(0,-1,0), h, m_floor(), l_key())
          AND NOT wants_light(v3(0,-1,0), h, m_floor(), l_under),
          'the same hit wants the light above it and not the one below')
FROM (SELECT ROW(1.0, (m_floor()).mat_id, v3(-6,0,4), v3(0,1,0), false)::hit) AS q(h),
     LATERAL (SELECT ROW(0, 'below', v3(-6,-8,4), v3(1,1,1), 125.0, 0.0, 420.0,
                         v3_unit(v3(-6,-8,4)),
                         v3(0,0,0), v3(0,0,0), 1, NULL)::light) AS u(l_under);

\echo
\echo == lights ==

-- Falloff is inverse square, so doubling the distance quarters the irradiance.
-- Checked as a ratio because it holds whatever the light's power happens to be.
SELECT ok(near((v3_maxc(light_rad(v3(0,-1,0), far, m_floor(), l_key(), v3(1,1,1)))
                / v3_maxc(light_rad(v3(0,-1,0), near_h, m_floor(), l_key(), v3(1,1,1)))),
               0.25, 1e-9),
          'irradiance falls off as one over distance squared')
FROM (SELECT ROW(1.0, (m_floor()).mat_id, (l_key()).p - v3(0,2,0), v3(0,1,0), false)::hit,
             ROW(1.0, (m_floor()).mat_id, (l_key()).p - v3(0,1,0), v3(0,1,0), false)::hit)
     AS q(far, near_h);

-- Shadow transmission scales what a light delivers, and blocks it entirely at
-- zero -- which is what a shadow is.
SELECT ok(v3_maxc(light_rad(v3(0,-1,0), h, m_floor(), l_key(), v3(0,0,0))) = 0.0
          AND near(v3_maxc(light_rad(v3(0,-1,0), h, m_floor(), l_key(), v3(0.5,0.5,0.5)))
                   * 2.0,
                   v3_maxc(light_rad(v3(0,-1,0), h, m_floor(), l_key(), v3(1,1,1)))),
          'shadow transmission scales the light linearly and blocks it at zero')
FROM (SELECT ROW(1.0, (m_floor()).mat_id, v3(-6,0,4), v3(0,1,0), false)::hit) AS q(h);

-- Radiance is linear in the light's power.  That is what makes an area light
-- -- several rows sampling one emitter -- add up to the emitter it samples,
-- and it is the property the renderer leans on when it sums pairs.
SELECT ok(near(v3_maxc(light_rad(v3(0,-1,0), h, m_floor(), l_half, v3(1,1,1))) * 2.0,
               v3_maxc(light_rad(v3(0,-1,0), h, m_floor(), l_pt(), v3(1,1,1)))),
          'diffuse radiance is linear in the light power')
FROM (SELECT ROW(1.0, (m_floor()).mat_id, v3(-6,0,4), v3(0,1,0), false)::hit) AS q(h),
     LATERAL (SELECT ROW((l_pt()).light_id, 'half', (l_pt()).p, (l_pt()).col,
                         (l_pt()).pow / 2.0, 0.0, 420.0,
                         (l_pt()).sky_dir,
                         v3(0,0,0), v3(0,0,0), 1, NULL)::light) AS u(l_half);

-- The sky disc must sit where the light does, because that is the whole reason
-- it is a column of the light rather than a constant of the sky.
SELECT ok(v3_maxc(sky(v3_unit((l_key()).p))) > v3_maxc(sky(-v3_unit((l_key()).p))),
          'the sky is brightest looking straight at the light');
SELECT ok(near(v3_maxc(sky(v3_unit((l_key()).p)) - sky_bg(v3_unit((l_key()).p))),
               v3_maxc(sky_sun(v3_unit((l_key()).p), l_key()))),
          'the sky is its background plus the light discs');

-- The stored direction is derived, so it cannot drift from the position.
SELECT ok(bool_and(sky_dir = v3_unit(p) AND near(v3_len(sky_dir), 1.0)),
          'every light carries a unit direction matching its position')
FROM light;

\echo
\echo == the sky ==

-- A scene has one sky, and the primary key is what says so.  Two rows would
-- not raise anywhere else: render() reads the row with a bare SELECT INTO and
-- would silently take whichever one the scan happened to hand back first.
SELECT ok((SELECT count(*) FROM sky) = 1, 'the sky is exactly one row');
SELECT ok(raises($$INSERT INTO sky (horizon) VALUES (ROW(1,0,0)::vec3)$$),
          'a second sky row is refused');

-- The endpoints of the gradient, which are what the two colours mean.  Down is
-- the horizon colour rather than an extrapolation past it, because the
-- interpolant is clamped at zero -- a ray aimed at the floor that misses every
-- object must not come back with a negative amount of zenith in it.
SELECT ok(near(v3_len(sky_bg(v3(0,1,0),  v3(0.1,0.2,0.3), v3(0.7,0.8,0.9))
                      - v3(0.7,0.8,0.9)), 0.0, 1e-12),
          'straight up is the zenith colour');
SELECT ok(near(v3_len(sky_bg(v3(1,0,0),  v3(0.1,0.2,0.3), v3(0.7,0.8,0.9))
                      - v3(0.1,0.2,0.3)), 0.0, 1e-12),
          'the horizon is the horizon colour');
SELECT ok(near(v3_len(sky_bg(v3(0,-1,0), v3(0.1,0.2,0.3), v3(0.7,0.8,0.9))
                      - v3(0.1,0.2,0.3)), 0.0, 1e-12),
          'looking down is clamped to the horizon, not extrapolated past it');

-- The one-argument spelling is the scalar convenience and has to agree with
-- the one the renderer calls, or psql and the frame disagree about the sky.
SELECT sky_set(ROW(0.30, 0.10, 0.05)::vec3, ROW(0.02, 0.03, 0.09)::vec3, 0.4);
SELECT ok(bool_and(near(v3_len(sky_bg(q.d) - sky_bg(q.d, s.horizon, s.zenith)),
                        0.0, 1e-12)),
          'sky_bg reading the table agrees with sky_bg given the colours')
FROM sky s, (VALUES (v3(0,1,0)), (v3(1,0,0)), (v3(0,-1,0)), (v3(0.3,0.6,0.2)))
       AS q(d);

-- Setting one field leaves the others alone, so a scene can darken the zenith
-- without having to restate a horizon it was happy with.
SELECT sky_set(p_fill => 0.02);
SELECT ok((SELECT near(fill, 0.02) FROM sky)
      AND (SELECT near(v3_len(horizon - ROW(0.30,0.10,0.05)::vec3), 0.0, 1e-12)
             FROM sky),
          'sky_set changes only the fields it is given');

SELECT sky_reset();
SELECT ok((SELECT near(v3_len(horizon - ROW(0.62,0.76,0.94)::vec3), 0.0, 1e-12)
                AND near(v3_len(zenith - ROW(0.20,0.40,0.86)::vec3), 0.0, 1e-12)
                AND near(fill, 0.09) FROM sky),
          'sky_reset restores daylight');

-- The claim the whole feature rests on: a scene can darken its environment,
-- and the frame gets darker.  Rendering it is the only honest check -- the sky
-- reaches a pixel three ways, as the background behind a miss, as the ambient
-- fill on a diffuse surface, and as whatever a metal reflects, and a test on
-- the function alone would miss any of the three being left unwired.
-- render() drops and recreates `img`, so it cannot be called from inside a
-- query that is also reading it -- that raises "being used by active queries".
-- Every render below is its own statement for that reason.
SELECT render(48, 32, 1, 3);
CREATE TEMP TABLE sky_bright AS SELECT avg(r + g + b) AS lum FROM img;

SELECT sky_set(ROW(0.05, 0.05, 0.06)::vec3, ROW(0.01, 0.01, 0.02)::vec3);
SELECT render(48, 32, 1, 3);
SELECT ok((SELECT avg(r + g + b) FROM img) < lum * 0.65,
          'a scene that darkens its sky renders darker')
FROM sky_bright;

-- Background and fill are separate knobs, and this is what separates them: the
-- sky the camera sees directly is untouched while the ambient on the floor
-- goes to nothing.  Folded into one brightness, this would be impossible.
SELECT sky_reset();
SELECT render(48, 32, 1, 3);
CREATE TEMP TABLE sky_fill_on AS
SELECT (SELECT avg(r + g + b) FROM img WHERE y < 6)  AS top,
       (SELECT avg(r + g + b) FROM img WHERE y > 25) AS bottom;

SELECT sky_set(p_fill => 0.0);
SELECT render(48, 32, 1, 3);
SELECT ok((SELECT near(avg(r + g + b), top, 1.0) FROM img WHERE y < 6)
      AND (SELECT avg(r + g + b) FROM img WHERE y > 25) < bottom - 3.0,
          'fill dims the floor without touching the sky behind it')
FROM sky_fill_on;

DROP TABLE sky_bright, sky_fill_on;
SELECT sky_reset();
SELECT render(48, 32, 1, 3);

-- A light at the origin has no direction, so it is refused rather than
-- silently producing a NULL that would poison the radiance sum.
SELECT ok(raises($$INSERT INTO light (name, p) VALUES ('nowhere', ROW(0,0,0)::vec3)$$),
          'a light at the world origin is refused');

\echo
\echo == area lights ==

-- A 3x2 panel two units up the z axis, facing back down it at the origin.
-- The order of the extents is what aims it: u x v is the facing, so swapping
-- them turns the light around.
CREATE OR REPLACE FUNCTION l_box() RETURNS light AS $$
  SELECT ROW(0, 'box', v3(0,0,2), v3(1,1,1), 100.0, 0.0, 420.0, v3(0,0,1),
             v3(0,1.5,0), v3(1,0,0), 3,
             v3_unit(v3_cross(v3(0,1.5,0), v3(1,0,0))))::light
$$ LANGUAGE sql IMMUTABLE;

-- The same panel turned sixty degrees about y, so that it still sits in the
-- same place and is still the same size, and only its facing has changed.
CREATE OR REPLACE FUNCTION l_box60() RETURNS light AS $$
  SELECT ROW(0, 'box60', v3(0,0,2), v3(1,1,1), 100.0, 0.0, 420.0, v3(0,0,1),
             v3(0,1.5,0), v3(0.5, 0, sqrt(3.0)/2.0), 3,
             v3_unit(v3_cross(v3(0,1.5,0), v3(0.5, 0, sqrt(3.0)/2.0))))::light
$$ LANGUAGE sql IMMUTABLE;

SELECT ok((SELECT count(*) FROM light_sample(l_box(), 7)) = 9,
          'a light of samples n yields n squared samples per hit');

-- Every sample is on the panel.  Checked by projecting onto the two extent
-- axes, because that is the statement -- "inside the rectangle" -- rather than
-- a bounding box that would also accept the corners of the cube around it.
SELECT ok(bool_and(abs(v3_dot(s.p - (l_box()).p, v3(1,0,0))) <= 1.0
               AND abs(v3_dot(s.p - (l_box()).p, v3(0,1,0))) <= 1.5),
          'every sample lands on the panel and none outside it')
FROM light_sample(l_box(), 7) AS s;

-- Stratified, not merely random: n squared samples occupy n squared distinct
-- cells.  This is the property that stops a run of samples clumping, and it is
-- invisible in an image until the sample count is low enough to matter.
SELECT ok(count(DISTINCT (cu, cv)) = 9, 'the samples cover every cell exactly once')
FROM light_sample(l_box(), 7) AS s,
     LATERAL (SELECT least(2, greatest(0, floor((v3_dot(s.p - (l_box()).p, v3(1,0,0))
                                                 / 1.0 + 1.0) * 1.5)::int)),
                     least(2, greatest(0, floor((v3_dot(s.p - (l_box()).p, v3(0,1,0))
                                                 / 1.5 + 1.0) * 1.5)::int)))
             AS c(cu, cv);

-- Reproducible, because it is a hash of the hit and not a random(): the same
-- frame rendered twice is the same bytes, which the golden hashes below rely on.
SELECT ok((SELECT array_agg(p ORDER BY s) FROM light_sample(l_box(), 7))
        = (SELECT array_agg(p ORDER BY s) FROM light_sample(l_box(), 7)),
          'one hit samples the same points every time it is asked');

-- ...and decorrelated, which is the entire reason the sample depends on the
-- hit at all.  Two hits agreeing would be N^2 point lights again.
SELECT ok((SELECT array_agg(p ORDER BY s) FROM light_sample(l_box(), 7))
       <> (SELECT array_agg(p ORDER BY s) FROM light_sample(l_box(), 8)),
          'two different hits look at different parts of the light');

-- A point light has one place to be sampled, and the extent arithmetic must
-- leave it exactly there rather than near it.
SELECT ok((SELECT count(*) FROM light_sample(l_pt(), 7)) = 1
      AND (SELECT p FROM light_sample(l_pt(), 7)) = (l_pt()).p,
          'a point light samples its own position, exactly');

-- The aim is the part with a sign in it, and a panel facing away from its
-- subject lights nothing at all -- so this is worth pinning rather than
-- eyeballing.  The insert is its own statement because a row written by a
-- function is not visible to the rest of the statement that called it.
SELECT light_softbox('t_sb', v3(4,3,0), v3(0,1,0), 3.0, 2.0, 2, 50.0);
SELECT ok(near(v3_dot(nrm, v3_unit(v3(0,1,0) - v3(4,3,0))), 1.0)
      AND near(v3_len(u) * 2.0, 3.0) AND near(v3_len(v) * 2.0, 2.0),
          'a softbox faces the point it was aimed at, at the size asked for')
FROM light WHERE name = 't_sb';
DELETE FROM light WHERE name = 't_sb';

SELECT ok(raises($$SELECT light_softbox('bad-w', v3(4,3,0), v3(0,1,0), 0.0, 2.0)$$),
          'a softbox with a non-positive width is refused');
SELECT ok(raises($$SELECT light_softbox('bad-h', v3(4,3,0), v3(0,1,0), 2.0, -1.0)$$),
          'a softbox with a non-positive height is refused');
SELECT ok(raises($$SELECT light_softbox('bad-aim', v3(4,3,0), v3(4,3,0), 2.0, 2.0)$$),
          'a softbox aimed at its own position is refused');

-- A panel emits into the hemisphere it faces.  Behind it there is nothing to
-- trace toward, and rejecting that in wants_light saves the shadow ray too.
SELECT ok(wants_light(v3(0,0,-1), h_front, m_floor(), l_box(), (l_box()).p)
      AND NOT wants_light(v3(0,0,1), h_back, m_floor(), l_box(), (l_box()).p),
          'a panel lights what it faces and nothing behind it')
FROM (SELECT ROW(1.0, (m_floor()).mat_id, v3(0,0,0), v3(0,0,1), false)::hit,
             ROW(1.0, (m_floor()).mat_id, v3(0,0,4), v3(0,0,1), false)::hit)
     AS q(h_front, h_back);

-- The emitter's own foreshortening.  Isolated by turning the panel rather than
-- by moving the surface, because moving it would change the distance and the
-- surface's own cosine at the same time and the ratio would measure all three:
-- same hit, same point on the light, same everything but the facing, and a
-- panel seen at sixty degrees delivers half.
--
-- A point light has no orientation and therefore no such factor, which is why
-- nrm is NULL there rather than some default direction, and why every reader
-- of it tests for NULL instead of folding it into a greatest().
SELECT ok(near(v3_maxc(light_rad(v3(0,0,-1), h, m_floor(), l_box60(),
                                 (l_box()).p, v3(1,1,1)))
               / v3_maxc(light_rad(v3(0,0,-1), h, m_floor(), l_box(),
                                   (l_box()).p, v3(1,1,1))),
               0.5, 1e-9),
          'the panel delivers its cosine, so sixty degrees off axis is half')
FROM (SELECT ROW(1.0, (m_floor()).mat_id, v3(0,0,0), v3(0,0,1), false)::hit)
     AS q(h);

-- Samples average rather than accumulate, or an area light would be its own
-- sample count times too bright.  Zero extent makes the samples coincide, so
-- nine of them must come to exactly the one a point light casts.
SELECT ok(near(v3_maxc(light_rad(v3(0,-1,0), h, m_floor(), l_wide,
                                 (l_wide).p, v3(1,1,1)))
               * 9.0,
               v3_maxc(light_rad(v3(0,-1,0), h, m_floor(), l_pt(), v3(1,1,1)))),
          'nine samples of one emitter add up to the emitter')
FROM (SELECT ROW(1.0, (m_floor()).mat_id, v3(-6,0,4), v3(0,1,0), false)::hit) AS q(h),
     LATERAL (SELECT ROW((l_pt()).light_id, 'wide', (l_pt()).p, (l_pt()).col,
                         (l_pt()).pow, 0.0, 420.0, (l_pt()).sky_dir,
                         v3(0,0,0), v3(0,0,0), 3, NULL)::light) AS u(l_wide);

SELECT ok(raises($$INSERT INTO light (name, p, samples) VALUES ('none', v3(1,1,1), 0)$$),
          'a light must take at least one sample');

-- The golden hashes are the Docker/Linux contract: scene construction calls
-- libm trig functions, and native macOS builds have produced different hashes
-- for all three image goldens.  Run the suite in the Docker image for the
-- canonical values; a native build can differ on exact libm-dependent checks
-- such as these hashes.
--
-- The golden hash for the sampled path.  The renderer does not call
-- light_sample -- it inlines the same arithmetic, because the function form
-- costs 3.3x on the shadow phase -- so this is what holds the copy to the
-- original: any drift in either moves these bytes.
DELETE FROM light;
SELECT light_softbox('key', ROW(5.2, 4.6, -2.4)::vec3, ROW(0, 1, 0)::vec3,
                     4.0, 4.0, 2, 125.0, ROW(1.00, 0.96, 0.88)::vec3, 22.0);
SELECT render(48, 32, 1, 3);
SELECT ok(md5(string_agg(r || ',' || g || ',' || b, ';' ORDER BY y, x))
          = 'a22f92cc84cec144b84087cb0c1c81ac',
          'an area-light frame matches its recorded hash') FROM img;

-- A frame is a function of the scene, not of the session that built it.
--
-- The jitter is keyed on the light's position, and the obvious alternative --
-- its light_id -- is wrong for a reason that hides well: an identity column
-- counts how many rows have ever been inserted, so the same softbox described
-- the same way samples the light differently depending on what else the
-- connection did first.  It was caught by the suite's golden hashes disagreeing
-- with the identical render from a fresh psql, which is a bad way to find out.
DELETE FROM light;
SELECT light_softbox('again', ROW(5.2, 4.6, -2.4)::vec3, ROW(0, 1, 0)::vec3,
                     3.0, 3.0, 2, 125.0);
SELECT render(48, 32, 1, 3);
CREATE TEMP TABLE t_seq AS
SELECT md5(string_agg(r || ',' || g || ',' || b, ';' ORDER BY y, x)) AS h FROM img;

DELETE FROM light;
SELECT light_softbox('burn', ROW(1, 1, 1)::vec3, ROW(0, 0, 0)::vec3, 1, 1, 1, 1);
DELETE FROM light;
SELECT light_softbox('again', ROW(5.2, 4.6, -2.4)::vec3, ROW(0, 1, 0)::vec3,
                     3.0, 3.0, 2, 125.0);
SELECT ok((SELECT count(DISTINCT light_id) FROM light) = 1
      AND (SELECT light_id FROM light) > 1,
          'the second light really did get a different id');
SELECT render(48, 32, 1, 3);
SELECT ok(t_seq.h = again.h,
          'the same softbox renders the same frame whatever its row id is')
FROM t_seq,
     LATERAL (SELECT md5(string_agg(r || ',' || g || ',' || b, ';' ORDER BY y, x))
              AS h FROM img) AS again;
DROP TABLE t_seq;

-- What the feature is for, and what says it is unbiased, measured on the floor
-- under the ball -- the deepest part of the shadow and the darkest thing in
-- the frame.
--
-- A panel shrunk to almost nothing must reproduce the point light it replaced.
-- That is the check worth having, because everything the sampling adds --
-- nine rays where there was one, a hash per ray, a cosine, a 1/9 weight --
-- has to cancel exactly when there is nothing to sample.  A stratification
-- that drifted off the panel, or a weight that did not average, would show
-- here as a shadow that is not the same shadow.
DELETE FROM light;
INSERT INTO light (name, p, col, pow, sky_k)
VALUES ('key', ROW(5.2, 4.6, -2.4)::vec3, ROW(1.00, 0.96, 0.88)::vec3,
        125.0, 22.0);
SELECT render(64, 44, 1, 3);
CREATE TEMP TABLE t_umbra AS
SELECT min(r) AS dark, count(*) FILTER (WHERE r < 60) AS n FROM img WHERE y >= 26;

DELETE FROM light;
SELECT light_softbox('key', ROW(5.2, 4.6, -2.4)::vec3, ROW(0, 1, 0)::vec3,
                     0.05, 0.05, 3, 125.0, ROW(1.00, 0.96, 0.88)::vec3, 22.0);
SELECT render(64, 44, 1, 3);
SELECT ok(tiny.dark = pt.dark AND tiny.n = pt.n,
          'a panel shrunk to a point casts the shadow a point light casts')
FROM t_umbra AS pt,
     LATERAL (SELECT min(r) AS dark, count(*) FILTER (WHERE r < 60) AS n
              FROM img WHERE y >= 26) AS tiny;

-- Grown, the same emitter eats its own umbra: fewer pixels are fully in
-- shadow, and the darkest of them is no longer as dark, because most of the
-- panel is still visible from inside what used to be the shadow.
DELETE FROM light;
SELECT light_softbox('key', ROW(5.2, 4.6, -2.4)::vec3, ROW(0, 1, 0)::vec3,
                     6.0, 6.0, 3, 125.0, ROW(1.00, 0.96, 0.88)::vec3, 22.0);
SELECT render(64, 44, 1, 3);
SELECT ok(big.n < pt.n AND big.dark > pt.dark,
          'a panel with area eats the umbra a point light leaves')
FROM t_umbra AS pt,
     LATERAL (SELECT min(r) AS dark, count(*) FILTER (WHERE r < 60) AS n
              FROM img WHERE y >= 26) AS big;
DROP TABLE t_umbra;

SELECT scene_default();

\echo
\echo == inlining ==

-- The engine's whole strategy is that these functions are macro-expanded into
-- the queries that call them, and PostgreSQL abandons that silently when an
-- argument gets too big for a parameter the body names more than once.  There
-- is no plan difference and no row-count difference when it happens -- only a
-- slower clock -- so it is worth pinning down the two places where the failure
-- is cheaply visible.

-- The camera basis over constant arguments must still reduce to literal
-- vectors.  It did not for a long while: v3_unit over a whole vec3 names its
-- argument twenty-one times, which put cam_w over the threshold and left the
-- entire basis as live calls.
SELECT ok(plan_of('SELECT cam_w(cam_from(), cam_at())') NOT LIKE '%cam_%'
      AND plan_of('SELECT cam_u(cam_w(cam_from(), cam_at()))') NOT LIKE '%cam_%'
      AND plan_of('SELECT cam_v(cam_w(cam_from(), cam_at()),
                                cam_u(cam_w(cam_from(), cam_at())))')
            NOT LIKE '%cam_%',
          'the camera basis folds to literal vectors before execution');

-- And cam_dir must fold at the shape the renderer actually calls it, which is
-- now two things at once: device coordinates materialised by a LATERAL, and
-- the basis arriving from PL/pgSQL locals as Params.  Both matter.  Without
-- the `OFFSET 0` the subquery is pulled up, the arithmetic is spliced back
-- into the argument, and v3_unit stops inlining -- that is not hypothetical,
-- it is what this test caught once.  The Params are the newer half: the basis
-- used to be a foldable constant and is now per-render, and it is only
-- because a Param costs nothing to inline over that this still holds.
CREATE OR REPLACE FUNCTION cam_dir_plan() RETURNS text AS $$
DECLARE
  cu vec3; cv vec3; cw vec3; cth float8;
  r text; acc text := '';
BEGIN
  cw  := cam_w(cam_from(), cam_at());
  cu  := cam_u(cw);
  cv  := cam_v(cw, cu);
  cth := tan(radians(cam_fov()) / 2.0);
  FOR r IN EXECUTE
    'EXPLAIN (VERBOSE, COSTS OFF)
     SELECT cam_dir(t.nx, t.ny, 1.5, $1, $2, $3, $4)
     FROM generate_series(1,1) g,
          LATERAL (SELECT g / 10.0, g / 20.0 OFFSET 0) AS t(nx, ny)'
    USING cu, cv, cw, cth
  LOOP acc := acc || r || E'\n'; END LOOP;
  RETURN acc;
END $$ LANGUAGE plpgsql;

SELECT ok(cam_dir_plan() NOT LIKE '%cam_dir%'
      AND cam_dir_plan() NOT LIKE '%v3_unit%',
          'cam_dir inlines completely at the renderer''s call shape');

-- The slab and triangle tests are the hot path; if either stops inlining the
-- engine loses several times more than any tuning gains back.
SELECT ok(plan_of('SELECT box_hit(t.ox,t.oy,t.oz,t.ivx,t.ivy,t.ivz,
                                  t.lox,t.loy,t.loz,t.hix,t.hiy,t.hiz)
                   FROM (SELECT r.ox,r.oy,r.oz,r.ivx,r.ivy,r.ivz,
                                b.lox,b.loy,b.loz,b.hix,b.hiy,b.hiz
                         FROM (SELECT 0.0 ox,0.0 oy,0.0 oz,
                                      1.0 ivx,1.0 ivy,1.0 ivz) r,
                              mesh_box b) t')
            NOT LIKE '%box_hit%',
          'the slab test folds into its caller');

\echo
\echo == end to end ==

-- What the picture actually is.
--
-- Every other image assertion below is either a shape check or a comparison of
-- two renders made by the same code, and none of them says what belongs at a
-- given pixel.  The cost of that is exact and was measured rather than feared:
-- swapping the arguments of cam_u's cross product mirrors the entire frame left
-- to right, and the whole suite passes.  So does halving the exposure, and so
-- does anything else that is wrong everywhere at once, because "wrong
-- everywhere" is indistinguishable from "different" to a check that only
-- compares one render against another.
--
-- The hash is over `img` rather than over the encoded PNG on purpose.  The
-- encoder has its own section and its own vectors; folding it in here would
-- mean every change to a Huffman tree or a filter heuristic arrives looking
-- like a change to the renderer, which is the failure that makes golden tests
-- get deleted.  This one moves when the image moves.
--
-- Reproducibility is not assumed: both values hold across sessions, at 64 kB
-- work_mem, and with parallelism forced on.  They can be, because a render
-- reads temporary tables and PostgreSQL will not parallelise that, so the
-- order the per-pixel float8 sums accumulate in is fixed.
--
SELECT render(48, 32, 1, 3);
SELECT ok(md5(string_agg(r || ',' || g || ',' || b, ';' ORDER BY y, x))
          = '26217a985f0d81003f5c0e7ffc088278',
          'a one-sample frame matches its recorded hash') FROM img;

-- The second render is not a bigger copy of the first, and the divisor is why.
-- `1/(aa*aa)` is the only place the sample count reaches shading, and at aa = 1
-- it is 1 whichever way it is spelled -- so `1/aa` renders the hash above
-- unchanged.  Measured: mutating it leaves the one-sample hash identical and
-- this one different.  Every render in this file was aa = 1 before this line,
-- which left the expression that turns samples into a pixel unwitnessed.
SELECT render(48, 32, 2, 3);
SELECT ok(md5(string_agg(r || ',' || g || ',' || b, ';' ORDER BY y, x))
          = 'fca176a962dc79af6939314eb250d672',
          'a four-sample frame matches its recorded hash') FROM img;

SELECT render(24, 16, 1, 3);
SELECT ok(count(*) = 24 * 16, 'render fills every pixel exactly once') FROM img;
SELECT ok(bool_and(r BETWEEN 0 AND 255 AND g BETWEEN 0 AND 255 AND b BETWEEN 0 AND 255),
          'all samples are within 8-bit range') FROM img;
SELECT ok(count(DISTINCT (r,g,b)) > 8, 'the render is not a flat fill') FROM img;
SELECT ok(length(p) = 8 + 25 + 12 + length(png_idat(p)) + 12,
          'PNG length is signature + IHDR + IDAT + IEND')
FROM (SELECT png_encode(24, 16, png_scanlines('img'))) AS q(p);

-- Filters are a claim about *predicting* bytes, never about changing them, so
-- every type has to reconstruct the identical image.  Forcing each in turn is
-- what makes this discriminating: the adaptive path picks whichever filter is
-- cheapest per row and can leave a broken one untouched for an entire render.
SELECT ok(bool_and(png_unfilter(png_scanlines('img', f), 24, 16)
                   = png_unfilter(png_scanlines('img', 0), 24, 16)),
          'all five filter types reconstruct the same pixels')
FROM generate_series(0, 4) AS f;

SELECT ok(png_unfilter(png_scanlines('img'), 24, 16)
          = png_unfilter(png_scanlines('img', 0), 24, 16)
          AND png_unfilter(png_scanlines('img', -2), 24, 16)
          = png_unfilter(png_scanlines('img', 0), 24, 16),
          'both filter-choosing modes reconstruct the same pixels');

-- The default measures rather than predicts, so it can never be beaten by
-- either of the candidates it chose between -- at the level it measured them
-- at, which is the whole of the guarantee and is worth spelling out.
--
-- png_scanlines trials both candidates at deflate level 1 for speed, and
-- png_encode then writes the winner at level 6.  Those two can disagree.  On a
-- soft-shadowed 24x16 frame they do: `none` wins the trial at 794 bytes
-- against 805, and at level 6 `sub` would have come out 2 bytes smaller, 791
-- against 793.  Two bytes in 793 is not worth trialling at level 6 -- that is
-- the expensive half of the encoder run twice -- but it does mean the strong
-- claim belongs at level 1, where it holds by construction, rather than at 6,
-- where it is merely usually true.
SELECT ok(length(deflate(png_scanlines('img'), 1))
          <= least(length(deflate(png_scanlines('img', 0), 1)),
                   length(deflate(png_scanlines('img', 1), 1))),
          'the chosen filter is no worse than either candidate it measured');

SELECT ok(bool_and(ft BETWEEN 0 AND 4), 'every scanline carries a legal filter byte')
FROM generate_series(0, 15) AS y,
     LATERAL (SELECT get_byte(png_scanlines('img'), y * (24 * 3 + 1))) AS q(ft);

-- The per-row chooser (-2) has to actually choose: for every row, the filter it
-- marks must be the one with the smallest sum of absolute signed residuals.
--
-- The oracle is the forced-filter output itself, which is what keeps this from
-- being a copy of the implementation -- the costs below are summed from the
-- bytes png_scanlines(img, f) really emitted, not from a second evaluation of
-- the predictors.  Ties go to the lower filter number on both sides.
SELECT ok(bool_and(best.f = chosen.f),
          'each scanline is marked with the cheapest of the five filters')
FROM (SELECT DISTINCT ON (y) y, f
      FROM (SELECT y, f, sum(least(v, 256 - v)) AS c
            FROM generate_series(0, 4) AS f,
                 LATERAL (SELECT png_scanlines('img', f)) AS s(b),
                 generate_series(0, 15) AS y,
                 generate_series(0, 24 * 3 - 1) AS i,
                 LATERAL (SELECT get_byte(b, y * (24 * 3 + 1) + 1 + i)) AS q(v)
            GROUP BY y, f) AS cost
      ORDER BY y, c, f) AS best
     JOIN (SELECT y, get_byte(png_scanlines('img', -2), y * (24 * 3 + 1)) AS f
           FROM generate_series(0, 15) AS y) AS chosen USING (y);

-- IHDR is the one part of a PNG that says what the rest of it means, and until
-- there was a decoder here nothing read it back.  Colour type 2 is the claim
-- that a pixel is three bytes; the inflated length is what makes that claim
-- checkable rather than decorative.
SELECT ok(get_byte(p, 16) * 16777216 + get_byte(p, 17) * 65536
        + get_byte(p, 18) * 256 + get_byte(p, 19) = 24
      AND get_byte(p, 20) * 16777216 + get_byte(p, 21) * 65536
        + get_byte(p, 22) * 256 + get_byte(p, 23) = 16
      AND get_byte(p, 24) = 8      -- bits per sample
      AND get_byte(p, 25) = 2      -- truecolour: three samples, no alpha
      AND get_byte(p, 26) = 0      -- compression method: deflate
      AND get_byte(p, 27) = 0      -- filter method: the five adaptive filters
      AND get_byte(p, 28) = 0      -- not interlaced
      AND length(zlib_inflate(png_idat(p))) = 16 * (24 * 3 + 1),
          'IHDR describes the image that was actually written')
FROM (SELECT png_encode(24, 16, png_scanlines('img'))) AS q(p);

-- The whole loop, inside the database: pixels to PNG and back.  GIF assembly
-- uses the same decoding path; this check asks directly whether the bytes are
-- right rather than only how long they are.
SELECT ok(png_unfilter(zlib_inflate(png_idat(p)), 24, 16)
          = (SELECT decode(string_agg(lpad(to_hex(r), 2, '0') || lpad(to_hex(g), 2, '0')
                                   || lpad(to_hex(b), 2, '0'), '' ORDER BY y, x), 'hex')
             FROM img),
          'a PNG decodes back to the exact pixels it was made from')
FROM (SELECT png_encode(24, 16, png_scanlines('img'))) AS q(p);

SELECT ok(raises($$SELECT png_idat('\x0011223344556677'::bytea)$$),
          'png_idat refuses something that is not a PNG');
SELECT ok(raises($$SELECT png_unfilter('\x0000'::bytea, 24, 16)$$),
          'png_unfilter refuses scanlines of the wrong length');

-- The two halves of "lights are rows": a second light must travel the whole
-- pipeline -- its own shadow ray per lit hit, its own row in every pair join,
-- its own term in every sum -- and it must change the picture by exactly what
-- it emits.  A light emitting nothing is the sharper of the two checks: it
-- drags all of that machinery through the renderer and must still be invisible.
DROP TABLE IF EXISTS one_light;
CREATE TEMP TABLE one_light AS SELECT * FROM img;

INSERT INTO light (name, p, col, pow)
VALUES ('dark', ROW(-4.0, 6.0, 5.0)::vec3, ROW(0, 0, 0)::vec3, 90.0);
SELECT render(24, 16, 1, 3);
SELECT ok(count(*) = 0, 'a light that emits nothing changes no pixel')
FROM img i JOIN one_light o USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (o.r, o.g, o.b);
DELETE FROM light WHERE name = 'dark';

INSERT INTO light (name, p, col, pow)
VALUES ('fill', ROW(-5.0, 3.0, 4.0)::vec3, ROW(0.25, 0.40, 1.00)::vec3, 140.0);
SELECT render(24, 16, 1, 3);
SELECT ok(count(*) > 20, 'a blue fill light lifts the blue channel of the frame')
FROM img i JOIN one_light o USING (x, y) WHERE i.b > o.b;
DELETE FROM light WHERE name = 'fill';

\echo
\echo == adaptive sampling ==

-- An adaptive frame is not an approximation of a uniform one, and this is the
-- check that says so.  Every pixel in it is bit-for-bit a pixel of one of two
-- renders that already exist: the coarse frame where nothing was refined, the
-- fine frame where something was.  That holds because a refined pixel throws
-- its coarse sample away and re-samples on exactly the grid a uniform render
-- would have used, so there is no third value anywhere in the image and no
-- tolerance anywhere in this file.
--
-- It got sharper when the key light became a panel.  A refined pixel is traced
-- in a pass that carries only the refined pixels, so its hits are numbered
-- differently than the same samples are in a uniform frame -- and an area light
-- keyed on the hit *id* would therefore sample the light somewhere else and
-- break this outright, at 588 of these 1536 pixels.  Keying on the hit's
-- position instead is what keeps it true, because a re-traced sample lands on
-- the same point to the last bit.
--
-- It is also the check that would catch the mistake worth worrying about.
-- Keeping the coarse sample instead of discarding it, or dividing by the wrong
-- count, produces a picture that looks entirely plausible -- slightly wrong
-- only at the pixels that were refined, which are the pixels a reader is least
-- able to eyeball.
SELECT render(48, 32, 1, 3);
CREATE TEMP TABLE aa_coarse AS SELECT * FROM img;
SELECT render(48, 32, 2, 3);
CREATE TEMP TABLE aa_fine AS SELECT * FROM img;
SELECT render(48, 32, 2, 3, 1.35, 0.01, false, cam_from(), cam_at(), cam_fov(), 16);

SELECT ok(count(*) = 0, 'every pixel of an adaptive frame comes from one of the two uniform ones')
FROM img i JOIN aa_coarse c USING (x, y) JOIN aa_fine f USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (c.r, c.g, c.b)
  AND (i.r, i.g, i.b) IS DISTINCT FROM (f.r, f.g, f.b);

-- ... and it has to have refined something, or the check above is satisfied by
-- a renderer that ignores the threshold entirely.
SELECT ok(count(*) > 0, 'an adaptive frame differs from the coarse one it began as')
FROM img i JOIN aa_coarse c USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (c.r, c.g, c.b);

-- The two ends of the threshold.  Above the largest contrast 8-bit channels
-- can hold, nothing is selected and the second pass never runs; the frame is
-- the one-sample frame exactly.
SELECT render(48, 32, 2, 3, 1.35, 0.01, false, cam_from(), cam_at(), cam_fov(), 255);
SELECT ok(count(*) = 0, 'a threshold no pair of pixels can exceed refines nothing')
FROM img i JOIN aa_coarse c USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (c.r, c.g, c.b);

-- Lowering it can only ever select more pixels, since the test is a strict
-- inequality against one number -- so the frame it produces must agree with
-- the fine render everywhere the stricter one did, and possibly further.
SELECT render(48, 32, 2, 3, 1.35, 0.01, false, cam_from(), cam_at(), cam_fov(), 64);
CREATE TEMP TABLE aa_loose AS SELECT * FROM img;
SELECT render(48, 32, 2, 3, 1.35, 0.01, false, cam_from(), cam_at(), cam_fov(), 4);
SELECT ok((SELECT count(*) FROM img i JOIN aa_fine f USING (x, y)
           WHERE (i.r, i.g, i.b) = (f.r, f.g, f.b))
       >= (SELECT count(*) FROM aa_loose l JOIN aa_fine f USING (x, y)
           WHERE (l.r, l.g, l.b) = (f.r, f.g, f.b)),
          'a lower threshold agrees with the fine render on no fewer pixels');

-- Refining a one-sample render to one sample is not a request that can mean
-- anything, and it costs a whole second pass to honour literally.
SELECT render(48, 32, 1, 3, 1.35, 0.01, false, cam_from(), cam_at(), cam_fov(), 1);
SELECT ok(count(*) = 0, 'a refinement rate equal to the base rate is not a refinement')
FROM img i JOIN aa_coarse c USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (c.r, c.g, c.b);

\echo
\echo == camera ==

-- A camera moved along its own view axis must change the picture.  This looks
-- like a strange thing to single out until you notice it is the one motion
-- that leaves cam_dir's output *identical*: the basis is built from
-- unit(from - at), so sliding the eye toward the target rescales that vector
-- and normalises back to the same w, u and v.  Only the ray origin differs.
--
-- So an implementation that threads the new camera into the direction and
-- leaves the origin reading the old constant renders this case bit-identical
-- while looking entirely correct from every other angle.  That is exactly the
-- bug this check was written for, and it is why moving the camera sideways
-- would not have caught it.
CREATE TEMP TABLE cam_far AS SELECT * FROM img WHERE false;
SELECT render(48, 32, 1, 3);
INSERT INTO cam_far SELECT * FROM img;

SELECT render(48, 32, 1, 3, 1.35, 0.01, false,
              v3((cam_at()).x + ((cam_from()).x - (cam_at()).x) * 0.5,
                 (cam_at()).y + ((cam_from()).y - (cam_at()).y) * 0.5,
                 (cam_at()).z + ((cam_from()).z - (cam_at()).z) * 0.5),
              cam_at(), cam_fov());
SELECT ok(count(*) > 0, 'dollying the camera along its view axis changes the frame')
FROM img i JOIN cam_far f USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (f.r, f.g, f.b);

-- ... and passing the defaults explicitly must change nothing at all.
SELECT render(48, 32, 1, 3, 1.35, 0.01, false, cam_from(), cam_at(), cam_fov());
SELECT ok(count(*) = 0, 'an explicit default camera renders the default frame')
FROM img i JOIN cam_far f USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (f.r, f.g, f.b);

-- A wider field of view must see more than a narrow one.  Checked on the sky:
-- the scene sits below the horizon line, so widening the lens can only add
-- background, never remove it.
SELECT render(48, 32, 1, 3, 1.35, 0.01, false, cam_from(), cam_at(), 20.0);
CREATE TEMP TABLE cam_narrow AS SELECT * FROM img;
SELECT render(48, 32, 1, 3, 1.35, 0.01, false, cam_from(), cam_at(), 80.0);
SELECT ok((SELECT count(*) FROM img WHERE b > r AND b > g)
        > (SELECT count(*) FROM cam_narrow WHERE b > r AND b > g),
          'a wider field of view puts more sky in the frame');


\echo == frames ==

-- The camera is a property of the view, so a degenerate one is refused where
-- it is written down rather than diagnosed later as a divide by zero.
SELECT ok(raises($$INSERT INTO frame (name, w, h, cam_from, cam_at)
                   VALUES ('degenerate', 8, 8, v3(1,1,1), v3(1,1,1))$$),
          'a frame whose camera sits on its own target is refused');
SELECT ok(raises($$INSERT INTO frame (name, w, h, cam_fov) VALUES ('wide', 8, 8, 200.0)$$),
          'a frame with a field of view past a half turn is refused');

-- The direct render entry points enforce the same input contract as frame
-- rows rather than producing an empty image or a corrupt PNG.
SELECT ok(raises($$SELECT render(8, 8, 0)$$),
          'render refuses zero samples per pixel');
SELECT ok(raises($$SELECT render(0, 8, 1)$$)
      AND raises($$SELECT render(8, -1, 1)$$),
          'render refuses non-positive width and height');
SELECT ok(raises($$SELECT render(8, 8, 1, -1)$$),
          'render refuses a negative maximum depth');
SELECT ok(raises($$SELECT render(8, 8, 1, 1, 1.35, 0.01, false,
                                 cam_from(), cam_at(), 0.0)$$)
      AND raises($$SELECT render(8, 8, 1, 1, 1.35, 0.01, false,
                                 cam_from(), cam_at(), 180.0)$$),
          'render refuses a field of view outside (0, 180)');
SELECT ok(raises($$SELECT render(8, 8, 1, 1, 1.35, 0.01, false,
                                 cam_from(), cam_at(), cam_fov(), -1)$$),
          'render refuses a negative refinement threshold');
SELECT ok(raises($$SELECT render(8, 8, 1, 1, 1.35, 0.01, false,
                                 v3(1,1,1), v3(1,1,1))$$),
          'render refuses a camera sitting on its target');
SELECT ok(raises($$SELECT render_png(8, 8, 0)$$)
      AND raises($$SELECT render_gif(8, 8, 0)$$),
          'render_png and render_gif reject an invalid sample count');
SELECT ok((SELECT pg_get_function_arguments(oid) ~ 'maxdepth integer DEFAULT 5,'
           FROM pg_proc WHERE proname = 'render_png')
      AND (SELECT pg_get_function_arguments(oid) ~ 'maxdepth integer DEFAULT 5,'
           FROM pg_proc WHERE proname = 'render_gif'),
          'render_png and render_gif default to the same maxdepth as render');

-- A frame row is the description and the result together.
INSERT INTO frame (name, w, h, aa, maxdepth) VALUES ('t_frame', 48, 32, 1, 3);
SELECT render_frame('t_frame');
SELECT ok(substring(png from 1 for 8) = '\x89504e470d0a1a0a'::bytea
      AND length(png) > 100
      AND rendered_at IS NOT NULL
      AND elapsed_ms >= 0,
          'render_frame stores a PNG and its provenance on the row')
FROM frame WHERE name = 't_frame';

-- The kept PNG must be the same bytes the direct path produces, or the archive
-- is quietly a different picture from the one the renderer was asked for.
SELECT ok((SELECT png FROM frame WHERE name = 't_frame')
          = render_png(48, 32, 1, 3, 1.35),
          'a stored frame is byte-identical to rendering it directly');

-- Two frames differing only in camera must differ only as the camera does,
-- which is the whole basis of a camera move being a row rather than a feature.
INSERT INTO frame (name, w, h, aa, maxdepth, cam_from)
VALUES ('t_frame2', 48, 32, 1, 3, v3(-0.55, 2.35, -6.70));
SELECT render_frame('t_frame2');
SELECT ok((SELECT png FROM frame WHERE name = 't_frame')
       <> (SELECT png FROM frame WHERE name = 't_frame2'),
          'a frame rendered from the far side is a different picture');

SELECT ok(raises($$SELECT render_frame('no-such-frame')$$),
          'rendering a frame that does not exist is an error');

-- A refinement threshold is a setting of the view like the rest, so a frame
-- carrying one must produce what the same request produces by argument.  The
-- pair also pins the column against the argument order in render(): a refine
-- silently dropped on the way through leaves a frame that renders uniformly
-- and looks perfectly correct on its own.
INSERT INTO frame (name, w, h, aa, maxdepth, refine)
VALUES ('t_frame3', 48, 32, 2, 3, 16);
SELECT render_frame('t_frame3');
SELECT ok((SELECT png FROM frame WHERE name = 't_frame3')
          = render_png(48, 32, 2, 3, 1.35, cam_from(), cam_at(), cam_fov(), 16)
      AND (SELECT png FROM frame WHERE name = 't_frame3')
          <> render_png(48, 32, 2, 3, 1.35),
          'a frame that asks to be refined is refined, and differs from one that does not');

SELECT ok(raises($$INSERT INTO frame (name, w, h, refine) VALUES ('neg', 8, 8, -1)$$),
          'a frame with a negative refinement threshold is refused');

SELECT ok(raises($$INSERT INTO frame (name, w, h, delay_ms) VALUES ('back', 8, 8, -1)$$),
          'a frame that is shown for a negative time is refused');

DELETE FROM frame WHERE name LIKE 't_frame%';

-- An animation is a sequence of frame rows and nothing else, so what is checked
-- is that it takes the right rows, in order, at the rate they asked for.
INSERT INTO frame (name, w, h, aa, maxdepth, delay_ms)
VALUES ('t_anim1', 24, 16, 1, 2, 250);
INSERT INTO frame (name, w, h, aa, maxdepth, delay_ms, cam_from)
VALUES ('t_anim2', 24, 16, 1, 2, 40, v3(-0.55, 2.35, -6.70));
SELECT render_frame('t_anim1');
SELECT render_frame('t_anim2');

CREATE TEMP TABLE t_anim AS SELECT frames_gif('t_anim%') AS g;

SELECT ok(substring(g from 1 for 6) = convert_to('GIF89a', 'SQL_ASCII')
      AND get_byte(g, 6) + get_byte(g, 7) * 256 = 24
      AND get_byte(g, 8) + get_byte(g, 9) * 256 = 16
      AND substring(g from length(g) for 1) = '\x3b'::bytea,
          'frames_gif writes a GIF at the size of the frames it took')
FROM t_anim;

SELECT ok(position(convert_to('NETSCAPE2.0', 'SQL_ASCII') in g) > 0,
          'a sequence loops')
FROM t_anim;

-- Delays are carried per frame, in hundredths, in frame_id order.  A sequence
-- that quietly played every frame at one rate would look entirely plausible,
-- so this is checked against the rows rather than eyed: 250 ms is 25 = 0x19,
-- 40 ms is 4, both little-endian inside a graphic control extension.
SELECT ok(position('\x21f9040419000000'::bytea in g) > 0
      AND position('\x21f9040404000000'::bytea in g) > 0,
          'each frame carries its own delay, converted to hundredths')
FROM t_anim;

-- A sequence that silently dropped or repeated a frame would still be a valid
-- GIF, so the same rows are asked for one at a time and the sizes compared.
SELECT ok(length(g) > length(frames_gif('t_anim1'))
      AND position(convert_to('NETSCAPE2.0', 'SQL_ASCII') in frames_gif('t_anim1')) = 0,
          'two frames make a longer file than one, and one does not loop')
FROM t_anim;

SELECT ok(raises($$SELECT frames_gif('no-such-frame-%')$$),
          'asking for an animation of nothing is an error');

-- Frames of different sizes cannot share a screen descriptor, and silently
-- taking the first size would corrupt every later frame's pixel count.
INSERT INTO frame (name, w, h, aa, maxdepth) VALUES ('t_anim3', 32, 24, 1, 2);
SELECT render_frame('t_anim3');
SELECT ok(raises($$SELECT frames_gif('t_anim%')$$),
          'frames of different sizes are refused rather than mixed');

DROP TABLE t_anim;
DELETE FROM frame WHERE name LIKE 't_anim%';


\echo == the frame queue ==

-- The queue is the backlog, so an empty backlog has to be a value the driver
-- can loop on rather than an error it has to catch.
SELECT ok(render_next_frame() IS NULL,
          'the queue hands back nothing when every frame is rendered');

-- Frames come off in frame_id order, and a frame that has its bytes is no
-- longer in the queue at all -- which is the same clause that makes an
-- interrupted sequence resumable.
INSERT INTO frame (name, w, h, aa, maxdepth) VALUES ('t_q1', 24, 16, 1, 2);
INSERT INTO frame (name, w, h, aa, maxdepth) VALUES ('t_q2', 24, 16, 1, 2);

SELECT ok(render_next_frame()
          = (SELECT frame_id FROM frame WHERE name = 't_q1'),
          'the queue takes the oldest unrendered frame first');
SELECT ok(render_next_frame()
          = (SELECT frame_id FROM frame WHERE name = 't_q2'),
          'and then the next one');
SELECT ok(render_next_frame() IS NULL,
          'a frame that has been rendered is not offered again');

SELECT ok(count(*) = 2, 'both queued frames came out with their bytes')
FROM frame WHERE name LIKE 't_q%' AND png IS NOT NULL;

DELETE FROM frame WHERE name LIKE 't_q%';

\echo
\echo == regression ==

-- The renderer's inline transform must see a translated mesh, not only a
-- diagonal scale with a zero translation column.  The comparison is exact
-- because the baked and transformed spheres have identical geometry.
SELECT scene_default();
SELECT scene_clear();
SELECT mesh_add_quad('ground', 'checker-tile', 40.0);
SELECT mesh_add_sphere('ball', 'checker-tile', 1.00, v3(1.5, 1.25, -0.5), 16);
SELECT scene_reindex();
SELECT render(48, 32, 1, 2);
CREATE TEMP TABLE moved_baked AS SELECT * FROM img;

SELECT scene_clear();
SELECT mesh_add_quad('ground', 'checker-tile', 40.0);
SELECT mesh_add_sphere('ball', 'checker-tile', 1.00, v3(0,0,0), 16);
SELECT scene_reindex();
SELECT mesh_place('ball', m34_place(1.0, 0.0, v3(1.5, 1.25, -0.5)));
SELECT render(48, 32, 1, 2);
SELECT ok(count(*) = 0, 'the renderer draws a translated mesh exactly as a built one')
FROM img i JOIN moved_baked b USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (b.r, b.g, b.b);
DROP TABLE moved_baked;

-- A positive pitch turns +Y toward +Z.  Exact for a quarter turn.
SELECT ok(near((r).x, 0.0, 1e-12) AND near((r).y, 0.0, 1e-12)
      AND near((r).z, 1.0, 1e-12),
          'a positive pitch turns +Y toward +Z')
FROM (SELECT v3_rot(v3(0,1,0), 0.0, radians(90.0))) AS q(r);

-- The world box of a rotated mesh must bound all eight transformed corners.
SELECT scene_default();
SELECT mesh_place('ball', m34_place(1.0, radians(45.0), v3(0,0,0)));
SELECT ok(bool_and((w).x >= (mb.lo).x - 1e-9 AND (w).x <= (mb.hi).x + 1e-9
               AND (w).y >= (mb.lo).y - 1e-9 AND (w).y <= (mb.hi).y + 1e-9
               AND (w).z >= (mb.lo).z - 1e-9 AND (w).z <= (mb.hi).z + 1e-9),
          'a rotated mesh box bounds all eight transformed corners')
FROM bvh_node n JOIN mesh_box mb USING (mesh_id) JOIN mesh m USING (mesh_id),
     LATERAL (SELECT m34_point(m.xform, cx.x, cy.y, cz.z)
              FROM (VALUES ((n.lo).x), ((n.hi).x)) AS cx(x),
                   (VALUES ((n.lo).y), ((n.hi).y)) AS cy(y),
                   (VALUES ((n.lo).z), ((n.hi).z)) AS cz(z)) AS corner(w)
WHERE m.name = 'ball';
SELECT mesh_place('ball', m34_identity());

\echo == regression: optics ==

SELECT ok(fresnel_metal(1.0, v3(0.2,0.5,0.9)) = v3(0.2,0.5,0.9)
      AND fresnel_metal(0.0, v3(0.2,0.5,0.9)) = v3(1,1,1),
          'metal reflectance is its tint head-on and a perfect mirror at grazing');

SELECT ok(fresnel_schlick(0.5, 0.0) = 0.03125
      AND fresnel_schlick(0.0, 0.25) = 1.0,
          'Schlick is a fifth power of (1 - cos)');

SELECT ok((b).x = exp(-((m_glass()).absorb).x)
      AND (b).y = exp(-((m_glass()).absorb).y)
      AND (b).z = exp(-((m_glass()).absorb).z),
          'absorption uses each channel''s own coefficient')
FROM (SELECT beer(ROW(1.0, 0, v3(0,0,0), v3(0,1,0), true)::hit, m_glass())) AS q(b);

SELECT ok(chan_mask(1) = v3(1,0,0) AND chan_mask(2) = v3(0,1,0)
      AND chan_mask(3) = v3(0,0,1) AND chan_mask(0) = v3(1,1,1)
      AND ior_of(m_glass(), 1) = ((m_glass()).ior).x
      AND ior_of(m_glass(), 2) = ((m_glass()).ior).y
      AND ior_of(m_glass(), 3) = ((m_glass()).ior).z,
          'branch k masks to channel k and reads channel k''s index');

SELECT ok(sky_bg(v3(0,1,0)) = v3(0.20,0.40,0.86)
      AND sky_bg(v3(0,-1,0)) = v3(0.62,0.76,0.94),
          'the sky is deep at the zenith and pale at the horizon');

SELECT ok(mat_albedo(m_floor(), v3(0.5, 0.0, 0.5))
        = mat_albedo(m_floor(), v3(0.5, 7.0, 0.5))
      AND mat_albedo(m_floor(), v3(0.5, 0.0, 0.5))
       <> mat_albedo(m_floor(), v3(1.5, 0.0, 0.5))
      AND mat_albedo(m_floor(), v3(0.5, 0.0, 0.5))
       <> mat_albedo(m_floor(), v3(0.5, 0.0, 1.5)),
          'the checker varies with x and z and ignores y');

SELECT ok(near((s).x, (want).x, 1e-15) AND near((s).y, (want).y, 1e-15)
      AND near((s).z, (want).z, 1e-15),
          'a diffuse hit is albedo * (lights + fill sky) * (1 - kr)')
FROM (SELECT v3_unit(v3(0.3,-1,0.2))) AS q(d),
     (SELECT * FROM material WHERE name = 'checker-tile') AS m,
     sky sk,
     LATERAL (SELECT ROW(1.0, m.mat_id, v3(-6,0,4), v3(0,1,0), false)::hit) AS z(h),
     LATERAL (SELECT v3(0.4, 0.5, 0.6)) AS w(e),
     LATERAL (SELECT v3(0.7, 0.8, 0.9)) AS t(att),
     LATERAL (SELECT shade(q.d, z.h, t.att, m, w.e,
                           sk.horizon, sk.zenith, sk.fill)) AS r(s),
     LATERAL (SELECT t.att * mat_albedo(m, (z.h).p)
                   * (w.e + sky_bg((z.h).n, sk.horizon, sk.zenith) * sk.fill)
                   * (1.0 - least(m.kr_max,
                            fresnel_schlick(-v3_dot(q.d, (z.h).n), m.f0)))) AS g(want);

SELECT ok(v3_maxc(light_rad(v3(0,-1,0), h, m_metal(), l_key(), v3(1,1,1)))
       <> v3_maxc(light_rad(v3(0,-1,0), h, u.m_sharp, l_key(), v3(1,1,1))),
          'the specular lobe narrows when spec_e rises')
FROM (SELECT ROW(1.0, (m_metal()).mat_id, v3(0,1,0),
                 v3_unit(v3(0.3,1,0.1)), false)::hit) AS q(h),
     LATERAL (SELECT ROW((m_metal()).mat_id, 'sharp', (m_metal()).kind,
                     (m_metal()).albedo, (m_metal()).albedo2, (m_metal()).checker,
                     (m_metal()).tint, (m_metal()).ior, (m_metal()).absorb, 12.0,
                     (m_metal()).spec_k, (m_metal()).f0, (m_metal()).kr_max)::material)
       AS u(m_sharp);

SELECT ok(quantize(1.0, 1.0)
          = round(255.0 * power((1.0 + 1.0/(tone_white()*tone_white())) / 2.0,
                                1.0/2.2))::int
      AND quantize(1.0, 1.0)
         <> round(255.0 * (1.0 + 1.0/(tone_white()*tone_white())) / 2.0)::int,
          'quantize applies a 1/2.2 gamma, not a linear ramp');

\echo == regression: sampling and shadows ==

-- Supersampling averages samples rather than accumulating them.
SELECT render(32, 24, 1, 2);
CREATE TEMP TABLE audit_aa1 AS SELECT * FROM img;
SELECT render(32, 24, 2, 2);
SELECT ok(near(a2r, a1r, 3.0) AND near(a2g, a1g, 3.0) AND near(a2b, a1b, 3.0),
          'supersampling averages the samples rather than summing them')
FROM (SELECT avg(r), avg(g), avg(b) FROM audit_aa1) AS x(a1r, a1g, a1b),
     (SELECT avg(r), avg(g), avg(b) FROM img) AS y(a2r, a2g, a2b);
DROP TABLE audit_aa1;

-- A mesh standing beyond the light casts no shadow.
SELECT scene_clear();
INSERT INTO material (name, kind, albedo, checker, f0, kr_max)
VALUES ('matte', mat_diffuse(), ROW(0.8,0.8,0.8)::vec3, 0.0, 0.0, 0.0);
SELECT mesh_add_quad('ground', 'matte', 20.0);
SELECT scene_reindex();
SELECT render(32, 24, 1, 1);
CREATE TEMP TABLE unoccluded AS SELECT * FROM img;
SELECT mesh_add_quad('over', 'matte', 8.0, v3(6.0, 20.0, -3.0));
SELECT scene_reindex();
SELECT render(32, 24, 1, 1);
SELECT ok(count(*) = 0,
          'a mesh past the light does not shadow what the light reaches')
FROM img i JOIN unoccluded o USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (o.r, o.g, o.b);
DROP TABLE unoccluded;

-- The glass shadow is absorbed per channel.  maxdepth 0 keeps every camera
-- ray outside the glass, so beer() returns white and absorb reaches the image
-- only through the shadow pass.
SELECT scene_default();
UPDATE material SET absorb = ROW(0.28, 0.14, 0.16)::vec3 WHERE name = 'crown-glass';
SELECT render(40, 28, 1, 0);
CREATE TEMP TABLE tinted AS SELECT * FROM img;
UPDATE material SET absorb = ROW(0.28, 0.28, 0.28)::vec3 WHERE name = 'crown-glass';
SELECT render(40, 28, 1, 0);
SELECT ok(count(*) > 0, 'a glass shadow is absorbed per channel, not per material')
FROM img i JOIN tinted t USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (t.r, t.g, t.b);
UPDATE material SET absorb = ROW(0.28, 0.14, 0.16)::vec3 WHERE name = 'crown-glass';
DROP TABLE tinted;
SELECT scene_default();

\echo == regression: PNG and camera ==

SELECT ok(be32(1) = '\x00000001'::bytea
      AND be32(x'0a0b0c0d'::bigint) = '\x0a0b0c0d'::bytea,
          'a 32-bit PNG field is written most significant byte first');

SELECT ok(get_byte(p,16)*16777216 + get_byte(p,17)*65536
        + get_byte(p,18)*256 + get_byte(p,19) = 7
      AND get_byte(p,20)*16777216 + get_byte(p,21)*65536
        + get_byte(p,22)*256 + get_byte(p,23) = 3
      AND get_byte(p,24) = 8 AND get_byte(p,25) = 2
      AND get_byte(p,26) = 0 AND get_byte(p,27) = 0 AND get_byte(p,28) = 0,
          'IHDR reads back as 7x3, 8-bit, truecolour, no interlace')
FROM (SELECT png_encode(7, 3, decode(repeat('00' || repeat('102030', 7), 3), 'hex'))) AS q(p);

SELECT ok(crc32(substring(p FROM 13 FOR 17))
          = get_byte(p,29)::bigint*16777216 + get_byte(p,30)::bigint*65536
          + get_byte(p,31)::bigint*256 + get_byte(p,32)::bigint,
          'the IHDR chunk CRC verifies over its type and data')
FROM (SELECT png_encode(7, 3, decode(repeat('00' || repeat('102030', 7), 3), 'hex'))) AS q(p);

CREATE TEMP TABLE t_pix(x int, y int, r int, g int, b int);
INSERT INTO t_pix VALUES (0,0,10,20,36), (1,0,50,65,80);
SELECT ok(png_scanlines('t_pix', 0) = '\x000a1424324150'::bytea,
          'scanlines carry a filter byte then R,G,B per pixel in x order');
DROP TABLE t_pix;

SELECT ok(length(z) = 2 + 2*5 + 70000 + 4
      AND get_byte(z, 2) = 0
      AND get_byte(z, 2 + 5 + 65535) = 1
      AND substring(z FROM 8 FOR 65535) || substring(z FROM 65548 FOR 4465) = raw,
          'a stream past one stored block chains blocks and reproduces the input')
FROM (SELECT decode(repeat('a5', 70000), 'hex')) AS r(raw),
     LATERAL (SELECT zlib_stored(r.raw)) AS q(z);

SELECT ok(cam_u(cam_w(v3(0,0,1), v3(0,0,0))) = v3(1,0,0)
      AND cam_v(cam_w(v3(0,0,1), v3(0,0,0)),
                cam_u(cam_w(v3(0,0,1), v3(0,0,0)))) = v3(0,1,0),
          'the camera basis is right-handed with u to the right and v up');

\echo == regression: transport seams ==

SELECT ok(v3_dot((c0).o - (h).p, (h).n) > 0.0
      AND v3_dot((c1).o - (h).p, (h).n) < 0.0,
          'the reflected child leaves above the surface and the refracted below')
FROM (SELECT h_glass()) AS q(h),
     LATERAL (SELECT child_ray(v3(0,-1,0), q.h, v3(1,1,1), 0, 0, m_glass())) AS a(c0),
     LATERAL (SELECT child_ray(v3(0,-1,0), q.h, v3(1,1,1), 0, 2, m_glass())) AS b(c1);

SELECT ok(hit_of(1.5, 7, 2,3,4, 5,6,7, true)
          = ROW(1.5, 7, v3(2,3,4), v3(5,6,7), true)::hit,
          'hit_of rebuilds a hit record field for field');

SELECT ok(cand_min(ROW(1.0,7)::cand, ROW(1.0,3)::cand) = ROW(1.0,3)::cand
      AND cand_min(ROW(1.0,3)::cand, ROW(1.0,7)::cand) = ROW(1.0,3)::cand,
          'an exact distance tie is broken on tri_id, either way round');

SELECT render(32, 24, 1, 0);
CREATE TEMP TABLE depth0 AS SELECT * FROM img;
SELECT render(32, 24, 1, 1);
SELECT ok(count(*) > 0, 'one more bounce changes the frame')
FROM img i JOIN depth0 d USING (x, y)
WHERE (i.r, i.g, i.b) IS DISTINCT FROM (d.r, d.g, d.b);
DROP TABLE depth0;

SELECT scene_default();
