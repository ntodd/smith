defmodule Smith.ClearanceTest do
  use ExUnit.Case, async: true
  alias Smith.{Inspection, Material, Part}

  @block Smith.box(20, 20, 20)
  @far Smith.box(1, 1, 1, at: {100, 0, 0})
  @buried Smith.box(2, 2, 2, at: {9, 9, 9})

  test "the query reports the gap, its witnesses and both revisions" do
    assert {:ok, pin} = Smith.box(4, 4, 4, at: {20.3, 0, 0}) |> Smith.evaluate()
    assert {:ok, block} = Smith.evaluate(@block)
    assert {:ok, gap} = Inspection.clearance(pin, against: block)
    assert_in_delta gap.measured, 0.3, 1.0e-9
    assert gap.interference_mm3 == 0.0
    assert gap.bounds == nil
    assert gap.unit == :mm
    assert gap.revisions == {pin.revision, block.revision}
    assert_in_delta elem(gap.point_a, 0), 20.3, 1.0e-9
    assert_in_delta elem(gap.point_b, 0), 20, 1.0e-9
  end

  test "material buried inside one member of a compound has no gap" do
    for body <- [@block, Smith.compound([@block, @far]), Smith.compound([@block, @block])] do
      assert {:ok, gap} = Inspection.clearance(@buried, against: body)
      assert gap.measured == 0.0
      assert_in_delta gap.interference_mm3, 8, 1.0e-9
      assert {{_, _, _}, {_, _, _}} = gap.bounds

      assert {:ok, report} =
               Inspection.run(%{pin: @buried, body: body},
                 checks: [{:clearance, :pin, :body, minimum: 0, tolerance: 1.0e-6}]
               )

      assert [%{status: :failed, measured: measured} = check] = report.checks
      assert measured == 0.0
      assert_in_delta check.interference_mm3, 8, 1.0e-9
    end
  end

  test "overlapping members of one body are counted once" do
    doubled = Smith.compound([Smith.box(4, 4, 4), Smith.box(4, 4, 4, at: {1, 0, 0})])

    assert {:ok, gap} =
             Inspection.clearance(doubled, against: Smith.box(10, 10, 10, at: {2, 0, 0}))

    # Union spans x 0..5, so 3 × 4 × 4 mm lies inside the block.
    assert_in_delta gap.interference_mm3, 48, 1.0e-6
  end

  test "touching faces are contact, not interference" do
    assert {:ok, gap} = Inspection.clearance(@block, against: Smith.box(5, 5, 5, at: {20, 0, 0}))
    assert_in_delta gap.measured, 0, 1.0e-9
    assert gap.interference_mm3 == 0.0
  end

  test "a material part is measured as its combined body" do
    part =
      Part.new(:badge)
      |> Part.region(:base, Smith.box(4, 4, 1), material: Material.new(:white, color: "#FFFFFF"))
      |> Part.region(:cap, Smith.box(4, 4, 1, at: {0, 0, 1}),
        material: Material.new(:black, color: "#000000")
      )

    assert {:ok, gap} = Inspection.clearance(part, against: Smith.box(4, 4, 1, at: {0, 0, 2.25}))
    assert_in_delta gap.measured, 0.25, 1.0e-9
  end

  test "shapes without solids and failed recipes return tagged errors" do
    assert {:error, :wrong_shape_type} =
             Inspection.clearance(Smith.Sketch.rectangle(2, 2), against: @block)

    assert {:error, %Smith.Error{operation: :box}} =
             Inspection.clearance(@block, against: Smith.box(0, 1, 1))
  end

  test "a travel report serializes without its native snapshots" do
    assert {:ok, travel} =
             Inspection.travel(Smith.box(1, 1, 1),
               against: %{stop: Smith.box(1, 1, 1, at: {5, 0, 0})},
               direction: {1, 0, 0},
               distance: 6,
               method: :sampled,
               resolution: 1,
               tolerance: 1.0e-6
             )

    assert {:ok, json} = Inspection.json(travel)
    data = JSON.decode!(json)
    assert data["schema_version"] == 1
    assert data["units"] == "mm"
    assert data["kind"] == "travel"
    assert data["status"] == "failed"
    assert data["analysis"]["coverage"] == "sampled"
    assert data["first_contact"]["at"] == 4
    refute Map.has_key?(data, "sources")
    assert {:error, :invalid_argument} = Inspection.json(%{status: :passed})
  end

  test "distant material does not change how loose geometry is measured" do
    cube = &Smith.box(1, 1, 1, at: {&1, 0, 0})
    edge = Smith.line({4, 0.5, 0.5}, {4.9, 0.5, 0.5})

    for body <- [[cube.(0), edge], [cube.(0), edge, cube.(10)]] do
      assert {:ok, gap} = Smith.Inspection.clearance(Smith.compound(body), against: cube.(5))
      assert_in_delta gap.measured, 0.1, 1.0e-9
    end
  end
end
