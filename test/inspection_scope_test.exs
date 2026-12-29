defmodule Smith.InspectionScopeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Inspection, Material, Part, PrintProfile, Selector}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")
  @z {0, 0, 1}

  defp inspect_features(source, features, checks) do
    assert {:ok, report} =
             Inspection.run(%{plate: source},
               profile: PrintProfile.preset(:pla),
               features: %{plate: features},
               checks: checks
             )

    report
  end

  defp only(source, features, names) do
    report = inspect_features(source, features, [{:wall_thickness, :plate, only: names}])
    [check] = report.checks
    check
  end

  property "an exception preserves even a completely covered original wall" do
    check all(
            thickness <- integer(3..14),
            x <- integer(-20..20),
            y <- integer(-20..20),
            max_runs: @runs
          ) do
      wall = thickness / 10
      base = Smith.box(5, 4, wall, at: {x, y, 0})
      cap = Smith.box(5, 4, 0.2, at: {x, y, wall})
      {:ok, target} = base |> Smith.fuse(cap) |> Smith.evaluate()

      report =
        inspect_features(target, %{skin: {:added, base, target.revision}}, [
          {:wall_thickness, :plate, except: [:skin]},
          {:wall_thickness, :plate, only: ["skin"], minimum: 0.15}
        ])

      assert [structure, skin] = report.checks
      assert structure.status == if(wall < 0.84, do: :failed, else: :passed)
      assert_in_delta structure.measured, wall, 1.0e-7
      assert_in_delta skin.measured, 0.2, 1.0e-7
      assert skin.status == :passed
      assert structure.source_revision == target.revision
      assert max(elem(structure.point_a, 2), elem(structure.point_b, 2)) <= wall + 1.0e-7
    end
  end

  test "distinct additive operations retain their own witnesses and applied limits in JSON" do
    base = Smith.box(10, 6, 2)
    raised = Smith.fuse(base, Smith.box(0.45, 3, 0.2, at: {2, 1, 2}))

    {:ok, final} =
      raised |> Smith.fuse(Smith.box(0.65, 3, 1.5, at: {6, 1, 2})) |> Smith.evaluate()

    report =
      inspect_features(
        final,
        %{
          text: {:added, base, raised, final.revision},
          rib: {:added, raised, final.revision}
        },
        [
          {:wall_thickness, :plate, except: [:text, :rib]},
          {:feature_width, :plate, only: [:rib, :text], normal: @z},
          {:wall_thickness, :plate, only: [:rib], minimum: 0.8}
        ]
      )

    assert [structure, lettering, snap] = report.checks
    assert structure.status == :passed
    assert_in_delta structure.measured, 2, 1.0e-7
    assert lettering.status == :passed
    assert lettering.feature == "text"
    assert_in_delta lettering.measured, 0.45, 1.0e-7
    assert snap.status == :failed
    assert_in_delta snap.measured, 0.65, 1.0e-7
    assert {:ok, json} = Inspection.json(report)
    [wall, width, _] = JSON.decode!(json)["checks"]
    assert wall["scope"]["mode"] == "except"
    exceptions = Map.new(wall["scope"]["features"], &{&1["name"], &1})
    assert_in_delta exceptions["text"]["measured"], 0.2, 1.0e-7
    assert_in_delta exceptions["rib"]["measured"], 0.65, 1.0e-7
    assert exceptions["text"]["before_revision"] != exceptions["text"]["after_revision"]
    assert width["matched_rule"]["features"] == ["rib", "text"]
    assert width["matched_rule"]["expected"] == 0.42
    assert width["matched_rule"]["kind"] == "feature_width"
  end

  test "region widths retain their material boundary; overhangs use only the outside skin" do
    material = Material.new(:pla, color: "#336699")

    model =
      Part.new(:plate)
      |> Part.region(:base, Smith.box(8, 6, 2), material: material)
      |> Part.region(:mark, Smith.box(0.4, 2, 0.2, at: {2, 2, 2}), material: material)

    report =
      inspect_features(model, %{logo: {:region, :mark}}, [
        {:feature_width, :plate, only: [:logo], normal: @z},
        {:wall_thickness, :plate, except: [:logo]},
        {:overhang, :plate, only: [:logo], build_direction: @z}
      ])

    assert [mark, base, outside] = report.checks
    assert mark.status == :failed
    assert mark.region == "mark"
    assert_in_delta mark.measured, 0.4, 1.0e-7
    assert_in_delta base.measured, 2, 1.0e-7
    assert outside.status == :passed
    assert_in_delta outside.measured, 0, 1.0e-7
  end

  test "a merged exterior face still selects the original region surfaces for feature width" do
    material = Material.new(:pla, color: "#FF0000")

    model =
      Part.new(:plate)
      |> Part.region(:lower, Smith.box(8, 3, 2), material: material)
      |> Part.region(:upper, Smith.box(8, 3, 2, at: {0, 3, 0}), material: material)

    report =
      inspect_features(model, %{edge: {:face, Selector.facing(:x)}}, [
        {:feature_width, :plate, only: [:edge], normal: @z}
      ])

    assert [width] = report.checks
    assert width.status == :passed
    assert_in_delta width.measured, 8, 1.0e-7
    assert_in_delta elem(width.point_a, 0), 8, 1.0e-7
    assert_in_delta elem(width.point_b, 0), 0, 1.0e-7
  end

  test "spatial filters choose real probe origins without manufacturing a thin slice" do
    plate = Smith.box(8, 6, 2)
    mask = Smith.box(8, 6, 0.1, at: {0, 0, 1.95})

    for selector <- [
          {:bounds, {{0, 0, 1.95}, {8, 6, 2.05}}},
          {:solid, mask},
          {:face, Selector.facing(:z)}
        ] do
      report =
        inspect_features(plate, %{roof: selector}, [
          {:wall_thickness, :plate, only: [:roof]},
          {:overhang, :plate, only: [:roof], build_direction: @z},
          {:wall_thickness, :plate, except: [:roof], minimum: 2.1}
        ])

      assert [roof, slope, rest] = report.checks
      assert roof.status == :passed
      assert_in_delta roof.measured, 2, 1.0e-7
      assert_in_delta elem(roof.point_a, 2), 2, 1.0e-7
      assert_in_delta elem(roof.point_b, 2), 0, 1.0e-7
      assert slope.status == :passed
      assert_in_delta slope.measured, 0, 1.0e-7
      assert rest.status == :failed
      assert_in_delta rest.measured, 2, 1.0e-7
    end
  end

  test "a face query uses the actual curved face, not its box or tessellation distance" do
    check = only(Smith.cylinder(3, 0.3), %{rim: {:face, Selector.type(:cylinder)}}, [:rim])
    assert check.status == :passed
    assert_in_delta check.measured, 6, 0.05
  end

  test "a concave reference cannot exempt the structural span between its two sides" do
    plate = Smith.box(8, 6, 0.6)

    shell =
      Smith.box(10, 8, 1, at: {-1, -1, -0.2})
      |> Smith.cut(Smith.box(9, 7, 0.4, at: {-0.5, -0.5, 0.1}))

    report =
      inspect_features(plate, %{skins: {:solid, shell}}, [
        {:wall_thickness, :plate, except: [:skins]},
        {:wall_thickness, :plate, only: [:skins], minimum: 0.4}
      ])

    assert [structure, _] = report.checks
    assert structure.status == :failed
    assert structure.crosses_feature == "skins"
    assert_in_delta structure.measured, 0.6, 1.0e-7
  end

  test "separate islands survive filtering, and an empty complement never passes" do
    bulk = Smith.box(8, 6, 2)
    island = Smith.box(1, 1, 0.3, at: {10, 0, 0})
    plate = Smith.compound([bulk, island])

    report =
      inspect_features(plate, %{bulk: {:bounds, {{0, 0, 0}, {8, 6, 2}}}}, [
        {:wall_thickness, :plate, except: [:bulk]},
        {:wall_thickness, :plate, only: [:bulk]}
      ])

    assert [rest, main] = report.checks
    assert rest.status == :failed
    assert_in_delta rest.measured, 0.3, 1.0e-7
    assert main.status == :passed
    assert_in_delta main.measured, 2, 1.0e-7

    empty =
      inspect_features(bulk, %{all: {:solid, bulk}}, [
        {:wall_thickness, :plate, except: [:all]},
        {:wall_thickness, :plate, only: [:all]}
      ])

    assert [%{status: :error, reason: :no_samples}, _] = empty.checks
  end

  test "conflicting assignments cannot bypass validation by using two different rules" do
    plate = Smith.box(8, 6, 2)

    features = %{
      a: {:bounds, {{0, 0, 0}, {5, 6, 2}}},
      b: {:bounds, {{4, 0, 0}, {8, 6, 2}}}
    }

    report =
      inspect_features(plate, features, [
        {:wall_thickness, :plate, only: [:a]},
        {:wall_thickness, :plate, only: [:b]}
      ])

    assert Enum.all?(report.checks, &(&1.status == :error and &1.reason == :overlapping_features))
  end

  test "a stale, missing, conflicting or unresolved assignment cannot pass" do
    {:ok, plate} = Smith.box(8, 6, 2) |> Smith.evaluate()
    {:ok, old} = Smith.box(8, 6, 1) |> Smith.evaluate()
    face = {:face, Selector.facing(:z)}
    roof = {:bounds, {{0, 0, 1.9}, {8, 6, 2.1}}}
    buried = {:bounds, {{1, 1, 0.1}, {2, 2, 0.2}}}

    for {features, names, reason} <- [
          {%{}, [:mark], :unknown_feature},
          {%{mark: {:region, :unknown}}, [:mark], :unknown_region},
          {%{mark: {:face, Selector.type(:sphere)}}, [:mark], :empty_selection},
          {%{mark: {:face, Selector.parallel(:z)}}, [:mark], :ambiguous_selection},
          {%{mark: {:at_revision, old.revision, face}}, [:mark], :revision_mismatch},
          {%{mark: {:added, old, old.revision}}, [:mark], :revision_mismatch},
          {%{mark: {:added, old, Smith.box(9, 6, 2), plate.revision}}, [:mark],
           :revision_mismatch},
          {%{mark: {:added, Smith.box(9, 6, 1), plate.revision}}, [:mark], :non_additive_feature},
          {%{mark: {:added, plate, plate.revision}}, [:mark], :empty_feature},
          {%{mark: {:solid, %{plate | revision: old.revision}}}, [:mark], :revision_mismatch},
          {%{mark: {:solid, Smith.box(1, 1, 1, at: {20, 0, 0})}}, [:mark], :disjoint_feature},
          {%{mark: {:bounds, {{0, 0, 3}, {8, 6, 4}}}}, [:mark], :disjoint_feature},
          {%{mark: roof, same: {:solid, plate}}, [:mark, :same], :overlapping_features},
          {%{mark: face, same: roof}, [:mark, :same], :overlapping_features},
          {%{mark: roof, same: buried}, [:mark, :same], :no_samples},
          {%{mark: face}, [:mark, "mark"], :duplicate_feature}
        ] do
      check = only(plate, features, names)
      assert check.status == :error
      assert check.reason == reason
    end
  end
end
