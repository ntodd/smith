defmodule Smith.Assembly.Pose do
  @moduledoc false
  # Moves the joints of an evaluated assembly. Every part already has its shape, so
  # only the placements, and the compounds that hold them, are computed again.
  alias Smith.{Assembly, Error, Geometry, Motion}
  alias Smith.Assembly.{Frame, Kinematics}

  def run(result, targets) do
    with {:ok, kinematics} <- Kinematics.build(result),
         :ok <- intact(result),
         {:ok, targets} <- Motion.targets(targets, kinematics) do
      values =
        for {c, value} <- targets,
            value != c.value,
            into: %{},
            do: {{c.joint, c.coordinate}, value}

      if values == %{}, do: {:ok, result}, else: move(result, kinematics, values)
    end
    |> case do
      {:ok, posed} -> {:ok, posed}
      # About the assembly that was given, as everywhere else.
      {:error, :revision_mismatch} = error -> error
      {:error, {part, reason}} -> error(part, reason)
      {:error, reason} -> error(nil, reason)
    end
  end

  defp error(part, %Error{operation: nil} = error),
    do: {:error, %{error | operation: :pose, part: part}}

  defp error(part, reason), do: {:error, %Error{operation: :pose, part: part, reason: reason}}

  # A part placed again from an edited snapshot would silently undo the edit, and the
  # new revisions would vouch for a shape that nobody checked. Instances share shapes,
  # so look at each one once.
  defp intact(result) do
    with {:ok, models} <- models(result) do
      models
      |> Enum.uniq()
      |> Enum.reduce_while(:ok, fn {shape, revision}, :ok ->
        with {:ok, brep} <- OCEx.to_brep(shape),
             true <- Geometry.hash(brep) == revision do
          {:cont, :ok}
        else
          false -> {:halt, {:error, :revision_mismatch}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp models(%{shape: shape, revision: revision, entries: entries}) do
    with {:ok, models} <- Geometry.collect(entries, &entry_models/1),
         do: {:ok, [{shape, revision} | Enum.concat(models)]}
  end

  defp entry_models(%{kind: :assembly, result: result}), do: models(result)

  defp entry_models(%{local: a, pose: pose, result: b, instance: {a, pose, b}}),
    do: {:ok, [{a.shape, a.revision}, {b.shape, b.revision}]}

  defp entry_models(_), do: {:error, :revision_mismatch}

  defp move(result, kinematics, values) do
    joints = Enum.group_by(values, fn {{joint, _}, _} -> joint end, fn {{_, k}, v} -> {k, v} end)
    kinematics = Kinematics.drive(kinematics, MapSet.new(joints, &elem(&1, 0)))

    with {:ok, boxes} <- Geometry.collect(turned(result, kinematics), &OCEx.Internal.envelope/1),
         :ok <- Kinematics.precise(kinematics, Kinematics.reach(boxes), [values], 1) do
      frames = Kinematics.frames(kinematics, values)
      level(result, "", %{joints: joints, delta: &frames[Kinematics.group(kinematics, &1)]})
    end
  end

  # The shapes that rounding can displace. A part is placed from its local shape, which
  # can be farther out than the placed one.
  defp turned(result, kinematics) do
    {:ok, members} = Assembly.members(result)

    for %{key: key} = m <- members,
        Kinematics.group(kinematics, key) != nil,
        shape <- [m.local.shape, m.result.shape],
        uniq: true,
        do: shape
  end

  # Rebuilds from the leaves up. A level in which nothing changed stays as it is.
  defp level(result, parent, context) do
    connections = Enum.map(result.connections, &connection(&1, parent, context.joints))

    with {:ok, entries} <- Geometry.collect(result.entries, &entry(&1, parent, context)) do
      if entries == result.entries and connections == result.connections do
        {:ok, result}
      else
        joints =
          for joint <- result.joints do
            delta = context.delta.(join(parent, hd(joint.member)))
            %{joint | frame: compose(delta, joint.frame)}
          end

        Assembly.rebuild(result.name, entries, joints, connections)
      end
    end
  end

  defp entry(%{kind: :assembly} = entry, parent, context) do
    key = join(parent, entry.key)

    with {:ok, result} <- level(entry.result, key, context),
         do: {:ok, %{entry | result: result, pose: compose(context.delta.(key), entry.pose)}}
  end

  defp entry(entry, parent, context) do
    key = join(parent, entry.key)

    case compose(context.delta.(key), entry.pose) do
      pose when pose == entry.pose ->
        {:ok, entry}

      pose ->
        with {:ok, shape} <- place(entry.local.shape, Frame.options(pose)),
             {:ok, brep} <- OCEx.to_brep(shape) do
          result = %{entry.local | shape: shape, revision: Geometry.hash(brep)}
          {:ok, %{entry | result: result, pose: pose}}
        else
          {:error, reason} -> {:error, {key, reason}}
        end
    end
  end

  # One native operation instead of two. It declines coordinates so large that only
  # separate operations are checked closely enough.
  defp place(shape, rotation: {axis, degrees}, position: position) do
    steps = [{:rotate, [{0, 0, 0}, axis, degrees]}, {:translate, [position]}]

    with {:error, _} <- OCEx.Internal.transform_chain(shape, steps),
         {:ok, shape} <- OCEx.rotate(shape, {0, 0, 0}, axis, degrees),
         do: OCEx.translate(shape, position)
  end

  defp place(shape, position: position), do: OCEx.translate(shape, position)

  # Composing with the identity would round the signs of zeros, and the revision with
  # them. The next pose starts from these axes, so rounding must not add up in them.
  defp compose(delta, frame) do
    if delta == Frame.identity(),
      do: frame,
      else: delta |> Frame.compose(frame) |> Frame.normalize()
  end

  defp connection(connection, parent, joints) do
    case joints[join(parent, connection.from)] do
      nil -> connection
      values -> %{connection | values: given(connection, Map.new(values))}
    end
  end

  defp given(%{kind: :ball, values: %{angles: {x, y, z}}}, new),
    do: %{angles: {Map.get(new, :x, x), Map.get(new, :y, y), Map.get(new, :z, z)}}

  defp given(%{values: values}, new), do: Map.merge(values, new)

  defp join("", key), do: key
  defp join(parent, key), do: parent <> "/" <> key
end
