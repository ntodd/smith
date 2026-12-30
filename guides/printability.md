# Inspect a print before slicing

A raised letter, the wall beneath it and a bridge across an opening have different failure modes. Give each its own check. From a Smith checkout, run `mix run examples/printability.exs` and open `output/Printability.html` to inspect a bracket, its thin roof and a proposed removable rib.

## Establish the process

```elixir
alias Smith.{Calibration, Inspection, Measure, Print, PrintProfile, Support}

profile = PrintProfile.new("Bench PLA",
  material: :pla, nozzle_diameter: 0.4, extrusion_width: 0.42, layer_height: 0.2,
  minimum_wall: 0.84, minimum_feature: 0.42, minimum_floor: 0.8,
  maximum_bridge: 16, bridge_anchor: 0.84, maximum_overhang: 45,
  sliding_clearance: 0.25, press_fit_clearance: -0.1, contact_gap: 0.2)
```

Lengths are in mm; overhang angles increase from vertical towards horizontal. `PrintProfile.preset/1` offers `:pla`, `:petg` and `:abs` starting points. Change a material or setting with `PrintProfile.override/2`. The new revision identifies the whole setup; changing the material field alone does not replace the other limits.

Fit clearances and hole and shaft corrections are **per side**. For a 6 mm pin, model the mating bore radius as `3 + profile.sliding_clearance + profile.hole_compensation`, and the pin radius as `3 + profile.shaft_compensation`. Use `profile.press_fit_clearance` instead for interference. `xy_compensation` describes a general outline correction and `elephant_foot` a first-layer inset. Apply corrections deliberately in the model or slicer, never twice. Smith does not silently resize exports. Numerical comparison tolerances are not design clearances.

## Separate a detail from the wall

```elixir
base = Smith.box(36, 10, 2, at: {0, 0, 8})
  |> Smith.fuse(Smith.box(4, 10, 8))
  |> Smith.fuse(Smith.box(4, 10, 8, at: {32, 0, 0}))
  |> Smith.clean()
mark = Smith.box(8, 0.5, 0.3, at: {14, 4, 10})
{:ok, part} = Smith.fuse(base, mark) |> Smith.evaluate()

{:ok, report} = Inspection.printability(part,
  profile: profile,
  features: %{mark: {:added, base, part.revision}},
  checks: [
    {:wall_thickness, except: [:mark]},
    {:feature_width, only: [:mark], minimum: 0.45},
    :floor_thickness, :bridges, :overhangs, :unsupported_islands
  ])
```

The first rule measures the substrate, not the 0.3 mm relief. The second checks the 0.5 mm stroke in the print plane. The exception retains the feature's own measurements in `check.scope.features`. It does not erase failures in the base. A rule's explicit limit takes precedence over the profile. Without `checks:`, the three material and three layer checks run on the entire model.

Use `{:added, before, after_stage, part.revision}` to isolate a retained addition between two intermediate stages. Removed material, overlapping assignments, ambiguous faces and stale revisions are errors. For a flush inlay, use `{:region, name}` on a `Smith.Part`. To target a surface, use `{:face, selector}` matching one face. A face exception cannot exempt the material between two faces. `{:solid, reference}` and `{:bounds, {low, high}}` select existing probes without creating walls along a clipping box. A volume exception keeps spans crossing its boundary. Wrap a definition in `{:at_revision, part.revision, definition}` to pin it. Rebuild bindings after edits.

For multiple named models use `Smith.Inspection.run/2`, `features: %{bracket: %{mark: definition}}` and checks like `{:feature_width, :bracket, only: [:mark], normal: {0, 0, 1}}`. Its original `:overhang` check is an angle test, not the bridge-aware `:overhangs` check.

## Measure a particular location

```elixir
{:ok, probe} = Measure.thickness_at(part, point: {10, 3, 8}, direction: {0, 0, 1})
{:ok, local} = Inspection.thickness(part,
  within: {{8, 2, 8.5}, {12, 6, 9.5}}, direction: {0, 0, 1},
  minimum: 2.2, resolution: 0.25)
```

The probe returns both endpoints of the 2 mm roof. The smaller window locates the search; it does not truncate the measured material. Omit the direction for a surface-normal measurement. Use `mode: :section, normal: {0, 0, 1}` for directions in horizontal sections. At corners or ambiguous boundaries, choose a direction explicitly or move to a smooth patch. A directional probe follows one connected material interval, not the distance across a void. To include the local scan in a report add `{:thickness, opts}` to `checks:`.

`resolution:` controls grid spacing. A sampled minimum is not a lower bound on the true minimum. Small details can fall between samples. A missed patch, an exhausted budget or a kernel error can produce `status: :error` even with useful completed measurements. Inspect `errors`, `sampling` and the endpoints, not just `measured`. The floor check samples along the build direction, including roofs and other short vertical intervals.

## Decide whether to bridge, turn or support

```elixir
{:ok, layers} = Inspection.bridges(part, profile: profile)
{:ok, choices} = Inspection.orientations(part, profile: profile,
  candidates: [:top, :front, :right], checks: [:bridges, :overhangs, :unsupported_islands])
```

A flat span must have continuous landing material at both ends, across the opening, in a single feasible direction. Smith checks contact at the underside and material half a layer below it. A gap is not a landing. The 28 mm span here exceeds 16 mm; the piers are not included. Look at `span_mm`, `anchor_lengths_mm`, `direction`, `layer` and the world-space `start` and `finish`. Restrict `directions:` to possible extrusion vectors in the print plane if the slicer cannot use the suggested direction.

- A qualified bridge is checked against the span limit, not failed again at 90°. A cantilever or partial landing still needs attention. Slopes are checked independently. An unsupported island starts without an attachment.
- `coverage: :complete` means the requested mesh checks completed, not that every extrusion will work. Sampling uses tessellation, section boundaries and a finite set of directions. Slicer path order, cooling, adhesion, sag and strength are not simulated. `{:ok, report}` means a report exists. Require `report.status == :passed` for the selected checks.
- Each orientation names the axis pointing away from the bed. Compare its report, projected areas, height and bed contact. Areas are summed across events, not support volume. All witnesses remain in model coordinates. Use the same `build_direction:` or `print_rotation:` and bed options for export. Inspection and `Smith.Print` default to bed alignment unless given `print_offset:`. Ordinary exports default to no alignment.

## Make sacrificial geometry separately

Reuse the evaluated `part` for inspection, support generation and review.
Re-evaluating a boolean recipe can change native topology ordering and hence
the geometry revision, even when its dimensions look identical.

```elixir
{:ok, ribs} = Support.generate(part, from: report, strategy: :ribs,
  removal_direction: {0, 1, 0})
print = Print.new(part, profile: profile) |> Print.support(ribs)
{:ok, exit} = Support.removal(print, support: 0, direction: {0, 1, 0})
{:ok, checked} = Inspection.printability(print, checks: [:bridges, :overhangs])
{:ok, files} = Smith.export(print, "output", name: "braced")
```

The planner uses the report's placement and current geometry. A rib needs enough room for a landing and full contact at its base. Tapered spans whose maximum lies between samples, nonrectangular slopes, narrow patches, blocked exits or partial foundations can prevent generation. For a different attachment, build a `Smith.Support` rib, post, web, membrane, tab or mouse ear directly. For example:

```elixir
rib = Support.rib(from: {18, 5, 0}, to: {18, 5, 8}, width_direction: {0, 1, 0},
  width: 10, thickness: 0.84, neck_width: 6, neck_height: 0.2)
```

A neck makes contact. A positive `contact_gap:` intentionally leaves air: reinspection still sees an unsupported span. Inspect the sliced toolpaths before printing. `Support.removal/2` sweeps the detached solid beyond all obstacles. Other supports remain present; try a different removal order by checking individual solids against the remaining ones. The overlap volume concerns the whole sweep, not one pose. A clear rigid exit says nothing about break force or tools.

STL contains the printable union. 3MF preserves named support and material regions. Export `part` separately for STEP. In an [offline review](reviews.md), attach `report` to `part`. For `checked`, use the supported `result` returned by `Print.prepare/1`; the revisions are different.

## Calibrate from physical samples

```elixir
ladder = Calibration.clearance_ladder(profile: profile, range: {0.1, 0.4, 0.05})
{:ok, gauges} = Smith.evaluate(ladder.model)
{:ok, _} = Smith.export(gauges, "output", name: "fits", formats: [:stl])
```

Print unscaled in the given orientation, without automatic rearrangement. Number samples from the left starting at 1. If the third sample is the smallest free-running fit, use `Calibration.apply_sample(profile, ladder, 3)` and generate the next coupon from that new profile. Calibrate hole and shaft radii before fits. `Smith.Calibration.coupon/2` also offers lettering, bridge spans, support gaps and first-layer insets. Repeat marginal tests with the production material and slicer settings.

A ladder finds the best average setting. To learn how much parts still differ from each other, print one feature several times and use `Smith.Calibration.spread/2`. [Tolerances and print variation](tolerances.md#measure-your-printer) shows how to check a design against the result.
