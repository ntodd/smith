defmodule Smith.SupportPlanTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Support, Print, Inspection, PrintProfile}

  defp arch(gap) do
    Smith.box(2, 4, 6)
    |> Smith.fuse(Smith.box(2, 4, 6, at: {gap + 2, 0, 0}))
    |> Smith.fuse(Smith.box(gap + 4, 4, 2, at: {0, 0, 6}))
    |> Smith.clean()
  end

  test "a gap support leaves the specified space and can leave through the open side" do
    profile = PrintProfile.new(:bench, maximum_bridge: 8)
    model = arch(12)
    {:ok, report} = Inspection.bridges(model, profile: profile)
    assert {:ok, [rib]} = Support.generate(model, from: report, strategy: :ribs)
    {:ok, print} = model |> Print.new(profile: profile) |> Print.support(rib) |> Print.prepare()
    [support] = print.supports
    assert {:ok, %{distance: d}} = OCEx.closest_points(print.finished.shape, support.shape)
    assert_in_delta d, profile.contact_gap, 1.0e-6

    assert {:ok, %{status: :passed, coverage: :continuous}} =
             Support.removal(support, against: print.finished, direction: {0, 1, 0})

    assert {:ok, %{status: :failed, interference_mm3: v}} =
             Support.removal(support, against: model, direction: {1, 0, 0})

    assert v > 0

    assert {:error, %Smith.Error{reason: :invalid_options}} =
             Support.removal(support, against: model, direction: {0, 0, 0})

    assert {:error, :revision_mismatch} = Support.generate(arch(14), from: report)
    assert {:error, :revision_mismatch} = Support.generate(model, from: %{report | findings: []})

    assert {:error, :revision_mismatch} =
             Support.generate(model, from: report, profile: PrintProfile.preset(:petg))
  end

  test "a floor below a bridge, not the build plate, sets the rib base" do
    model = Smith.fuse(arch(12), Smith.box(16, 4, 1)) |> Smith.clean()
    profile = PrintProfile.new(:bench, maximum_bridge: 8)
    {:ok, r} = Inspection.bridges(model, profile: profile)
    assert {:ok, [rib]} = Support.generate(model, from: r)
    {:ok, s} = Support.evaluate(rib)
    {:ok, {{_, _, bottom}, {_, _, top}}} = OCEx.bounds(s.shape)
    assert_in_delta bottom, 1, 1.0e-6
    assert_in_delta top, 5.8, 1.0e-6
  end

  test "a bridge failing only at a strip boundary is not an empty successful plan" do
    tool =
      Smith.polygon([{2, -1, -1}, {7.6, -1, -1}, {12.4, 11, -1}, {2, 11, -1}])
      |> Smith.extrude({0, 0, 2})

    {:ok, model} = Smith.box(16, 10, 2) |> Smith.cut(tool) |> Smith.evaluate()
    p = PrintProfile.new(:bench, maximum_bridge: 9.99, layer_height: 1)
    {:ok, r} = Inspection.bridges(model, profile: p, resolution: 10, directions: [{1, 0, 0}])
    assert [%{classification: :bridge, status: :failed, span_mm: span}] = r.findings
    assert_in_delta span, 10, 1.0e-6
    assert {:error, :inconclusive_coverage} = Support.generate(model, from: r)
  end

  test "planning and inspection agree on anchor rounding" do
    model = arch(3)
    p = PrintProfile.new(:bench, bridge_anchor: 2.0000000001, maximum_bridge: 2.5)
    {:ok, r} = Inspection.bridges(model, profile: p)
    assert [%{supported_ends: 2, status: :failed}] = r.findings
    assert {:ok, [_]} = Support.generate(model, from: r)
  end

  test "one contacting rib creates two qualified landings" do
    model = arch(12)
    profile = PrintProfile.new(:bench, maximum_bridge: 8, contact_gap: 0)
    {:ok, report} = Inspection.bridges(model, profile: profile)
    assert {:ok, [rib]} = Support.generate(model, from: report, removal_direction: {0, 1, 0})

    assert {:error, :blocked_removal} =
             Support.generate(model, from: report, removal_direction: {1, 0, 0})

    print = model |> Print.new(profile: profile) |> Print.support(rib)
    assert {:ok, %{status: :passed}} = Support.removal(print, support: 0, direction: {0, 1, 0})
    assert {:ok, prepared} = Print.prepare(print)

    assert {:ok, %{status: :passed, findings: findings}} =
             Inspection.bridges(prepared.result, profile: profile)

    assert [%{classification: :bridge}, %{classification: :bridge}] = findings
    for f <- findings, do: assert_in_delta(f.span_mm, (12 - profile.bridge_anchor) / 2, 1.0e-6)
  end

  test "a central pedestal does not support the entire rib" do
    model = Smith.compound([arch(12), Smith.box(1, 2, 1, at: {7.5, 1, 0})])
    {:ok, r} = Inspection.bridges(model, profile: PrintProfile.new(:test, maximum_bridge: 8))
    assert {:error, :incomplete_footing} = Support.generate(model, from: r)
  end

  test "slope ribs cover the projected width, independent of mesh diagonals" do
    wedge =
      Smith.polygon([{0, 0, 0}, {2, 0, 0}, {92, 0, 9}, {0, 0, 9}]) |> Smith.extrude({0, 90, 0})

    {:ok, report} = Inspection.bridges(wedge)
    assert {:ok, ribs} = Support.generate(wedge, from: report)
    assert length(ribs) >= 4

    for rib <- ribs do
      {:ok, s} = Support.evaluate(rib)
      {:ok, {{x, y, z}, {_, end_y, top}}} = OCEx.bounds(s.shape)
      assert_in_delta y, 0, 1.0e-6
      assert_in_delta end_y, 90, 1.0e-6
      assert_in_delta z, 0, 1.0e-6
      assert_in_delta top, (x - 2) / 10 - report.profile.contact_gap, 1.0e-6
    end
  end

  test "removal evidence includes the obstacle material assignment" do
    part =
      Smith.Part.new(:fixture)
      |> Smith.Part.region(:base, Smith.box(4, 5, 2),
        material: Smith.Material.new(:red, color: "#FF0000")
      )

    {:ok, result} = Smith.Part.evaluate(part)

    {:ok, report} =
      Support.removal(Smith.box(1, 1, 1, at: {0, 0, 5}), against: result, direction: {0, 0, -1})

    assert report.status == :failed
    assert hd(report.obstacles).revision == result.revision
  end

  property "a trapped detached object cannot pass through the walls of a closed cavity" do
    check all(
            side <- integer(2..5),
            axis <- member_of([{1, 0, 0}, {0, -1, 0}, {0, 0, 1}]),
            max_runs: 5
          ) do
      shell = Smith.box(10, 10, 10) |> Smith.cut(Smith.box(8, 8, 8, at: {1, 1, 1}))
      body = Smith.box(side, side, side, at: {2, 2, 2})
      assert {:ok, %{status: :failed}} = Support.removal(body, against: shell, direction: axis)
    end
  end
end
