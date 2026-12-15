-- Hero scene: a Suzanne head split into glass and gold halves between two mirrors.
-- Usage from repository root:
--   \set objl `cat examples/suzanne_left.obj`
--   \set objr `cat examples/suzanne_right.obj`
--   \i examples/hero_scene.sql
--   SELECT render(640, 400, 2, 6, p_refine => 16);
-- Inside Docker, copy the OBJ files and this script into /tmp and use psql
-- backtick variables there.
BEGIN;

SELECT scene_clear();

-- Gold metal: warm tint, moderately tight highlight.
INSERT INTO material (name, kind, tint, spec_e, spec_k)
VALUES ('gold', mat_metal(), ROW(1.00, 0.77, 0.34)::vec3, 180.0, 2.2)
ON CONFLICT (name) DO NOTHING;

-- Glass tuned for a solid curved head: narrower dispersion (Abbe 22) and
-- lighter absorption than crown-glass.
INSERT INTO material (name, kind, ior, absorb, spec_e, spec_k)
VALUES ('hero-glass', mat_glass(),
        ROW(1.518, 1.530, 1.542)::vec3, ROW(0.16, 0.09, 0.11)::vec3,
        420.0, 1.6)
ON CONFLICT (name) DO NOTHING;

-- Nearly white, very smooth metal; the narrow weak lobe leaves the reflection
-- to the reflected sky disc.
INSERT INTO material (name, kind, tint, spec_e, spec_k)
VALUES ('mirror', mat_metal(), ROW(0.95, 0.96, 0.97)::vec3, 2000.0, 0.8)
ON CONFLICT (name) DO NOTHING;

-- Dark matte plinth with low Fresnel ceiling so it does not act as a mirror.
INSERT INTO material (name, kind, albedo, f0, kr_max)
VALUES ('slate', mat_diffuse(), ROW(0.15, 0.155, 0.17)::vec3, 0.04, 0.09)
ON CONFLICT (name) DO NOTHING;

-- Dark, slightly cool room with raised ambient fill so diffuse surfaces stay
-- visible; specular materials show the environment rather than daylight.
SELECT sky_set(ROW(0.085, 0.092, 0.115)::vec3,
               ROW(0.022, 0.026, 0.045)::vec3,
               0.34);

-- scene_clear() leaves lights alone, so state them explicitly.
DELETE FROM light;
-- Warm key panel carries a sky disc; cool fill panel has sky_k = 0.
SELECT light_softbox('key',
                     ROW(4.30, 4.30, 3.20)::vec3,
                     ROW(0.00, 1.95, 0.00)::vec3,
                     2.6, 2.6, 3, 150.0,
                     ROW(1.00, 0.95, 0.86)::vec3, 26.0, 29.0);
SELECT light_softbox('fill',
                     ROW(-4.60, 2.60, 1.40)::vec3,
                     ROW(0.00, 1.80, 0.00)::vec3,
                     3.4, 3.4, 3, 42.0,
                     ROW(0.72, 0.82, 1.00)::vec3, 0.0, 29.0);

-- Lower-contrast, darker checker floor so the subject stays brightest.
INSERT INTO material (name, kind, albedo, albedo2, checker, f0, kr_max)
VALUES ('studio-tile', mat_diffuse(),
        ROW(0.46, 0.46, 0.45)::vec3, ROW(0.19, 0.20, 0.24)::vec3,
        1.6, 0.045, 0.14)
ON CONFLICT (name) DO NOTHING;

SELECT mesh_add_quad('ground', 'studio-tile', 40.0);

-- Cube scaled into a slab; mesh_add_box makes a cube of half-extent 1.
SELECT mesh_add_box('plinth', 'slate', 1.0);
SELECT mesh_place('plinth', m34_scale(1.15, 0.34, 1.15,
                                      ROW(0.0, 0.34, 0.0)::vec3));

-- XZ quads pitched 12 degrees past vertical (102 degrees) and yawed +/-35
-- degrees inward to form a shallow V that reflects the checker floor.
SELECT mesh_add_quad('mirror-left',  'mirror', 1.90);
SELECT mesh_add_quad('mirror-right', 'mirror', 1.90);
SELECT mesh_place('mirror-left',
                  m34_place(1.0, radians( 35.0), ROW(-2.70, 1.90, -1.30)::vec3,
                            radians(102.0)));
SELECT mesh_place('mirror-right',
                  m34_place(1.0, radians(-35.0), ROW( 2.70, 1.90, -1.30)::vec3,
                            radians(102.0)));

-- Two sealed halves of one Suzanne mesh, loaded from separate OBJ files.
SELECT mesh_load_obj('head-glass', 'hero-glass', :'objl');
SELECT mesh_load_obj('head-gold',  'gold',       :'objr');

-- Same transform for both halves keeps them one head; y = 1.86 puts it on
-- the plinth.
SELECT mesh_place('head-glass', m34_place(1.20, radians(0.0),
                                          ROW(0.0, 1.86, 0.0)::vec3));
SELECT mesh_place('head-gold',  m34_place(1.20, radians(0.0),
                                          ROW(0.0, 1.86, 0.0)::vec3));

SELECT scene_reindex();

COMMIT;

SELECT m.name, mt.name AS material, count(*) AS triangles
FROM tri t JOIN mesh m USING (mesh_id) JOIN material mt USING (mat_id)
GROUP BY m.name, mt.name ORDER BY m.name;
