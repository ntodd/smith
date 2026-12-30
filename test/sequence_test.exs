defmodule Smith.SequenceTest do
  # OCEx serializes kernel calls, so running this beside other geometry tests
  # only spends its timeouts, and theirs, waiting for each other.
  use ExUnit.Case, async: false
  alias Smith.{Assembly, Error, Inspection, Motion, Plane}
  alias Smith.Assembly.Kinematics

  @opts [minimum: 0, tolerance: 1.0e-6, resolution: 0.25]

  defp cube(x, y \\ 0, z \\ 0), do: Smith.box(2, 2, 2, at: {x, y, z})

  defp slider(assembly, name, model, plane, limits \\ {-50, 50}) do
    assembly
    |> Assembly.part(name, model)
    |> Assembly.joint(:"#{name}_guide", on: :base, at: plane)
    |> Assembly.joint(:"#{name}_travel", on: name, at: plane)
    |> Assembly.connect(:"#{name}_travel",
      to: :"#{name}_guide",
      kind: :linear,
      limits: [offset: limits]
    )
  end

  # The base sits far below, so only the sliders interact.
  defp bench,
    do: Assembly.new(:bench) |> Assembly.part(:base, Smith.box(1, 1, 1, at: {0, 0, -99}))

  # Two cubes 10 mm apart that approach along X.
  defp opposing do
    bench() |> slider(:left, cube(0), Plane.yz()) |> slider(:right, cube(12), Plane.yz())
  end

  # A arrives along X where B leaves along Y.
  defp crossing do
    bench() |> slider(:a, cube(-10), Plane.yz()) |> slider(:b, cube(0), Plane.xz())
  end

  defp run!(assembly, motion, opts \\ []) do
    assert {:ok, report} = Inspection.sequence(assembly, motion, Keyword.merge(@opts, opts))
    report
  end

  defp moves(list), do: Enum.reduce(list, Motion.new(), &Motion.move(&2, &1))

  defp check(report, phase, a, b) do
    report.phases
    |> Enum.at(phase - 1)
    |> Map.fetch!(:checks)
    |> Enum.find(&(&1.models == [a, b]))
  end

  describe "relative motion" do
    test "opposing joints close the gap together" do
      motion = moves([[left_travel: 4, right_travel: -4]])
      report = run!(opposing(), motion, minimum: 1.9)
      assert %{status: :passed, reason: nil, kind: :sequence} = report
      assert report.analysis.coverage == :continuous
      assert %{models: ["left", "right"], phase: 1, progress: 1} = report.minimum_clearance
      assert_in_delta report.minimum_clearance.measured, 2, 1.0e-6
      assert report.minimum_clearance.pose == %{"left-travel" => 4, "right-travel" => -4}
      assert report.analysis.clearance_lower_bound <= 2
      assert report.analysis.clearance_lower_bound >= 1.9 - 1.0e-6

      failed = run!(opposing(), motion, minimum: 4)
      assert failed.status == :failed
      # The gap is 10 - 8t, so 4 mm is reached at t = 0.75.
      assert failed.first_violation.progress > 0.75
      assert_in_delta failed.first_violation.progress, 0.75, 0.05
      {x, _, _} = failed.first_violation.point_a
      assert_in_delta x, 2 + 4 * failed.first_violation.progress, 1.0e-6
    end

    test "joints that are safe one at a time can collide together" do
      apart = run!(crossing(), moves([[b_travel: 10], [a_travel: 10]]), minimum: 0.5)
      assert apart.status == :passed

      together = run!(crossing(), moves([[b_travel: 2, a_travel: 10]]))
      assert %{status: :failed, first_interference: %{phase: 1}} = together

      # The order matters as well.
      reversed = run!(crossing(), moves([[a_travel: 10], [b_travel: 10]]))
      assert %{status: :failed, first_interference: %{phase: 1, models: ["a", "b"]}} = reversed
    end

    test "parts carried together are not reported as checked" do
      pair =
        Assembly.new(:cart) |> Assembly.part(:tray, cube(0)) |> Assembly.part(:lamp, cube(2.1))

      cart =
        bench()
        |> Assembly.subassembly(:cart, pair)
        |> Assembly.part(:wall, cube(20))
        |> Assembly.joint(:guide, on: :base, at: Plane.yz())
        |> Assembly.joint(:travel, on: :cart, at: Plane.yz())
        |> Assembly.connect(:travel, to: :guide, kind: :linear, limits: [offset: {0, 30}])

      report = run!(cart, moves([[travel: 10]]))

      assert %{models: ["cart/lamp", "cart/tray"], reason: :static, phases: [1]} in report.unchecked

      assert %{models: ["base", "wall"], reason: :static, phases: [1]} in report.unchecked
      refute check(report, 1, "cart/lamp", "cart/tray")
      assert check(report, 1, "cart/lamp", "wall")
      # Lamp ends at 14.1, wall starts at 20.
      assert_in_delta report.minimum_clearance.measured, 5.9, 1.0e-6
    end

    test "matching slides cancel, but a full turn is not standing still" do
      cancel = run!(opposing(), moves([[left_travel: 4, right_travel: 4]]))
      refute check(cancel, 1, "left", "right")

      arm = Smith.box(10, 1, 1, at: {0, -0.5, 0})

      crank =
        Assembly.new(:crank)
        |> Assembly.part(:post, Smith.box(1, 1, 1, at: {-9, -0.5, 0}))
        |> Assembly.part(:arm, arm)
        |> Assembly.joint(:pivot, on: :post, at: Plane.xy())
        |> Assembly.joint(:turn, on: :arm, at: Plane.xy())
        |> Assembly.connect(:turn, to: :pivot, kind: :revolute, limits: [angle: {0, 360}])

      # The start and end poses coincide and are both clear of the post at 180 degrees.
      report = run!(crank, moves([[turn: 360]]))
      assert %{status: :failed, first_interference: event} = report
      assert event.pose["turn"] > 150 and event.pose["turn"] < 210
    end
  end

  describe "turning parts" do
    # An arm that extends along its own axis and then swings past a peg.
    defp boom(peg) do
      Assembly.new(:boom)
      |> Assembly.part(:column, Smith.box(1, 1, 1, at: {-0.5, -0.5, -40}))
      |> Assembly.part(:hub, Smith.box(2, 2, 2, at: {-1, -1, -1}))
      |> Assembly.part(:arm, Smith.box(6, 1, 1, at: {2, -0.5, -0.5}))
      |> Assembly.part(:peg, peg)
      |> Assembly.joint(:axis, on: :column)
      |> Assembly.joint(:swing, on: :hub)
      |> Assembly.joint(:rail, on: :hub, at: Plane.yz())
      |> Assembly.joint(:reach, on: :arm, at: Plane.yz())
      |> Assembly.connect(:swing, to: :axis, kind: :revolute, limits: [angle: {-180, 180}])
      |> Assembly.connect(:reach, to: :rail, kind: :linear, limits: [offset: {0, 40}])
    end

    test "reach gained in one phase counts when the next phase turns" do
      # Flush with the arm at 90 degrees, and only within reach of the extended arm.
      peg = Smith.box(1, 1, 1, at: {-0.5, 20, -0.5})
      assert run!(boom(peg), moves([[swing: 180]])).status == :passed

      report = run!(boom(peg), moves([[reach: 15], [swing: 180]]))
      assert %{status: :failed, first_interference: %{phase: 2} = event} = report
      # First touch: arm corner (x, 0.5) meets the peg edge near x = 0.5.
      assert_in_delta event.pose["swing"], 90 - 2.9, 1.5
      assert event.pose["reach"] == 15

      # At 90 degrees the same arm has only reached 15.5 mm, short of the peg at 20.
      together = run!(boom(peg), moves([[reach: 15, swing: 180]]))
      assert together.status == :passed
      assert check(together, 1, "arm", "peg").clearance_lower_bound > 0
      assert {:ok, half} = Inspection.sequence_pose(together, phase: 1, progress: 0.5)
      assert {:ok, gap} = Inspection.clearance(half.models["arm"], against: half.models["peg"])
      assert_in_delta gap.measured, 4.5, 1.0e-6
    end

    test "the distance bound allows for reach gained during the same turn" do
      # The tip ends six times as far out as it started, and passes the peg near the end.
      {x, y} = {41 * :math.cos(80 * :math.pi() / 180), 41 * :math.sin(80 * :math.pi() / 180)}
      peg = Smith.box(1, 1, 1, at: {x - 0.5, y - 0.5, -0.5})
      motion = moves([[reach: 40, swing: 90]])
      report = run!(boom(peg), motion, ignore: [hub: :column])
      assert %{status: :failed, first_interference: event} = report
      assert_in_delta event.pose["swing"], 79, 1.5

      gaps =
        for i <- 80..90 do
          assert {:ok, pose} = Inspection.sequence_pose(report, phase: 1, progress: i / 100)

          assert {:ok, gap} =
                   Inspection.clearance(pose.models["arm"], against: pose.models["peg"])

          gap.measured
        end

      fastest = Enum.zip_with(gaps, tl(gaps), &(abs(&1 - &2) * 100)) |> Enum.max()

      assert {:ok, base} = Kinematics.build(report.source)
      kinematics = Kinematics.drive(base, MapSet.new(["swing", "reach"]))
      change = %{"swing" => %{angle: 90}, "reach" => %{offset: 40}}
      [arm, peg] = Enum.map(["arm", "peg"], &Kinematics.group(kinematics, &1))
      chain = Kinematics.chain(kinematics, arm, peg, change)

      corners =
        for name <- ["arm", "peg"] do
          {:ok, bounds} =
            OCEx.bounds(base.members |> Map.new() |> Map.fetch!(name) |> Map.fetch!(:shape))

          Kinematics.corners(bounds)
        end

      bound = apply(Kinematics, :speed, [chain, Kinematics.frames(kinematics, %{}) | corners])
      # Without the 40 mm of added reach the bound would be 53 mm per phase.
      assert fastest > 60
      assert bound >= fastest
      assert bound < 2 * fastest
    end

    test "every reported bound holds for poses the check never visited" do
      peg = Smith.box(1, 1, 1, at: {-0.5, 17, -0.5})
      motion = moves([[reach: 6, swing: 150], [reach: 0, swing: 20]])
      report = run!(boom(peg), motion, resolution: 1)
      assert report.status == :passed

      for phase <- report.phases, i <- 0..23 do
        assert {:ok, pose} =
                 Inspection.sequence_pose(report, phase: phase.index, progress: i / 23)

        for %{models: [a, b]} = check <- phase.checks do
          assert {:ok, gap} = Inspection.clearance(pose.models[a], against: pose.models[b])
          assert gap.measured >= check.clearance_lower_bound - 1.0e-6
        end
      end
    end
  end

  describe "pair policies" do
    # A block resting on a rail, with a stop at the end.
    defp carriage(lift \\ 0) do
      Assembly.new(:stage)
      |> Assembly.part(:rail, Smith.box(40, 4, 2))
      |> Assembly.part(:block, Smith.box(4, 4, 2, at: {0, 0, 2 + lift}))
      |> Assembly.part(:stop, Smith.box(2, 4, 2, at: {20, 0, 2.5}))
      |> Assembly.joint(:guide, on: :rail, at: Plane.yz())
      |> Assembly.joint(:slide, on: :block, at: Plane.yz())
      |> Assembly.connect(:slide, to: :guide, kind: :linear, limits: [offset: {0, 30}])
    end

    test "sliding contact is undecided until it is declared" do
      report = run!(carriage(), moves([[slide: 10]]))
      assert %{status: :error, reason: :inconclusive_travel} = report
      assert [%{from: from, to: to}] = check(report, 1, "block", "rail").unresolved
      assert {from, to} == {0, 1}

      report = run!(carriage(), moves([[slide: 10]]), contact: [block: :rail])
      assert %{status: :passed} = report
      assert %{policy: :contact, coverage: :sampled} = check(report, 1, "block", "rail")
      assert check(report, 1, "block", "stop").coverage == :continuous
      # One sampled pair means the whole result is only sampled.
      assert report.analysis.coverage == :sampled
      assert report.analysis.clearance_lower_bound > 5
    end

    test "permission to touch is not permission to overlap" do
      report = run!(carriage(-0.1), moves([[slide: 10]]), contact: [block: :rail])
      assert %{status: :failed, first_interference: %{progress: 0} = event} = report
      assert_in_delta event.interference_mm3, 4 * 4 * 0.1, 1.0e-6
    end

    test "engagement requires contact at the end of its phase" do
      motion =
        &Motion.move(Motion.new(), [slide: &1], engage: [block: :stop], contact: [block: :rail])

      assert run!(carriage(), motion.(16)).status == :passed

      short = run!(carriage(), motion.(15.5))
      assert %{status: :failed, reason: :not_engaged} = short
      assert_in_delta check(short, 1, "block", "stop").end.measured, 0.5, 1.0e-6

      assert %{status: :failed, first_interference: %{}} = run!(carriage(), motion.(16.5))
    end

    test "a phase policy applies to its own phase only" do
      motion =
        Motion.new()
        |> Motion.move([slide: 17], ignore: [block: :stop], contact: [block: :rail])
        |> Motion.move([slide: 5], contact: [block: :rail])

      report = run!(carriage(), motion)
      assert %{policy: :ignore, status: :unchecked} = check(report, 1, "block", "stop")
      assert %{status: :failed, first_interference: %{phase: 2, progress: 0}} = report

      ignored =
        run!(carriage(), moves([[slide: 17]]), contact: [block: :rail], ignore: [block: :stop])

      assert ignored.status == :passed
      assert %{models: ["block", "stop"], reason: :ignored, phases: [1]} in ignored.unchecked
      # The same exclusion counts when another phase does check the pair.
      assert %{models: ["block", "stop"], reason: :ignored, phases: [1]} in report.unchecked
    end

    test "order and duplicates do not matter, and contradictions are refused" do
      report = run!(carriage(), moves([[slide: 1]]), contact: [{:rail, :block}, {:block, :rail}])
      assert report.status == :passed

      for {opts, reason} <- [
            {[contact: [block: :rail], ignore: [rail: :block]], :conflicting_pair},
            {[contact: [block: :lid]], :unknown_part},
            {[contact: [block: :block]], :invalid_pair},
            {[contact: [:block]], :invalid_pair},
            {[ignore: :block], :invalid_pair}
          ] do
        assert {:error, ^reason} =
                 Inspection.sequence(carriage(), moves([[slide: 1]]), @opts ++ opts)
      end

      motion = Motion.move(Motion.new(), [slide: 1], ignore: [block: :rail])

      assert {:error, %Error{operation: :move, step: 1, reason: :conflicting_pair}} =
               Inspection.sequence(carriage(), motion, @opts ++ [contact: [block: :rail]])
    end

    test "a known collision fails a sequence that is otherwise undecided" do
      # The rail contact is undeclared, and the block also runs into the stop.
      report = run!(carriage(), moves([[slide: 18]]))
      assert %{status: :failed, first_interference: %{models: ["block", "stop"]}} = report
      assert %{status: :error} = check(report, 1, "block", "rail")
      assert report.analysis.coverage == :inconclusive
    end

    test "a sequence that inspects nothing does not pass" do
      ignore = [block: :rail, block: :stop]
      report = run!(carriage(), moves([[slide: 1]]), ignore: ignore)
      assert %{status: :error, reason: :no_moving_pairs, minimum_clearance: nil} = report

      assert %{status: :error, reason: :no_moving_pairs} = run!(carriage(), moves([[slide: 0]]))
    end
  end

  describe "coordinates" do
    test "limits, names and duplicates are reported with their phase" do
      for {targets, part, reason} <- [
            {[left_travel: 51], "left-travel", :joint_limit},
            {[left_travle: 1], "left-travle", :unknown_part},
            {[{"left_travel.angle", 1}], "left_travel.angle", :unsupported_joint_motion},
            {[{:left_travel, 1}, {"left-travel", 2}], "left-travel", :duplicate_coordinate},
            {[left_travel: "1"], "left-travel", :invalid_options},
            {[], nil, :invalid_options},
            {:left_travel, nil, :invalid_options}
          ] do
        motion = Motion.new() |> Motion.move(left_travel: 1) |> Motion.move(targets)
        assert {:error, %Error{} = error} = Inspection.sequence(opposing(), motion, @opts)
        assert {error.operation, error.step, error.part} == {:move, 2, part}
        assert error.reason == reason or reason == :unknown_part
      end

      assert {:error, :empty_motion} = Inspection.sequence(opposing(), Motion.new(), @opts)
      assert {:error, :invalid_motion} = Inspection.sequence(opposing(), [left_travel: 1], @opts)

      same =
        Motion.new()
        |> Motion.move([left_travel: 1], name: "A")
        |> Motion.move([left_travel: 2], name: "A")

      assert {:error, :duplicate_name} = Inspection.sequence(opposing(), same, @opts)
    end

    test "joints with two coordinates need to say which one" do
      screw =
        Assembly.new(:screw)
        |> Assembly.part(:nut, Smith.box(4, 4, 2, at: {-2, -2, -10}))
        |> Assembly.part(:bolt, cube(3))
        |> Assembly.joint(:thread, on: :nut)
        |> Assembly.joint(:drive, on: :bolt)
        |> Assembly.connect(:drive, to: :thread, kind: :cylindrical, limits: [offset: {0, 9}])

      assert {:error, %Error{reason: :ambiguous_coordinate}} =
               Inspection.sequence(screw, moves([[drive: 5]]), @opts)

      # Unwrapped angles and a proportional slide make a screw.
      motion = moves([%{"drive.angle" => 720, "drive.offset" => 5}])
      report = run!(screw, motion)
      assert report.status == :passed
      assert {:ok, half} = Inspection.sequence_pose(report, phase: 1, progress: 0.5)
      assert half.pose == %{"drive.angle" => 360, "drive.offset" => 2.5}
      {:ok, {{x, y, z}, _}} = OCEx.bounds(half.models["bolt"].shape)
      for {a, b} <- [{x, 3}, {y, 0}, {z, 2.5}], do: assert_in_delta(a, b, 1.0e-6)
    end

    test "a sequence starts at the evaluated pose and phases continue from each other" do
      report = run!(opposing(), moves([[left_travel: 1], [right_travel: -2], [left_travel: 0]]))

      assert Enum.map(report.phases, & &1.from["left-travel"]) == [0, 1, 1]
      assert Enum.map(report.phases, & &1.to["left-travel"]) == [1, 1, 0]
      assert Enum.map(report.phases, & &1.from["right-travel"]) == [0, 0, -2]
      assert Enum.map(report.phases, & &1.name) == ["Phase 1", "Phase 2", "Phase 3"]
    end
  end

  describe "effort and coverage" do
    test "distant pairs are proven clear without native measurements" do
      report = run!(opposing(), moves([[left_travel: 2]]), minimum: 0.5)

      assert %{evaluations: 0, coverage: :continuous, minimum_clearance: nil} =
               check(report, 1, "base", "left")

      assert check(report, 1, "base", "left").clearance_lower_bound > 90
    end

    test "running out of evaluations is reported, and stops further work" do
      peg = Smith.box(1, 1, 1, at: {-0.5, 8.1, -0.5})
      motion = moves([[swing: 150], [swing: 20]])
      report = run!(boom(peg), motion, max_evaluations: 3)
      assert %{status: :error, reason: :evaluation_limit} = report
      assert report.analysis.evaluations <= 3
      assert report.analysis.coverage == :inconclusive
      assert %{evaluations: 0, reason: :evaluation_limit} = check(report, 2, "arm", "peg")
      assert run!(boom(peg), motion).status == :passed
    end

    test "a thin obstacle between contact samples is why sampled is not proof" do
      # A 4 mm block passes a 0.1 mm fin at 14.3 mm, between samples 10 mm apart.
      stage = Assembly.part(carriage(), :fin, Smith.box(0.1, 4, 2, at: {14.3, 0, 2}))
      contact = [contact: [block: :rail, block: :fin]]
      motion = moves([[slide: 30]])

      coarse = run!(stage, motion, contact ++ [ignore: [block: :stop], resolution: 10])
      assert %{status: :passed, coverage: :sampled} = check(coarse, 1, "block", "fin")
      assert coarse.analysis.coverage == :sampled

      assert run!(stage, motion, contact ++ [ignore: [block: :stop], resolution: 1]).status ==
               :failed
    end

    test "invalid questions are refused" do
      motion = moves([[left_travel: 1]])

      for change <- [
            [resolution: nil],
            [resolution: 0],
            [tolerance: nil],
            [minimum: -1],
            [method: :sampled],
            [max_evaluations: 0]
          ] do
        opts = Keyword.merge(@opts, change)

        assert {:error, %Smith.Error{reason: :invalid_options}} =
                 Inspection.sequence(opposing(), motion, opts)
      end

      assert {:error, :invalid_assembly} = Inspection.sequence(cube(0), motion, @opts)
    end
  end

  describe "replay" do
    test "events reproduce their measurement" do
      report = run!(opposing(), moves([[left_travel: 4, right_travel: -4]]), minimum: 4)
      assert {:ok, pose} = Inspection.sequence_pose(report, at: :first_violation)
      assert pose.pose == report.first_violation.pose
      assert {:ok, gap} = Inspection.clearance(pose.models["left"], against: pose.models["right"])
      assert_in_delta gap.measured, report.first_violation.measured, 1.0e-9

      # The posed bodies work as inputs for any other check.
      assert {:ok, %{status: :failed}} =
               Inspection.run(pose.models,
                 checks: [{:clearance, "left", "right", minimum: 4, tolerance: 0}]
               )

      assert {:error, :no_event} = Inspection.sequence_pose(report, at: :first_interference)

      for opts <- [
            [phase: 2, progress: 0],
            [phase: 1, progress: 1.1],
            [phase: 1],
            [at: 0.5],
            [at: :start]
          ] do
        assert {:error, %Smith.Error{reason: :invalid_options}} =
                 Inspection.sequence_pose(report, opts)
      end
    end

    test "a report cannot replay a different assembly" do
      report = run!(opposing(), moves([[left_travel: 1]]))
      assert {:ok, other} = Smith.evaluate(crossing())

      assert {:error, :revision_mismatch} =
               Inspection.sequence_pose(%{report | source: other}, phase: 1, progress: 0)
    end

    test "references are inspected, and uninstalled parts are not" do
      stage =
        opposing()
        |> Assembly.reference(:hand, cube(6, 0, 1))
        |> Assembly.part(:spare, cube(3), installed: false)

      report = run!(stage, moves([[left_travel: 8]]))
      assert %{first_interference: %{models: ["hand", "left"]}} = report
      refute Enum.any?(report.unchecked, &("spare" in &1.models))
      refute check(report, 1, "left", "spare")
    end

    test "reports serialize without native geometry" do
      report = run!(opposing(), moves([[left_travel: 4, right_travel: -4]]), minimum: 4)
      assert {:ok, json} = Inspection.json(report)
      json = JSON.decode!(json)
      assert %{"kind" => "sequence", "status" => "failed", "schema_version" => 1} = json
      assert %{"left-travel" => _, "right-travel" => _} = json["first_violation"]["pose"]
      refute Map.has_key?(json, "source")
      assert [%{"checks" => [_ | _]}] = json["phases"]
    end

    test "a report cannot replay a mechanism with other joints or altered parts" do
      stage = fn plane ->
        Assembly.new(:stage)
        |> Assembly.part(:base, Smith.box(1, 1, 1, at: {0, 0, -99}))
        |> slider(:a, cube(0), plane)
      end

      report = run!(stage.(Plane.yz()), moves([[a_travel: 11]]))
      # The parts start in the same place, but this joint points another way.
      assert {:ok, other} = Smith.evaluate(stage.(Plane.xy()))
      assert other.revision == report.source_revision

      assert {:error, :revision_mismatch} =
               Inspection.sequence_pose(%{report | source: other}, phase: 1, progress: 1)

      assert {:ok, swapped} = Smith.evaluate(cube(0, 5))

      entries =
        for %{key: key, result: result} = entry <- report.source.entries do
          if key == "a", do: %{entry | result: %{result | shape: swapped.shape}}, else: entry
        end

      forged = %{report | source: %{report.source | entries: entries}}

      assert {:error, :revision_mismatch} =
               Inspection.sequence_pose(forged, phase: 1, progress: 0)
    end
  end

  describe "what a report may claim" do
    defp pair(gap),
      do: bench() |> slider(:a, cube(0), Plane.yz()) |> slider(:b, cube(gap), Plane.yz())

    test "engagement is required even of parts that do not move" do
      latch = fn targets, engage ->
        Motion.new() |> Motion.move(a_travel: 4) |> Motion.move(targets, engage: engage)
      end

      # Together, or with something else moving, the cubes end 6 mm apart.
      together = [a_travel: 5, b_travel: 1]
      report = run!(pair(12), latch.(together, a: :b))
      assert %{status: :failed, reason: :not_engaged} = report
      assert %{policy: :engage, end: %{progress: 1} = event} = check(report, 2, "a", "b")
      assert_in_delta event.measured, 6, 1.0e-6

      stage = slider(pair(12), :c, cube(40), Plane.yz())
      report = run!(stage, latch.([c_travel: 3], a: :b))
      assert %{status: :failed, reason: :not_engaged} = report

      met = Motion.move(Motion.new(), [a_travel: 3, b_travel: 3], engage: [a: :b])
      assert run!(pair(2), met).status == :passed
    end

    test "only movement that cancels to rounding counts as standing still" do
      for far <- [4, 49_000] do
        stage =
          bench()
          |> slider(:a, cube(0), Plane.yz(), {0, 50_000})
          |> slider(:b, cube(1), Plane.yz(), {0, 50_000})

        report = run!(stage, moves([[a_travel: far, b_travel: far + 5.0e-10]]))
        assert %{status: :failed, first_interference: %{models: ["a", "b"]}} = report
      end

      # Something large elsewhere does not blur this pair.
      stage = Assembly.reference(pair(1), :spare, cube(30_000))
      report = run!(stage, moves([[a_travel: 4, b_travel: 4.0000000005]]))
      assert %{status: :failed, first_interference: %{models: ["a", "b"]}} = report

      oblique = Plane.new(normal: {1, 2, 3}, origin: {31, -17, 5})
      stage = bench() |> slider(:a, cube(0), oblique) |> slider(:b, cube(2), oblique)

      report =
        run!(stage, moves([[a_travel: 0.1, b_travel: 0.1], [a_travel: 7.3, b_travel: 7.3]]))

      assert %{status: :passed} = report
      assert %{models: ["a", "b"], reason: :static, phases: [1, 2]} in report.unchecked
    end

    test "a measured problem outranks an exhausted budget" do
      motion = moves([[a_travel: 11]])
      report = run!(pair(12), motion, max_evaluations: 2)
      assert %{status: :failed, reason: nil, first_interference: %{progress: 1} = event} = report
      assert_in_delta event.interference_mm3, 4, 1.0e-6
      assert report.analysis.coverage == :inconclusive

      motion = Motion.move(Motion.new(), [a_travel: 5], engage: [a: :b])
      report = run!(pair(12), motion, max_evaluations: 2)
      assert %{status: :failed, reason: :not_engaged} = report

      # With one evaluation the end was never seen, and the report must not invent it.
      report = run!(pair(12), motion, max_evaluations: 1)
      assert %{status: :error, reason: :evaluation_limit} = report
      assert check(report, 1, "a", "b").end == nil
    end

    test "the closest gap keeps every measurement, whatever the budget" do
      stage =
        bench()
        |> slider(:a, cube(0), Plane.yz())
        |> Assembly.part(:b, cube(5, 3))
        |> Assembly.part(:c, Smith.sphere(10, at: {1, 12, 12}))

      for budget <- 2..40 do
        report = run!(stage, moves([[a_travel: 10]]), max_evaluations: budget)
        assert report.analysis.evaluations <= budget
        checks = Enum.flat_map(report.phases, & &1.checks)
        assert report.analysis.evaluations == checks |> Enum.map(& &1.evaluations) |> Enum.sum()

        if report.status == :passed do
          # The cube passes the other at 1 mm, and the bound says so when no sample does.
          assert report.analysis.clearance_lower_bound <= 1
          measured = for %{minimum_clearance: %{measured: d}} <- checks, do: d
          assert report.minimum_clearance.measured == Enum.min(measured)
        end
      end

      report = run!(stage, moves([[a_travel: 10]]))
      assert %{models: ["a", "b"]} = report.minimum_clearance
      assert_in_delta report.minimum_clearance.measured, 1, 0.25
    end

    test "a phase in which everything is ignored claims nothing" do
      motion =
        Motion.new()
        |> Motion.move(a_travel: 2)
        |> Motion.move([a_travel: 15], ignore: [a: :base, a: :b])

      report = run!(pair(12), motion)
      assert [%{status: :passed, coverage: :continuous}, second] = report.phases
      assert %{status: :unchecked, coverage: :none} = second
      assert %{models: ["a", "b"], reason: :ignored, phases: [2]} in report.unchecked
      assert %{models: ["a", "base"], reason: :ignored, phases: [2]} in report.unchecked

      nothing = run!(pair(12), moves([[a_travel: 0]]))
      assert %{status: :error, reason: :no_moving_pairs, analysis: %{coverage: :none}} = nothing
    end

    defp turning(a, b, start, opts \\ []) do
      plane = opts[:plane] || Plane.xy()

      Assembly.new(:turning)
      |> Assembly.part(:a, a)
      |> Assembly.part(:b, b)
      |> Assembly.joint(:pivot, on: :b, at: plane)
      |> Assembly.joint(:turn, on: :a, at: plane)
      |> Assembly.connect(
        :turn,
        [to: :pivot] ++ Keyword.merge([kind: :revolute, angle: start], opts[:joint] || [])
      )
    end

    test "a tiny turn after a long way out is refused" do
      # The turn is rounded away 10 km out, although it brings the parts together.
      apart = 2

      result =
        Assembly.new(:far)
        |> Assembly.reference(:base, Smith.box(1, 1, 1, at: {0, 0, -9}))
        |> Assembly.part(:cart, Smith.box(2, 2, 2, at: {2, 0, 0}))
        |> Assembly.part(:stop, Smith.box(2, 2, 2, at: {0, -2, 0}))
        |> Assembly.joint(:rail, on: :base, at: Plane.yz())
        |> Assembly.joint(:drive, on: :cart, at: Plane.yz())
        |> Assembly.joint(:pin, on: :base)
        |> Assembly.joint(:hinge, on: :stop)
        |> Assembly.connect(:drive, to: :rail, kind: :linear, offset: apart)
        |> Assembly.connect(:hinge, to: :pin, kind: :revolute)
        |> Smith.Case.evaluate!()

      far = moves([[drive: 10_000_000], [drive: 0, hinge: 5.0e-11]])
      assert {:error, :numerical_failure} = Inspection.sequence(result, far, resolution: 1)

      near = moves([[drive: 100], [drive: 0, hinge: -5]])
      assert {:ok, _} = Inspection.sequence(result, near, resolution: 1)
    end

    test "an angle that stays the same is no turn, however it is written" do
      result =
        Assembly.new(:pin)
        |> Assembly.part(:base, Smith.box(1, 1, 1, at: {0, 0, -9}))
        |> Assembly.part(:pin, Smith.box(1, 1, 1))
        |> Assembly.joint(:bore, on: :base)
        |> Assembly.joint(:pin, on: :pin)
        |> Assembly.connect(:pin, to: :bore, kind: :cylindrical)
        |> Smith.Case.evaluate!()

      for angle <- [0, 0.0] do
        motion = moves([%{"pin.offset" => 30_000, "pin.angle" => angle}])

        assert {:ok, %{status: :passed}} = Inspection.sequence(result, motion, resolution: 1)
      end
    end

    test "numbers so large that rounding moves a part are refused" do
      huge = 10_000_000_000_000_002
      ball = &Smith.sphere(1, at: &1)
      wheel = &turning(ball.({100, 0, 0}), ball.({24, -97, 0}), &1)

      refused =
        &assert({:error, :numerical_failure} = Inspection.sequence(&1, moves([&2]), @opts))

      for {start, target} <- [{huge, huge + 1}, {0, huge}, {huge, 0}] do
        refused.(wheel.(start), turn: target)
      end

      # Too large for a float, so a connection would not take it either.
      assert {:error, %{part: "turn", option: {:invalid, :turn}}} =
               Inspection.sequence(wheel.(0), moves([[turn: 10 ** 400]]), @opts)

      # A hundred turns are nothing special. The balls meet in each of them.
      assert run!(wheel.(0), moves([[turn: 36_000]]), resolution: 5).status == :failed

      # The angle that nobody mentions counts too, and so does the distance to the axis.
      screw = [joint: [kind: :cylindrical, angle: huge]]

      refused.(turning(ball.({100, 0, 0}), ball.({20.79, -97.81, 5}), 0, screw), [
        {"turn.offset", 5}
      ])

      refused.(turning(cube(900_000), cube(900_000, 2), 900_000), turn: 900_000.0000000001)

      # Turns below 1e-12 radians are dropped when a part is placed.
      refused.(turning(cube(10_000_000, 2.000006), cube(10_000_000), 0), turn: -5.0e-11)

      assert run!(turning(cube(20_000), cube(20_000, 5), 0), moves([[turn: -0.001]])).status ==
               :passed

      far = Plane.yz(origin: {0, 1.0e14, 0})
      stage = bench() |> slider(:a, cube(0), far) |> slider(:b, cube(2), far)
      refused.(stage, a_travel: -1)
    end

    test "a nearly parallel X direction gives a rigid joint or no plane" do
      ball = Smith.sphere(0.1, at: {1000, 0, 0})

      for off <- [1.0e-6, 1.0e-9, 1.0e-11] do
        plane = Plane.new(normal: {1, 1, 1}, x_direction: {100, 100, 100 + 100 * off})
        report = run!(turning(ball, ball, 0, plane: plane), moves([[turn: 0.001]]))
        assert %{status: :failed, first_interference: %{progress: 0}} = report
        assert {:ok, %{u: {a, b, c}, n: {x, y, z}}} = Plane.frame(plane)
        assert abs(a * x + b * y + c * z) < 1.0e-15
      end

      # Here the two directions agree to the last digit, whatever their lengths.
      plane = Plane.new(normal: {1, 1, 1.0e-11}, x_direction: {10000, 10000, 1.0e-7})
      assert {:error, :invalid_plane} = Plane.normal(plane)
    end

    test "malformed names and targets are tagged errors" do
      for targets <- [
            [{:a_travel, 5} | :tail],
            [{[:a_travel | :tail], 1}],
            ~D[2026-12-30],
            %{nil => 1},
            [a_travel: nil]
          ] do
        assert {:error, %Error{operation: :move, step: 1}} =
                 Inspection.sequence(pair(12), Motion.move(Motion.new(), targets), @opts)
      end

      for pairs <- [[{[:a | :tail], :b}], [{:a, :b} | :tail], [{:a, 1}], %{a: :b}] do
        opts = @opts ++ [contact: pairs]
        assert {:error, reason} = Inspection.sequence(pair(12), moves([[a_travel: 1]]), opts)
        assert reason in [:unknown_part, :invalid_pair]
      end
    end
  end
end
