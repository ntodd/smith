# Tool pockets and clearance envelopes

A Boolean cut makes room for a tool at rest. A pocket also makes room for
the tool to leave. Start with the tools **already seated** in world
coordinates. Smith doesn't choose their positions or drop them onto a floor.

The [organizer notebook](../examples/organizer.livemd) walks through this
example in Livebook. Use a Smith release with `Smith.pocket/3` and
`Smith.Inspection.pocket/3`; Smith 0.5.0 on Hex predates these APIs.

## Why a seated cut can trap a tool

A hand stamp has a 28 × 18 mm foot under a 12 × 10 mm grip. Its foot sits
below the top of a 14 mm block. The round punch next to it stands upright.
Subtracting both tools leaves an opening the size of the stamp's grip.
Even a small offset around that grip won't let the foot through.

```elixir
alias Smith.Inspection

stock = Smith.box(66, 34, 14)
foot = Smith.box(28, 18, 4, at: {8, 8, 4})
grip = Smith.box(12, 10, 14, at: {16, 12, 8})
stamp = Smith.fuse(foot, grip)
punch = Smith.cylinder(6, 20, at: {52, 17, 5})
tools = %{stamp: stamp, punch: punch}
trapped = Smith.cut(stock, [stamp, punch])
```

<div class="smith-doc-preview" data-preview="pockets-seated" data-model="trapped" data-label="A seated cut leaves a ledge above the wide foot">
<p>Interactive preview available in HexDocs.</p>
</div>

## Reserve a straight path

`Smith.clearance_envelope/2` returns a model of the space occupied over a
continuous translation. Supply a nonzero `direction:` and a `distance:` greater than 1.0e-7 in mm. Smith normalizes the direction. The envelope includes the
seated shape, the final shape and every position between them.

```elixir
up = {0, 0, 1}
allowance = %{stamp: 1.0, punch: 0.75}
envelope = Smith.clearance_envelope(tools, direction: up, distance: 14, clearance: allowance)
```

<div class="smith-doc-preview" data-preview="pockets-envelope" data-model="envelope" data-label="The wider foot sweeps a way out without flattening the punch seat">
<p>Interactive preview available in HexDocs.</p>
</div>

Use a model, an evaluated `Smith.Result`, or a nonempty map of named
references. `clearance:` is a nonnegative distance **per side**, including
beneath the tool. It defaults to zero. Positive allowances must exceed 1.0e-7 mm. A number applies to every reference;
a map must match the names exactly. Atoms and strings normalize to the same
name. Each reference gets its own allowance before the envelopes are united.
The 6 mm radius punch gets a 6.75 mm radius opening, not a 6.375 mm one.

Use `Smith.cut(stock, envelope)` when you control the travel distance or
want to reuse a cutter. An envelope has no stock boundary: it's normal for
it to extend far above the block. Subtracting a handful of translated tools
can leave material between poses. Cutting a projected outline down to the
lowest point can remove too much material under higher features.

## Let the stock determine the exit

`Smith.pocket/3` derives the sweep distance from the opening. Pass the
original references, not the envelope. Keep the 4 mm strip between the
pockets intact and require a minimum floor and outside wall.

```elixir
web = Smith.box(4, 28, 12, at: {39, 3, 1})
options = [opening: :top, direction: up, clearance: allowance,
  minimum_floor: 2.5, minimum_wall: 6, protected: %{web: web}]
{:ok, tray} = stock |> Smith.pocket(tools, options) |> Smith.evaluate()
```

<div class="smith-doc-preview" data-preview="pockets-tray" data-model="tray" data-label="Cut organizer with a full-width stamp opening and a round punch seat">
<p>Interactive preview available in HexDocs.</p>
</div>

- `opening: :top` uses the highest +Z plane. For a side exit, supply a
  `Smith.Plane` on a supporting face with its normal pointing out.
- The pull defaults to the opening normal. For an oblique pull, supply an
  outward `direction:`. `removal_direction:` is another spelling; don't
  pass both.
- `draft:` widens the cavity toward the exit. It's an angle in degrees,
  from zero up to but not including 90, not an extra clearance in mm.
- `minimum_floor:` and `minimum_wall:` constrain the shortest distances from
  **removed material** to the original stock faces. Back-facing planes count as floor.
  Other non-opening planes and cylinders parallel to the opening normal count
  as walls. Other curved faces conservatively limit both measurements. A
  breakthrough has zero distance. These aren't general wall-thickness checks
  on the finished part.
- A web between two cuts made together isn't an original face. Mark material
  that must remain with `protected:`. A named protected solid tests overlap
  with the removal, not whether the solid started inside the stock.

Both modeling operations are deferred. Match the result of `Smith.evaluate/1`
to catch a cut that misses the opening, removes nothing, consumes the block
or violates a protection requirement.

## Check the proposed cut

Call `Smith.Inspection.pocket/3` on the **uncut stock** with the same tools
and options. `{:ok, report}` means inspection ran. Require `:passed` before
using the result. The floor should be 4 − 1 = 3 mm and the narrowest outside
wall 8 − 1 = 7 mm. Compare the reported removal with the volume difference
from the separate `Smith.pocket/3` evaluation.

```elixir
requirements = [minimum: 0.4, tolerance: 1.0e-6, resolution: 0.25]
{:ok, report} = Inspection.pocket(stock, tools, options ++ requirements)
:passed = report.status
[] = report.violations
true = abs(report.minimum_floor - 3) < 1.0e-5
true = abs(report.minimum_wall - 7) < 1.0e-5
true = report.protected["web"] == 0
true = abs(report.minimum_clearance - 0.75) < 1.0e-5
{:ok, remaining} = OCEx.volume(tray.shape)
true = abs(66 * 34 * 14 - remaining - report.removed_volume_mm3) < 1.0e-3

{:ok, material} = Inspection.run(%{web: web, tray: tray}, checks: [
  {:contained, :web, :tray, tolerance: 1.0e-7}
])
:passed = material.status
removed = report.removed
```

<div class="smith-doc-preview" data-preview="pockets-removed" data-model="removed" data-label="Only the part of the envelope that removed stock">
<p>Interactive preview available in HexDocs.</p>
</div>

`report.envelope` is the complete cutter, `report.removed` the material
it took out and `report.result` the remaining stock. `report.protected`
reports removed volume in mm³ by name. A failed requirement gives `:failed`;
an inconclusive analysis isn't a pass either. Check `status`, `violations`
and the individual travel reports before relying on a result.

## Verify travel against the tray

`clearance:` builds the cavity. `minimum:` specifies the required gap during
travel. Here a 0.4 mm requirement leaves room below both allowances. The
adaptive check uses displacement to bound the gap between measured poses.
Ask for continuous coverage, not just an observed minimum above the target.

```elixir
true = report.distance >= 14 - 4
for {name, gap} <- allowance do
  travel = Map.fetch!(report.travel, Atom.to_string(name))
  :passed = travel.status
  :continuous = travel.analysis.coverage
  true = travel.compliant_travel == report.distance
  true = abs(travel.minimum_clearance.measured - gap) < 1.0e-5
  lower = travel.analysis.clearance_lower_bound
  true = is_number(lower) and lower + requirements[:tolerance] >= requirements[:minimum]
end

{:ok, pose} = Inspection.travel_pose(report.travel["stamp"], at: 4)
lift = [{pose.obstacle, {157, 168, 179}}, {pose.moving, {219, 113, 49}}, {punch, {54, 123, 170}}]
```

<div class="smith-doc-preview" data-preview="pockets-lift" data-model="lift" data-label="After a 4 mm lift the foot occupies space that the seated cut left solid">
<p>Interactive preview available in HexDocs.</p>
</div>

The smallest observed gap is an upper estimate of the true minimum.
`analysis.clearance_lower_bound` gives the other side of the bound for a
completed adaptive check. A sampled pass covers only its grid. See
[travel inspection](inspection.md#inspect-motion) for resolution,
evaluation budgets and unresolved intervals. If you add features later,
run `Smith.Inspection.travel/2` against the edited tray. Check other obstacles
separately. A straight lift doesn't test rotation, grip access or deformation.

## What changes for a horizontal screwdriver?

Lay the round parts along X before cutting. At X = 20 the grip has a 4 mm
radius and 0.5 mm clearance per side, so the open slot is 9 mm wide. At
X = 42 the narrower shaft has a 1.5 mm radius and 0.25 mm clearance, so
its slot is 3.5 mm wide. Each round section keeps a curved seat.

```elixir
round = fn x, radius, length ->
  Smith.cylinder(radius, length)
  |> Smith.rotate({0, 1, 0}, 90)
  |> Smith.translate({x, 11, 9})
end

parts = %{cap: round.(6, 5, 4), grip: round.(10, 4, 20), shaft: round.(30, 1.5, 28)}
insert = Smith.box(64, 22, 12)
{:ok, holder} = Smith.pocket(insert, parts,
  opening: :top,
  removal_direction: {0, 0, 1},
  clearance: %{grip: 0.5, shaft: 0.25, cap: 0.75},
  minimum_floor: 3,
  minimum_wall: 5
) |> Smith.evaluate()
{:ok, blank} = Smith.evaluate(insert)
{:ok, removed_tool} = OCEx.cut(blank.shape, holder.shape)
for {x, radius} <- [{8, 5.75}, {20, 4.5}, {42, 1.75}] do
  {:ok, section} = OCEx.section(removed_tool, {x, 0, 0}, {1, 0, 0})
  {:ok, {{_, left, bottom}, {_, right, _}}} = OCEx.bounds(section)
  true = abs(right - left - 2 * radius) < 1.0e-5
  true = abs(bottom - (9 - radius)) < 1.0e-5
end
```

<div class="smith-doc-preview" data-preview="pockets-handle" data-model="holder" data-label="Round cap, grip and shaft with three different clearances">
<p>Interactive preview available in HexDocs.</p>
</div>

The names describe solids you supply, not faces inferred from a single
fused tool. All three follow the same pull. OCEx 0.5.0 handles planar
solids, pull-parallel cylindrical walls and individual right cylinders
pulled sideways. Other supported curved surfaces such as spheres and cones
need OCEx with `swept_volume/2`. If the kernel cannot construct the swept
shape, draft or offset, evaluation returns a tagged error. Smith never
substitutes a collection of sampled poses.
