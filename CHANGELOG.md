# Changelog

## Unreleased

- **Breaking:** a wrong option now names itself. Every function that reads options
  returns `{:error, %Smith.Error{reason: :invalid_options}}` with the new `option`
  field, such as `{:missing, :against}` or `{:unknown, :depht}`. Functions outside
  a recipe used to return a bare `{:error, :invalid_options}`; match on the struct
  instead. `Smith.Error.message/1` turns any reason into a sentence, and previews
  and `Smith.Case` failures use it. See
  [wrong options](guides/errors-and-limits.md#wrong-options).
- **Breaking:** some mistakes are reported as wrong options that used to have another
  reason: sketch options (`:invalid_sketch_options`), a fillet radius or chamfer
  distance that is not positive (`:invalid_argument`), text without a font
  (`:invalid_font`) and a malformed `Smith.SVG.write/3`
  (`:invalid_layout_or_options`, or `:revision_mismatch` for a stale layout).
  Exports check every option before they mesh, so `Smith.Export.write_many/2` returns
  a bad placement or tolerance with the bundle name in `part` instead of as
  `:export_failed`. An invalid joint frame names the joint instead of its member.
- **Breaking:** `Smith.export/2` returns `{:ok, %{path: path, bytes: bytes, revision:
  revision}}` instead of `{:ok, :ok}`, and refuses a result that was edited after
  evaluation. `Smith.Export.publish/2` returns the `path` and `bytes` of the manifest.
- `Smith.cut/2` and `Smith.fuse/2` with three or more tools use one native operation
  for every kind of tool, unless it has a callback. Filleted, drilled and sketched
  tools and earlier results used to be applied one by one. Tools that crowd the same
  place are now applied one by one instead. The geometry is the same, but revisions
  change and faces and edges can be listed in another order. Check selectors that end
  in `Smith.Selector.take/2` on a tie.
- A list of tools is no longer evaluated again when one of them fails, which took
  exponential time for nested recipes.
- Deprecated `Smith.cut_many/2` and `Smith.fuse_many/2`. Pass the list to `Smith.cut/2`
  or `Smith.fuse/2`, which group the tools themselves and name the one that failed.
- Malformed values that used to raise, such as an improper list of formats, return
  the same error. No option accepts a number beyond 1.0e100.
- The display mesh of an export has no gaps. OCCT could leave triangles out of a face
  without an error, so a viewer showed holes in a part whose print mesh was closed.
  The display mesh now passes the same checks as the print mesh, or is made from it.
  An export without a valid display mesh fails with `{:invalid_preview_mesh, reason}`.
- Start a recipe from a STEP file with `Smith.from_step/1`, as in
  `Smith.from_step("part.step") |> Smith.cut(tool)`. Sizes are converted to millimeters,
  and an edited file is picked up by the next evaluation. An assembly arrives as one
  combined shape. See [importing](guides/exporting.md#import-a-step-file).
- Split an evaluated result into one result per solid with `Smith.solids/1`, for
  example to name the parts of an imported assembly.
- **Breaking:** cutting, fusing, intersecting, splitting, sectioning, drilling or
  pocketing a shape whose solids overlap returns `:overlapping_solids`, and so does
  using one as a tool. It used to return a wrong shape without an error, such as a
  hole that was not there. This concerns `Smith.compound/1` and imported assemblies.
  Fuse the solids first, or cut each one. The reference of a pocket may still overlap
  itself.
- Solids that touch are cut, split and drilled correctly in one shape. A pin that
  filled its hole, or a block in a cavity, could give a wrong shape. A fuse now unites
  them instead of failing with `:invalid_shape` or losing one of them. A section on the
  wall between them, or an intersection with a face there, counts it once.
- Comparisons, containment checks, protected material and support removal count
  overlapping solids in one input once. They could miss material before. So could a
  clearance if the shape also had a loose edge or face.
- State a design's requirements as ExUnit tests with `Smith.Case`. Check gaps,
  containment, travel, stops, retention and printability. A failure reports the
  measurement, the shortfall and the offending pose, and writes a JSON report
  and an offline review. Follow [executable requirements](guides/requirements.md)
  and the sliding box example.
- Check a fit across the variation of its dimensions with `Smith.Tolerance`. It
  evaluates every combination of limits, names the worst parts, ranks each
  dimension's influence and estimates the nominal change that would restore a
  failed fit. `Smith.Case.assert_tolerance/3` keeps the check in a test suite.
  See [tolerances and print variation](guides/tolerances.md).
- Check a mechanism in the order it is used. Declare joint movements with
  `Smith.Motion` and inspect them with `Smith.Inspection.sequence/3`. Joints can
  move one after another or together, and every part is checked against every
  other part it moves past. Declare which pairs may touch or must engage, replay
  any moment, and keep the check in a test suite with
  `Smith.Case.assert_sequence/3`. See [coordinated motion](guides/motion.md).
- Play a checked sequence in an offline review with
  `Smith.Review.export(design, path: path, sequence: report)`. The timeline pauses at
  each collision and shows how much of the path was checked.
- Turn repeated coupon readings into a compensation and a remaining variation
  with `Smith.Calibration.spread/2`. Print profiles store the variation, which is
  `nil` until measured and resets when the process changes.
- Measure the gap between two bodies with
  `Smith.Inspection.clearance(pin, against: socket)`. Serialize
  `Smith.Inspection.travel/2` reports with `Smith.Inspection.json/1`.
- A travel and a sequence speak the same language. `resolution:` is a distance in mm,
  also for a turn. `tolerance:` defaults to 1.0e-6 mm. Both report
  `minimum_clearance`, `first_contact`, `first_interference`, `first_violation` and
  `maximum_interference`, and `travel_pose/2` and `sequence_pose/2` replay any of them
  by name, or a share of the path with `progress:`.
- Move the joints of an evaluated assembly with `Smith.Assembly.pose/2`, as in
  `Smith.Assembly.pose(result, door: 30)`. The parts are not built again. It takes the
  coordinate names of `Smith.Motion.move/3`, so the `pose` of a sequence event works too.
- Attach a part to another in one call with `Smith.Assembly.attach/3`, as in
  `Smith.Assembly.attach(cabinet, :door, on: :case, at: hinge, kind: :revolute)`. It is
  short for a `joint/3` on each part and the `connect/3` between them.
- `Smith.Assembly.fetch_member/2` returns one member as `members/1` describes it, with
  its pose and options.
- A custom plane whose X direction is nearly parallel to its normal now has square
  axes. Joints on such a plane moved parts slightly out of place.
- Clearance checks report 0 mm for a part buried inside a compound. The check
  already failed on overlap, but reported the distance to the nearest surface.
- Check walls, lettering, local thickness, bridges, overhangs and unsupported
  starts against a calibrated print profile. Compare orientations and open
  failed measurements in an offline review. Add breakaway supports to STL
  and 3MF separately from the finished design, and check rigid removal.

- Share an offline model with `Smith.Review.export/2`. Move connected parts,
  inspect named poses and design variants, replay checked interference and
  include ray-traced stills in one HTML file. See the [review guide](guides/reviews.md).
- Offline reviews and Kino previews fit the model to the shape of the canvas. A long bar
  seen from the front used to fill less than a fifth of a wide canvas and now fills 85%.
  Opening a file, choosing a view or layout and **Fit model** measure the visible parts
  from the current side. Orbiting keeps the zoom, and resizing keeps the point in the
  middle of the canvas.
- Place a `Smith.Part` with several materials in an assembly with `Smith.Assembly.part/4`.
  It stays one member: its regions share every placement, pose and print orientation, and
  it exports as one 3MF with a named mesh per region. Offline reviews, Livebook and
  `Smith.Render` show its colors, and the assembly report lists its materials. A review
  refuses inspection reports from before a material was changed. See
  [parts with several materials](guides/assemblies.md#parts-with-several-materials).
- Select assembly components in Kino and use touch and keyboard navigation
  in both notebook and documentation previews.

- Inspect a proposed cut with `Smith.Inspection.pocket/3`. Compare the actual
  removal to protected material and replay withdrawal against the remaining
  stock. Follow the new [organizer lesson](examples/organizer.livemd).

- Cut removable cavities with `Smith.pocket/3`. Pull toward a supporting
  plane, check remaining floor and wall distances and protect named regions.

- Build `Smith.clearance_envelope/2` from a seated solid or named parts.
  Reserve the whole translation path with independent allowances per side
  and optional outward draft.

- Inspect translations, rotations and joint travel against named obstacles.
  Check where a stop engages, distinguish contact from interference and
  replay problem poses with `Smith.Inspection`. Reports distinguish sampled
  positions from paths bounded clear throughout the motion.

## 0.5.0

### Materials and SVG artwork

- Assign named materials to regions with `Smith.Material` and `Smith.Part`.
  Preview and inspect regions together and export a multipart 3MF with
  the material assignments intact.
- Use `Smith.SVG.inlay/3` to clip layered artwork to a planar face, cut
  blind pockets and fill them with flush material regions.
- Preserve exact SVG circles and strokes under uniform scaling to avoid
  thin islands between coincident outlines.

### Modeling and inspection

- Round inside and outside corners of simple polygons with
  `Smith.Sketch.fillet/2`. Both polygon windings are supported.
- Check sampled wall thickness, feature width and overhangs with
  `Smith.Inspection`. Reports include measurement locations and the
  geometry revision for tracing results back to the model.

### Studio previews

- Pass `renderer: :raytrace` to `Smith.Render.png/2` or `Smith.Render.write/3`
  for CPU-rendered shadows and highlights. Choose `:draft` or `:final`.
  The existing rasterizer remains the default.
- Studio previews preserve the fitted camera, material identities and
  revisions. Empty comparison layers keep their revision without adding
  geometry to the render.

### Upgrading

Update Smith to `~> 0.5.0`. This release requires OCEx `~> 0.5.0` and
continues to use OCCT 7.9.3. Keep the OCEx `priv/ocex_raytrace` executable
in deployments that generate studio previews.

## 0.4.0

- Add immutable SVG assets and deferred artwork recipes, with fills, strokes,
  holes, group selection, units/transforms, physical fitting, and plane placement.
- Add geometry-linked SVG reports/previews, filled-outline export, and centerline
  paths for sweeps/projection. Unsupported visible features return tagged errors.
- Add an original volleyball asset, equivalent outlined fixture, and interactive
  file-upload/keychain notebook with raised and engraved variants.
- Accept SVG compact decimals and retain six licensed upstream icon fixtures
  with physical sizing, extrusion and engraving regression checks.
- Automatically batch compatible Boolean operations and independent holes,
  reuse repeated pure geometry, and compose consecutive rigid transforms.
- Reuse expensive pure prefixes across edits with a bounded, expiring snapshot
  cache. Preserve callbacks, input geometry, validation, and original errors.
- Improve mesh connectivity traversal and STL serialization performance.
- Require OCEx 0.4 from Hex. The evaluation-cache supervisor starts automatically;
  existing recipes need no new options or application configuration.

## 0.3.0

- Refine the Livebook and documentation viewer toolbars, clipping controls,
  and responsive sizing.
- Add immutable font snapshots and deferred text recipes using OCEx 0.3.
  Position text on any plane, extrude names and fuse/cut them into parts.
- Measure actual ink, fit names proportionally, and validate placement/margins
  and visible height. Reports include font SHA-256, glyph layout and geometry
  revision, with matched headless PNG and font-independent outline SVG artifacts.
- Add a text/keychain guide and licensed varsity-style Graduate example font.
  Native builds now require FreeType, HarfBuzz and pkg-config.

## 0.2.0

- Reorganize guides and Livebooks into a 0.2 learning path, with CAD terminology,
  measured drawing lessons, and explicit limitations in the phone study.
- Render drawings through `Smith.Kino.render/2` with responsive sizing, fullscreen,
  and SVG download; screen sizing preserves the export's millimeter dimensions.

- Add geometry-derived dimensions, bounded topology inspection, explicit containment/clearance checks, and JSON reports with revision-linked artifacts.
- Add headless depth-buffered PNG views and colored stage comparisons without a browser or GPU.
- Add measured SVG dimensions with extension lines, center marks, and explicit placement.
- Add Kino standard views, native edge overlays, clipping controls, and colored layers.
- Ship an agent modeling guide, an optional Smith CAD skill, and a curated repository `llms.txt` alongside ExDoc's generated index.

- Add `Smith.from_result/1` to branch from evaluated geometry without rebuilding earlier operations.

- Add world-space and sketch Bézier curves backed by OCEx 0.2.
- Add an iPhone 17 Pro modeling study with dimensioned profile stations, inspection checks, and one-piece/split exports. Document the unresolved edge-roll defect; this study is not a validated case-fit reference.

- Add a Raspberry Pi enclosure Livebook covering reference geometry, a sliding tray, cam latch, cooling duct, clearance checks, and printable exports, with interactive previews in HexDocs.

- Render geometry examples throughout the README, guides, and API docs from their accompanying code. Include SVG drawing outputs and still images for GitHub.
- Display sampled paths and edge-only geometry in the shared Kino renderer.

## 0.1.0

- Return Kino previews directly and accept piped evaluation/view results; preview failures raise with their reason.

- Add parallel/conical curve projection, projected-wire face conversion, and a projection Livebook.

- Add symmetric and tapered extrusion, extrusion up to a plane, and a worked extrusion Livebook.

- Add evaluated assembly views for installed, display, and exploded inspection; update assembly notebooks.

- Add named joint frames, directed connections, five motion types, limits, and resolved pose reports.

- Add reusable nested assemblies, path lookup, leaf enumeration, and tree-aware export reports.

- Add planar split/section, draft, face extraction, 3D surface offset, and open-surface thickening.
- Update the worked models and assembly notebook, and add a staged forming notebook with analytic checks.

- Add measured selectors, stable sorting, unions/exclusions, and topology metadata inspection.
- Add planar mirrors, spheres, ring tori, rounded rectangles, and straight slots.
- Add blind holes, counterbores, and countersinks with explicit entry planes and depth.
- Document assembly export and move assembly result/export modules under `lib/assembly/`.
- Add smooth lofts, open-path sweeps, and shelling with signed thickness.
- Add composable edge/face selectors, explicit paths, and local sketch splines.
- Add a worked Livebook and a guide for selection, profile placement, and hollow parts.

Initial release of Smith.

- Immutable Elixir recipes backed by native OCEx geometry.
- Primitives with shared `at:` and per-axis `align:` options, world-coordinate profiles, booleans, finishing, and explicit placement.
- Local planes and sketches, alignment, convex corner fillets, cutouts, extrusion, revolve, and ruled loft.
- Named assemblies with references, reusable instances, print placement, and printable extras.
- STEP/BREP/STL/3MF bundles with print-mesh and STEP round-trip checks, separate export directories, and assembly manifests.
- Optional Livebook previews with fullscreen, staged examples, and PNG downloads.
- API reference with executable examples, option defaults, coordinate conventions, and error contracts. Guides cover installation, modeling, assemblies, export checks, and Livebook.

- Added `Smith.Drawing` orthographic views, curve sampling, and millimeter SVG/DXF polyline export, with a guide and executable Livebook.
