defmodule Smith.ClearanceEnvelopeTest do
  use ExUnit.Case, async: true

  @pull [direction: {0, 0, 1}, distance: 5]

  defp envelope(reference, opts) do
    assert %Smith.Model{} = model = Smith.clearance_envelope(reference, opts)
    assert {:ok, result} = Smith.evaluate(model)
    assert {:ok, true} = OCEx.valid?(result.shape)
    result.shape
  end

  defp error(reference, opts) do
    assert %Smith.Model{} = model = Smith.clearance_envelope(reference, opts)

    assert {:error, %Smith.Error{operation: :clearance_envelope, step: 1, reason: reason}} =
             Smith.evaluate(model)

    reason
  end

  test "named allowances follow the placed solids and round convex edges and corners" do
    assert {:ok, grip} = Smith.box(2, 3, 4, at: {-8, 1, 2}) |> Smith.evaluate()
    parts = %{"tip" => Smith.box(1, 2, 3, at: {6, 0, 0}), grip: grip}
    shape = envelope(parts, @pull ++ [clearance: %{"grip" => 0.5, tip: 0}])
    assert {:ok, brep} = OCEx.to_brep(grip.shape)
    assert Base.encode16(:crypto.hash(:sha256, brep), case: :lower) == grip.revision
    assert {:ok, _} = Smith.evaluate(Smith.from_result(grip))
    assert {:ok, {low, high}} = OCEx.bounds(shape)
    assert_in_delta elem(low, 0), -8.5, 1.0e-6
    assert_in_delta elem(high, 0), 7, 1.0e-6
    assert {:ok, volume} = OCEx.volume(shape)

    # The swept grip is 2 x 3 x 9 before adding face slabs, quarter cylinders and octants.
    slabs = 2 * (2 * 3 + 2 * 9 + 3 * 9) * 0.5
    rounds = :math.pi() * ((2 + 3 + 9) * 0.5 ** 2 + 4 / 3 * 0.5 ** 3)
    assert_in_delta volume, 2 * 3 * 9 + slabs + rounds + 1 * 2 * 8, 1.0e-5
  end

  test "parallel cylinder walls preserve a bore even when pulling against its rotated axis" do
    tool =
      Smith.box(8, 6, 4)
      |> Smith.hole(on: :top, diameter: 2, through: :all)
      |> Smith.rotate({0, 1, 0}, 90)

    shape = envelope(tool, direction: {-3, 0, 0}, distance: 7)
    assert {:ok, volume} = OCEx.volume(shape)
    assert_in_delta volume, (8 * 6 - :math.pi()) * 11, 1.0e-5
    assert {:ok, {{xmin, _, _}, {xmax, _, _}}} = OCEx.bounds(shape)
    assert_in_delta xmin, -7, 1.0e-6
    assert_in_delta xmax, 4, 1.0e-6
  end

  test "unions paths that meet during extraction and members that meet only after offset" do
    first = Smith.box(2, 3, 2)
    second = Smith.box(2, 3, 2, at: {0, 0, 4})
    shape = envelope(%{first: first, second: second}, @pull)
    assert {:ok, [_]} = OCEx.solids(shape)
    assert {:ok, volume} = OCEx.volume(shape)
    assert_in_delta volume, 2 * 3 * 11, 1.0e-6

    pair = Smith.compound([first, Smith.translate(first, {2.5, 0, 0})])
    expanded = envelope(pair, @pull ++ [clearance: 0.5])
    assert {:ok, [_]} = OCEx.solids(expanded)
  end

  test "a lateral round handle needs a continuous curved sweep, not just swept end faces" do
    handle = Smith.cylinder(2, 12) |> Smith.rotate({0, 1, 0}, 90)

    shape = envelope(handle, @pull)
    assert {:ok, volume} = OCEx.volume(shape)
    assert_in_delta volume, 12 * (:math.pi() * 2 * 2 + 4 * 5), 1.0e-5

    rounded = Smith.sphere(2)

    if Code.ensure_loaded?(OCEx) and function_exported?(OCEx, :swept_volume, 2) do
      assert {:ok, v} = OCEx.volume(envelope(rounded, @pull))
      assert_in_delta v, :math.pi() * (32 / 3 + 20), 1.0e-5
    else
      assert error(rounded, @pull) == :unsupported_operation
      nearly_axial = [direction: {1.0e-8, 0, 1}, distance: 100]
      assert error(Smith.cylinder(1, 3), nearly_axial) == :unsupported_operation
      tube = Smith.cut(handle, Smith.rotate(Smith.cylinder(1, 12), {0, 1, 0}, 90))
      assert error(tube, @pull) == :unsupported_operation
    end
  end

  test "named round sections leave distinct allowances, including beyond the seated tool" do
    round = fn x, r, length ->
      Smith.cylinder(r, length) |> Smith.rotate({0, 1, 0}, 90) |> Smith.translate({x, 8, 5})
    end

    sections = %{grip: round.(3, 3, 15), shaft: round.(18, 1, 20), cap: round.(1, 4, 2)}
    cutter = envelope(sections, @pull ++ [clearance: %{grip: 0.5, shaft: 0.25, cap: 0.75}])

    for {x, expected} <- [{2, 9.5}, {10, 7}, {28, 2.5}] do
      assert {:ok, slice} = OCEx.section(cutter, {x, 0, 0}, {1, 0, 0})
      assert {:ok, {{_, y0, z0}, {_, y1, z1}}} = OCEx.bounds(slice)
      assert_in_delta y1 - y0, expected, 1.0e-6
      assert_in_delta z1 - z0, expected + 5, 1.0e-6
    end
  end

  test "a near-tangent advance may not silently leave the tip at the seated position" do
    tool = Smith.polygon([{0, -0.1, 0}, {2000, 0, 0}, {0, 0.1, 0}]) |> Smith.extrude({0, 0, 1000})
    assert error(tool, direction: {1.0e-8, 0, 1}, distance: 1000) == :sweep_failed
  end

  test "a near-transverse section cannot be placed off-axis on a long handle" do
    cylinder = Smith.cylinder(1, 1_000_000)
    model = Smith.clearance_envelope(cylinder, direction: {1, 0, 5.0e-13}, distance: 5)

    case Smith.evaluate(model) do
      {:ok, result} ->
        assert {:ok, mid} = OCEx.section(result.shape, {0, 0, 800_000}, {0, 0, 1})
        assert {:ok, area} = OCEx.area(mid)
        assert_in_delta area, :math.pi() + 10, 1.0e-6

      {:error, %Smith.Error{reason: reason}} ->
        assert reason in [:sweep_failed, :unsupported_operation]
    end
  end

  test "reference and snapshot failures retain the recipe step and nested reason" do
    box = Smith.box(2, 2, 2)
    edge = Smith.line({0, 0, 0}, {1, 0, 0})
    assert error(edge, @pull) == :wrong_shape_type
    assert error(Smith.compound([box, edge]), @pull) == :wrong_shape_type
    assert error(%{tool: nil}, @pull) == :invalid_recipe
    assert {:ok, result} = Smith.evaluate(box)
    assert error(%{result | revision: "wrong"}, @pull) == :revision_mismatch

    assert %Smith.Error{operation: :box, step: 1, reason: :invalid_argument} =
             error(Smith.box(-1, 2, 2), @pull)
  end

  test "only an exact, unambiguous clearance map may describe named parts" do
    tool = Smith.box(1, 1, 1)
    assert error(%{}, @pull) == :invalid_options
    assert error(%{"" => tool}, @pull) == :invalid_name
    assert error(%{1 => tool}, @pull) == :invalid_name
    assert error(%{"tip" => tool, tip: tool}, @pull) == :duplicate_name
    assert error(%{tip: tool}, @pull ++ [clearance: %{"tip" => 0, tip: 1}]) == :duplicate_name

    for clearance <- [%{}, %{grip: 0}, %{tip: 0, grip: 0}, %{tip: -1}, %{tip: nil}] do
      assert error(%{tip: tool}, @pull ++ [clearance: clearance]) == :invalid_options
    end
  end

  test "rejects invalid motion, dimensions, duplicate and unknown options" do
    box = Smith.box(1, 1, 1)

    for direction <- [{0, 0, 0}, {1, 2}, {0, nil, 0}] do
      assert error(box, direction: direction, distance: 1) == :invalid_direction
    end

    for opts <- [
          [direction: {0, 0, 1}],
          [distance: 1],
          [direction: {0, 0, 1}, distance: 1.0e-7],
          [direction: {0, 0, 1}, distance: Integer.pow(10, 350)],
          @pull ++ [distance: 1],
          @pull ++ [clearence: 1],
          @pull ++ [clearance: -1],
          @pull ++ [clearance: 1.0e-7],
          @pull ++ [draft: -1],
          @pull ++ [draft: 90],
          @pull ++ [draft: :outward]
        ] do
      assert error(box, opts) == :invalid_options
    end
  end
end
