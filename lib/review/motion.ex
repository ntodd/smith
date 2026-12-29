defmodule Smith.Review.Motion do
  @moduledoc false
  alias Smith.{Assembly, Geometry}
  alias Smith.Assembly.{Frame, MotionGraph}
  alias Smith.Review.Scene

  def build(_, [], _), do: {:ok, %{controls: [], motion: []}}

  def build(%Assembly.Result{} = result, controls, items) when length(controls) > 0 do
    with {:ok, selections} <- Geometry.collect(controls, &selection/1),
         paths = MapSet.new(selections, &elem(&1, 0)),
         true <- MapSet.size(paths) == length(selections),
         {:ok, tree} <- MotionGraph.build(result),
         {:ok, sliders} <- Geometry.collect(selections, &sliders(tree, result, &1)),
         {:ok, motion} <- motion(tree, paths, items) do
      {:ok, %{controls: List.flatten(sliders), motion: motion}}
    else
      false -> {:error, :duplicate_control}
      error -> error
    end
  end

  def build(_, controls, _) when length(controls) > 0, do: {:error, :unknown_joint}
  def build(_, _, _), do: {:error, :invalid_options}

  defp selection({name, opts}) when is_atom(name) or is_binary(name) or length(name) > 0 do
    with path when is_binary(path) <- Assembly.path_key(name),
         true <- Geometry.options(opts, [:label, :range, :step]),
         label = Keyword.get_lazy(opts, :label, fn -> label(path) end),
         true <- is_binary(label) and String.valid?(label) and String.trim(label) != "",
         step = Keyword.get(opts, :step, "any"),
         true <- step == "any" or (number?(step) and step > 0) do
      {:ok, {path, label, step, opts}}
    else
      _ -> {:error, :invalid_control}
    end
  end

  defp selection(name) when is_atom(name) or is_binary(name) or length(name) > 0,
    do: selection({name, []})

  defp selection(_), do: {:error, :invalid_control}

  defp label(path) do
    path
    |> String.replace("-", " ")
    |> String.split("/")
    |> Enum.map_join(" / ", &String.capitalize/1)
  end

  defp sliders(tree, result, {path, label, step, opts}) do
    with {:ok, edge} <- MotionGraph.fetch(tree, result, path),
         connection = edge.connection,
         coordinates = coordinates(connection),
         {:ok, ranges} <- ranges(coordinates, opts) do
      Geometry.collect(coordinates, fn {coordinate, value} ->
        limit = connection.limits[coordinate]
        range = Keyword.get(ranges, coordinate, limit)

        with {:ok, {low, high}} <- validate_range(range, limit, value) do
          multi = length(coordinates) > 1

          {:ok,
           %{
             id: if(multi, do: "#{path}.#{coordinate}", else: path),
             joint: path,
             coordinate: coordinate,
             label: if(multi, do: "#{label} · #{axis(coordinate)}", else: label),
             min: low,
             max: high,
             value: value,
             step: step,
             unit: if(coordinate == :offset, do: "mm", else: "°")
           }}
        end
      end)
    end
  end

  defp coordinates(%{kind: :ball, values: %{angles: {x, y, z}}}), do: [x: x, y: y, z: z]
  defp coordinates(%{kind: :cylindrical, values: v}), do: [offset: v.offset, angle: v.angle]
  defp coordinates(connection), do: Map.to_list(connection.values)

  defp axis(:offset), do: "Offset"
  defp axis(:angle), do: "Angle"
  defp axis(key), do: key |> Atom.to_string() |> String.upcase()

  defp ranges([], _), do: {:error, :unsupported_joint_motion}

  defp ranges(coordinates, opts) do
    case Keyword.fetch(opts, :range) do
      :error ->
        {:ok, []}

      {:ok, {_, _} = range} ->
        {:ok, for({key, _} <- coordinates, do: {key, range})}

      {:ok, ranges} ->
        if Geometry.options(ranges, Keyword.keys(coordinates)),
          do: {:ok, ranges},
          else: {:error, :invalid_control}
    end
  end

  defp validate_range(nil, nil, _), do: {:error, :missing_joint_range}

  defp validate_range({low, high} = range, limit, value) do
    cond do
      not number?(low) or not number?(high) or low > high -> {:error, :invalid_control}
      low == high and range != limit -> {:error, :invalid_control}
      value < low or value > high -> {:error, :joint_limit}
      limit != nil and (low < elem(limit, 0) or high > elem(limit, 1)) -> {:error, :joint_limit}
      true -> {:ok, range}
    end
  end

  defp validate_range(_, _, _), do: {:error, :invalid_control}

  # Offsets must still be finite when the viewport uploads float32 matrices.
  defp number?(value), do: is_number(value) and abs(value) <= 3.4028234663852886e38

  defp motion(tree, paths, items) do
    drivers = MotionGraph.groups(tree, paths)
    members = Enum.group_by(items, &drivers[&1.key], & &1.key)

    groups =
      for edge <- tree.edges, MapSet.member?(paths, edge.path) do
        reverse = edge.parent == edge.source

        {from, to} =
          if reverse, do: {edge.source_frame, edge.frame}, else: {edge.frame, edge.source_frame}

        # Solved source = target * M(initial), so the inverse endpoint frame
        # removes the initial joint pose without reapplying the ancestor poses.
        %{
          joint: edge.path,
          parent: drivers[edge.parent],
          reverse: reverse,
          from: Scene.matrix(from),
          inverse: Scene.matrix(Frame.inverse(to)),
          members: Map.get(members, edge.path, [])
        }
      end

    # Every terminal group must drive an exported leaf. Empty intermediate
    # groups still transmit their motion to the next selected joint.
    parents = MapSet.new(groups, & &1.parent)

    if Enum.any?(groups, &(&1.members == [] and not MapSet.member?(parents, &1.joint))),
      do: {:error, :invalid_control},
      else: {:ok, groups}
  end
end
