defmodule Smith.ReviewSceneTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Material, Part}
  alias Smith.Review.Scene

  test "one local mesh survives repeated, tilted nested placements and world offsets" do
    unit =
      Assembly.new(:foot)
      |> Assembly.part(:pad, Smith.box(2, 3, 4),
        position: {1, 2, 3},
        rotation: {{1, 0, 0}, 30},
        display_offset: {0, 2, 0},
        exploded_offset: {0, 0, 5}
      )

    {:ok, assembly} =
      Assembly.new(:fixture)
      |> Assembly.subassembly(:left, unit, position: {12, 0, 0}, rotation: {{1, 3, 2}, 47})
      |> Assembly.subassembly(:right, unit,
        position: {-12, 0, 0},
        rotation: {{0, 0, 1}, 90},
        display_offset: {7, 0, 0},
        exploded_offset: {1, 0, 0},
        installed: false
      )
      |> Assembly.reference(:jig, Smith.box(10, 10, 10))
      |> Smith.evaluate()

    assert {:ok, %{items: [left, right], meshes: meshes}} = Scene.build(assembly, [])
    assert map_size(meshes) == 1
    assert left.key == "left/pad" and right.key == "right/pad"
    assert left.mesh == right.mesh and left.revision != right.revision
    assert left.installed and not right.installed
    assert right.display == [7, 2, 0] and right.exploded == [1, 0, 5]

    for item <- [left, right] do
      {:ok, native} = Assembly.fetch(assembly, item.key)
      {:ok, {low, high}} = OCEx.bounds(native.shape)
      assert native.revision == item.revision
      points = Enum.map(meshes[item.mesh].vertices, &transform(&1, item.matrix))

      for axis <- 0..2 do
        {a, b} = Enum.min_max(Enum.map(points, &Enum.at(&1, axis)))
        assert_in_delta a, elem(low, axis), 1.0e-6
        assert_in_delta b, elem(high, axis), 1.0e-6
      end
    end

    assert {:ok, %{items: [^left]}} = Smith.Kino.Data.preview(assembly, [])

    assert {:ok, %{items: [_, _, %{key: "jig", kind: :reference}]}} =
             Scene.build(assembly, references: true)
  end

  test "a changed instance must not display under the original geometry revision" do
    {:ok, result} =
      Assembly.new(:pair)
      |> Assembly.part(:box, Smith.box(1, 2, 3))
      |> Smith.evaluate()

    {:ok, other} = Smith.evaluate(Smith.box(2, 2, 3))
    [leaf] = result.entries

    for changed <- [%{leaf | pose: %{leaf.pose | origin: {100, 0, 0}}}, %{leaf | local: other}] do
      assert {:error, :revision_mismatch} =
               Smith.Kino.Data.preview(%{result | entries: [changed]}, [])
    end
  end

  test "a material assignment belongs to the instance, not its geometry" do
    {:ok, part} =
      Part.new(:key)
      |> Part.region(:base, Smith.box(2, 3, 4), material: Material.new(:red, color: "#FF1133"))
      |> Part.region(:cap, Smith.box(2, 3, 1, at: {0, 0, 4}),
        material: Material.new(:blue, color: "#0055AA")
      )
      |> Smith.evaluate()

    assert {:ok, %{items: [base, cap], revision: revision}} = Scene.build(part, [])
    assert revision == part.revision
    assert base.key == "base" and base.color == [255, 17, 51]
    assert cap.key == "cap" and cap.color == [0, 85, 170]
    assert cap.material == "blue"
  end

  defp transform([x, y, z], [a, b, c, _, d, e, f, _, g, h, i, _, u, v, w, _]),
    do: [a * x + d * y + g * z + u, b * x + e * y + h * z + v, c * x + f * y + i * z + w]
end
