-- Torus scene: one OBJ loaded twice with copper and crown-glass materials.
-- Usage from repository root:
--   \set obj `cat examples/torus.obj`
--   \i examples/torus_scene.sql
--   SELECT render(480, 320, 2, 5, p_refine => 16);
-- Inside Docker, copy the OBJ and script into /tmp and use psql backtick
-- variables there.
BEGIN;

SELECT scene_clear();

-- Copper metal for the left ring.
INSERT INTO material (name, kind, tint, spec_e, spec_k)
VALUES ('copper', mat_metal(), ROW(0.95, 0.64, 0.54)::vec3, 220.0, 2.2)
ON CONFLICT (name) DO NOTHING;

-- State the lighting explicitly; scene_clear() leaves lights untouched.
DELETE FROM light;
-- Wider panel than the default key so the standing rings cast softer long
-- shadows.
SELECT light_softbox('key',
                     ROW(5.2, 4.6, -2.4)::vec3,
                     ROW(0.05, 1.0, 0.0)::vec3,
                     3.0, 3.0, 2, 125.0,
                     ROW(1.00, 0.96, 0.88)::vec3, 22.0, 36.0);

SELECT mesh_add_quad('ground', 'checker-tile', 40.0);

-- Same mesh at different scale, yaw and pitch; pitch 78/72 degrees stands the
-- rings nearly on edge so the holes read.
SELECT mesh_load_obj('ring-metal', 'copper', :'obj',
                     1.00, radians(-25.0), ROW(-1.30, 1.15, -0.30)::vec3,
                     false, radians(78.0));
SELECT mesh_load_obj('ring-glass', 'crown-glass', :'obj',
                     0.85, radians(35.0), ROW(1.45, 0.95, 0.60)::vec3,
                     false, radians(72.0));

SELECT scene_reindex();

COMMIT;

SELECT m.name, mt.name AS material, count(*) AS triangles
FROM tri t JOIN mesh m USING (mesh_id) JOIN material mt USING (mat_id)
GROUP BY m.name, mt.name ORDER BY m.name;
