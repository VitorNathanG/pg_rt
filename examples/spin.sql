-- Geometry animation: the block turns on the spot and the ball bounces.
-- A frame row records its camera but not the scene, so geometry animation
-- cannot use render_frames.sh.  Interleave mesh_place() and render_frame() in
-- one ordered session; if another session can change the scene, wrap the
-- session in REPEATABLE READ.
DELETE FROM frame WHERE name LIKE 'spin-%';

INSERT INTO frame (name, w, h, aa, maxdepth)
SELECT format('spin-%s', i), 320, 200, 1, 4
FROM generate_series(0, 11) AS i;

DO $$
DECLARE
  f      record;
  i      int := 0;
  turn   float8;
BEGIN
  FOR f IN SELECT frame_id FROM frame WHERE name LIKE 'spin-%' ORDER BY frame_id
  LOOP
    turn := 2 * pi() * i / 12.0;

    -- Translate after yaw so the block spins about its own centre.
    PERFORM mesh_place('block',
              m34_place(1.0, turn, v3(1.35 - 1.35 * cos(turn) - 0.55 * sin(turn),
                                      0.0,
                                      0.55 + 1.35 * sin(turn) - 0.55 * cos(turn))));

    -- Ball rises and falls.
    PERFORM mesh_place('ball', m34_place(1.0, 0.0, v3(0, 0.55 * abs(sin(turn)), 0)));

    PERFORM render_frame(f.frame_id);
    i := i + 1;
  END LOOP;
END $$;

-- Restore the default scene poses.
SELECT mesh_place('block', m34_identity());
SELECT mesh_place('ball',  m34_identity());

-- Check every triangle still has a BVH leaf; moving a mesh does not rebuild
-- the index.
SELECT count(*) AS triangles,
       count(*) FILTER (WHERE cl IS NULL) AS unassigned
FROM tri;

SELECT name, elapsed_ms, pg_size_pretty(length(png)::bigint) AS png
FROM frame WHERE name LIKE 'spin-%' ORDER BY frame_id;
