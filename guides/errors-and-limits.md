# Errors, contracts, and limits

Smith separates recipe construction from native evaluation. Construction is intended for typed Elixir values and records requested geometry without making native calls. Geometric and option validation runs when the recipe is evaluated.

## Handle evaluation results

```elixir
case Smith.box(20, 10, 4)
     |> Smith.fillet(edges: {:parallel, :z}, radius: 100)
     |> Smith.evaluate() do
  {:ok, result} -> IO.inspect(result.revision)
  {:error, reason} -> IO.puts(Smith.Error.message(reason))
end
```

`Smith.Error` contains `step` (one-based construction index), `operation`, `reason`, `option`, and optional `part`. Nested tool failures retain their nested error. Assembly option/name errors use `operation: :assembly` and may have no step. Joint definition and connection failures use `:joint` or `:connect`, with the affected name/path in `part`. A failed `Smith.Assembly.attach/3` uses `:attach` with the attached member. Invalid top-level recipe terms return `:invalid_recipe`; an empty model returns `:empty_model`.

### Wrong options

Every function that reads options checks them before it touches geometry. A bad
one returns the same shape everywhere, with `option` saying which and why:

```elixir
{:error, error} = Smith.Measure.thickness_at(Smith.box(4, 4, 4), pont: {0, 2, 2})

error.reason    # :invalid_options
error.operation # :thickness_at
error.option    # {:unknown, :pont}
Smith.Error.message(error)
# "thickness_at: unknown option :pont"
```

| `option` | Meaning |
| --- | --- |
| `{:missing, key}` | A required option was not given. |
| `{:unknown, key}` | The function has no such option, or not for this kind of request. |
| `{:duplicate, key}` | The option appears more than once. |
| `{:invalid, key}` | The value has the wrong type or range. |
| `{:conflict, key}` | The option cannot be combined with another one given. |
| `nil` | The options are not a keyword list, or no single option is at fault. |

Only the first problem is reported, in the order repeated, unknown, missing,
invalid. A recipe step also carries its `step`, and an assembly option its
`part`. A check inside `Smith.Inspection.run/2` stays in the report instead: the
entry has `reason: :invalid_options` and the same `option`.

Common reasons include `:invalid_options`, `:selection_count_mismatch`, `:ambiguous_top_face`, `:hole_misses_body`, `:invalid_plane`, `:non_coplanar_sketches`, `:empty_sketch`, `:disconnected_sketch`, `:loft_profile_has_holes`, `:sweep_profile_has_holes`, `:misaligned_profile`, `:overlapping_solids`, `:empty_selection`, `:disconnected_path`, `:closed_path`, `:invalid_thickness`, and native `:operation_failed`, `:invalid_shape` or `:clean_failed`. These categories locate the failed feature; they are not exhaustive explanations of every OCCT algorithm failure.

A `with` expression returns the first unmatched error; it does not itself halt
a script. Pattern-match the result when a failed model should stop execution.
For recoverable failures, handle both `%Smith.Error{}` and bare reasons as
in the example above. Use explicit planes for fixed hole coordinates and
`count:` when a finishing operation expects a specific edge count.

Incorrect argument types passed to recipe constructors or low-level `Smith.Mesh` utilities can raise ordinary Elixir exceptions. User callback exceptions propagate. The error contract does not turn arbitrary programming errors or malformed hand-built structs into valid recipes. `Smith.evaluate/1` and verified export entrypoints accept their documented values and return tagged failures for modeled errors.

## Revisions and geometry

Shapes are immutable native resources. Retain the resource while using it; never persist its opaque handle through Erlang term serialization. Persist BREP or STEP, and retain the Elixir recipe for editing.

A BREP revision identifies that serialized geometry. It is not a semantic design hash and is not guaranteed stable across OCCT versions, compilers, or platforms. Query fresh edges after a modeling operation; edge order and topology names are not persistent selection identities.

## Native execution

OCEx performs CPU-bound work on dirty schedulers, with a mutex serializing native operations. Other ordinary BEAM processes remain schedulable, but submitting more geometry tasks does not create parallel kernel throughput. Evaluation is synchronous. Timing out or killing the caller cannot interrupt an already running native operation.

C++ exceptions are caught and translated. A native memory fault can still terminate the VM. Run experimental or untrusted modeling workloads in a separate OS process when isolation is required. That includes STEP files from sources you don't trust: `Smith.from_step/1` parses them inside the VM. Geometry operations in the NIF do not support hot upgrade or hard cancellation.

The optional [studio renderer](inspection.html#studio-previews) uses a separate
CPU process. The native rendering job stops on timeout or caller exit. This
does not cancel geometry evaluation or tessellation already running in the NIF.

## Inspection and drawing failures

`{:ok, report}` means an inspection report was produced. Check `report.status`:
`:passed` meets the stated requirements, `:failed` does not, and `:error` means a
check could not run. An empty section does not prove that the source has no
material; verify the section plane and expected face count.

Measurements require an unambiguous feature selection. Drawings reject
measurements from another revision and dimensions distorted by projection.
`Smith.Kino.render/2` raises on preview failure; match evaluation results before
rendering when the notebook needs to recover from an error.

## Supported modeling scope

- Extrusion supports signed or symmetric depth, tapered straight/circular walls,
  and a stop at an infinite plane. Symmetric distance applies to each side;
  up-to-plane extrusion does not search a target body's faces. See [extrusion](extrusion.md).
- Projection transfers boundary curves onto surfaces and retains multiple hits.
  Parallel projection is bidirectional; `face/1` fills only one closed planar
  wire. It does not infer holes or choose a hit. See [projection](projection.md).

- Sketches have one connected region; cutouts may create multiple inner loops. Sketch union/intersection, constraint solving, and face-attached planes are not implemented. Solid Boolean union and intersection are available through `Smith.fuse/2` and `Smith.common/2`.
- Sketch fillets round inside and outside corners of a simple polygon before cuts. Each edge must retain a straight segment. New cut corners stay sharp.
- Revolve uses positive angles through 360 degrees; reverse its axis to reverse the sweep.
- Loft defaults to ruled; `ruled: false` enables smooth interpolation. Both require one closed boundary per section. There are no guide rails, seam controls, or hole-bearing sections.
- Holes support through-all or flat-bottomed blind depth, with counterbore and countersink entries. They do not model threads or drill-point tips. See [mechanical parts](mechanical-parts.md).
- Assemblies support reusable nested trees with explicit placements and path-based lookup. Named frames support rigid, revolute, linear, cylindrical, and ball connections with explicit motion limits. Closed linkages, collision solving, material assignments, and named STEP product trees are not supported. JSON export retains the assembly tree.
- [Travel inspection](inspection.html#inspect-motion) checks a specified rigid path. It does not find an insertion path, predict snap-fit deformation or model friction. A sampled pass says nothing about unchecked positions. Adaptive checks can remain inconclusive, especially when surfaces slide in contact.
- [Coordinated motion](motion.md) checks a declared sequence of joint movements, in proportion within each phase. It does not plan the sequence, close linkages, drive one joint from another or simulate forces.
- Sweeps require an open path and a single-boundary planar profile placed perpendicular to its starting tangent. There is no automatic profile placement, multisection sweep, or guide spine. Sharp corners and self-intersections may fail.
- Shelling requires a single solid and at least one selected face opening. Signed thickness builds inward or outward. Sealed cavities are not supported by shelling.
- `Smith.from_step/1` reads geometry only. An assembly arrives as one combined shape, without product names, the assembly tree, colors or materials. Split it with `Smith.solids/1`. STL, 3MF and OBJ files cannot be imported. See [importing](exporting.md#import-a-step-file).
- The solids inside one shape must not overlap when it is cut, fused, intersected, split, sectioned, drilled or pocketed, or used as a tool. A `Smith.compound/1` or an imported assembly with overlapping solids returns `:overlapping_solids`. Fuse the solids first, or cut each one. Solids overlap if OCCT finds a solid that both contain; contact within its tolerance of about 1.0e-7 mm does not count. Solids that touch are fine. A cut keeps them separate, and a fuse removes the walls between them. If the shape also holds loose faces or edges, solids that touch return `:wrong_shape_type`. The reference of a `Smith.pocket/3` may overlap itself, because its parts are united on the way out.
- Only solids are compared. A compound of overlapping faces or edges can still give a wrong result without an error. Unite faces with `Smith.fuse/2` first.
- Mirror reflects about an explicit plane. Split keeps either or both solid sides of a plane; section returns filled planar faces, including holes. Neither operation performs projection.
- Draft supports planar, cylindrical, and conical selected faces; tangent-connected faces may also change. Collapsing faces and topology transitions are not generally supported.
- Offset follows surface normals in 3D, not a sketch outline within its plane. Thickening accepts faces and open shells. Compound members are processed independently, without fusion. Self-intersection repair is not enabled, and validity checks do not prove every self-intersection absent. See [forming and cutting](forming.md).
- Orthographic drawings retain native visible/hidden curves. SVG/DXF export samples them into polylines in millimeters; it does not import drawings, join cutting contours, or generate toolpaths. Measured SVG dimensions are supported; annotated DXF is not. See [drawings](drawings.md).
- OCEx provides a curated native API rather than a class-by-class OCCT binding.

These limits describe the supported public contract. Internal modules and functions marked with hidden documentation may change without compatibility guarantees.
