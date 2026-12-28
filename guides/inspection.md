# Inspect and validate models

A valid solid can still be the wrong shape. Measure evaluated geometry, state the
requirements explicitly, and keep each report tied to the revision it checked.
These tools work in ordinary Elixir scripts; neither vision nor Livebook is required.
The complete script is `examples/inspection.exs`; `examples/inspection.livemd`
provides an interactive version.

## Named inspection inputs

Names refer to snapshots you supply. They can describe complete parts, intermediate
stages, or selected subshapes. They do not promise persistent face identities after
an edit. Reevaluate the model and rebuild selections when dimensions change.

```elixir
alias Smith.{Drawing, Inspection, Measure, Plane, Selector}

plate = Smith.box(40, 24, 6)
{:ok, plate_result} = Smith.evaluate(plate)

holes = [Smith.cylinder(2, 8, at: {10, 12, -1}), Smith.cylinder(2, 8, at: {30, 12, -1})]
{:ok, drilled} = plate_result |> Smith.from_result() |> Smith.cut(holes) |> Smith.evaluate()
Smith.Kino.render(drilled, view: :top, edges: true)
```

<div class="smith-doc-preview" data-preview="inspection-drilled" data-model="drilled" data-label="Plate with measured holes">
<p>Interactive preview available in HexDocs.</p>
</div>

## Topology queries and selectors

Topology inspection returns metadata rather than native handles. Pages include
source revision, total matches, and the next offset. Native topology order is not
stable across revisions. Prefer a geometric selector to a remembered face index.

```elixir
{:ok, page} = Inspection.topology(drilled, :edges, selector: Selector.type(:circle), limit: 10)
IO.inspect(page, label: "Circular edges")

left = fn edge ->
  edge.type == :circle and abs(elem(edge.center, 0) - 10) < 1.0e-6 and
    abs(elem(edge.center, 2) - 6) < 1.0e-6
end

right = fn edge ->
  edge.type == :circle and abs(elem(edge.center, 0) - 30) < 1.0e-6 and
    abs(elem(edge.center, 2) - 6) < 1.0e-6
end

{:ok, spacing} = Measure.distance(drilled, {:circle_center, left}, {:circle_center, right}, axis: :x)
{:ok, diameter} = Measure.diameter(drilled, left)
{:ok, width} = Measure.extent(drilled, :x)
```

A measurement selector must match exactly one item. Multiple matches return an
error; refine the selector to identify one edge. Circle centers and radii come
from native curves, including arcs; they are not inferred from mesh vertices.

## Requirements and reports

```elixir
{:ok, report} = Inspection.run(%{plate: drilled}, checks: [
  {:topology, :plate, :solids, expected: 1},
  {:bounds, :plate, {{0, 0, 0}, {40, 24, 6}}, tolerance: 1.0e-6},
  {:measurement, :plate, spacing, expected: 20, tolerance: 1.0e-6},
  {:measurement, :plate, diameter, expected: 4, tolerance: 1.0e-6}
])

:passed = report.status
{:ok, json} = Inspection.json(report)
IO.puts(json)
```

`{:ok, report}` means inspection ran. `report.status` tells you whether the
requirements passed. A failed requirement has `status: :failed`, with its measured
value, expectation, units, and tolerance. A kernel error, unknown name, or stale
measurement is `:error`. An empty or failed section must not be treated as evidence
that there is no material.

The JSON contains no native handles. Model summaries include revisions, native
bounds, area, volume, and topology counts. A text-only agent can use these values
to decide what to change and rerun the same requirements afterward.

## Containment and clearance

```elixir
ledge = Smith.box(4, 10, 1, at: {38, 7, 5})
{:ok, failed} = Inspection.run(%{plate: plate_result, ledge: ledge}, checks: [
  {:contained, :ledge, :plate, tolerance: 1.0e-7}
])

:failed = failed.status
[excess] = failed.checks
IO.inspect({excess.measured, excess.unit, excess.bounds}, label: "Outside material")
ledge_scene = [{plate_result, {130, 150, 170}}, {ledge, {210, 55, 45}}]
Smith.Kino.render(ledge_scene, edges: true)
```

<div class="smith-doc-preview" data-preview="inspection-ledge" data-model="ledge_scene" data-label="Overhanging feature">
<p>Interactive preview available in HexDocs.</p>
</div>

This reports 20 mm³ outside the plate. Containment measures volume for solids,
area for faces, and length for curves. Its tolerance uses those units. To check whether a
feature is fully supported, inspect its bottom face against the supporting body.
Exposed area indicates an overhang, even when the fused result is a valid solid.

For mating parts, use `{:clearance, :pin, :socket_body, minimum: 0.1,
tolerance: 1.0e-6}`. It measures material distance and also checks common volume.
A pin contained inside solid material has zero distance, but that is interference,
not a successful zero-clearance fit. Linear and volume tolerances are separate.

## Wall thickness, feature width and overhangs

Run these optional checks before export. Set the limits from the design.
They work without a printer profile or a slicer.

```elixir
tray = Smith.box(20, 16, 10)
       |> Smith.shell(openings: Selector.facing(:z), thickness: -0.6, count: 1)
stripe = Smith.box(0.5, 8, 0.2)
bracket = Smith.box(4, 6, 8) |> Smith.fuse(Smith.box(7, 6, 1, at: {0, 0, 8}))

{:ok, limits} = Inspection.run(%{tray: tray, stripe: stripe, bracket: bracket}, checks: [
  {:wall_thickness, :tray, minimum: 0.8, tolerance: 0.001, subdivisions: 2},
  {:feature_width, :stripe, normal: {0, 0, 1}, minimum: 0.4, tolerance: 0.001},
  {:overhang, :bracket, build_direction: {0, 0, 1}, maximum: 45, tolerance: 0.01,
    reference_point: {0, 0, 0}, contact_tolerance: 1.0e-6},
  {:overhang, :bracket, build_direction: {0, 1, 0}, maximum: 45, tolerance: 0.01,
    reference_point: {0, 0, 0}, contact_tolerance: 1.0e-6}
])

[:failed, :passed, :failed, :passed] = Enum.map(limits.checks, & &1.status)
{:ok, limits_json} = Inspection.json(limits)
IO.puts(limits_json)
```

**Wall thickness** measures the shortest sampled span through solid material.
From each sample, a ray follows the inward facet normal to the first boundary
of that solid. A void ends the span. The exit normal must be within 45° of
the ray to count, which filters grazing hits on adjacent sides. The tray wall
measures 0.6 mm. Each solid in a compound is inspected independently. Fuse
touching solids first to inspect their continuous material.

**Feature width** uses the same test in planes perpendicular to `normal`.
It projects the facet normals into these planes. Facets whose normals are
within 5° of either axis direction are treated as caps and skipped.
The stripe measures 0.5 mm across even though it is only 0.2 mm deep.
Use the artwork plane normal for extruded details. The check measures local
chords, so rounded ends and tapered tips can give small widths. For a
`Smith.Part`, feature checks examine each material region separately,
including flush inlays. Wall and overhang checks use the combined body.
Both width checks report the narrowest pair `point_a`, `point_b` and require
`measured + tolerance >= minimum` in mm.

**Overhangs** measure downward slope away from a vertical wall. Upward
faces and vertical walls score 0°, flat undersides 90°. The largest angle
must be at most `maximum + tolerance` in degrees. The bracket's lip scores
90° when built along +Z and becomes vertical along +Y. The report gives the
worst facet's center (`point`) and outward `normal`. The build direction is
normalized. A contact plane passes through `reference_point` perpendicular
to that direction. Only facets with **all three vertices** within
`contact_tolerance` mm of the plane are exempt. Omit both contact options
to include every facet. The check estimates orientation only. It cannot
tell whether a bridge will print, generate supports or validate toolpaths.

### Reading a sampled result

Each result includes `source_revision`, a zero-based `solid_index` within
the source or region and, for material features, `region` and `region_revision`.
All points use world coordinates in mm. The `sampling` map records the
tessellation settings (`deflection` defaults to 0.05 mm, minimum 0.001 mm,
angular deflection 0.2 radians), triangle count, eligible measurements
(`samples`) and the longest sample triangle edge (`max_edge_mm`).
Width checks divide each facet into `subdivisions`² equal-area triangles
(default 1, range 1–16 per edge) and sample their centers. Overhangs use
one normal per facet.

An oblique ray that clips a convex corner can get arbitrarily short near
the shared edge. Smith groups connected coplanar triangles and checks
the actual convex edge segments between patches. Both endpoints of the
chord must project onto the same segment, allowing 1.0e-7 mm at its ends.
For example, if a groove cuts through the base at one end, the remaining
wall elsewhere is still checked.

`sampling.corner_samples` counts these corner chords. They are excluded from
the width limit. A thin ridge with an apex angle between 45° and 90° can
therefore pass. Inspect `shortest_corner` for the shortest chord's length,
endpoints, solid index and any material region. Check sharp tips separately.
The corner rule works on planar patches. Tessellated curves can leave
facets touching a rim only at a vertex, so even a thick cone can yield
an inconclusive result. A slanted end on a planar part can also be
inconclusive when the chord projects beyond the shared edge.

For other oblique exits, `sampling.excluded_samples` counts the rays.
With one subdivision, each such first ray triggers three extra probes on
the same facet (`sampling.refined_samples`). A long inclined ray can cross
a thin wall, for example under a narrow V-groove. Smith projects the span
onto the exit normal (the in-plane normal for feature widths).
`shortest_excluded` identifies the least perpendicular depth (`depth_mm`)
alongside the ray length (`measured`) and endpoints. A depth below the
minimum after tolerance turns an otherwise passing check into `:error`
with `:inconclusive_width`. The projection uses the exit facet's infinite
plane and could land outside the facet. Confirm with a section through
the feature.

A pass covers the measured samples. Curves, very narrow details, sharp
corners and oblique surfaces can produce misleading estimates or go
unsampled. Deflection controls tessellation. It does not bound the error in
the measured spans or angles. On curved surfaces the worst measurement can
change in either direction as deflection decreases. Increase subdivisions
for large facets and verify critical dimensions with sections or explicit
measurements.
Set a numerical tolerance for floating-point comparisons at the threshold.
Missing solids, invalid meshes, missing ray intersections and solids with no
eligible samples yield `:error`. Per-solid `errors` identify the solid and
its region when applicable. If valid measurements remain, the report keeps
the worst one and its `measurement_status` (`:passed`, `:failed` or
`:inconclusive`), even if another solid could not be measured.
Each check allows up to 100,000 potential samples including
extra probes, then stops with `:sample_limit`. This limit applies after
native meshing.

## Images and report files

```elixir
{:ok, artifacts} = Inspection.write(report, "output/inspection",
  views: [:isometric, :top, :front, :right],
  sections: [Plane.xz(y: 12)],
  width: 640,
  height: 480
)
IO.puts(artifacts.report)
```

Each run gets its own directory and a JSON manifest. Images reference both the
source and rendered geometry revisions. Failed containment checks also produce
images of the excess material. Read the returned manifest rather than selecting
an old image by its filename. An image generation failure does not write a final
report manifest; partial image files can remain in that run's directory.

`Smith.Render.write/3` writes an individual PNG. By default it uses an orthographic software
depth buffer, with no GPU, browser, display server, or additional renderer install.
Top looks from +Z, front from −Y, and right from +X. Named views use world axes,
not inferred product orientation. Pass a `Smith.Plane` for another convention.
Images use tessellation. Mesh deflection, numerical measurement tolerance,
manufacturing tolerance, and printer compensation are different quantities.

## Studio previews

Use `renderer: :raytrace` on an evaluated model, a material part or a list of
opaque layers. For example, add a contrasting button to the drilled plate
from the first section.

```elixir
alias Smith.{Material, Part, Render}

controls =
  Part.new(:controls)
  |> Part.region(:base, Smith.from_result(drilled), material: Material.new(:navy, color: "#2C4B72"))
  |> Part.region(:key, Smith.cylinder(4, 3, at: {20, 12, 6}),
    material: Material.new(:gold, color: "#FFC446"))

{:ok, controls} = Smith.evaluate(controls)
opts = [view: :isometric, width: 720, height: 540]
{:ok, _} = Render.png(controls, opts)

if Code.ensure_loaded?(OCEx.Raytrace) do
  studio = [renderer: :raytrace, quality: :final] ++ opts
  {:ok, _} = Render.write(controls, "controls.png", studio)
end
```

<div class="smith-doc-preview" data-preview="inspection-controls" data-model="controls" data-label="Gold button on a drilled plate">
<p>Interactive preview available in HexDocs.</p>
</div>

Compare the same camera and four material regions on a
[recessed keypad](https://github.com/ntodd/smith/blob/main/benchmarks/studio.exs).
Look at the gap around the low green key and the rounded edges of the buttons.

| Default raster | Final studio preview |
| --- | --- |
| ![Flat shading on a navy keypad with three colored buttons](figures/studio-raster.png) | ![The same keypad with shadows inside the recesses and highlights on the buttons](figures/studio-final.png) |

Both `Render.png/2` and `Render.write/3` accept the same options. Studio images
include the renderer and quality in the PNG metadata along with the view,
revisions and material identities. The fixed lighting uses a virtual floor
just below the model in world Z. It casts no new geometry into the model.

| Quality | Primary samples per pixel | Light samples per primary | Pixel limit |
| --- | ---: | ---: | ---: |
| `:draft` (studio default) | 1 | 6 | 2,097,152 |
| `:final` | 4 | 16 | 1,048,576 |

Use the default rasterizer for clipping, edges and wire geometry. Studio
requests for those features return `:unsupported_clip`, `:unsupported_edges`
or `:unsupported_wire`. Avoid coincident colored surfaces. Each scene can
have up to 64 layers, 500,000 vertices and 500,000 triangles in total.
Exceeding those limits returns `:invalid_scene`. Empty comparison layers
keep their revision in the PNG. A wholly empty scene returns `:empty_shape`.

Studio previews require an OCEx package with the CPU helper. OCEx 0.4.0
supports raster previews only. A missing helper returns `:renderer_unavailable`.
Up to two jobs can run at once. A third gets `:renderer_busy` after scene
packing. Set `:threads` to 1–8 per job (default up to eight online schedulers).
The native round trip has a 60,000 ms default timeout, adjustable from 1 to
120,000 ms. On `:render_timeout` the helper stops. To cancel earlier, stop the
task calling Smith. Scene preparation and PNG encoding are outside that limit.

## Compare modeling stages

```elixir
{:ok, change} = Inspection.compare(plate_result, drilled)
IO.inspect({change.added_mm3, change.removed_mm3}, label: "Stage material changes")

layers = [
  {drilled, {130, 150, 170}},
  {change.removed, {210, 55, 45}},
  {change.added, {45, 170, 90}}
]
Smith.Kino.render(layers, view: :isometric, edges: true)
```

<div class="smith-doc-preview" data-preview="inspection-change" data-model="layers" data-label="Removed material in red">
<p>Interactive preview available in HexDocs.</p>
</div>

The removed material is red and added material green. The same layer list works
with `Smith.Render.png/2`. These are opaque solids, so orbit or clip the scene to
inspect occluded regions. Full BREP differences can be expensive for coincident
curved faces. They locate changes that a total-volume comparison can miss.

## Drawing dimensions

```elixir
{:ok, drawing} = Drawing.new(drilled, on: :xy)
{:ok, drawing} = Drawing.dimension(drawing, width, orientation: :horizontal, offset: -6)
{:ok, drawing} = Drawing.dimension(drawing, spacing, orientation: :horizontal, offset: 18)
{:ok, drawing} = Drawing.dimension(drawing, diameter, offset: -3)
{:ok, svg} = Drawing.svg(drawing, hidden: false, title: "Measured mounting plate")
Smith.Kino.render(drawing, label: "Measured mounting plate", hidden: false)
```

<div class="smith-doc-preview" data-preview="inspection-dimensions" data-model="svg" data-label="Dimensions measured from geometry">
<p>Dimensioned SVG available in HexDocs.</p>
</div>

Dimensions retain source revision, measured value, and anchors. A mismatched
revision or foreshortened projection is rejected. Linear, radius, diameter, and
angular dimensions are supported. SVG includes extension lines, arrows, and
center marks; placement is explicit. There is no automatic label layout or sketch
constraint solver. Annotated DXF currently returns `:unsupported_annotations`.

## Working with agents

Give an agent the requirements, coordinate convention, source drawing or model,
and the location of its output directory. Ask it to keep assumptions separate
from measurements and to return the inspection manifest with its changes.

The [agent modeling guide](agent-modeling.html) is available as plain Markdown
through ExDoc's `llms.txt`. Smith also ships `skills/smith-cad/SKILL.md` for harnesses
that support skills. The guide and skill describe which tools to use and how to check their results.
