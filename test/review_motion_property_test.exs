Code.require_file("support/joint_fixture.exs", __DIR__)

defmodule Smith.ReviewMotionPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Assembly, Geometry}
  alias Smith.Review.{Motion, Scene}

  import Smith.JointFixture

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  if @runs < 1, do: raise("SMITH_PROPERTY_RUNS must be positive")

  @initial %{lift: 4, turn: -31, angles: {13, -22, 37}, mount: 29, slide: -2}
  @controls [:constructor, "stage/wrist", "stage/mount", "stage/lead_screw"]

  test "pinning the wrist reverses both inner joints and carries the external follower" do
    result = solve(:knuckle, 41, @initial)
    scene = scene(result)
    changed = %{@initial | lift: 8.5, turn: 73, angles: {42, -17, -65}}
    values = Map.drop(values(changed), ["stage/mount", "constructor"])
    partial = Map.take(values, ["stage/wrist.y", "stage/lead-screw.angle"])
    [initial, moved, turned, reset] = browser(scene, [%{}, values, partial, values(@initial)])
    assert_geometry(initial, result)
    assert_geometry(moved, solve(:knuckle, 41, changed))
    assert moved["stage/knuckle"] == initial["stage/knuckle"]
    refute moved["follower"] == initial["follower"]
    assert_geometry(turned, solve(:knuckle, 41, %{@initial | turn: 73, angles: {13, -17, 37}}))
    assert reset == initial
  end

  test "a locked cylindrical offset is retained while the angle moves" do
    initial = solve(:plate, 41, @initial, {4, 4})
    scene = scene(initial)
    offset = Enum.find(scene.controls, &(&1.id == "stage/lead-screw.offset"))
    assert {offset.min, offset.max, offset.value} == {4, 4, 4}
    pose = %{"stage/lead-screw.angle" => 80}

    [turned, overridden] = browser(scene, [pose, Map.put(pose, offset.id, 7)])
    assert_geometry(turned, solve(:plate, 41, %{@initial | turn: 80}, {4, 4}))
    assert overridden == turned
  end

  @tag timeout: 300_000
  property "simultaneous absolute coordinates agree with tilted native poses from either end" do
    check all(
            anchor <- member_of([:plate, :knuckle]),
            tilt <- integer(15..75),
            lift <- integer(-96..96),
            turn <- integer(-180..180),
            x <- integer(-90..90),
            y <- integer(-90..90),
            z <- integer(-90..90),
            mount <- integer(-120..120),
            slide <- integer(-8..8),
            initial_seed: 248_109,
            max_runs: @runs
          ) do
      start = solve(anchor, tilt, @initial)
      pose = %{lift: lift / 10, turn: turn, angles: {x, y, z}, mount: mount, slide: slide}
      [matrices] = browser(scene(start), [values(pose)])
      assert_geometry(matrices, solve(anchor, tilt, pose))
    end
  end

  defp scene(result) do
    assert {:ok, scene} = Scene.build(result, references: true)
    assert {:ok, motion} = Motion.build(result, @controls, scene.items)
    Map.put(motion, :items, scene.items)
  end

  defp browser(scene, poses) do
    js = Application.app_dir(:smith, "priv/review/motion.js") |> File.read!()
    input = Geometry.json([scene, poses]) |> JSON.encode!()

    script = """
    #{js}
    const [scene, poses] = JSON.parse(process.argv[1]);
    console.log(JSON.stringify(poses.map(p => Object.fromEntries(poseMatrices(scene, p)))));
    """

    assert {output, 0} = System.cmd("node", ["--input-type=module", "-e", script, input])
    JSON.decode!(output)
  end

  defp assert_geometry(matrices, result) do
    assert {:ok, members} = Assembly.members(result)

    for member <- members do
      matrix = Map.fetch!(matrices, member.key)

      for {a, b} <- Enum.zip(matrix, Scene.matrix(member.pose)) do
        assert_in_delta a, b, 1.0e-8
      end

      assert {:ok, vertices} = OCEx.vertices(member.result.shape)

      points =
        Enum.map(vertices, fn v ->
          {:ok, p} = OCEx.point(v)
          p
        end)

      for x <- [1, 3], y <- [-2, 1], z <- [0, 5] do
        corner =
          for i <- 0..2 do
            x * Enum.at(matrix, i) + y * Enum.at(matrix, i + 4) +
              z * Enum.at(matrix, i + 8) + Enum.at(matrix, i + 12)
          end
          |> List.to_tuple()

        assert Enum.any?(points, &(Geometry.norm(Geometry.vector(corner, &1)) < 1.0e-7))
      end
    end
  end
end
