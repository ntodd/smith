# Share a standalone model review

`Smith.Review.export/2` writes a single HTML file. Send the file itself.
The recipient can open it directly in a current browser, even offline. Neither
person needs Kino or a running notebook. A mail preview may block scripts;
save the attachment and open it in a browser instead.

```elixir
plate = Smith.box(60, 40, 5) |> Smith.hole(on: :top, diameter: 8, through: :all)
{:ok, review} = Smith.Review.export(plate, path: "Plate.html")
true = File.stat!(review.path).size == review.bytes
```

The destination directory must exist. A failed export leaves the previous file
in place. `review.revision` identifies the original geometry; `review.export_id`
also covers the packaged viewer, components, controls and inspection data.
Changing the title, for example, changes the handoff but not the geometry.

A [part with several materials](assemblies.md#parts-with-several-materials) has the
colors of its materials and lists them in the components panel. In an assembly it is
selected, hidden and moved as one component.

## Let the recipient move a part

A joint already describes what moves, in which direction and how far. Here the
positive local Z of a YZ plane points along world X. The slide starts 10 mm
from its datum; the stop is attached to the base, not the carriage.

```elixir
alias Smith.{Assembly, Inspection, Plane, Review}

{:ok, stage} =
  Assembly.new(:slide)
  |> Assembly.part(:base, Smith.box(80, 30, 4))
  |> Assembly.part(:carriage, Smith.box(20, 24, 8, at: {0, 3, 5}),
    exploded_offset: {0, 0, 18})
  |> Assembly.part(:stop, Smith.box(4, 30, 12, at: {68, 0, 4}))
  |> Assembly.attach(:carriage, on: :base, name: :travel,
    at: Plane.yz(), kind: :linear, limits: [offset: {0, 56}], offset: 10)
  |> Smith.evaluate()

{:ok, _} = Review.export(stage,
  path: "Slide.html",
  views: [:installed, :exploded, :top],
  controls: [:travel])
```

<div class="smith-doc-preview" data-preview="review-slide" data-model="stage" data-label="Slide at the exported pose">
<p>Interactive preview available in HexDocs. Run the example for the standalone motion controls.</p>
</div>

Use the connection's **source joint**, not the part name. A list of paths such
as `[:travel, "head/turn"]` preserves presentation order. A linear slider uses
millimeters, a revolute slider uses degrees. A cylindrical joint exposes both
`.offset` and `.angle`; a ball exposes `.x`, `.y` and `.z`. Rigid connections
follow their parents without a slider. Nested motion follows the grounded end
of each connection, even when an outer connection pins a moving child.

For an unbounded coordinate provide a finite range, for example
`controls: [travel: [range: {0, 40}, step: 0.5]]`. For multiple coordinates
use `range: [offset: {0, 10}, angle: {-45, 45}]`. A range must contain the
starting value and cannot extend a joint's limits. A locked native coordinate
stays fixed. Use the normalized coordinate ID such as `"head/turn.angle"`
in a named pose. Off-step poses and checked events remain exact.

## Show where a design fails

This carriage first touches the stop at **48 mm**. The example deliberately
checks only every 2 mm, so the first sampled overlap is later. Click a collision
event to show the native intersection in red. The browser does not run a CAD
solver or infer clearance from the triangles.

```elixir
{:ok, stroke} = Inspection.travel(stage,
  joint: :travel, offset: {0, 56}, against: :stop,
  method: :sampled, resolution: 2, minimum: 0.25)

:failed = stroke.status
:sampled = stroke.analysis.coverage
true = stroke.first_contact.at == 48 and stroke.first_interference.at == 50

{:ok, _} = Review.export(stage,
  title: "Carriage stop",
  path: "Review.html",
  views: [:installed, :exploded, :isometric, :top, :front],
  controls: [travel: [label: "Slide travel", step: 1]],
  scenes: [
    [name: "Home", view: :isometric],
    [name: "Contact", pose: [travel: 48], highlight: [:stop]],
    [name: "Section", view: :front, clip: {Plane.xz(y: 15), :negative}]
  ],
  annotations: [[on: :carriage, at: {10, 15, 13}, text: "Carriage center"]],
  inspections: %{"Stop clearance" => stroke},
  studio: [views: [:installed, :exploded], quality: :draft])
```

Use `method: :adaptive` for bounds between samples. **Sampled** results only
describe the tested poses. **Continuous** coverage uses native distance bounds;
**inconclusive** intervals remain unresolved. See [travel inspection](inspection.md)
for tolerance, resolution and evaluation budgets. The gap and interference
numbers come from Smith's report, not a browser measurement. Unrelated joint
motion or a displaced layout makes the checked configuration inapplicable.
A jump restores the inspected pose. Only joint paths with a matching control
can be replayed interactively; free travel is a report, not a new constraint.

`inspections:` also accepts named `Smith.Inspection.run/2` reports, pocket
checks with measured wall and floor distances, and before/after comparisons.
For example, review material removed by a cut:

```elixir
{:ok, difference} = Inspection.compare(Smith.box(60, 40, 5), plate)
{:ok, _} = Review.export(plate, path: "Drilling.html",
  inspections: %{"Drilling" => difference},
  variants: [{"Thicker", Smith.box(60, 40, 8) |> Smith.hole(on: :top, diameter: 8, through: :all)}])
```

A variant is a precomputed model, not a rescaled mesh. To give one its own
controls or evidence, use `{name, {source, options}}` in the variants list.
Each design has its own presentation. Stale source revisions, swapped diagnostic
solids and changed constraint settings return `{:error, :revision_mismatch}`.

To play a mechanism through its steps, pass a `Smith.Inspection.sequence/3` report
as `sequence: report`. The file gets a Play button, a timeline, a button for each
phase, and jumps to the problems. If there are none, it jumps to the closest approach
that was measured. It adds sliders for the joints that move. See
[coordinated motion](motion.md#watch-it).

A [printability report](printability.md) shows the profile, placement and
sample coverage. Select **Section** on a failed span or thickness to see its
endpoints, or on an overhang to locate the slope. Select it again to restore
the prior cut. The dimension is a model measurement, not a projected screen
length. Restore the installed pose and show all parts to review that evidence.

## Using the file

- Drag to orbit, Shift-drag to pan, scroll to zoom. On touchscreens drag with
  one finger or pan and pinch with two. With the canvas focused use the arrow
  keys, Shift + arrows, +/− and F to fit. Click a component or select its row.
- Views, layouts and **Fit model** size the visible parts to the canvas as seen
  from the current side. Orbiting does not zoom, so a long part can reach past
  the edges when you turn it from an end view. Press F to fit it again.
- Installed, display and exploded layouts use the same world offsets as
  `Smith.Assembly.view/2`. Changing camera does not undo an exploded layout.
  A scene restores absolute coordinates, not offsets from the last scene.
- A note's `:at` is local to `:on`, or a world point when `:on` is omitted.
  Clipping discards a half-space visually; it does not cut solids or cap a mesh.
- Studio shows **stills of the exported pose**, never the current slider state.
  Choose `quality: :final` for a finished image. Native ray-tracing limits and
  errors are the same as `Smith.Render.png/2`. Without WebGL the file presents
  the included stills, or a small raster PNG if studio was not requested.

**What leaves your machine:** the file has extractable meshes, notes, names,
inspection summaries, requested diagnostic geometry and images. Hiding parts is
not redaction. Manufactured extras and variants are included. References are
omitted by default; set `references: true` explicitly to share them or use them
in evidence. A `sequence:` includes them, because the motion was checked against
them. Set `references: false` to leave out their geometry; their names can still
appear in the list of problems. No model recipes, native BREP handles or STEP files are attached.

For a two-axis enclosure with a checked sliding lid, run
`mix run examples/review.exs` in a Smith checkout and open `output/Review.html`.
