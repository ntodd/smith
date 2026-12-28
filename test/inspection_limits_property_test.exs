defmodule Smith.InspectionLimitsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Geometry, Inspection, Material, SVG}
  alias Smith.Inspection.Corners

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @z {0, 0, 1}
  @wall [minimum: 0.8, tolerance: 1.0e-6]
  @feature [normal: @z, minimum: 0.6, tolerance: 1.0e-6]
  @angle [build_direction: @z, maximum: 45, tolerance: 0.001]
  @plane [reference_point: {0, 0, 0}, contact_tolerance: 1.0e-6]

  defp inspect_source(source, kind, opts) do
    assert {:ok, report} = Inspection.run(%{body: source}, checks: [{kind, :body, opts}])
    [check] = report.checks
    assert check.status == report.status
    check
  end

  property "rigid placements preserve spans and contact in the matching build frame" do
    check all(
            degrees <- integer(-179..179),
            scale <- integer(1..80),
            x <- integer(-100..100),
            y <- integer(-100..100),
            z <- integer(-100..100),
            max_runs: @runs
          ) do
      angle = degrees * :math.pi() / 180
      normal = {0, -scale * :math.sin(angle), scale * :math.cos(angle)}
      origin = {x, y, z}
      body = Smith.box(9, 0.7, 0.2) |> Smith.rotate({1, 0, 0}, degrees) |> Smith.translate(origin)

      assert {:ok, report} =
               Inspection.run(%{body: body},
                 checks: [
                   {:wall_thickness, :body, @wall},
                   {:feature_width, :body, Keyword.put(@feature, :normal, normal)},
                   {:overhang, :body,
                    build_direction: normal,
                    maximum: 0,
                    tolerance: 0.001,
                    reference_point: origin,
                    contact_tolerance: 1.0e-6}
                 ]
               )

      assert [wall, feature, overhang] = report.checks
      assert [wall.status, feature.status, overhang.status] == [:failed, :passed, :passed]
      assert_in_delta wall.measured, 0.2, 1.0e-7
      assert_in_delta feature.measured, 0.7, 1.0e-7
      assert_in_delta overhang.measured, 0.0, 1.0e-6
    end
  end

  test "sampled wall thickness detects an interior cavity even on a closed watertight shell" do
    for {width, expected} <- [{0.5, :failed}, {1.0, :passed}] do
      shell =
        Smith.box(12, 10, 8)
        |> Smith.cut(Smith.box(10, 8, 6, at: {width, 1, 1}))

      wall = inspect_source(shell, :wall_thickness, @wall ++ [subdivisions: 2])
      assert wall.status == expected
      assert wall.unit == :mm
      assert_in_delta wall.measured, width, 1.0e-8
      assert_in_delta Geometry.norm(Geometry.vector(wall.point_b, wall.point_a)), width, 1.0e-8
      assert wall.sampling.subdivisions == 2
      assert wall.sampling.samples > 0
      assert wall.sampling.max_edge_mm > 0
      assert wall.sampling.deflection_mm == 0.05
    end
  end

  test "a round tube is measured between curved walls, without counting empty space" do
    tube = Smith.cylinder(6, 10) |> Smith.cut(Smith.cylinder(5.5, 12, at: {0, 0, -1}))
    wall = inspect_source(tube, :wall_thickness, @wall ++ [deflection: 0.01])
    assert wall.status == :failed
    assert_in_delta wall.measured, 0.5, 0.02
    assert wall.sampling.deflection_mm == 0.01
  end

  @tag :tmp_dir
  test "feature widths isolate fine artwork in a flush inlay and survive the JSON report",
       %{tmp_dir: root} do
    for {width, expected} <- [{0.4, :failed}, {0.7, :passed}] do
      {:ok, asset} =
        SVG.from_binary("""
        <svg viewBox="0 0 10 10">
          <rect x="4" y="2" width="#{width}" height="6" fill="red"/>
        </svg>
        """)

      svg = SVG.new(asset, width: 10, bounds: :viewport, align: {:center, :center})
      base = Smith.box(10, 10, 2, at: {-5, -5, 0})

      assert {:ok, part} =
               SVG.inlay(base, svg,
                 name: :badge,
                 base_material: Material.new(:tile, color: "#FFFFFF"),
                 materials: %{"red" => Material.new(:line, color: "#FF0000")},
                 depth: 0.2,
                 volume_tolerance: 1.0e-6
               )

      assert {:ok, report} =
               Inspection.run(%{badge: part},
                 checks: [
                   {:feature_width, "badge", @feature},
                   {:wall_thickness, :badge, @wall}
                 ]
               )

      assert report.status == expected
      [feature, wall] = report.checks
      assert feature.status == expected
      assert feature.region == "line"
      assert_in_delta feature.measured, width, 1.0e-7
      assert_in_delta elem(feature.point_a, 2), elem(feature.point_b, 2), 1.0e-7
      assert wall.status == :passed
      assert_in_delta wall.measured, 2, 1.0e-7

      assert {:ok, bundle} = Inspection.write(report, root, views: [])
      json = File.read!(bundle.report) |> JSON.decode!()
      [diag, _] = json["checks"]
      assert diag["kind"] == "feature_width"
      assert diag["source_revision"] == part.revision

      assert diag["region_revision"] ==
               Enum.find(part.regions, &(&1.name == "line")).result.revision

      assert diag["unit"] == "mm"
      assert diag["sampling"]["samples"] > 0
      assert length(diag["point_a"]) == 3
      assert length(diag["point_b"]) == 3
    end
  end

  test "feature plane excludes depth and the narrowest island wins" do
    islands =
      Smith.compound([
        Smith.box(0.1, 2, 3),
        Smith.box(0.1, 0.5, 2, at: {5, 0, 0})
      ])

    feature = inspect_source(islands, :feature_width, Keyword.put(@feature, :normal, {4, 0, 0}))
    assert feature.status == :failed
    assert_in_delta feature.measured, 0.5, 1.0e-8
    assert elem(feature.point_a, 0) >= 5
  end

  defp groove(included_angle) do
    dx = 0.9 * :math.tan(included_angle * :math.pi() / 360)

    Smith.polygon([
      {0, 0, 0},
      {20, 0, 0},
      {20, 0, 1},
      {10 + dx, 0, 1},
      {10, 0, 0.1},
      {10 - dx, 0, 1},
      {0, 0, 1}
    ])
    |> Smith.extrude({0, 8, 0})
  end

  test "the thin bottom of a steep V groove cannot silently pass the opposing-normal filter" do
    for n <- [1, 2, 8] do
      check = inspect_source(groove(60), :wall_thickness, @wall ++ [subdivisions: n])
      assert check.status == :error
      assert check.reason == :inconclusive_width
      assert check.sampling.excluded_samples > 0
      assert check.sampling.refined_samples == if(n == 1, do: 12, else: 0)
      assert_in_delta check.measured, 1.0, 1.0e-7
      span = check.shortest_excluded
      assert span.measured < 0.8

      assert_in_delta Geometry.norm(Geometry.vector(span.point_b, span.point_a)),
                      span.measured,
                      1.0e-7
    end

    # Round-off in the 45° normal dot product cannot move an eligible hit
    # to the excluded set. A genuinely measured violation remains a failure.
    for angle <- [90, 90 - 1.0e-12, 90 + 1.0e-12] do
      check = inspect_source(groove(angle), :wall_thickness, @wall)
      assert check.status == :failed
      assert_in_delta check.measured, 0.4 * :math.sqrt(2), 1.0e-7
      assert check.sampling.excluded_samples == 0
    end

    assert inspect_source(groove(60), :wall_thickness, minimum: 1.2, tolerance: 0).status ==
             :failed
  end

  test "small errors in the feature axis do not turn caps into stripe edges" do
    for {tilt, n} <- [{0.001, 1}, {0.02, 4}, {0.001, 16}] do
      check =
        inspect_source(Smith.box(0.5, 8, 0.2), :feature_width,
          normal: {tilt, 0, 1},
          minimum: 0.4,
          tolerance: 0.001,
          subdivisions: n
        )

      assert check.status == :passed
      assert_in_delta check.measured, 0.5 * :math.sqrt(1 + tilt * tilt), 1.0e-6
      assert check.sampling.samples == 8 * n * n
    end
  end

  test "shallow perpendicular depths under narrow grooves cannot hide behind long oblique rays" do
    for angle <- [10, 30],
        n <- [1, 2, 16],
        {kind, opts} <- [
          {:wall_thickness, @wall},
          {:feature_width, [normal: {0, 1, 0}] ++ @wall}
        ] do
      check = inspect_source(groove(angle), kind, opts ++ [subdivisions: n])
      assert check.status == :error
      assert check.reason == :inconclusive_width
      span = check.shortest_excluded
      assert span.depth_mm < 0.8
      assert_in_delta span.depth_mm, span.measured * :math.sin(angle * :math.pi() / 360), 1.0e-7
      if angle == 10 and n <= 2, do: assert(span.measured > 0.8)
    end
  end

  test "convex dovetail corners meeting along an edge contribute no opposing width" do
    dovetail =
      Smith.polygon([{0, 0, 0}, {4, 0, 0}, {3.134, 0, 1.5}, {0.866, 0, 1.5}])
      |> Smith.extrude({0, 20, 0})

    for n <- [1, 2, 16] do
      check = inspect_source(dovetail, :wall_thickness, @wall ++ [subdivisions: n])
      assert check.status == :passed
      assert_in_delta check.measured, 1.5, 1.0e-7
      assert check.sampling.corner_samples > 0
      assert check.sampling.excluded_samples == 0
      assert check.shortest_corner.solid_index == 0
    end
  end

  property "both chord endpoints must lie over the same finite edge in either order" do
    check all(
            degrees <- integer(-180..180),
            rise <- integer(-3..3),
            first <- integer(1..20),
            gap <- integer(1..10),
            last <- integer(1..20),
            max_runs: @runs
          ) do
      # Determine the answer in one dimension before placing the edge in 3D.
      second = first + gap
      finish = second + last
      intervals = [{0, first}, {second, finish}]
      angle = degrees * :math.pi() / 180
      {c, s} = {:math.cos(angle), :math.sin(angle)}
      axis = Geometry.scale({c, s, rise}, 1 / :math.sqrt(1 + rise * rise))

      point = fn x, y ->
        {a, b, d} = Geometry.scale(axis, x)
        {a - s * y + 5, b + c * y - 8, d + 7}
      end

      edges = for {lo, hi} <- intervals, do: {1, {point.(lo, 0), axis, hi - lo}}
      source = %{corners: edges}

      coordinates = [
        -1,
        0,
        first / 2,
        first,
        first + gap / 2,
        second,
        second + last / 2,
        finish,
        finish + 1
      ]

      for a <- coordinates, b <- coordinates do
        same = Enum.any?(intervals, fn {lo, hi} -> lo <= min(a, b) and max(a, b) <= hi end)
        assert Corners.along_edge?(source, %{patch: 1}, point.(a, 2), point.(b, -3)) == same
      end

      refute Corners.along_edge?(source, %{patch: 2}, point.(0, 1), point.(first, 2))
    end
  end

  defp ramped_plate(breakthrough) do
    # Cutter tip height at y is (breakthrough - y) / 50 mm.
    h = (breakthrough + 5) / 50

    cutter =
      Smith.polygon([{10, -5, h}, {11, -5, h + 1.732}, {9, -5, h + 1.732}])
      |> Smith.extrude({0, 50, -1})

    Smith.box(20, 40, 1) |> Smith.cut(cutter)
  end

  property "moving a groove's breakthrough preserves evidence of its thin web" do
    check all(y <- integer(20..38), n <- integer(1..4), max_runs: @runs) do
      plate = ramped_plate(y)
      check = inspect_source(plate, :wall_thickness, @wall ++ [subdivisions: n])
      assert check.status == :error
      assert check.reason == :inconclusive_width
      span = check.shortest_excluded
      assert span.depth_mm < 0.8
      assert min(elem(span.point_a, 1), elem(span.point_b, 1)) < y
    end
  end

  test "a V groove that breaks through the base only exempts chords along the actual edge" do
    plate = ramped_plate(35)

    # The groove runs above the bottom until y=35, then breaks through.
    for n <- [1, 2, 16],
        {kind, opts} <- [
          {:wall_thickness, @wall},
          {:feature_width, [normal: {0, 1, 0}] ++ @wall}
        ] do
      check = inspect_source(plate, kind, opts ++ [subdivisions: n])
      assert check.status == :error
      assert check.reason == :inconclusive_width
      assert check.sampling.excluded_samples > 0
      assert check.shortest_excluded.depth_mm < 0.8

      assert elem(check.shortest_excluded.point_a, 1) < 35 or
               elem(check.shortest_excluded.point_b, 1) < 35
    end
  end

  test "a passing slab still reports the shortest corner chord on its narrow ridge" do
    slab =
      Smith.polygon([
        {0, 0, 0},
        {10, 0, 0},
        {10, 0, 2},
        {5.175, 0, 2},
        {5, 0, 2.303109},
        {4.825, 0, 2},
        {0, 0, 2}
      ])
      |> Smith.extrude({0, 8, 0})

    material = Material.new(:blue, color: "#0033CC")
    part = Smith.Part.new(:badge) |> Smith.Part.region(:rib, slab, material: material)
    {:ok, result} = Smith.evaluate(part)

    assert {:ok, report} =
             Inspection.run(%{part: result},
               checks: [{:feature_width, :part, [normal: {0, 1, 0}] ++ @wall}]
             )

    [check] = report.checks
    assert check.status == :passed
    assert check.sampling.corner_samples > 0
    span = check.shortest_corner
    assert span.measured < 0.35

    assert_in_delta Geometry.norm(Geometry.vector(span.point_b, span.point_a)),
                    span.measured,
                    1.0e-7

    assert elem(span.point_a, 2) > 2 and elem(span.point_b, 2) > 2
    assert {:ok, json} = Inspection.json(report)
    [item] = JSON.decode!(json)["checks"]
    assert item["shortest_corner"]["region"] == "rib"
    assert item["shortest_corner"]["solid_index"] == 0
    assert item["shortest_corner"]["region_revision"] == hd(result.regions).result.revision
  end

  test "per-solid errors preserve an inconclusive width without claiming a pass" do
    triangle =
      Smith.polygon([{22, 0, 0}, {24, 0, 0}, {23, 0, :math.sqrt(3)}]) |> Smith.extrude({0, 8, 0})

    source = Smith.compound([triangle, groove(10)])
    check = inspect_source(source, :feature_width, [normal: {0, 1, 0}] ++ @wall)
    assert check.reason == :no_samples
    assert check.measurement_status == :inconclusive
    assert check.shortest_excluded.depth_mm < 0.8
  end

  test "a solid with no opposing spans preserves another region's measured violation" do
    triangle =
      Smith.polygon([{2, 0, 0}, {4, 0, 0}, {3, :math.sqrt(3), 0}]) |> Smith.extrude({0, 0, 0.2})

    stripe = Smith.box(0.2, 8, 0.2)

    for regions <- [[triangle: triangle, line: stripe], [line: stripe, triangle: triangle]] do
      part =
        Enum.reduce(regions, Smith.Part.new(:badge), fn {name, body}, part ->
          Smith.Part.region(part, name, body, material: Material.new(name, color: "#336699"))
        end)

      {:ok, result} = Smith.evaluate(part)
      check = inspect_source(result, :feature_width, @feature)
      assert check.status == :error
      assert check.reason == :no_samples

      assert [
               %{
                 region: "triangle",
                 region_revision: revision,
                 solid_index: 0,
                 reason: :no_samples
               }
             ] = check.errors

      assert revision == Enum.find(result.regions, &(&1.name == "triangle")).result.revision
      assert check.region == "line"
      assert check.measurement_status == :failed
      assert_in_delta check.measured, 0.2, 1.0e-7
    end
  end

  test "build direction distinguishes the overhanging underside from a vertical wall" do
    lip = Smith.box(4, 6, 8) |> Smith.fuse(Smith.box(7, 6, 1, at: {0, 0, 8}))
    opts = @angle ++ @plane
    check = inspect_source(lip, :overhang, opts)
    assert check.status == :failed
    assert check.unit == :degrees
    assert_in_delta check.measured, 90.0, 1.0e-9
    assert check.normal == {0.0, 0.0, -1.0}
    assert {x, _, z} = check.point
    assert x > 4
    assert_in_delta z, 8.0, 1.0e-9

    other = inspect_source(lip, :overhang, Keyword.put(opts, :build_direction, {0, 5, 0}))
    assert other.status == :passed
    assert other.measured == 0
    assert other.build_direction == {0.0, 1.0, 0.0}
  end

  test "only whole facets on the specified plane qualify for the contact exemption" do
    box = Smith.box(2, 2, 2, at: {0, 0, 3})
    assert inspect_source(box, :overhang, @angle).status == :failed
    assert inspect_source(box, :overhang, @angle ++ @plane).status == :failed
    plane = [reference_point: {7, 0, 3.001}, contact_tolerance: 0.002]
    assert inspect_source(box, :overhang, @angle ++ plane).status == :passed

    opts = Keyword.put(@angle, :build_direction, {1, 0, 1}) ++ @plane
    slope = inspect_source(Smith.box(2, 2, 2), :overhang, opts)
    assert slope.status == :passed
    assert_in_delta slope.measured, 45, 1.0e-9
    assert inspect_source(box, :overhang, Keyword.put(opts, :maximum, 44)).status == :failed
  end

  test "width equality and the supplied tolerance are inclusive" do
    box = Smith.box(0.75, 2, 2)

    for {minimum, tolerance, status} <- [
          {0.75, 0, :passed},
          {1, 0.25, :passed},
          {1, 0.24, :failed}
        ] do
      assert inspect_source(box, :wall_thickness, minimum: minimum, tolerance: tolerance).status ==
               status
    end
  end

  test "out-of-range inputs produce revision-linked errors without aborting later checks" do
    huge = Integer.pow(10, 350)
    opts = [Keyword.put(@wall, :minimum, huge), Keyword.put(@wall, :tolerance, huge), @wall]
    checks = for o <- opts, do: {:wall_thickness, :body, o}
    assert {:ok, report} = Inspection.run(%{body: Smith.box(100, 100, 2)}, checks: checks)
    assert {:ok, json} = Inspection.json(report)
    [first, second, last] = JSON.decode!(json)["checks"]

    for error <- [first, second] do
      assert error["status"] == "error"
      assert error["kind"] == "wall_thickness"
      assert error["models"] == ["body"]
      assert error["source_revision"] == report.models["body"].revision
      assert error["reason"] == "invalid_options"
    end

    assert last["status"] == "passed"
  end

  test "an invalid UTF-8 check name cannot poison the JSON report" do
    assert {:ok, report} =
             Inspection.run(%{body: Smith.box(1, 1, 1)},
               checks: [{:wall_thickness, <<255>>, @wall}]
             )

    assert [%{reason: :unknown_model}] = report.checks
    assert {:ok, _} = Inspection.json(report)
  end

  test "bad checks, unavailable geometry and an exhausted sample budget cannot pass" do
    {:ok, edge} = OCEx.edge({0, 0, 0}, @z)
    box = Smith.box(2, 2, 2)

    assert {:ok, report} =
             Inspection.run(%{box: box, edge: edge},
               checks: [
                 {:wall_thickness, :edge, @wall},
                 {:overhang, :missing, @angle},
                 {:feature_width, :box, Keyword.put(@feature, :normal, {0, 0, 0})},
                 {:overhang, :box, @angle ++ [reference_point: {0, 0, 0}]},
                 {:wall_thickness, :box, @wall ++ [minimum: 1]},
                 {:overhang, :box, Keyword.put(@angle, :maximum, 91)},
                 {:wall_thickness, :box, @wall ++ [subdivisions: 17]},
                 {:wall_thickness, :box, @wall ++ [deflection: 0]},
                 {:overhang, :box, @angle ++ [reference_point: {0, 0, 1}, contact_tolerance: 1]},
                 {:overhang, :box, @angle}
               ]
             )

    assert report.status == :error
    assert Enum.map(report.checks, & &1.status) == List.duplicate(:error, 9) ++ [:failed]

    assert Enum.map(report.checks, & &1[:reason]) ==
             [:wrong_shape_type, :unknown_model] ++
               List.duplicate(:invalid_options, 6) ++ [:no_samples, nil]

    assert {:ok, _} = Inspection.json(report)

    too_many = inspect_source(Smith.sphere(10), :wall_thickness, @wall ++ [subdivisions: 16])
    assert too_many.status == :error
    assert too_many.reason == :sample_limit
  end
end
