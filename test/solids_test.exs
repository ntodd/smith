defmodule Smith.SolidsTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Plane}

  @assembly Path.expand("fixtures/step/assembly.step", __DIR__)

  test "each solid becomes a result that starts its own recipe" do
    assert {:ok, pair} =
             Smith.compound([Smith.box(4, 5, 6), Smith.cylinder(2, 3, at: {20, 0, 0})])
             |> Smith.evaluate()

    assert {:ok, [box, cylinder]} = Smith.solids(pair)
    assert_volume(box, 120)
    assert_volume(cylinder, 12 * :math.pi())

    for solid <- [box, cylinder] do
      assert {:ok, copy} = solid |> Smith.from_result() |> Smith.evaluate()
      assert copy.revision == solid.revision
      assert solid.revision != pair.revision
    end

    assert {:ok, half} =
             box |> Smith.from_result() |> Smith.split(Plane.xy(z: 3), keep: :positive) |> eval()

    assert_volume(half, 60)
    assert_volume(pair, 120 + 12 * :math.pi())
  end

  test "an imported assembly comes apart into named parts, in place" do
    assert {:ok, imported} = @assembly |> Smith.from_step() |> Smith.evaluate()
    assert {:ok, [_, _] = solids} = Smith.solids(imported)

    assert {:ok, assembly} =
             solids
             |> Enum.zip([:first, :second])
             |> Enum.reduce(Assembly.new(:kit), fn {solid, name}, kit ->
               Assembly.part(kit, name, Smith.from_result(solid))
             end)
             |> Smith.evaluate()

    lefts =
      for name <- [:first, :second] do
        assert {:ok, part} = Assembly.fetch(assembly, name)
        assert_volume(part, 6)
        assert {:ok, {{x, _, _}, _}} = OCEx.bounds(part.shape)
        x
      end

    assert [first, second] = Enum.sort(lefts)
    assert_in_delta first, 0, 1.0e-6
    assert_in_delta second, 10, 1.0e-6
  end

  # A cut or fuse on the pair itself gives a wrong shape, since the solids overlap.
  test "overlapping solids are cut and fused correctly once they are apart" do
    assert {:ok, pair} =
             Smith.compound([Smith.box(10, 10, 10), Smith.box(10, 10, 10, at: {8, 0, 0})])
             |> Smith.evaluate()

    assert {:ok, solids} = Smith.solids(pair)
    [first, second] = Enum.map(solids, &Smith.from_result/1)
    drill = Smith.box(40, 2, 2, at: {-10, 4, 4})

    for solid <- [first, second] do
      assert {:ok, drilled} = solid |> Smith.cut(drill) |> Smith.evaluate()
      assert_volume(drilled, 1000 - 40)
    end

    assert {:ok, whole} = first |> Smith.fuse(second) |> Smith.cut(drill) |> Smith.evaluate()
    assert_volume(whole, 1800 - 72)
  end

  test "a single solid comes back alone, and a face has none" do
    assert {:ok, box} = Smith.box(1, 2, 3) |> Smith.evaluate()
    assert {:ok, [solid]} = Smith.solids(box)
    assert_volume(solid, 6)

    assert {:ok, face} = Smith.Sketch.circle(2) |> Smith.evaluate()
    assert {:ok, []} = Smith.solids(face)
    assert {:ok, empty} = Smith.compound([]) |> Smith.evaluate()
    assert {:ok, []} = Smith.solids(empty)
  end

  defp eval(recipe), do: Smith.evaluate(recipe)

  defp assert_volume(result, expected) do
    assert {:ok, volume} = OCEx.volume(result.shape)
    assert_in_delta volume, expected, 1.0e-6
  end
end
