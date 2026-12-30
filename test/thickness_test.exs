defmodule Smith.ThicknessTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Geometry, Inspection, Measure}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @z {0, 0, 1}

  test "a directional probe keeps the roof and floor on opposite sides of a void separate" do
    insert = Smith.box(80, 40, 12) |> Smith.cut(Smith.box(60, 30, 5, at: {10, 5, 1}))
    {:ok, result} = Smith.evaluate(insert)
    opts = [point: {42, 18, 6}, direction: {0, 0, -3}]

    assert {:ok, %Measure{kind: :thickness, unit: :mm} = m} = Measure.thickness_at(result, opts)
    assert m.source_revision == result.revision
    assert_in_delta m.value, 6, 1.0e-7
    assert_points(m, {42, 18, 12}, {42, 18, 6})

    assert {:ok, m} = Measure.thickness_at(result, point: {42, 18, 0.6}, direction: {0, 0, -1})
    assert_points(m, {42, 18, 1}, {42, 18, 0})

    assert {:error, :point_outside_material} =
             Measure.thickness_at(result, point: {42, 18, 4}, direction: @z)

    assert {:error, :revision_mismatch} = Measure.thickness_at(%{result | revision: "old"}, opts)
  end

  property "scaled probes follow the local interval across rigid placements and enclosed voids" do
    check all(
            angle <- integer(-179..179),
            x <- integer(-100..100),
            thickness <- integer(1..30),
            multiplier <- integer(1..100),
            max_runs: @runs
          ) do
      h = thickness / 10
      a = angle * :math.pi() / 180
      v = {0, -:math.sin(a), :math.cos(a)}
      low = {x, 0, 0}
      high = Geometry.add(low, Geometry.scale(v, h))

      body =
        Smith.box(8, 8, 10, at: {-4, -4, 0})
        |> Smith.cut(Smith.box(6, 6, 4, at: {-3, -3, h}))
        |> Smith.rotate({1, 0, 0}, angle)
        |> Smith.translate(low)

      assert {:ok, probe} =
               Measure.thickness_at(body, point: high, direction: Geometry.scale(v, -multiplier))

      assert_in_delta probe.value, h, 1.0e-6
      assert_points(probe, high, low)
    end
  end

  test "surface normals point through the material at curved exterior and cavity walls" do
    tube = Smith.cylinder(5, 8) |> Smith.cut(Smith.cylinder(4, 10, at: {0, 0, -1}))
    assert {:ok, inner} = Measure.thickness_at(tube, point: {2.4, 3.2, 3})
    assert_points(inner, {2.4, 3.2, 3}, {3, 4, 3})
    assert {:ok, outer} = Measure.thickness_at(tube, mode: :normal, point: {3, 4, 3})
    assert_points(outer, {3, 4, 3}, {2.4, 3.2, 3})

    {:ok, outer} = OCEx.sphere(5)
    {:ok, inner} = OCEx.sphere(4)
    {:ok, hollow} = OCEx.cut(outer, inner)
    assert {:ok, probe} = Measure.thickness_at(hollow, point: {0, 2.4, 3.2})
    assert_points(probe, {0, 2.4, 3.2}, {0, 3, 4})
  end

  test "a cap-center normal does not depend on the undefined radial direction at the cylinder axis" do
    assert {:ok, probe} = Measure.thickness_at(Smith.cylinder(4, 6), point: {0, 0, 6})
    assert_points(probe, {0, 0, 6}, {0, 0, 0})
  end

  test "a section projects a slanted normal, without measuring the end caps" do
    body = Smith.box(20, 2, 20, at: {-10, 0, -10}) |> Smith.rotate({1, 0, 0}, 45)

    assert {:ok, probe} =
             Measure.thickness_at(body, point: {0, 0, 0}, mode: :section, normal: {0, 0, 7})

    assert_points(probe, {0, 0, 0}, {0, :math.sqrt(8), 0})

    assert {:ok, report} =
             Inspection.thickness(Smith.box(8, 2, 0.4),
               mode: :section,
               normal: @z,
               minimum: 2,
               resolution: 1
             )

    assert report.status == :passed
    assert_in_delta report.measured, 2, 1.0e-7
  end

  test "coincident face and edge lines are not interior material" do
    for point <- [{0, 1, 1}, {0, 0, 1}, {0, 0, 0}] do
      assert {:error, _} = Measure.thickness_at(Smith.box(4, 4, 4), point: point, direction: @z)
    end

    assert {:error, :ambiguous_normal} =
             Measure.thickness_at(Smith.box(4, 4, 4), point: {0, 0, 1})

    assert {:error, _} =
             Measure.thickness_at(Smith.cylinder(4, 6), point: {4, 0, 3}, direction: @z)

    {:ok, edge} = OCEx.edge({0, 0, 0}, {0, 0, 1})

    assert {:error, :wrong_shape_type} =
             Measure.thickness_at(edge, point: {0, 0, 0}, direction: @z)
  end

  test "sampling targets a tiny interior box and keeps the original walls as witnesses" do
    body = Smith.box(80, 40, 12) |> Smith.cut(Smith.box(2, 2, 12, at: {41, 17, 0.75}))
    {:ok, insert} = Smith.evaluate(body)
    within = {{41.01, 17.03, 0.2}, {41.02, 17.04, 0.3}}

    assert {:ok, report} =
             Inspection.thickness(insert, within: within, minimum: 1.2, resolution: 0.25)

    assert report.kind == :thickness
    assert report.source_revision == insert.revision
    assert report.status == :failed
    assert report.sampling.samples > 0
    assert report.sampling.resolution_mm == 0.25
    assert report.within == within
    assert_in_delta report.measured, 0.75, 1.0e-7
    assert_in_delta Geometry.norm(Geometry.vector(report.point_a, report.point_b)), 0.75, 1.0e-7
    {x, y, _} = report.point_a
    assert x >= 41.01 and x <= 41.02 and y >= 17.03 and y <= 17.04
  end

  test "the local scan tests each material interval, never another one outside the requested depth" do
    body = Smith.box(6, 6, 8) |> Smith.cut(Smith.box(4, 4, 5.5, at: {1, 1, 0.5}))
    opts = [direction: @z, minimum: 2.01, tolerance: 0.02, resolution: 0.5]
    assert {:ok, top} = Inspection.thickness(body, [within: {{2, 2, 5}, {3, 3, 7}}] ++ opts)
    assert top.status == :passed
    assert_in_delta top.measured, 2, 1.0e-7
    assert {:ok, both} = Inspection.thickness(body, [within: {{2, 2, 0}, {3, 3, 8}}] ++ opts)
    assert both.status == :failed
    assert_in_delta both.measured, 0.5, 1.0e-7
    assert {:ok, none} = Inspection.thickness(body, [within: {{2, 2, 1}, {3, 3, 4}}] ++ opts)

    assert %{
             status: :error,
             measured: nil,
             sampling: %{samples: 0},
             errors: [%{reason: :no_samples}]
           } = none
  end

  test "a post inside a rim's bounds cannot supply the rim's missing samples" do
    body =
      Smith.box(10, 10, 2)
      |> Smith.cut(Smith.box(8, 8, 2, at: {1, 1, 1}))
      |> Smith.fuse(Smith.box(2, 2, 10, at: {4, 4, 0}))

    opts = [within: {{0, 0, 1.2}, {10, 10, 1.8}}, direction: @z, minimum: 3]

    # The coarse rim grid lands entirely in the pocket, including on the post.
    assert {:ok, coarse} = Inspection.thickness(body, [resolution: 4] ++ opts)
    assert coarse.status == :error
    assert [%{reason: :no_samples}] = coarse.errors
    assert coarse.sampling.samples == 1
    assert_in_delta coarse.measured, 10, 1.0e-6

    assert {:ok, fine} = Inspection.thickness(body, [resolution: 1.9] ++ opts)
    assert fine.status == :failed
    assert_in_delta fine.measured, 2, 1.0e-6
  end

  test "a nearly axis-aligned face normal does not exit through the neighboring face" do
    body = Smith.box(100, 100, 100) |> Smith.rotate(@z, 0.00006)

    # The horizontal chord at y = 0.00005 hits the tilted base at x ≈ 47.75.
    assert {:ok, report} =
             Inspection.thickness(body,
               within: {{10, 0.00004, 49}, {11, 0.00006, 50}},
               resolution: 1,
               minimum: 80
             )

    assert report.status == :passed
    assert_in_delta report.measured, 100, 1.0e-6
  end

  test "a local scan on a round shell measures a radial wall, not a Cartesian chord" do
    tube = Smith.cylinder(5, 8) |> Smith.cut(Smith.cylinder(4, 10, at: {0, 0, -1}))

    assert {:ok, report} =
             Inspection.thickness(tube,
               within: {{2.6, 3.5, 3}, {2.8, 3.7, 3.1}},
               minimum: 1.1,
               resolution: 0.25
             )

    assert report.status == :failed
    assert_in_delta report.measured, 1.0, 1.0e-6
  end

  test "a small interior box on the axis of a cylinder still samples its diameter" do
    assert {:ok, report} =
             Inspection.thickness(Smith.cylinder(1.5, 8),
               within: {{-0.01, -0.01, 1}, {0.01, 0.01, 1.1}},
               minimum: 3.1,
               resolution: 0.5
             )

    assert report.status == :failed
    assert_in_delta report.measured, 3, 1.0e-6
  end

  test "disconnected solids do not hide a thinner span or bridge the intervening clearance" do
    {:ok, base} = OCEx.box(3, 3, 2)
    {:ok, foil} = OCEx.box(3, 3, 0.2)
    {:ok, foil} = OCEx.translate(foil, {0, 0, 7})
    {:ok, pair} = OCEx.compound([base, foil])
    assert {:ok, report} = Inspection.thickness(pair, minimum: 1, direction: @z, resolution: 1)
    assert report.status == :failed
    assert_in_delta report.measured, 0.2, 1.0e-7
    assert_in_delta elem(report.point_a, 2), 7, 1.0e-7
    assert_in_delta elem(report.point_b, 2), 7.2, 1.0e-7
  end

  test "a later axis exceeding the budget keeps earlier measurements from the same solid" do
    assert {:ok, report} =
             Inspection.thickness(Smith.box(1, 1, 1), minimum: 2, resolution: 2, max_samples: 2)

    assert report.status == :error
    assert [%{reason: :sample_limit, solid_index: 0}] = report.errors
    assert %{scan_lines: 2, samples: 2} = report.sampling
    assert_in_delta report.measured, 1, 1.0e-7
    assert_in_delta Geometry.norm(Geometry.vector(report.point_a, report.point_b)), 1, 1.0e-7
  end

  test "a sample limit between material intervals keeps the first interval" do
    body = Smith.box(4, 4, 6) |> Smith.cut(Smith.box(2, 2, 2, at: {1, 1, 2}))

    assert {:ok, report} =
             Inspection.thickness(body, direction: @z, minimum: 1, resolution: 5, max_samples: 1)

    assert report.status == :error
    assert [%{reason: :sample_limit}] = report.errors
    assert %{scan_lines: 1, samples: 1} = report.sampling
    assert_in_delta report.measured, 2, 1.0e-7
  end

  test "a refinement limit keeps the completed probe from the opposite wall" do
    body = Smith.box(1, 1, 1) |> Smith.rotate(@z, 30)
    assert {:ok, report} = Inspection.thickness(body, minimum: 2, resolution: 2, max_samples: 2)
    assert report.status == :error
    assert [%{reason: :sample_limit}] = report.errors
    assert %{scan_lines: 1, refined_lines: 1, samples: 1} = report.sampling
    assert_in_delta report.measured, 1, 1.0e-7
  end

  test "invalid options and excessive sampling do not turn into passing checks" do
    body = Smith.box(10, 10, 10)

    for opts <- [
          [],
          [point: :bad],
          [point: @z, point: @z],
          [point: @z, mode: :directional],
          [point: @z, direction: {0, 0, 0}],
          [point: @z, mode: :normal, direction: @z],
          [point: @z, mode: :section, normal: @z, direction: @z]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} = Measure.thickness_at(body, opts)
    end

    for opts <- [
          [minimum: 0],
          [minimum: 1, within: {@z, @z}],
          [minimum: 1, resolution: 0],
          [minimum: 1, minimum: 2],
          [minimum: 1, tolerance: -1],
          [minimum: 1, mode: :other]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} = Inspection.thickness(body, opts)
    end

    assert {:ok, %{status: :error, errors: [%{reason: :sample_limit}]}} =
             Inspection.thickness(body, minimum: 1, resolution: 1.0e-8)
  end

  defp assert_points(m, a, b) do
    assert [first, last] = m.points
    assert_in_delta Geometry.norm(Geometry.vector(first, a)), 0, 1.0e-6
    assert_in_delta Geometry.norm(Geometry.vector(last, b)), 0, 1.0e-6
  end
end
