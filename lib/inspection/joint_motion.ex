defmodule Smith.Inspection.JointMotion do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Plane}

  def resolve(%Assembly.Result{} = result, opts) do
    with {:ok, coordinate, {a, b} = range} <- range(opts),
         {:ok, names} <- obstacle_names(opts[:against]),
         {:ok, path} <- path_key(opts[:joint]),
         {:ok, tree, edge} <- cut(result, path),
         :ok <- validate(edge.connection, coordinate, range),
         :ok <- enabled(tree.members, [edge.source, edge.target | names]),
         fixed = connected("", tree.graph, MapSet.new()),
         {:ok, groups} <- groups(result, "", nil, fixed, Map.new(names, &{&1, []})),
         {moving, obstacles} = Map.pop(groups, :moving, []),
         sign = if(MapSet.member?(fixed, edge.source), do: -1, else: 1),
         current = Map.fetch!(edge.connection.values, coordinate),
         start = sign * (a - current),
         {:ok, placed} <- snapshot(moving, coordinate, edge.frame, start),
         {:ok, pairs} <- Geometry.collect(obstacles, &obstacle/1) do
      metadata = %{
        path: path,
        coordinate: coordinate,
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

  defp range(opts) do
    case Keyword.drop(opts, [:joint, :against]) do
      [{key, {a, b} = range}]
      when key in [:offset, :angle] and is_number(a) and is_number(b) and a != b ->
        {:ok, key, range}

      _ ->
        {:error, :invalid_options}
    end
  end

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

  defp cut(result, path) do
    tree = tree(result, "", true, path, %{graph: %{}, members: %{}, cuts: []})

    case tree.cuts do
      [edge] -> {:ok, tree, edge}
      [] -> with {:ok, _} <- Assembly.fetch_joint(result, path), do: {:error, :unconnected_joint}
      _ -> {:error, :ambiguous_joint}
    end
  end

  # A connection replaces the owner's parent edge. Cutting the selected
  # edge leaves the grounded side reachable even when an ancestor pins the source.
  defp tree(result, parent, active, path, tree) do
    {tree, owners} =
      Enum.reduce(result.connections, {tree, MapSet.new()}, fn connection, {tree, owners} ->
        {:ok, source} = Assembly.fetch_joint(result, connection.from)
        {:ok, target} = Assembly.fetch_joint(result, connection.to)
        a = join(parent, Enum.join(source.member, "/"))
        b = join(parent, Enum.join(target.member, "/"))

        tree =
          if join(parent, connection.from) == path do
            edge = %{source: a, target: b, connection: connection, frame: target.frame}
            %{tree | cuts: [edge | tree.cuts]}
          else
            link(tree, a, b)
          end

        {tree, MapSet.put(owners, hd(source.member))}
      end)

    Enum.reduce(result.entries, tree, fn entry, tree ->
      key = join(parent, entry.key)
      active = active and Keyword.get(entry.options, :installed, true)
      tree = %{tree | members: Map.put(tree.members, key, active)}
      tree = if MapSet.member?(owners, entry.key), do: tree, else: link(tree, parent, key)

      if entry.kind == :assembly,
        do: tree(entry.result, key, active, path, tree),
        else: tree
    end)
  end

  defp join("", key), do: key
  defp join(parent, key), do: parent <> "/" <> key

  defp link(tree, a, b) do
    graph = Map.update(tree.graph, a, [b], &[b | &1])
    %{tree | graph: Map.update(graph, b, [a], &[a | &1])}
  end

  defp connected(node, graph, seen) do
    if MapSet.member?(seen, node) do
      seen
    else
      Enum.reduce(Map.get(graph, node, []), MapSet.put(seen, node), &connected(&1, graph, &2))
    end
  end

  # Selection follows containment, unlike motion. A split instance may have
  # both fixed and moving leaves, so check for conflicts at the leaves.
  defp groups(result, parent, obstacle, fixed, groups) do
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
          case groups(entry.result, key, group, fixed, groups) do
            {:ok, _} = acc -> {:cont, acc}
            error -> {:halt, error}
          end

        MapSet.member?(fixed, key) ->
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
