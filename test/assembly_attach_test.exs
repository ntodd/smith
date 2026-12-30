defmodule Smith.AssemblyAttachTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Smith.{Assembly, Error, Geometry, Inspection, Motion, Plane}

  @runs String.to_integer(System.get_env("SMITH_PROPERTY_RUNS", "24"))
  @hinge Plane.new(normal: {0, 0, -1}, origin: {40.5, 0, 0})

  defp cabinet(opts \\ []) do
    Assembly.new(:cabinet)
    |> Assembly.part(:case, Smith.box(40, 30, 20))
    |> Assembly.part(:door, Smith.box(1, 30, 20, at: {40.5, 0, 0}))
    |> then(&if(opts == [], do: &1, else: Assembly.attach(&1, :door, opts)))
  end

  defp evaluate!(assembly) do
    assert {:ok, result} = Smith.evaluate(assembly)
    result
  end

  defp bounds(result, key) do
    {:ok, part} = Assembly.fetch(result, key)
    {:ok, bounds} = OCEx.bounds(part.shape)
    bounds
  end

  defp vector, do: tuple({integer(-9..9), integer(-9..9), integer(-9..9)})

  # A plane along X would need its own `x_direction:`.
  defp frame do
    gen all(origin <- vector(), normal <- filter(vector(), &(not match?({_, 0, 0}, &1)))) do
      Plane.new(origin: origin, normal: normal)
    end
  end

  defp motion do
    one_of([
      constant([]),
      constant(kind: :rigid),
      map(integer(-90..90), &[kind: :revolute, angle: &1, limits: [angle: {-90, 90}]]),
      map(integer(-9..9), &[kind: :linear, offset: &1]),
      map({integer(-90..90), integer(-9..9)}, fn {a, o} ->
        [kind: :cylindrical, angle: a, offset: o, limits: [offset: {-9, 9}]]
      end),
      map(vector(), &[kind: :ball, angles: &1])
    ])
  end

  # Another joint and connection before and after it, so that the order counts.
  defp between(assembly, attach) do
    assembly
    |> Assembly.reference(:screw, Smith.cylinder(1, 5))
    |> Assembly.reference(:nut, Smith.box(2, 2, 1))
    |> Assembly.joint(:hole, on: :case)
    |> Assembly.joint(:head, on: :screw)
    |> Assembly.connect(:head, to: :hole, kind: :cylindrical)
    |> attach.()
    |> Assembly.joint(:thread, on: :nut)
    |> Assembly.connect(:thread, to: :head)
  end

  property "is the two joints and the connection it stands for" do
    check all(at <- frame(), by <- frame(), motion <- motion(), max_runs: @runs) do
      short =
        between(cabinet(), &Assembly.attach(&1, :door, [on: :case, at: at, by: by] ++ motion))

      long =
        between(cabinet(), fn assembly ->
          assembly
          |> Assembly.joint(:door, on: :door, at: by)
          |> Assembly.joint("door-mount", on: :case, at: at)
          |> Assembly.connect(:door, [to: "door-mount"] ++ motion)
        end)

      {short, long} = {evaluate!(short), evaluate!(long)}
      assert short.revision == long.revision
      assert short.configuration == long.configuration
      assert short.joints == long.joints
      assert short.connections == long.connections
    end
  end

  test "one call makes a hinge that can be posed and checked" do
    result =
      evaluate!(cabinet(on: :case, at: @hinge, kind: :revolute, limits: [angle: {0, 120}]))

    # Both parts were drawn in place, so attaching the door does not move it.
    assert bounds(result, :door) == {{40.5, 0.0, 0.0}, {41.5, 30.0, 20.0}}

    {:ok, open} = Assembly.pose(result, door: 90)
    {{_, low, _}, {high, _, _}} = bounds(open, :door)
    assert_in_delta low, -1, 1.0e-6
    assert_in_delta high, 70.5, 1.0e-6

    motion = Motion.move(Motion.new(), door: 90)
    assert {:ok, %{status: :passed}} = Inspection.sequence(result, motion, resolution: 1)

    assert {:ok, %{status: :passed}} =
             Inspection.travel(result,
               joint: :door,
               angle: {0, 90},
               against: :case,
               resolution: 1
             )
  end

  test "a rigid attachment places a part by its own frame and has no coordinate" do
    result =
      evaluate!(cabinet(on: :case, at: Plane.xy(z: 20), by: Plane.xy(origin: {40.5, 0, 0})))

    assert bounds(result, :door) == {{0.0, 0.0, 20.0}, {1.0, 30.0, 40.0}}

    assert {:error, %Error{reason: :unsupported_joint_motion}} = Assembly.pose(result, door: 1)
  end

  test "attachments chain, in any order, and carry subassemblies" do
    pod = Assembly.new(:pod) |> Assembly.part(:body, Smith.box(2, 2, 2))

    result =
      Assembly.new(:arm)
      |> Assembly.attach(:pod, on: :arm, at: Plane.xy(origin: {10, 0, 0}), by: :xy)
      |> Assembly.attach(:arm, on: :base, at: Plane.xy(z: 5), by: :xy, kind: :revolute, angle: 90)
      |> Assembly.part(:base, Smith.box(5, 5, 5))
      |> Assembly.part(:arm, Smith.box(10, 1, 1))
      |> Assembly.subassembly(:pod, pod)
      |> evaluate!()

    {{x, y, z}, _} = bounds(result, "pod/body")
    assert Geometry.norm({x + 2, y - 10, z - 5}) < 1.0e-6
    assert {:ok, _} = Assembly.pose(result, arm: 0)
  end

  test "another name lets a part have other joints" do
    result =
      cabinet(on: :case, at: @hinge, name: :swing, kind: :revolute)
      |> Assembly.joint(:door, on: :door)
      |> evaluate!()

    assert Enum.map(result.joints, & &1.name) == ["swing", "swing-mount", "door"]
    assert {:ok, _} = Assembly.pose(result, swing: 30)
    assert {:error, %Error{reason: :unconnected_joint}} = Assembly.pose(result, door: 30)
  end

  test "mistakes name the member and the option" do
    base = cabinet()

    for {member, opts, reason, option} <- [
          {:door, [at: @hinge], :invalid_options, {:missing, :on}},
          {:door, [on: :case, axis: 3], :invalid_options, {:unknown, :axis}},
          {:door, [on: :case, to: :hinge], :invalid_options, {:unknown, :to}},
          {:door, [on: :case, kind: :hinge], :invalid_options, {:invalid, :kind}},
          {:door, [on: :case, angle: 3], :invalid_options, {:unknown, :angle}},
          {:door, [on: :case, at: 3], :invalid_plane, nil},
          {:door, [on: :case, by: 3], :invalid_plane, nil},
          {:door, [on: :case, name: ""], :invalid_joint_name, nil},
          {:door, [on: :lid], :unknown_joint_member, nil},
          {:door, [on: :door], :self_connection, nil},
          {:lid, [on: :case], :unknown_joint_member, nil},
          {:door, [on: :case, kind: :revolute, angle: 9, limits: [angle: {0, 3}]], :joint_limit,
           nil},
          {:door, [{:on, :case} | :oops], :invalid_options, nil},
          {:door, :case, :invalid_options, nil}
        ] do
      part = to_string(member)

      assert {:error, %Error{operation: :attach, reason: ^reason, option: ^option} = error} =
               Smith.evaluate(Assembly.attach(base, member, opts))

      assert to_string(error.part) == part
      assert is_binary(Error.message(error))
    end

    # Also from inside another assembly, whose path is put before the name.
    for {member, part} <- [{:lid, "inner/lid"}, {[:door], "inner/[:door]"}, {3, "inner/3"}] do
      outer =
        Assembly.new(:outer)
        |> Assembly.subassembly(:inner, Assembly.attach(base, member, on: :case))

      assert {:error, %Error{operation: :attach, part: ^part} = error} = Smith.evaluate(outer)
      assert is_binary(Error.message(error))
    end

    twice = base |> Assembly.attach(:door, on: :case) |> Assembly.attach(:door, on: :case)
    assert {:error, %Error{operation: :attach, reason: reason}} = Smith.evaluate(twice)
    assert reason in [:duplicate_joint, :multiple_connections]

    taken = base |> Assembly.joint(:door_mount, on: :case) |> Assembly.attach(:door, on: :case)

    assert {:error, %Error{operation: :attach, part: :door, reason: :duplicate_joint}} =
             Smith.evaluate(taken)

    circle = base |> Assembly.attach(:door, on: :case) |> Assembly.attach(:case, on: :door)

    assert {:error, %Error{operation: :attach, reason: :connection_cycle}} =
             Smith.evaluate(circle)

    # The mistake of another connection stays with it.
    assert {:error, %Error{operation: :connect, part: "hinge"}} =
             base
             |> Assembly.attach(:door, on: :case)
             |> Assembly.connect(:hinge, to: :door)
             |> Smith.evaluate()
  end
end
