-- ---------------------------------------------------------------------------
-- One head, two materials, between two mirrors.
--
--   docker cp examples/suzanne_left.obj  pg_rt:/tmp/
--   docker cp examples/suzanne_right.obj pg_rt:/tmp/
--   docker cp examples/hero_scene.sql    pg_rt:/tmp/
--   printf '\\set objl `cat /tmp/suzanne_left.obj`\n\\set objr `cat /tmp/suzanne_right.obj`\n\\i /tmp/hero_scene.sql\n' \
--     | docker exec -i pg_rt psql -U rt -d rt
--
-- See examples/torus_scene.sql for why the mesh goes through the container's
-- filesystem rather than through argv.
--
-- From a psql session on the host, started in the repository root:
--
--   \set objl `cat examples/suzanne_left.obj`
--   \set objr `cat examples/suzanne_right.obj`
--   \i examples/hero_scene.sql
--   SELECT render(640, 400, 2, 6, p_refine => 16);
-- ---------------------------------------------------------------------------

BEGIN;

SELECT scene_clear();

-- Two materials the default scene does not carry.
--
-- Gold rather than the copper the torus scene uses, because it sits opposite
-- glass here and needs to be the warmest thing in frame.  A metal's Fresnel
-- term is its tint -- see fresnel_metal -- so tint is the reflectance at normal
-- incidence and the material rises to a white 1.0 at grazing on its own; there
-- is no f0 or kr_max to set, those two apply only to diffuse surfaces.
INSERT INTO material (name, kind, tint, spec_e, spec_k)
VALUES ('gold', mat_metal(), ROW(1.00, 0.77, 0.34)::vec3, 180.0, 2.2)
ON CONFLICT (name) DO NOTHING;

-- Glass of this scene's own, because the default crown-glass is tuned for a
-- different job.  Its indices run 1.500/1.530/1.560, an Abbe number of 8.8
-- against 64 for the BK7 it is named after -- seven times a real glass, chosen
-- deliberately so the fringing survives being quantised to 8 bits on the flat
-- faces of a box seen head-on.
--
-- A curved solid seen nearly edge-on in a mirror is the opposite case.
-- Refraction bends hardest at grazing incidence, so the same exaggeration that
-- reads as a coloured edge on a box turns the reflected head into an oil
-- slick: the three channels leave along genuinely different paths and land on
-- different parts of the room.  Halving the spread to an Abbe of 22 keeps the
-- dispersion visible as dispersion -- still three times a real glass -- and
-- stops it becoming the only thing in the frame.
--
-- The absorption is lighter than crown-glass's for a related reason: this is a
-- solid half-head rather than a thin box, so a ray's path through it is much
-- longer and Beer-Lambert is an exponential in that length.
INSERT INTO material (name, kind, ior, absorb, spec_e, spec_k)
VALUES ('hero-glass', mat_glass(),
        ROW(1.518, 1.530, 1.542)::vec3, ROW(0.16, 0.09, 0.11)::vec3,
        420.0, 1.6)
ON CONFLICT (name) DO NOTHING;

-- A mirror is a metal that is nearly white and nearly smooth.  The specular
-- lobe is narrow and weak on purpose: a mirror shows the light by reflecting
-- the sky disc, and a broad lobe on top of that paints a second, softer copy
-- of the same source onto the glass.
INSERT INTO material (name, kind, tint, spec_e, spec_k)
VALUES ('mirror', mat_metal(), ROW(0.95, 0.96, 0.97)::vec3, 2000.0, 0.8)
ON CONFLICT (name) DO NOTHING;

-- The plinth.  Dark and matte, because it is the one surface here that is
-- meant to be looked past rather than at: everything else in frame reflects,
-- refracts or checkers, and without something plain the eye has nowhere to
-- rest.  kr_max is low for the same reason the floor's is -- see the note on
-- checker-tile -- but lower still, so the plinth reads as the base of the
-- composition and does not become a fourth mirror.
INSERT INTO material (name, kind, albedo, f0, kr_max)
VALUES ('slate', mat_diffuse(), ROW(0.15, 0.155, 0.17)::vec3, 0.04, 0.09)
ON CONFLICT (name) DO NOTHING;

-- A dark, faintly cool room instead of open daylight.
--
-- This is the whole reason the sky became scene state.  Every surface here but
-- the plinth shows its environment rather than itself -- two mirrors, gold, and
-- glass -- so under the default daylight gradient the panels came back as flat
-- bright rectangles and the gold was pushed toward white no matter what the
-- key light did.  A dark environment is what lets a specular material read as
-- the material rather than as a picture of the sky.
--
-- fill is raised well above the daylight 0.09 at the same time, and the two
-- moves are not in tension.  Dropping the sky to a twentieth of its brightness
-- drops the ambient with it, which would take the checker floor to black in
-- the corners the key does not reach; the fill term is how much of the sky a
-- diffuse surface gathers, and a small dark room bounces proportionally far
-- more of itself around than an open sky does.
SELECT sky_set(ROW(0.085, 0.092, 0.115)::vec3,   -- horizon
               ROW(0.022, 0.026, 0.045)::vec3,   -- zenith
               0.34);                            -- ambient the floor gathers

-- The lighting is stated rather than inherited, for the reason given in
-- torus_scene.sql: scene_clear() leaves `light` alone, so a file that says
-- nothing renders under whatever the last scene installed.
--
-- Two panels.  The key is warm, high and to the right, and carries the sky
-- disc -- so the glint the gold and the mirrors reflect is the light that is
-- actually shading the head.  The fill is cool, low, opposite, and carries no
-- disc: it exists to keep the glass half from going to a silhouette against
-- its own mirror image, and a second visible sun would give the trick away.
--
-- sky_e is derived from panel size the same way scene_default derives it: the
-- disc is a cos^n lobe at half brightness at sqrt(2 ln 2 / n) radians, and the
-- key's 2.6-unit panel stands 5.85 units off the head, so it is
-- atan(1.3/5.85) = 0.219 rad across and n = 2 ln 2 / 0.219^2, about 29.
DELETE FROM light;
SELECT light_softbox('key',
                     ROW(4.30, 4.30, 3.20)::vec3,   -- where it is
                     ROW(0.00, 1.95, 0.00)::vec3,   -- what it aims at
                     2.6, 2.6, 3, 150.0,
                     ROW(1.00, 0.95, 0.86)::vec3, 26.0, 29.0);
SELECT light_softbox('fill',
                     ROW(-4.60, 2.60, 1.40)::vec3,
                     ROW(0.00, 1.80, 0.00)::vec3,
                     3.4, 3.4, 3, 42.0,
                     ROW(0.72, 0.82, 1.00)::vec3, 0.0, 29.0);

-- The hero states its own floor rather than borrowing checker-tile.
--
-- The default scene's tile runs 0.90 against 0.16, a contrast of nearly six to
-- one, and it earns that there: it is the brightest thing in an outdoor frame
-- and it is what a chrome ball is for looking at.  Here it fought the subject.
-- Under a dark sky the floor is lit almost entirely by the key, so those pale
-- squares came back as the brightest surface in the picture and pulled the eye
-- off the head.  Halving the contrast and darkening both squares puts it back
-- under the subject where it belongs, and it still reads unambiguously as a
-- checker in the mirrors -- which is the job it has to keep doing.
--
-- The cells are bigger for the same reason: at the default 1.0 the pattern is
-- fine enough at this camera distance to read as texture rather than as tiles,
-- and a busy floor under a busy subject is what made the earlier frames hard
-- to look at.
INSERT INTO material (name, kind, albedo, albedo2, checker, f0, kr_max)
VALUES ('studio-tile', mat_diffuse(),
        ROW(0.46, 0.46, 0.45)::vec3, ROW(0.19, 0.20, 0.24)::vec3,
        1.6, 0.045, 0.14)
ON CONFLICT (name) DO NOTHING;

SELECT mesh_add_quad('ground', 'studio-tile', 40.0);

-- The plinth: a cube squashed into a slab.  mesh_add_box only takes one half
-- extent because a box that is not a cube is a scale away, and the scale is
-- the thing the transform column already does well.
SELECT mesh_add_box('plinth', 'slate', 1.0);
SELECT mesh_place('plinth', m34_scale(1.15, 0.34, 1.15,
                                      ROW(0.0, 0.34, 0.0)::vec3));

-- The mirrors, as a shallow V opening toward the camera.
--
-- mesh_add_quad builds in the XZ plane, so each one is a floor until it is
-- pitched a quarter turn about X -- that is what m34_place's pitch is for, and
-- without it these twelve matrix entries would have to be written out by hand.
-- Pitched, the quad's +y normal becomes +z; yawed by t it becomes
-- (sin t, 0, cos t), so a positive yaw on the left panel and a negative one on
-- the right turns the pair inward to face each other across the head.
--
-- Thirty-five degrees, beside the head rather than behind it, and -- the part
-- that actually mattered -- pitched twelve degrees past vertical.
--
-- The angle came first and was not enough.  At twenty degrees and further back
-- the panels bounced the camera's view over the head's shoulder into open sky;
-- turned in to thirty-five they catch the profile, so the frame carries the
-- face head-on and both sides of it at once, which is the only way to see that
-- the split runs all the way through rather than being painted on the front.
--
-- They still did not read as mirrors.  A vertical panel reflects horizontally,
-- and what sits horizontally opposite these is sky -- so each one came back a
-- flat bright rectangle, which is precisely what a mirror is not.  The fix is
-- the pitch: at 102 degrees they face slightly downward and pick up the
-- checker floor, and a reflected checker is unmistakably a reflection.  It
-- also gives the glass half something with structure behind it to refract.
-- Twelve degrees is close to the whole usable range -- at twenty-two the
-- panels look down on the head, the reflections lift off the floor, and the
-- heads read as floating.
--
-- Not parallel, though, which would give the infinity tunnel.  That tunnel is
-- bounded by maxdepth rather than by anything physical -- it just stops, at a
-- depth that moves when the render arguments move.  A V converges instead:
-- each reflection is smaller and further round than the last, and the sequence
-- ends because the panels run out, which is a fact about the scene.
--
-- Centred at y = 1.90, which is the half-extent, so the bottom edge sits on the
-- floor: pitching maps the quad's half-extent in z onto y.
SELECT mesh_add_quad('mirror-left',  'mirror', 1.90);
SELECT mesh_add_quad('mirror-right', 'mirror', 1.90);
SELECT mesh_place('mirror-left',
                  m34_place(1.0, radians( 35.0), ROW(-2.70, 1.90, -1.30)::vec3,
                            radians(102.0)));
SELECT mesh_place('mirror-right',
                  m34_place(1.0, radians(-35.0), ROW( 2.70, 1.90, -1.30)::vec3,
                            radians(102.0)));

-- The head, in two halves that were cut and sealed before they got here.
--
-- The cut used to be a DELETE on the sign of a triangle's centroid, done here
-- after loading the whole head twice.  That was exact -- the mesh has its seam
-- snapped to x = 0 and no face straddles the plane, so it partitioned 3936
-- triangles a side with nothing left over -- and it was still wrong, because
-- what it produced was an open shell.
--
-- The renderer's dielectric assumes a closed solid: it flips an inside/outside
-- state when a ray crosses a surface and accumulates absorption over the path
-- until the ray crosses back out.  A ray that leaves through a hole never
-- registers the exit, so it escapes carrying the wrong direction, the wrong
-- absorption, and a state that stays flipped for the rest of its life.  The
-- glass came back dark and blotchy and flecked with gold -- rays loose inside
-- it, striking the other half's inner surfaces.
--
-- Sealing it needs the boundary loops, and finding a boundary loop is mesh
-- work rather than something a WHERE clause can say.  So the split moved into
-- the mesh: see the header of either file.  Suzanne is not watertight to begin
-- with either, which is the part that would have been missed by capping only
-- the cut -- she has 168 boundary edges of her own around the eyes.
--
-- Both halves still take the *same* transform, which is what keeps them one
-- head rather than two that have drifted apart.
SELECT mesh_load_obj('head-glass', 'hero-glass', :'objl');
SELECT mesh_load_obj('head-gold',  'gold',       :'objr');

-- y = 1.86 sets the head down on the plinth rather than through it: the mesh
-- spans -0.984..0.984 in its own coordinates, so at a scale of 1.2 its lowest
-- point is 1.181 below its centre, and the plinth's top face is at 0.68.
SELECT mesh_place('head-glass', m34_place(1.20, radians(0.0),
                                          ROW(0.0, 1.86, 0.0)::vec3));
SELECT mesh_place('head-gold',  m34_place(1.20, radians(0.0),
                                          ROW(0.0, 1.86, 0.0)::vec3));

SELECT scene_reindex();

COMMIT;

SELECT m.name, mt.name AS material, count(*) AS triangles
FROM tri t JOIN mesh m USING (mesh_id) JOIN material mt USING (mat_id)
GROUP BY m.name, mt.name ORDER BY m.name;
