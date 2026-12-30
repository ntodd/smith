defmodule Smith.PrintabilityTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Inspection, Print, PrintProfile, Support}
  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  @slicing [:bridges, :overhangs, :unsupported_islands]

  defp arch do
    Smith.box(2, 4, 5)
    |> Smith.fuse(Smith.box(2, 4, 5, at: {14, 0, 0}))
    |> Smith.fuse(Smith.box(16, 4, 1.5, at: {0, 0, 5}))
    |> Smith.clean()
  end

  test "one classification per feature, no second angle veto, with revisioned diagnostics" do
    profile = PrintProfile.new(:desk, maximum_bridge: 12)
    assert {:ok, r} = Inspection.printability(arch(), profile: profile, checks: @slicing)
    assert r.status == :passed
    assert [bridge, overhangs, islands] = r.checks
    assert [%{classification: :bridge, status: :passed}] = bridge.findings
    assert bridge.measured == 12
    assert overhangs.findings == []
    assert islands.findings == []
    assert {:ok, json} = Inspection.json(r)

    assert %{
             "profile" => %{"revision" => rev},
             "placement" => %{"on_bed" => true},
             "checks" => [b | _]
           } = JSON.decode!(json)

    assert rev == profile.revision
    assert b["findings"] |> hd() |> Map.fetch!("supported_ends") == 2

    assert {:ok, limited} =
             Inspection.printability(arch(),
               profile: PrintProfile.override(profile, maximum_bridge: 8),
               checks: [:overhangs]
             )

    assert limited.status == :failed
    assert {:ok, [rib]} = Support.generate(arch(), from: limited)
    print = Print.new(arch(), profile: limited.profile) |> Print.support(rib)
    assert {:ok, supported} = Inspection.printability(print, checks: [:wall_thickness, :bridges])
    assert hd(supported.checks).status == :passed
    assert supported.profile == limited.profile
    assert supported.revision != limited.revision
  end

  test "a thin pocket floor is reported at the actual remaining material, not stock height" do
    tray = Smith.box(12, 8, 4) |> Smith.cut(Smith.box(6, 4, 5, at: {3, 2, 0.45}))
    assert {:ok, report} = Inspection.printability(tray, profile: PrintProfile.preset(:pla))
    assert report.status == :failed
    floor = Enum.find(report.checks, &(&1.kind == :floor_thickness))
    assert floor.status == :failed
    assert_in_delta floor.measured, 0.45, 1.0e-6
    assert_in_delta abs(elem(floor.point_a, 2) - elem(floor.point_b, 2)), 0.45, 1.0e-6
  end

  test "one-sided material fails the combined check, even next to a printable bridge" do
    lip =
      Smith.box(3, 4, 5, at: {20, 0, 0})
      |> Smith.fuse(Smith.box(10, 4, 1, at: {20, 0, 5}))
      |> Smith.clean()

    both = Smith.compound([arch(), lip])
    assert {:ok, report} = Inspection.printability(both, checks: @slicing)
    assert report.status == :failed
    checks = Enum.flat_map(report.checks, & &1.findings)
    assert Enum.any?(checks, &(&1.classification == :cantilever and &1.status == :failed))
    assert Enum.any?(checks, &(&1.classification == :bridge and &1.status == :passed))
  end

  test "floating geometry survives budget and report filtering as a nonpass" do
    floating = Smith.box(4, 4, 1, at: {0, 0, 3})

    assert {:ok, %{status: :failed}} =
             Inspection.printability(floating, on_bed: false, checks: [:unsupported_islands])

    assert {:ok, %{status: :error}} =
             Inspection.printability(arch(), max_samples: 1, checks: @slicing)

    for opts <- [
          [checks: []],
          [checks: [:floor_thickness, :floor_thickness]],
          [checks: [:unknown]],
          [profile: :bad],
          [build_direction: {0, 0, 0}],
          [resolution: -1]
        ] do
      assert {:error, _} = Inspection.printability(floating, opts)
    end
  end

  test "missing layer evidence cannot rank as passed or establish zero span" do
    box = Smith.box(3, 4, 5)

    assert {:ok, %{candidates: [c]}} =
             Inspection.orientations(box,
               candidates: [:top],
               checks: [:wall_thickness],
               max_samples: 1
             )

    assert c.status == :error
    assert c.report.status == :error
    {:ok, report} = Inspection.printability(box, checks: @slicing, max_samples: 1)

    for check <- report.checks do
      assert check.status == :error
      assert is_nil(check.measured)
    end

    lip = Smith.box(3, 4, 5) |> Smith.fuse(Smith.box(10, 4, 1, at: {0, 0, 5}))
    {:ok, %{checks: [slopes]}} = Inspection.printability(lip, checks: [:overhangs])
    assert slopes.status == :failed
    assert is_nil(slopes.measured)
  end

  test "custom orientations retain errors and reject duplicate physical axes" do
    box = Smith.box(3, 4, 5)

    assert {:ok, %{candidates: [c]}} =
             Inspection.orientations(box,
               candidates: [{0, 0, -3}],
               max_samples: 1,
               checks: [:bridges]
             )

    assert c.status == :error
    assert c.coverage == :inconclusive
    assert is_nil(c.support_area_mm2)

    for names <- [[], [:unknown], [:top, {0, 0, 2}], [{0, 0, 0}]] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               Inspection.orientations(box, candidates: names)
    end
  end

  test "separate detail and structural rules leave an actual failing witness" do
    stock = Smith.box(10, 10, 1.5)
    {:ok, marked} = Smith.fuse(stock, Smith.box(6, 0.5, 0.3, at: {2, 3, 1.5})) |> Smith.evaluate()

    settings = [
      features: %{mark: {:added, stock, marked.revision}},
      checks: [
        {:wall_thickness, except: [:mark]},
        {:feature_width, only: [:mark], minimum: 0.6},
        {:thickness, minimum: 2, within: {{0, 0, 0}, {1, 1, 1}}, direction: {0, 0, 1}}
      ]
    ]

    assert {:ok, %{checks: [wall, detail, local], status: :failed}} =
             Inspection.printability(marked, settings)

    assert wall.status == :passed
    assert detail.status == :failed
    assert_in_delta detail.measured, 0.5, 1.0e-6
    assert_in_delta local.measured, 1.5, 1.0e-6
  end

  property "orientation metrics follow the axis actually put on the bed" do
    check all(w <- integer(2..8), d <- integer(2..9), h <- integer(2..7), max_runs: @runs) do
      assert {:ok, result} =
               Inspection.orientations(Smith.box(w, d, h),
                 candidates: [:top, :bottom, :front, :back, :left, :right],
                 checks: @slicing
               )

      assert length(result.candidates) == 6

      for choice <- result.candidates do
        assert choice.status == :passed

        {height, area} =
          case choice.orientation do
            v when v in [:top, :bottom] -> {h, w * d}
            v when v in [:front, :back] -> {d, w * h}
            _ -> {w, d * h}
          end

        assert_in_delta choice.height_mm, height, 1.0e-6
        assert_in_delta choice.bed_contact_area_mm2, area, 1.0e-6
        assert choice.unsupported_area_mm2 < 1.0e-6
      end

      assert_in_delta hd(result.candidates).height_mm, min(w, min(d, h)), 1.0e-6
    end
  end
end
