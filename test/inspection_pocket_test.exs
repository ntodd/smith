defmodule Smith.InspectionPocketTest do
  # Each adaptive path acquires OCEx's process-wide lock for many poses.
  use ExUnit.Case, async: false
  alias Smith.Inspection

  @verify [minimum: 0.25, tolerance: 1.0e-6, resolution: 0.25]
  @opts [clearance: 0.5, minimum_floor: 2.5, minimum_wall: 4]

  defp stock, do: Smith.box(18, 18, 10)
  defp tool, do: Smith.box(4, 4, 3, at: {7, 7, 3})

  test "the checked result, actual removal and unbounded cutter are different solids" do
    assert {:ok, report} = Inspection.pocket(stock(), tool(), @opts ++ @verify)
    assert report.status == :passed
    assert report.violations == []
    assert_in_delta report.minimum_floor, 2.5, 1.0e-6
    assert_in_delta report.minimum_wall, 6.5, 1.0e-6
    assert_in_delta report.minimum_clearance, 0.5, 1.0e-6
    assert_in_delta report.distance, 7.5, 1.0e-5
    assert {:ok, modeled} = Smith.evaluate(Smith.pocket(stock(), tool(), @opts))
    assert {:ok, v} = OCEx.volume(modeled.shape)
    assert_in_delta report.removed_volume_mm3, 18 * 18 * 10 - v, 1.0e-5
    assert {:ok, extra} = OCEx.cut(report.result.shape, modeled.shape)
    assert {:ok, missing} = OCEx.cut(modeled.shape, report.result.shape)

    for shape <- [extra, missing] do
      assert {:ok, loss} = OCEx.volume(shape)
      assert_in_delta loss, 0, 1.0e-7
    end

    assert {:ok, {_, {_, _, top}}} = OCEx.bounds(report.removed.shape)
    assert_in_delta top, 10, 1.0e-6
    assert {:ok, {_, {_, _, beyond}}} = OCEx.bounds(report.envelope.shape)
    assert beyond > 13
    travel = Map.fetch!(report.travel, "tool")
    assert travel.analysis.coverage == :continuous
    assert travel.compliant_travel == report.distance
    assert travel.analysis.clearance_lower_bound >= 0.25 - 1.0e-6
    assert {:ok, pose} = Inspection.travel_pose(travel, at: 2)
    assert {:ok, {_, _, z}} = OCEx.center_of_mass(pose.moving.shape)
    assert_in_delta z, 6.5, 1.0e-6
  end

  test "reports every failed stock requirement and only actual protected loss" do
    keep = %{web: Smith.box(1, 2, 4, at: {10, 8, 8}), spare: Smith.box(1, 1, 2, at: {7, 8, 11})}

    opts = [
      minimum_floor: 4,
      minimum_wall: 8,
      protected: keep,
      method: :sampled,
      resolution: 2,
      tolerance: 0
    ]

    assert {:ok, report} = Inspection.pocket(stock(), tool(), opts)
    assert report.status == :failed

    assert Enum.sort(report.violations) == [
             :insufficient_floor,
             :insufficient_wall,
             :protected_interference
           ]

    assert_in_delta report.protected["web"], 4, 1.0e-6
    assert report.protected["spare"] == 0
    assert_in_delta report.removed_volume_mm3, 4 * 4 * 7, 1.0e-6
    assert_in_delta report.minimum_clearance, 0, 1.0e-6
  end

  test "an observed clearance below the travel requirement fails even when the stock is adequate" do
    opts = Keyword.put(@verify, :minimum, 0.51)
    assert {:ok, report} = Inspection.pocket(stock(), tool(), @opts ++ opts)
    assert report.status == :failed
    assert report.travel["tool"].first_violation.at == 0
    assert :insufficient_clearance in report.violations
  end

  test "zero clearance or budget exhaustion cannot silently certify withdrawal" do
    assert {:ok, report} = Inspection.pocket(stock(), tool(), resolution: 1, tolerance: 0)
    assert report.status == :error
    assert report.travel["tool"].reason == :inconclusive_travel

    assert {:ok, limited} =
             Inspection.pocket(stock(), tool(), @opts ++ @verify ++ [max_evaluations: 1])

    assert limited.status == :error
    assert limited.travel["tool"].reason == :evaluation_limit
    assert limited.travel["tool"].compliant_travel == nil
  end

  test "a wider tool's side exit gives a second tool more gap than its own allowance" do
    tools = %{
      head: Smith.box(3, 4, 4, at: {3, 7, 3}),
      tab: Smith.box(1, 2, 2, at: {8, 8, 4})
    }

    options = [opening: Smith.Plane.yz(x: 18), clearance: %{head: 0.5, tab: 0}]
    assert {:ok, block} = Smith.evaluate(Smith.pocket(stock(), tools, options))
    assert {:ok, report} = Inspection.pocket(stock(), tools, options ++ @verify)
    assert report.status == :passed
    assert_in_delta report.minimum_clearance, 0.5, 1.0e-6
    assert_in_delta report.distance, 15.5, 1.0e-5

    for {name, gap} <- [head: 0.5, tab: 1.5] do
      observed = Map.fetch!(report.travel, to_string(name))
      opts = [direction: {1, 0, 0}, distance: report.distance, against: [block]] ++ @verify
      assert {:ok, independent} = Inspection.travel(Map.fetch!(tools, name), opts)
      assert independent.analysis.coverage == :continuous
      assert_in_delta independent.minimum_clearance.measured, gap, 1.0e-6
      assert_in_delta observed.minimum_clearance.measured, gap, 1.0e-6
    end

    assert {:ok, pose} = Inspection.travel_pose(report.travel["tab"], at: 3)
    assert {:ok, {x, y, z}} = OCEx.center_of_mass(pose.moving.shape)
    assert_in_delta x, 11.5, 1.0e-6
    assert_in_delta y, 9, 1.0e-6
    assert_in_delta z, 5, 1.0e-6
  end

  test "horizontal grip, shaft and cap clear the organizer over the entire lift" do
    block = Smith.box(64, 22, 12)

    round = fn x, r, h ->
      Smith.cylinder(r, h) |> Smith.rotate({0, 1, 0}, 90) |> Smith.translate({x, 11, 9})
    end

    parts = %{cap: round.(6, 5, 4), grip: round.(10, 4, 20), shaft: round.(30, 1.5, 28)}
    gaps = %{cap: 0.75, grip: 0.5, shaft: 0.375}
    opts = [clearance: gaps, removal_direction: {0, 0, 1}, minimum_wall: 5, minimum_floor: 3]
    assert {:ok, report} = Inspection.pocket(block, parts, opts ++ @verify)
    assert report.status == :passed
    assert_in_delta report.minimum_floor, 3.25, 1.0e-6
    assert_in_delta report.minimum_clearance, 0.375, 1.0e-5

    for {name, gap} <- gaps do
      travel = Map.fetch!(report.travel, to_string(name))
      assert travel.analysis.coverage == :continuous
      assert travel.first_interference == nil
      assert_in_delta travel.minimum_clearance.measured, gap, 1.0e-5
    end
  end

  test "explicit travel settings cannot override the cut, and stale snapshots are errors" do
    assert {:ok, block} = Smith.evaluate(stock())

    assert {:error, :revision_mismatch} =
             Inspection.pocket(%{block | revision: "stale"}, tool(), @verify)

    for extra <- [
          [distance: 1],
          [against: [stock()]],
          [minimum: 0.5],
          [resolution: 1],
          [tolerance: 0]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               Inspection.pocket(block, tool(), @verify ++ extra)
    end

    assert {:error, %Smith.Error{reason: :invalid_options}} =
             Inspection.pocket(block, tool(), :bad)

    assert {:error, :invalid_direction} =
             Inspection.pocket(block, tool(), @verify ++ [direction: {1, 0, 0}])
  end
end
