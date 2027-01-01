defmodule Smith.AssemblyMaterialTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Smith.{Assembly, Error, Geometry, Inspection, Material, Motion, Part, Plane, Review}
  alias Smith.{Mesh, ReviewFile}
  alias Smith.Assembly.Frame
  alias Smith.Review.Scene
  import Smith.Test.ThreeMF

  @moduletag :tmp_dir
  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "12"))

  @navy Material.new(:navy, color: "#123456")
  @ivory Material.new(:ivory, color: "#FFF8E5")

  # 10 × 8 mm. The base is 2 mm thick and carries a 1 mm cap.
  defp tile(cap \\ @ivory) do
    Part.new(:tile)
    |> Part.region(:base, Smith.box(10, 8, 2), material: @navy)
    |> Part.region(:cap, Smith.box(10, 8, 1, at: {0, 0, 2}), material: cap)
  end

  defp pair(tile \\ tile()) do
    Assembly.new(:pair)
    |> Assembly.part(:first, tile, print: [on_bed: true], exploded_offset: {0, 0, 5})
    |> Assembly.part(:second, tile,
      rotation: {{0, 0, 1}, 90},
      position: {30, 0, 0},
      print: [rotation: {{1, 0, 0}, 180}, on_bed: true],
      exploded_offset: {0, 0, 20}
    )
  end

  # The tile slides along X on a plain rail, beside a reference.
  defp slide(tile \\ tile(), offset \\ 0) do
    Assembly.new(:slide)
    |> Assembly.part(:rail, Smith.box(60, 8, 1, at: {0, 0, -1}))
    |> Assembly.part(:tile, tile, exploded_offset: {0, 0, 10})
    |> Assembly.reference(:stop, Smith.box(1, 8, 3, at: {55, 0, 0}))
    |> Assembly.attach(:tile,
      on: :rail,
      at: Plane.yz(),
      kind: :linear,
      offset: offset,
      limits: [offset: {0, 40}]
    )
  end

  defp evaluate!(recipe) do
    {:ok, result} = Smith.evaluate(recipe)
    result
  end

  defp fetch!(assembly, path) do
    {:ok, member} = Assembly.fetch(assembly, path)
    member
  end

  defp bounds(%{shape: shape}) do
    {:ok, {low, high}} = OCEx.bounds(shape)
    for point <- [low, high], do: point |> Tuple.to_list() |> Enum.map(&Float.round(&1 * 1.0, 6))
  end

  defp volume(shape), do: shape |> OCEx.volume() |> elem(1)
  defp regions(part), do: Map.new(part.regions, &{&1.name, bounds(&1.result)})
  defp materials(part), do: for(r <- part.regions, do: {r.name, r.material.id, r.material.color})

  defp vertices(shape) do
    {:ok, vertices} = OCEx.vertices(shape)
    for v <- vertices, do: v |> OCEx.point() |> elem(1)
  end

  # Swaps the materials of one evaluated member and keeps every revision.
  defp repaint(assembly, key, field) do
    update_in(assembly.entries, fn entries ->
      for entry <- entries do
        if entry.key == key do
          update_in(entry[field].regions, fn [base, cap] ->
            [%{base | material: cap.material}, %{cap | material: base.material}]
          end)
        else
          entry
        end
      end
    end)
  end

  describe "evaluation" do
    test "every tile is one manufactured member with its regions in its own place" do
      pair = evaluate!(pair())
      {:ok, members} = Assembly.members(pair)

      assert Enum.map(members, &{&1.key, &1.kind, &1.installed}) ==
               [{"first", :part, true}, {"second", :part, true}]

      assert [%{result: %Part.Result{} = first}, %{result: %Part.Result{} = second}] = members
      assert bounds(first) == [[0, 0, 0], [10, 8, 3]]
      assert bounds(second) == [[22, 0, 0], [30, 10, 3]]

      assert regions(first) == %{
               "base" => [[0, 0, 0], [10, 8, 2]],
               "cap" => [[0, 0, 2], [10, 8, 3]]
             }

      assert regions(second) ==
               %{"base" => [[22, 0, 0], [30, 10, 2]], "cap" => [[22, 0, 2], [30, 10, 3]]}

      for tile <- [first, second] do
        assert tile.name == "tile"
        assert materials(tile) == [{"base", "navy", "#123456"}, {"cap", "ivory", "#FFF8E5"}]
        assert_in_delta volume(tile.shape), 240, 1.0e-6
        assert {:ok, [_]} = OCEx.solids(tile.shape)
        assert {:ok, ^tile} = Geometry.result(tile)
      end

      assert {:ok, solids} = OCEx.solids(pair.shape)
      assert length(solids) == 2
      assert_in_delta volume(pair.shape), 480, 1.0e-6
      assert first.revision != second.revision
      # Repeated instances share one evaluation.
      assert [same, same] = Enum.map(pair.entries, & &1.local)
      assert Enum.at(members, 1).options[:print] == [rotation: {{1, 0, 0}, 180}, on_bed: true]
    end

    test "regions follow nested placements and instances keep their own materials" do
      red = Material.new(:red, color: "#CC0000")

      tray =
        Assembly.new(:tray)
        |> Assembly.part(:plain, tile(), position: {0, 20, 0})
        |> Assembly.part(:marked, tile(red), rotation: {{0, 0, 1}, 90}, position: {8, 0, 0})

      rack =
        Assembly.new(:rack)
        |> Assembly.subassembly(:flat, tray)
        # A quarter turn about X takes Y to Z and Z to -Y.
        |> Assembly.subassembly(:upright, tray, rotation: {{1, 0, 0}, 90}, position: {100, 0, 0})
        |> evaluate!()

      marked = fetch!(rack, "upright/marked")

      assert regions(fetch!(rack, "flat/marked")) ==
               %{"base" => [[0, 0, 0], [8, 10, 2]], "cap" => [[0, 0, 2], [8, 10, 3]]}

      assert regions(marked) ==
               %{"base" => [[100, -2, 0], [108, 0, 10]], "cap" => [[100, -3, 0], [108, -2, 10]]}

      assert materials(marked) == [{"base", "navy", "#123456"}, {"cap", "red", "#CC0000"}]
      plain = fetch!(rack, [:upright, :plain])
      assert materials(plain) == [{"base", "navy", "#123456"}, {"cap", "ivory", "#FFF8E5"}]
      assert regions(plain)["cap"] == [[100, -3, 20], [110, -2, 28]]
    end

    property "one rigid transform places the union and every region" do
      angle = StreamData.integer(-180..180)
      point = StreamData.tuple(List.duplicate(StreamData.integer(-50..50), 3) |> List.to_tuple())
      axis = StreamData.filter(point, &(&1 != {0, 0, 0}))

      check all(
              a <- axis,
              b <- axis,
              turns <- {angle, angle},
              p <- point,
              q <- point,
              max_runs: @runs
            ) do
        {turn, tilt} = turns

        inner =
          Assembly.new(:inner) |> Assembly.part(:tile, tile(), rotation: {a, turn}, position: p)

        outer =
          Assembly.new(:outer)
          |> Assembly.subassembly(:inner, inner, rotation: {b, tilt}, position: q)
          |> evaluate!()

        {:ok, member} = Assembly.fetch_member(outer, "inner/tile")
        pairs = [{member.local.shape, member.result.shape}]

        local =
          for {x, y} <- Enum.zip(member.local.regions, member.result.regions),
              do: {x.result.shape, y.result.shape}

        for {before, placed} <- pairs ++ local,
            {v, w} <- Enum.zip(vertices(before), vertices(placed)) do
          moved = Frame.compose(member.pose, Frame.placement(position: v)).origin
          assert Geometry.norm(Geometry.vector(moved, w)) < 1.0e-6
        end

        assert {:ok, _} = Geometry.result(member.result)
      end
    end

    test "display and exploded views move the whole tile" do
      pair = evaluate!(pair())
      {:ok, exploded} = Assembly.view(pair, :exploded)
      {:ok, solids} = Smith.solids(exploded)
      assert Enum.map(solids, &bounds/1) == [[[0, 0, 5], [10, 8, 8]], [[22, 0, 20], [30, 10, 23]]]
    end

    test "a pose moves both regions and a stale member is refused" do
      slide = evaluate!(slide())
      {:ok, moved} = Assembly.pose(slide, tile: 25)
      assert %Part.Result{} = tile = fetch!(moved, :tile)

      assert regions(tile) == %{
               "base" => [[25, 0, 0], [35, 8, 2]],
               "cap" => [[25, 0, 2], [35, 8, 3]]
             }

      assert materials(tile) == materials(fetch!(slide, :tile))
      assert {:ok, ^tile} = Geometry.result(tile)
      assert bounds(tile) == bounds(fetch!(evaluate!(slide(tile(), 25)), :tile))
      assert regions(fetch!(slide, :tile))["cap"] == [[0, 0, 2], [10, 8, 3]]
      assert {:ok, ^moved} = Assembly.pose(moved, tile: 25)

      for field <- [:local, :result] do
        assert {:error, :revision_mismatch} =
                 Assembly.pose(repaint(slide, "tile", field), tile: 25)
      end
    end

    test "inspection sees a member as the material part it is" do
      slide = evaluate!(slide())
      tile = fetch!(slide, :tile)

      {:ok, report} =
        Inspection.run(%{tile: tile, rail: fetch!(slide, :rail)},
          features: %{tile: %{label: {:region, :cap}}},
          checks: [
            {:clearance, :tile, :rail, minimum: 0, tolerance: 1.0e-6},
            {:wall_thickness, :tile, only: [:label], minimum: 1, tolerance: 1.0e-6}
          ]
        )

      assert report.status == :passed

      assert [%{name: "base"}, %{name: "cap", material: %{id: "ivory"}}] =
               report.models["tile"].regions

      {:ok, sequence} =
        Inspection.sequence(slide, Motion.new() |> Motion.move(tile: 40),
          resolution: 1,
          minimum: 0,
          contact: [{:tile, :rail}]
        )

      assert sequence.status == :passed
      {:ok, end_of_path} = Inspection.sequence_pose(sequence, phase: 1, progress: 1)
      assert bounds(end_of_path.models["tile"]) == [[40, 0, 0], [50, 8, 3]]
    end
  end

  describe "errors" do
    defp failure(part) do
      {:error, error} =
        Assembly.new(:outer)
        |> Assembly.subassembly(:left, Assembly.new(:inner) |> Assembly.part(:tile, part))
        |> Smith.evaluate()

      assert {:error, %{part: top} = inner} =
               Assembly.new(:inner) |> Assembly.part(:tile, part) |> Smith.evaluate()

      assert error.part == "left/#{top}"
      assert %{error | part: nil} == %{inner | part: nil}
      inner
    end

    test "a bad region is named by its path and keeps the modeling step" do
      bad =
        Smith.box(1, 1, 1) |> Smith.translate({0, 0, 1}) |> Smith.fillet(radius: -1, edges: :all)

      assert %Error{part: "tile/edge", step: 3, operation: :fillet} =
               failure(Part.region(tile(), :edge, bad, material: @navy))

      assert %Error{part: "tile/edge", operation: :region, option: {:missing, :material}} =
               failure(Part.region(tile(), :edge, Smith.box(1, 1, 1), []))

      assert %Error{part: "tile/edge", operation: :region, reason: :invalid_recipe} =
               failure(Part.region(tile(), :edge, :not_a_model, material: @navy))

      assert %Error{part: "tile/edge", operation: :region, reason: :no_solids} =
               failure(Part.region(tile(), :edge, Smith.compound([]), material: @navy))
    end

    test "a bad combination of regions names the member" do
      overlapping = Part.region(tile(), :pin, Smith.box(1, 1, 3), material: @navy)
      error = failure(overlapping)
      assert %Error{part: :tile, operation: :assembly} = error
      assert {:region_overlap, "base", "pin", overlap} = error.reason
      assert_in_delta overlap, 2, 1.0e-6
      assert Error.message(error) == "assembly tile: regions base and pin overlap by 2.0 mm³"

      assert %Error{part: :tile, reason: :no_regions} = failure(Part.new(:tile))
      assert %Error{part: :tile, reason: :invalid_name} = failure(Part.new(""))

      clash =
        Part.region(tile(), :pin, Smith.box(1, 1, 1, at: {0, 0, 3}),
          material: %{@navy | color: "#000000"}
        )

      error = failure(clash)
      assert %Error{part: :tile, reason: {:conflicting_material, "navy"}} = error
      assert Error.message(error) == "assembly tile: material navy has more than one color"

      assert %Error{part: :tile, option: {:invalid, :volume_tolerance}} =
               failure(Part.new(:tile, volume_tolerance: -1))
    end

    test "only manufactured members take a part recipe" do
      for recipe <- [evaluate!(tile()), Assembly.new(:other), Smith.Sketch.circle(1), nil] do
        assert %Error{part: :tile, operation: :assembly, reason: :invalid_part_model} =
                 failure(recipe)
      end

      assert {:error, %Error{part: :jig, reason: :invalid_part_model}} =
               pair() |> Assembly.reference(:jig, tile()) |> Smith.evaluate()
    end
  end

  describe "export" do
    # Reads one 3MF into its build transform, parent name and placed meshes.
    defp read_part(path) do
      model = model_xml(path)
      resources = one(model, "resources")
      table = one(resources, "basematerials")
      assert [%{name: "item"} = item] = one(model, "build").children
      objects = Map.new(children(resources, "object"), &{&1.attrs["id"], &1})
      parent = Map.fetch!(objects, item.attrs["objectid"])
      components = one(parent, "components").children
      assert map_size(objects) == length(components) + 1

      meshes =
        for component <- components do
          # The build item holds the only transform, so the regions cannot drift apart.
          refute component.attrs["transform"]
          object = Map.fetch!(objects, component.attrs["objectid"])
          assert object.attrs["pid"] == table.attrs["id"]
          base = Enum.fetch!(table.children, String.to_integer(object.attrs["pindex"]))
          mesh = read_mesh(one(object, "mesh"), item.attrs["transform"])
          checks = Mesh.inspect(mesh)
          assert checks.watertight and checks.winding_consistent

          box =
            for axis <- 0..2 do
              {a, b} = mesh.vertices |> Enum.map(&elem(&1, axis)) |> Enum.min_max()
              {Float.round(a, 5) + 0.0, Float.round(b, 5) + 0.0}
            end

          {object.attrs["name"], base.attrs["name"], base.attrs["displaycolor"],
           Float.round(checks.volume, 5), box}
        end

      {parent.attrs["name"], meshes}
    end

    test "both files hold one placed item with two named, assigned meshes", %{tmp_dir: root} do
      pair = evaluate!(pair())
      {:ok, report} = Smith.export(pair, root, name: "pair")
      assert [%{part: "first"} = first, %{part: "second"} = second] = report.parts
      assert report.revision == pair.revision
      # The recipe is called "tile" in both places, so its name identifies neither.
      for part <- report.parts do
        assert part.verification.part == part.part and part.verification.assembly == "pair"
        written = Path.join(Path.dirname(part.step), "verification.json")
        assert JSON.decode!(File.read!(written))["part"] == part.part
      end

      assert read_part(first.three_mf) ==
               {"tile",
                [
                  {"base", "navy", "#123456", 160.0, [{-5.0, 5.0}, {-4.0, 4.0}, {0.0, 2.0}]},
                  {"cap", "ivory", "#FFF8E5", 80.0, [{-5.0, 5.0}, {-4.0, 4.0}, {2.0, 3.0}]}
                ]}

      # Turned on the plate and printed cap down.
      assert read_part(second.three_mf) ==
               {"tile",
                [
                  {"base", "navy", "#123456", 160.0, [{-4.0, 4.0}, {-5.0, 5.0}, {1.0, 3.0}]},
                  {"cap", "ivory", "#FFF8E5", 80.0, [{-4.0, 4.0}, {-5.0, 5.0}, {0.0, 1.0}]}
                ]}

      for part <- report.parts do
        stl = part.stl |> File.read!() |> Mesh.from_stl() |> Mesh.inspect()
        assert stl.components == 1
        assert_in_delta stl.volume, 240, 1.0e-3
        {:ok, step} = OCEx.read_step(part.step)
        assert {:ok, [_]} = OCEx.solids(step)
        assert_in_delta volume(step), 240, 1.0e-6
      end

      {:ok, step} = OCEx.read_step(report.assembly_step)
      assert {:ok, [_, _]} = OCEx.solids(step)
      assert bounds(%{shape: step}) == [[0, 0, 0], [30, 10, 3]]
      {:ok, files} = :zip.extract(File.read!(report.print_pack), [:memory])
      assert length(files) == 4
      assert {~c"pair-second.3mf", File.read!(second.three_mf)} in files
    end

    test "records name the regions of each instance and leave meshes to the manifest", %{
      tmp_dir: root
    } do
      {:ok, report} = Smith.export(evaluate!(slide()), root, name: "slide", formats: [:three_mf])
      saved = report.report |> File.read!() |> JSON.decode!()

      for part <- saved["parts"],
          record <- [part | Map.get(part, "regions", [])],
          do: refute(Map.has_key?(record, "mesh"))

      assert [rail, tile, stop] = saved["tree"]
      refute Map.has_key?(rail, "regions") or Map.has_key?(stop, "regions")

      assert [%{"name" => "base"}, %{"name" => "cap", "material" => material}] = tile["regions"]
      assert material == %{"id" => "ivory", "color" => "#FFF8E5"}

      assert [rail, %{"part" => "tile", "regions" => [_, %{"material" => ^material}]}] =
               saved["parts"]

      refute Map.has_key?(rail, "regions")
      assert [%{"name" => "stop"}] = saved["references"]

      manifest = root |> Path.join("current.json") |> File.read!() |> JSON.decode!()
      assert [rail, tile] = manifest["models"]
      refute Map.has_key?(rail, "regions")
      assert tile["verification"]["exploded_offset"] == [0, 0, 10]
      assert [_, %{"mesh" => %{"vertices" => points}}] = tile["regions"]
      assert points |> Enum.map(&Enum.at(&1, 2)) |> Enum.min_max() == {2.0, 3.0}
    end

    test "materials that share a color stay apart", %{tmp_dir: root} do
      twin = Material.new(:navy_gloss, color: @navy.color)
      pair = evaluate!(pair(tile(twin)))
      {:ok, report} = Smith.export(pair, root, name: "pair", formats: [:three_mf])

      for part <- report.parts do
        assert {_, [{"base", "navy", color, _, _}, {"cap", "navy_gloss", color, _, _}]} =
                 read_part(part.three_mf)
      end

      {:ok, %{items: [item | _]}} = Scene.build(pair, [])

      assert Enum.map(item.regions, &{&1.material, &1.color}) ==
               [{"navy", [18, 52, 86]}, {"navy_gloss", [18, 52, 86]}]
    end
  end

  describe "a material-only edit" do
    setup do
      %{
        before: evaluate!(slide()),
        recolored: evaluate!(slide(tile(Material.new(:ivory, color: "#FFFFFF")))),
        # The same color, so only the identity differs.
        renamed: evaluate!(slide(tile(Material.new(:bone, color: @ivory.color))))
      }
    end

    test "keeps the geometry but not the configuration", designs do
      assert designs.before.revision == designs.recolored.revision
      assert designs.before.revision == designs.renamed.revision

      for key <- [:recolored, :renamed] do
        assert designs.before.configuration != designs[key].configuration
        assert fetch!(designs.before, :tile).revision != fetch!(designs[key], :tile).revision
        assert fetch!(designs.before, :rail).revision == fetch!(designs[key], :rail).revision
      end
    end

    test "invalidates the evidence of a review", %{tmp_dir: root, before: before} = designs do
      path = Path.join(root, "Review.html")
      checks = [checks: [{:topology, :design, :solids, expected: 2}]]
      {:ok, whole} = Inspection.run(%{design: before}, checks)
      {:ok, member} = Inspection.run(%{tile: fetch!(before, :tile)})
      {:ok, rail} = Inspection.run(%{rail: fetch!(before, :rail)})

      {:ok, travel} =
        Inspection.travel(before, joint: :tile, offset: {0, 40}, against: [:stop], resolution: 1)

      {:ok, sequence} =
        Inspection.sequence(before, Motion.new() |> Motion.move(tile: 40),
          resolution: 1,
          contact: [{:tile, :rail}]
        )

      for evidence <- [
            [inspections: %{whole: whole}],
            [inspections: %{member: member}],
            [inspections: %{travel: travel}, references: true],
            [sequence: sequence]
          ] do
        assert {:ok, _} = Review.export(before, [path: path] ++ evidence)

        for key <- [:recolored, :renamed] do
          assert {:error, :revision_mismatch} =
                   Review.export(designs[key], [path: path] ++ evidence)
        end
      end

      # Geometry on its own did not change, so evidence without materials still holds.
      {:ok, free} =
        Inspection.travel(before,
          against: %{stop: fetch!(before, :stop)},
          direction: {0, 0, -1},
          distance: 5,
          resolution: 1
        )

      {:ok, same} = Inspection.compare(before, designs.recolored)
      assert same.added_mm3 == 0 and same.removed_mm3 == 0
      geometry = [path: path, references: true, inspections: %{free: free, same: same}]
      assert {:ok, _} = Review.export(before, geometry)
      assert {:ok, _} = Review.export(designs.recolored, geometry)

      # A report about a part that did not change still holds.
      assert {:ok, _} = Review.export(designs.recolored, path: path, inspections: %{rail: rail})
      {:ok, a} = Review.export(before, path: path)
      {:ok, b} = Review.export(designs.recolored, path: path)
      assert a.export_id != b.export_id
    end

    test "replaces the exported record", %{tmp_dir: root, before: before, renamed: renamed} do
      tile = fn ->
        manifest = root |> Path.join("current.json") |> File.read!() |> JSON.decode!()
        Enum.find(manifest["models"], &(&1["part"] == "tile"))
      end

      {:ok, first} = Smith.export(before, root, name: "slide", formats: [:three_mf])
      old = tile.()
      {:ok, second} = Smith.export(renamed, root, name: "slide", formats: [:three_mf])
      new = tile.()
      assert first.export_id != second.export_id
      assert old["revision"] != new["revision"]
      assert Enum.map(old["regions"], & &1["material"]["id"]) == ["navy", "ivory"]
      assert Enum.map(new["regions"], & &1["material"]["id"]) == ["navy", "bone"]
    end

    test "of an evaluated assembly is refused everywhere", %{tmp_dir: root, before: before} do
      {:ok, _} = Smith.export(before, root, name: "slide", formats: [:three_mf])
      manifest = File.read!(Path.join(root, "current.json"))

      for field <- [:local, :result], stale = repaint(before, "tile", field) do
        assert {:error, :revision_mismatch} = Smith.Kino.Data.preview(stale, [])

        assert {:error, :revision_mismatch} =
                 Review.export(stale, path: Path.join(root, "a.html"))
      end

      stale = repaint(before, "tile", :result)
      assert {:error, :revision_mismatch} = Smith.export(stale, root, name: "slide")
      assert {:error, :revision_mismatch} = Inspection.run(%{design: stale})
      assert {:error, :revision_mismatch} = Assembly.view(stale, :exploded)
      assert {:error, :revision_mismatch} = Smith.Render.png(stale)
      assert File.read!(Path.join(root, "current.json")) == manifest
    end
  end

  describe "pictures" do
    test "the review paints one item per tile and lists its regions", %{tmp_dir: root} do
      path = Path.join(root, "Review.html")

      slide =
        evaluate!(
          slide()
          |> Assembly.part(:spare, tile(), position: {0, 20, 0}, installed: false)
        )

      assert {:ok, _} = Review.export(slide, path: path, controls: [:tile], studio: nil_studio())
      %{"variants" => [scene], "meshes" => meshes} = ReviewFile.read!(path)
      assert [rail, tile, spare] = scene["items"]

      refute Map.has_key?(rail, "regions") or
               Map.has_key?(meshes[rail["mesh"]], "triangle_colors")

      # One item carries both regions, so no control or layout can separate them.
      assert tile["key"] == "tile" and tile["exploded"] == [0, 0, 10]
      assert [%{"members" => ["tile"]}] = scene["motion"]

      assert tile["regions"] == [
               %{"name" => "base", "material" => "navy", "color" => [18, 52, 86]},
               %{"name" => "cap", "material" => "ivory", "color" => [255, 248, 229]}
             ]

      assert spare["mesh"] == tile["mesh"] and spare["regions"] == tile["regions"]
      mesh = meshes[tile["mesh"]]
      colors = for <<r, g, b <- Base.decode64!(mesh["triangle_colors"])>>, do: {r, g, b}
      triangles = Base.decode64!(mesh["triangles"])
      assert length(colors) * 12 == byte_size(triangles)

      points =
        for <<x::float-little-64, y::float-little-64,
              z::float-little-64 <- Base.decode64!(mesh["vertices"])>>,
            do: {x, y, z}

      corners = for <<a::little-32, b::little-32, c::little-32 <- triangles>>, do: [a, b, c]

      for {color, corners} <- Enum.zip(colors, corners), i <- corners do
        {_, _, z} = Enum.at(points, i)
        if color == {18, 52, 86}, do: assert(z <= 2), else: assert(z >= 2)
      end

      assert Enum.frequencies(colors) == %{{18, 52, 86} => 12, {255, 248, 229} => 12}
    end

    # Reviews without studio views embed a raster image of the first view.
    defp nil_studio, do: [views: [:installed], width: 64, height: 64]

    test "headless images and layered data show the materials of installed tiles" do
      slide =
        evaluate!(
          slide()
          |> Assembly.part(:spare, tile(), position: {0, 20, 0}, installed: false)
        )

      {:ok, png} = Smith.Render.png(slide, view: :top, width: 120, height: 60, color: {200, 0, 0})
      colors = pixels(png, 120)
      # Every upward face is equally lit, so the ratios between channels remain.
      assert Enum.any?(colors, fn {r, g, b} -> r > 200 and g > 200 and b > 180 and r > b end)
      assert Enum.any?(colors, fn {r, g, b} -> r > 100 and g == 0 and b == 0 end)

      {:ok, ^png} =
        Smith.Render.png(slide(), view: :top, width: 120, height: 60, color: {200, 0, 0})

      metadata =
        Regex.run(~r/iTXtSmith\0{5}(\{.*?\})\0*.{4}.{4}IDAT/s, png)
        |> Enum.at(1)
        |> JSON.decode!()

      assert metadata["revision"] == slide.revision

      assert [%{"part" => "tile", "name" => "base"}, %{"part" => "tile", "name" => "cap"}] =
               metadata["regions"]

      {:ok, data} = Smith.Kino.Data.build(slide, [])
      assert data.revision == slide.revision

      assert Enum.frequencies(data.triangle_colors) |> Map.keys() |> Enum.sort() ==
               [[18, 52, 86], [66, 168, 199], [255, 248, 229]]
    end

    defp pixels(png, width) do
      <<_::binary-size(8), rest::binary>> = png

      for <<0, row::binary-size(^width * 3) <- idat(rest)>>, <<r, g, b <- row>>,
        uniq: true,
        do: {r, g, b}
    end

    defp idat(<<size::32, "IDAT", data::binary-size(size), _::binary>>),
      do: :zlib.uncompress(data)

    defp idat(<<size::32, _::binary-size(4), _::binary-size(size), _::32, rest::binary>>),
      do: idat(rest)

    test "an assembly of plain parts is drawn as before" do
      plain = evaluate!(Assembly.new(:plain) |> Assembly.part(:box, Smith.box(2, 3, 4)))
      {:ok, %{items: [item], meshes: meshes}} = Scene.build(plain, [])
      refute Map.has_key?(item, :regions)
      refute Map.has_key?(meshes[item.mesh], :triangle_colors)
      {:ok, png} = Smith.Render.png(plain, width: 64, height: 64)
      assert png =~ "tEXtSmith"
      {:ok, data} = Smith.Kino.Data.build(plain, [])
      refute Map.has_key?(data, :triangle_colors)
    end
  end
end
