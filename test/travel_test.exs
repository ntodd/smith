defmodule Smith.TravelTest do
  use ExUnit.Case, async: true
  alias Smith.Inspection

  @slide [direction: {2, 0, 0}, distance: 8, minimum: 0.25, tolerance: 1.0e-6, resolution: 0.05]

  defp cube(x, y \\ 0), do: Smith.box(1, 1, 1, at: {x, y, 0})

  defp slide(obstacles, opts \\ []) do
    Inspection.travel(cube(0), Keyword.merge(@slide, [against: obstacles] ++ opts))
  end

  test "a transient obstruction separates the design limit, contact and interference" do
    assert {:ok, t} = slide(%{rail: cube(4, 1.1), stop: cube(6)})
    assert t.status == :failed
    assert t.first_violation.against == "rail"
    assert_in_delta t.first_violation.at, 3 - :math.sqrt(0.25 ** 2 - 0.1 ** 2), 0.05
    assert t.compliant_travel <= 3 - :math.sqrt(0.25 ** 2 - 0.1 ** 2)
    assert t.first_contact.against == "stop"
    assert_in_delta t.first_contact.at, 5, 0.05
    assert t.first_contact.point_a == t.first_contact.point_b
    assert t.first_interference.at > 5
    assert t.first_interference.interference_mm3 > 0
    assert_in_delta t.unobstructed_travel, 5, 0.05
    assert t.minimum_clearance.measured == 0
    assert t.obstacles["rail"].first_contact == nil
    assert_in_delta t.obstacles["rail"].minimum_clearance.measured, 0.1, 1.0e-6
    assert [%{against: "stop"} = interval] = t.interference_intervals
    assert_in_delta interval.from, 5, 0.05
    assert_in_delta interval.to, 7, 0.05
    assert_in_delta interval.maximum_at, 6, 0.05
    assert_in_delta interval.maximum_interference_mm3, 1, 0.05

    assert {:ok, diagnostic} = Inspection.interference(t, at: :first_interference)
    assert {:ok, volume} = OCEx.volume(diagnostic.shape)
    assert_in_delta volume, t.first_interference.interference_mm3, 1.0e-7
    assert {:ok, peak} = Inspection.interference(t, at: 6, against: :stop)
    assert {:ok, volume} = OCEx.volume(peak.shape)
    assert_in_delta volume, 1, 1.0e-6
  end

  test "separated travel proves clearance and reports the observed closest approach" do
    assert {:ok, t} = slide([cube(4, 2)])
    assert t.status == :passed
    assert t.analysis.coverage == :continuous
    assert t.analysis.unresolved_intervals == []
    assert t.unobstructed_travel == t.requested_travel
    assert_in_delta t.minimum_clearance.measured, 1, 1.0e-6
    assert {:error, :no_interference} = Inspection.interference(t, at: :first_interference)
  end

  test "a contained solid interferes from the beginning even inside a compound" do
    {:ok, large} = Smith.evaluate(Smith.box(3, 3, 3, at: {-1, -1, -1}))
    {:ok, far} = Smith.evaluate(cube(200))
    {:ok, obstacle} = OCEx.compound([large.shape, far.shape])
    assert {:ok, t} = slide(%{stop: obstacle}, minimum: 0, resolution: 0.25)
    assert t.status == :failed
    assert t.unobstructed_travel == 0
    assert t.first_contact.at == 0
    assert_in_delta t.first_interference.interference_mm3, 1, 1.0e-6
    assert t.first_interference.bracket == {0, 0}
  end

  test "adaptive inspection catches a thin obstruction missed by a coarse sampled grid" do
    body = Smith.box(0.04, 1, 1)
    opts = [against: %{rib: Smith.box(0.02, 1, 1, at: {3.14, 0, 0})}, minimum: 0]

    assert {:ok, coarse} =
             Inspection.travel(
               body,
               Keyword.merge(@slide, opts ++ [method: :sampled, resolution: 1])
             )

    assert coarse.status == :passed
    assert coarse.analysis.coverage == :sampled

    assert {:ok, refined} =
             Inspection.travel(body, Keyword.merge(@slide, opts ++ [resolution: 0.005]))

    assert refined.status == :failed
    assert_in_delta refined.first_contact.at, 3.1, 0.005
    assert_in_delta refined.first_interference.at, 3.1, 0.005
  end

  test "a known clearance failure cannot hide an unobserved impact or exhaust the minimum search silently" do
    rib = Smith.box(0.02, 1, 1, at: {3.14, 0, 0})
    path = [against: %{rib: rib}, resolution: 1]
    assert {:ok, t} = Inspection.travel(Smith.box(0.04, 1, 1), Keyword.merge(@slide, path))
    assert t.status == :failed
    assert t.first_interference == nil
    assert is_nil(t.unobstructed_travel)
    assert {:ok, t} = slide([cube(4, 2)], max_evaluations: 2)
    assert t.status == :error
    assert t.reason == :evaluation_limit
  end

  test "near-coincident containment and overlapping compound solids measure occupied material" do
    inner = Smith.box(1, 1, 1, at: {0.0001, 0.0001, 0.0001})
    outer = Smith.box(1.0002, 1.0002, 1.0002)

    opts = [
      against: [outer],
      direction: {1, 0, 0},
      distance: 0.00002,
      minimum: 0,
      tolerance: 0,
      resolution: 0.00001
    ]

    assert {:ok, t} = Inspection.travel(inner, opts)
    assert t.status == :failed
    assert_in_delta t.first_interference.interference_mm3, 1, 1.0e-6

    material = Smith.compound([cube(0), cube(0.5)])
    container = Smith.box(3, 3, 3, at: {-0.5, -1, -1})
    assert {:ok, t} = Inspection.travel(material, Keyword.put(opts, :against, [container]))
    assert_in_delta t.first_interference.interference_mm3, 1.5, 1.0e-6
    assert {:ok, common} = Inspection.interference(t, at: 0)
    assert {:ok, v} = OCEx.volume(common.shape)
    assert_in_delta v, 1.5, 1.0e-6
  end

  test "an earlier unobserved rib bounds travel even when a later collision is observed" do
    thin = Smith.box(0.04, 1, 1)
    stops = Smith.compound([Smith.box(0.02, 1, 1, at: {3.14, 0, 0}), cube(6)])
    opts = Keyword.merge(@slide, against: [stops], resolution: 1, minimum: 0)
    assert {:ok, t} = Inspection.travel(thin, opts)
    assert t.first_interference.at == 6
    assert t.unobstructed_travel <= 3.1
    assert t.compliant_travel <= 3.1
  end

  test "a single allowed pose retains evidence but never passes" do
    for method <- [:sampled, :adaptive] do
      assert {:ok, t} = slide([cube(9)], method: method, max_evaluations: 1)
      assert t.reason == :evaluation_limit
      assert t.status == :error
      assert t.minimum_clearance.measured == 8
      assert t.analysis.evaluations == 1
      assert t.unobstructed_travel == nil
    end
  end

  test "a split keeps its shared face, but a loose face cannot stand in for that face" do
    split = Smith.split(cube(3), Smith.Plane.xy(z: 0.5))
    assert {:ok, t} = slide([split])
    assert t.status == :failed
    assert_in_delta t.first_contact.at, 2, 1.0e-6
    assert {:ok, body} = Smith.evaluate(split)
    assert {:ok, face} = Smith.evaluate(Smith.section(cube(6), Smith.Plane.xy(z: 0.5)))
    assert {:ok, mixed} = OCEx.compound([body.shape, face.shape])
    assert {:error, :wrong_shape_type} = slide([mixed])
  end

  test "mixed topology is never silently discarded" do
    {:ok, box} = Smith.evaluate(cube(100))
    {:ok, edge} = OCEx.edge({0, 1, 0.5}, {10, 1, 0.5})
    {:ok, mixed} = OCEx.compound([box.shape, edge])
    assert {:error, :wrong_shape_type} = slide([mixed])
    assert {:error, :wrong_shape_type} = Inspection.travel(mixed, [against: [cube(0)]] ++ @slide)
  end

  test "diagnostic replay selects a named obstacle and verifies retained snapshots" do
    assert {:ok, t} = slide(%{rail: cube(3), stop: cube(6)}, resolution: 0.25)
    assert {:ok, p} = Inspection.travel_pose(t, at: :first_contact, against: :stop)
    assert p.at == 5
    assert {:ok, {{5.0, _, _}, {6.0, _, _}}} = OCEx.bounds(p.moving.shape)
    assert {:ok, {{6.0, _, _}, {7.0, _, _}}} = OCEx.bounds(p.obstacle.shape)
    assert {:ok, p} = Inspection.travel_pose(t, at: 0, against: :rail)
    assert {:ok, []} = OCEx.solids(p.intersection.shape)
    assert {:error, :ambiguous_selection} = Inspection.travel_pose(t, at: 1)

    assert {:error, %Smith.Error{reason: :invalid_options}} =
             Inspection.travel_pose(t, at: 9, against: :rail)

    assert {:error, :unknown_model} = Inspection.travel_pose(t, at: 0, against: :unknown)
    stale = put_in(t, [:sources, :obstacles, "rail", Access.key(:shape)], p.moving.shape)
    assert {:error, :revision_mismatch} = Inspection.travel_pose(stale, at: :first_interference)
    missing = update_in(t, [:sources, :obstacles], &Map.delete(&1, "rail"))
    assert {:error, :unknown_model} = Inspection.travel_pose(missing, at: :first_interference)
    missing = update_in(t, [:obstacles], &Map.delete(&1, "rail"))
    assert {:error, :unknown_model} = Inspection.travel_pose(missing, at: :first_interference)
    assert {:error, :invalid_argument} = Inspection.travel_pose(%{}, at: 0)
  end

  test "two separate blocks yield independent interference runs with measured peaks" do
    stops = Smith.compound([cube(2), cube(6)])
    assert {:ok, t} = slide(%{stops: stops}, resolution: 0.25)
    assert [one, two] = t.interference_intervals
    assert one.to < two.from
    assert one.maximum_at == 2
    assert two.maximum_at == 6
    assert_in_delta t.maximum_interference.interference_mm3, 1, 1.0e-6
  end

  test "sustained contact and resource limits cannot produce a false continuous pass" do
    assert {:ok, t} =
             slide(%{rail: Smith.box(10, 1, 1, at: {0, 1, 0})}, minimum: 0, resolution: 1)

    assert t.first_contact.at == 0
    assert t.first_interference == nil
    assert t.status == :error
    assert t.analysis.coverage == :inconclusive
    refute t.analysis.unresolved_intervals == []
    assert {:ok, t} = slide(%{stop: cube(4)}, max_evaluations: 2)
    assert t.status == :error
    assert t.analysis.evaluations == 2
    refute t.analysis.unresolved_intervals == []
    assert {:ok, t} = slide(%{stop: cube(4)}, method: :sampled, max_evaluations: 2)
    assert t.status == :error
  end

  test "touching at an endpoint isn't overlap, including sampled steps not dividing the span" do
    assert {:ok, t} = slide(%{stop: cube(9)}, minimum: 0, method: :sampled, resolution: 3)
    assert t.first_contact.at == 8
    assert t.first_interference == nil
    assert t.status == :passed
    assert t.analysis.evaluations == 4
    assert {:ok, t} = slide(%{stop: cube(9)}, method: :sampled, resolution: 3)
    assert t.status == :failed
  end

  test "a deliberate volume tolerance changes the obstruction, not the contact position" do
    assert {:ok, t} = slide(%{stop: cube(5)}, minimum: 0, volume_tolerance: 0.4)
    assert_in_delta t.first_contact.at, 4, 0.05
    assert_in_delta t.first_interference.at, 4.4, 0.05
    assert t.first_interference.interference_mm3 > 0.4
  end

  test "invalid inputs never turn into vacuous passes" do
    for opts <- [
          [direction: {0, 0, 0}],
          [distance: -1],
          [angle: 90],
          [resolution: 0],
          [max_evaluations: 0],
          [method: :unknown],
          [minimum: -1],
          [volume_tolerance: -1],
          [tolerance: -1],
          [foo: 1]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} = slide(%{stop: cube(9)}, opts)
    end

    assert {:error, %Smith.Error{reason: :invalid_options}} = slide(%{})
    assert {:error, %Smith.Error{reason: :invalid_options}} = slide([cube(4) | :bad])
    assert {:error, :invalid_name} = slide(%{nil => cube(4)})
    assert {:error, :duplicate_name} = slide(%{:stop => cube(4), "stop" => cube(6)})
    {:ok, edge} = OCEx.edge({0, 0, 0}, {1, 0, 0})
    assert {:error, :wrong_shape_type} = slide(%{edge: edge})
  end
end
