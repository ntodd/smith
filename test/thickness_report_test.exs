defmodule Smith.ThicknessReportTest do
  use ExUnit.Case, async: true
  alias Smith.{Measure, Inspection}

  test "a probe through a pocket measures only the floor and stays bound to its model" do
    block = Smith.box(16, 10, 6)
    pocket = Smith.cut(block, Smith.box(8, 4, 7, at: {4, 3, 1.1}))
    assert {:ok, m} = Measure.thickness_at(pocket, point: {8, 5, 1.1}, direction: {0, 0, -3})
    assert_in_delta m.value, 1.1, 1.0e-6
    spec = {:measurement, :insert, m, expected: 1.1, tolerance: 1.0e-6}
    assert {:ok, %{status: :passed}} = Inspection.run(%{insert: pocket}, checks: [spec])

    assert {:ok, %{checks: [%{status: :error, reason: :revision_mismatch}]}} =
             Inspection.run(%{insert: block}, checks: [spec])
  end

  test "a local rule can fail in a report without treating the sampling window as cut faces" do
    opts = [
      within: {{2, 3, 0.1}, {4, 4, 1.4}},
      mode: :directional,
      direction: {0, 0, 1},
      resolution: 0.5,
      minimum: 2
    ]

    assert {:ok, report} =
             Inspection.run(%{plate: Smith.box(8, 6, 1.4)}, checks: [{:thickness, :plate, opts}])

    assert report.status == :failed
    assert {:ok, json} = Inspection.json(report)

    assert %{
             "checks" => [
               %{"point_a" => [_, _, z1], "point_b" => [_, _, z2], "measured" => width}
             ]
           } = JSON.decode!(json)

    assert_in_delta abs(z2 - z1), 1.4, 1.0e-6
    assert_in_delta width, 1.4, 1.0e-6
  end
end
