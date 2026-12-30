# Coordinated motion

A mechanism has an order: press the catch, slide the lid, lift the tray. Each step can
be fine on its own and still collide with what the step before it left in the way.
`Smith.Motion` declares the whole sequence, and `Smith.Inspection.sequence/3` checks
every moving part against every other part through all of it.

## Declare a sequence

This cabinet has a door in front of a drawer. The door has to be open first.

```elixir
alias Smith.{Assembly, Inspection, Motion, Plane}

cabinet =
  Assembly.new(:cabinet)
  |> Assembly.part(:case,
    Smith.box(40, 60, 24, at: {-40, 0, 0}) |> Smith.cut(Smith.box(38, 54, 18, at: {-38, 3, 3}))
  )
  |> Assembly.part(:drawer, Smith.box(36, 53, 17, at: {-36.5, 3.5, 3.5}))
  |> Assembly.part(:door, Smith.box(3, 60, 24, at: {0.5, 0, 0}))
  |> Assembly.joint(:rail, on: :case, at: Plane.yz())
  |> Assembly.joint(:hinge, on: :case, at: Plane.new(normal: {0, 0, -1}, origin: {0.5, 0, 0}))
  |> Assembly.joint(:slide, on: :drawer, at: Plane.yz())
  |> Assembly.joint(:door, on: :door, at: Plane.new(normal: {0, 0, -1}, origin: {0.5, 0, 0}))
  |> Assembly.connect(:slide, to: :rail, kind: :linear, limits: [offset: {-1.5, 30}])
  |> Assembly.connect(:door, to: :hinge, kind: :revolute, limits: [angle: {0, 110}])
  |> Smith.Case.evaluate!()

opening =
  Motion.new()
  |> Motion.move([door: 100], name: "Open the door")
  |> Motion.move([slide: 30], name: "Pull the drawer")

{:ok, report} =
  Inspection.sequence(cabinet, opening, minimum: 0.3, resolution: 0.25)

{:passed, :continuous} = {report.status, report.analysis.coverage}
```

Each `Smith.Motion.move/3` is a phase. It starts where the previous phase ended, and the
first one starts at the pose you evaluated. Targets are absolute joint coordinates, in mm
or degrees, and joints you leave out stay where they are.

You did not list any obstacles. Smith works out which parts move relative to each other in
each phase and checks all of those pairs. `report.unchecked` lists the pairs it left out,
with the reason and the phases.

## See what goes wrong

Coordinates in one move travel together. Opening the door and pulling the drawer at the
same time does not work, although each joint reaches the same final position:

```elixir
hasty = Motion.move(Motion.new(), [door: 100, slide: 30], name: "Both at once")

{:ok, collision} =
  Inspection.sequence(cabinet, hasty, minimum: 0.3, resolution: 0.25)

:failed = collision.status
["door", "drawer"] = collision.first_interference.models

{:ok, moment} = Inspection.sequence_pose(collision, phase: 1, progress: 0.15)
stuck = Enum.map(moment.models, &elem(&1, 1))
```

<div class="smith-doc-preview" data-preview="motion-collision" data-model="stuck" data-label="The drawer running into a half-open door">
<p>Interactive preview available in HexDocs.</p>
</div>

An event tells you where to look:

| Field | Meaning |
| --- | --- |
| `models` | The two parts |
| `phase`, `progress` | Which phase, and how far through it, from 0 to 1 |
| `pose` | Every coordinate at that moment, such as `%{"door" => 4.2, "slide" => 1.26}` |
| `measured`, `interference_mm3` | The gap, or the overlap volume |
| `point_a`, `point_b` | The nearest points in world coordinates |

`first_violation` is the first measured pose closer than `minimum:`, `first_interference`
the first overlap larger than `volume_tolerance:`, and `minimum_clearance` the smallest gap
that was measured. It is within `resolution:` of the true one unless `analysis.exhausted`
says that `max_evaluations:` ran out. Between measurements the parts cannot come
closer than `analysis.clearance_lower_bound`. Name an event in
`Smith.Inspection.sequence_pose/2`, as in `at: :first_interference`, to get the parts at
that moment. A [travel](inspection.md#inspect-motion) has the same events. For the whole
assembly at that moment, pass the event's `pose` to `Smith.Assembly.pose/2`:

```elixir
{:ok, jammed} = Assembly.pose(cabinet, collision.first_interference.pose)
```

Moves that overlap in time need one phase for each stretch. Here the drawer starts to move
once the door is out of its way:

```elixir
smooth =
  Motion.new()
  |> Motion.move([door: 88], name: "Swing the door aside")
  |> Motion.move([door: 100, slide: 10], name: "Start the drawer")
  |> Motion.move([slide: 30], name: "Pull it out")

{:ok, %{status: :passed}} =
  Inspection.sequence(cabinet, smooth, minimum: 0.3, resolution: 0.25)
```

A screw is the same idea: `move(%{"screw.angle" => 720, "screw.offset" => 2})` turns twice
while it advances 2 mm. Joints with several coordinates use the names from
[review poses](reviews.md): `.offset` and `.angle`, or `.x`, `.y` and `.z` for a ball joint.
Angles are not wrapped, so 360 is a full turn.

## Watch it

Pass a report to `Smith.Review.export/2` to get one offline HTML file with a Play button
and a timeline:

```elixir
{:ok, _} =
  Smith.Review.export(cabinet,
    path: "Cabinet.html",
    sequence: report,
    variants: [{"Both at once", {cabinet, sequence: collision}}]
  )
```

There is a button for each phase and each problem. Without problems there is one for the
closest approach, if any was measured. Playback pauses at every problem with the two parts highlighted. Press Play again
to continue past it. The panel repeats the status and coverage, and lists the pairs you ignored
with their phases.

The player shows what was checked. If you drag a joint off the declared path, the panel says
that this is not a pose of the sequence. Hardware references are part of the check, so they are
in the file too, unless you set `references: false`.

## Say which parts may touch

By default every pair must keep `minimum:`, and overlap always fails. Two parts in contact
have no gap to prove, so Smith reports them as undecided until you say what is meant. Close
the drawer 1.5 mm further and it touches the back of the case:

```elixir
shut = Motion.move(Motion.new(), slide: -1.5)
{:ok, undecided} = Inspection.sequence(cabinet, shut, resolution: 0.25)
{:error, :inconclusive_travel} = {undecided.status, undecided.reason}

shut = Motion.move(Motion.new(), [slide: -1.5], engage: [drawer: :case])
{:ok, stopped} = Inspection.sequence(cabinet, shut, resolution: 0.25)
{:passed, :sampled} = {stopped.status, stopped.analysis.coverage}
```

| Declare | The pair | Coverage |
| --- | --- | --- |
| nothing | Must keep `minimum:` | Whole phase |
| `contact:` | May touch, must not overlap. For a slide on its rail or a pin in its bore. | Samples, at most `resolution:` apart |
| `engage:` | As `contact:`, and must touch when the phase ends. For a stop or a latch. | Samples, and the end pose |
| `ignore:` | Is not checked. For a hook that flexes as it snaps. | None, and the report says so |

Give them to `Smith.Motion.move/3` for one phase. `contact:` and `ignore:` can also go to
`Smith.Inspection.sequence/3` to cover every phase. Pairs name parts or subassemblies: `contact: [drawer: :case]` or
`ignore: [{"lid/hook", :base}]`.

Declare as few as you can. An ignored pair can hide a collision, and a sampled one can
miss an obstacle thinner than the resolution. If you ignore every pair in a phase, its status
is `:unchecked`, and a pass covers the other phases only.

## Choose a resolution

`resolution:` is a distance in mm, even for a hinge: how far two parts may move relative to
each other between poses. To prove a gap, it can be at most twice the difference between
that gap and `minimum:`. The tightest gap in
the cabinet is just under 0.5 mm and it requires 0.3 mm, so 0.25 mm is fine enough.

If the status is `:error` with `:inconclusive_travel`, try a smaller resolution. Parts far
apart cost almost nothing, because their bounding boxes settle them. `max_evaluations:`
limits the total work. A pair that runs out is reported as `:evaluation_limit`, never as a
pass, unless a collision was already found.

## Keep it as a test

`Smith.Case.assert_sequence/3` takes the same arguments. A failure writes a review
that plays the sequence and stops at the problem.

```elixir
import Smith.Case

assert_sequence cabinet, opening, minimum: 0.3, resolution: 0.25
```

The hasty version would fail like this:

```text
Requirement failed: motion of door and drawer in phase 1 of 1, "Both at once"

  gap        0.299822 mm, 2.9% into the phase
  then       overlap 9.01e-4 mm³, 4.2% into the phase
  pose       door 2.929688°, slide 0.878906 mm
  near       (0.678336, 3.484676, 20.5)
  required   at least 0.3 mm
  coverage   undecided from 2.6% to 82.5% of the phase
```

Contact that you have not declared comes with a suggestion:

```text
Requirement not established: motion of case and drawer in phase 1 of 1, "Phase 1"

  reason     :inconclusive_travel
  gap        0 mm, 100% into the phase
  pose       slide -1.5 mm
  near       (-38, 3.5, 20.5)
  required   no overlap
  coverage   undecided from 87.5% to 100% of the phase
  next       declare contact: [case: :drawer] if they are meant to touch
```

The sliding box in [executable requirements](requirements.md#a-complete-example) has a test
that presses the catch, slides the lid out and lifts the tray.

## What the answer covers

A pass means that rigid parts can follow the path you declared without colliding, except for
the pairs you ignored. Read `analysis.coverage` with it: `:continuous` holds at every moment,
`:sampled` at the measured poses of touching parts. Smith does
not look for a path, so a failure does not show that a design cannot be opened. Force,
flexing, friction, gravity and loose joints are not modeled. A catch that falls back
by its own weight is a phase you have to declare.

For one joint against chosen obstacles, `Smith.Inspection.travel/2` also reports how far the
part gets before it is stopped. `Smith.Case.assert_blocked/2` shows that something holds.

## Work with a coding agent

1. Read the joint names and limits from the assembly. Declare the order a person or a
   machine would use, with one named phase per step.
2. Start without `contact:` or `ignore:`. Add a pair only when the drawing says that it
   touches, and use `engage:` when it has to.
3. Read `status`, then `first_interference`, then `first_violation`. Use the `pose` to
   reproduce the problem.
4. For `:inconclusive_travel`, reduce `resolution:` before you change the design.
5. Do not reorder phases to get a pass unless the product can be used that way.
6. Report `analysis.coverage` and every `:ignored` entry of `unchecked`, with its phases,
   together with the result.
