# Exporting printable models and assemblies

Use `Smith.export/3` for verified print output.
STL is a triangle mesh; 3MF also records units, while STEP retains native CAD
geometry for exchange. A slicer turns STL or 3MF into printer instructions.
Use the [inspection guide](inspection.md) to check design dimensions before export. Use `Smith.export/2` only when you need a single raw STEP or STL file.

## Verified part bundles

```elixir
{:ok, result} = Smith.box(20, 10, 4) |> Smith.evaluate()
{:ok, files} = Smith.export(result, "output", name: "block", on_bed: true)

files.step
files.stl
files.three_mf
files.verification.mesh
```

<div class="smith-doc-preview" data-preview="exporting-0-result" data-model="result" data-label="Exported block">
<p>Interactive preview available in HexDocs.</p>
</div>

A bundle is written below `output/<name>/<geometry_revision>/<export_id>/`. It includes `model.step`, `model.brep`, `model.stl`, `model.3mf`, `model.json`, and `verification.json`. Each export gets a unique ID, even when geometry is unchanged. The root `current.json` points to the latest verified exports; old directories are preserved.

The returned record includes `name`, `revision`, `export_id`, `step`, `stl`, `three_mf`, `volume`, display `mesh`, and `verification`. Paths for unrequested formats are `nil`.

## Formats and print placement

| Option                 | Default                    | Meaning                                                      |
| ---------------------- | -------------------------- | ------------------------------------------------------------ |
| `name:`                | Required                   | String starting with a letter/digit, then letters, digits, `_`, or `-`               |
| `formats:`             | `[:step, :stl, :three_mf]` | Nonempty unique subset of those formats                      |
| `on_bed:`              | `false`                    | Center printable XY bounds and put minimum Z at zero         |
| `print_rotation:`      | None                       | `{axis_vector, degrees}`, about the world origin             |
| `build_direction:`     | None                       | Axis pointing up from the bed; replaces `print_rotation:`   |
| `print_offset:`        | Zero                       | World translation after print rotation                       |
| `tolerance:`           | `0.03`                     | Absolute linear mesh deflection in mm                        |
| `angular_tolerance:`   | `0.5`                      | Angular mesh deflection in radians                           |
| `step_tolerance:`      | `1.0e-6`                   | Maximum relative STEP volume error, capped at `1.0e-5`       |
| `display_offset:`      | Zero                       | Viewer placement; does not move printable geometry           |
| `display_orientation:` | `:print`                  | `:installed` keeps display geometry in installed coordinates |
| `metadata:`            | `%{}`                      | Caller data added to the verification record                 |

`on_bed: true` is applied after print rotation and cannot be combined with `print_offset:`. STEP and BREP retain the evaluated orientation. STL and 3MF use the resolved print placement. The display mesh uses 0.03 mm linear and 0.5 rad angular deflection, independently of the requested print settings, unless it [fails its checks](#export-checks). Returned paths are relative if the output root is relative.

```elixir
{:ok, files} = Smith.export(result, "output",
  name: "side-printed-block",
  formats: [:stl, :three_mf],
  print_rotation: {{1, 0, 0}, 90},
  on_bed: true,
  tolerance: 0.02,
  angular_tolerance: 0.1
)

# The exported STL, in its print orientation.
print_model = files.stl |> File.read!() |> Smith.Mesh.from_stl()
```

<div class="smith-doc-preview" data-preview="exporting-1-print-model" data-model="print_model" data-label="Print orientation">
<p>Interactive preview available in HexDocs.</p>
</div>

Smaller deflection values generally produce more triangles and larger files. `tolerance:` is not a dimensional offset or printer clearance. Model clearances explicitly in the design. 3MF contains millimeter geometry; it is not a configured printer project.

For a [print with sacrificial supports](printability.md), export a `Smith.Print`.
It defaults to bed alignment and STL plus 3MF. The supported bundle identifies
its finished model, profile and support regions. Export the original for STEP.

## Export checks

Export first compares the evaluated shape's BREP hash with its stored revision,
then requires positive volume and at least one solid. Evaluation and the native
constructors perform OCCT shape validation; the bundle does not separately run
a new validity check on the input shape.

The print mesh is welded, serialized as binary STL, and read back. Smith then checks:

- Every edge belongs to exactly two triangles, traversed in opposite directions.
- The number of triangle components connected by shared edges equals the native solid count for the whole part. Individual material regions use the boundary shell count described below.
- Signed mesh volume differs from native volume by less than 0.5%.

The STL round trip matters because STL stores coordinates as 32-bit floats.
3MF is generated from the welded mesh before that float conversion. The
exporter does not independently reimport the 3MF archive.

The display mesh in `current.json` has to pass the same three checks, for the
whole part and for each material region. If it has a gap or is too coarse for a
small round feature, Smith uses the triangles of the checked print mesh in its
place. The manifest is then as large as your print settings make it. Display
meshes keep separate vertices per face, so weld them with `Smith.Mesh.weld/2`
before you inspect them.

Every requested STEP is read back and checked for native validity, the same
solid count, and relative volume error strictly below `step_tolerance:`.
This does not compare boundary distances or prove that every dimension
survived exchange.

Even STEP-only bundles run the mesh checks; this API is for printable solid models. For faces/edges or raw exchange use the lower-level `Smith.export/2` or OCEx operations. Mesh checks do not certify physical fit, printer calibration, supports, strength, or absence of arbitrary triangle self-intersections. Check design clearances and critical dimensions separately. A fully enclosed cavity can produce multiple disconnected boundary shells inside one solid; the current component-count check rejects that arrangement.

## One part with multiple materials

Use `Smith.Part` when several regions print together. The example cuts three
shallow pockets into a marker and fills them flush with the top surface.
Each material has a stable ID and a preview color. Reuse the same material
in several regions to share one base material entry.

```elixir
alias Smith.{Material, Part}

navy = Material.new(:navy, color: "#244365")
mint = Material.new(:mint, color: "#39C3B0")
gold = Material.new(:gold, color: "#F7AD38")
coral = Material.new(:coral, color: "#F6695B")

blank = Smith.Sketch.rounded_rectangle(54, 24, 6) |> Smith.extrude(4)
dots = for x <- [-15, 0, 15], do: Smith.cylinder(5.5, 0.8, at: {x, 0, 3.2})
[left, center, right] = dots

marker =
  Part.new(:marker, volume_tolerance: 1.0e-7)
  |> Part.region(:body, Smith.cut(blank, dots), material: navy)
  |> Part.region(:left, left, material: mint)
  |> Part.region(:center, center, material: gold)
  |> Part.region(:right, right, material: coral)

{:ok, marked} = Smith.evaluate(marker)
{:ok, bundle} = Smith.export(marked, "output", name: "marker", on_bed: true)
IO.puts(bundle.three_mf)
```

<div class="smith-doc-preview" data-preview="exporting-material-marker" data-model="marked" data-label="Four materials in one flush marker">
<p>Interactive preview available in HexDocs.</p>
</div>

The [3MF Core specification](https://github.com/3MFConsortium/spec_core/blob/master/3MF%20Core%20Specification.md)
defines base materials and components. The file has one mesh object per
named region, one parent object and one build item. The build item carries
the entire rotation and translation, including bed centering. Disconnected
islands can share a region. Material names and display colors travel with
the geometry. Slicers may still assign every region to the first extruder.
Check the mapping in your slicer before printing.

- Smith fuses solids within a region before checking it against other regions.
  Overlapping members of a compound contribute their volume only once.
  Disconnected members remain separate islands of the same mesh.
- `volume_tolerance` limits pairwise intersection between regions in mm³ and defaults to zero.
  Touching faces are allowed. An overlap returns
  `{:error, {:region_overlap, first, second, volume}}`. Tolerated overlap
  stays in the component meshes. A gap is empty space. Compare the union
  against the intended solid with `Smith.Inspection.compare/2` to find gaps.
- `Smith.Inspection.run/2` measures the union and lists the regions with
  their revisions and materials. The part revision also changes when
  an assignment changes. `Smith.Render` and `Smith.Kino` use the region colors.
  Section images show the union's outline without internal material boundaries.
- For a fully embedded core, the surrounding region has both an outer
  boundary and a closed inner one. Each region must have one connected mesh
  component per native boundary shell, with consistent winding and correct
  signed volume. The union still needs one component per solid, so an empty
  sealed cavity can still fail the whole-part check.
- STEP, STL and BREP carry the union. The display record includes the union
  mesh and each colored region mesh. The exporter checks the union and
  each component separately. Curved interfaces are tessellated independently.
  Mesh checks do not certify exact coincidence of their triangles.
  If a small round feature reports `{:region, name, :mesh_volume_mismatch}`,
  try a finer mesh with `angular_tolerance: 0.1` in the export options.
- Use an assembly when each member needs its own printable files. Material
  parts are standalone export inputs. Existing geometry-only models and
  assembly exports keep their original behavior.

## Assembly exports

```elixir
assembly_recipe =
  Smith.Assembly.new(:enclosure)
  |> Smith.Assembly.part(:base, Smith.box(20, 10, 4), print: [on_bed: true])
  |> Smith.Assembly.part(:lid, Smith.box(20, 10, 2),
    position: {0, 0, 12}, print: [on_bed: true])

{:ok, assembly} = Smith.evaluate(assembly_recipe)
{:ok, files} = Smith.export(assembly, "output", name: "enclosure")
files.assembly_step
files.references_step
files.print_pack
files.parts
```

<div class="smith-doc-preview" data-preview="exporting-2-assembly" data-model="assembly" data-label="Exported enclosure">
<p>Interactive preview available in HexDocs.</p>
</div>

The assembly result produces checked manufactured-part bundles, a geometry-only installed assembly STEP/BREP, a separate reference-only STEP, and `printables.zip` containing requested STL/3MF pairs. `installed: false` parts remain printable but stay out of the installed assembly. References never enter the print pack. STEP carries geometry without a named XCAF product tree; member identity remains in Smith results, filenames, and reports.

Assembly options are `name:`, `formats:`, `tolerance:`, `angular_tolerance:`, `step_tolerance:`, `metadata:`, and `part_metadata:`. Print and display placement belong on each assembly part, not in these export options. `part_metadata:` maps member names to metadata maps. See [Assemblies](assemblies.md).

## File writes and failures

Files are staged and checked before the root manifest is replaced. A failed export preserves the prior current manifest and all earlier permanent files; it may leave a unique unpublished directory for inspection. Run writers to the same output root sequentially. There is no multi-process publication lock.

`Smith.Export.write_many/2` publishes several independent `{result, options}` entries together. Assemblies enforce ownership of their part names and reject stale member geometry. `Smith.Export.publish/2` only updates records; it does not run the file or geometry checks performed by the bundle writers. Do not manually modify evaluated structs or overwrite files beneath an existing export ID.

## When an export fails

Inspect the returned reason before changing the model. Common failures are:

| Reason | What to check |
| --- | --- |
| `:mesh_volume_mismatch` | Reduce linear and angular deflection for curved or small features |
| `:invalid_print_mesh` | Check disconnected shells, touching parts, and mesh edge connectivity |
| `{:invalid_preview_mesh, reason}` | Check for a very large `display_offset:`. Neither the display mesh nor the print mesh passed in the display frame |
| `:no_solids` | Extrude or revolve a face before printable export |
| `:revision_mismatch` | Use the unmodified result from `Smith.evaluate/1` |
| `:step_volume_mismatch` | Inspect the STEP round trip and the chosen threshold |
| `:assembly_part_conflict` | Choose a standalone export name that is not owned by an assembly |

The return from `Smith.Export.mesh/3` exposes the checked STL and the
mesh report when successful. `Smith.Mesh.inspect/1` can inspect a welded
native mesh directly when diagnosing connectivity; that report alone does
not represent the serialized STL check.

## Single-file exchange

For a raw file:

```elixir
{:ok, file} = Smith.export(result, "block.step")
IO.puts("#{file.path}: #{file.bytes} bytes")
```

<div class="smith-doc-preview" data-preview="exporting-3-result" data-model="result" data-label="STEP geometry">
<p>Interactive preview available in HexDocs.</p>
</div>

The record also has the `revision` of the geometry, as a bundle's does. This overwrites the given file, requires the parent directory to exist, and does not perform bundle verification or update `current.json`. Raw STL uses OCEx defaults of 0.1 mm / 0.5 rad.

## Import a STEP file

Start a recipe from a part that was drawn elsewhere with `Smith.from_step/1`. It
takes the same operations as a recipe you wrote yourself:

```elixir
imported = Smith.from_step("block.step")
drilled = imported |> Smith.cut(Smith.cylinder(3, 20, at: {10, 5, -1}))
```

<div class="smith-doc-preview" data-preview="exporting-import" data-model="drilled" data-label="Imported block with a new hole">
<p>Interactive preview available in HexDocs.</p>
</div>

The file is read each time the recipe is evaluated, and a relative path starts at
the directory you evaluate it from. Save a new version of the file and evaluate again
to use it. A recipe that places the import several times reads it for each one. For a
large file, evaluate the import once and place `Smith.from_result(result)` instead.

- **Units.** Sizes are converted to millimeters from the unit in the file. A part drawn
  1 inch wide is 25.4 mm wide in Smith. If a part is the wrong size, the file declares
  the wrong unit. Check a known dimension with `Smith.Measure.extent/2`.
- **Assemblies.** A file with several solids or an assembly arrives as one combined
  shape, with every instance in place. Product names, the assembly tree, colors and
  materials are dropped. See [below](#take-an-imported-assembly-apart) for its parts.
- **Failures.** A missing, truncated or non-STEP file gives a `Smith.Error` with
  `operation: :from_step` and `reason: :io_error`. A file that can be read but holds no
  valid geometry gives `:invalid_shape`.
- **Untrusted files.** The file is parsed inside the Erlang VM, and one that crashes the
  parser takes the VM down with it. Read files you don't trust in a separate OS process.

STL, 3MF and OBJ files hold triangles rather than CAD surfaces and cannot be imported.

### Take an imported assembly apart

One shape is enough when the assembly is a fixed object, such as a motor that you
make room for. To name its parts, move them or change one of them, split the evaluated
import with `Smith.solids/1`:

```elixir
{:ok, kit} =
  Smith.compound([Smith.box(20, 10, 4), Smith.box(2, 2, 12, at: {30, 4, 0})])
  |> Smith.evaluate()

{:ok, _} = Smith.export(kit, "kit.step")

{:ok, imported_kit} = Smith.from_step("kit.step") |> Smith.evaluate()
{:ok, [plate, pin]} = Smith.solids(imported_kit)

drilled_plate =
  Smith.from_result(plate) |> Smith.hole(on: :top, diameter: 2.4, through: :all)

parts =
  Smith.Assembly.new(:kit)
  |> Smith.Assembly.part(:plate, drilled_plate)
  |> Smith.Assembly.part(:pin, Smith.from_result(pin))
```

<div class="smith-doc-preview" data-preview="exporting-import-parts" data-model="parts" data-label="Imported kit with named parts">
<p>Interactive preview available in HexDocs.</p>
</div>

The solids have no names and their order can change with the file, so check a size or
position before you rely on it.

> #### Overlapping parts {: .warning}
>
> Parts of a vendor assembly often overlap a little, as in a press fit or a screw in
> its thread. Cutting, fusing or drilling the combined shape then returns
> `:overlapping_solids`. Split it first, and cut each solid or fuse them one by one.

## Two-dimensional views

Use `Smith.Drawing.new/2` followed by `Smith.Drawing.write/3` for SVG or DXF.
These drawing files have separate visible/hidden layers and millimeter coordinates.
They are sampled views, not printable solid bundles. See [drawings](drawings.md).
