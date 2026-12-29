defmodule Smith.ReviewVariantsTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Review, ReviewFile}
  @moduletag :tmp_dir

  test "named variants share mesh data but keep separate controls and annotations", %{
    tmp_dir: dir
  } do
    source = Smith.box(4, 5, 2)
    path = Path.join(dir, "Variants.html")

    moving =
      Assembly.new(:lift)
      |> Assembly.part(:base, source)
      |> Assembly.part(:lid, source)
      |> Assembly.joint(:rail, on: :base)
      |> Assembly.joint(:slide, on: :lid)
      |> Assembly.connect(:slide, to: :rail, kind: :linear, offset: 3, limits: [offset: {2, 9}])

    options = [
      path: path,
      variants: [{"With lid", {moving, controls: [:slide]}}, {:taller, Smith.box(4, 5, 3)}],
      annotations: [[text: "Top", at: {0, 0, 2}]]
    ]

    assert {:ok, info} = Review.export(source, options)
    data = ReviewFile.read!(path)
    [base, lid, taller] = data["variants"]
    assert info.revision == base["revision"]
    assert base["controls"] == [] and hd(base["annotations"])["text"] == "Top"
    assert lid["name"] == "With lid" and hd(lid["controls"])["value"] == 3
    assert lid["annotations"] == [] and taller["controls"] == []
    assert taller["revision"] != base["revision"]
    assert map_size(data["meshes"]) == 2
  end

  test "a broken variant prevents the entire handoff", %{tmp_dir: dir} do
    path = Path.join(dir, "Review.html")
    box = Smith.box(1, 1, 1)

    for variants <- [
          nil,
          [1],
          [{"", box}],
          [Model: box],
          [{:left, box}, {"left", box}],
          [bad: {box, path: "elsewhere"}]
        ] do
      assert {:error, _} = Review.export(box, path: path, variants: variants)
    end

    refute File.exists?(path)
  end
end
