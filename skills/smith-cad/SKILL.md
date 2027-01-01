---
name: smith-cad
description: Build, inspect, dimension, and validate CAD models with the Smith Elixir library and native OCEx geometry. Use for Smith scripts, assemblies, or Livebook modeling; supports numerical inspection without vision.
---

# Smith CAD

Use the project's installed Smith version. For 0.2, read the [inspection guide](https://hexdocs.pm/smith/inspection.md)
and [API index](https://hexdocs.pm/smith/llms.txt) when selecting operations. In a
checkout or dependency, the same guide is `guides/inspection.md`.

Keep modeling in ordinary Elixir functions and immutable recipes. A standalone
`.exs` is enough; use Livebook when the user wants an interactive walkthrough.
Preserve existing notebook edits and its chosen dependency setup.

Build → evaluate → inspect → check → revise:

- Evaluate expensive stages once. `Smith.from_result/1` branches from a native
  snapshot without rebuilding its source; rerun upstream stages after edits.
- Start from a vendor's STEP file with `Smith.from_step/1`. An assembly arrives as one
  shape without names. Sizes are converted to mm, so measure a known dimension first.
  Split an assembly with `Smith.solids/1` before you cut or fuse it. Overlapping solids
  in one shape return `:overlapping_solids`; fuse them or cut each one.
- When a call fails, read `Smith.Error.message/1`. For `:invalid_options` the
  error's `option` says which option is missing, unknown or wrong.
- Name relevant snapshots in `Smith.Inspection.run/2`. Inspect topology through
  `Smith.Inspection.topology/3` with bounded pages and geometric selectors.
- Measure actual geometry with `Smith.Measure`. Circle-center anchors expose
  feature spacing; extents expose overall dimensions. Ambiguous selections are
  errors. Face and edge indices apply only to their recorded revision.
- Express requirements as bounds, topology counts, containment, clearance or measurement checks.
  For sampled geometric limits use `:wall_thickness`, `:feature_width` or
  `:overhang`. State the build direction and contact plane for an overhang check.
  Examine the worst location, sampling resolution and any excluded spans.
  Read `report.status`: `{:ok, report}` alone does not mean checks passed. Keep
  failed requirements separate from kernel errors and unresolved design data.
- For a slide, turn or joint, use `Smith.Inspection.travel/2`. Inspect each
  obstacle and the coverage: a sampled pass does not establish clearance
  between poses. `resolution:` is in mm, also for a turn. Replay an event by name
  with `travel_pose/2` or `sequence_pose/2` before you explain a failure.
  Use a `:first_contact` requirement for an intentional stop.
- Pass a `Smith.Part` to `Smith.Assembly.part/4` for a part printed in several
  materials. Separate members would print and move apart. Fetch it to read its `regions`.
- Connect moving parts with `Smith.Assembly.attach/3`. Draw both parts in their closed
  position and give one `at:` plane, whose normal is the axis. Add `by:` only if the part
  is drawn somewhere else.
- To look at another position of a mechanism, call `Smith.Assembly.pose(result, door: 30)`
  on the evaluated assembly. Do not rebuild the recipe for each pose. A pose is not a
  collision check.
- When several joints move, declare the order of use with `Smith.Motion` and check
  it with `Smith.Inspection.sequence/3`. Targets are absolute coordinates, and
  coordinates in one `move/3` travel together. All moving pairs are checked, so
  declare `contact:` or `engage:` only for parts that are meant to touch, and
  `ignore:` only for parts that flex. Report the coverage and every ignored pair with
  its phases from `unchecked`. For
  `:inconclusive_travel`, reduce `resolution:` before changing the design. Do not
  reorder phases for a pass unless the product can be used that way. Pass the report
  to `Smith.Review.export/2` as `sequence:` so a person can play it.
- When a design has requirements to keep, write them as ExUnit tests with
  `use Smith.Case` before editing the model. Run `mix test` after every change.
  Do not add `async: true`: native calls run one at a time, so it causes timeouts
  without saving time.
  `Requirement failed` calls for a design change. `Requirement not established`
  means the check could not decide: fix the check first. Read `report.json` for
  the pose and witness points. Never relax a requirement to get a pass; report
  one that looks wrong.
- `assert_first_contact/2` only locates a stop. Use `assert_blocked/2` to show
  that rigid material is in the way. Neither covers flex or strength.
- For a fit that must survive part variation, use `Smith.Tolerance.analyze/3` or
  `assert_tolerance/3`. Take tolerances from the user, a drawing or measured
  `*_variation` settings in the print profile. If they are `nil`, ask; never
  fill in a typical value. Make each independent cause one input, so a shared
  printer error appears once. Use `assume: :worst_at_limits` only when each
  input pushes the result one way, otherwise `assume: :nothing` and report the
  result as sampled. Treat `estimated_shift` as a hint: apply it and analyze again.
- Use `Smith.Inspection.write/3` for JSON and revision-linked PNG observations.
  Text-only agents should read the JSON. Vision-capable agents can also inspect
  the referenced images. Never claim to have inspected an image you did not read.
- Use sections and `Smith.Inspection.compare/2` to investigate internal geometry
  and added/removed material. Compare shapes when equal volume is insufficient.
- For drawings, use `Smith.Drawing.dimension/3` with a `Smith.Measure` from the
  same source revision. Do not label a feature with its input parameter and call
  that a measured dimension. Dimensions are annotations, not driving constraints.
- Finish printable deliverables with `Smith.export/3` and its mesh/STEP checks.
  Follow the project's viewer/reload conventions when they exist.

Coordinates are millimeters; modeling angles are degrees. Report tolerances in
the check's units: containment can use mm, mm², or mm³. Clearance has separate
linear and interference-volume tolerances. Numerical precision, manufacturing
allowances, print compensation, and uncertain drawing dimensions are distinct.

Keep assumptions visible. A valid solid is not proof of intended shape or real
hardware fit. Do not weaken a failing check merely to make a report pass. An empty
or failed section is not evidence of absence of material. Native geometry and
inspection errors remain actionable evidence for the next edit.
