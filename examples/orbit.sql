-- Camera orbit as frame rows.  Inserts 24 viewpoints, renders pending frames,
-- then compares stored PNGs with one animated GIF.  Run against the current
-- scene; camera motion touches no geometry or BVH.  For parallel rendering
-- stop after the INSERT and run ./render_frames.sh 8.
DELETE FROM frame WHERE name LIKE 'orbit-%';

-- 640x400, aa 2, depth 8, adaptive threshold 16, 80 ms per frame.  Depth 8
-- keeps glass child rays alive; aa 2 with refinement handles dispersed edges;
-- resuming is WHERE png IS NULL.
INSERT INTO frame (name, w, h, aa, maxdepth, refine, delay_ms, cam_from, cam_at)
SELECT format('orbit-%s', i), 640, 400, 2, 8, 16, 80,
       v3(6.72 * sin(radians(i * 15.0)),
          2.35,
          6.72 * cos(radians(i * 15.0))),
       v3(0.05, 1.00, 0.00)
FROM generate_series(0, 23) AS i;

SELECT count(*) AS frames_to_render FROM frame WHERE png IS NULL;

-- Serial render of pending frames; camera frames are independent, so row
-- evaluation order does not affect output.  Replace with render_frames.sh for
-- parallel sessions.
SELECT render_frame(frame_id)
FROM frame
WHERE name LIKE 'orbit-%' AND png IS NULL
ORDER BY frame_id;

SELECT name,
       round((cam_from).x::numeric, 2) AS cam_x,
       round((cam_from).z::numeric, 2) AS cam_z,
       elapsed_ms,
       pg_size_pretty(length(png)::bigint) AS png
FROM frame
WHERE name LIKE 'orbit-%'
ORDER BY frame_id;

-- Assemble the sequence with one shared palette.
SELECT pg_size_pretty(sum(length(png))::bigint) AS frames_as_png,
       pg_size_pretty(length(frames_gif('orbit-%'))::bigint) AS one_gif
FROM frame WHERE name LIKE 'orbit-%';
