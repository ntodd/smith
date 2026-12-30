defmodule Smith.Assembly.Joint do
  @moduledoc """
  An evaluated attachment frame and the member to which it belongs.

  Define frames with `Smith.Assembly.joint/3`, connect them with
  `Smith.Assembly.connect/3`, and inspect them with `Smith.Assembly.fetch_joint/2`.
  `:name` is normalized like an assembly member name. `:member` is a list of
  normalized names relative to the result used for lookup. `:frame` contains
  the final world `:origin` and unit local axes `:u`, `:v`, and `:n`.

  These are immutable evaluated values, not live constraints.
  `Smith.Assembly.pose/2` returns an assembly with moved joints. Connections
  calculate rigid poses; they do not detect collisions or solve closed mechanical
  linkages.
  """
  alias Smith.{Assembly, Error, Options, Plane}
  alias Smith.Assembly.{Frame, Result}
  defstruct [:name, :member, :frame]
  @type t :: %__MODULE__{name: String.t(), member: [String.t()], frame: Frame.t()}

  @doc false
  def fetch(%Result{} = result, path) do
    case parts(path) do
      [name] ->
        case Enum.find(result.joints, &(&1.name == name)) do
          nil -> {:error, :unknown_joint}
          joint -> {:ok, joint}
        end

      [head | tail] ->
        with %{kind: :assembly, result: child} <- Enum.find(result.entries, &(&1.key == head)),
             {:ok, joint} <- fetch(child, tail) do
          {:ok, %{joint | member: [head | joint.member]}}
        else
          _ -> {:error, :unknown_joint}
        end

      _ ->
        {:error, :unknown_joint}
    end
  end

  @doc false
  def resolve(entries, definitions, connections, move) do
    with {:ok, definitions} <- expand(definitions, fn {joints, _} -> joints end),
         {:ok, connections} <- expand(connections, fn {_, connection} -> [connection] end),
         {:ok, definitions} <- definitions(entries, definitions),
         {:ok, graph, reports} <- connections(entries, definitions, connections),
         {:ok, entries} <- solve_all(entries, definitions, graph, move) do
      {:ok, entries, Enum.map(definitions, &world(entries, &1)), reports}
    end
  end

  @doc false
  def placed(joints, frame), do: Enum.map(joints, &%{&1 | frame: Frame.compose(frame, &1.frame)})
  @doc false
  def records(joints), do: Enum.map(joints, &Map.from_struct/1)

  @coordinates %{
    rigid: [],
    revolute: [:angle],
    linear: [:offset],
    cylindrical: [:angle, :offset],
    ball: [:angles]
  }
  @motion [:kind, :angle, :offset, :angles, :limits]

  # An attachment is in both lists, so its parts take their place among the others.
  defp expand(list, pick) do
    with {:ok, lists} <-
           Smith.Geometry.collect(list, fn
             %{attach: member, options: opts} ->
               with {:ok, parts} <- attachment(member, opts), do: {:ok, pick.(parts)}

             item ->
               {:ok, [item]}
           end),
         do: {:ok, Enum.concat(lists)}
  end

  # It stands for two joints and the connection between them.
  defp attachment(member, opts) do
    with :ok <- Options.check(opts, [:on, :at, :by, :name | @motion], [:on]),
         name = Keyword.get(opts, :name, member),
         :ok <- named(member, :invalid_part_name),
         :ok <- named(name, :invalid_joint_name) do
      at = Keyword.get(opts, :at, :xy)
      mount = Assembly.key(name) <> "-mount"
      source = %{name: name, options: [on: member, at: Keyword.get(opts, :by, at)]}
      target = %{name: mount, options: [on: opts[:on], at: at]}
      connection = %{from: name, options: [to: mount] ++ Keyword.take(opts, @motion)}
      mark = &Map.put(&1, :attach, member)
      {:ok, {[mark.(source), mark.(target)], mark.(connection)}}
    else
      {:error, reason} -> failure(:attach, member, reason)
    end
  end

  defp named(name, reason), do: if(Assembly.valid_name?(name), do: :ok, else: {:error, reason})

  # The caller of an attachment did not write the joints and the connection inside it.
  defp blame(%{attach: member}, _, _, reason), do: failure(:attach, member, reason)
  defp blame(_, operation, part, reason), do: failure(operation, part, reason)

  defp definitions(entries, definitions) do
    Enum.reduce_while(definitions, {:ok, []}, fn definition, {:ok, result} ->
      name = Assembly.key(definition.name)
      opts = definition.options

      cond do
        not Assembly.valid_name?(definition.name) ->
          {:halt, blame(definition, :joint, definition.name, :invalid_joint_name)}

        Enum.any?(result, &(&1.name == name)) ->
          {:halt, blame(definition, :joint, name, :duplicate_joint)}

        true ->
          case definition(entries, opts) do
            {:ok, member, frame} ->
              joint = %__MODULE__{name: name, member: [member], frame: frame}
              {:cont, {:ok, result ++ [joint]}}

            {:error, reason} ->
              {:halt, blame(definition, :joint, name, reason)}
          end
      end
    end)
  end

  defp definition(entries, opts) do
    with :ok <- Options.check(opts, [:on, :at], [:on]),
         member = Assembly.key(opts[:on]),
         true <- Enum.any?(entries, &(&1.key == member)),
         {:ok, frame} <- plane(Keyword.get(opts, :at, :xy)) do
      {:ok, member, frame}
    else
      false -> {:error, :unknown_joint_member}
      error -> error
    end
  end

  defp connections(entries, definitions, connections) do
    Enum.reduce_while(connections, {:ok, %{}, []}, fn connection, {:ok, graph, reports} ->
      from = Assembly.path_key(connection.from)
      opts = connection.options

      with {:ok, motion, values, kind, limits} <- motion(opts),
           {:ok, source} <- endpoint(entries, definitions, from),
           {:ok, target} <- endpoint(entries, definitions, opts[:to]),
           :ok <- link(source, target, graph) do
        report = %{
          from: from,
          to: Assembly.path_key(opts[:to]),
          kind: kind,
          values: values,
          limits: limits
        }

        edge = %{
          from: from,
          to: report.to,
          target: hd(target.member),
          motion: motion,
          connection: connection
        }

        {:cont, {:ok, Map.put(graph, hd(source.member), edge), reports ++ [report]}}
      else
        {:error, reason} ->
          {:halt, blame(connection, :connect, from, reason)}
      end
    end)
  end

  defp link(source, target, graph) do
    cond do
      hd(source.member) == hd(target.member) -> {:error, :self_connection}
      Map.has_key?(graph, hd(source.member)) -> {:error, :multiple_connections}
      true -> :ok
    end
  end

  defp solve_all(entries, definitions, graph, move) do
    Enum.reduce_while(entries, {:ok, entries, MapSet.new()}, fn entry, {:ok, placed, done} ->
      case solve(entry.key, placed, definitions, graph, move, done, MapSet.new()) do
        {:ok, placed, done} -> {:cont, {:ok, placed, done}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries, _} -> {:ok, entries}
      error -> error
    end
  end

  defp solve(owner, entries, definitions, graph, move, done, visiting) do
    cond do
      MapSet.member?(done, owner) ->
        {:ok, entries, done}

      MapSet.member?(visiting, owner) ->
        blame(graph[owner].connection, :connect, owner, :connection_cycle)

      not Map.has_key?(graph, owner) ->
        {:ok, entries, MapSet.put(done, owner)}

      true ->
        edge = graph[owner]

        with {:ok, entries, done} <-
               solve(
                 edge.target,
                 entries,
                 definitions,
                 graph,
                 move,
                 done,
                 MapSet.put(visiting, owner)
               ),
             {:ok, source} <- endpoint(entries, definitions, edge.from),
             {:ok, target} <- endpoint(entries, definitions, edge.to) do
          desired = Frame.compose(target.frame, edge.motion)
          delta = Frame.compose(desired, Frame.inverse(source.frame))
          index = Enum.find_index(entries, &(&1.key == owner))

          case move.(Enum.at(entries, index), delta) do
            {:ok, entry} -> {:ok, List.replace_at(entries, index, entry), MapSet.put(done, owner)}
            {:error, reason} -> blame(edge.connection, :connect, owner, reason)
          end
        end
    end
  end

  defp endpoint(entries, definitions, path) do
    case parts(path) do
      [name] ->
        case Enum.find(definitions, &(&1.name == name)) do
          nil -> {:error, :unknown_joint}
          definition -> {:ok, world(entries, definition)}
        end

      [_ | _] ->
        fetch(%Result{entries: entries}, path)

      _ ->
        {:error, :unknown_joint}
    end
  end

  defp world(entries, definition) do
    entry = Enum.find(entries, &(&1.key == hd(definition.member)))
    %{definition | frame: Frame.compose(entry.pose, definition.frame)}
  end

  defp motion(opts) do
    # An unsupported kind has no coordinates to allow, so check it first.
    with :ok <- Options.check(opts, [:to, {:kind, &kind?/1} | @motion -- [:kind]]),
         kind = Keyword.get(opts, :kind, :rigid),
         fields = @coordinates[kind],
         rules = [:to, :kind, :limits | Enum.map(fields, &{&1, value(&1)})],
         :ok <- Options.check(opts, rules, [:to]),
         values = Map.new(fields, &{&1, Keyword.get(opts, &1, zero(&1))}),
         limits = Keyword.get(opts, :limits, []),
         :ok <- limits(coordinates(values), limits) do
      {:ok, frame(kind, values), values, kind, Map.new(limits)}
    end
  end

  defp kind?(kind), do: is_map_key(@coordinates, kind)
  defp value(:angles), do: &Options.point?/1
  defp value(_), do: &Options.number?/1
  defp zero(:angles), do: {0, 0, 0}
  defp zero(_), do: 0

  defp coordinates(%{angles: {x, y, z}}), do: %{x: x, y: y, z: z}
  defp coordinates(values), do: values

  defp limits(values, limits) do
    cond do
      not Plane.keywords?(limits, Map.keys(values)) or
          not Enum.all?(limits, fn {_, range} -> valid_range?(range) end) ->
        Options.invalid(:limits)

      Enum.any?(limits, fn {key, {low, high}} -> values[key] < low or values[key] > high end) ->
        {:error, :joint_limit}

      true ->
        :ok
    end
  end

  defp valid_range?({low, high}), do: is_number(low) and is_number(high) and low <= high
  defp valid_range?(_), do: false

  @doc false
  # Transform of a source frame relative to its target at these coordinates.
  def frame(:ball, %{angles: {x, y, z}}) do
    Frame.compose(
      Frame.placement(rotation: {{0, 0, 1}, z}),
      Frame.compose(
        Frame.placement(rotation: {{0, 1, 0}, y}),
        Frame.placement(rotation: {{1, 0, 0}, x})
      )
    )
  end

  def frame(_, values),
    do:
      Frame.placement(
        rotation: {{0, 0, 1}, Map.get(values, :angle, 0)},
        position: {0, 0, Map.get(values, :offset, 0)}
      )

  defp parts(path) do
    case Assembly.path_key(path) do
      nil -> []
      key -> String.split(key, "/")
    end
  end

  defp plane(:xy), do: Plane.frame(Plane.xy())
  defp plane(:xz), do: Plane.frame(Plane.xz())
  defp plane(:yz), do: Plane.frame(Plane.yz())
  defp plane(plane), do: Plane.frame(plane)

  # An option error carries no position yet; the definition supplies it.
  defp failure(operation, part, %Error{operation: nil} = error),
    do: {:error, %{error | operation: operation, part: part}}

  defp failure(operation, part, reason),
    do: {:error, %Error{operation: operation, part: part, reason: reason}}
end
