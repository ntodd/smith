Code.require_file("support/joint_fixture.exs", __DIR__)

defmodule Smith.SequencePropertyTest do
  # OCEx serializes kernel calls, so running this beside other geometry tests
  # only spends its timeouts, and theirs, waiting for each other.
  use ExUnit.Case, async: false
  use ExUnitProperties
  alias Smith.{Assembly, Geometry, Inspection, Motion, Plane}

  import Smith.JointFixture

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  @initial %{lift: 4, turn: -31, angles: {13, -22, 37}, mount: 29, slide: -2}

  defp pose do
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

  defp between(%{angles: {ax, ay, az}} = a, %{angles: {bx, by, bz}} = b, t) do
    mix = fn x, y -> x + (y - x) * t end

    Map.new([:lift, :turn, :mount, :slide], &{&1, mix.(a[&1], b[&1])})
    |> Map.put(:angles, {mix.(ax, bx), mix.(ay, by), mix.(az, bz)})
  end

  defp vertices(shape) do
    {:ok, vertices} = OCEx.vertices(shape)

    for vertex <- vertices do
      {:ok, point} = OCEx.point(vertex)
      point
    end
  end

  @tag timeout: 300_000
  property "a pose inside a sequence is the pose the joint solver would produce" do
    check all(
            anchor <- member_of([:plate, :knuckle]),
            tilt <- integer(15..75),
            first <- pose(),
            second <- pose(),
            t <- integer(0..10),
            max_runs: @runs
          ) do
      start = solve(anchor, tilt, @initial)
      motion = Motion.new() |> Motion.move(values(first)) |> Motion.move(values(second))

      # Only the poses matter here, so skip the inspection.
      everything = [{"stage", "ground"}, {"stage", "follower"}, {"stage", "tool"}]
      inner = [{"stage/plate", "stage/runner"}, {"stage/runner", "stage/knuckle"}]
      rest = [{"stage/plate", "stage/knuckle"}, {"follower", "ground"}, {"tool", "ground"}]
      ignore = everything ++ inner ++ rest ++ [{"tool", "follower"}]
      opts = [minimum: 0, tolerance: 0, resolution: 1, ignore: ignore]

      assert {:ok, %{reason: :no_moving_pairs} = report} =
               Inspection.sequence(start, motion, opts)

      assert {:ok, posed} = Inspection.sequence_pose(report, phase: 2, progress: t / 10)

      assert {:ok, members} =
               Assembly.members(solve(anchor, tilt, between(first, second, t / 10)))

      members = Enum.reject(members, &(&1.key == "stage/spare"))
      assert Enum.sort(Map.keys(posed.models)) == members |> Enum.map(& &1.key) |> Enum.sort()

      for member <- members do
        actual = vertices(posed.models[member.key].shape)

        for expected <- vertices(member.result.shape) do
          assert Enum.any?(actual, &(Geometry.norm(Geometry.vector(expected, &1)) < 1.0e-6))
        end
      end
    end
  end

  @tag timeout: 600_000
  property "bounds hold whichever part anchors a joint" do
    check all(
            anchor <- member_of([:plate, :knuckle]),
            tilt <- integer(15..75),
            first <- pose(),
            samples <- list_of(integer(0..1000), length: 4),
            max_runs: @runs
          ) do
      start = solve(anchor, tilt, @initial)
      motion = Motion.move(Motion.new(), values(first))
      opts = [minimum: 0, tolerance: 1.0e-6, resolution: 2]
      assert {:ok, %{phases: [phase]} = report} = Inspection.sequence(start, motion, opts)

      for i <- [0, 1000 | samples] do
        assert {:ok, posed} = Inspection.sequence_pose(report, phase: 1, progress: i / 1000)

        for %{models: [a, b], status: :passed} = check <- phase.checks do
          assert {:ok, gap} = Inspection.clearance(posed.models[a], against: posed.models[b])
          assert gap.measured >= check.clearance_lower_bound - 1.0e-6
          assert gap.interference_mm3 <= 1.0e-7
        end
      end
    end
  end

  # Two cranes: a boom that turns, slides out and tilts its tip, and an arm beside it.
  defp cranes(start) do
    Assembly.new(:cranes)
    |> Assembly.part(:floor, Smith.box(60, 60, 1, at: {-20, -30, -12}))
    |> Assembly.part(:column, Smith.box(2, 2, 4, at: {-1, -1, -6}))
    |> Assembly.part(:boom, Smith.box(9, 2, 2, at: {2, -1, -1}))
    |> Assembly.part(:tip, Smith.box(3, 1, 4, at: {12, -0.5, -2}))
    |> Assembly.part(:arm, Smith.box(1, 10, 2, at: {24, 2, -1}))
    |> Assembly.joint(:pivot, on: :column)
    |> Assembly.joint(:turn, on: :boom)
    |> Assembly.joint(:rail, on: :boom, at: Plane.yz())
    |> Assembly.joint(:reach, on: :tip, at: Plane.yz())
    |> Assembly.joint(:post, on: :floor, at: Plane.xy(origin: {24, 0, 0}))
    |> Assembly.joint(:swing, on: :arm, at: Plane.xy(origin: {24, 0, 0}))
    |> Assembly.connect(:turn,
      to: :pivot,
      kind: :cylindrical,
      angle: start.turn,
      offset: start.lift
    )
    |> Assembly.connect(:reach, to: :rail, kind: :cylindrical, offset: start.reach)
    |> Assembly.connect(:swing, to: :post, kind: :ball, angles: {0, 0, start.swing})
  end

  defp targets do
    gen all(
          turn <- integer(-90..90),
          lift <- integer(-4..6),
          reach <- integer(0..12),
          roll <- integer(-180..180),
          swing <- tuple({integer(-40..40), integer(-40..40), integer(-90..90)})
        ) do
      {x, y, z} = swing

      %{
        "turn.angle" => turn,
        "turn.offset" => lift,
        "reach.offset" => reach,
        "reach.angle" => roll,
        "swing.x" => x,
        "swing.y" => y,
        "swing.z" => z
      }
    end
  end

  @tag timeout: 600_000
  property "no pose of a compound motion is closer than its proven bound" do
    check all(
            first <- targets(),
            second <- targets(),
            turn <- integer(-60..60),
            minimum <- member_of([0, 0.5, 2]),
            samples <- list_of(integer(0..1000), length: 6),
            max_runs: @runs
          ) do
      start = %{turn: turn, lift: 0, reach: 2, swing: 10}
      motion = Motion.new() |> Motion.move(first) |> Motion.move(second)
      opts = [minimum: minimum, tolerance: 1.0e-6, resolution: 1]
      assert {:ok, report} = Inspection.sequence(cranes(start), motion, opts)
      lowest = report.analysis.clearance_lower_bound

      for %{index: index, checks: checks} <- report.phases, i <- samples do
        assert {:ok, posed} = Inspection.sequence_pose(report, phase: index, progress: i / 1000)

        for %{models: [a, b]} = check <- checks do
          assert {:ok, gap} = Inspection.clearance(posed.models[a], against: posed.models[b])

          if check.clearance_lower_bound do
            assert gap.measured >= check.clearance_lower_bound - 1.0e-6
            assert gap.measured >= lowest - 1.0e-6
          end

          # A pass covers every pose, so no pose may contradict it.
          if check.status == :passed do
            assert gap.measured >= minimum - 1.0e-5
            assert gap.interference_mm3 <= 1.0e-7
          end
        end
      end

      if report.status == :passed do
        assert report.minimum_clearance.measured >= lowest - 1.0e-6
        assert report.analysis.coverage == :continuous
      end
    end
  end
end
