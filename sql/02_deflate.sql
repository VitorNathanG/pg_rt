-- DEFLATE (RFC 1951) in both directions, plus zlib framing (RFC 1950).
-- Buffers are int[] locals converted once by bytes_of(); bytea arguments
-- read repeatedly are materialised with detoast().

-- Big-endian 32-bit field.
CREATE FUNCTION be32(v bigint) RETURNS bytea
  AS $$ SELECT decode(lpad(to_hex(v & 4294967295), 8, '0'), 'hex') $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Little-endian 16-bit field.
CREATE FUNCTION le16(v int) RETURNS bytea
  AS $$ SELECT decode(lpad(to_hex((v & 255) * 256 + ((v >> 8) & 255)), 4, '0'), 'hex') $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Build a new in-memory bytea value so get_byte does not resolve a TOAST
-- pointer on every call.  A plain local copy still shares the pointer.
CREATE FUNCTION detoast(b bytea) RETURNS bytea
  AS $$ SELECT substring(b FROM 1) $$
  LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Convert the first n byte values of an int[] buffer to bytea.
CREATE FUNCTION bytes_of(a int[], n int) RETURNS bytea AS $$
  SELECT coalesce(
           decode((SELECT string_agg(lpad(to_hex(a[i]), 2, '0'), '')
                   FROM generate_series(1, n) AS i), 'hex'),
           ''::bytea)
$$ LANGUAGE sql IMMUTABLE PARALLEL SAFE;

-- Closed form: a = 1 + sum(b), b = n + sum(b[j] * (n - j + 1)).
-- MATERIALIZED keeps the detoast evaluated once rather than per row.
CREATE FUNCTION adler32(b bytea) RETURNS bigint AS $$
  WITH d AS MATERIALIZED (SELECT detoast(b) AS raw)
  SELECT (((1 + s1) % 65521)::bigint & 65535)
       | ((((n + s2) % 65521)::bigint & 65535) << 16)
  FROM d,
       (SELECT length(b)::bigint) AS q(n),
       LATERAL (
         SELECT coalesce(sum(byte), 0), coalesce(sum(byte * (n - j + 1)), 0)
         FROM generate_series(1, n) AS s(j),
              LATERAL (SELECT get_byte(d.raw, (j - 1)::int)::bigint) AS p(byte)
       ) AS a(s1, s2)
$$ LANGUAGE sql STABLE PARALLEL SAFE;

-- RFC 1951 length and distance code tables shared by encoder and decoder.
CREATE TABLE deflate_len (code int PRIMARY KEY, extra int NOT NULL, base int NOT NULL);
INSERT INTO deflate_len (code, extra, base) VALUES
  (257,0,3),(258,0,4),(259,0,5),(260,0,6),(261,0,7),(262,0,8),(263,0,9),(264,0,10),
  (265,1,11),(266,1,13),(267,1,15),(268,1,17),
  (269,2,19),(270,2,23),(271,2,27),(272,2,31),
  (273,3,35),(274,3,43),(275,3,51),(276,3,59),
  (277,4,67),(278,4,83),(279,4,99),(280,4,115),
  (281,5,131),(282,5,163),(283,5,195),(284,5,227),
  (285,0,258);

CREATE TABLE deflate_dist (code int PRIMARY KEY, extra int NOT NULL, base int NOT NULL);
INSERT INTO deflate_dist (code, extra, base) VALUES
  (0,0,1),(1,0,2),(2,0,3),(3,0,4),(4,1,5),(5,1,7),(6,2,9),(7,2,13),
  (8,3,17),(9,3,25),(10,4,33),(11,4,49),(12,5,65),(13,5,97),
  (14,6,129),(15,6,193),(16,7,257),(17,7,385),(18,8,513),(19,8,769),
  (20,9,1025),(21,9,1537),(22,10,2049),(23,10,3073),(24,11,4097),(25,11,6145),
  (26,12,8193),(27,12,12289),(28,13,16385),(29,13,24577);

-- Inverse lookup tables: length or distance to code.  Length 258 has its
-- own code 285; distances above 255 fold into 128-wide ranges.
CREATE TABLE deflate_lcode (i int PRIMARY KEY, code int NOT NULL);
INSERT INTO deflate_lcode (i, code)
SELECT l - 3,
       CASE WHEN l = 258 THEN 285
            ELSE (SELECT max(code) FROM deflate_len WHERE base <= l AND code < 285) END
FROM generate_series(3, 258) AS g(l);

CREATE TABLE deflate_dcode (i int PRIMARY KEY, code int NOT NULL);
INSERT INTO deflate_dcode (i, code)
SELECT i, (SELECT max(code) FROM deflate_dist WHERE base <= d + 1)
FROM generate_series(0, 511) AS g(i),
     LATERAL (SELECT CASE WHEN i < 256 THEN i ELSE (i - 256) << 7 END) AS q(d);

-- Length-limited Huffman code lengths.  Leaves and merged nodes stay sorted
-- by weight, so merging scans two cursors instead of using a priority queue.
-- Exceeding maxbits halves all weights and retries.
CREATE FUNCTION huff_lengths(freq bigint[], maxbits int DEFAULT 15) RETURNS int[] AS $$
DECLARE
  n    int := array_length(freq, 1);
  f    bigint[] := freq;
  len  int[];
  ord  int[];
  na   int;
  w    bigint[];
  par  int[];
  ia   int;
  ib   int;
  m    int;
  a    int; b int; k int; d int; maxd int;
BEGIN
  LOOP
    len := array_fill(0, ARRAY[n]);

    SELECT array_agg(i ORDER BY f[i], i) INTO ord
      FROM generate_series(1, n) AS g(i) WHERE f[i] > 0;
    na := coalesce(array_length(ord, 1), 0);

    IF na < 2 THEN
      len[1] := 1;
      len[2] := 1;
      IF na = 1 AND ord[1] > 2 THEN
        len[ord[1]] := 1;
        len[2] := 0;
      END IF;
      RETURN len;
    END IF;

    w   := array_fill(0::bigint, ARRAY[2 * na - 1]);
    par := array_fill(0, ARRAY[2 * na - 1]);
    FOR k IN 1 .. na LOOP w[k] := f[ord[k]]; END LOOP;

    ia := 1;
    ib := na + 1;
    m  := na;
    WHILE (na - ia + 1) + (m - ib + 1) > 1 LOOP

      IF ib > m OR (ia <= na AND w[ia] <= w[ib]) THEN a := ia; ia := ia + 1;
      ELSE a := ib; ib := ib + 1; END IF;
      IF ib > m OR (ia <= na AND w[ia] <= w[ib]) THEN b := ia; ia := ia + 1;
      ELSE b := ib; ib := ib + 1; END IF;

      m := m + 1;
      w[m] := w[a] + w[b];
      par[a] := m;
      par[b] := m;
    END LOOP;

    maxd := 0;
    FOR k IN 1 .. na LOOP
      d := 0;
      a := k;
      WHILE par[a] <> 0 LOOP d := d + 1; a := par[a]; END LOOP;
      len[ord[k]] := d;
      IF d > maxd THEN maxd := d; END IF;
    END LOOP;

    EXIT WHEN maxd <= maxbits;

    FOR k IN 1 .. n LOOP
      IF f[k] > 0 THEN f[k] := (f[k] + 1) >> 1; END IF;
    END LOOP;
  END LOOP;

  RETURN len;
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Canonical codes, already bit-reversed for the LSB-first DEFLATE stream.
CREATE FUNCTION huff_emit_codes(len int[]) RETURNS bigint[] AS $$
DECLARE
  n       int := array_length(len, 1);
  blcount int[] := array_fill(0, ARRAY[17]);
  nextc   bigint[] := array_fill(0::bigint, ARRAY[16]);
  code    bigint[] := array_fill(0::bigint, ARRAY[n]);
  s int; l int; k int; c bigint; r bigint;
BEGIN
  FOR s IN 1 .. n LOOP
    IF len[s] > 0 THEN blcount[len[s] + 1] := blcount[len[s] + 1] + 1; END IF;
  END LOOP;

  c := 0;
  FOR l IN 1 .. 15 LOOP
    c := (c + blcount[l]) << 1;
    nextc[l] := c;
  END LOOP;

  FOR s IN 1 .. n LOOP
    l := len[s];
    IF l > 0 THEN
      c := nextc[l];
      nextc[l] := c + 1;
      r := 0;
      FOR k IN 1 .. l LOOP r := (r << 1) | (c & 1); c := c >> 1; END LOOP;
      code[s] := r;
    END IF;
  END LOOP;

  RETURN code;
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Decoder tables: code count per length and symbols in canonical order.
CREATE FUNCTION huff_decode_table(len int[], OUT cnt int[], OUT sym int[]) AS $$
BEGIN
  SELECT array_agg(coalesce(c, 0)::int ORDER BY l) INTO cnt
    FROM generate_series(1, 15) AS g(l)
    LEFT JOIN (SELECT len[i] AS ln, count(*) AS c
                 FROM generate_series(1, array_length(len, 1)) AS q(i)
                WHERE len[i] > 0 GROUP BY len[i]) AS t ON t.ln = g.l;

  SELECT array_agg(i - 1 ORDER BY len[i], i) INTO sym
    FROM generate_series(1, array_length(len, 1)) AS q(i) WHERE len[i] > 0;
END $$ LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE;

-- Build the dynamic-block header as (value, bit width) pairs so the block
-- chooser can price the header before committing to it.
CREATE FUNCTION deflate_dyn_header(litlen int[], distlen int[],
                                   OUT bv bigint[], OUT bw int[]) AS $$
DECLARE

  perm  int[] := ARRAY[16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
  hlit  int; hdist int; hclen int;
  lens  int[];
  total int;
  rsym  int[] := '{}';
  rext  bigint[] := '{}';
  rbits int[] := '{}';
  nr    int := 0;
  clf   bigint[] := array_fill(0::bigint, ARRAY[19]);
  cllen int[]; clcode bigint[];
  i int; k int; r int; cur int; run int; nb int := 0;
BEGIN
  hlit := 286;
  WHILE hlit > 257 AND litlen[hlit] = 0 LOOP hlit := hlit - 1; END LOOP;
  hdist := 30;
  WHILE hdist > 1 AND distlen[hdist] = 0 LOOP hdist := hdist - 1; END LOOP;

  lens  := litlen[1:hlit] || distlen[1:hdist];
  total := hlit + hdist;

  i := 1;
  WHILE i <= total LOOP
    cur := lens[i];
    run := 1;
    WHILE i + run <= total AND lens[i + run] = cur LOOP run := run + 1; END LOOP;

    IF cur = 0 THEN
      WHILE run >= 11 LOOP
        r := least(run, 138);
        nr := nr + 1; rsym[nr] := 18; rext[nr] := r - 11; rbits[nr] := 7;
        run := run - r; i := i + r;
      END LOOP;
      WHILE run >= 3 LOOP
        r := least(run, 10);
        nr := nr + 1; rsym[nr] := 17; rext[nr] := r - 3; rbits[nr] := 3;
        run := run - r; i := i + r;
      END LOOP;
    ELSE
      nr := nr + 1; rsym[nr] := cur; rext[nr] := 0; rbits[nr] := 0;
      run := run - 1; i := i + 1;
      WHILE run >= 3 LOOP
        r := least(run, 6);
        nr := nr + 1; rsym[nr] := 16; rext[nr] := r - 3; rbits[nr] := 2;
        run := run - r; i := i + r;
      END LOOP;
    END IF;

    WHILE run > 0 LOOP
      nr := nr + 1; rsym[nr] := cur; rext[nr] := 0; rbits[nr] := 0;
      run := run - 1; i := i + 1;
    END LOOP;
  END LOOP;

  FOR k IN 1 .. nr LOOP clf[rsym[k] + 1] := clf[rsym[k] + 1] + 1; END LOOP;
  cllen  := huff_lengths(clf, 7);
  clcode := huff_emit_codes(cllen);

  hclen := 19;
  WHILE hclen > 4 AND cllen[perm[hclen] + 1] = 0 LOOP hclen := hclen - 1; END LOOP;

  bv := array_fill(0::bigint, ARRAY[3 + hclen + 2 * nr]);
  bw := array_fill(0, ARRAY[3 + hclen + 2 * nr]);

  nb := nb + 1; bv[nb] := hlit - 257;  bw[nb] := 5;
  nb := nb + 1; bv[nb] := hdist - 1;   bw[nb] := 5;
  nb := nb + 1; bv[nb] := hclen - 4;   bw[nb] := 4;
  FOR k IN 1 .. hclen LOOP
    nb := nb + 1; bv[nb] := cllen[perm[k] + 1]; bw[nb] := 3;
  END LOOP;
  FOR k IN 1 .. nr LOOP
    nb := nb + 1; bv[nb] := clcode[rsym[k] + 1]; bw[nb] := cllen[rsym[k] + 1];
    IF rbits[k] > 0 THEN
      nb := nb + 1; bv[nb] := rext[k]; bw[nb] := rbits[k];
    END IF;
  END LOOP;

  bv := bv[1:nb];
  bw := bw[1:nb];
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- Compress one input as stored, fixed or dynamic blocks, whichever is smallest
-- in bits.  Fixed and dynamic output is one block; stored output splits at
-- 65535 bytes.  level selects hash-chain depth and early-exit match length;
-- level 0 emits stored blocks only.  Bit packing is written out inline at each
-- use to avoid a PL/pgSQL call per symbol.
CREATE FUNCTION deflate(raw bytea, level int DEFAULT 6) RETURNS bytea AS $$
DECLARE
  n      int := length(raw);

  maxchain int := (ARRAY[0,4,8,16,32,64,128,256,512,1024])[least(greatest(level,0),9) + 1];
  nicelen  int := (ARRAY[0,8,16,32,64,96,128,192,258,258])[least(greatest(level,0),9) + 1];

  lcodeof int[]; dcodeof int[];
  lbase int[]; lext int[]; dbase int[]; dext int[];

  head int[]; prev int[];
  h int; p int; j int; k int; q int;
  bestl int; bestd int; l int; mlen int; chain int;

  tsym int[]; tdst int[]; nt int := 0;
  lfreq bigint[] := array_fill(0::bigint, ARRAY[286]);
  dfreq bigint[] := array_fill(0::bigint, ARRAY[30]);

  litlen int[]; distlen int[]; litcode bigint[]; distcode bigint[];
  hv bigint[]; hw int[];
  dyncost bigint := 0; fixcost bigint := 0; extracost bigint := 0; storedcost bigint;
  usedyn boolean;
  fixlit int[]; fixdist int[];

  out int[]; outn int := 0;
  bitbuf bigint := 0; bitcnt int := 0;
  bv bigint; bw int;
  c int; s int; e int;
  pos int; chunk int; final int;
BEGIN
  raw := detoast(raw);
  IF n = 0 THEN

    -- Empty input: one final fixed block containing only end-of-block.
    RETURN '\x0300'::bytea;
  END IF;

  -- Stored blocks, split at the 65535-byte limit.
  IF level <= 0 THEN
    out := array_fill(0, ARRAY[n + 5 * (n / 65535 + 1)]);
    pos := 0;
    LOOP
      chunk := least(65535, n - pos);
      final := CASE WHEN pos + chunk >= n THEN 1 ELSE 0 END;
      outn := outn + 1; out[outn] := final;
      outn := outn + 1; out[outn] := chunk & 255;
      outn := outn + 1; out[outn] := (chunk >> 8) & 255;
      outn := outn + 1; out[outn] := (~chunk) & 255;
      outn := outn + 1; out[outn] := ((~chunk) >> 8) & 255;
      FOR k IN 1 .. chunk LOOP
        outn := outn + 1; out[outn] := get_byte(raw, pos + k - 1);
      END LOOP;
      pos := pos + chunk;
      EXIT WHEN pos >= n;
    END LOOP;
    RETURN bytes_of(out, outn);
  END IF;

  SELECT array_agg(code ORDER BY i) INTO lcodeof FROM deflate_lcode;
  SELECT array_agg(code ORDER BY i) INTO dcodeof FROM deflate_dcode;
  SELECT array_agg(base ORDER BY code), array_agg(extra ORDER BY code)
    INTO lbase, lext FROM deflate_len;
  SELECT array_agg(base ORDER BY code), array_agg(extra ORDER BY code)
    INTO dbase, dext FROM deflate_dist;

  head := array_fill(0, ARRAY[65536]);
  prev := array_fill(0, ARRAY[n]);
  tsym := array_fill(0, ARRAY[n]);
  tdst := array_fill(0, ARRAY[n]);

  h := 0;
  IF n >= 1 THEN h := get_byte(raw, 0); END IF;
  IF n >= 2 THEN h := ((h << 6) # get_byte(raw, 1)) & 65535; END IF;
  IF n >= 3 THEN h := ((h << 6) # get_byte(raw, 2)) & 65535; END IF;

  p := 1;
  WHILE p <= n LOOP
    mlen  := 1;
    bestl := 2;
    bestd := 0;

    IF p + 2 <= n THEN
      j := head[h + 1];
      chain := 0;

      -- Hash-chain search newest-first.  The one-byte pre-check tests the position
      -- where the incumbent match ends and rejects most candidates cheaply.
      WHILE j > 0 AND p - j <= 32768 AND chain < maxchain AND p + bestl <= n LOOP
        IF get_byte(raw, j + bestl - 1) = get_byte(raw, p + bestl - 1) THEN
          l := 0;
          WHILE l < 258 AND p + l <= n
                AND get_byte(raw, j + l - 1) = get_byte(raw, p + l - 1) LOOP
            l := l + 1;
          END LOOP;
          IF l > bestl THEN
            bestl := l;
            bestd := p - j;
            EXIT WHEN l >= nicelen;
          END IF;
        END IF;
        j := prev[j];
        chain := chain + 1;
      END LOOP;

      IF bestd > 0 AND bestl >= 3 THEN mlen := bestl; END IF;
    END IF;

    nt := nt + 1;
    IF mlen >= 3 THEN
      tsym[nt] := bestl;
      tdst[nt] := bestd;
      c := lcodeof[bestl - 2];
      lfreq[c + 1] := lfreq[c + 1] + 1;
      q := bestd - 1;
      c := dcodeof[CASE WHEN q < 256 THEN q ELSE 256 + (q >> 7) END + 1];
      dfreq[c + 1] := dfreq[c + 1] + 1;
    ELSE
      s := get_byte(raw, p - 1);
      tsym[nt] := s;
      tdst[nt] := 0;
      lfreq[s + 1] := lfreq[s + 1] + 1;
    END IF;

    -- Every covered position enters the chain, including positions inside a
    -- long match.
    FOR k IN 1 .. mlen LOOP
      q := p + k - 1;
      IF q + 2 <= n THEN
        prev[q] := head[h + 1];
        head[h + 1] := q;
      END IF;
      IF q + 3 <= n THEN h := ((h << 6) # get_byte(raw, q + 2)) & 65535; END IF;
    END LOOP;
    p := p + mlen;
  END LOOP;

  lfreq[257] := 1;

  litlen  := huff_lengths(lfreq, 15);
  distlen := huff_lengths(dfreq, 15);
  SELECT hdr.bv, hdr.bw INTO hv, hw FROM deflate_dyn_header(litlen, distlen) AS hdr;

  fixlit  := array_fill(8, ARRAY[144]) || array_fill(9, ARRAY[112])
          || array_fill(7, ARRAY[24])  || array_fill(8, ARRAY[8]);
  fixdist := array_fill(5, ARRAY[32]);

  SELECT coalesce(sum(w), 0) INTO dyncost FROM unnest(hw) AS u(w);
  FOR k IN 1 .. 286 LOOP
    dyncost := dyncost + lfreq[k] * litlen[k];
    fixcost := fixcost + lfreq[k] * fixlit[k];
  END LOOP;
  FOR k IN 1 .. 30 LOOP
    dyncost := dyncost + dfreq[k] * distlen[k];
    fixcost := fixcost + dfreq[k] * fixdist[k];
  END LOOP;

  FOR k IN 1 .. 29 LOOP
    extracost := extracost + lfreq[k + 257] * lext[k];
  END LOOP;
  FOR k IN 1 .. 30 LOOP
    extracost := extracost + dfreq[k] * dext[k];
  END LOOP;
  dyncost := dyncost + extracost;
  fixcost := fixcost + extracost;

  -- Cost all three block types in bits.  Extra bits must be included because
  -- they cancel between fixed and dynamic but not against stored.
  storedcost := 8::bigint * (n + 5 * (n / 65535 + 1));
  IF storedcost < least(dyncost, fixcost) + 3 THEN
    RETURN deflate(raw, 0);
  END IF;

  usedyn := dyncost <= fixcost;
  IF NOT usedyn THEN
    litlen  := fixlit;
    distlen := fixdist;
  END IF;
  litcode  := huff_emit_codes(litlen);
  distcode := huff_emit_codes(distlen);

  out := array_fill(0, ARRAY[greatest(1024, n / 2)]);

  -- Emit the chosen block: 3 header bits plus the dynamic header when used.
  bitbuf := CASE WHEN usedyn THEN 5 ELSE 3 END;
  bitcnt := 3;

  IF usedyn THEN
    FOR k IN 1 .. array_length(hv, 1) LOOP
      bitbuf := bitbuf | (hv[k] << bitcnt);
      bitcnt := bitcnt + hw[k];
      WHILE bitcnt >= 8 LOOP
        outn := outn + 1; out[outn] := (bitbuf & 255)::int;
        bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
      END LOOP;
    END LOOP;
  END IF;

  FOR k IN 1 .. nt LOOP
    IF tdst[k] = 0 THEN
      s := tsym[k];
      bitbuf := bitbuf | (litcode[s + 1] << bitcnt);
      bitcnt := bitcnt + litlen[s + 1];
      WHILE bitcnt >= 8 LOOP
        outn := outn + 1; out[outn] := (bitbuf & 255)::int;
        bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
      END LOOP;
    ELSE
      l := tsym[k];
      c := lcodeof[l - 2];
      bitbuf := bitbuf | (litcode[c + 1] << bitcnt);
      bitcnt := bitcnt + litlen[c + 1];
      e := lext[c - 256];
      IF e > 0 THEN
        bitbuf := bitbuf | ((l - lbase[c - 256])::bigint << bitcnt);
        bitcnt := bitcnt + e;
      END IF;
      WHILE bitcnt >= 8 LOOP
        outn := outn + 1; out[outn] := (bitbuf & 255)::int;
        bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
      END LOOP;

      q := tdst[k] - 1;
      c := dcodeof[CASE WHEN q < 256 THEN q ELSE 256 + (q >> 7) END + 1];
      bitbuf := bitbuf | (distcode[c + 1] << bitcnt);
      bitcnt := bitcnt + distlen[c + 1];
      e := dext[c + 1];
      IF e > 0 THEN
        bitbuf := bitbuf | ((tdst[k] - dbase[c + 1])::bigint << bitcnt);
        bitcnt := bitcnt + e;
      END IF;
      WHILE bitcnt >= 8 LOOP
        outn := outn + 1; out[outn] := (bitbuf & 255)::int;
        bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
      END LOOP;
    END IF;
  END LOOP;

  bitbuf := bitbuf | (litcode[257] << bitcnt);
  bitcnt := bitcnt + litlen[257];
  WHILE bitcnt > 0 LOOP
    outn := outn + 1; out[outn] := (bitbuf & 255)::int;
    bitbuf := bitbuf >> 8; bitcnt := bitcnt - 8;
  END LOOP;

  RETURN bytes_of(out, outn);
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- Decode a raw DEFLATE stream.  Sequential because back-references point
-- into the output being produced.  The symbol decoder is inlined at each
-- use because a PL/pgSQL call per symbol would dominate runtime.
CREATE FUNCTION inflate(comp bytea) RETURNS bytea AS $$
DECLARE
  n    int := length(comp);
  bp   int := 0;
  bbuf bigint := 0;
  bcnt int := 0;

  out  int[] := '{}';
  op   int := 0;

  lbase int[]; lext int[]; dbase int[]; dext int[];
  fixlit int[]; fixdist int[];

  lcnt int[]; lsym int[]; dcnt int[]; dsym int[];
  ccnt int[]; csym int[];

  bfinal int; btype int;
  hlit int; hdist int; hclen int;
  perm int[] := ARRAY[16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
  cl int[]; alllen int[];
  hcode int; first int; idx int; ln int; cnt int; sym int;
  i int; k int; r int; v int; d int; len int; dist int; src int;
BEGIN
  comp := detoast(comp);
  SELECT array_agg(base ORDER BY code), array_agg(extra ORDER BY code)
    INTO lbase, lext FROM deflate_len;
  SELECT array_agg(base ORDER BY code), array_agg(extra ORDER BY code)
    INTO dbase, dext FROM deflate_dist;

  LOOP
    WHILE bcnt < 3 LOOP
      bbuf := bbuf | (get_byte(comp, bp)::bigint << bcnt); bp := bp + 1; bcnt := bcnt + 8;
    END LOOP;
    bfinal := (bbuf & 1)::int; bbuf := bbuf >> 1; bcnt := bcnt - 1;
    btype  := (bbuf & 3)::int; bbuf := bbuf >> 2; bcnt := bcnt - 2;

    -- Stored blocks start on a byte boundary; discard leftover padding bits and
    -- verify LEN against its one's complement.
    IF btype = 0 THEN

      bp   := bp - (bcnt >> 3);
      bbuf := 0; bcnt := 0;
      len  := get_byte(comp, bp) + get_byte(comp, bp + 1) * 256;
      IF (get_byte(comp, bp + 2) + get_byte(comp, bp + 3) * 256) <> (~len & 65535) THEN
        RAISE EXCEPTION 'stored block LEN/NLEN mismatch';
      END IF;
      bp := bp + 4;
      FOR k IN 1 .. len LOOP
        op := op + 1; out[op] := get_byte(comp, bp); bp := bp + 1;
      END LOOP;

    ELSIF btype = 3 THEN
      RAISE EXCEPTION 'reserved DEFLATE block type';

    ELSE
      IF btype = 1 THEN
        fixlit  := array_fill(8, ARRAY[144]) || array_fill(9, ARRAY[112])
                || array_fill(7, ARRAY[24])  || array_fill(8, ARRAY[8]);
        fixdist := array_fill(5, ARRAY[32]);
        SELECT t.cnt, t.sym INTO lcnt, lsym FROM huff_decode_table(fixlit) AS t;
        SELECT t.cnt, t.sym INTO dcnt, dsym FROM huff_decode_table(fixdist) AS t;
      ELSE
        WHILE bcnt < 14 LOOP
          bbuf := bbuf | (get_byte(comp, bp)::bigint << bcnt); bp := bp + 1; bcnt := bcnt + 8;
        END LOOP;
        hlit  := (bbuf & 31)::int + 257; bbuf := bbuf >> 5; bcnt := bcnt - 5;
        hdist := (bbuf & 31)::int + 1;   bbuf := bbuf >> 5; bcnt := bcnt - 5;
        hclen := (bbuf & 15)::int + 4;   bbuf := bbuf >> 4; bcnt := bcnt - 4;

        cl := array_fill(0, ARRAY[19]);
        FOR k IN 1 .. hclen LOOP
          WHILE bcnt < 3 LOOP
            bbuf := bbuf | (get_byte(comp, bp)::bigint << bcnt); bp := bp + 1; bcnt := bcnt + 8;
          END LOOP;
          cl[perm[k] + 1] := (bbuf & 7)::int; bbuf := bbuf >> 3; bcnt := bcnt - 3;
        END LOOP;
        SELECT t.cnt, t.sym INTO ccnt, csym FROM huff_decode_table(cl) AS t;

        alllen := array_fill(0, ARRAY[hlit + hdist]);
        i := 1;
        WHILE i <= hlit + hdist LOOP
          hcode := 0; first := 0; idx := 0; ln := 1;
          LOOP
            IF bcnt = 0 THEN
              bbuf := get_byte(comp, bp); bp := bp + 1; bcnt := 8;
            END IF;
            hcode := hcode | (bbuf & 1)::int; bbuf := bbuf >> 1; bcnt := bcnt - 1;
            cnt := ccnt[ln];
            EXIT WHEN hcode - first < cnt;
            idx := idx + cnt; first := (first + cnt) << 1; hcode := hcode << 1; ln := ln + 1;
            IF ln > 15 THEN RAISE EXCEPTION 'bad code-length code'; END IF;
          END LOOP;
          sym := csym[idx + hcode - first + 1];

          IF sym < 16 THEN
            alllen[i] := sym; i := i + 1;
          ELSE
            IF sym = 16 THEN
              WHILE bcnt < 2 LOOP
                bbuf := bbuf | (get_byte(comp, bp)::bigint << bcnt); bp := bp + 1; bcnt := bcnt + 8;
              END LOOP;
              r := (bbuf & 3)::int + 3; bbuf := bbuf >> 2; bcnt := bcnt - 2;
              v := alllen[i - 1];
            ELSIF sym = 17 THEN
              WHILE bcnt < 3 LOOP
                bbuf := bbuf | (get_byte(comp, bp)::bigint << bcnt); bp := bp + 1; bcnt := bcnt + 8;
              END LOOP;
              r := (bbuf & 7)::int + 3; bbuf := bbuf >> 3; bcnt := bcnt - 3;
              v := 0;
            ELSE
              WHILE bcnt < 7 LOOP
                bbuf := bbuf | (get_byte(comp, bp)::bigint << bcnt); bp := bp + 1; bcnt := bcnt + 8;
              END LOOP;
              r := (bbuf & 127)::int + 11; bbuf := bbuf >> 7; bcnt := bcnt - 7;
              v := 0;
            END IF;
            FOR k IN 1 .. r LOOP alllen[i] := v; i := i + 1; END LOOP;
          END IF;
        END LOOP;

        SELECT t.cnt, t.sym INTO lcnt, lsym
          FROM huff_decode_table(alllen[1:hlit]) AS t;
        SELECT t.cnt, t.sym INTO dcnt, dsym
          FROM huff_decode_table(alllen[hlit + 1 : hlit + hdist]) AS t;
      END IF;

      LOOP
        hcode := 0; first := 0; idx := 0; ln := 1;
        LOOP
          IF bcnt = 0 THEN
            bbuf := get_byte(comp, bp); bp := bp + 1; bcnt := 8;
          END IF;
          hcode := hcode | (bbuf & 1)::int; bbuf := bbuf >> 1; bcnt := bcnt - 1;
          cnt := lcnt[ln];
          EXIT WHEN hcode - first < cnt;
          idx := idx + cnt; first := (first + cnt) << 1; hcode := hcode << 1; ln := ln + 1;
          IF ln > 15 THEN RAISE EXCEPTION 'bad literal/length code'; END IF;
        END LOOP;
        sym := lsym[idx + hcode - first + 1];

        EXIT WHEN sym = 256;

        IF sym < 256 THEN
          op := op + 1; out[op] := sym;
        ELSE
          IF sym > 285 THEN RAISE EXCEPTION 'length code % out of range', sym; END IF;
          d := lext[sym - 256];
          len := lbase[sym - 256];
          IF d > 0 THEN
            WHILE bcnt < d LOOP
              bbuf := bbuf | (get_byte(comp, bp)::bigint << bcnt); bp := bp + 1; bcnt := bcnt + 8;
            END LOOP;
            len := len + (bbuf & ((1::bigint << d) - 1))::int;
            bbuf := bbuf >> d; bcnt := bcnt - d;
          END IF;

          hcode := 0; first := 0; idx := 0; ln := 1;
          LOOP
            IF bcnt = 0 THEN
              bbuf := get_byte(comp, bp); bp := bp + 1; bcnt := 8;
            END IF;
            hcode := hcode | (bbuf & 1)::int; bbuf := bbuf >> 1; bcnt := bcnt - 1;
            cnt := dcnt[ln];
            EXIT WHEN hcode - first < cnt;
            idx := idx + cnt; first := (first + cnt) << 1; hcode := hcode << 1; ln := ln + 1;
            IF ln > 15 THEN RAISE EXCEPTION 'bad distance code'; END IF;
          END LOOP;
          sym := dsym[idx + hcode - first + 1];

          d := dext[sym + 1];
          dist := dbase[sym + 1];
          IF d > 0 THEN
            WHILE bcnt < d LOOP
              bbuf := bbuf | (get_byte(comp, bp)::bigint << bcnt); bp := bp + 1; bcnt := bcnt + 8;
            END LOOP;
            dist := dist + (bbuf & ((1::bigint << d) - 1))::int;
            bbuf := bbuf >> d; bcnt := bcnt - d;
          END IF;

          IF dist > op THEN RAISE EXCEPTION 'distance % before start of output', dist; END IF;

          src := op - dist + 1;
          FOR k IN 1 .. len LOOP
            op := op + 1; out[op] := out[src]; src := src + 1;
          END LOOP;
        END IF;
      END LOOP;
    END IF;

    EXIT WHEN bfinal = 1;
  END LOOP;

  RETURN bytes_of(out, op);
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;

-- zlib wrapper: header 0x78 0x01, DEFLATE payload, Adler-32 trailer.
CREATE FUNCTION zlib_deflate(raw bytea, level int DEFAULT 6) RETURNS bytea
  AS $$ SELECT '\x7801'::bytea || deflate(raw, level) || be32(adler32(raw)) $$
  LANGUAGE sql STABLE PARALLEL SAFE;

-- Valid zlib stream made of stored blocks.
CREATE FUNCTION zlib_stored(raw bytea) RETURNS bytea
  AS $$ SELECT zlib_deflate(raw, 0) $$
  LANGUAGE sql STABLE PARALLEL SAFE;

-- Validate the zlib header, inflate the payload and verify the Adler-32
-- trailer.  Preset dictionaries are rejected.
CREATE FUNCTION zlib_inflate(z bytea) RETURNS bytea AS $$
DECLARE raw bytea;
BEGIN
  z := detoast(z);
  IF length(z) < 6 THEN
    RAISE EXCEPTION 'zlib stream too short';
  END IF;
  IF (get_byte(z, 0) & 15) <> 8 THEN
    RAISE EXCEPTION 'not a deflate stream (CM = %)', get_byte(z, 0) & 15;
  END IF;
  IF (get_byte(z, 0) * 256 + get_byte(z, 1)) % 31 <> 0 THEN
    RAISE EXCEPTION 'zlib header check failed';
  END IF;
  IF (get_byte(z, 1) & 32) <> 0 THEN
    RAISE EXCEPTION 'preset dictionaries are not supported';
  END IF;

  raw := inflate(substring(z FROM 3 FOR length(z) - 6));

  -- Parentheses are required: PostgreSQL does not give << and | C precedence.
  IF adler32(raw) <> ((get_byte(z, length(z) - 4)::bigint << 24)
                    | (get_byte(z, length(z) - 3)::bigint << 16)
                    | (get_byte(z, length(z) - 2)::bigint << 8)
                    |  get_byte(z, length(z) - 1)::bigint) THEN
    RAISE EXCEPTION 'Adler-32 mismatch: the stream decoded, but not to what was compressed';
  END IF;
  RETURN raw;
END $$ LANGUAGE plpgsql STABLE PARALLEL SAFE;
