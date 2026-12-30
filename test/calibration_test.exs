defmodule Smith.CalibrationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Calibration, PrintProfile}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @tag :tmp_dir
  test "a decimal ladder prints paired gauges in index order on one bed", %{tmp_dir: dir} do
    profile = PrintProfile.preset(:petg)
    ladder = Calibration.clearance_ladder(profile: profile, range: {0.1, 0.3, 0.1})
    assert Enum.map(ladder.samples, &{&1.index, &1.value}) == [{1, 0.1}, {2, 0.2}, {3, 0.3}]
    assert {:ok, result} = Smith.evaluate(ladder.model)
    assert {:ok, solids} = OCEx.solids(result.shape)
    assert length(solids) == 6

    plates = solids |> Enum.map(&bounds/1) |> Enum.filter(fn {_, {_, _, z}} -> z < 5 end)
    assert length(plates) == 3

    for {{{left, _, bottom}, _}, sample} <- Enum.zip(Enum.sort(plates), ladder.samples) do
      assert_in_delta left, sample.x, 1.0e-6
      assert_in_delta bottom, 0, 1.0e-6
    end

    assert {:ok, files} = Smith.export(result, dir, name: "gauges", formats: [:stl])
    assert File.stat!(files.stl).size > 0
    tuned = Calibration.apply_sample(profile, ladder, 2)
    assert tuned == PrintProfile.override(profile, sliding_clearance: 0.2)
    assert {:error, :revision_mismatch} = Calibration.apply_sample(tuned, ladder, 1)
  end

  property "fit values are per side, with independent hole and shaft corrections" do
    check all(
            fit <- member_of([:sliding, :press]),
            gap <- integer(1..45),
            hole <- integer(-10..20),
            shaft <- integer(-20..10),
            max_runs: @runs
          ) do
      value = if fit == :press, do: -gap / 100, else: gap / 100

      profile =
        PrintProfile.new(:bench, hole_compensation: hole / 100, shaft_compensation: shaft / 100)

      ladder = Calibration.clearance_ladder(profile: profile, fit: fit, range: [value])
      assert {:ok, pair} = Smith.evaluate(ladder.model)
      assert {:ok, parts} = OCEx.solids(pair.shape)
      [pin, socket] = Enum.sort_by(parts, fn part -> elem(elem(bounds(part), 1), 2) end, :desc)
      assert_in_delta volume(pin), 8 * :math.pi() * (3 + shaft / 100) ** 2, 1.0e-6

      assert_in_delta volume(socket),
                      4 * (144 - :math.pi() * (3 + hole / 100 + value) ** 2),
                      1.0e-6

      field = if fit == :press, do: :press_fit_clearance, else: :sliding_clearance

      assert Calibration.apply_sample(profile, ladder, 1) ==
               PrintProfile.override(profile, [{field, value}])
    end
  end

  test "signed compensation replaces, rather than adds to, an existing correction" do
    profile = PrintProfile.new(:bench, shaft_compensation: 0.2, hole_compensation: -0.1)

    for {kind, value, expected} <- [
          {:hole_compensation, 0.15, 4 * (144 - :math.pi() * 3.15 ** 2)},
          {:shaft_compensation, -0.1, 8 * :math.pi() * 2.9 ** 2}
        ] do
      coupon = Calibration.coupon(kind, profile: profile, range: [value, 0])
      [sample, _] = coupon.samples
      assert_in_delta volume(single_solid(sample.model)), expected, 1.0e-6

      assert Calibration.apply_sample(profile, coupon, 1) ==
               PrintProfile.override(profile, [{kind, value}])
    end
  end

  test "a raised H has two full stems and a crossbar of the selected stroke width" do
    profile = PrintProfile.preset(:pla)
    coupon = Calibration.coupon(:lettering, profile: profile, range: [0.35, 0.5])

    for %{model: model, value: stroke} <- coupon.samples do
      ink_area = 2 * 6 * stroke + (4 - 2 * stroke) * stroke
      assert_in_delta volume(single_solid(model)), 8 * 10 * 1.2 + ink_area * 0.6, 1.0e-6
    end

    assert Calibration.apply_sample(profile, coupon, 2).minimum_feature == 0.5
  end

  test "clear span excludes both landings and respects input order" do
    profile = PrintProfile.new(:bench, bridge_anchor: 3)
    coupon = Calibration.coupon(:bridge, profile: profile, range: 15..5//-5)
    assert Enum.map(coupon.samples, & &1.value) == [15, 10, 5]

    for %{model: model, value: span} <- coupon.samples do
      arch = single_solid(model)
      {{left, _, _}, {right, _, _}} = bounds(arch)
      assert_in_delta right - left, 6 + span, 1.0e-6
      assert_in_delta volume(arch), 6 * (2 * 3 * 7 + span), 1.0e-6
    end

    assert Calibration.apply_sample(profile, coupon, 2).maximum_bridge == 10
  end

  test "support gap separates the bed-standing web from the underside, except at zero" do
    profile = PrintProfile.new(:bench, layer_height: 0.16)
    coupon = Calibration.coupon(:support_gap, profile: profile, range: [0, 0.16, 0.32])
    [touching | separated] = coupon.samples
    joined = single_solid(touching.model)

    for %{model: model, value: gap} <- separated do
      assert {:ok, result} = Smith.evaluate(model)
      assert {:ok, [_, _] = solids} = OCEx.solids(result.shape)
      heights = Enum.map(solids, fn part -> elem(elem(bounds(part), 1), 2) end)
      assert_in_delta Enum.max(heights) - 1 - Enum.min(heights), gap, 1.0e-6
      assert_in_delta volume(joined) - volume(result.shape), gap * 8 * 6, 1.0e-6
    end

    assert Calibration.apply_sample(profile, coupon, 3).contact_gap == 0.32
  end

  test "elephant-foot inset tapers only the first layer" do
    profile = PrintProfile.new(:bench, layer_height: 0.28)
    coupon = Calibration.coupon(:elephant_foot, profile: profile, range: [0, 0.3])
    [plain, relieved] = coupon.samples
    frustum = :math.pi() * 0.28 * (4.7 ** 2 + 4.7 * 5 + 5 ** 2) / 3
    assert_in_delta volume(single_solid(plain.model)), :math.pi() * 25 * 4, 1.0e-6
    assert_in_delta volume(single_solid(relieved.model)), frustum + :math.pi() * 25 * 3.72, 1.0e-6
    assert Calibration.apply_sample(profile, coupon, 2).elephant_foot == 0.3
  end

  test "invalid and stale measurements do not update profiles" do
    profile = PrintProfile.preset(:pla)
    coupon = Calibration.coupon(:bridge, profile: profile, range: [10])
    assert {:error, :invalid_options} = Calibration.apply_sample(profile, coupon, 0)
    assert {:error, :invalid_options} = Calibration.apply_sample(profile, coupon, 2)

    assert {:error, :revision_mismatch} =
             Calibration.apply_sample(%{profile | layer_height: 0.3}, coupon, 1)

    [sample] = coupon.samples
    edited = %{coupon | samples: [%{sample | value: 25}]}
    assert {:error, :revision_mismatch} = Calibration.apply_sample(profile, edited, 1)
  end

  test "bad ranges, impossible geometry and ambiguous options are rejected before evaluation" do
    for range <- [
          [],
          [1, 1.0],
          [0, :bad],
          1..100_000,
          {0, 1, 0},
          {0, 1, -1},
          {0, 1, 0.001},
          [1.0e300]
        ] do
      assert {:error, :invalid_options} = Calibration.clearance_ladder(range: range)
    end

    for {kind, value} <- [
          sliding_fit: -0.1,
          press_fit: 0.2,
          hole_compensation: -3,
          shaft_compensation: -3,
          lettering: 2,
          support_gap: 6,
          elephant_foot: -1,
          bridge: 0,
          missing: 1
        ] do
      assert {:error, :invalid_options} = Calibration.coupon(kind, range: [value])
    end

    for opts <- [[profile: nil], [fit: :loose], [range: [1], range: [2]], [step: 1]] do
      assert {:error, :invalid_options} = Calibration.clearance_ladder(opts)
    end

    assert {:error, :invalid_options} =
             Calibration.clearance_ladder(
               profile: PrintProfile.new(:bench, shaft_compensation: -4)
             )
  end

  defp single_solid(model) do
    assert {:ok, result} = Smith.evaluate(model)
    assert {:ok, [solid]} = OCEx.solids(result.shape)
    solid
  end

  defp bounds(shape) do
    assert {:ok, bounds} = OCEx.bounds(shape)
    bounds
  end

  defp volume(shape) do
    assert {:ok, volume} = OCEx.volume(shape)
    volume
  end
end
