defmodule Smith.JointTravelPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Assembly, Inspection, Plane}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  # Three full native assembly solves per case can exceed 60 s on shared CI runners.
  @tag timeout: 300_000
  property "off-grid cylindrical poses match a fresh solve with either side grounded" do
    check all(
            owners <- member_of([{:runner, :plate}, {:plate, :runner}]),
            {coordinate, from, to} <- member_of([{:offset, 8, 3}, {:angle, 85, -35}]),
            tilt <- integer(15..75),
            tenth <- integer(1..4),
            max_runs: @runs
          ) do
      initial = [angle: 101, offset: 9]
      assert {:ok, snapshot} = Smith.evaluate(mechanism(owners, tilt, initial))

      # Only sample the endpoints. Neither replay position is a stored observation.
      opts = [
        joint: "stage/drive",
        against: ["stage/plate"],
        method: :sampled,
        resolution: from - to,
        tolerance: 1.0e-6
      ]

      assert {:ok, travel} = Inspection.travel(snapshot, [{coordinate, {from, to}} | opts])
      assert travel.status == :failed

      for fraction <- [tenth / 10, 1 - tenth / 10] do
        at = fraction * (from - to)
        values = Keyword.put(initial, coordinate, from - at)
        assert {:ok, fresh} = Smith.evaluate(mechanism(owners, tilt, values))
        assert {:ok, pose} = Inspection.travel_pose(travel, at: at, against: "stage/plate")
        assert {:ok, solids} = OCEx.solids(pose.moving.shape)
        assert [shoe, runner, probe] = Enum.sort_by(solids, &volume/1)

        assert {:ok, plate} = Assembly.fetch(fresh, "stage/plate")
        assert {:ok, sensor} = Assembly.fetch(fresh, "follower/probe")
        assert {:ok, body} = Assembly.fetch(fresh, "stage/runner")
        assert {:ok, foot} = Assembly.fetch(fresh, "follower/shoe")
        assert_geometry(shoe, foot.shape)
        assert_geometry(runner, body.shape)
        assert_geometry(probe, sensor.shape)
        assert_geometry(pose.obstacle.shape, plate.shape)

        # Only the tilted reference cuts the plate. Its footprint changes with either coordinate.
        assert {:ok, cut} = OCEx.common(sensor.shape, plate.shape)
        assert volume(cut) > 0
        assert_geometry(pose.intersection.shape, cut)
      end
    end
  end

  defp mechanism({source, target}, tilt, values) do
    stage =
      Assembly.new(:stage)
      |> Assembly.part(:plate, Smith.box(36, 36, 1, at: {-18, -18, -0.5}))
      |> Assembly.part(:runner, Smith.box(2, 3, 1, at: {1, 1, 0}))
      |> Assembly.joint(:drive, on: source)
      |> Assembly.joint(:axis, on: target)
      |> Assembly.joint(:mount, on: :plate)
      |> Assembly.joint(:link, on: :runner, at: Plane.xy(origin: {5, 2, 0}))
      |> Assembly.connect(:drive, [to: :axis, kind: :cylindrical] ++ values)

    follower =
      Assembly.new(:follower)
      |> Assembly.part(:shoe, Smith.box(1, 1, 1))
      |> Assembly.reference(:probe, Smith.box(1, 2, 24, at: {3, -1, -12}),
        rotation: {{1, 0, 0}, 17}
      )
      |> Assembly.joint(:pin, on: :shoe)

    Assembly.new(:fixture)
    |> Assembly.part(:base, Smith.box(1, 1, 1),
      position: {7, 11, 13},
      rotation: {{1, 2, 0}, tilt}
    )
    |> Assembly.subassembly(:stage, stage)
    |> Assembly.subassembly(:follower, follower)
    |> Assembly.joint(:socket, on: :base)
    |> Assembly.connect("follower/pin", to: "stage/link")
    |> Assembly.connect("stage/mount", to: :socket)
  end

  defp volume(shape) do
    assert {:ok, value} = OCEx.volume(shape)
    value
  end

  defp assert_geometry(actual, expected) do
    assert_in_delta volume(actual), volume(expected), 1.0e-6
    assert {:ok, {low, high}} = OCEx.bounds(actual)
    assert {:ok, {min, max}} = OCEx.bounds(expected)

    for {a, b} <- [{low, min}, {high, max}], i <- 0..2 do
      assert_in_delta elem(a, i), elem(b, i), 1.0e-6
    end
  end
end
