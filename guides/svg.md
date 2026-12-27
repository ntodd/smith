# SVG artwork

Import SVG line art or filled outlines as measurable planar CAD geometry. Fit it
in millimeters, place it on any plane, then extrude and fuse or cut it like text.
The [interactive notebook](svg-notebook.html) includes a local file upload,
selection, sizing, stroke width, raised/engraved controls, and printable exports.

## Snapshot and inspect

```elixir
alias Smith.{SVG, Plane, Sketch, Font, Text}
{:ok, artwork} = SVG.load(Path.join(:code.priv_dir(:smith), "svg/volleyball.svg"))
IO.inspect(SVG.elements(artwork), label: "Selectable SVG elements")
motif = SVG.new(artwork, width: 18, align: {:center, :center})
{:ok, layout} = SVG.layout(motif)
IO.inspect(Map.take(layout.report, [:width, :height, :area, :regions, :source_sha256]))
{:ok, previews} = SVG.write(layout, "output/svg-inspection")
```

<div class="smith-doc-preview" data-preview="svg-volleyball" data-model="motif" data-label="Imported volleyball geometry">
<p>Interactive preview of the converted SVG regions.</p>
</div>

`SVG.from_binary/1` accepts uploaded bytes. Loading parses the document and saves
its SHA-256; it does not build native geometry. Editing the source file cannot
change an existing asset. `SVG.new/2` records a deferred recipe; `Smith.svg/2` is
a shorthand. Evaluation and reports use the same geometry snapshot.

## Fills, strokes and selection

| Mode | Result |
| --- | --- |
| `:painted` (default) | Union of selected filled areas and expanded strokes |
| `:fill` | Filled contours, with holes and disconnected islands |
| `:strokes` | Visible stroke areas, including open centerlines, caps and joins |

A regular extrusion merges painted regions, including a white background.
Select the intended group or use stroke mode for line art. For separate
colors, use [a flush inlay](#flush-multicolor-inlays).

```elixir
seams = SVG.new(artwork, select: "seams", mode: :strokes,
  width: 18, stroke_width: 0.6, align: {:center, :center})
{:ok, seam_layout} = SVG.layout(seams)
```

Selection accepts IDs, group IDs/labels, lists, stable element indices, and
`{:fill, "black"}` or `{:stroke, "black"}`. Paint selection uses the resolved
source string, not a color-distance calculation. An unmatched selection fails.
`reference: :document` keeps selected pieces registered to the same document
bounds and size. Use `reference: :selection` to size/align only selected artwork.

Source stroke widths follow SVG affine transforms and uniform CAD scaling.
`stroke_width:` overrides them in final millimeters, after all transforms.
This is useful for adjusting groove width independently of motif size. An
unreachable size, such as fitting a fixed 2 mm round stroke into 1 mm, fails
with `:size_unreachable` rather than distorting the geometry.

## Size and placement

`width:` sets artwork width; `height:` sets height. Specifying both contains the
artwork within the box without stretching. `SVG.fit/3` also accepts a margin.
Artwork bounds exclude blank document margins; `bounds: :viewport` explicitly
uses the document viewport instead. Measurements use native kernel tolerances.

Without an explicit size, physical units follow the document (96 px per inch).
A viewBox-only SVG uses its viewBox dimensions as the viewport in CSS pixels.
The importer resolves viewBox and transforms, then flips SVG Y into CAD Y.
Default alignment preserves the document origin. Use `:min`, `:center`, `:max`,
or `:origin` for each axis, `at: {x,y}` for the anchor and `on:` for the plane.
Scalar extrusion follows the plane's normal.

## Flush multicolor inlays

`SVG.inlay/3` cuts pockets and fills them with the visible paint from a
positioned SVG. The result is one evaluated `Smith.Part.Result`. In this
64 × 40 mm badge, the ridge covers the sun, the snow covers the peaks, and
the navy stripe across the left slope exposes the original tile. The stripe
is intentional. Remove the path with `fill="navy"` for a solid teal slope.

```elixir
alias Smith.{Material, Plane, SVG}

{:ok, scene} = SVG.from_binary("""
<svg viewBox="0 0 60 36">
  <circle cx="36" cy="15" r="11" fill="orange"/>
  <path fill="teal" d="M2 29 L20 8 L32 22 L41 13 L57 29 Z"/>
  <path fill="ivory" d="M14 15 L20 8 L26 15 L22 14 L19 17 L17 15 Z"/>
  <path fill="ivory" d="M36 18 L41 13 L47 19 L42 17 L40 19 L38 17 Z"/>
  <path fill="navy" d="M9 25 H23 L27 27 H9 Z"/>
  <g fill="ivory">
    <circle cx="9" cy="9" r="1.2"/>
    <circle cx="53" cy="12" r="1.2"/>
    <circle cx="13" cy="5" r="0.8"/>
  </g>
</svg>
""")

tile = Smith.Sketch.rounded_rectangle(64, 40, 6) |> Smith.extrude(3)
art = SVG.new(scene, width: 60, bounds: :viewport, align: {:center, :center},
  on: Plane.xy(z: 3))

{:ok, badge} = SVG.inlay(tile, art,
  name: :summit, depth: 0.6, direction: :negative,
  base_material: Material.new(:night, color: "#162F4B"),
  materials: %{
    "orange" => Material.new(:sun, color: "#FF884D"),
    "teal" => Material.new(:ridge, color: "#27BAAA"),
    "ivory" => Material.new(:snow, color: "#FFF1CF"),
    "navy" => :base
  })

{:ok, files} = Smith.export(badge, "output", name: "summit", formats: [:three_mf],
  print_rotation: {{1, 0, 0}, 180}, on_bed: true, angular_tolerance: 0.1)
```

<div class="smith-doc-preview" data-preview="svg-inlay" data-model="badge" data-label="Four materials in a flush mountain badge">
<p>Rotate the badge to see the flush surface and solid backing.</p>
</div>

The artwork sits on the top face at Z = 3. With `direction: :negative`, the
pockets extend down to Z = 2.4. The export turns the whole part face down
so the color spans three 0.20 mm layers at a uniform layer height. Assign
filaments and arrange the part in the slicer.

### Paint and material mapping

Use `SVG.elements(scene)` to inspect each element's resolved `style`. Keys in
`:materials` match the exact paint string, so `"red"` and `"#ff0000"` need
separate entries. Map several paints to the same material to collect all
their islands in one region. Each material ID names its region and must
have a consistent color, including the base. Map a paint to `:base` to hide
earlier ink without adding a new region.

Later elements cover earlier ones, even if a selection lists them out of
order. A stroke covers its fill unless `paint-order` reverses them.
Use `mode: :fill` or `mode: :strokes` on the SVG recipe to use just one.
Holes and transparent paint reveal what lies underneath. Flatten gradients,
masks, filters, markers and partial opacity to opaque paths before importing.

An error like `{:error, {:unmapped_paint, 2, :fill, "ivory"}}` identifies
the element by ID or zero-based index, the paint kind and the missing key.
Only paint visible on this part needs a mapping. A part that the artwork
misses keeps a single base region.

### Across a seam

Position the artwork **once** in the original assembly coordinates. Pass the
same recipe to `SVG.inlay/3` for each half before moving either half for
printing. Each call clips to the planar faces of that half, respecting holes.
For a face already on Z = 0 with solid material above, use `Plane.xy()` and
the default positive direction. Leave out the print rotation in that case.

### Checking your artwork

A plane that misses the face or points the cut outward gives
`:no_inlay_surface`. Straight pockets must stay inside the solid. Reaching
a hidden recess, crossing the back or exiting through a tapered side wall
gives `:inlay_breakthrough`. The depth check probes an extra 0.0001 mm.
Allow enough backing for your print process.

A successful inlay can still fail mesh validation. For example, two square
patches touching only at one corner leave four surfaces meeting along an
edge of the pocket. Export can return
`{:error, {:region, "white", :invalid_print_mesh}}` even when the white
base printed fine by itself. Separate the patches with a real gap or join
them with a bridge that has positive width. Smith preserves the artwork
and leaves that choice to you.

`bounds: :viewport` sizes and aligns the drawing. Paint beyond the viewBox
can still reach a larger face. Trim it in the source when you want a crop.
Circular primitives that stay circular use exact disks and rings. Other
curved strokes are sampled, so nearly coincident boundaries can leave thin
islands. Use filled outlines with shared edges where exact contact matters.

Each material pair is checked for overlapping volume. The default tolerance
is zero. Use `volume_tolerance: 0.001` for up to 0.001 mm³ of numerical noise
per pair. This does not add a gap. To verify that the assembled regions
reproduce the base, check both differences for each part.

```elixir
{:ok, delta} = Smith.Inspection.compare(tile, badge)
true = delta.added_mm3 <= 0.001 and delta.removed_mm3 <= 0.001
```

## Engraved and raised volleyball tags

```elixir
base = Sketch.slot(80, 24)
  |> Sketch.cut(Sketch.circle(2, at: {-34, 0}))
  |> Smith.extrude(3)
{:ok, font} = Font.load(Path.join(:code.priv_dir(:smith), "fonts/Graduate-Regular.ttf"))
text = Text.new("ALEX", font: font, size: 10, align: {:center, :center},
  at: {10, 0}, on: Plane.xy(z: 2.8))
{:ok, text} = Text.fit(text, {38, 15}, margin: 1, min_size: 5)
base = Smith.fuse(base, Smith.extrude(text, 1))
engraving = SVG.new(artwork, width: 18, align: {:center, :center},
  at: {-20, 0}, on: Plane.xy(z: 3))
raised = SVG.new(artwork, width: 18, align: {:center, :center},
  at: {-20, 0}, on: Plane.xy(z: 2.8))
engraved_tag = Smith.cut(base, Smith.extrude(engraving, -0.6))
raised_tag = Smith.fuse(base, Smith.extrude(raised, 0.8))
{:ok, engraved_result} = Smith.evaluate(engraved_tag)
{:ok, raised_result} = Smith.evaluate(raised_tag)
{:ok, files} = Smith.export(engraved_result, "output/svg-keychains", name: "engraved", on_bed: true)
```

<div class="smith-doc-preview" data-preview="svg-keychain" data-model="engraved_result" data-label="SVG volleyball and personalized name">
<p>Interactive preview of the engraved volleyball keychain.</p>
</div>

Both versions should remain one printable solid. Raised artwork overlaps the
base by 0.2 mm. The engraving leaves 2.4 mm of base beneath it. Region count,
width and height are not printer-resolution or minimum-wall guarantees.

The bundled MIT-licensed original is stroked. `volleyball-outlined.svg` contains
filled outlines of the same motif, generated with 0.001 mm sampling. Tests
compare their symmetric difference against boundary length times that tolerance.
User artwork and team assets belong in private consumer projects.

## Reuse centerlines

`SVG.paths/1` returns positioned wire models with element IDs and closed/open
metadata. Open paths also expose a `Smith.Path` for the existing sweep API;
closed loops expose `path: nil` because Smith sweeps require open paths.

```elixir
{:ok, line_asset} = SVG.from_binary("<svg viewBox='0 0 20 20'><path fill='none' stroke='black' d='M0 0H20'/></svg>")
{:ok, [%{path: spine}]} = SVG.paths(SVG.new(line_asset, width: 20))
swept = Smith.Sketch.circle(0.3, on: Plane.yz()) |> Smith.sweep(spine)
{:ok, swept_result} = Smith.evaluate(swept)
```

## Supported content and failures

Paths support absolute/relative M/L/H/V/C/S/Q/T/A/Z, implicit repetition,
compact arc flags, and SVG's implicit closure for fills. Quadratic/cubic curves
and elliptical arcs remain native curves. Native stroke expansion samples general curves
using `tolerance: 0.01` in final mm. Straight edges, round caps and circular
primitives that stay circular are analytic. `SVG.outline_svg/2` exports sampled filled boundaries for reuse.

Basic shapes, rounded rectangles, nested group transforms, local `<use>`
references, inline styles and inherited presentation attributes are supported.
The nonzero and even-odd fill rules preserve nested holes, intersections, and
separate regions. Hidden content and editor metadata are excluded.

Stylesheets, text, raster images, external references, gradients/patterns,
clipping/masks, filters, dashes, markers, alpha color syntax, non-scaling strokes and partial opacity
return errors identifying the affected element. Convert text to paths or use
`Smith.Text`; use a vector editor to expand unsupported effects. Nested SVG
viewports and preserveAspectRatio slice/clipping are currently unsupported.
No unsupported visible geometry is silently omitted.

XML has a 4 MiB limit, bounded nesting, node and expansion counts. DTDs/entities
and processing instructions (except the initial XML declaration) are rejected.
No network or script execution occurs. Native complexity limits return tagged
errors. Like other OCEx operations, geometry runs synchronously on serialized
dirty schedulers; it cannot be forcibly cancelled inside the VM.
