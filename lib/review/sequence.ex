defmodule Smith.Review.Sequence do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Options}
  alias Smith.Inspection.Sequence

  # The motion's own controls let the browser reach every pose of the report.
  # Hardware takes part in the check, so it is shown unless you decline it.
  def options(result, opts) do
    case Keyword.get(opts, :sequence) do
      nil ->
        {:ok, opts}

      report ->
        with true <- valid?(report),
             :ok <- matches(result, report),
             {:ok, given} <- given(Keyword.get(opts, :controls, [])),
             {:ok, own} <- Sequence.controls(%{report | source: result}) do
          added = Enum.reject(own, fn {joint, _} -> joint in given end)

          {:ok,
           opts
           |> Keyword.update(:controls, added, &(&1 ++ added))
           |> Keyword.put_new(:references, true)}
        else
          false -> Options.invalid(:sequence)
          error -> error
        end
    end
  end

  defp given(controls) when is_list(controls) and length(controls) >= 0 do
    Geometry.collect(controls, fn
      {name, _} -> {:ok, Assembly.path_key(name)}
      name when is_tuple(name) -> {:error, :invalid_control}
      name -> {:ok, Assembly.path_key(name)}
    end)
  end

  defp given(_), do: Options.invalid(:controls)

  def build(_, nil), do: {:ok, nil}

  def build(scene, report) do
    controls = Map.new(scene.controls, &{&1.id, &1})
    shown = MapSet.new(scene.items, & &1.key)

    reachable? =
      Enum.all?(for(phase <- report.phases, pose <- [phase.from, phase.to], c <- pose, do: c), fn
        {id, value} -> value >= controls[id].min and value <= controls[id].max
      end)

    if reachable? do
      {:ok,
       %{
         status: report.status,
         reason: report.reason,
         coverage: report.analysis.coverage,
         resolution: report.analysis.resolution,
         ignored: for(%{reason: :ignored} = pair <- report.unchecked, do: ignored(pair, report)),
         phases: Enum.map(report.phases, &Map.take(&1, [:name, :status, :coverage, :from, :to])),
         events: Enum.map(events(report), &event(&1, shown))
       }}
    else
      {:error, :joint_limit}
    end
  end

  # Reports are plain maps, so check everything the player and its controls read.
  defp valid?(report) do
    with %{kind: :sequence, status: _, reason: _, source: %Assembly.Result{}} <- report,
         %{analysis: %{coverage: _, resolution: _}, unchecked: unchecked} <- report,
         %{coordinates: [_ | _] = coordinates, phases: [_ | _] = phases} <- report,
         %{minimum_clearance: closest} <- report,
         true <- list?(coordinates, &match?(%{id: _}, &1)),
         ids = coordinates |> Enum.map(& &1.id) |> Enum.sort(),
         true <- list?(phases, &phase?(&1, ids)),
         count = length(phases),
         true <- Enum.map(phases, & &1.index) == Enum.to_list(1..count),
         true <- list?(unchecked, &excluded?(&1, count)),
         true <- closest == nil or (pair?(closest) and event?(closest, count)) do
      Enum.all?(phases, fn phase -> Enum.all?(phase.checks, &check?(&1, count)) end)
    else
      _ -> false
    end
  end

  defp list?(list, check) when is_list(list) and length(list) >= 0, do: Enum.all?(list, check)
  defp list?(_, _), do: false

  defp phase?(%{index: _, name: name, status: _, coverage: _, checks: checks} = phase, ids),
    do:
      name?(name) and list?(checks, &pair?/1) and pose?(phase[:from], ids) and
        pose?(phase[:to], ids)

  defp phase?(_, _), do: false

  defp pose?(%{} = pose, ids),
    do: Enum.sort(Map.keys(pose)) == ids and Enum.all?(Map.values(pose), &is_number/1)

  defp pose?(_, _), do: false

  defp pair?(%{models: [a, b]}), do: name?(a) and name?(b)
  defp pair?(_), do: false

  defp name?(name), do: is_binary(name) and name != "" and String.valid?(name)

  defp excluded?(%{reason: _, phases: [_ | _] = phases} = pair, count),
    do: pair?(pair) and list?(phases, &(&1 in 1..count))

  defp excluded?(_, _), do: false

  # Only problems reach the timeline.
  defp check?(%{status: status} = check, count) when status in [:failed, :error] do
    with %{reason: _, end: last, unresolved: unresolved} <- check,
         %{first_interference: a, first_violation: b, minimum_clearance: c} <- check do
      Enum.all?([last, a, b, c], &(&1 == nil or event?(&1, count))) and
        list?(unresolved, &(match?(%{from: _}, &1) and progress?(&1.from)))
    else
      _ -> false
    end
  end

  defp check?(check, _), do: is_map_key(check, :status)

  defp event?(%{phase: phase, progress: progress, measured: _, interference_mm3: _}, count),
    do: phase in 1..count and progress?(progress)

  defp event?(_, _), do: false

  defp progress?(at), do: is_number(at) and at >= 0 and at <= 1

  # The revision covers the evaluated pose as well as the parts, and the
  # configuration covers the joints.
  defp matches(%Assembly.Result{revision: r, configuration: c}, %{
         source_revision: r,
         configuration: c,
         source: %{revision: r, configuration: c}
       }),
       do: :ok

  defp matches(_, _), do: {:error, :revision_mismatch}

  defp events(report) do
    case Sequence.problems(report) do
      [] when is_map(report.minimum_clearance) ->
        event = report.minimum_clearance
        [{:minimum_clearance, :passed, event.models, event}]

      problems ->
        for {phase, check} <- problems do
          {kind, event} = moment(check, phase)
          {kind, check.status, check.models, event}
        end
    end
  end

  # A picture of the collision says more than the moment the gap became too small.
  defp moment(%{reason: :not_engaged, end: %{} = event}, _), do: {:apart, event}
  defp moment(%{first_interference: %{} = event}, _), do: {:overlap, event}
  defp moment(%{first_violation: %{} = event}, _), do: {:close, event}
  defp moment(%{minimum_clearance: %{} = event}, _), do: {:undecided, event}

  # Nothing was measured, so point to where the unknown begins.
  defp moment(%{unresolved: unresolved}, phase) do
    from = if unresolved == [], do: 0, else: hd(unresolved).from
    {:undecided, %{phase: phase.index, progress: from, measured: nil, interference_mm3: nil}}
  end

  defp ignored(%{models: [a, b], phases: phases}, report) do
    case length(phases) do
      n when n == length(report.phases) -> "#{a} and #{b}"
      1 -> "#{a} and #{b} in phase #{hd(phases)}"
      _ -> "#{a} and #{b} in phases #{Enum.join(phases, ", ")}"
    end
  end

  defp event({kind, status, [a, b], event}, shown) do
    name = "#{capitalize(a)} and #{b}"

    %{
      kind: kind,
      status: status,
      name:
        if(kind == :minimum_clearance,
          do: "Closest: #{a} and #{b}",
          else: "#{name} #{verb(kind)}"
        ),
      measured: event.measured,
      interference_mm3: event.interference_mm3,
      phase: event.phase - 1,
      progress: event.progress,
      highlight: Enum.filter([a, b], &MapSet.member?(shown, &1))
    }
  end

  defp verb(:overlap), do: "collide"
  defp verb(:close), do: "come too close"
  defp verb(:apart), do: "do not meet"
  defp verb(:undecided), do: "are undecided"

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
end
