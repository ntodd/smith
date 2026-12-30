Code.require_file("support/joint_fixture.exs", __DIR__)

defmodule Smith.AssemblyPoseTest do
  # OCEx serializes kernel calls, so running this beside other geometry tests
  # only spends its timeouts, and theirs, waiting for each other.
  use ExUnit.Case, async: false
  use ExUnitProperties
  alias Smith.{Assembly, Error, Geometry, Inspection, Motion, Plane, Review}
  import Smith.JointFixture, only: [solve: 3, values: 1]

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  @initial %{lift: 4, turn: -31, angles: {13, -22, 37}, mount: 29, slide: -2}

  defp cabinet(door \\ 0, slide \\ 0) do
    Assembly.new(:cabinet)
    |> Assembly.part(:case, Smith.box(40, 30, 20))
    |> Assembly.part(:door, Smith.box(1, 30, 20, at: {40.5, 0, 0}))
    |> Assembly.part(:drawer, Smith.box(30, 20, 5, at: {5, 5, 25}))
    |> Assembly.part(:key, Smith.box(1, 1, 3, at: {60, 0, 0}), installed: false)
    |> Assembly.reference(:screw, Smith.cylinder(1, 5, at: {45, 40, 0}))
    |> Assembly.joint(:hinge, on: :case, at: Plane.xy(origin: {41, 0, 0}))
    |> Assembly.joint(:door, on: :door, at: Plane.xy(origin: {41, 0, 0}))
    |> Assembly.joint(:rail, on: :case, at: Plane.yz())
    |> Assembly.joint(:slide, on: :drawer, at: Plane.yz())
    |> Assembly.joint(:hole, on: :door, at: Plane.xy(origin: {45, 40, 0}))
    |> Assembly.joint(:screw, on: :screw, at: Plane.xy(origin: {45, 40, 0}))
    |> Assembly.connect(:door,
      to: :hinge,
      kind: :revolute,
      angle: door,
      limits: [angle: {0, 120}]
    )
    |> Assembly.connect(:slide,
      to: :rail,
      kind: :linear,
      offset: slide,
      limits: [offset: {0, 25}]
    )
    |> Assembly.connect(:screw, to: :hole, kind: :cylindrical)
    |> Smith.Case.evaluate!()
  end

  defp fetch!(result, key) do
    {:ok, member} = Assembly.fetch(result, key)
    member
  end

  defp vertices(shape) do
    {:ok, vertices} = OCEx.vertices(shape)
    for vertex <- vertices, do: elem(OCEx.point(vertex), 1)
  end

  defp close?(a, b), do: Geometry.norm(Geometry.vector(a, b)) < 1.0e-6

  defp same_frame(a, b) do
    for axis <- [:origin, :u, :v, :n], do: assert(close?(a[axis], b[axis]), inspect({a, b}))
  end

  # Everything a fresh evaluation would hold, except the exact floating-point bits.
  defp same(%Assembly.Result{} = a, %Assembly.Result{} = b) do
    assert a.name == b.name
    assert a.connections == b.connections
    assert Enum.map(a.joints, &{&1.name, &1.member}) == Enum.map(b.joints, &{&1.name, &1.member})
    for {x, y} <- Enum.zip(a.joints, b.joints), do: same_frame(x.frame, y.frame)
    assert Enum.map(a.entries, & &1.key) == Enum.map(b.entries, & &1.key)
    same_shape(a.shape, b.shape)

    for {x, y} <- Enum.zip(a.entries, b.entries) do
      assert x.kind == y.kind
      assert x.options == y.options
      same_frame(x.pose, y.pose)
      same(x.result, y.result)
    end
  end

  defp same(a, b), do: same_shape(a.shape, b.shape)

  defp same_shape(a, b) do
    {found, expected} = {vertices(a), vertices(b)}
    assert length(found) == length(expected)
    for {x, y} <- Enum.zip(found, expected), do: assert(close?(x, y), inspect({x, y}))
    assert {:ok, volume} = OCEx.volume(a)
    assert {:ok, expected} = OCEx.volume(b)
    assert_in_delta volume, expected, 1.0e-6 * max(1, expected)
  end

  defp coordinates do
    gen all(
          lift <- integer(-96..96),
          turn <- integer(-180..180),
          angles <- tuple({integer(-90..90), integer(-90..90), integer(-90..90)}),
          mount <- integer(-120..120),
          slide <- integer(-8..8)
        ) do
      %{lift: lift / 10, turn: turn, angles: angles, mount: mount, slide: slide}
    end
  end

  # Every kind of joint, nested, anchored from either side, with a spare and a reference.
  @tag timeout: 300_000
  property "a posed assembly is the one the recipe would evaluate to" do
    check all(
            anchor <- member_of([:plate, :knuckle]),
            tilt <- integer(15..75),
            first <- coordinates(),
            second <- coordinates(),
            some <- list_of(member_of(Map.keys(values(@initial))), min_length: 1, max_length: 3),
            max_runs: @runs
          ) do
      start = solve(anchor, tilt, @initial)
      {:ok, posed} = Assembly.pose(start, values(first))
      same(posed, solve(anchor, tilt, first))
      assert :ok = Assembly.validate_result(posed)

      # From the posed assembly, and only some of the coordinates.
      {:ok, again} = Assembly.pose(posed, Map.take(values(second), some))
      mixed = Map.merge(values(first), Map.take(values(second), some))
      {:ok, direct} = Assembly.pose(start, mixed)
      same(again, direct)
    end
  end

  test "moves the parts, and everything that rides on them" do
    {:ok, open} = Assembly.pose(cabinet(), door: 90, slide: 10)
    same(open, cabinet(90, 10))

    {:ok, {low, _}} = open |> fetch!(:door) |> then(&OCEx.bounds(&1.shape))
    assert_in_delta elem(low, 0), 11, 1.0e-6
  end

  test "posing a posed assembly does not add up rounding" do
    start = solve(:plate, 20, @initial)

    walk =
      Enum.reduce(1..360, start, fn i, assembly ->
        targets = %{"stage/mount" => i / 3, "stage/wrist.x" => rem(i, 90)}
        {:ok, assembly} = Assembly.pose(assembly, targets)
        assembly
      end)

    {:ok, direct} = Assembly.pose(start, %{"stage/mount" => 120, "stage/wrist.x" => 0})
    same(walk, direct)
    {:ok, back} = Assembly.pose(walk, values(@initial))
    same(back, start)

    for %{frame: f} <- walk.joints,
        axis <- [f.u, f.v, f.n],
        do: assert_in_delta(Geometry.norm(axis), 1, 1.0e-15)
  end

  test "a change too small to move anything is still recorded" do
    {:ok, posed} = Assembly.pose(cabinet(30, 10), slide: 10 + 1.0e-15)
    {:ok, nudged} = Assembly.pose(cabinet(), "screw.angle": 1.0e-300)
    assert %{values: %{angle: 1.0e-300}} = List.last(nudged.connections)
    assert {:ok, _} = Assembly.pose(posed, slide: 0)
    assert :ok = Assembly.validate_result(nudged)
  end

  test "coordinates you leave out, and parts that do not move, stay as they are" do
    start = cabinet(30)
    {:ok, pulled} = Assembly.pose(start, slide: 10)

    for key <- ~w(case door key screw),
        do: assert(Assembly.fetch(pulled, key) == Assembly.fetch(start, key))

    assert pulled.connections |> Enum.map(& &1.values) ==
             [%{angle: 30}, %{offset: 10}, %{angle: 0, offset: 0}]

    refute pulled.revision == start.revision
    assert {:ok, ^start} = Assembly.pose(start, [])
    assert {:ok, ^start} = Assembly.pose(start, door: 30)
  end

  test "takes the coordinates that a motion and its events use" do
    start = cabinet()
    motion = Motion.new() |> Motion.move(door: 40) |> Motion.move(slide: 20)
    {:ok, report} = Inspection.sequence(start, motion, resolution: 1)
    event = report.minimum_clearance || report.first_violation
    {:ok, posed} = Assembly.pose(start, event.pose)

    {:ok, replayed} =
      Inspection.sequence_pose(report, phase: event.phase, progress: event.progress)

    for {key, model} <- replayed.models, do: same(fetch!(posed, key), model)

    for targets <- [
          ["screw.offset": 2, "screw.angle": 90],
          %{"screw.offset" => 2, "screw.angle" => 90},
          [{[:screw, "offset"] |> Enum.join("."), 2}, {["screw.angle"], 90}]
        ] do
      assert {:ok, turned} = Assembly.pose(start, targets)
      assert List.last(turned.connections).values == %{offset: 2, angle: 90}

      assert {:ok, _} =
               Inspection.sequence(start, Motion.move(Motion.new(), targets), resolution: 1)
    end
  end

  test "mistakes name the coordinate, as in a motion" do
    start = cabinet()

    for {targets, part, reason} <- [
          {[lid: 3], "lid", :unknown_joint},
          {[hinge: 3], "hinge", :unconnected_joint},
          {[door: 121], "door", :joint_limit},
          {[screw: 3], "screw", :ambiguous_coordinate},
          {["door.offset": 3], "door.offset", :unsupported_joint_motion},
          {[{:door, 3}, {"door", 4}], "door", :duplicate_coordinate},
          {[{nil, 3}], "nil", :unknown_joint},
          {[door: "3"], "door", :invalid_options},
          {["screw.angle": 10 ** 350], "screw.angle", :invalid_options},
          {[{<<255>>, 3}], "<<255>>", :unknown_joint},
          {:door, nil, :invalid_options},
          {[:door], nil, :invalid_options},
          {[{:door, 3} | :oops], nil, :invalid_options}
        ] do
      assert {:error, %Error{operation: :pose, step: nil, part: ^part, reason: ^reason} = error} =
               Assembly.pose(start, targets)

      motion = Motion.move(Motion.new(), targets)

      assert {:error, %Error{operation: :move, part: ^part, reason: ^reason, option: option}} =
               Inspection.sequence(start, motion, resolution: 1)

      assert error.option == option
      assert is_binary(Error.message(error))
    end

    assert {:error, :invalid_argument} = Assembly.pose(Assembly.new(:recipe), door: 3)
  end

  test "refuses an assembly that was edited after evaluation" do
    start = cabinet()
    other = Smith.Case.evaluate!(Smith.box(3, 3, 3))

    edit = fn key, field, value ->
      update_in(start.entries, fn entries ->
        Enum.map(entries, &if(&1.key == key, do: Map.put(&1, field, value), else: &1))
      end)
    end

    # The same, with everything that refers to the edited shape brought up to date.
    consistent = fn key, field, value ->
      stale = edit.(key, field, value)

      entries =
        for entry <- stale.entries,
            do: Map.put(entry, :instance, {entry.local, entry.pose, entry.result})

      %{stale | entries: entries}
    end

    door = Enum.find(start.entries, &(&1.key == "door"))

    # Nothing moves here, but the result is not one that Smith built.
    unplaced = Enum.map(start.entries, &Map.delete(&1, :instance))

    for stale <- [%{start | shape: other.shape}, %{start | entries: unplaced}],
        targets <- [[], [door: 0], [door: 10], [lid: 10]],
        do: assert({:error, :revision_mismatch} = Assembly.pose(stale, targets))

    # A whole compound from another pose, with the revision that belongs to it.
    {:ok, open} = Assembly.pose(start, door: 10)
    mixed = %{start | shape: open.shape, revision: open.revision}
    assert {:error, :revision_mismatch} = Assembly.pose(mixed, [])

    for stale <- [
          consistent.("case", :local, %{door.local | shape: other.shape}),
          consistent.("door", :local, other),
          consistent.("door", :local, %{door.local | shape: other.shape}),
          consistent.("case", :result, %{fetch!(start, :case) | shape: other.shape}),
          edit.("door", :local, other),
          edit.("door", :result, other),
          edit.("case", :local, other),
          %{start | connections: []},
          %{start | joints: []}
        ] do
      assert {:error, :revision_mismatch} = Assembly.pose(stale, door: 10)
    end
  end

  test "refuses a pose that rounding would displace, as a sequence does" do
    slide = fn origin ->
      plane = Plane.new(origin: origin, normal: {1, 1, 1})

      Assembly.new(:slide)
      |> Assembly.part(:stop, Smith.box(1, 1, 1, at: {9.74, 6, 8}))
      |> Assembly.part(:cart, Smith.box(4, 2, 2, at: {0, 0, 2}))
      |> Assembly.joint(:rail, on: :stop, at: plane)
      |> Assembly.joint(:drive, on: :cart, at: plane)
      |> Assembly.connect(:drive, to: :rail, kind: :linear, offset: 2)
      |> Smith.Case.evaluate!()
    end

    for {assembly, target} <- [{slide.({1.0e14, 1.0e14, 0}), 10}, {slide.({0, 0, 0}), 1.0e20}] do
      motion = Motion.move(Motion.new(), drive: target)
      assert {:error, :numerical_failure} = Inspection.sequence(assembly, motion, resolution: 1)

      assert {:error, %Error{operation: :pose, reason: :numerical_failure}} =
               Assembly.pose(assembly, drive: target)
    end

    assert {:ok, _} = Assembly.pose(slide.({1.0e5, 1.0e5, 0}), drive: 10)

    # Drawn far away and placed back, so a tiny turn acts on a huge arm.
    far = Plane.xy(origin: {1.0e12, 0, 0})

    turned =
      Assembly.new(:far)
      |> Assembly.part(:base, Smith.box(2, 2, 2))
      |> Assembly.part(:arm, Smith.box(2, 2, 2, at: {1.0e12, 0, 0}), position: {-1.0e12, 0, 0})
      |> Assembly.joint(:pivot, on: :base)
      |> Assembly.joint(:turn, on: :arm, at: far)
      |> Assembly.connect(:turn, to: :pivot, kind: :revolute)
      |> Smith.Case.evaluate!()

    assert {:error, %Error{reason: :numerical_failure}} = Assembly.pose(turned, turn: 1.0e-12)
  end

  test "parts that stay where they are do not limit the precision of a pose" do
    # Sequences leave out the extra as well, so their events can be posed.
    result =
      Assembly.new(:slide)
      |> Assembly.part(:rail, Smith.box(20, 2, 2))
      |> Assembly.part(:cart, Smith.box(4, 2, 2, at: {0, 0, 3}))
      |> Assembly.part(:extra, Smith.box(1, 1, 1, at: {60_000, 0, 0}), installed: false)
      |> Assembly.joint(:start, on: :rail, at: Plane.yz())
      |> Assembly.joint(:drive, on: :cart, at: Plane.yz())
      |> Assembly.connect(:drive, to: :start, kind: :linear)
      |> Smith.Case.evaluate!()

    motion = Motion.move(Motion.new(), drive: 5)
    {:ok, %{phases: [phase]}} = Inspection.sequence(result, motion, resolution: 1)
    assert %{"drive" => 5} = phase.to
    assert {:ok, _} = Assembly.pose(result, phase.to)
  end

  test "independent joints do not add up their rounding" do
    base = Assembly.new(:row) |> Assembly.part(:base, Smith.box(1, 1, 1))

    row =
      Enum.reduce(1..200, base, fn i, row ->
        at = Plane.xy(origin: {1000, 5 * i, 0})

        row
        |> Assembly.reference("r#{i}", Smith.box(1, 1, 1, at: {1000, 5 * i, 0}))
        |> Assembly.joint("m#{i}", on: :base, at: at)
        |> Assembly.joint("j#{i}", on: "r#{i}", at: at)
        |> Assembly.connect("j#{i}", to: "m#{i}", kind: :revolute)
      end)
      |> Smith.Case.evaluate!()

    assert {:ok, _} = Assembly.pose(row, Map.new(1..200, &{"j#{&1}", 180}))
  end

  @tag :tmp_dir
  test "a posed assembly can be inspected, reviewed, exported and moved on", %{tmp_dir: dir} do
    {:ok, open} = Assembly.pose(cabinet(), door: 90)

    {:ok, travel} =
      Inspection.travel(open, joint: :door, angle: {90, 100}, against: :case, resolution: 1)

    assert travel.joint.initial == 90
    assert {:ok, _} = Review.export(open, path: Path.join(dir, "open.html"))
    assert {:ok, report} = Smith.export(open, dir, name: "open", formats: [:step])
    assert report.revision == open.revision
    assert {:ok, _} = Assembly.view(open, :exploded)
  end

  describe "fetch_member/2" do
    test "finds what members/1 lists" do
      result = solve(:plate, 20, @initial)
      {:ok, members} = Assembly.members(result)

      for member <- members do
        assert {:ok, ^member} = Assembly.fetch_member(result, member.key)
        assert {:ok, ^member} = Assembly.fetch_member(result, member.path)
        assert Assembly.fetch(result, member.key) == {:ok, member.result}
      end

      assert {:ok, %{kind: :assembly, key: "stage", path: ["stage"], installed: true} = stage} =
               Assembly.fetch_member(result, :stage)

      assert {:ok, stage.result} == Assembly.fetch(result, :stage)
      assert stage.options[:display_offset] == {0, 0, 0}
    end

    test "has the errors of fetch/2" do
      for path <- [:nothing, "stage/plate/deeper", [], nil, 3],
          do:
            assert(
              {:error, :unknown_part} =
                Assembly.fetch_member(solve(:plate, 20, @initial), path)
            )
    end
  end
end
