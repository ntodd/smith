defmodule Smith.ExportPreviewTest do
  use ExUnit.Case, async: true
  alias Smith.{Material, Mesh, Part, Plane, Sketch}

  # OCCT's surface type of a plane in OCEx.mesh/3
  @plane 0
  @turn {{1, 2, 3}, 50}
  @shift {7, -8, 9}

  @pitch 6.4
  # With OCCT 7.9.3, this size loses triangles of both large faces at the preview settings.
  defp perforated_plate do
    holes =
      for x <- 0..24, z <- 0..5 do
        Smith.box(@pitch / 2, 3, @pitch / 2, at: {(x + 0.25) * @pitch, -1, (z + 0.25) * @pitch})
      end

    window =
      Sketch.rounded_rectangle(16, 6 * @pitch - 4, 1.5,
        at: {25 * @pitch + 10, 3 * @pitch},
        on: Plane.xz(y: 2)
      )
      |> Smith.extrude(3)

    Smith.box(25 * @pitch + 20, 1, 6 * @pitch) |> Smith.cut(window) |> Smith.cut(holes)
  end

  # Both pins are one region. Their radius is too small for the volume check
  # at the preview settings, so the preview has to come from the print mesh.
  defp pinned_plate do
    pins =
      Smith.compound([Smith.cylinder(1, 3, at: {3, 3, 2}), Smith.cylinder(1, 3, at: {15, 7, 2})])

    Part.new(:marker)
    |> Part.region(:base, Smith.box(20, 10, 2), material: Material.new(:white, color: "#FFFFFF"))
    |> Part.region(:pins, pins, material: Material.new(:ink, color: "#000000"))
  end

  defp drilled_block do
    Smith.box(20, 12, 6, at: {30, 40, 50})
    |> Smith.cut(Smith.cylinder(1.5, 10, at: {34, 43, 48}))
  end

  defp published(root) do
    root |> Path.join("current.json") |> File.read!() |> JSON.decode!() |> Map.fetch!("models")
  end

  defp decode(%{"vertices" => vertices, "triangles" => triangles} = mesh) do
    %{
      vertices: Enum.map(vertices, &List.to_tuple/1),
      triangles: Enum.map(triangles, &List.to_tuple/1),
      triangles_per_face: mesh["triangles_per_face"],
      face_types: mesh["face_types"]
    }
  end

  defp assert_closed(mesh, shells, volume) do
    report = mesh |> Mesh.weld() |> Mesh.inspect()
    assert report.watertight
    assert report.winding_consistent
    assert report.components == shells
    assert_in_delta report.volume / volume, 1, 0.005
  end

  # Viewers average the normals of a vertex, so faces must not share one.
  defp assert_faces(mesh, shape) do
    {:ok, faces} = OCEx.faces(shape)
    assert length(mesh.triangles_per_face) == length(faces)
    assert length(mesh.face_types) == length(faces)
    assert Enum.sum(mesh.triangles_per_face) == length(mesh.triangles)

    {groups, []} = Enum.map_reduce(mesh.triangles_per_face, mesh.triangles, &Enum.split(&2, &1))

    used =
      Enum.map(groups, fn group -> group |> Enum.flat_map(&Tuple.to_list/1) |> Enum.uniq() end)

    assert used |> Enum.concat() |> Enum.uniq() |> length() == used |> Enum.concat() |> length()

    points = List.to_tuple(mesh.vertices)

    for {group, @plane} <- Enum.zip(groups, mesh.face_types) do
      [first | rest] = Enum.map(group, &normal(&1, points))
      for n <- rest, do: assert_in_delta(Plane.dot(first, n), 1, 1.0e-6)
    end
  end

  defp normal({a, b, c}, points) do
    a = elem(points, a)
    n = cross(Plane.sub(elem(points, b), a), Plane.sub(elem(points, c), a))
    Plane.scale(n, 1 / :math.sqrt(Plane.dot(n, n)))
  end

  defp cross({a, b, c}, {x, y, z}), do: {b * z - c * y, c * x - a * z, a * y - b * x}

  defp bounds(vertices) do
    for axis <- 0..2, do: vertices |> Enum.map(&elem(&1, axis)) |> Enum.min_max()
  end

  defp assert_same_bounds(left, right, delta \\ 1.0e-5) do
    for {{a, b}, {c, d}} <- Enum.zip(bounds(left), bounds(right)) do
      assert_in_delta a, c, delta
      assert_in_delta b, d, delta
    end
  end

  # Moves the evaluated shape natively, independently of the exporter's point transform.
  defp displayed(shape, placement, orientation, offset) do
    {:ok, shape} =
      if orientation == :print,
        do: Smith.PrintPlacement.place(shape, placement),
        else: {:ok, shape}

    {:ok, shape} = OCEx.translate(shape, offset)
    shape
  end

  defp vertices(shape, tolerance, angular) do
    {:ok, mesh} = OCEx.mesh(shape, tolerance, angular)
    mesh.vertices
  end

  @tag :tmp_dir
  test "the preview of a perforated plate has no gaps", %{tmp_dir: root} do
    {:ok, result} = Smith.evaluate(perforated_plate())

    {:ok, record} =
      Smith.export(result, root,
        name: "perforated",
        tolerance: 0.015,
        angular_tolerance: 0.3,
        display_orientation: :installed,
        formats: [:stl, :three_mf]
      )

    assert record.verification.mesh.watertight
    [model] = published(root)

    for mesh <- [record.mesh, decode(model["mesh"])] do
      assert_closed(mesh, 1, record.volume)
      assert_faces(mesh, result.shape)
      assert_same_bounds(mesh.vertices, [{0, 0, 0}, {180, 1, 38.4}])
    end
  end

  @tag :tmp_dir
  test "a plain solid and every region of a multipart are closed on their own", %{tmp_dir: root} do
    {:ok, block} = Smith.evaluate(drilled_block())
    {:ok, part} = Smith.evaluate(pinned_plate())

    {:ok, [solid, marker]} =
      Smith.Export.write_many(
        [
          {block, [name: "solid", formats: [:stl]]},
          {part, [name: "marker", formats: [:three_mf], angular_tolerance: 0.1]}
        ],
        root
      )

    [solid_model, marker_model] = published(root)

    for mesh <- [solid.mesh, decode(solid_model["mesh"])] do
      assert_closed(mesh, 1, 20 * 12 * 6 - :math.pi() * 2.25 * 6)
      assert_faces(mesh, block.shape)
    end

    for mesh <- [marker.mesh, decode(marker_model["mesh"])] do
      assert_closed(mesh, 1, 400 + 6 * :math.pi())
      assert_faces(mesh, part.shape)
    end

    saved = Enum.map(marker_model["regions"], &decode(&1["mesh"]))

    for [base, pins] <- [Enum.map(marker.regions, & &1.mesh), saved] do
      [base_region, pin_region] = part.regions
      assert_closed(base, 1, 400)
      assert_faces(base, base_region.result.shape)
      assert_closed(pins, 2, 6 * :math.pi())
      assert_faces(pins, pin_region.result.shape)
    end
  end

  # The block passes at the preview settings. The pins are too small and
  # take the print mesh, which starts in another frame for a whole part
  # than for a region.
  for orientation <- [:installed, :print], placement <- [:on_bed, :print_offset] do
    @tag :tmp_dir
    test "#{orientation} previews apply #{placement} and the display offset once", %{
      tmp_dir: root
    } do
      orientation = unquote(orientation)
      bed = if unquote(placement) == :on_bed, do: [on_bed: true], else: [print_offset: {4, 5, 6}]

      opts =
        bed ++
          [
            formats: [:stl, :three_mf],
            angular_tolerance: 0.05,
            print_rotation: @turn,
            display_orientation: orientation,
            display_offset: @shift
          ]

      {:ok, block} = Smith.evaluate(drilled_block())
      {:ok, pin} = Smith.cylinder(1, 5, at: {34, 43, 50}) |> Smith.evaluate()
      {:ok, part} = pinned_plate() |> Smith.evaluate()

      for {source, name} <- [{block, "block"}, {pin, "pin"}] do
        {:ok, record} = Smith.export(source, root, [name: name] ++ opts)
        placement = record.verification.print_placement
        expected = displayed(source.shape, placement, orientation, @shift)
        assert_closed(record.mesh, 1, record.volume)
        assert_faces(record.mesh, source.shape)
        assert_same_bounds(record.mesh.vertices, vertices(expected, 0.03, 0.05), 0.05)
      end

      {:ok, record} = Smith.export(part, root, [name: "marker"] ++ opts)
      placement = record.verification.print_placement
      [base, pins] = record.regions
      assert_closed(record.mesh, 1, record.volume)
      assert_closed(base.mesh, 1, 400)
      assert_closed(pins.mesh, 2, 6 * :math.pi())

      for {mesh, shape} <- [
            {record.mesh, part.shape}
            | Enum.zip_with(record.regions, part.regions, &{&1.mesh, &2.result.shape})
          ] do
        expected = displayed(shape, placement, orientation, @shift)
        assert_same_bounds(mesh.vertices, vertices(expected, 0.03, 0.05), 0.05)
      end
    end
  end

  @tag :tmp_dir
  test "holes and regions stay in place when the print mesh becomes the preview", %{tmp_dir: root} do
    {:ok, part} = Smith.evaluate(pinned_plate())
    {:ok, block} = Smith.evaluate(drilled_block())

    for orientation <- [:installed, :print] do
      opts = [
        formats: [:three_mf],
        angular_tolerance: 0.05,
        print_rotation: @turn,
        on_bed: true,
        display_orientation: orientation,
        display_offset: @shift
      ]

      {:ok, drilled} = Smith.export(block, root, [name: "block"] ++ opts)
      {:ok, marker} = Smith.export(part, root, [name: "marker"] ++ opts)

      to_model = fn record, p ->
        p = Plane.sub(p, @shift)

        if orientation == :print,
          do: Smith.PrintPlacement.unplace(record.verification.print_placement, p),
          else: p
      end

      hole = cylinder_points(drilled.mesh) |> Enum.map(&to_model.(drilled, &1))
      assert hole != []

      for {x, y, _} <- hole,
          do: assert_in_delta(:math.sqrt((x - 34) ** 2 + (y - 43) ** 2), 1.5, 1.0e-5)

      [_, pins] = marker.regions

      assert length(pins.mesh.triangles) ==
               Enum.at(marker.verification.regions, 1).checks.triangles

      for mesh <- [pins.mesh, marker.mesh] do
        points = cylinder_points(mesh) |> Enum.map(&to_model.(marker, &1))
        {left, right} = Enum.split_with(points, &(elem(&1, 0) < 9))

        for {group, {cx, cy}} <- [{left, {3, 3}}, {right, {15, 7}}] do
          assert group != []

          for {x, y, _} <- group,
              do: assert_in_delta(:math.sqrt((x - cx) ** 2 + (y - cy) ** 2), 1, 1.0e-5)

          {low, high} = group |> Enum.map(&elem(&1, 2)) |> Enum.min_max()
          assert_in_delta low, 2, 1.0e-5
          assert_in_delta high, 5, 1.0e-5
        end
      end
    end
  end

  defp cylinder_points(mesh) do
    points = List.to_tuple(mesh.vertices)

    {groups, []} = Enum.map_reduce(mesh.triangles_per_face, mesh.triangles, &Enum.split(&2, &1))

    for {group, 1} <- Enum.zip(groups, mesh.face_types),
        triangle <- group,
        index <- Tuple.to_list(triangle),
        uniq: true,
        do: elem(points, index)
  end

  @tag :tmp_dir
  test "the preview keeps its own settings when it passes", %{tmp_dir: root} do
    {:ok, result} = Smith.cylinder(10, 5) |> Smith.evaluate()
    {:ok, record} = Smith.export(result, root, name: "disc", angular_tolerance: 0.05)
    {:ok, mesh} = OCEx.mesh(result.shape, 0.03, 0.5)
    assert record.mesh.triangles == mesh.triangles
    assert length(record.mesh.triangles) < record.verification.mesh.triangles
  end

  @tag :tmp_dir
  test "a part far from the origin still has a preview", %{tmp_dir: root} do
    {:ok, result} = Smith.box(2, 3, 4) |> Smith.evaluate()

    {:ok, record} =
      Smith.export(result, root, name: "far", display_offset: {1.0e7, -1.0e7, 1.0e7})

    assert_same_bounds(record.mesh.vertices, [
      {1.0e7, -1.0e7, 1.0e7},
      {10_000_002, -9_999_997, 10_000_004}
    ])
  end

  # Floats are 2 mm apart at this distance, so the cube and the pins collapse.
  @tag :tmp_dir
  test "a preview that cannot be valid leaves the last manifest in place", %{tmp_dir: root} do
    {:ok, result} = Smith.box(1, 1, 1) |> Smith.evaluate()
    {:ok, part} = Smith.evaluate(pinned_plate())
    {:ok, _} = Smith.export(result, root, name: "part")
    path = Path.join(root, "current.json")
    before = File.read!(path)
    opts = [name: "part", angular_tolerance: 0.1, display_offset: {1.0e16, 1.0e16, 1.0e16}]

    assert {:error, {:invalid_preview_mesh, :invalid_print_mesh}} =
             Smith.export(result, root, opts)

    assert {:error, {:region, "pins", {:invalid_preview_mesh, _}}} =
             Smith.export(part, root, opts)

    assert {:error, {:export_failed, "part", {:invalid_preview_mesh, _}}} =
             Smith.Export.write_many([{result, [name: "other"]}, {result, opts}], root)

    assert File.read!(path) == before
  end
end
