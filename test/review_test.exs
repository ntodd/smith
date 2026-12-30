defmodule Smith.ReviewTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Review, ReviewFile}
  @moduletag :tmp_dir

  test "the single-file review carries indexed, readable instances, not recipes", %{tmp_dir: dir} do
    path = Path.join(dir, "Review.html")
    box = Smith.box(11, 19, 3)

    assembly =
      Assembly.new(:fixture)
      |> Assembly.part(:one, box)
      |> Assembly.part(:two, box, position: {12, 0, 0})
      |> Assembly.reference(:excluded, Smith.box(3, 1, 2))

    {:ok, result} = Smith.evaluate(assembly)
    assert {:ok, info} = Review.export(result, path: path)
    assert info.bytes == File.stat!(path).size
    assert info.path == path and info.revision == result.revision
    assert File.ls!(dir) == ["Review.html"]

    data = ReviewFile.read!(path)
    [scene] = data["variants"]
    assert Enum.map(scene["items"], & &1["key"]) == ["one", "two"]
    assert scene["revision"] == info.revision
    assert scene["name"] == "fixture"
    assert map_size(data["meshes"]) == 1
    [mesh] = Map.values(data["meshes"])
    vertices = for <<x::float-little-64 <- Base.decode64!(mesh["vertices"])>>, do: x
    indices = for <<i::little-32 <- Base.decode64!(mesh["triangles"])>>, do: i
    assert Enum.max(vertices) == 19 and length(indices) == 36
    assert Enum.all?(indices, &(&1 < div(length(vertices), 3)))
    refute JSON.encode!(data) =~ ~r/excluded|recipe|BREP|Open CASCADE/

    assert {:ok, copy} = Review.export(assembly, path: Path.join(dir, "Copy.html"))
    assert copy.export_id == info.export_id
    File.chmod!(path, 0o600)
    assert {:ok, other} = Review.export(assembly, path: path, references: true)
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert other.revision == info.revision and other.export_id != info.export_id
    assert Enum.any?(hd(ReviewFile.read!(path)["variants"])["items"], &(&1["key"] == "excluded"))
  end

  test "a hostile label is inert, while sketches and curves retain their paths", %{tmp_dir: dir} do
    path = Path.join(dir, "Review.html")
    title = "B </script><script>alert('x')</script> & Ω"
    line = Smith.Path.new([Smith.line({0, 1, 3}, {0, 10, 2})])
    assert {:ok, _} = Review.export(line, path: path, title: title, views: [:top])
    data = ReviewFile.read!(path)
    assert data["title"] == title
    assert data["views"] == ["top"]
    [mesh] = Map.values(data["meshes"])
    assert mesh["triangles"] == ""
    assert byte_size(Base.decode64!(mesh["lines"])) == 4 + 2 * 3 * 8
    assert {:ok, _} = Review.export(Smith.Sketch.circle(2), path: path)
  end

  test "bad options, stale geometry and file failures never replace a previous review", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "Review.html")
    :ok = File.write(path, "original")
    {:ok, result} = Smith.evaluate(Smith.box(1, 2, 3))

    for opts <- [
          [],
          :bad,
          [path: nil],
          [path: ""],
          [path: <<0>>],
          [path: path, path: path],
          [path: path, unsupported: :bad],
          [path: path, views: [:front, :front]],
          [path: path, views: []],
          [path: path, views: [:diagonal]],
          [path: path, title: <<255>>],
          [path: path, edges: nil],
          [path: path, tolerance: 0],
          [path: path, references: 1]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} = Review.export(result, opts)
    end

    assert {:error, :revision_mismatch} = Review.export(%{result | revision: "stale"}, path: path)
    empty = Smith.box(4, 5, 6) |> Smith.section(Smith.Plane.xy(z: 20))
    assert {:error, :empty_shape} = Review.export(empty, path: path)
    assert {:error, :enoent} = Review.export(result, path: Path.join([dir, "no", "file.html"]))
    assert {:error, _} = Review.export(result, path: dir)
    assert File.read!(path) == "original"
    assert File.ls!(dir) == ["Review.html"]
  end
end
