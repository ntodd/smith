defmodule Smith.ReviewBindingTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Inspection, Material, Part, Review, ReviewFile}
  @moduletag :tmp_dir

  test "reference and inactive branch names cannot be authenticated by a coincident part", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "Review.html")
    box = Smith.box(3, 5, 7)
    branch = Assembly.new(:group) |> Assembly.part(:plate, box) |> Assembly.reference(:probe, box)

    {:ok, result} =
      Assembly.new(:fixture)
      |> Assembly.part(:base, box)
      |> Assembly.reference(:tool, box, position: {15, 0, 0})
      |> Assembly.subassembly(:spares, branch, installed: false)
      |> Smith.evaluate()

    for {key, references} <- [{:tool, false}, {"spares/probe", true}] do
      {:ok, report} = Inspection.run(%{key => box}, checks: [])

      assert {:error, :revision_mismatch} =
               Review.export(result,
                 path: path,
                 references: references,
                 inspections: %{fit: report}
               )
    end

    assert {:ok, _} = Review.export(result, path: path, references: true)
    [scene] = ReviewFile.read!(path)["variants"]
    assert Enum.map(Enum.filter(scene["items"], & &1["enabled"]), & &1["key"]) == ["base", "tool"]
  end

  test "material names do not use assembly underscore aliases", %{tmp_dir: dir} do
    path = Path.join(dir, "Review.html")
    box = Smith.box(1, 2, 3)
    other = Smith.box(2, 3, 4, at: {4, 0, 0})
    material = Material.new(:ink, color: "#990000")

    part = fn a, b ->
      Part.new(:label)
      |> Part.region("blue_line", a, material: material)
      |> Part.region("blue-line", b, material: material)
    end

    {:ok, report} = Inspection.run(%{"blue_line" => box}, checks: [])
    options = [path: path, inspections: %{fit: report}]
    assert {:ok, _} = Review.export(part.(box, other), options)
    assert {:error, :revision_mismatch} = Review.export(part.(other, box), options)
  end

  test "malformed view tails are rejected before opening the file", %{tmp_dir: dir} do
    assert {:error, %Smith.Error{reason: :invalid_options}} =
             Review.export(Smith.box(1, 2, 3),
               path: Path.join(dir, "bad.html"),
               views: [:top | :bad]
             )
  end
end
