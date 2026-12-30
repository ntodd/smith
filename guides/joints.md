# Joints and assembly poses

An attachment frame defines where a member connects. A connection moves one
member to another frame and applies explicit motion coordinates. These are
ordinary deferred recipe operations; member placement is resolved at `Smith.evaluate/1`.
Read [assemblies](assemblies.md) first. A frame has an origin and three axes;
a revolute connection turns around one of those axes, like a hinge.

## Attach a rotating arm

```elixir
alias Smith.{Assembly, Plane}

fixture = Assembly.new(:hinge)
  |> Assembly.part(:base, Smith.box(20, 20, 4), print: [on_bed: true])
  |> Assembly.part(:arm, Smith.box(30, 6, 3), print: [on_bed: true])
  |> Assembly.joint(:pivot, on: :base, at: Plane.xy(origin: {10, 10, 4.4}))
  |> Assembly.joint(:pin, on: :arm, at: Plane.xy(origin: {3, 3, 0}))

posed = Assembly.connect(fixture, :pin,
  to: :pivot, kind: :revolute, angle: 45, limits: [angle: {-90, 90}])
{:ok, result} = Smith.evaluate(posed)
{:ok, pin} = Assembly.fetch_joint(result, :pin)
{:ok, arm} = Assembly.fetch(result, :arm)
```

<div class="smith-doc-preview" data-preview="joints-0-result" data-model="result" data-label="Revolute joint at 45 degrees">
<p>Interactive preview available in HexDocs.</p>
</div>

The source (`:pin`) moves; the target (`:pivot`) belongs to the member it follows.
`on:` names an immediate part, reference, or subassembly. `at:` is a `Smith.Plane`
in the member's original recipe coordinates, before placement. It defaults to
`:xy`; the other named planes `:xz` and `:yz` are also accepted. Normals are the
local Z axes, and local X fixes rotational alignment. Joint names occupy a
separate namespace from member names and follow the same normalization rules.

Alignment matches both frame normals and X axes. There is no automatic normal
reversal for mating faces. Define opposing local frames if that is what the
design requires. A connection overrides the moving member's initial position
and rotation; geometry within that member stays rigid.

## Attach in one call

Most joints connect two parts at one place and are used once. `Smith.Assembly.attach/3`
defines both frames and the connection together. This is the same hinge:

```elixir
hinge = Assembly.new(:hinge)
  |> Assembly.part(:base, Smith.box(20, 20, 4))
  |> Assembly.part(:arm, Smith.box(30, 6, 3))
  |> Assembly.attach(:arm, on: :base,
    at: Plane.xy(origin: {10, 10, 4.4}), by: Plane.xy(origin: {3, 3, 0}),
    kind: :revolute, angle: 45, limits: [angle: {-90, 90}])
```

`at:` is the plane on the base and `by:` the plane on the arm that comes to lie on it. If
both parts are drawn in place, leave `by:` out. At zero the arm is then where it was drawn,
and `at:` is the axis it turns about or slides along.

The joint has the name of the part that moves, so its coordinate is `arm`. The joint on
the base is called `arm-mount`. With `name: :swing` they are `swing` and `swing-mount`. Use
`joint/3` and `connect/3` when several parts share a frame, or when a joint belongs to a
nested assembly.

## Choose the allowed motion

| Kind | Coordinates | Motion |
| --- | --- | --- |
| `:rigid` (default) | none | Coincident frames |
| `:revolute` | `angle:` | Rotation about target-local Z |
| `:linear` | `offset:` | Translation along target-local Z |
| `:cylindrical` | `angle:`, `offset:` | Rotation and translation along that axis |
| `:ball` | `angles: {x, y, z}` | Rotations about fixed target X, then Y, then Z |

Angles use degrees and offsets use millimeters. Coordinates default to zero.
Positive rotation follows the right-hand rule. Ball angles are fixed-axis Euler
coordinates: their combined rotation is Z × Y × X, applied to the source frame.
They are pose parameters, not a unique description of orientation.

`limits:` is an optional keyword list of inclusive `{minimum, maximum}` pairs.
Use `:angle` and/or `:offset` for axis joints, and `:x`, `:y`, `:z` for ball
angles. An omitted limit is unbounded. Incorrect keys or reversed intervals
return `:invalid_options` and name the option; a coordinate outside its interval returns `:joint_limit`.
Values are checked as supplied, without clamping or wrapping angles.

```elixir
raised = Assembly.connect(fixture, :pin,
  to: :pivot, kind: :cylindrical, angle: 30, offset: 8,
  limits: [angle: {-90, 90}, offset: {0, 10}])

tilted = Assembly.connect(fixture, :pin,
  to: :pivot, kind: :ball, angles: {20, 0, 30}, limits: [x: {-30, 30}])
```

<div class="smith-doc-preview" data-preview="joints-1-raised" data-model="raised" data-label="Raised cylindrical joint">
<p>Interactive preview available in HexDocs.</p>
</div>

<div class="smith-doc-preview" data-preview="joints-1-tilted" data-model="tilted" data-label="Tilted ball joint">
<p>Interactive preview available in HexDocs.</p>
</div>

Start each variant from the unconnected fixture, or write a function whose
parameters define its connection. A second connection on the same moving member
fails with `:multiple_connections`; it does not replace the first.

## Move an evaluated assembly

The recipe decides where an assembly starts. To see it somewhere else, move the joints
of the result:

```elixir
{:ok, folded} = Assembly.pose(result, pin: -90)
{:ok, _} = Assembly.pose(folded, pin: 0)
{:error, %Smith.Error{part: "pin", reason: :joint_limit}} = Assembly.pose(result, pin: 120)
```

<div class="smith-doc-preview" data-preview="joints-pose-folded" data-model="folded" data-label="The arm folded to minus 90 degrees">
<p>Interactive preview available in HexDocs.</p>
</div>

`Smith.Assembly.pose/2` returns a new result and builds no part again, so it suits a loop
over many poses. Everything that rides on the joint follows. Values are absolute, and joints
you leave out stay put. Name a joint with several coordinates with a suffix, as in
`"pin.angle"` and `"pin.offset"`, or `"wrist.x"` for a ball joint. These are the names
that a [coordinated motion](motion.md) uses, so the `pose` of one of its events is valid
input.

A pose says nothing about how the parts got there. Check the way with a
[travel](#inspect-joint-travel) or a [coordinated motion](motion.md).

## Chains and nested instances

A target can itself be on a connected member. Evaluation resolves target
dependencies before moving their dependents, regardless of declaration order.
There must be at most one controlling connection per moving member. Cycles
return `:connection_cycle`; connecting two frames on the same member returns
`:self_connection`.

Inside a subassembly, connections resolve before it is placed by the parent.
At the parent level, a path such as `[:module, :pin]` addresses a joint defined
inside that instance. Connecting it moves the **whole top-level instance**, not
just the leaf bearing the frame. Its internal poses, references, and printable
extras move together. Define a connection inside the child recipe to move only
one of that child's members.

Joint lookup uses lists or slash paths, as with member lookup. The returned
`Smith.Assembly.Joint` holds a normalized name, the member path relative to the
lookup result, and the final world frame (`origin`, `u`, `v`, `n`). Unknown paths
return `:unknown_joint`. These values are snapshots. `Assembly.pose/2` returns a result
with new ones.

## Inspect joint travel

Use the connection's **source** joint and an absolute coordinate range. This
checks the arm through a half turn, starting at −90° even though the evaluated
assembly is at 45°. The gap above the base is always 0.4 mm.

```elixir
{:ok, swing} = Smith.Inspection.travel(result,
  joint: :pin, angle: {-90, 90}, against: :base,
  minimum: 0.3, resolution: 0.25)
:passed = swing.status
{:ok, middle} = Smith.Inspection.travel_pose(swing, at: 90)
arm_at_zero = [{middle.moving, {90, 140, 180}}, {middle.obstacle, {200, 120, 75}}]
```

<div class="smith-doc-preview" data-preview="joint-travel-middle" data-model="arm_at_zero" data-label="Arm halfway through the requested swing">
<p>Interactive preview available in HexDocs.</p>
</div>

Use `offset: {start, finish}` in mm for a linear connection or `angle:` in
degrees for a revolute connection. A cylindrical joint can vary either one
while retaining the other coordinate. Descending ranges reverse the motion.
Both ends must respect the joint limits. A rigid connection has no motion;
a ball joint has no single `angle:` coordinate. Both return
`:unsupported_joint_motion` for these requests.

`joint:` accepts a name or nested path. A source path used by connections
at two levels returns `:ambiguous_joint`. Select a more specific assembly
or give the attachment frames distinct names. `against:` is a
stationary member or a list, for example `["housing/rail", [:housing, :stop]]`.
A branch includes its installed leaves and references. Disabled branches and
printable extras are excluded. An obstacle containing a moving leaf returns
`:moving_obstacle`; selecting a branch and its child returns
`:overlapping_obstacles`.

The inspection moves all dependent members together. If a parent anchors a
child by its nominally moving member, the opposite side moves instead.
`travel.joint.moving` and `travel.joint.obstacles` record the leaf revisions,
including hardware not present in the assembly's installed shape.

Inside `Inspection.run/2`, name the assembly as the source and use paths
inside it as obstacles. See [motion inspection](inspection.html#inspect-motion)
for the difference between sampled observations and continuous clearance.

To move several joints, in order or together, declare a [coordinated motion](motion.md).
It checks every pair of parts that move past each other, so there is no `against:` list.

## Export and validation

```elixir
{:ok, files} = Smith.export(result, "output", name: "posed-hinge")
[%{kind: :revolute, values: %{angle: 45}}] = files.connections
```

<div class="smith-doc-preview" data-preview="joints-2-result" data-model="result" data-label="Exported hinge pose">
<p>Interactive preview available in HexDocs.</p>
</div>

STEP captures the evaluated pose. Printed leaves use their existing print options
on the final world shapes. JSON reports retain joint frames, connection parameters,
and each tree node's resolved world `pose` alongside its original placement options.
Subassembly nodes include their own joints and connections; their joint member
paths are relative to that node, while frame coordinates remain world-space.

Connections calculate directed rigid placement. They do not solve closed linkages,
infer mating faces or model loads. Inspect travel separately. Printable mesh and
STEP checks still run at export, but they do not prove mechanical fit.

The [joint Livebook](../examples/joints.livemd)
shows several hinge poses, all five motion types, attachment-frame inspection,
a material-clearance check, and verified printable exports.
