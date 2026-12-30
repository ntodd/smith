defmodule Smith.InspectionBridgesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Geometry, Inspection, PrintProfile}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  @eps 1.0e-6

  defp bridge(gap \\ 6, h \\ 4, right_width \\ 4, pier \\ 2) do
    Smith.box(2 + gap + pier, 4, 1, at: {0, 0, h})
    |> Smith.fuse(Smith.box(2, 4, h))
    |> Smith.fuse(Smith.box(pier, right_width, h, at: {2 + gap, 0, 0}))
  end

  defp analyze(shape, opts \\ []) do
    assert {:ok, report} = Inspection.bridges(shape, opts)
    assert report.coverage == :complete
    assert report.errors == []
    report
  end

  test "a true underside between layer planes uses its inner edges, not the roof or pillar width" do
    profile = PrintProfile.new(:fixture, maximum_bridge: 6, bridge_anchor: 2)
    assert {:ok, roof} = Smith.evaluate(bridge(6, 4.07))
    report = analyze(roof, profile: profile)
    assert report.status == :passed
    assert report.source_revision == roof.revision
    assert report.profile_revision == profile.revision
    assert_in_delta report.bed_contact_area_mm2, 16, @eps
    assert_in_delta report.height_mm, 5.07, @eps
    assert_in_delta report.unsupported_area_mm2, 24, @eps
    assert [f] = report.findings
    assert f.classification == :bridge
    assert f.supported_ends == 2
    assert f.layer == 21
    assert f.maximum_span_mm == 6
    assert_in_delta f.span_mm, 6, @eps
    assert {a, b} = f.anchor_lengths_mm
    assert_in_delta a, 2, @eps
    assert_in_delta b, 2, @eps
    assert {x1, y, z} = f.start
    assert {x2, ^y, ^z} = f.finish
    assert_in_delta x1, 2, @eps
    assert_in_delta x2, 8, @eps
    assert_in_delta z, 4.07, @eps

    tighter = PrintProfile.override(profile, maximum_bridge: 5.99999)
    failed = analyze(roof, profile: tighter, resolution: 0.7)
    assert failed.status == :failed
    assert [%{classification: :bridge, status: :failed, lanes: lanes}] = failed.findings
    assert_in_delta Enum.sum(Enum.map(lanes, & &1.width)), 4, @eps

    for %{start: {x, y, z}, finish: {u, v, w}, width: width} <- lanes do
      assert width > 0 and width <= 0.7 + @eps
      assert_in_delta x, 2, @eps
      assert_in_delta u, 8, @eps
      assert y > 0 and y < 4
      assert_in_delta v, y, @eps
      assert_in_delta z, 4.07, @eps
      assert_in_delta w, z, @eps
    end
  end

  property "the same analytic gap survives arbitrary in-plane rotations and a tilted build" do
    check all(gap <- integer(1..18), angle <- integer(1..179), max_runs: @runs) do
      body = bridge(gap) |> Smith.rotate({0, 0, 1}, angle) |> Smith.rotate({1, 0, 0}, 90)
      report = analyze(body, build_direction: {0, -3, 0})
      assert report.status == :passed
      assert [f] = report.findings
      assert f.classification == :bridge
      assert_in_delta f.span_mm, gap, @eps
      assert_in_delta f.area_mm2, gap * 4, @eps
      assert_in_delta report.bed_contact_area_mm2, 16, @eps
      radians = angle * :math.pi() / 180
      along = {:math.cos(radians), 0, :math.sin(radians)}
      assert_in_delta abs(Geometry.dot(along, f.direction)), 1, @eps
      assert_in_delta Geometry.dot(f.normal, {0, 1, 0}), 1, @eps
      assert [a, b] = Enum.sort([Geometry.dot(along, f.start), Geometry.dot(along, f.finish)])
      assert_in_delta a, 2, @eps
      assert_in_delta b, 2 + gap, @eps
      assert_in_delta elem(f.point, 1), -4, @eps
    end
  end

  test "separate gaps choose their own directions, even with a shared base" do
    bridges =
      for i <- 1..5 do
        bridge() |> Smith.rotate({0, 0, 1}, 10 * i) |> Smith.translate({20 * i, 0, 0})
      end

    base = Smith.box(110, 16, 1, at: {5, -2, -1})

    for solids <- [bridges, [base | bridges]] do
      report = analyze(Smith.compound(solids))
      assert report.status == :passed
      assert length(report.findings) == 5

      for finding <- report.findings do
        assert finding.classification == :bridge
        assert_in_delta finding.span_mm, 6, @eps
        assert_in_delta finding.area_mm2, 24, @eps
      end
    end
  end

  test "explicit world directions and export rotation use the same frame" do
    body = Smith.rotate(bridge(), {0, 1, 0}, 90)
    report = analyze(body, print_rotation: {{0, 1, 0}, -90}, directions: [{0, 0, 2}])
    assert [%{classification: :bridge, status: :passed} = f] = report.findings
    assert_in_delta abs(elem(f.direction, 2)), 1, @eps
    assert_in_delta elem(f.start, 0), 4, @eps
  end

  test "a restricted transverse toolpath cannot turn an attached roof into an island" do
    report = analyze(bridge(), directions: [{0, 1, 0}])

    assert [%{classification: :partial_bridge, status: :failed, supported_ends: 0}] =
             report.findings
  end

  test "a suspended sloped solid needs an initial attachment regardless of slope allowance" do
    floating = Smith.box(1, 2, 3) |> Smith.rotate({0, 1, 0}, 30) |> Smith.translate({10, 0, 4})
    profile = PrintProfile.new(:permissive, maximum_overhang: 90)
    report = analyze(Smith.compound([Smith.box(1, 2, 3), floating]), profile: profile)

    assert Enum.any?(
             report.findings,
             &(&1.classification == :unsupported_island and &1.status == :failed)
           )
  end

  test "a ridge starting in air inside a grounded solid fails even when every slope passes" do
    model =
      Smith.polygon([
        {0, 0, 0},
        {2, 0, 0},
        {2, 0, 2},
        {5, 0, 6},
        {8, 0, 2},
        {11, 0, 6},
        {11, 0, 8},
        {0, 0, 8}
      ])
      |> Smith.extrude({0, 3, 0})

    report = analyze(model)
    assert report.status == :failed

    assert [%{classification: :unsupported_island, point: {x, _, z}}] =
             Enum.filter(report.findings, &(&1.status == :failed))

    assert_in_delta x, 8, @eps
    assert_in_delta z, 2, @eps
  end

  test "a positive anchor requirement never qualifies zero contact" do
    profile = PrintProfile.new(:tiny, bridge_anchor: 1.0e-10)
    report = analyze(Smith.box(2, 2, 1), print_offset: {0, 0, 4}, profile: profile)
    assert report.status == :failed
    assert [%{classification: :unsupported_island, supported_ends: 0}] = report.findings
  end

  test "partial and narrow contacts cannot establish two qualified ends across every lane" do
    for model <- [bridge(6, 4, 2), bridge(6, 4, 3.99), bridge(6, 4, 4, 0.83)] do
      report = analyze(model, resolution: 2)
      assert [%{classification: :partial_bridge, status: :failed} = f] = report.findings
      assert f.supported_ends < 2
      assert f.lanes != []
    end
  end

  test "neither a near miss in XY nor an air gap within the previous layer is an anchor" do
    lip = Smith.box(2, 4, 4) |> Smith.fuse(Smith.box(10, 4, 1, at: {0, 0, 4}))

    for extra <- [
          [],
          [Smith.box(2, 4, 3.98, at: {8, 0, 0})],
          [Smith.box(2, 4, 4, at: {10.02, 0, 0})]
        ] do
      report = analyze(Smith.compound([lip | extra]))

      assert [%{classification: :cantilever, supported_ends: 1, status: :failed} = f] =
               report.findings

      assert_in_delta f.span_mm, 8, @eps
      assert_in_delta f.area_mm2, 32, @eps
    end
  end

  test "a touching seam inside the previous layer preserves the full anchor" do
    model =
      Smith.compound([
        Smith.box(10, 4, 1, at: {0, 0, 4}),
        Smith.box(2, 4, 4),
        Smith.box(2, 4, 3.95, at: {8, 0, 0}),
        Smith.box(2, 4, 0.05, at: {8, 0, 3.95})
      ])

    assert {:ok, original} = Smith.evaluate(model)
    report = analyze(original)

    assert [%{classification: :bridge, status: :passed, anchor_lengths_mm: {a, b}} = f] =
             report.findings

    assert_in_delta f.span_mm, 6, @eps
    assert_in_delta a, 2, @eps
    assert_in_delta b, 2, @eps
    assert {:ok, [_, _, _, _]} = OCEx.solids(original.shape)
  end

  test "a thin detached cap cannot connect a lower pillar to a roof through air" do
    roof =
      Smith.box(2, 4, 4)
      |> Smith.fuse(Smith.box(10, 4, 1, at: {0, 0, 4}))
      |> Smith.fuse(Smith.box(2, 4, 0.03, at: {8, 0, 3.97}))

    model = Smith.compound([roof, Smith.box(2, 4, 3.95, at: {8, 0, 0})])
    report = analyze(model)
    refute Enum.any?(report.findings, &(&1.status == :passed))

    assert Enum.any?(
             report.findings,
             &(&1.classification == :cantilever and &1.supported_ends == 1)
           )
  end

  test "an island remains a failure even next to a bridge at its height and a remote floor below" do
    island = Smith.box(2, 2, 1, at: {14, 0, 4})
    floor = Smith.box(2, 2, 3.5, at: {14, 0, 0})
    report = analyze(Smith.compound([bridge(), floor, island]))
    assert report.status == :failed
    assert Enum.any?(report.findings, &(&1.classification == :bridge and &1.status == :passed))

    assert [%{supported_ends: 0, lanes: [_ | _]} = f] =
             Enum.filter(report.findings, &(&1.classification == :unsupported_island))

    assert_in_delta f.area_mm2, 4, @eps
    assert_in_delta report.unsupported_area_mm2, 28, @eps
  end

  test "a middle post splits separate spans even when the roof is a single compound part" do
    model =
      Smith.compound([
        Smith.box(15, 4, 1, at: {0, 0, 4})
        | for(x <- [0, 5, 13], do: Smith.box(2, 4, 4, at: {x, 0, 0}))
      ])

    report = analyze(model, profile: PrintProfile.new(:short, maximum_bridge: 4))
    assert [a, b] = Enum.sort_by(report.findings, & &1.span_mm)
    assert a.status == :passed and b.status == :failed
    assert_in_delta a.span_mm, 3, @eps
    assert_in_delta b.span_mm, 6, @eps
    assert_in_delta report.unsupported_area_mm2, 36, @eps
  end

  test "an enclosed ceiling takes the shortest complete direction, not the whole exterior" do
    model = Smith.box(12, 9, 8) |> Smith.cut(Smith.box(8, 5, 4, at: {2, 2, 2}))
    assert [f] = analyze(model).findings
    assert f.classification == :bridge
    assert_in_delta f.span_mm, 5, @eps
    assert_in_delta f.area_mm2, 40, @eps
    assert_in_delta elem(f.point, 2), 6, @eps
  end

  test "flat bed contact is not a bridge; a steep wedge beside a bridge remains an overhang" do
    box = Smith.box(2, 5, 100_000)
    report = analyze(box, max_samples: 100)
    assert report.findings == []
    assert report.status == :passed
    assert_in_delta report.bed_contact_area_mm2, 10, @eps

    assert [%{classification: :unsupported_island}] =
             analyze(box, print_offset: {0, 0, 1}).findings

    wedge =
      Smith.polygon([{20, 0, 0}, {22, 0, 0}, {26, 0, 2}, {20, 0, 2}]) |> Smith.extrude({0, 3, 0})

    report = analyze(Smith.compound([wedge, bridge()]))
    assert report.status == :failed
    assert Enum.any?(report.findings, &(&1.classification == :bridge and &1.status == :passed))
    slopes = Enum.filter(report.findings, &(&1.classification == :overhang))
    assert slopes != []

    for f <- slopes do
      assert f.status == :failed
      assert_in_delta f.angle, :math.atan(2) * 180 / :math.pi(), @eps
    end
  end

  test "invalid sampling settings and exhausted work cannot produce a passing inspection" do
    for opts <- [
          [max_samples: 0],
          [resolution: 0],
          [resolution: 1, resolution: 2],
          [directions: []],
          [directions: [{0, 0, 1}]],
          [directions: [{0, 0, 0}]],
          [directions: [{1, 0, 0}, {-2, 0, 0}]],
          [profile: :unknown]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} = Inspection.bridges(bridge(), opts)
    end

    for opts <- [[max_samples: 1], [max_samples: 200, resolution: 1.0e-9]] do
      assert {:ok, report} = Inspection.bridges(bridge(), opts)
      assert report.status == :error
      assert report.coverage == :inconclusive
      assert :sample_limit in report.errors
    end
  end
end
