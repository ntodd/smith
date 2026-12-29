defmodule Smith.EnvelopeDraftTest do
  use ExUnit.Case, async: true

  defp section(envelope, z) do
    assert {:ok, region} = OCEx.section(envelope.shape, {0, 0, z}, {0, 0, 1})
    assert {:ok, area} = OCEx.area(region)
    area
  end

  test "outward draft holds the seated support and expands toward the mouth" do
    tool = Smith.box(4, 8, 2, at: {3, 5, 7})
    opts = [direction: {0, 0, 2}, distance: 10, draft: 2]
    assert {:ok, envelope} = Smith.evaluate(Smith.clearance_envelope(tool, opts))
    assert_in_delta section(envelope, 7), 32, 1.0e-6
    growth = 2 * 10 * :math.tan(2 * :math.pi() / 180)
    assert_in_delta section(envelope, 17), (4 + growth) * (8 + growth), 1.0e-6

    assert {:ok, expanded} =
             Smith.evaluate(Smith.clearance_envelope(tool, [clearance: 0.3] ++ opts))

    assert {:ok, probe} = Smith.evaluate(Smith.box(1, 1, 1, at: {4, 7, 5}))
    assert {:ok, %{distance: gap}} = OCEx.closest_points(expanded.shape, probe.shape)
    assert_in_delta gap, 0.7, 1.0e-6
    assert {:ok, wall} = OCEx.section(expanded.shape, {0, 0, 17}, {0, 0, 1})
    assert {:ok, {_, {x, _, _}}} = OCEx.bounds(wall)
    assert_in_delta x, 7 + growth / 2 + 0.3 / :math.cos(2 * :math.pi() / 180), 1.0e-6
  end

  test "draft accepts near-vertical normals of either sign" do
    for z <- [-1, 1] do
      opts = [direction: {1.0e-200, 0, z}, distance: 5, draft: 2]
      assert {:ok, path} = Smith.evaluate(Smith.clearance_envelope(Smith.box(2, 2, 2), opts))
      at = if z == 1, do: 5, else: -3
      assert_in_delta section(path, at), (2 + 10 * :math.tan(2 * :math.pi() / 180)) ** 2, 1.0e-6
    end
  end

  test "a drafted cylindrical cavity widens in the specified direction" do
    tool = Smith.cylinder(3, 4)

    assert {:ok, env} =
             Smith.evaluate(
               Smith.clearance_envelope(tool, direction: {0, 0, -1}, distance: 8, draft: 5)
             )

    assert_in_delta section(env, 4), :math.pi() * 9, 1.0e-6

    assert_in_delta section(env, -4),
                    :math.pi() * (3 + 8 * :math.tan(5 * :math.pi() / 180)) ** 2,
                    1.0e-6
  end
end
