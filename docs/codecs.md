# Image codecs

PostgreSQL exposes no zlib binding to SQL and no image libraries are installed. PNG, GIF, DEFLATE, INFLATE and LZW are implemented in SQL in `sql/02_deflate.sql`, `sql/02_png.sql` and `sql/02_gif.sql`.

## DEFLATE and INFLATE

`sql/02_deflate.sql` implements RFC 1951 streams in both directions and RFC 1950 zlib framing.

| function | behavior |
|---|---|
| `deflate(raw, level => 6)` | Compress `raw` into a raw DEFLATE stream. `level` clamps to 0..9; 0 emits stored blocks only. |
| `inflate(comp)` | Decode a raw DEFLATE stream. Rejects invalid stored-block length checks and malformed dynamic headers. |
| `zlib_deflate(raw, level => 6)` | Prefix the two-byte zlib header and append the Adler-32 trailer. |
| `zlib_stored(raw)` | `zlib_deflate(raw, 0)`, a valid stored-block stream. |
| `zlib_inflate(z)` | Validate header and Adler-32 trailer, then `inflate()` the payload. Preset dictionaries are rejected. |
| `adler32(b)` | Adler-32 checksum as a set-based expression. |

Two representation rules shape the codec:

- Buffers are built as PL/pgSQL `int[]` locals and converted once to `bytea` by `bytes_of()`. Subscripted assignment to an expanded array happens in place; repeated `set_byte` calls on `bytea` copy the whole value.
- Functions that read a `bytea` argument repeatedly call `detoast()` first. `detoast(b)` is `substring(b FROM 1)`, which materialises a new value and avoids resolving an out-of-line TOAST pointer on every `get_byte()` call. In set-based queries the detoast must be protected by a `MATERIALIZED` CTE so the planner does not substitute it into every row.

### Encoder

The encoder finds matches with a hash chain over three-byte sequences. `level` controls the maximum chain length and the match length at which the search stops. Every match position still enters the hash chain, including positions inside a long match.

The Huffman code builder computes length-limited canonical codes. Code lengths are capped at 15 bits; when a tree exceeds the cap, the builder halves every frequency and rebuilds until the cap is met. Symbols are ordered by frequency and merged with two linear cursors, avoiding a priority queue. Canonical codes are bit-reversed once when emitted so the LSB-first DEFLATE bit stream can write them directly.

For each input, the encoder costs three block types in bits, including extra bits:

- stored blocks, split at the 65535-byte limit;
- fixed Huffman blocks;
- dynamic Huffman blocks with run-length-coded code lengths.

The cheapest block type is written. The dynamic header returns its bits before committing, so the cost comparison uses the actual header length. Fixed and dynamic output is one block over the whole input; stored output is split at the 65535-byte block limit. `deflate()` handles empty input as a two-byte fixed-Huffman stream.

### Decoder

`inflate()` reads blocks sequentially because back-references point into the output being produced. It uses the RFC 1951 length and distance tables installed in `deflate_len` and `deflate_dist`, builds canonical decode tables from the transmitted lengths, and rejects reserved block types, invalid code lengths and stored-block LEN/NLEN mismatches. `zlib_inflate()` validates the zlib header and the Adler-32 trailer after decoding.

## PNG

`sql/02_png.sql` implements an 8-bit truecolour, non-interlaced PNG encoder and decoder.

### Encoder

`png_encode(w, h, scanlines, level => 6)` wraps filtered scanlines in signature, `IHDR`, `IDAT` and `IEND` chunks. `png_chunk(typ, data)` writes length, type, data and CRC-32; the CRC table is generated at install time by a recursive CTE. `be32()` writes big-endian fields.

`png_scanlines(tbl, p_filter => -1)` reads a table shaped `(x, y, r, g, b)` with dense, 0-based coordinates and returns filtered scanlines. The filter argument controls the predictor:

| value | behavior |
|---|---|
| `0` | None |
| `1` | Sub: byte minus left neighbour |
| `2` | Up: byte minus byte above |
| `3` | Average: byte minus floor((left + above) / 2) |
| `4` | Paeth: byte minus nearest of left, above, upper-left to `left + above - upper_left` |
| `-2` | Choose per scanline by the sum-of-absolute-residuals heuristic |
| `-1` | Default: build all-None and all-Sub streams, compress both at level 1, keep the shorter |

Filters are predictors, not compressors. They replace each byte with a difference from neighbours already sent, turning smooth gradients into small residuals that DEFLATE compresses better. All five candidates depend only on unfiltered bytes, so the encoder computes them set-based; only `png_unfilter()` is sequential.

The default filter selection measures actual compressed size because the standard per-scanline heuristic ranks residual magnitude rather than repetition. On rendered images the heuristic is consistently larger than a single fixed filter, and mixing filters across rows widens the symbol distribution for the single Huffman tree emitted for the whole image. Measuring avoids choosing a fixed filter that loses at other resolutions.

### Decoder

`png_idat(png)` walks chunks, concatenates all `IDAT` payloads and stops at `IEND`. `png_unfilter(scanlines, w, h)` reverses the five filters in a loop. `png_raw(png)` returns raw RGB bytes, three per pixel, row by row.

`png_size(png)` reads dimensions from the 33-byte header prefix without inflating the image and rejects anything other than 8-bit truecolour, non-interlaced PNGs. `png_pixels(png)` returns rows `(x, y, r, g, b)` shaped like `img`, so consumers can read a stored PNG or a live render with the same query.

## GIF

A GIF pixel is one palette index, so encoding starts by reducing truecolour pixels to at most 256 colours.

### Palette and dithering

The palette workflow uses temporary tables shared by the public functions:

| function | behavior |
|---|---|
| `gif_hist_reset()` | Create an empty colour histogram. |
| `gif_hist_add(tbl)` | Accumulate colour counts from a table shaped like `img`; returns the number of histogram rows inserted or updated. |
| `gif_palette(p_colors => 256)` | Run median cut over the accumulated histogram and build the palette. Returns the entry count. |
| `gif_indices(tbl, p_dither => 0.0)` | Map pixels to palette indices, row by row, one byte each. |
| `gif_dither(v, t, amp)` | Nudge one channel by its 8x8 ordered-dither threshold and clamp to 0..255. |

`p_colors` is rounded down to a power of two between 2 and 256. Median cut runs in rounds: every round splits every box it can afford, doubling box count until the palette is full. Boxes are ranked by population times longest colour extent, and cut along the longest axis at the point that minimises population imbalance. Single-colour boxes are not eligible to split, so the ranking skips them and fills the requested number of entries. Each final box contributes the population-weighted mean colour.

`gif_indices()` builds an exact nearest-entry cache for the distinct colours it encounters, including colours produced by dithering. A cached colour is a primary-key lookup; only unseen colours are compared against every palette entry with an argmin aggregate. The cache is reused across frames sharing one palette.

The dither matrix is an 8x8 Bayer matrix generated by recursive doubling. Its amplitude is `p_dither` times half the mean distance from a palette entry to its nearest neighbour. Dithering is off by default (`p_dither = 0`). It helps when the palette is small, but at 256 colours on rendered images the palette is already finer than the 8-bit image and dithering adds noise and file size.

### LZW

`gif_lzw(data, mincode)` and `gif_unlzw(data, mincode)` implement GIF's LZW variant for minimum code sizes 2..8. Codes are packed least-significant-bit first at a width starting at `mincode + 1`.

The encoder emits a clear code first, then writes dictionary codes and grows the code width after assigning an entry when the next code no longer fits. The decoder grows its width when its next code reaches the current limit, one entry behind the encoder. A code equal to the decoder's next free entry is valid and reconstructs as the previous string plus its own first byte.

The encoder uses a direct-indexed dictionary with generation counters, so clearing the dictionary is a generation increment instead of clearing a million-entry array. When code 4095 is reached, the encoder emits a clear code and restarts. `gif_unlzw()` walks prefix/suffix chains backwards through a stack to reconstruct strings.

### Container

| function | behavior |
|---|---|
| `gif_blocks(data)` | Split bytes into sub-blocks of at most 255 bytes with length prefixes and a terminating zero byte. |
| `gif_image(indices)` | Write the minimum code size byte followed by `gif_blocks(gif_lzw(indices, mincode))`. |
| `gif_encode(w, h, images, delays => NULL, p_loop => 0)` | Build a GIF89a file with one global colour table, graphic control extensions, image descriptors and optional Netscape looping extension. |
| `gif_of(tbl, p_colors => 256, p_dither => 0.0)` | Build a histogram and palette from one table and return a single-frame GIF. |

`gif_encode()` expects `images` to be `gif_image()` payloads and `delays` to be GIF centiseconds. The global colour table is padded to a power of two with black entries. Disposal method 1 leaves each full-screen opaque frame in place. The Netscape looping block is written only when there is more than one frame.

`frames_gif()` in `sql/07_frame.sql` assembles a sequence. It decodes every matching frame with `png_raw()`, accumulates one histogram across the whole sequence, builds one palette, then indexes each frame against that shared palette and passes all frames and their delays to `gif_encode()`. A single palette prevents flat areas from shifting colour between frames.

## Verification

The test suite checks codecs against external data and round trips:

- DEFLATE streams produced by zlib are decoded by `inflate()` and `zlib_inflate()`.
- Round trips cover stored, fixed and dynamic blocks, empty input, long matches, the 32768-byte window edge, the Huffman depth cap, malformed stored-block lengths and Adler-32 mismatches.
- PNG decode reconstructs the exact source pixel table through every filter; non-PNG data and wrong scanline lengths are rejected.
- LZW is checked against a hand-derived bit vector, round trips across legal code sizes and dictionary clears, and GIF framing is decoded back to pixels.

The golden image hashes and their platform contract are described in [testing.md](testing.md).
