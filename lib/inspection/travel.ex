defmodule Smith.Inspection.Travel do
  @moduledoc false
  alias Smith.{Geometry, Options}
  alias Smith.Inspection.{Motion, TravelPath}

  @motion [:direction, :distance, :axis, :origin, :angle]
  @events [
    :first_contact,
    :first_interference,
    :first_violation,
    :minimum_clearance,
    :maximum_interference
  ]

  def inspect_source(source, opts) do
    cond do
      not Keyword.keyword?(opts) -> Options.malformed()
      Keyword.has_key?(opts, :joint) -> joint(source, opts)
      true -> run(source, opts)
    end
  end

  defp joint(source, opts) do
    range = &match?({a, b} when is_number(a) and is_number(b) and a != b, &1)
    rules = [:joint, :against, :direction, :distance, :axis, :origin] ++ rules()

    with :ok <-
           Options.check(opts, [angle: range, offset: range] ++ rules, [
             :against,
             :tolerance,
             :resolution
           ]),
         nil <- Enum.find([:direction, :distance, :axis, :origin], &Keyword.has_key?(opts, &1)),
         {:ok, %Smith.Assembly.Result{} = assembly} <- Geometry.inspection_result(source),
         {joint, settings} <- Keyword.split(opts, [:joint, :against, :angle, :offset]),
         {:ok, moving, obstacles, motion, metadata} <-
           Smith.Inspection.JointMotion.resolve(assembly, joint),
         {:ok, travel} <- run(moving, [against: obstacles] ++ motion ++ settings) do
      {:ok, Map.merge(travel, %{joint: metadata, source_revision: assembly.revision})}
    else
      {:ok, _} -> {:error, :invalid_assembly}
      {:error, _} = error -> error
      # The joint already fixes the path.
      key -> Options.conflict(key)
    end
  end

  defp run(source, opts) do
    rules = [:against | Motion.rules()] ++ rules()

    with :ok <- Options.names(opts, rules),
         {:ok, path} <- Motion.required(opts),
         :ok <- Options.check(opts, rules, path ++ [:against, :tolerance, :resolution]),
         settings = settings(opts),
         {:ok, obstacles} <- obstacles(opts[:against]),
         {:ok, {revision, moving}} <- result(source),
         {:ok, motion} <- Motion.new(moving.shape, Keyword.take(opts, @motion)),
         {:ok, pairs} <-
           Geometry.collect(obstacles, fn {name, {original, obstacle}} ->
             with {:ok, state} <-
                    TravelPath.inspect_pair(moving.shape, obstacle.shape, motion, settings) do
               summary = summarize(state, name, original, settings, motion)
               {:ok, {name, Map.put(summary, :geometry_revision, obstacle.revision)}}
             end
           end) do
      summaries = Enum.map(pairs, &elem(&1, 1))

      sources = %{
        moving: moving,
        obstacles: Map.new(obstacles, fn {name, {_, r}} -> {name, r} end)
      }

      {:ok,
       aggregate(summaries, settings)
       |> Map.merge(%{
         source_revision: revision,
         geometry_revision: moving.revision,
         sources: sources,
         obstacles: Map.new(pairs),
         motion: motion,
         unit: motion.unit,
         requested_travel: motion.length,
         minimum: settings.minimum,
         tolerance: settings.tolerance,
         volume_tolerance: settings.volume_tolerance
       })}
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  end

  # Shared with sequences, which have no `:method`.
  def rules do
    [
      minimum: &Options.nonnegative?/1,
      tolerance: &Options.nonnegative?/1,
      volume_tolerance: &Options.nonnegative?/1,
      resolution: &Options.positive?/1,
      method: &(&1 in [:adaptive, :sampled]),
      max_evaluations: &(&1 in 1..100_000)
    ]
  end

  def settings(opts) do
    %{
      method: Keyword.get(opts, :method, :adaptive),
      minimum: Keyword.get(opts, :minimum, 0),
      tolerance: opts[:tolerance],
      resolution: opts[:resolution],
      volume_tolerance: Keyword.get(opts, :volume_tolerance, 1.0e-7),
      max_evaluations: Keyword.get(opts, :max_evaluations, 10_000)
    }
  end

  defp obstacles([_ | _] = list), do: indexed(list, 1, %{})

  defp obstacles(map) when is_map(map) and not is_struct(map) and map_size(map) > 0 do
    with {:ok, pairs} <- Geometry.names(map) do
      Geometry.collect(pairs, fn {name, source} ->
        if name == "" or not String.valid?(name) do
          {:error, :invalid_name}
        else
          with {:ok, obstacle} <- result(source), do: {:ok, {name, obstacle}}
        end
      end)
    end
  end

  defp obstacles(_), do: Options.invalid(:against)

  defp indexed([], _, map), do: obstacles(map)

  defp indexed([value | rest], i, map),
    do: indexed(rest, i + 1, Map.put(map, Integer.to_string(i), value))

  defp indexed(_, _, _), do: Options.invalid(:against)

  def result(source) do
    with {:ok, r} <- Geometry.result(source),
         :ok <- TravelPath.validate(r.shape),
         {:ok, material} <- Smith.Part.region_solid(r),
         do: {:ok, {r.revision, material}}
  end

  def summarize(state, name, revision, opts, motion) do
    points = Enum.reverse(state.points)
    closest = Enum.min_by(points, & &1.measured)
    blocked = first(points, :interference, name)
    violation = first(points, :violation, name)

    unresolved =
      for {a, b} <- Enum.reverse(state.unresolved), do: %{against: name, from: a, to: b}

    coverage =
      cond do
        state.limited -> :inconclusive
        opts.method == :sampled -> :sampled
        unresolved == [] -> :continuous
        true -> :inconclusive
      end

    {status, reason} =
      cond do
        state.limited -> {:error, :evaluation_limit}
        violation != nil -> {:failed, nil}
        coverage == :inconclusive -> {:error, :inconclusive_travel}
        true -> {:passed, nil}
      end

    %{
      status: status,
      reason: reason,
      revision: revision,
      first_contact: first(points, :contact, name),
      first_interference: blocked,
      first_violation: violation,
      unobstructed_travel:
        travel_limit(blocked, motion.length, state.possible_contact, state.limited),
      compliant_travel:
        travel_limit(
          violation,
          motion.length,
          if(unresolved != [], do: hd(unresolved).from),
          state.limited
        ),
      minimum_clearance: evidence(closest, name),
      maximum_interference: evidence(Enum.max_by(points, & &1.interference_mm3), name),
      interference_intervals: intervals(points, name),
      analysis: %{
        method: opts.method,
        resolution: opts.resolution,
        evaluations: state.evaluations,
        possible_contact_from: state.possible_contact,
        coverage: coverage,
        unresolved_intervals: unresolved,
        clearance_lower_bound: state.lower
      }
    }
  end

  defp travel_limit(nil, length, nil, false), do: length
  defp travel_limit(nil, _, _, _), do: nil
  defp travel_limit(event, _, nil, _), do: elem(event.bracket, 0)
  defp travel_limit(event, _, prefix, _), do: min(prefix, elem(event.bracket, 0))

  defp evidence(point, name) do
    point |> Map.drop([:interference, :violation, :contact]) |> Map.put(:against, name)
  end

  defp first(points, kind, name) do
    Enum.reduce_while(points, nil, fn p, previous ->
      if p[kind] do
        {:halt, {:found, Map.put(evidence(p, name), :bracket, {previous || 0, p.at})}}
      else
        {:cont, p.at}
      end
    end)
    |> case do
      {:found, event} -> event
      _ -> nil
    end
  end

  defp intervals(points, name) do
    points
    |> Enum.chunk_by(& &1.interference)
    |> Enum.flat_map(fn
      [%{interference: true} = first | _] = run ->
        peak = Enum.max_by(run, & &1.interference_mm3)

        [
          %{
            against: name,
            from: first.at,
            to: List.last(run).at,
            maximum_at: peak.at,
            maximum_interference_mm3: peak.interference_mm3
          }
        ]

      _ ->
        []
    end)
  end

  defp aggregate(results, opts) do
    analyses = Enum.map(results, & &1.analysis)

    problem =
      Enum.find(results, &(&1.status == :error)) || Enum.find(results, &(&1.status == :failed))

    status = if problem, do: problem.status, else: :passed
    unresolved = Enum.flat_map(analyses, & &1.unresolved_intervals) |> Enum.sort_by(& &1.from)

    coverage =
      if Enum.any?(analyses, &(&1.coverage == :inconclusive)),
        do: :inconclusive,
        else: hd(analyses).coverage

    violation = earliest(results, :first_violation)
    blocked = earliest(results, :first_interference)

    %{
      status: status,
      reason: problem && problem.reason,
      minimum_clearance:
        Enum.min_by(results, &{&1.minimum_clearance.measured, &1.minimum_clearance.at}).minimum_clearance,
      first_violation: violation,
      first_contact: earliest(results, :first_contact),
      first_interference: blocked,
      unobstructed_travel: limit(results, :unobstructed_travel),
      compliant_travel: limit(results, :compliant_travel),
      maximum_interference:
        Enum.min_by(
          results,
          &{-&1.maximum_interference.interference_mm3, &1.maximum_interference.at}
        ).maximum_interference,
      interference_intervals:
        Enum.flat_map(results, & &1.interference_intervals) |> Enum.sort_by(& &1.from),
      analysis: %{
        coverage: coverage,
        method: opts.method,
        resolution: opts.resolution,
        unresolved_intervals: unresolved,
        evaluations: Enum.sum(Enum.map(analyses, & &1.evaluations)),
        possible_contact_from: Enum.min(Enum.map(analyses, & &1.possible_contact_from)),
        clearance_lower_bound: Enum.min(Enum.map(analyses, & &1.clearance_lower_bound))
      }
    }
  end

  defp limit(results, key) do
    if Enum.all?(results, &is_number(&1[key])), do: Enum.min(Enum.map(results, & &1[key]))
  end

  defp earliest(results, key) do
    results
    |> Enum.map(& &1[key])
    |> Enum.reject(&is_nil/1)
    |> Enum.min_by(& &1.at, fn -> nil end)
  end

  def pose(%{sources: %{moving: moving, obstacles: obstacles}, motion: motion} = travel, opts) do
    with :ok <- Options.check(opts, [:against, :at], [:at]),
         {:ok, name} <- replay_name(travel, opts[:against]),
         {:ok, at, name} <- coordinate(travel, name, opts[:at]),
         # A report may have been edited since, so check a named event too.
         :ok <- Options.ensure(is_number(at) and at >= 0 and at <= motion.length, :at),
         {:ok, moving} <- snapshot(moving, travel.geometry_revision),
         {:ok, fixed} <- fixed_snapshot(obstacles[name], travel.obstacles[name]),
         {:ok, shape} <- Motion.place(moving.shape, motion, at),
         {:ok, placed} <- Geometry.snapshot(shape),
         {:ok, common} <- OCEx.common(shape, fixed.shape),
         {:ok, intersection} <- Geometry.snapshot(common) do
      {:ok, %{moving: placed, obstacle: fixed, intersection: intersection, against: name, at: at}}
    end
  end

  def pose(_, _), do: {:error, :invalid_argument}

  defp fixed_snapshot(source, %{geometry_revision: rev}), do: snapshot(source, rev)
  defp fixed_snapshot(_, _), do: {:error, :unknown_model}

  defp snapshot(nil, _), do: {:error, :unknown_model}
  defp snapshot(%{revision: rev} = source, rev), do: Geometry.result(source)
  defp snapshot(_, _), do: {:error, :revision_mismatch}

  defp replay_name(_, nil), do: {:ok, nil}

  defp replay_name(%{joint: _, obstacles: obstacles}, path) do
    with {:ok, key} when key != nil <- Smith.Inspection.JointMotion.path_key(path) do
      obstacle_name(obstacles, key)
    else
      _ -> {:error, :invalid_name}
    end
  end

  defp replay_name(travel, name), do: obstacle_name(travel.obstacles, name)

  defp obstacle_name(map, name) when is_atom(name) or is_binary(name) do
    if Map.has_key?(map, to_string(name)),
      do: {:ok, to_string(name)},
      else: {:error, :unknown_model}
  end

  defp obstacle_name(_, _), do: {:error, :invalid_name}

  defp coordinate(t, name, key) when key in @events do
    summary = if name, do: t.obstacles[name], else: t

    case summary[key] do
      nil when key == :first_interference -> {:error, :no_interference}
      nil -> {:error, :no_event}
      event -> {:ok, event.at, event.against}
    end
  end

  defp coordinate(t, name, at) when is_number(at) do
    cond do
      name != nil -> {:ok, at, name}
      map_size(t.obstacles) == 1 -> {:ok, at, hd(Map.keys(t.obstacles))}
      true -> {:error, :ambiguous_selection}
    end
  end

  defp coordinate(_, _, _), do: Options.invalid(:at)
end
