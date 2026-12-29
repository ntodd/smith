defmodule Smith.Review.Presets do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Plane}
  alias Smith.Assembly.Frame

  @views [nil, :isometric, :top, :bottom, :front, :back, :left, :right]
  @layouts [:installed, :display, :exploded]

  # Browser numbers cannot represent consecutive integers beyond this magnitude.
  defguardp safe(value) when is_number(value) and abs(value) <= 9_007_199_254_740_991
  defguardp proper_list(values) when is_list(values) and length(values) >= 0

  def build(result, scene, opts) do
    with true <- Geometry.options(opts, [:scenes, :annotations]),
         scenes when proper_list(scenes) <- Keyword.get(opts, :scenes, []),
         notes when proper_list(notes) <- Keyword.get(opts, :annotations, []) do
      compile(result, scene, scenes, notes)
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp compile(_, _, [], []), do: {:ok, %{scenes: [], annotations: []}}

  defp compile(result, scene, scenes, notes) do
    controls = Map.new(scene.controls, &{&1.id, &1})
    targets = targets(result, scene.items)

    with {:ok, scenes} <- Geometry.collect(scenes, &scene(&1, controls, targets)),
         true <- length(Enum.uniq_by(scenes, & &1.name)) == length(scenes),
         {:ok, notes} <- Geometry.collect(notes, &annotation(&1, result, targets)) do
      {:ok, %{scenes: scenes, annotations: notes}}
    else
      false -> {:error, :duplicate_name}
      error -> error
    end
  end

  defp scene(opts, controls, targets) do
    with true <- Geometry.options(opts, [:name, :view, :layout, :pose, :clip, :highlight]),
         true <- text?(opts[:name]) and opts[:view] in @views,
         layout = Keyword.get(opts, :layout, :installed),
         true <- layout in @layouts,
         {:ok, pose} <- pose(Keyword.get(opts, :pose, []), controls),
         {:ok, clip} <- clip(opts[:clip]),
         {:ok, highlight} <- highlight(Keyword.get(opts, :highlight, []), targets) do
      {:ok,
       %{
         name: String.trim(opts[:name]),
         view: opts[:view],
         layout: layout,
         pose: pose,
         clip: clip,
         highlight: highlight
       }}
    else
      false -> {:error, :invalid_scene}
      error -> error
    end
  end

  defp pose(values, controls) when proper_list(values) do
    Enum.reduce_while(values, {:ok, %{}}, fn
      {name, value}, {:ok, pose} ->
        id = Assembly.key(name)

        case Map.fetch(controls, id) do
          :error ->
            {:halt, {:error, :unknown_control}}

          {:ok, _} when is_map_key(pose, id) ->
            {:halt, {:error, :duplicate_control}}

          {:ok, _} when not safe(value) ->
            {:halt, {:error, :invalid_pose}}

          {:ok, %{min: low, max: high}} when value < low or value > high ->
            {:halt, {:error, :joint_limit}}

          {:ok, _} ->
            {:cont, {:ok, Map.put(pose, id, value)}}
        end

      _, _ ->
        {:halt, {:error, :invalid_pose}}
    end)
  end

  defp pose(_, _), do: {:error, :invalid_pose}

  defp clip(nil), do: {:ok, nil}

  defp clip({%Plane{} = plane, keep}) when keep in [:positive, :negative] do
    with {:ok, frame} <- Plane.frame(plane), true <- point?(frame.origin) do
      {:ok, %{origin: Tuple.to_list(frame.origin), normal: Tuple.to_list(frame.n), keep: keep}}
    else
      _ -> {:error, :invalid_plane}
    end
  end

  defp clip(_), do: {:error, :invalid_plane}

  # Index only exported leaves, so a group cannot reintroduce excluded references.
  defp targets(%Assembly.Result{}, items) do
    Enum.reduce(Enum.reverse(items), %{}, fn %{key: key}, index ->
      add_target(String.split(key, "/"), "", key, index)
    end)
  end

  defp targets(_, items), do: MapSet.new(items, & &1.key)

  defp add_target([_], _, key, index), do: Map.put(index, key, [key])

  defp add_target([name | rest], prefix, key, index) do
    group = prefix <> name
    index = Map.update(index, group, [key], &[key | &1])
    add_target(rest, group <> "/", key, index)
  end

  defp target(name, %MapSet{} = names) do
    key = if is_atom(name), do: Atom.to_string(name), else: name
    if MapSet.member?(names, key), do: {:ok, {key, [key]}}, else: {:error, :unknown_part}
  end

  defp target(path, targets) when is_atom(path) or is_binary(path) or proper_list(path) do
    key = Assembly.path_key(path)

    case Map.fetch(targets, key) do
      {:ok, leaves} -> {:ok, {key, leaves}}
      :error -> {:error, :unknown_part}
    end
  end

  defp target(_, _), do: {:error, :unknown_part}

  defp highlight(paths, targets) when proper_list(paths) do
    with {:ok, groups} <- Geometry.collect(paths, &target(&1, targets)) do
      {:ok, groups |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()}
    end
  end

  defp highlight(_, _), do: {:error, :invalid_scene}

  defp annotation(opts, result, targets) do
    with true <- Geometry.options(opts, [:on, :at, :text]),
         true <- text?(opts[:text]) and point?(opts[:at]),
         {:ok, on, at} <- anchor(opts[:on], opts[:at], result, targets) do
      {:ok, %{on: on, at: Tuple.to_list(at), text: opts[:text]}}
    else
      false -> {:error, :invalid_annotation}
      error -> error
    end
  end

  defp anchor(nil, at, _, _), do: {:ok, nil, at}

  defp anchor(path, at, result, targets) do
    case target(path, targets) do
      {:ok, {leaf, [leaf]}} -> {:ok, leaf, at}
      {:ok, {group, [leaf]}} -> local_anchor(result, group, leaf, at)
      {:ok, _} -> {:error, :ambiguous_selection}
      error -> error
    end
  end

  defp local_anchor(result, group, leaf, at) do
    parent = frame(result, String.split(group, "/"))
    member = frame(result, String.split(leaf, "/"))
    relative = Frame.compose(Frame.inverse(member), parent)
    local = Frame.compose(relative, Frame.placement(position: at)).origin
    if point?(local), do: {:ok, leaf, local}, else: {:error, :invalid_annotation}
  end

  defp frame(result, [name | rest]) do
    entry = Enum.find(result.entries, &(&1.key == name))
    if rest == [], do: entry.pose, else: frame(entry.result, rest)
  end

  defp point?({x, y, z}), do: safe(x) and safe(y) and safe(z)
  defp point?(_), do: false

  defp text?(text), do: is_binary(text) and String.valid?(text) and String.trim(text) != ""
end
