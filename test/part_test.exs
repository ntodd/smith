defmodule Smith.PartTest do
  use ExUnit.Case, async: true
  alias Smith.{Inspection, Material, Mesh, Part}

  # A 10 × 4 × 2 block. Its top row is red, yellow, blue, yellow, red.
  # The two red islands share a mesh. The yellow regions share a material.
  defp stripe(x), do: Smith.box(2, 4, 1, at: {x, 0, 1})

  defp block do
    gold = Material.new("Y & Ω", color: "#ffdd00")

    Part.new(~s(Block "A"))
    |> Part.region(:base, Smith.box(10, 4, 1), material: Material.new(:white, color: "#FFFFFF"))
    |> Part.region(:ends, Smith.compound([stripe(0), stripe(8)]),
      material: Material.new(:red, color: "#FF0000")
    )
    |> Part.region("left <stripe>", stripe(2), material: gold)
    |> Part.region(:middle, stripe(4), material: Material.new(:blue, color: "#0000FF"))
    |> Part.region(:right, stripe(6), material: gold)
  end

  test "regions remain identifiable in inspection, headless rendering and interactive previews" do
    assert {:ok, result} = Smith.evaluate(block())

    assert Enum.map(result.regions, & &1.material.id) == [
             "white",
             "red",
             "Y & Ω",
             "blue",
             "Y & Ω"
           ]

    assert {:ok, report} =
             Inspection.run(%{block: result}, checks: [{:topology, :block, :solids, expected: 1}])

    assert report.status == :passed
    assert_in_delta report.models["block"].volume_mm3, 80, 1.0e-6
    assert {:ok, faces} = OCEx.faces(result.shape)
    assert length(faces) == 6
    {:ok, json} = Inspection.json(report)
    regions = JSON.decode!(json)["models"]["block"]["regions"]
    assert Enum.at(regions, 2)["material"] == %{"id" => "Y & Ω", "color" => "#FFDD00"}
    assert Enum.at(regions, 2)["name"] == "left <stripe>"
    assert {:ok, data} = Smith.Kino.Data.build(result, [])
    assert data.revision == result.revision
    assert length(data.triangle_colors) == length(data.triangles)
    assert Enum.frequencies(data.triangle_colors)[[255, 221, 0]] == 24
    assert data.regions == report.models["block"].regions
    assert %Kino.JS{} = Smith.Kino.render(result)
    assert {:ok, png} = Smith.Render.png(block(), view: :top, width: 120, height: 80)

    assert png_regions(png) == regions
  end

  # iTXt, uncompressed, with empty language and translated-keyword fields.
  defp png_regions(png) do
    {at, _} = :binary.match(png, "iTXtSmith" <> <<0, 0, 0, 0, 0>>)
    <<size::32>> = binary_part(png, at - 4, 4)
    json = binary_part(png, at + 14, size - 10)
    JSON.decode!(json)["regions"]
  end

  defp pair(x, tolerance) do
    mat = Material.new(:red, color: "#FF0000")

    Part.new(:pair, volume_tolerance: tolerance)
    |> Part.region(:first, stripe(0), material: mat)
    |> Part.region(:second, stripe(x), material: Material.new(:other, color: "#FF0000"))
  end

  test "enforces intersection volume in cubic mm and identifies both regions" do
    assert {:ok, _} = Smith.evaluate(pair(2, 0))
    assert {:ok, _} = Smith.evaluate(pair(1.99, 0.041))

    assert {:error, {:region_overlap, "first", "second", volume}} =
             Smith.evaluate(pair(1.99, 0.039))

    assert_in_delta volume, 0.04, 1.0e-7
    assert {:error, {:region_overlap, "first", "second", _}} = Smith.evaluate(pair(0, 0))
    assert {:error, :invalid_options} = Smith.evaluate(pair(2, -1))
  end

  test "validates deferred recipes and rejects ambiguous assignments" do
    material = Material.new(:red, color: "#FF0000")
    part = Part.new(:block) |> Part.region(:one, stripe(0), material: material)
    assert {:error, :no_regions} = Smith.evaluate(Part.new(:empty))

    assert {:error, :duplicate_region} =
             Smith.evaluate(Part.region(part, "one", stripe(2), material: material))

    assert {:error, {:conflicting_material, "red"}} =
             Smith.evaluate(
               Part.region(part, :two, stripe(2), material: Material.new("red", color: "#000001"))
             )

    assert {:error, :invalid_material} =
             Smith.evaluate(
               Part.region(part, :two, stripe(2), material: Material.new(:bad, color: "#abcd"))
             )

    assert {:error, :invalid_name} =
             Smith.evaluate(Part.region(part, "bad\x00", stripe(2), material: material))

    {:ok, face} = Smith.evaluate(Smith.Sketch.rectangle(4, 2))

    assert {:error, {:region, "flat", :no_solids}} =
             Smith.evaluate(
               Part.region(
                 part,
                 :flat,
                 Smith.from_result(face),
                 material: material
               )
             )

    assert {:error, {:region, "bad", %Smith.Error{}}} =
             Smith.evaluate(Part.region(part, :bad, Smith.box(-1, 1, 1), material: material))
  end

  @tag :tmp_dir
  test "the solids within one region form a union before volume checks and export", %{
    tmp_dir: root
  } do
    bars = Smith.compound([Smith.box(4, 4, 1), Smith.box(4, 4, 1, at: {2, 0, 0})])

    assert {:ok, result} =
             Part.new(:bars)
             |> Part.region(:bar, bars, material: Material.new(:black, color: "#000000"))
             |> Smith.evaluate()

    assert {:ok, volume} = OCEx.volume(result.shape)
    assert_in_delta volume, 24, 1.0e-7
    assert {:ok, files} = Smith.export(result, root, name: "bars", formats: [:three_mf])
    assert [%{checks: %{components: 1, volume: v}}] = files.verification.regions
    assert_in_delta v, 24, 1.0e-7
  end

  @tag :tmp_dir
  test "a buried core retains the shell's closed inner boundary and signed volume", %{
    tmp_dir: root
  } do
    core = Smith.box(4, 4, 4, at: {8, 8, 8})
    shell = Smith.cut(Smith.box(20, 20, 20), core)
    {:ok, ordinary} = Smith.evaluate(shell)
    assert {:error, :invalid_print_mesh} = Smith.Export.mesh(ordinary.shape)

    {:ok, result} =
      Part.new(:embedded)
      |> Part.region(:shell, shell, material: Material.new(:white, color: "#FFFFFF"))
      |> Part.region(:core, core, material: Material.new(:black, color: "#000000"))
      |> Smith.evaluate()

    assert {:ok, files} = Smith.export(result, root, name: "embedded")
    model = model_xml(files.three_mf)
    transform = one(one(model, "build"), "item").attrs["transform"]
    [outer, inner, _] = children(one(model, "resources"), "object")

    for {object, count, volume} <- [{outer, 2, 7936}, {inner, 1, 64}] do
      checks = object |> one("mesh") |> read_mesh(transform) |> Mesh.inspect()
      assert checks.watertight and checks.winding_consistent
      assert checks.components == count
      assert_in_delta checks.volume, volume, 1.0e-6
    end
  end

  @tag :tmp_dir
  test "material changes invalidate prior measurements and preserve colored report views", %{
    tmp_dir: root
  } do
    marker = fn id ->
      Part.new(:sample)
      |> Part.region(:body, stripe(0), material: Material.new(id, color: "#EBA254"))
      |> Smith.evaluate()
    end

    {:ok, first} = marker.(:abs)
    {:ok, second} = marker.(:pla)
    refute first.revision == second.revision
    {:ok, measured} = Smith.Measure.extent(first, :x)

    {:ok, report} =
      Inspection.run(%{sample: second},
        checks: [
          {:measurement, :sample, measured, expected: 2, tolerance: 1.0e-6}
        ]
      )

    assert report.status == :error
    assert [%{reason: :revision_mismatch}] = report.checks

    {:ok, valid} = Inspection.run(%{sample: second})

    assert {:ok, written} =
             Inspection.write(valid, root,
               views: [:top],
               sections: [Smith.Plane.xy(z: 1.5)],
               width: 100,
               height: 80
             )

    [%{kind: :view, path: path}, %{kind: :section}] = written.artifacts

    assert [%{"material" => %{"id" => "pla", "color" => "#EBA254"}}] =
             Path.join(written.directory, path) |> File.read!() |> png_regions()

    assert {:ok, drawing} = Smith.Drawing.new(second, on: :xy)
    assert drawing.source_revision == second.revision
  end

  @tag :tmp_dir
  test "a curved inlay and its pocket reconstruct the uncut solid and honor the display frame", %{
    tmp_dir: root
  } do
    blank = Smith.box(20, 20, 5)
    pin = Smith.cylinder(3, 1, at: {6, 10, 4})

    {:ok, part} =
      Part.new(:sample)
      |> Part.region(:base, Smith.cut(blank, pin),
        material: Material.new(:white, color: "#FFFFFF")
      )
      |> Part.region(:dot, pin, material: Material.new(:ink, color: "#000000"))
      |> Smith.evaluate()

    {:ok, change} = Inspection.compare(blank, part)
    assert change.removed_mm3 == 0.0 and change.added_mm3 == 0.0

    assert {:ok, bundle} =
             Smith.export(part, root,
               name: "sample",
               formats: [:three_mf],
               print_offset: {75, 90, 0},
               display_orientation: :installed,
               display_offset: {1, 2, 3},
               angular_tolerance: 0.05
             )

    assert bundle.stl == nil and bundle.step == nil
    assert [%{name: "base"}, %{name: "dot", mesh: mesh}] = bundle.regions
    assert Enum.min_max(Enum.map(mesh.vertices, &elem(&1, 2))) == {7.0, 8.0}
    assert Enum.all?(bundle.verification.regions, &(&1.checks.angular_deflection == 0.05))

    [%{"regions" => [_, dot]}] =
      JSON.decode!(File.read!(Path.join(root, "current.json")))["models"]

    assert dot["material"] == %{"id" => "ink", "color" => "#000000"}
  end

  @tag :tmp_dir
  test "a failing region mesh cannot hide behind a passing union", %{tmp_dir: root} do
    {:ok, part} =
      Part.new(:marker)
      |> Part.region(:base, Smith.box(10, 8, 2), material: Material.new(:white, color: "#FFFFFF"))
      |> Part.region(:dot, Smith.cylinder(1, 1, at: {5, 4, 2}),
        material: Material.new(:ink, color: "#000000")
      )
      |> Smith.evaluate()

    opts = [name: "marker", formats: [:three_mf]]

    assert {:error, {:region, "dot", :mesh_volume_mismatch}} =
             Smith.export(part, root, [angular_tolerance: 0.8] ++ opts)

    refute File.exists?(Path.join(root, "current.json"))
    assert {:ok, _} = Smith.export(part, root, [angular_tolerance: 0.1] ++ opts)
  end

  @tag :tmp_dir
  test "stale geometry and material assignments cannot replace a checked export", %{tmp_dir: root} do
    {:ok, part} = Smith.evaluate(block())
    {:ok, _} = Smith.export(part, root, name: "block", formats: [:three_mf])
    path = Path.join(root, "current.json")
    before = File.read!(path)
    [base, ends | rest] = part.regions

    for altered <- [
          %{part | shape: base.result.shape},
          %{part | regions: [ends | rest]},
          %{part | regions: [%{base | material: ends.material}, ends | rest]},
          %{
            part
            | regions: [%{base | result: %{base.result | shape: ends.result.shape}}, ends | rest]
          }
        ] do
      assert {:error, :revision_mismatch} = Smith.export(altered, root, name: "block")
      assert {:error, :revision_mismatch} = Inspection.run(%{stale: altered})
    end

    assert File.read!(path) == before
  end

  @tag :tmp_dir
  test "reads a single placed component tree from the archive and reconstructs the four-material block",
       %{tmp_dir: root} do
    {:ok, part} = Smith.evaluate(block())

    assert {:ok, files} =
             Smith.export(part, root,
               name: "block",
               print_rotation: {{0, 0, 1}, 90},
               print_offset: {10, 20, 3}
             )

    assert files.verification.mesh.components == 1
    assert length(files.verification.regions) == 5
    assert length(files.regions) == 5
    assert {:ok, shape} = OCEx.read_step(files.step)
    assert {:ok, [_]} = OCEx.solids(shape)
    assert_in_delta Mesh.inspect(Mesh.from_stl(File.read!(files.stl))).volume, 80, 1.0e-5
    model = model_xml(files.three_mf)
    assert model.attrs["unit"] == "millimeter"
    resources = one(model, "resources")
    [item] = one(model, "build").children
    objects = Map.new(children(resources, "object"), &{&1.attrs["id"], &1})
    assert map_size(objects) == 6
    parent = Map.fetch!(objects, item.attrs["objectid"])
    assert parent.attrs["name"] == ~s(Block "A")
    refute parent.attrs["pid"] || parent.attrs["pindex"]
    table = one(resources, "basematerials")
    refute Map.has_key?(objects, table.attrs["id"])
    assert Enum.map(table.children, & &1.attrs["name"]) == ["white", "red", "Y & Ω", "blue"]

    assert Enum.map(table.children, & &1.attrs["displaycolor"]) == [
             "#FFFFFF",
             "#FF0000",
             "#FFDD00",
             "#0000FF"
           ]

    decoded =
      for child <- one(parent, "components").children do
        refute child.attrs["transform"]
        object = Map.fetch!(objects, child.attrs["objectid"])
        assert object.attrs["pid"] == table.attrs["id"]
        index = String.to_integer(object.attrs["pindex"])
        material = Enum.fetch!(table.children, index).attrs["name"]
        mesh = read_mesh(one(object, "mesh"), item.attrs["transform"])
        checks = Mesh.inspect(mesh)
        assert checks.watertight and checks.winding_consistent

        bounds =
          for i <- 0..2 do
            mesh.vertices
            |> Enum.map(&Float.round(elem(&1, i), 6))
            |> Enum.min_max()
            |> Tuple.to_list()
          end

        {object.attrs["name"], material, checks.components, Float.round(checks.volume, 6), bounds}
      end

    assert decoded == [
             {"base", "white", 1, 40, [[6.0, 10.0], [20.0, 30.0], [3.0, 4.0]]},
             {"ends", "red", 2, 16, [[6.0, 10.0], [20.0, 30.0], [4.0, 5.0]]},
             {"left <stripe>", "Y & Ω", 1, 8, [[6.0, 10.0], [22.0, 24.0], [4.0, 5.0]]},
             {"middle", "blue", 1, 8, [[6.0, 10.0], [24.0, 26.0], [4.0, 5.0]]},
             {"right", "Y & Ω", 1, 8, [[6.0, 10.0], [26.0, 28.0], [4.0, 5.0]]}
           ]

    assert Enum.sum(for {_, _, _, v, _} <- decoded, do: v) == 80
  end

  @tag :tmp_dir
  test "one bed placement for all regions, ordinary models retain the legacy mesh form", %{
    tmp_dir: root
  } do
    {:ok, part} = Smith.evaluate(pair(2, 0))
    {:ok, plain} = Smith.evaluate(stripe(0))

    assert {:ok, [a, b]} =
             Smith.Export.write_many(
               [
                 {part, [name: "pair", formats: [:three_mf], on_bed: true]},
                 {plain, [name: "plain", formats: [:three_mf]]}
               ],
               root
             )

    model = model_xml(a.three_mf)

    assert [_, _, _, _, _, _, _, _, _, x, y, z] =
             numbers(one(one(model, "build"), "item").attrs["transform"])

    assert {x, y, z} == {-2.0, -2.0, -1.0}
    assert length(one(one(model, "resources"), "basematerials").children) == 2
    plain_model = model_xml(b.three_mf)
    [object] = one(plain_model, "resources").children
    assert one(object, "mesh")
    refute object.attrs["pid"]
    refute Map.has_key?(b, :regions)
  end

  # Reuse the bounded, entity-safe XML parser for small test documents.
  defp model_xml(path) do
    {:ok, files} = :zip.extract(File.read!(path), [:memory])
    data = Map.fetch!(Map.new(files), ~c"3D/3dmodel.model")
    xml = Regex.replace(~r/\A<\?xml[^>]*>/, data, "")
    {:ok, %{children: [model]}} = Smith.SVG.XML.parse("<svg>" <> xml <> "</svg>")
    assert model.name == "model"
    model
  end

  defp children(node, name), do: Enum.filter(node.children, &(&1.name == name))

  defp one(node, name) do
    [item] = children(node, name)
    item
  end

  defp numbers(str), do: for(s <- String.split(str), do: elem(Float.parse(s), 0))

  defp read_mesh(mesh, transform) do
    [a, b, c, d, e, f, g, h, i, j, k, l] = numbers(transform)

    vertices =
      for v <- one(mesh, "vertices").children do
        [x, y, z] = for key <- ~w(x y z), do: elem(Float.parse(v.attrs[key]), 0)
        {a * x + d * y + g * z + j, b * x + e * y + h * z + k, c * x + f * y + i * z + l}
      end

    triangles =
      for t <- one(mesh, "triangles").children do
        List.to_tuple(for key <- ~w(v1 v2 v3), do: String.to_integer(t.attrs[key]))
      end

    %{vertices: vertices, triangles: triangles}
  end
end
