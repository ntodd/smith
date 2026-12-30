defmodule Smith.SVGInlayTest do
  use ExUnit.Case, async: true
  alias Smith.{Inspection, Material, Mesh, Plane, SVG}
  import Smith.Test.ThreeMF

  @white Material.new(:white, color: "#FFFFFF")
  @blue Material.new(:navy, color: "#01355A")
  @red Material.new(:coral, color: "#FF644F")
  @yellow Material.new(:gold, color: "#FAC449")
  @palette %{"blue" => @blue, "red" => @red, "yellow" => @yellow, "white" => :base}

  defp art(content, opts \\ []) do
    {:ok, asset} = SVG.from_binary(~s(<svg viewBox="0 0 40 20">#{content}</svg>))
    SVG.new(asset, Keyword.merge([width: 40, bounds: :viewport, align: {:center, :center}], opts))
  end

  defp apply_art(model, svg, opts \\ []) do
    SVG.inlay(
      model,
      svg,
      Keyword.merge(
        [
          name: :tile,
          base_material: @white,
          materials: @palette,
          depth: 0.6,
          volume_tolerance: 0.001
        ],
        opts
      )
    )
  end

  defp block, do: Smith.box(40, 20, 2, at: {-20, -10, 0})
  defp dot, do: ~s(<rect id="dot" x="18" y="8" width="4" height="4" fill="blue"/>)

  defp badge do
    art("""
    <rect x="4" y="2" width="32" height="16" fill="blue"/>
    <path fill="red" fill-rule="evenodd" d="M8 4H32V16H8Z M12 7H28V13H12Z"/>
    <g fill="yellow"><rect x="14" y="8" width="12" height="4"/>
      <path d="M5 9h2v2H5Z M33 9h2v2H33Z"/></g>
    <rect x="18" y="9" width="4" height="2" fill="white"/>
    """)
  end

  defp regions(part), do: Map.new(part.regions, &{&1.name, &1.result})

  defp volume(result) do
    {:ok, v} = OCEx.volume(result.shape)
    v
  end

  defp assert_material(results, name, x, y, z) do
    {:ok, probe} = Smith.evaluate(Smith.box(0.2, 0.2, 0.2, at: {x - 0.1, y - 0.1, z - 0.1}))
    {:ok, common} = OCEx.common(results[name].shape, probe.shape)
    assert {:ok, v} = OCEx.volume(common)
    assert_in_delta v, 0.008, 1.0e-7
  end

  @tag :tmp_dir
  test "one frame across the seam, all six intersections and both material differences per half",
       %{tmp_dir: root} do
    artwork = badge()

    for {name, x, side} <- [{:left, -20, -1}, {:right, 0, 1}] do
      {:ok, base} = Smith.evaluate(Smith.box(20, 20, 2, at: {x, -10, 0}))
      assert {:ok, %Smith.Part.Result{} = part} = apply_art(base, artwork, name: name)
      assert part.name == to_string(name)
      results = regions(part)
      assert map_size(results) == 4

      for {key, area} <- [{"navy", 132}, {"coral", 96}, {"gold", 24}] do
        assert_in_delta volume(results[key]), area * 0.6, 1.0e-6
      end

      assert_in_delta volume(results["white"]), 800 - 252 * 0.6, 1.0e-6
      assert {:ok, [_, _]} = OCEx.solids(results["gold"].shape)

      for {a, b} <- [{1, "white"}, {4, "gold"}, {7, "navy"}, {10, "coral"}, {14, "gold"}] do
        assert_material(results, b, side * a, 0, 0.3)
        assert_material(results, "white", side * a, 0, 0.8)
      end

      pairs =
        for {a, r} <- results, {b, s} <- results, a < b do
          {:ok, intersection} = OCEx.common(r.shape, s.shape)
          {:ok, v} = OCEx.volume(intersection)
          assert_in_delta v, 0.0, 0.001
        end

      assert length(pairs) == 6
      assert {:ok, delta} = Inspection.compare(base, part)
      assert_in_delta delta.removed_mm3, 0.0, 0.001
      assert_in_delta delta.added_mm3, 0.0, 0.001

      assert {:ok, bundle} =
               Smith.export(part, root, name: to_string(name), on_bed: true, formats: [:three_mf])

      model = model_xml(bundle.three_mf)
      [item] = one(model, "build").children
      resources = one(model, "resources")
      objects = Map.new(children(resources, "object"), &{&1.attrs["id"], &1})
      parent = Map.fetch!(objects, item.attrs["objectid"])
      colors = one(resources, "basematerials")

      names =
        for component <- one(parent, "components").children do
          refute component.attrs["transform"]
          object = Map.fetch!(objects, component.attrs["objectid"])
          id = object.attrs["name"]
          assert object.attrs["pid"] == colors.attrs["id"]

          assert Enum.fetch!(colors.children, String.to_integer(object.attrs["pindex"])).attrs[
                   "name"
                 ] == id

          mesh = read_mesh(one(object, "mesh"), item.attrs["transform"])
          checks = Mesh.inspect(mesh)
          assert checks.watertight and checks.winding_consistent
          assert_in_delta checks.volume, volume(Map.fetch!(results, id)), 0.001
          {low, high} = Enum.min_max(Enum.map(mesh.vertices, &elem(&1, 2)))
          assert_in_delta low, 0, 1.0e-6
          assert_in_delta high, if(id == "white", do: 2.0, else: 0.6), 1.0e-6
          id
        end

      assert Enum.sort(names) == ~w(coral gold navy white)
    end
  end

  @tag :tmp_dir
  test "corner-only contact is not a printable edge, a real gap exports", %{tmp_dir: root} do
    patches = fn x ->
      art("""
      <rect x="16" y="6" width="4" height="4" fill="blue"/>
      <rect x="#{x}" y="10" width="4" height="4" fill="blue"/>
      """)
    end

    assert {:ok, touching} = apply_art(block(), patches.(20))

    assert {:error, {:region, "white", :invalid_print_mesh}} =
             Smith.export(touching, root, name: "corner", formats: [:three_mf])

    assert {:ok, spaced} = apply_art(block(), patches.(21))
    assert {:ok, _} = Smith.export(spaced, root, name: "gap", formats: [:three_mf])
  end

  @tag :tmp_dir
  test "opaque paint can consume the entire face above an unmapped layer", %{tmp_dir: root} do
    svg = art(dot() <> ~s(<rect width="40" height="20" fill="red"/>))
    assert {:ok, p} = apply_art(block(), svg, materials: %{"red" => @red})
    assert map_size(regions(p)) == 2
    assert_in_delta volume(regions(p)["coral"]), 480, 1.0e-6
    assert {:ok, _} = Smith.export(p, root, name: "covered", formats: [:three_mf])
  end

  @tag :tmp_dir
  test "coincident circle fill and stroke leave a single disk, with no slivers", %{tmp_dir: root} do
    markup = """
    <circle cx="20" cy="10" r="8" fill="blue"/>
    <circle cx="20" cy="10" r="7" fill="none" stroke="red" stroke-width="2"/>
    """

    for {name, k, options} <- [{"source", 1, []}, {"override", 0.5, [width: 20, stroke_width: 1]}] do
      assert {:ok, p} = apply_art(block(), art(markup, options))
      assert {:ok, [_]} = OCEx.solids(regions(p)["navy"].shape)
      assert_in_delta volume(regions(p)["navy"]), 36 * :math.pi() * k * k * 0.6, 1.0e-5
      assert_in_delta volume(regions(p)["coral"]), 28 * :math.pi() * k * k * 0.6, 1.0e-5

      assert {:ok, _} =
               Smith.export(p, root, name: name, formats: [:three_mf], angular_tolerance: 0.1)
    end
  end

  test "diameter-wide stroke fully obscures its own fill without leaving a pinhole" do
    dot = ~s|<circle cx="20" cy="10" r="0.3" fill="hidden" stroke="red" stroke-width="0.6"/>|
    assert {:ok, p} = apply_art(block(), art(dot))
    assert_in_delta volume(regions(p)["coral"]), 0.36 * :math.pi() * 0.6, 1.0e-6
    assert_material(regions(p), "coral", 0, 0, 0.3)
  end

  test "a straight pocket must stay inside a tapered side wall" do
    base =
      Smith.loft([
        Smith.Sketch.rectangle(40, 20),
        Smith.Sketch.rectangle(30, 10, on: Plane.xy(z: 5))
      ])

    svg = art(~s(<rect width="40" height="20" fill="red"/>))
    assert {:error, :inlay_breakthrough} = apply_art(base, svg)
    assert {:ok, _} = apply_art(base, art(dot()))
  end

  test "alternating paints retain document order, even with a reordered selection" do
    svg =
      art(
        """
        <rect id="a" x="5" y="5" width="30" height="10" fill="blue"/>
        <rect id="b" x="10" y="5" width="20" height="10" fill="red"/>
        <rect id="c" x="15" y="5" width="10" height="10" fill="blue"/>
        """,
        select: ["c", "a", "b"]
      )

    assert {:ok, p} = apply_art(block(), svg)
    assert_in_delta volume(regions(p)["navy"]), 120, 1.0e-6
    assert_in_delta volume(regions(p)["coral"]), 60, 1.0e-6
    assert_material(regions(p), "navy", 0, 0, 0.3)
  end

  test "strokes paint over fills, inherited colors map to one material, hidden paint is skipped" do
    svg =
      art("""
      <rect x="18" y="8" width="4" height="4" fill="hidden"/>
      <g fill="blue"><rect x="16" y="6" width="8" height="8" stroke="red" stroke-width="2"/></g>
      <rect x="25" y="9" width="2" height="2" fill="other"/>
      """)

    assert {:ok, p} = apply_art(block(), svg, materials: Map.put(@palette, "other", @blue))
    assert map_size(regions(p)) == 3
    assert_in_delta volume(regions(p)["navy"]), 40 * 0.6, 1.0e-6
    assert_in_delta volume(regions(p)["coral"]), 64 * 0.6, 1.0e-6
    assert_material(regions(p), "coral", 3.5, 0, 0.3)
  end

  test "stroke order respects inheritance and selecting one mode ignores the other paint" do
    markup = """
    <g style="paint-order: stroke">
      <rect x="16" y="6" width="8" height="8" fill="red" stroke="blue" stroke-width="2"/>
    </g>
    """

    assert {:ok, p} = apply_art(block(), art(markup))
    assert_in_delta volume(regions(p)["coral"]), 64 * 0.6, 1.0e-6
    assert_in_delta volume(regions(p)["navy"]), 36 * 0.6, 1.0e-6
    assert_material(regions(p), "coral", 3.5, 0, 0.3)

    assert {:ok, p} = apply_art(block(), art(markup, mode: :fill), materials: %{"red" => @red})
    assert Map.keys(regions(p)) |> Enum.sort() == ["coral", "white"]

    assert {:error, {:unmapped_paint, 0, :stroke, "blue"}} =
             apply_art(block(), art(markup, mode: :strokes), materials: %{})

    bad = art(~s(<rect id="bad" width="40" height="20" paint-order="stroke stroke"/>))

    assert {:error, %{element: "bad", reason: {:unsupported_style, "paint-order"}}} =
             apply_art(block(), bad)
  end

  @tag :tmp_dir
  test "a transformed circle crosses a seam at the same scale on both parts", %{tmp_dir: root} do
    svg =
      art(
        """
        <defs><circle id="disc" r="4"/></defs>
        <g transform="translate(20 6)" color="red"><use href="#disc" fill="currentColor"/></g>
        """,
        width: 20,
        at: {0, 1}
      )

    for x <- [-20, 0] do
      half = Smith.box(20, 20, 2, at: {x, -10, 0})
      assert {:ok, p} = apply_art(half, svg, volume_tolerance: 0)
      assert_in_delta volume(regions(p)["coral"]), 2 * :math.pi() * 0.6, 1.0e-5
      assert_material(regions(p), "coral", if(x == 0, do: 1, else: -1), 3, 0.3)

      assert {:ok, files} =
               Smith.export(p, root,
                 name: "half#{x}",
                 formats: [:three_mf],
                 on_bed: true,
                 angular_tolerance: 0.04
               )

      model = model_xml(files.three_mf)
      [item] = one(model, "build").children
      objects = children(one(model, "resources"), "object")
      coral = Enum.find(objects, &(&1.attrs["name"] == "coral"))
      mesh = read_mesh(one(coral, "mesh"), item.attrs["transform"])
      assert_in_delta Mesh.inspect(mesh).volume, 2 * :math.pi() * 0.6, 0.001
      seam = if x == 0, do: -10, else: 10
      assert Enum.any?(mesh.vertices, &(abs(elem(&1, 0) - seam) < 1.0e-6))
    end
  end

  test "overlapping solids in the base occupy their shared volume once" do
    base =
      Smith.compound([
        Smith.box(22, 20, 2, at: {-20, -10, 0}),
        Smith.box(22, 20, 2, at: {-2, -10, 0})
      ])

    assert {:ok, p} = apply_art(base, badge())
    assert_in_delta volume(p), 1600.0, 1.0e-6
    assert_in_delta volume(regions(p)["navy"]), 264 * 0.6, 1.0e-6
  end

  test "accepts oriented surfaces and opposite depth directions" do
    assert {:ok, p} = apply_art(block(), art(dot(), on: Plane.xy(z: 2)), direction: :negative)
    assert_material(regions(p), "navy", 0, 0, 1.7)
    assert_material(regions(p), "white", 0, 0, 1.2)
    base = Smith.box(5, 40, 20, at: {10, -20, -10})
    assert {:ok, p} = apply_art(base, art(dot(), on: Plane.yz(x: 10), at: {5, 3}))
    assert_material(regions(p), "navy", 10.3, 5, 3)
    assert_material(regions(p), "white", 10.8, 5, 3)
  end

  test "depth is checked locally, including a hidden recess inside the footprint" do
    thin = Smith.cut(block(), Smith.box(1, 1, 2, at: {0, 0, 0.4}))

    for {base, depth} <- [{thin, 0.6}, {thin, 0.4}, {block(), 2}, {block(), 2.1}] do
      assert {:error, :inlay_breakthrough} = apply_art(base, art(dot()), depth: depth)
    end

    assert {:ok, _} = apply_art(thin, art(dot()), depth: 0.3)
    assert {:error, :no_inlay_surface} = apply_art(block(), art(dot()), direction: :negative)
    assert {:error, :no_inlay_surface} = apply_art(block(), art(dot(), on: Plane.xy(z: 1)))
  end

  test "a through hole in the surface clips the artwork without filling the hole" do
    base = Smith.cut(block(), Smith.box(2, 2, 4, at: {-1, -1, -1}))
    assert {:ok, p} = apply_art(base, art(dot()))
    assert_in_delta volume(regions(p)["navy"]), 12 * 0.6, 1.0e-6
    assert_in_delta volume(p), 1592, 1.0e-6
  end

  test "only visible paint on the part requires mapping and base paint restores the surface" do
    assert {:error, {:unmapped_paint, "dot", :fill, "blue"}} =
             apply_art(block(), art(dot()), materials: %{})

    assert {:ok, p} = apply_art(block(), art(dot()), materials: %{"blue" => @white})
    assert Map.keys(regions(p)) == ["white"]
    assert {:ok, q} = apply_art(block(), art(dot(), at: {70, 0}), materials: %{})
    assert_in_delta volume(q), 1600, 1.0e-6
    assert Map.keys(regions(q)) == ["white"]
  end

  test "rejects a single material or enumerable struct supplied instead of a paint map" do
    for palette <- [@blue, MapSet.new([{"blue", @blue}])] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               apply_art(block(), art(dot()), materials: palette)
    end
  end

  test "rejects invalid options, stale snapshots, material conflicts and invalid artwork" do
    for opts <- [
          [depth: 0],
          [depth: -1],
          [direction: :side],
          [materials: []],
          [foo: 1],
          [volume_tolerance: -1]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               apply_art(block(), art(dot()), opts)
    end

    assert {:error, :invalid_material} = apply_art(block(), art(dot()), base_material: nil)

    assert {:error, {:conflicting_material, "white"}} =
             apply_art(block(), art(dot()),
               materials: %{"blue" => Material.new("white", color: "#111111")}
             )

    {:ok, result} = Smith.evaluate(block())
    assert {:error, :revision_mismatch} = apply_art(%{result | revision: "changed"}, art(dot()))
    assert {:error, :empty_selection} = apply_art(block(), art(dot(), select: "missing"))
    assert {:error, :invalid_svg} = apply_art(block(), :bad)
  end
end
