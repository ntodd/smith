defmodule Smith.FromStepTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Inspection, Material, Part, Plane, Selector}
  @moduletag :tmp_dir

  # Both files were written by OCCT 7.9.3 with write.step.unit and write.step.assembly set,
  # which Smith's own exports do not do.
  @fixtures Path.expand("fixtures/step", __DIR__)

  test "an imported solid takes the usual operations", %{tmp_dir: dir} do
    path = step(Smith.box(20, 10, 4), dir)

    assert {:ok, imported} = path |> Smith.from_step() |> Smith.evaluate()
    assert_volume(imported, 800)

    assert {:ok, finished} =
             path
             |> Smith.from_step()
             |> Smith.fillet(edges: {:parallel, :z}, radius: 1, count: 4)
             |> Smith.cut(Smith.cylinder(3, 4, at: {10, 5, 0}))
             |> Smith.hole(on: :top, at: {-7, 0}, diameter: 2, through: :all)
             |> Smith.fuse(Smith.box(4, 4, 3, at: {15, 3, 4}))
             |> Smith.translate({0, 0, 5})
             |> Smith.evaluate()

    assert_volume(finished, 800 - (4 - :math.pi()) * 4 - 36 * :math.pi() - 4 * :math.pi() + 48)
    assert {:ok, {{x0, y0, z0}, {x1, y1, z1}}} = OCEx.bounds(finished.shape)

    for {actual, expected} <- Enum.zip([x0, y0, z0, x1, y1, z1], [0, 0, 5, 20, 10, 12]),
        do: assert_in_delta(actual, expected, 1.0e-6)

    # The two bores; a rounded corner has an area of 2 * pi.
    assert {:ok, [_, _]} =
             finished |> Smith.inspect_faces(Selector.type(:cylinder)) |> larger_than(10)
  end

  test "an imported solid works as a tool, in a batch and on its own", %{tmp_dir: dir} do
    pin = dir |> then(&step(Smith.cylinder(1, 4), &1)) |> Smith.from_step()
    plate = Smith.box(40, 10, 4)

    for count <- [1, 4] do
      pins = for i <- 1..count, do: Smith.translate(pin, {i * 8, 5, 0})
      assert {:ok, result} = plate |> Smith.cut(pins) |> Smith.evaluate()
      assert_volume(result, 1600 - count * 4 * :math.pi())
    end
  end

  test "parts, assemblies, inspection and exports accept an import", %{tmp_dir: dir} do
    vendor = dir |> then(&step(Smith.box(20, 10, 4), &1)) |> Smith.from_step()

    assert {:ok, part} =
             Part.new(:vendor)
             |> Part.region(:body, vendor, material: Material.new(:steel, color: "#888888"))
             |> Smith.evaluate()

    assert_volume(part, 800)

    assert {:ok, assembly} =
             Assembly.new(:pair)
             |> Assembly.part(:left, vendor)
             |> Assembly.part(:right, Smith.translate(vendor, {30, 0, 0}))
             |> Smith.evaluate()

    assert {:ok, right} = Assembly.fetch(assembly, :right)
    assert_volume(right, 800)

    assert {:ok, report} =
             Inspection.run(%{vendor: vendor, lid: Smith.box(20, 10, 1, at: {0, 0, 6})},
               checks: [
                 {:bounds, :vendor, {{0, 0, 0}, {20, 10, 4}}, [tolerance: 1.0e-6]},
                 {:clearance, :vendor, :lid, [minimum: 2, tolerance: 1.0e-6]}
               ]
             )

    assert report.status == :passed

    assert {:ok, result} = Smith.evaluate(vendor)
    assert {:ok, files} = Smith.export(result, Path.join(dir, "out"), name: "vendor")
    assert_in_delta files.volume, 800, 1.0e-6
    assert {:ok, again} = files.step |> Smith.from_step() |> Smith.evaluate()
    assert_volume(again, 800)
  end

  test "the file is read by each evaluation, so an edit is picked up", %{tmp_dir: dir} do
    path = Path.join(dir, "part.step")
    recipe = Smith.from_step(path)
    drill = for x <- [4, 8, 12], do: Smith.cylinder(1, 4, at: {x, 5, 0})

    # Copies, tools and long pure suffixes are what the evaluator would otherwise reuse.
    recipes = [
      {recipe, & &1},
      {Smith.cut(recipe, drill), &(&1 - 12 * :math.pi())},
      {Smith.box(100, 100, 100, at: {0, 0, -50}) |> Smith.cut(recipe), &(1_000_000 - &1)},
      {Smith.compound([recipe, Smith.translate(recipe, {200, 0, 0})]), &(2 * &1)}
    ]

    assert {:error, %Smith.Error{reason: :io_error}} = Smith.evaluate(recipe)

    for depth <- [10, 30, 20] do
      step(Smith.box(20, depth, 4), dir)

      for {recipe, volume} <- recipes, _ <- 1..2 do
        assert {:ok, result} = Smith.evaluate(recipe)
        assert_volume(result, volume.(20 * depth * 4))
      end
    end

    File.rm!(path)
    for {recipe, _} <- recipes, do: assert({:error, %Smith.Error{}} = Smith.evaluate(recipe))
  end

  test "sizes are converted to millimeters from the unit in the file" do
    path = Path.join(@fixtures, "inch.step")
    assert File.read!(path) =~ "CONVERSION_BASED_UNIT('INCH'"

    assert {:ok, result} = path |> Smith.from_step() |> Smith.evaluate()
    assert_volume(result, 6 * 25.4 ** 3, 1.0e-3)
    assert {:ok, {_, {x, y, z}}} = OCEx.bounds(result.shape)
    assert_in_delta x, 25.4, 1.0e-6
    assert_in_delta y, 50.8, 1.0e-6
    assert_in_delta z, 76.2, 1.0e-6
  end

  test "several solids arrive as one shape", %{tmp_dir: dir} do
    pair = Smith.compound([Smith.box(1, 1, 1), Smith.box(2, 2, 2, at: {5, 0, 0})])
    recipe = pair |> step(dir) |> Smith.from_step()

    assert {:ok, result} = Smith.evaluate(recipe)
    assert {:ok, [_, _]} = OCEx.solids(result.shape)
    assert_volume(result, 9)

    assert {:ok, half} =
             recipe |> Smith.split(Plane.yz(x: 3), keep: :positive) |> Smith.evaluate()

    assert {:ok, [_]} = OCEx.solids(half.shape)
    assert_volume(half, 8)
  end

  test "an assembly arrives as one shape with its instances in place" do
    path = Path.join(@fixtures, "assembly.step")
    source = File.read!(path)
    assert length(Regex.scan(~r/= NEXT_ASSEMBLY_USAGE_OCCURRENCE/, source)) == 2
    assert length(Regex.scan(~r/= MANIFOLD_SOLID_BREP/, source)) == 1

    assert {:ok, %Smith.Result{} = result} = path |> Smith.from_step() |> Smith.evaluate()
    assert {:ok, solids} = OCEx.solids(result.shape)

    lefts =
      for solid <- solids do
        assert {:ok, volume} = OCEx.volume(solid)
        assert_in_delta volume, 6, 1.0e-6
        assert {:ok, {{x, _, _}, _}} = OCEx.bounds(solid)
        x
      end

    assert [first, second] = Enum.sort(lefts)
    assert_in_delta first, 0, 1.0e-6
    assert_in_delta second, 10, 1.0e-6
  end

  test "a file that cannot be read names the step", %{tmp_dir: dir} do
    source = Smith.box(1, 2, 3) |> step(dir) |> File.read!()
    missing = Path.join(dir, "missing.step")

    assert {:error, %Smith.Error{step: 1, operation: :from_step, reason: :io_error} = error} =
             missing |> Smith.from_step() |> Smith.translate({1, 0, 0}) |> Smith.evaluate()

    assert Smith.Error.message(error) == "from_step (step 1): io error"
    assert io_error(dir) == :io_error

    contents = ["", "not a STEP file"] ++ for(n <- 1..9, do: truncate(source, n / 10))

    for content <- contents do
      path = Path.join(dir, "broken.step")
      File.write!(path, content)
      assert io_error(path) == :io_error
    end

    assert {:error,
            %Smith.Error{
              step: 2,
              operation: :cut,
              reason: %Smith.Error{step: 1, operation: :from_step, reason: :io_error}
            }} = Smith.box(1, 1, 1) |> Smith.cut(Smith.from_step(missing)) |> Smith.evaluate()

    assert {:error, %Smith.Error{part: :vendor, operation: :from_step, reason: :io_error}} =
             Assembly.new(:kit)
             |> Assembly.part(:vendor, Smith.from_step(missing))
             |> Smith.evaluate()
  end

  test "a readable file without geometry is an invalid shape", %{tmp_dir: dir} do
    source = Smith.box(1, 2, 3) |> step(dir) |> File.read!()
    path = Path.join(dir, "empty.step")
    File.write!(path, Regex.replace(~r/^DATA;.*?^ENDSEC;/ms, source, "DATA;\nENDSEC;"))

    assert {:error, %Smith.Error{step: 1, operation: :from_step, reason: :invalid_shape}} =
             path |> Smith.from_step() |> Smith.evaluate()
  end

  test "a path that is not a usable string is an invalid argument" do
    for path <- ["", "a\0b.step", nil, ~c"part.step"] do
      assert {:error, %Smith.Error{step: 1, operation: :from_step, reason: :invalid_argument}} =
               path |> Smith.from_step() |> Smith.evaluate()
    end
  end

  defp step(recipe, dir) do
    path = Path.join(dir, "part.step")
    {:ok, result} = Smith.evaluate(recipe)
    {:ok, _} = Smith.export(result, path)
    path
  end

  defp io_error(path) do
    assert {:error, %Smith.Error{step: 1, operation: :from_step, reason: reason}} =
             path |> Smith.from_step() |> Smith.evaluate()

    reason
  end

  defp truncate(source, share), do: binary_part(source, 0, trunc(byte_size(source) * share))

  defp larger_than({:ok, faces}, area), do: {:ok, Enum.filter(faces, &(&1.area > area))}

  defp assert_volume(result, expected, delta \\ 1.0e-6) do
    assert {:ok, volume} = OCEx.volume(result.shape)
    assert_in_delta volume, expected, delta
  end
end
