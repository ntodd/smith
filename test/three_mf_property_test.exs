defmodule Smith.ThreeMFPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Smith.Test.ThreeMF
  alias Smith.{Material, Mesh, Part}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  # Two material IDs share a color. The fourth and fifth steps reuse IDs.
  @palette [{"sea & sky", "#145A9C"}, {"foam", "#FFFFFF"}, {"blue Ω", "#145A9C"}]
  @rotations [nil, {{1, 0, 0}, 90}, {{0, 1, 0}, -90}, {{1, 1, 1}, 120}, {{0, 0, 1}, 30}]

  defp point, do: tuple({integer(-30..30), integer(-30..30), integer(-30..30)})

  @tag :tmp_dir
  property "3MF preserves each stepped region's material and placed geometry", %{tmp_dir: root} do
    check all(
            origin <- point(),
            depth <- integer(1..20),
            sizes <-
              list_of(tuple({integer(1..24), integer(1..24)}), min_length: 2, max_length: 5),
            first <- integer(0..(length(@palette) - 1)),
            rotation <- member_of(@rotations),
            placement <- one_of([constant(:bed), point()]),
            max_runs: @runs
          ) do
      regions = steps(sizes, origin, depth, first)
      part = Enum.reduce(regions, Part.new(:steps), &add_step/2)
      assert {:ok, result} = Smith.evaluate(part)

      opts = if placement == :bed, do: [on_bed: true], else: [print_offset: placement]

      opts =
        [name: "steps", formats: [:three_mf], print_rotation: rotation, display_offset: {5, 6, 7}] ++
          opts

      assert {:ok, files} = Smith.export(result, root, opts)

      # The only data read from the export record is the path to the archive.
      offset = offset(placement, regions, rotation)
      check_archive(model_xml(files.three_mf), regions, rotation, offset)
    end
  end

  defp steps(sizes, {x, y, z}, depth, first) do
    {regions, _} =
      sizes
      |> Enum.with_index()
      |> Enum.map_reduce(x, fn {{w, h}, i}, left ->
        material = Enum.at(@palette, rem(first + i, length(@palette)))

        step = %{
          name: "step <#{i}>",
          at: {left, y, z},
          size: {w / 2, depth, h / 2},
          material: material
        }

        {step, left + w / 2}
      end)

    regions
  end

  defp add_step(%{size: {w, d, h}, material: {id, color}} = step, part) do
    Part.region(part, step.name, Smith.box(w, d, h, at: step.at),
      material: Material.new(id, color: color)
    )
  end

  # The expected frame comes from the corners of the original boxes, without
  # calling the placement code or reading the exporter's verification report.
  defp corners(%{at: {x, y, z}, size: {w, d, h}}) do
    for a <- [x, x + w], b <- [y, y + d], c <- [z, z + h], do: {a, b, c}
  end

  defp rotate(p, nil), do: p
  defp rotate({x, y, z}, {{1, 0, 0}, 90}), do: {x, -z, y}
  defp rotate({x, y, z}, {{0, 1, 0}, -90}), do: {-z, y, x}
  defp rotate({x, y, z}, {{1, 1, 1}, 120}), do: {z, x, y}

  defp rotate({x, y, z}, {{0, 0, 1}, 30}) do
    cos = :math.sqrt(3) / 2
    {x * cos - y / 2, x / 2 + y * cos, z}
  end

  defp offset(:bed, regions, rotation) do
    points = for step <- regions, p <- corners(step), do: rotate(p, rotation)

    [{x0, x1}, {y0, y1}, {z0, _}] =
      for i <- 0..2, do: Enum.min_max(Enum.map(points, &elem(&1, i)))

    {-(x0 + x1) / 2, -(y0 + y1) / 2, -z0}
  end

  defp offset(point, _, _), do: point

  defp check_archive(model, regions, rotation, offset) do
    assert model.attrs["unit"] == "millimeter"
    [%{name: "item"} = item] = one(model, "build").children
    resources = one(model, "resources")
    table = one(resources, "basematerials")
    assert length(table.children) == length(Enum.uniq_by(regions, & &1.material))

    # Only dependencies constrain resource order. Each mesh uses the table,
    # and the parent references every mesh, in any order.
    [^table | nodes] = resources.children
    assert length(nodes) == length(regions) + 1

    for node <- nodes do
      assert node.name == "object"
      assert node.attrs["type"] == "model"
    end

    for resource <- [table | nodes], do: assert(String.to_integer(resource.attrs["id"]) > 0)
    objects = Map.new(nodes, &{&1.attrs["id"], &1})
    assert map_size(objects) == length(nodes)
    refute Map.has_key?(objects, table.attrs["id"])
    parent = Map.fetch!(objects, item.attrs["objectid"])
    assert List.last(nodes) == parent
    assert parent.attrs["name"] == "steps"
    refute parent.attrs["pid"] || parent.attrs["pindex"]
    parts = one(parent, "components").children
    expected = Map.new(regions, &{&1.name, &1})

    names =
      for component <- parts do
        assert component.name == "component"
        refute component.attrs["transform"]
        object = Map.fetch!(objects, component.attrs["objectid"])
        step = Map.fetch!(expected, object.attrs["name"])
        assert material(object, table) == step.material
        mesh = one(object, "mesh")
        check_faces(read_mesh(mesh), step)
        check_mesh(read_mesh(mesh, item.attrs["transform"]), step, rotation, offset)
        step.name
      end

    assert Enum.sort(names) == Enum.sort(Map.keys(expected))
  end

  defp material(object, table) do
    assert object.attrs["pid"] == table.attrs["id"]
    index = String.to_integer(object.attrs["pindex"])
    assert index >= 0
    base = Enum.fetch!(table.children, index)
    assert base.name == "base"

    # A face-level override would bypass the material assigned to the object.
    for t <- one(one(object, "mesh"), "triangles").children do
      refute Enum.any?(~w(pid p1 p2 p3), &Map.has_key?(t.attrs, &1))
    end

    {base.attrs["name"], base.attrs["displaycolor"]}
  end

  # In the original part frame every facet must lie on a box face. This
  # allows further subdivision while excluding equal-volume dents and bumps.
  defp check_faces(mesh, %{at: {x, y, z}, size: {w, d, h}}) do
    bounds = [{0, x, x + w}, {1, y, y + d}, {2, z, z + h}]

    for point <- mesh.vertices, {axis, lo, hi} <- bounds do
      value = elem(point, axis)
      assert value >= lo - 1.0e-6 and value <= hi + 1.0e-6
    end

    points = List.to_tuple(mesh.vertices)
    planes = for {axis, lo, hi} <- bounds, value <- [lo, hi], do: {axis, value}

    for {a, b, c} <- mesh.triangles do
      triangle = [elem(points, a), elem(points, b), elem(points, c)]

      assert Enum.any?(planes, fn {axis, value} ->
               Enum.all?(triangle, &(abs(elem(&1, axis) - value) < 1.0e-6))
             end)
    end
  end

  defp check_mesh(mesh, %{size: {w, d, h}} = step, rotation, {dx, dy, dz}) do
    checks = Mesh.inspect(mesh)
    assert checks.watertight and checks.winding_consistent
    assert checks.components == 1
    assert_in_delta checks.volume, w * d * h, 1.0e-6

    # Unreferenced vertices cannot serve as witnesses for printed corners.
    used = for {a, b, c} <- mesh.triangles, i <- [a, b, c], into: MapSet.new(), do: i
    assert MapSet.size(used) == length(mesh.vertices)

    for corner <- corners(step) do
      {x, y, z} = rotate(corner, rotation)

      assert Enum.any?(mesh.vertices, fn {a, b, c} ->
               abs(a - x - dx) < 1.0e-6 and abs(b - y - dy) < 1.0e-6 and abs(c - z - dz) < 1.0e-6
             end)
    end
  end
end
