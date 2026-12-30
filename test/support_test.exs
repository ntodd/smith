defmodule Smith.SupportTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{PrintProfile, Support}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @span [from: {0, 0, 0}, to: {0, 0, 10}]

  property "the gap shortens only the local support axis, including oblique and reversed axes" do
    check all(
            {axis, transverse} <-
              member_of([
                {{0, 0, -1}, {0, 1, 0}},
                {{1, 0, 0}, {0, 0, 1}},
                {{0.6, 0, 0.8}, {0.8, 0, -0.6}}
              ]),
            length <- integer(2..30),
            width <- integer(2..10),
            gap <- member_of([0, 0.2, 0.4]),
            max_runs: @runs
          ) do
      {a, b, c} = axis

      rib =
        Support.rib(
          from: {3, -2, 1},
          to: {3 + length * a, -2 + length * b, 1 + length * c},
          width: width,
          thickness: 0.5,
          width_direction: transverse,
          contact_gap: gap
        )

      shape = solid(rib, width * 0.5 * (length - gap))
      assert {:ok, mesh} = OCEx.mesh(shape, 0.03)

      for {{u, v, w}, lo, hi} <- [{axis, 0, length - gap}, {transverse, -width / 2, width / 2}] do
        coords = for {x, y, z} <- mesh.vertices, do: (x - 3) * u + (y + 2) * v + (z - 1) * w
        assert_in_delta Enum.min(coords), lo, 1.0e-6
        assert_in_delta Enum.max(coords), hi, 1.0e-6
      end
    end
  end

  test "a single remaining layer is valid away from the origin" do
    shape =
      solid(
        Support.rib(from: {0, 0, 1.0}, to: {0, 0, 1.4}, width: 2, contact_gap: 0.2),
        2 * 0.42 * 0.2
      )

    assert {:ok, {_, {_, _, top}}} = OCEx.bounds(shape)
    assert_in_delta top, 1.2, 1.0e-6

    assert {:error, %Smith.Error{reason: :invalid_options}} =
             Support.rib(from: {0, 0, 1.0}, to: {0, 0, 1.399}, width: 2, contact_gap: 0.2)
  end

  test "profile gap and attached single-layer neck make different post tips" do
    profile = PrintProfile.new(:coarse, layer_height: 0.25, contact_gap: 0.5)
    opts = @span ++ [diameter: 4, profile: profile]
    gapped = solid(Support.post(opts), 4 * :math.pi() * 9.5)
    necked = solid(Support.post([neck_width: 1] ++ opts), :math.pi() * (4 * 9.75 + 0.25 * 0.25))
    assert {:ok, block} = OCEx.box(6, 6, 0.25)
    assert {:ok, tip} = OCEx.translate(block, {-3, -3, 9.75})
    assert_in_delta common_volume(gapped, tip), 0, 1.0e-7
    assert_in_delta common_volume(necked, tip), :math.pi() / 16, 1.0e-7
  end

  test "a web spans clear slots with a continuous cap" do
    web = Support.web(@span ++ [width: 11, thickness: 1, pillars: 3, contact_gap: 0])
    shape = solid(web, 3 * 9 + 11)
    assert {:ok, box} = OCEx.box(4, 2, 10)
    assert {:ok, slot} = OCEx.translate(box, {0.5, -1, 0})
    assert_in_delta common_volume(shape, slot), 4, 1.0e-7
  end

  test "a horizontal retention tab narrows only at its free end" do
    tab =
      Support.tab(
        from: {0, 0, 1},
        to: {-5, 0, 1},
        width: 4,
        width_direction: {0, 1, 0},
        neck_width: 1,
        neck_height: 1
      )

    shape = solid(tab, (4 * 4 + 1) * 0.2)
    assert {:ok, box} = OCEx.box(1, 4, 2)
    assert {:ok, tip} = OCEx.translate(box, {-5, -2, 0})
    assert_in_delta common_volume(shape, tip), 0.2, 1.0e-7
  end

  test "membranes and mouse ears start at the specified plane and extend along its normal" do
    membrane = Support.membrane(at: {1, 2, 3}, normal: {0, -1, 0}, width: 4, depth: 6)
    sheet = solid(membrane, 4 * 6 * 0.2)
    assert {:ok, {{_, y, _}, {_, top, _}}} = OCEx.bounds(sheet)
    assert_in_delta y, 1.8, 1.0e-6
    assert_in_delta top, 2, 1.0e-6

    ear = Support.mouse_ear(at: {3, 2, 1}, diameter: 8, thickness: 0.4, normal: {1, 0, 0})
    disk = solid(ear, :math.pi() * 16 * 0.4)
    assert {:ok, {{x, _, _}, {edge, _, _}}} = OCEx.bounds(disk)
    assert_in_delta x, 3, 1.0e-6
    assert_in_delta edge, 3.4, 1.0e-6
  end

  test "bad frames, unresolved dimensions, incompatible necks and excessive web spans fail early" do
    opts = @span ++ [width: 5, thickness: 1]

    for extra <- [
          [width: 4],
          [contact_gap: 10],
          [contact_gap: -1],
          [profile: :bad],
          [width_direction: {0, 0, 1}],
          [width_direction: {1, 0, 1}],
          [neck_height: 1],
          [neck_width: 5],
          [neck_width: 0.3],
          [neck_width: 1, neck_height: 10],
          [neck_width: 1, contact_gap: 0.2],
          [typo: true]
        ] do
      assert {:error, _} = Support.rib(opts ++ extra)
    end

    assert {:error, _} = Support.rib(Keyword.put(opts, :to, {0, 0, 0}))
    assert {:error, _} = Support.rib(Keyword.put(opts, :thickness, 0.1))
    assert {:error, _} = Support.rib(Keyword.put(opts, :from, {:a, 0, 0}))
    assert {:error, _} = Support.post(@span ++ [diameter: 0])
    assert {:error, _} = Support.web(opts ++ [pillars: 1_000_000])
    assert {:error, _} = Support.web(@span ++ [width: 100, thickness: 1, pillars: 2])
    assert {:error, _} = Support.mouse_ear(at: {0, 0, 0}, diameter: 5, thickness: 0.05)
    assert {:error, _} = Support.membrane(at: {0, 0, 0}, width: 5, depth: 3, normal: {0, 0, 0})
    rib = Support.rib(opts)
    assert {:error, _} = Support.evaluate(%{rib | options: []})
  end

  defp solid(recipe, expected) do
    assert {:ok, %Smith.Result{shape: shape}} = Support.evaluate(recipe)
    assert {:ok, [_]} = OCEx.solids(shape)
    assert {:ok, volume} = OCEx.volume(shape)
    assert_in_delta volume, expected, 1.0e-6
    shape
  end

  defp common_volume(a, b) do
    assert {:ok, common} = OCEx.common(a, b)
    assert {:ok, volume} = OCEx.volume(common)
    volume
  end
end
