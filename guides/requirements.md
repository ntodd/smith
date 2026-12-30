# Executable requirements

A design has requirements that a drawing cannot check: the lid must slide, the
catch must hold it, the pin must clear its socket. `Smith.Case` turns them into
ExUnit tests. Change a dimension, run `mix test`, and see which requirement broke,
where, and by how much.

`Smith.Case` runs the same checks as [`Smith.Inspection`](inspection.md). Use the
inspection API directly to explore a model or produce a report. Use `Smith.Case`
to state what must stay true.

## Write a requirement

This pin needs at least 0.2 mm of clearance around it.

```elixir
ExUnit.start(autorun: false)

defmodule Pivot do
  def pin(radius \\ 3), do: Smith.cylinder(radius, 14, at: {0, 0, -2})

  def socket(bore \\ 3.25),
    do: Smith.box(16, 16, 10, at: {-8, -8, 0}) |> Smith.cut(Smith.cylinder(bore, 12, at: {0, 0, -1}))
end

defmodule PivotTest do
  use Smith.Case

  test "the pin turns freely" do
    assert_clearance %{pin: Pivot.pin(), socket: Pivot.socket()}, :pin, :socket, minimum: 0.2
  end
end

%{failures: 0, total: 1} = ExUnit.run()
pivot = Enum.map([Pivot.pin(), Pivot.socket()], &Smith.Case.evaluate!/1)
```

<div class="smith-doc-preview" data-preview="requirement-pivot" data-model="pivot" data-label="Pin in its socket">
<p>Interactive preview available in HexDocs.</p>
</div>

In a Mix project, leave out `ExUnit.start/1` and `ExUnit.run/0`, save the test under
`test/` and run `mix test`. Smith does not start ExUnit or depend on it at runtime.

Leave `async: true` off these modules. Native geometry calls run one at a time, so
concurrent tests finish no sooner, and the time each one spends waiting for the others
counts toward its own 60 second ExUnit timeout. If one check needs longer than that by
itself, raise the limit for that test with `@tag timeout: 300_000`.

## Read a failure

With a 3.1 mm bore radius the test fails with the measurement, the shortfall and
the two nearest points.

```text
1) test the pin turns freely (PivotTest)
   Requirement failed: clearance of pin and socket

     measured   0.1 mm
     required   at least 0.2 mm
     short by   0.1 mm
     between    (3, 0, 10) and (3.1, 0, 10)

   Report: tmp/PivotTest/test-the-pin-turns-freely-6d2f1c0b/1-clearance-of-pin-and-socket/report.json
   Review: tmp/PivotTest/test-the-pin-turns-freely-6d2f1c0b/1-clearance-of-pin-and-socket/review.html
```

Open `review.html` in a browser. It works offline and holds the evaluated geometry,
the measurements and a scene for each failure where the geometry allows it. For a joint,
the scene restores the pose where the requirement first broke. If part of the evidence
cannot be drawn, the message says so. `report.json` always has all of it, for scripts and
coding agents, with coordinates in mm.

ExUnit empties a test's directory each time it runs the test, and a passing assertion
writes nothing. A renamed or excluded test leaves its old files behind, so open the paths
from the current output. In CI, start from a clean checkout and upload
`tmp/**/review.html` as an artifact.

### Failed is not the same as not established

| Headline | Meaning | What to do |
| --- | --- | --- |
| `Requirement failed` | A measurement violates the requirement. | Change the design, or the requirement if it was wrong. |
| `Requirement not established` | The check could not decide. An interval stayed unresolved, a name was unknown or a model failed to build. | Fix the check. The design may be fine. |

Both fail the test. An undecided check is not a pass, and loosening a tolerance to
make it go away hides the question.

## Choose an assertion

| Requirement | Assertion |
| --- | --- |
| Two parts keep a gap | `Smith.Case.assert_clearance/4` |
| A foot, label or screw stays inside another shape | `Smith.Case.assert_contained/4` |
| A part slides or turns without coming too close | `Smith.Case.assert_travel/2` |
| Several joints work in order, or together | `Smith.Case.assert_sequence/3`; see [coordinated motion](motion.md) |
| A part reaches its stop at the right place | `Smith.Case.assert_first_contact/2` |
| A latch, wall or lip holds a part in | `Smith.Case.assert_blocked/2` |
| A part suits the printer profile | `Smith.Case.assert_printability/2` |
| A fit holds when every part is slightly off | `Smith.Case.assert_tolerance/3`; see [tolerances](tolerances.md) |
| Bounds, topology, measured dimensions, or several checks at once | `Smith.Case.assert_inspection/2` |

Pass a map of named models, or one assembly and its member paths. Evaluate a shared
design once in `setup_all` with `Smith.Case.evaluate!/1`.

Each assertion returns its report. Assert on coverage when it matters:

```elixir
alias Smith.{Assembly, Plane}
import Smith.Case

drawer =
  Assembly.new(:drawer)
  |> Assembly.part(:case, Smith.box(60, 40, 20) |> Smith.cut(Smith.box(60, 34, 14, at: {3, 3, 3})))
  |> Assembly.part(:tray, Smith.box(56, 33.4, 13.4, at: {3.4, 3.3, 3.3}))
  |> Assembly.part(:lip, Smith.box(2, 20, 4, at: {60.3, 10, 1}))
  |> Assembly.joint(:rail, on: :case, at: Plane.yz())
  |> Assembly.joint(:slide, on: :tray, at: Plane.yz())
  |> Assembly.connect(:slide, to: :rail, kind: :linear, limits: [offset: {0, 60}])
  |> evaluate!()

travel = assert_travel drawer,
  joint: :slide, offset: {0, 60}, against: [:case], minimum: 0.25, resolution: 0.1
:continuous = travel.analysis.coverage
```

<div class="smith-doc-preview" data-preview="requirement-drawer" data-model="drawer" data-label="Drawer with a retaining lip">
<p>Interactive preview available in HexDocs.</p>
</div>

`:continuous` means the entire path was bounded clear. With `method: :sampled` a pass
covers only the sampled poses. See [what the coverage means](inspection.md#what-the-coverage-means).

## Check that something holds

Two assertions describe a stop, and they claim different things.

```elixir
stop = assert_first_contact drawer,
  joint: :slide, offset: {0, 5}, against: :lip, expected: 0.9, tolerance: 0.05, resolution: 0.02
true = abs(stop.measured - 0.9) <= 0.05

assert_blocked drawer, joint: :slide, offset: {0, 1.5}, against: :lip
```

`assert_first_contact/2` locates the touch, measured from the start of the path. A part
that only grazes its stop passes too. `assert_blocked/2` needs material in the way: some
pose past the start must overlap the obstacle, so a rigid part cannot get by. The path
you give it is the allowed play. This tray can move no more than 1.5 mm. It returns the
travel evidence with `kind: :blocked` and its own `status`, because a collision is the
right answer to this question and the wrong one to `assert_travel/2`.

Both treat the parts as rigid, in the position you modeled, and check one path. They cannot
tell you whether a clip flexes open, whether a catch is strong enough or stays raised, or
whether the part escapes in another direction. Add an `assert_blocked/2` for each direction that matters.

## A complete example

[`examples/sliding_box.exs`](https://github.com/ntodd/smith/blob/main/examples/sliding_box.exs)
is a printable box with a sliding lid, a push-down catch on a foam strip and a lift-out tray.
[`sliding_box_test.exs`](https://github.com/ntodd/smith/blob/main/examples/sliding_box_test.exs)
states how it has to work: the design gaps, a clear sequence of pressing the catch, sliding
the lid out and lifting the tray, at most 0.5 mm of lid play while the catch is up, a lid gap and catch height that survive print
variation, and walls that suit the nozzle.

Try breaking it. A `catch_height` of 11.9 mm leaves the catch below the lid. Every
clearance still passes, because nothing touches, but the retention test fails.
That is the usual shape of a mechanical regression: each part looks right on its own.

`mix run examples/requirements.exs` exports the parts, a short fit coupon to print
first, and a review of the working box.

## Work with a coding agent

Write the requirements before asking for a change. The agent can then run a tight
loop without guessing at intent or needing vision:

1. Run `mix test`. Read the headline and values of each failure.
2. For `not established`, correct the check first.
3. For `failed`, read `report.json` for the pose, witness points and coverage.
4. Change the model, not the requirement. Report any requirement that looks wrong.
5. Run the whole suite again. A fix for one gap often costs another.

A green suite covers the requirements you wrote and nothing else. Print the parts,
and turn what you learn into another test.
