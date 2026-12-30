defmodule Smith.ReviewStudioTest do
  # The native ray-trace helper pool is shared with the renderer's failure tests.
  use ExUnit.Case, async: false
  alias Smith.{Assembly, Review, ReviewFile}
  @moduletag :tmp_dir

  test "studio stills follow native layout and ordered view choices", %{tmp_dir: dir} do
    stage =
      Assembly.new(:slide)
      |> Assembly.part(:base, Smith.box(15, 8, 2))
      |> Assembly.part(:handle, Smith.cylinder(2, 4),
        position: {4, 3, 2},
        exploded_offset: {0, 0, 10}
      )

    path = Path.join(dir, "Review.html")

    assert {:ok, _} =
             Review.export(stage,
               path: path,
               studio: [views: [:installed, :exploded], quality: :final, width: 120, height: 90]
             )

    [design] = ReviewFile.read!(path)["variants"]
    [installed, exploded] = design["stills"]
    assert installed["view"] == "installed" and exploded["view"] == "exploded"

    for still <- [installed, exploded] do
      assert <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", 120::32, 90::32, _::binary>> =
               png = Base.decode64!(still["png"])

      assert png =~ "raytrace" and png =~ "final"
    end

    refute installed["png"] == exploded["png"]
  end

  test "default offline fallback is a small PNG of the source", %{tmp_dir: dir} do
    path = Path.join(dir, "Review.html")
    assert {:ok, info} = Review.export(Smith.box(11, 4, 2), views: [:top], path: path)
    [design] = ReviewFile.read!(path)["variants"]
    [still] = design["stills"]
    assert still["view"] == "top" and still["renderer"] == "raster"
    assert Base.decode64!(still["png"]) =~ info.revision
  end

  test "studio never silently degrades an invalid request", %{tmp_dir: dir} do
    path = Path.join(dir, "Review.html")

    for options <- [
          [quality: :low],
          [width: 0],
          [views: [:top, :top]],
          [views: []],
          [views: [:what]],
          [renderer: :raster],
          nil
        ] do
      assert {:error, %Smith.Error{reason: :invalid_options}} =
               Review.export(Smith.box(2, 2, 2), path: path, studio: options)
    end

    line = Smith.Path.new([Smith.line({0, 0, 0}, {3, 2, 1})])
    assert {:error, :unsupported_wire} = Review.export(line, path: path, studio: [views: [:top]])
    refute File.exists?(path)
  end
end
