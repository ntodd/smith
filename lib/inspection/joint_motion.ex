defmodule Smith.Inspection.JointMotion do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Options, Plane}
  alias Smith.Assembly.MotionGraph

  def resolve(%Assembly.Result{} = result, opts) do
    with {:ok, names} <- opts[:against] |> obstacle_names() |> Options.value(:against),
         {:ok, path} <- opts[:joint] |> path_key() |> Options.value(:joint),
         {:ok, tree} <- MotionGraph.build(result),
         {:ok, edge} <- MotionGraph.fetch(tree, result, path),
         {:ok, coordinate, {a, b} = range} <- range(opts, edge.connection),
         :ok <- validate(edge.connection, coordinate, range),
         :ok <- enabled(tree.members, [edge.source, edge.target | names]),
         drivers = MotionGraph.groups(tree, MapSet.new([path])),
         {:ok, groups} <- groups(result, "", nil, drivers, Map.new(names, &{&1, []})),
         {moving, obstacles} = Map.pop(groups, :moving, []),
         sign = if(edge.parent == edge.source, do: -1, else: 1),
         current = Map.fetch!(edge.connection.values, coordinate),
         start = sign * (a - current),
         {:ok, placed} <- snapshot(moving, coordinate, edge.frame, start),
         {:ok, pairs} <- Geometry.collect(obstacles, &obstacle/1) do
      metadata = %{
        path: path,
        configuration: result.configuration,
        coordinate: coordinate,
        initial: current,
        range: range,
        moving: Map.new(moving, &revision/1),
        obstacles: for({_, leaves} <- obstacles, leaf <- leaves, into: %{}, do: revision(leaf))
      }

      motion = motion(coordinate, edge.frame, sign * (b - a))
      {:ok, placed, Map.new(pairs), motion, metadata}
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  end

  defp range(opts, connection) do
    case Keyword.take(opts, [:offset, :angle]) do
      [{key, {a, b} = range}] when a != b ->
        with :ok <- Options.ensure(Options.number?(a) and Options.number?(b), key),
             do: {:ok, key, range}

      [{key, _}] ->
        Options.invalid(key)

      [_, {key, _}] ->
        Options.conflict(key)

      [] ->
        case Enum.find([:angle, :offset], &is_map_key(connection.values, &1)) do
          nil -> {:error, :unsupported_joint_motion}
          key -> Options.missing(key)
        end
    end
  end

  defp obstacle_names(path) when is_binary(path) or (is_atom(path) and path != nil),
    do: obstacle_names([path])

  defp obstacle_names(paths) when length(paths) > 0 do
    with {:ok, names} <- Geometry.collect(paths, &path_key/1) do
      cond do
        nil in names -> {:error, :unknown_part}
        length(names) != length(Enum.uniq(names)) -> {:error, :duplicate_part}
        true -> {:ok, names}
      end
    end
  end

  defp obstacle_names(_), do: {:error, :invalid_options}

  def path_key(path) when is_atom(path) or is_binary(path) or length(path) > 0,
    do: {:ok, Assembly.path_key(path)}

  def path_key(_), do: {:error, :invalid_options}

  defp validate(connection, key, _) when not is_map_key(connection.values, key),
    do: {:error, :unsupported_joint_motion}

  defp validate(connection, key, {a, b}) do
    case Map.fetch(connection.limits, key) do
      {:ok, {low, high}} when a < low or b < low or a > high or b > high -> {:error, :joint_limit}
      _ -> :ok
    end
  end

  defp enabled(_, []), do: :ok

  defp enabled(members, [key | rest]) do
    case Map.fetch(members, key) do
      {:ok, true} -> enabled(members, rest)
      {:ok, false} -> {:error, :uninstalled_part}
      :error -> {:error, :unknown_part}
    end
  end

  defp join("", key), do: key
  defp join(parent, key), do: parent <> "/" <> key

  # Selection follows containment, unlike motion. A split instance may have
  # both fixed and moving leaves, so check for conflicts at the leaves.
  defp groups(result, parent, obstacle, drivers, groups) do
    Enum.reduce_while(result.entries, {:ok, groups}, fn entry, {:ok, groups} ->
      key = join(parent, entry.key)
      selected = Map.has_key?(groups, key)
      group = if selected, do: key, else: obstacle

      cond do
        not Keyword.get(entry.options, :installed, true) ->
          {:cont, {:ok, groups}}

        selected and obstacle != nil ->
          {:halt, {:error, :overlapping_obstacles}}

        entry.kind == :assembly ->
          case groups(entry.result, key, group, drivers, groups) do
            {:ok, _} = acc -> {:cont, acc}
            error -> {:halt, error}
          end

        is_nil(drivers[key]) ->
          if group do
            {:cont, {:ok, Map.update!(groups, group, &[{key, entry.result} | &1])}}
          else
            {:cont, {:ok, groups}}
          end

        group != nil ->
          {:halt, {:error, :moving_obstacle}}

        true ->
          leaf = {key, entry.result}
          {:cont, {:ok, Map.update(groups, :moving, [leaf], &[leaf | &1])}}
      end
    end)
  end

  defp revision({key, result}), do: {key, result.revision}

  defp obstacle({name, leaves}) do
    with {:ok, result} <- snapshot(leaves, nil, nil, 0), do: {:ok, {name, result}}
  end

  defp snapshot([], _, _, _), do: {:error, :no_solids}
  defp snapshot([{_, result}], _, _, delta) when delta == 0, do: {:ok, result}

  defp snapshot(leaves, key, frame, delta) do
    with {:ok, shape} <- shape(leaves),
         {:ok, placed} <- place(shape, key, frame, delta),
         do: Geometry.snapshot(placed)
  end

  defp shape([{_, result}]), do: {:ok, result.shape}
  defp shape(leaves), do: OCEx.compound(Enum.map(leaves, fn {_, result} -> result.shape end))

  # The snapshot already contains the full solved pose. Apply only the delta
  # about the world target axis, preserving the other cylindrical coordinate.
  defp place(shape, _, _, delta) when delta == 0, do: {:ok, shape}
  defp place(shape, :offset, frame, delta), do: OCEx.translate(shape, Plane.scale(frame.n, delta))
  defp place(shape, :angle, frame, delta), do: OCEx.rotate(shape, frame.origin, frame.n, delta)

  defp motion(:offset, frame, delta),
    do: [
      direction: if(delta < 0, do: Plane.scale(frame.n, -1), else: frame.n),
      distance: abs(delta)
    ]

  defp motion(:angle, frame, delta), do: [axis: frame.n, origin: frame.origin, angle: delta]
end
