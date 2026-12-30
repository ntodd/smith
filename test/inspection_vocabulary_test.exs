defmodule Smith.InspectionVocabularyTest do
  # OCEx serializes kernel calls, so running this beside other geometry tests
  # only spends its timeouts, and theirs, waiting for each other.
  use ExUnit.Case, async: false
  use ExUnitProperties
  alias Smith.{Assembly, Error, Inspection, Motion}

  @events [
    :minimum_clearance,
    :first_contact,
    :first_interference,
    :first_violation,
    :maximum_interference
  ]

  defp cube(x), do: Smith.box(2, 2, 2, at: {x, 0, 0})

  # A 10 mm arm, 1 mm wide, that turns about Z past a post at `degrees`.
  defp arm, do: Smith.box(10, 1, 1, at: {0, -0.5, 0})
  defp turn(degrees), do: [axis: {0, 0, 1}, origin: {0, 0, 0}, angle: degrees]

  defp post(degrees) do
    radians = degrees * :math.pi() / 180
    Smith.box(1, 1, 1, at: {8 * :math.cos(radians) - 0.5, 8 * :math.sin(radians) - 0.5, 0})
  end

  # A cart that runs 10 mm along a rail, to a stop 8 mm away.
  defp rail(gap \\ 8) do
    Assembly.new(:rail)
    |> Assembly.part(:cart, Smith.box(2, 2, 2))
    |> Assembly.part(:stop, Smith.box(2, 2, 2, at: {2 + gap, 0, 0}))
    |> Assembly.reference(:track, Smith.box(20, 1, 1, at: {0, 0, -50}))
    |> Assembly.joint(:axis, on: :track, at: Smith.Plane.yz())
    |> Assembly.joint(:drive, on: :cart, at: Smith.Plane.yz())
    |> Assembly.connect(:drive, to: :axis, kind: :linear)
  end

  defp sequence(assembly, target, opts \\ []) do
    motion = Motion.new() |> Motion.move(drive: target)
    Inspection.sequence(assembly, motion, Keyword.merge([resolution: 0.25], opts))
  end

  describe "resolution is a distance in mm" do
    test "for turns as well as slides" do
      # The far corner of the arm moves about 0.175 mm per degree.
      radius = :math.sqrt(100 + 0.25)
      step = 1.5 / (radius * :math.pi() / 180)

      {:ok, travel} =
        Inspection.travel(
          arm(),
          turn(90) ++ [against: post(180), resolution: 1.5, method: :sampled]
        )

      assert travel.analysis.resolution == 1.5
      # Both ends, and no two poses farther apart than 1.5 mm.
      assert travel.analysis.evaluations == ceil(90 / step) + 1
    end

    test "so the same number means the same thing in a travel and a sequence" do
      opts = [minimum: 0.5, resolution: 0.1]
      {:ok, wide} = Inspection.travel(arm(), turn(60) ++ [against: post(100)] ++ opts)
      {:ok, fine} = Inspection.travel(arm(), turn(60) ++ [against: post(100), resolution: 0.01])

      assert wide.status == :passed and fine.status == :passed
      # Observed and proven gaps agree to the resolution that was asked for.
      for {t, resolution} <- [{wide, 0.1}, {fine, 0.01}] do
        spread = t.minimum_clearance.measured - t.analysis.clearance_lower_bound
        assert spread >= -1.0e-9 and spread <= resolution + 1.0e-6
      end
    end

    test "scales with the size of a turning part, not with its angle" do
      long = Smith.box(100, 1, 1, at: {0, -0.5, 0})
      far = Smith.box(1, 1, 1, at: {0, 0, 50})
      opts = turn(10) ++ [against: far, resolution: 1, method: :sampled]
      {:ok, short} = Inspection.travel(arm(), opts)
      {:ok, long} = Inspection.travel(long, opts)
      assert short.analysis.evaluations == 3
      assert long.analysis.evaluations == 19
    end

    test "a stop locates to its own tolerance without one" do
      # The upper edge of the arm meets the near corner of the post.
      corner = 8 / :math.sqrt(2)
      {x, y} = {corner + 0.5, corner - 0.5}
      radians = :math.atan2(y, x) - :math.asin(0.5 / :math.sqrt(x * x + y * y))
      expected = radians * 180 / :math.pi()
      stop = [{:first_contact, :arm, :post, turn(60) ++ [expected: expected, tolerance: 1]}]
      {:ok, report} = Inspection.run(%{arm: arm(), post: post(45)}, checks: stop)
      assert [%{status: :passed, unit: :degrees} = check] = report.checks
      # The default step is half the tolerance, in degrees here.
      assert_in_delta check.analysis.resolution, 0.5 * 0.175, 0.01
    end
  end

  test "tolerance defaults to the rounding margin of one kernel" do
    # 0.3 has no exact binary form, so an exact comparison would be a coin toss.
    slide = [direction: {0, 1, 0}, distance: 3, minimum: 0.3, resolution: 0.1]
    against = Smith.box(2, 20, 2, at: {2.3, 0, 0})
    {:ok, travel} = Inspection.travel(Smith.box(2, 2, 2), slide ++ [against: against])
    assert travel.tolerance == 1.0e-6
    assert travel.status == :passed

    {:ok, report} = sequence(rail(), 4)
    assert report.tolerance == 1.0e-6

    {:ok, checked} =
      Inspection.run(%{a: cube(0), b: against}, checks: [{:travel, :a, [:b], slide}])

    assert [%{status: :passed, tolerance: 1.0e-6}] = checked.checks
  end

  describe "against" do
    test "names the other body of a clearance" do
      assert {:ok, %{measured: gap, interference_mm3: +0.0}} =
               Inspection.clearance(cube(0), against: cube(2.5))

      assert_in_delta gap, 0.5, 1.0e-6

      assert {:error, %Error{operation: :clearance, option: {:missing, :against}}} =
               Inspection.clearance(cube(0), [])

      assert {:error, %Error{operation: :clearance, option: {:unknown, :minimum}}} =
               Inspection.clearance(cube(0), against: cube(3), minimum: 1)
    end

    test "takes one obstacle without a list" do
      slide = [direction: {1, 0, 0}, distance: 5, resolution: 0.25]
      {:ok, block} = Smith.evaluate(cube(9))
      {:ok, listed} = Inspection.travel(cube(0), slide ++ [against: [block]])

      for one <- [block, cube(9)] do
        {:ok, travel} = Inspection.travel(cube(0), slide ++ [against: one])
        assert travel.minimum_clearance == listed.minimum_clearance
        assert Map.keys(travel.obstacles) == ["1"]
      end
    end

    test "takes one member of an assembly without a list" do
      opts = [joint: :drive, offset: {0, 5}, resolution: 0.25]

      for one <- [:stop, "stop"] do
        assert {:ok, travel} = Inspection.travel(rail(), opts ++ [against: one])
        assert_in_delta travel.minimum_clearance.measured, 3, 1.0e-6
        assert Map.keys(travel.obstacles) == ["stop"]
      end
    end
  end

  test "against passes on a recipe that cannot be built, and rejects what is no body" do
    slide = [direction: {1, 0, 0}, distance: 5, resolution: 1]
    broken = {:error, :not_ready}

    for call <- [&Inspection.clearance(cube(0), &1), &Inspection.travel(cube(0), slide ++ &1)] do
      {:ok, result} = Smith.evaluate(cube(9))
      assert {:ok, _} = call.(against: {:ok, result})
      assert {:error, :not_ready} = call.(against: broken)
      assert {:error, _} = call.(against: Smith.Plane.xy())
      assert {:error, _} = call.(against: nil)
    end

    assert {:error, %Error{option: {:invalid, :against}}} =
             Inspection.travel(rail(),
               joint: :drive,
               offset: {0, 5},
               against: nil,
               resolution: 1
             )
  end

  test "a travel check takes one obstacle or several" do
    models = %{a: cube(0), b: cube(9), c: cube(12)}
    slide = [direction: {1, 0, 0}, distance: 5, resolution: 1]
    checks = [{:travel, :a, :b, slide}, {:travel, :a, [:b, :c], slide}, {:travel, :a, :d, slide}]
    {:ok, report} = Inspection.run(models, checks: checks)
    assert [%{models: ["a", "b"]}, %{models: ["a", "b", "c"]}, unknown] = report.checks
    assert unknown.status == :error
  end

  describe "a contact check that runs out of evaluations" do
    defp stop(opts) do
      check = [direction: {1, 0, 0}, distance: 10, expected: 7, tolerance: 0.1] ++ opts

      {:ok, report} =
        Inspection.run(%{a: cube(0), b: cube(9)}, checks: [{:first_contact, :a, :b, check}])

      hd(report.checks)
    end

    test "says so if the evidence does not decide" do
      assert %{status: :passed} = stop([])
      assert %{status: :error, reason: :evaluation_limit} = stop(max_evaluations: 3)

      assert %{status: :error, reason: :evaluation_limit} =
               stop(max_evaluations: 3, method: :sampled)
    end

    test "fails once the window for contact is proven clear" do
      late = [direction: {1, 0, 0}, distance: 20, expected: 3, tolerance: 0.1, resolution: 0.1]
      checks = [{:first_contact, :a, :b, late ++ [max_evaluations: 3]}]
      {:ok, report} = Inspection.run(%{a: cube(0), b: cube(15)}, checks: checks)
      assert [%{status: :failed, reason: :no_contact} = check] = report.checks
      assert check.analysis.possible_contact_from > 3.1
    end

    test "fails if the whole path is proven clear, whatever the budget" do
      past = [direction: {1, 0, 0}, distance: 10, expected: 5, tolerance: 0.1]
      checks = [{:first_contact, :a, :b, past ++ [resolution: 0.1, max_evaluations: 2]}]
      beside = Smith.box(2, 2, 2, at: {5, 5, 0})
      {:ok, report} = Inspection.run(%{a: cube(0), b: beside}, checks: checks)
      assert [%{status: :failed, reason: :no_contact} = check] = report.checks
      assert check.analysis.clearance_lower_bound > 2.9
    end

    test "depends on the budget only if it was used up" do
      wide = [direction: {1, 0, 0}, distance: 8, expected: 8, tolerance: 0.1, resolution: 8]

      for budget <- [2, 3, 100] do
        checks = [{:first_contact, :a, :b, wide ++ [max_evaluations: budget]}]
        {:ok, report} = Inspection.run(%{a: cube(0), b: cube(10)}, checks: checks)
        assert [%{status: :error, reason: :inconclusive_contact} = check] = report.checks
        assert check.analysis.evaluations == 2
        refute check.analysis.exhausted
      end
    end

    test "still fails where contact was seen too early" do
      early = [expected: 9.9, tolerance: 0.05, max_evaluations: 3]
      slide = [direction: {1, 0, 0}, distance: 9.5]
      checks = [{:first_contact, :a, :b, slide ++ early}]
      {:ok, report} = Inspection.run(%{a: cube(0), b: cube(9)}, checks: checks)
      assert [%{status: :failed, reason: :unexpected_contact}] = report.checks
    end
  end

  describe "events" do
    # The cart overlaps the stop from 8 mm on.
    property "agree between a travel and the same movement as a sequence" do
      check all(
              kind <- member_of([:offset, :angle]),
              gap <- integer(1..8),
              share <- integer(2..20),
              minimum <- member_of([0, 0.3]),
              max_runs: 20
            ) do
        {assembly, coordinate, finish} =
          case kind do
            :offset -> {rail(gap), "drive", gap * share / 10}
            :angle -> {hinge(20 + 5 * gap), "drive", 6 * share}
          end

        opts = [minimum: minimum, resolution: 0.05]
        travel = [{:joint, :drive}, {kind, {0, finish}}, {:against, :stop} | opts]
        {:ok, travel} = Inspection.travel(assembly, travel)
        {:ok, sequence} = sequence(assembly, finish, opts)
        assert travel.status == sequence.status

        for name <- @events do
          a = travel[name]
          b = sequence[name]
          assert is_nil(a) == is_nil(b), "#{name}: #{inspect({a, b})}"

          # Both found the event within one step of the exact place, on either side.
          if a do
            step = 0.05 / travel.motion.speed
            assert_in_delta b.pose[coordinate], b.progress * finish, 1.0e-6

            if name in [:first_contact, :first_interference, :first_violation],
              do: assert_in_delta(a.at, b.pose[coordinate], 2 * step + 1.0e-6)
          end
        end

        assert_in_delta travel.minimum_clearance.measured,
                        sequence.minimum_clearance.measured,
                        0.05 + 1.0e-6
      end
    end

    defp hinge(degrees) do
      Assembly.new(:hinge)
      |> Assembly.part(:arm, arm())
      |> Assembly.part(:stop, post(degrees))
      |> Assembly.reference(:track, Smith.box(1, 1, 1, at: {0, 0, -50}))
      |> Assembly.joint(:axis, on: :track)
      |> Assembly.joint(:drive, on: :arm)
      |> Assembly.connect(:drive, to: :axis, kind: :revolute)
    end

    defp reports(target) do
      slide = [joint: :drive, offset: {0, target}, against: :stop, resolution: 0.25]
      {:ok, travel} = Inspection.travel(rail(), slide)
      {:ok, sequence} = sequence(rail(), target)
      {travel, sequence}
    end

    test "have the same names in a travel and a sequence" do
      {travel, sequence} = reports(10)

      for name <- @events do
        assert %{measured: gap, interference_mm3: volume, point_a: _} = travel[name]
        assert %{phase: 1, models: ["cart", "stop"], pose: pose} = sequence[name]
        assert_in_delta sequence[name].measured, gap, 1.0e-6
        assert_in_delta sequence[name].interference_mm3, volume, 1.0e-6
        assert_in_delta pose["drive"], travel[name].at, 1.0e-6
      end

      refute Map.has_key?(sequence, :closest)
      assert_in_delta sequence.maximum_interference.interference_mm3, 8, 1.0e-6
    end

    test "are replayed by the same names" do
      {travel, sequence} = reports(10)

      for name <- @events do
        assert {:ok, a} = Inspection.travel_pose(travel, at: name)
        assert {:ok, b} = Inspection.sequence_pose(sequence, at: name)
        {:ok, {{x, _, _}, _}} = OCEx.bounds(a.moving.shape)
        {:ok, {{y, _, _}, _}} = OCEx.bounds(b.models["cart"].shape)
        assert_in_delta x, y, 1.0e-6
      end
    end

    test "that did not happen have the same answer" do
      {travel, sequence} = reports(5)

      for name <- @events -- [:minimum_clearance] do
        assert {:error, :no_event} = Inspection.travel_pose(travel, at: name)
        assert {:error, :no_event} = Inspection.sequence_pose(sequence, at: name)
      end

      assert {:error, :no_event} = Inspection.interference(travel, at: :first_interference)
      assert travel.maximum_interference == nil
      assert sequence.maximum_interference == nil
    end

    test "keep an overlap within the volume tolerance, which is no interference" do
      # 0.001 mm deep over 4 mm² is 0.004 mm³.
      opts = [resolution: 0.25, volume_tolerance: 0.01]
      slide = [joint: :drive, offset: {0, 8.001}, against: :stop, method: :sampled] ++ opts
      {:ok, travel} = Inspection.travel(rail(), slide)
      {:ok, sequence} = sequence(rail(), 8.001, [contact: [cart: :stop]] ++ opts)

      for report <- [travel, sequence] do
        assert report.status == :passed and report.first_interference == nil
        assert_in_delta report.maximum_interference.interference_mm3, 0.004, 1.0e-6
      end
    end

    test "contact counts only between parts that should stay apart" do
      # The cart starts 0 mm from the stop: contact is allowed, so it is no event.
      touching = [contact: [cart: :stop]]
      {:ok, allowed} = sequence(rail(0), -5, touching)
      assert allowed.status == :passed and allowed.first_contact == nil

      {:ok, report} = sequence(rail(0), -5)
      assert %{phase: 1, progress: 0} = report.first_contact
    end
  end

  describe "progress and position" do
    test "at is a position on the path and progress a share of it" do
      slide = [direction: {1, 0, 0}, distance: 8, against: cube(20), resolution: 1]
      {:ok, travel} = Inspection.travel(cube(0), slide)
      assert {:ok, %{at: 2.0, progress: 0.25} = a} = Inspection.travel_pose(travel, at: 2.0)

      assert {:ok, %{at: 2.0, progress: 0.25} = b} =
               Inspection.travel_pose(travel, progress: 0.25)

      assert a.moving.revision == b.moving.revision
      assert {:ok, _} = Inspection.interference(travel, progress: 1)

      {:ok, turning} =
        Inspection.travel(arm(), turn(-90) ++ [against: post(180), resolution: 1])

      assert {:ok, %{at: 45.0}} = Inspection.travel_pose(turning, progress: 0.5)
    end

    test "a phase has no single unit, so it takes progress" do
      {:ok, report} = sequence(rail(), 4)
      assert %{progress: 1} = report.minimum_clearance
      refute Map.has_key?(report.minimum_clearance, :at)

      assert {:ok, %{phase: 1, progress: 0.5, pose: %{"drive" => 2.0}}} =
               Inspection.sequence_pose(report, phase: 1, progress: 0.5)

      for {opts, option} <- [
            {[phase: 1, at: 0.5], {:invalid, :at}},
            {[at: 0.5], {:invalid, :at}},
            {[phase: 1], {:missing, :progress}},
            {[progress: 0.5], {:missing, :phase}},
            {[phase: 1, progress: 2], {:invalid, :progress}},
            {[phase: 2, progress: 1], {:invalid, :phase}},
            {[at: :first_violation, phase: 1], {:conflict, :phase}},
            {[at: :first_violation, progress: 1], {:conflict, :progress}},
            {[at: :closest], {:invalid, :at}},
            {[], {:missing, :at}}
          ] do
        assert {:error, %Error{operation: :sequence_pose, option: ^option}} =
                 Inspection.sequence_pose(report, opts)
      end
    end

    test "a travel takes one or the other" do
      slide = [direction: {1, 0, 0}, distance: 8, against: cube(20), resolution: 1]
      {:ok, travel} = Inspection.travel(cube(0), slide)

      for {opts, option} <- [
            {[], {:missing, :at}},
            {[at: 1, progress: 0.5], {:conflict, :progress}},
            {[progress: 1.5], {:invalid, :progress}},
            {[progress: :half], {:invalid, :progress}},
            {[at: 9], {:invalid, :at}}
          ] do
        assert {:error, %Error{operation: :travel_pose, option: ^option}} =
                 Inspection.travel_pose(travel, opts)
      end
    end
  end

  test "the resolution of a report asks the same question again" do
    # Here length / (resolution / speed) comes out a hair above 20.
    stop = [axis: {0, 0, 1}, origin: {0, 0, 0}, angle: 30, expected: 15, tolerance: 3]
    limits = [method: :sampled, max_evaluations: 21]
    models = %{bar: Smith.box(23, 1, 1), post: Smith.box(1, 1, 1, at: {0, 50, 0})}
    check = &Inspection.run(models, checks: [{:first_contact, :bar, :post, stop ++ limits ++ &1}])

    {:ok, %{checks: [first]}} = check.([])
    {:ok, %{checks: [again]}} = check.(resolution: first.analysis.resolution)
    assert first.analysis.evaluations == 21
    assert again.analysis == first.analysis
  end

  test "a sequence says when its smallest gap is only an estimate" do
    # Passes 3 mm beside the stop. Boxes prove that; two measurements do not find it.
    beside =
      Assembly.new(:beside)
      |> Assembly.part(:cart, cube(0))
      |> Assembly.part(:stop, Smith.box(2, 2, 2, at: {5, 5, 0}))
      |> Assembly.reference(:track, Smith.box(20, 1, 1, at: {0, 0, -50}))
      |> Assembly.joint(:axis, on: :track, at: Smith.Plane.yz())
      |> Assembly.joint(:drive, on: :cart, at: Smith.Plane.yz())
      |> Assembly.connect(:drive, to: :axis, kind: :linear)

    for {budget, exhausted} <- [{1, true}, {2, true}, {200, false}] do
      {:ok, report} = sequence(beside, 10, resolution: 0.1, max_evaluations: budget)
      assert %{status: :passed, analysis: %{exhausted: ^exhausted}} = report
      if not exhausted, do: assert_in_delta(report.minimum_clearance.measured, 3, 0.1)
    end
  end

  test "a resolution too fine for any budget is a budget problem" do
    slide = [direction: {1, 0, 0}, distance: 8, resolution: 1.0e-320, max_evaluations: 50]

    for method <- [:sampled, :adaptive] do
      {:ok, travel} = Inspection.travel(cube(0), slide ++ [method: method, against: cube(1)])
      assert %{status: :failed, first_interference: %{at: 0}} = travel
    end

    clear = slide ++ [method: :sampled, against: cube(12)]
    assert {:ok, %{status: :error, reason: :evaluation_limit}} = Inspection.travel(cube(0), clear)
  end

  test "rounding a resolution never takes more poses than the budget" do
    for resolution <- [0.333333333333333, 1 / 3, 0.33333333333333337], budget <- 26..29 do
      {:ok, travel} =
        Inspection.travel(cube(0),
          against: cube(30),
          direction: {1, 0, 0},
          distance: 9,
          method: :sampled,
          resolution: resolution,
          max_evaluations: budget
        )

      assert travel.analysis.evaluations <= budget
      assert travel.analysis.exhausted == budget < 28
    end
  end

  test "an edited event does not replay as another one" do
    slide = [direction: {1, 0, 0}, distance: 12, resolution: 0.5]
    against = %{near: cube(6), far: cube(12)}
    {:ok, travel} = Inspection.travel(cube(0), slide ++ [against: against])
    near = ["near", :first_contact]
    swapped = put_in(travel.obstacles, travel.obstacles |> put_in(near ++ [:against], "far"))
    empty = put_in(travel.obstacles, travel.obstacles |> put_in(near, %{}))

    for edited <- [swapped, empty] do
      assert {:error, %Error{option: {:invalid, :at}}} =
               Inspection.travel_pose(edited, against: :near, at: :first_contact)
    end

    # The same without naming the obstacle.
    swapped = put_in(travel.first_contact.against, "far")

    assert {:error, %Error{option: {:invalid, :at}}} =
             Inspection.travel_pose(swapped, at: :first_contact)

    {:ok, report} = sequence(rail(), 10)
    {:ok, posed} = Inspection.sequence_pose(%{report | coordinates: []}, at: :first_contact)
    {:ok, {{x, _, _}, _}} = OCEx.bounds(posed.models["cart"].shape)
    assert_in_delta x, posed.pose["drive"], 1.0e-6
    moved = update_in(report.phases, fn [phase] -> [put_in(phase.to["drive"], 20)] end)

    assert {:error, %Error{option: {:invalid, :at}}} =
             Inspection.sequence_pose(moved, at: :maximum_interference)
  end

  test "a measured collision fails a travel that ran out of evaluations, as in a sequence" do
    opts = [resolution: 0.001, max_evaluations: 4]
    slide = [joint: :drive, offset: {0, 10}, against: :stop]
    {:ok, travel} = Inspection.travel(rail(), slide ++ opts)
    {:ok, sequence} = sequence(rail(), 10, Keyword.delete(opts, :resolution))

    for report <- [travel, sequence] do
      assert %{status: :failed, reason: nil} = report
      assert report.analysis.coverage == :inconclusive
      assert report.first_violation.interference_mm3 > 0
      # The status no longer says so, but more could be found.
      assert report.analysis.exhausted
    end

    # Without a collision the missing evidence is still an error.
    clear = [joint: :drive, offset: {0, 5}, against: :stop]

    assert {:ok, %{status: :error, reason: :evaluation_limit}} =
             Inspection.travel(rail(), clear ++ [resolution: 0.1, max_evaluations: 1])
  end

  test "reports keep the vocabulary in JSON" do
    {:ok, report} = sequence(rail(), 10)
    {:ok, json} = Inspection.json(report)
    decoded = JSON.decode!(json)

    assert %{"progress" => 1, "phase" => 1, "models" => ["cart", "stop"]} =
             decoded["maximum_interference"]

    refute Map.has_key?(decoded, "closest")
  end
end
