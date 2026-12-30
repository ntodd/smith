defmodule Smith.PrintProfileTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{PrintProfile, PrintPlacement, Geometry}

  test "material overrides keep machine calibration separate from the intended fit" do
    pla = PrintProfile.new(:bench, hole_compensation: 0.14, press_fit_clearance: -0.1)
    petg = PrintProfile.override(pla, material: :petg, maximum_bridge: 8, sliding_clearance: 0.35)
    assert petg.hole_compensation == pla.hole_compensation
    assert petg.press_fit_clearance == -0.1
    assert petg.maximum_bridge == 8
    refute pla.maximum_bridge == petg.maximum_bridge
    refute pla.revision == petg.revision
    assert pla == PrintProfile.override(pla, [])
    assert :ok = PrintProfile.validate(petg)
    assert {:error, :revision_mismatch} = PrintProfile.validate(%{pla | maximum_bridge: 99})

    for material <- [:pla, :petg, :abs],
        do: assert(:ok == PrintProfile.validate(PrintProfile.preset(material)))
  end

  test "print variation is unknown until measured and belongs to one process" do
    pla = PrintProfile.preset(:pla)
    assert {nil, nil, nil} == {pla.hole_variation, pla.shaft_variation, pla.xy_variation}

    measured = PrintProfile.override(pla, hole_compensation: 0.12, hole_variation: 0.06)
    assert measured.hole_variation == 0.06
    assert measured.shaft_variation == nil
    refute measured.revision == pla.revision

    # Design limits do not affect how repeatable the printer is.
    assert PrintProfile.override(measured, minimum_wall: 1.2).hole_variation == 0.06
    assert PrintProfile.override(measured, layer_height: 0.2).hole_variation == 0.06

    for change <- [material: :petg, nozzle_diameter: 0.6, extrusion_width: 0.5, layer_height: 0.3] do
      changed = PrintProfile.override(measured, [change])
      assert changed.hole_variation == nil, "kept after #{inspect(change)}"
      # The compensation is still the best starting point for the next coupon.
      assert changed.hole_compensation == 0.12
      assert :ok = PrintProfile.validate(changed)
      again = PrintProfile.override(measured, [change, hole_variation: 0.09])
      assert again.hole_variation == 0.09
    end

    for bad <- [-0.1, "0.1", :unknown] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               PrintProfile.override(pla, hole_variation: bad)
    end
  end

  test "an unmeasured profile keeps its revision from earlier releases" do
    assert PrintProfile.preset(:pla).revision ==
             "63844be731514de3e535b9dbf3099bfb6ffa58de0dfb2041967452fd68d8499a"
  end

  test "invalid process data is rejected before analysis" do
    for opts <- [
          [nozzle_diameter: 0],
          [maximum_overhang: 91],
          [minimum_wall: nil],
          [layer_height: -1],
          [minimum_bridge: 10],
          [sliding_clearance: -1],
          [contact_gap: 0.1, contact_gap: 0.2],
          [material: ""]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} = PrintProfile.new(:workshop, opts)
    end
  end

  @tag :tmp_dir
  test "build direction and print rotation describe the same physical print", %{tmp_dir: root} do
    {:ok, part} = Smith.box(2, 5, 8, at: {1, 8, -5}) |> Smith.evaluate()

    assert {:ok, a} =
             Smith.export(part, root,
               name: "side",
               build_direction: {0, 2, 0},
               on_bed: true,
               formats: [:stl]
             )

    assert {:ok, b} =
             Smith.export(part, root,
               name: "rotated",
               print_rotation: {{1, 0, 0}, 90},
               on_bed: true,
               formats: [:stl]
             )

    assert File.read!(a.stl) == File.read!(b.stl)

    for opts <- [
          [build_direction: {0, 0, 0}],
          [print_rotation: {{1, 0, 0}, 90}, build_direction: {0, 1, 0}]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               Smith.export(part, root, [name: "bad"] ++ opts)
    end
  end

  property "printed vertex locations agree with native placements and invert to model coordinates" do
    check all(
            x <- integer(-4..4),
            y <- integer(-4..4),
            z <- integer(-4..4),
            {x, y, z} != {0, 0, 0},
            max_runs: String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
          ) do
      {:ok, shape} = OCEx.box(3, 4, 6)

      {:ok, printed, pose} =
        PrintPlacement.resolve(shape, build_direction: {x, y, z}, on_bed: true)

      {:ok, up} = Geometry.unit({x, y, z})
      assert Geometry.norm(Geometry.vector(PrintPlacement.up(pose), up)) < 1.0e-7
      {:ok, vertices} = OCEx.vertices(printed)

      for vertex <- vertices do
        {:ok, point} = OCEx.point(vertex)
        world = PrintPlacement.unplace(pose, point)

        assert Enum.all?(Enum.zip(Tuple.to_list(world), [3, 4, 6]), fn {v, extent} ->
                 abs(v) < 1.0e-7 or abs(v - extent) < 1.0e-7
               end)

        assert Geometry.norm(Geometry.vector(PrintPlacement.point(pose, world), point)) < 1.0e-7
      end
    end
  end
end
