defmodule Smith.Inspection.Sequence do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Motion, Options, Plane}
  alias Smith.Assembly.{Frame, Kinematics}
  alias Smith.Inspection.{Clearance, Travel, TravelPath}
  alias Smith.Inspection.Motion, as: Path

  @events Travel.events()

  def run(source, motion, opts) do
    # Every pair is certified, so there is no `:method` to choose.
    rules = [:contact, :ignore | Keyword.delete(Travel.rules(), :method)]

    with :ok <- Options.check(opts, rules, [:resolution]),
         {:ok, %Assembly.Result{} = assembly} <- Geometry.inspection_result(source),
         settings = opts |> Travel.settings() |> Map.delete(:method),
         {:ok, base} <- Kinematics.build(assembly),
         {:ok, coordinates, phases} <- Motion.resolve(motion, base),
         kinematics = Kinematics.drive(base, MapSet.new(coordinates, & &1.joint)),
         names = kinematics.members |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
         {:ok, shared} <- policies(Map.new([:contact, :ignore], &{&1, opts[&1] || []}), names),
         {:ok, phases} <- Geometry.collect(phases, &declare(&1, shared, names)),
         {:ok, bodies} <- bodies(kinematics.members),
         poses = Enum.flat_map(phases, &[&1.from, &1.to]),
         :ok <- Kinematics.precise(kinematics, reach(kinematics, bodies, poses), poses, 2) do
      pairs = pairs(names)
      context = %{kinematics: kinematics, bodies: bodies, settings: settings, ids: coordinates}

      with {:ok, phases, used} <- inspect_phases(phases, pairs, context),
           {:ok, phases, evaluations, found} <- measure_closest(phases, used, context) do
        phases = Enum.map(phases, &summarize(&1, context))
        report = report(assembly, coordinates, phases, pairs, evaluations, context)
        {:ok, update_in(report.analysis.exhausted, &(&1 or found == :limited))}
      end
    else
      {:ok, _} -> {:error, :invalid_assembly}
      error -> error
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  end

  # Loose edges have no volume, and overlapping members must count once.
  defp bodies(members) do
    with {:ok, bodies} <-
           Geometry.collect(members, fn {name, result} ->
             with {:ok, {_, material}} <- Travel.result(result),
                  {:ok, box} <- OCEx.Internal.envelope(material.shape),
                  do: {:ok, {name, %{shape: material.shape, box: box, result: result}}}
           end),
         do: {:ok, Map.new(bodies)}
  end

  # A phase turns the parts from where the phases before it have left them.
  defp reach(kinematics, bodies, poses) do
    boxes = for {_, body} <- bodies, do: body.box
    turns = for {{_, key} = turn, start} <- hd(poses), key != :offset, do: {turn, start}
    turning = Enum.any?(turns, fn {turn, start} -> Enum.any?(poses, &(&1[turn] != start)) end)
    frames = if turning, do: Enum.flat_map(poses, &Kinematics.frames(kinematics, &1)), else: []
    moved = for {_, frame} <- frames, do: Geometry.norm(frame.origin)
    Kinematics.reach(boxes) + 2 * Enum.max(moved, fn -> 0 end)
  end

  defp pairs(names),
    do: for({a, i} <- Enum.with_index(names, 1), b <- Enum.drop(names, i), do: {a, b})

  defp declare(phase, shared, names) do
    case policies(phase.policies, names) do
      {:ok, own} ->
        declared = Map.merge(shared, own, fn _, a, b -> if a == b, do: a, else: :conflict end)

        # Touching at the end of a phase implies permission to touch during it.
        declared =
          for {pair, :engage} <- own,
              shared[pair] == :contact,
              into: declared,
              do: {pair, :engage}

        if :conflict in Map.values(declared),
          do: failure(phase, :conflicting_pair),
          else: {:ok, %{phase | policies: declared}}

      {:error, reason} ->
        failure(phase, reason)
    end
  end

  defp failure(phase, reason),
    do: {:error, %Smith.Error{operation: :move, step: phase.index, reason: reason}}

  defp policies(policies, names) do
    with {:ok, declared} <-
           Geometry.collect(policies, fn {policy, pairs} ->
             with {:ok, pairs} <- declared(pairs, names),
                  do: {:ok, for(p <- pairs, do: {p, policy})}
           end) do
      declared = Enum.concat(declared)

      if length(declared) == length(Enum.uniq_by(declared, &elem(&1, 0))),
        do: {:ok, Map.new(declared)},
        else: {:error, :conflicting_pair}
    end
  end

  defp declared(pairs, names) when is_list(pairs) and length(pairs) >= 0 do
    with {:ok, pairs} <-
           Geometry.collect(pairs, fn
             {a, b} ->
               with {:ok, a} <- leaves(a, names), {:ok, b} <- leaves(b, names) do
                 if Enum.any?(a, &(&1 in b)),
                   do: {:error, :invalid_pair},
                   else: {:ok, for(x <- a, y <- b, do: if(x < y, do: {x, y}, else: {y, x}))}
               end

             _ ->
               {:error, :invalid_pair}
           end),
         do: {:ok, pairs |> Enum.concat() |> Enum.uniq()}
  end

  defp declared(_, _), do: {:error, :invalid_pair}

  # A subassembly stands for all of its enabled leaves.
  defp leaves(path, names) do
    key = Assembly.path_key(path)

    case key && Enum.filter(names, &(&1 == key or String.starts_with?(&1, key <> "/"))) do
      [_ | _] = found -> {:ok, found}
      _ -> {:error, :unknown_part}
    end
  end

  defp inspect_phases(phases, pairs, context) do
    Enum.reduce_while(phases, {:ok, [], 0}, fn phase, {:ok, done, used} ->
      case inspect_phase(phase, pairs, used, context) do
        {:ok, phase, used} -> {:cont, {:ok, [phase | done], used}}
        error -> {:halt, error}
      end
    end)
    |> then(&with {:ok, phases, used} <- &1, do: {:ok, Enum.reverse(phases), used})
  end

  defp inspect_phase(phase, pairs, used, %{kinematics: kinematics} = context) do
    at = fn t -> Map.new(phase.to, fn {key, b} -> {key, blend(phase.from[key], b, t)} end) end
    frames = &Kinematics.frames(kinematics, at.(&1))

    change =
      Enum.reduce(phase.to, %{}, fn {{joint, key}, b}, change ->
        Map.update(change, joint, %{key => b - phase.from[{joint, key}]}, fn rates ->
          Map.put(rates, key, b - phase.from[{joint, key}])
        end)
      end)

    phase = Map.merge(phase, %{frames: frames, start: frames.(0), change: change, pose: at})

    pairs
    |> Enum.reduce_while({:ok, [], used}, fn pair, {:ok, checks, used} ->
      case inspect_pair(pair, phase, used, context) do
        {:ok, nil} -> {:cont, {:ok, checks, used}}
        {:ok, check} -> {:cont, {:ok, [check | checks], used + check.evaluations}}
        error -> {:halt, error}
      end
    end)
    |> then(
      &with {:ok, checks, used} <- &1,
            do: {:ok, Map.put(phase, :checks, Enum.reverse(checks)), used}
    )
  end

  # Boxes prove most pairs clear without saying how close they came. Measure the
  # least certain of them until no remaining bound is below the smallest gap found,
  # or the budget runs out. The report's lower bound covers what was not measured, and
  # `:limited` says that the smallest gap may be elsewhere.
  defp measure_closest(phases, used, context) do
    checks =
      for phase <- phases, %{policy: :clear} = check <- phase.checks, do: {phase.index, check}

    smallest =
      Enum.min(for({_, %{minimum_clearance: %{measured: d}}} <- checks, do: d), fn -> nil end)

    open = for {_, %{measure: _, clearance_lower_bound: bound}} = c <- checks, do: {bound, c}
    budget = context.settings.max_evaluations - used

    case Enum.min_by(open, &elem(&1, 0), fn -> nil end) do
      {bound, _} when budget <= 1 and (smallest == nil or bound < smallest) ->
        {:ok, phases, used, :limited}

      {bound, {index, check}} when smallest == nil or bound < smallest ->
        with {:ok, measured} <- check.measure.(budget) do
          found = if proven?(check, measured), do: observed(check, measured), else: measured

          phases =
            for phase <- phases do
              if phase.index == index,
                do: %{
                  phase
                  | checks: Enum.map(phase.checks, &if(&1 == check, do: found, else: &1))
                },
                else: phase
            end

          measure_closest(phases, used + measured.evaluations, context)
        end

      _ ->
        {:ok, phases, used, :complete}
    end
  end

  # An unfinished measurement does not weaken what the boxes proved, unless it
  # contradicts them.
  defp proven?(check, %{status: :error, minimum_clearance: %{measured: gap}}),
    do: gap >= check.clearance_lower_bound - Clearance.epsilon()

  defp proven?(_, _), do: false

  defp observed(check, measured) do
    check
    |> Map.delete(:measure)
    |> Map.merge(Map.take(measured, [:evaluations, :exhausted, :minimum_clearance, :end]))
  end

  # Exact ends keep a finished phase at its declared coordinates.
  defp blend(a, _, t) when t == 0, do: a
  defp blend(_, b, t) when t == 1, do: b
  defp blend(a, b, t), do: a + (b - a) * t

  defp inspect_pair(
         {a, b} = pair,
         phase,
         used,
         %{kinematics: kinematics, bodies: bodies} = context
       ) do
    {ga, gb} = {Kinematics.group(kinematics, a), Kinematics.group(kinematics, b)}
    chain = Kinematics.chain(kinematics, ga, gb, phase.change)
    policy = Map.get(phase.policies, pair, :clear)

    cond do
      # Parts that stand still can still fail to be where a phase needs them.
      chain == [] and policy != :engage ->
        {:ok, nil}

      policy == :ignore ->
        {:ok, %{models: [a, b], policy: :ignore, status: :unchecked, evaluations: 0}}

      true ->
        relative = &(phase.frames.(&1) |> Kinematics.relative(ga, gb))
        origin = relative.(0)

        with {:ok, shape} <- place(bodies[a].shape, origin),
             rounding = Kinematics.rounding(kinematics, [ga, gb], [phase.from, phase.to]),
             boxes = {bodies[a].box, bodies[b].box},
             {:ok, motion} <- motion(chain, origin, relative, phase, {ga, gb}, boxes, rounding) do
          check({a, b}, policy, shape, motion, phase, used, gb, context)
        end
    end
  end

  defp place(shape, frame) do
    if frame == Frame.identity(), do: {:ok, shape}, else: Plane.place(shape, frame)
  end

  defp motion(chain, origin, relative, phase, {ga, gb}, {a_box, b_box}, rounding) do
    corners = Enum.map(Kinematics.corners(a_box), &Kinematics.point(origin, &1))
    travel = Plane.sub(relative.(1).origin, origin.origin)
    distance = Geometry.norm(travel)

    cond do
      # Nothing moves, or prismatic joints cancel and leave the pair where it was.
      Kinematics.translation?(chain) and distance <= rounding ->
        still = Frame.identity()

        {:ok,
         %{unit: :progress, length: 1, speed: 0, relative: fn _ -> still end, corners: corners}}

      Kinematics.translation?(chain) ->
        with {:ok, direction} <- Geometry.unit(travel) do
          {:ok,
           %{unit: :mm, length: distance, speed: 1.0, direction: direction, corners: corners}}
        end

      true ->
        inverse = Frame.inverse(origin)
        a_world = Enum.map(Kinematics.corners(a_box), &Kinematics.point(phase.start[ga], &1))
        b_world = Enum.map(Kinematics.corners(b_box), &Kinematics.point(phase.start[gb], &1))

        {:ok,
         %{
           unit: :progress,
           length: 1,
           speed: Kinematics.speed(chain, phase.start, a_world, b_world),
           relative: &Frame.compose(relative.(&1), inverse),
           corners: corners
         }}
    end
  end

  defp check(_, policy, _, %{speed: 0}, _, _, _, _) when policy != :engage, do: {:ok, nil}

  defp check({a, b}, policy, shape, motion, phase, used, gb, context) do
    settings = context.settings
    clear? = policy == :clear

    opts =
      Map.merge(settings, %{
        method: if(clear?, do: :adaptive, else: :sampled),
        minimum: if(clear?, do: settings.minimum, else: 0),
        step: Travel.step(settings.resolution, motion),
        max_evaluations: settings.max_evaluations - used
      })

    fixed = context.bodies[b]
    box = Kinematics.box(motion.corners)
    path = TravelPath.path(shape, box, fixed.shape, fixed.box, motion, opts)
    base = %{models: [a, b], policy: policy}

    measure = fn budget ->
      with {:ok, state} <- TravelPath.inspect_path(put_in(path.opts.max_evaluations, budget)) do
        event = &(&1 && event(&1, motion, phase, gb, context))
        summary = Travel.summarize(state, b, nil, opts, motion)

        {:ok,
         base
         |> Map.merge(evidence(summary, motion, event))
         |> Map.put(:end, event.(Enum.find(state.points, &(&1.at == motion.length))))
         |> settle(settings)}
      end
    end

    cond do
      lower = policy != :engage && TravelPath.certify(path) ->
        {:ok,
         Map.merge(base, unmeasured(:passed, nil, :continuous, lower, []))
         |> Map.put(:measure, measure)}

      opts.max_evaluations < 1 ->
        whole = [%{from: 0, to: 1}]
        {:ok, Map.merge(base, unmeasured(:error, :evaluation_limit, :inconclusive, nil, whole))}

      true ->
        measure.(opts.max_evaluations)
    end
  end

  defp unmeasured(status, reason, coverage, lower, unresolved) do
    %{
      status: status,
      reason: reason,
      coverage: coverage,
      exhausted: reason == :evaluation_limit,
      evaluations: 0,
      clearance_lower_bound: lower,
      minimum_clearance: nil,
      maximum_interference: nil,
      first_contact: nil,
      first_interference: nil,
      first_violation: nil,
      end: nil,
      unresolved: unresolved
    }
  end

  # A problem that was measured stands, even when the budget ran out before the rest.
  defp settle(%{first_violation: %{}} = check, _), do: %{check | status: :failed, reason: nil}

  # The final sample decides engagement, so an overlap cannot stand in for it.
  defp settle(%{policy: :engage, end: %{measured: gap}} = check, settings)
       when gap > settings.tolerance,
       do: %{check | status: :failed, reason: :not_engaged}

  defp settle(check, _), do: check

  defp evidence(summary, motion, event) do
    %{
      status: summary.status,
      reason: summary.reason,
      coverage: summary.analysis.coverage,
      exhausted: summary.analysis.exhausted,
      evaluations: summary.analysis.evaluations,
      clearance_lower_bound: summary.analysis.clearance_lower_bound,
      minimum_clearance: event.(summary.minimum_clearance),
      maximum_interference: event.(summary.maximum_interference),
      first_contact: event.(summary.first_contact),
      first_interference: event.(summary.first_interference),
      first_violation: event.(summary.first_violation),
      unresolved:
        for(
          i <- summary.analysis.unresolved_intervals,
          do: %{from: Path.progress(motion, i.from), to: Path.progress(motion, i.to)}
        )
    }
  end

  # Samples are taken in the frame of the second body. Report them in the world.
  defp event(event, motion, phase, gb, context) do
    progress = Path.progress(motion, event.at)
    frame = phase.frames.(progress)[gb]

    %{
      phase: phase.index,
      progress: progress,
      pose: named(phase.pose.(progress), context.ids),
      measured: event.measured,
      interference_mm3: event.interference_mm3,
      point_a: Kinematics.point(frame, event.point_a),
      point_b: Kinematics.point(frame, event.point_b)
    }
  end

  defp named(pose, ids), do: Map.new(ids, &{&1.id, pose[{&1.joint, &1.coordinate}]})

  defp summarize(%{checks: checks} = phase, context) do
    checks = Enum.map(checks, &Map.delete(&1, :measure))
    judged = Enum.reject(checks, &(&1.policy == :ignore))

    %{
      index: phase.index,
      name: phase.name,
      from: named(phase.from, context.ids),
      to: named(phase.to, context.ids),
      status: if(judged == [], do: :unchecked, else: status(judged)),
      coverage: coverage(judged),
      checks: checks
    }
  end

  # As in a single travel, one collision disproves the motion whatever is undecided.
  defp status(checks) do
    cond do
      Enum.any?(checks, &(&1.status == :failed)) -> :failed
      Enum.any?(checks, &(&1.status == :error)) -> :error
      true -> :passed
    end
  end

  defp coverage([]), do: :none

  defp coverage(checks) do
    found = Enum.map(checks, & &1.coverage)

    cond do
      :inconclusive in found -> :inconclusive
      :sampled in found -> :sampled
      true -> :continuous
    end
  end

  defp report(assembly, coordinates, phases, pairs, evaluations, context) do
    checks = for phase <- phases, check <- phase.checks, do: check
    judged = Enum.reject(checks, &(&1.policy == :ignore))
    seen = MapSet.new(judged, & &1.models)

    # Other pairs are meant to touch, so their contact says nothing about a gap.
    clear = Enum.filter(judged, &(&1.policy == :clear))
    first = &{&1.phase, &1.progress}

    ignored =
      Enum.group_by(
        for(phase <- phases, %{policy: :ignore} = c <- phase.checks, do: {c.models, phase.index}),
        &elem(&1, 0),
        &elem(&1, 1)
      )

    unchecked =
      for {a, b} <- pairs, models = [a, b], ignored[models] || models not in seen do
        case ignored do
          %{^models => phases} -> %{models: models, reason: :ignored, phases: phases}
          _ -> %{models: models, reason: :static, phases: Enum.map(phases, & &1.index)}
        end
      end

    status = if judged == [], do: :error, else: status(judged)

    %{
      kind: :sequence,
      status: status,
      reason:
        cond do
          judged == [] -> :no_moving_pairs
          status == :passed -> nil
          true -> Enum.find(judged, &(&1.status == status)).reason
        end,
      source_revision: assembly.revision,
      configuration: assembly.configuration,
      coordinates:
        Enum.map(coordinates, &Map.take(&1, [:id, :joint, :coordinate, :value, :unit])),
      phases: phases,
      unchecked: unchecked,
      minimum_clearance: leading(clear, :minimum_clearance, &{&1.measured, first.(&1)}),
      first_contact: leading(clear, :first_contact, first),
      first_violation: leading(judged, :first_violation, first),
      first_interference: leading(judged, :first_interference, first),
      maximum_interference:
        leading(judged, :maximum_interference, &{-&1.interference_mm3, first.(&1)}),
      minimum: context.settings.minimum,
      tolerance: context.settings.tolerance,
      volume_tolerance: context.settings.volume_tolerance,
      analysis: %{
        coverage: coverage(judged),
        exhausted: Enum.any?(judged, & &1.exhausted),
        resolution: context.settings.resolution,
        evaluations: evaluations,
        clearance_lower_bound: lower_bound(judged)
      },
      source: assembly
    }
  end

  defp leading(checks, key, order) do
    for(check <- checks, event = check[key], do: Map.put(event, :models, check.models))
    |> Enum.min_by(order, fn -> nil end)
  end

  # Contact pairs are meant to reach zero, so they would hide the useful bound.
  defp lower_bound(checks) do
    bounds = for %{policy: :clear} = c <- checks, do: c.clearance_lower_bound
    if bounds != [] and Enum.all?(bounds, &is_number/1), do: Enum.min(bounds)
  end

  # Known violations come first, in the order the motion reaches them.
  def problems(report) do
    for(
      phase <- report.phases,
      check <- phase.checks,
      check.status in [:failed, :error],
      do: {phase, check}
    )
    |> Enum.sort_by(fn {phase, check} ->
      event = check.first_violation || check.first_interference
      {check.status == :error, phase.index, if(event, do: event.progress, else: 1)}
    end)
  end

  # Review controls that reach every pose of the motion.
  def controls(%{kind: :sequence, source: %Assembly.Result{} = source} = report) do
    with {:ok, base} <- Kinematics.build(source),
         ids = Enum.map(report.coordinates, & &1.id),
         {:ok, moved} <- Geometry.collect(ids, &Kinematics.coordinate(base, &1)),
         # Poses use the canonical names, so another spelling is not enough.
         true <- Enum.map(moved, & &1.id) == ids do
      controls =
        for {joint, moved} <- Enum.group_by(moved, & &1.joint) do
          used = Map.new(moved, &{&1.coordinate, travelled(report, &1)})

          ranges =
            for {key, value, limit} <- Kinematics.joint(base, joint),
                do: {key, used[key] || limit || {value - 1, value + 1}}

          {joint, range: ranges}
        end

      {:ok, controls}
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  # A coordinate that is named but never moves still needs a usable slider.
  defp travelled(report, %{id: id}) do
    {low, high} =
      report.phases |> Enum.flat_map(&[&1.from[id], &1.to[id]]) |> Enum.min_max()

    if low < high, do: {low, high}
  end

  def pose(%{kind: :sequence, source: %Assembly.Result{} = source} = report, opts) do
    rules = [:phase, at: &(&1 in @events), progress: &Path.progress?/1]

    with :ok <- Options.check(opts, rules),
         {:ok, phase, progress} <- position(report, Map.new(opts)),
         pose = Map.new(phase.to, fn {id, b} -> {id, blend(phase.from[id], b, progress)} end),
         :ok <- recorded(report[opts[:at]], pose),
         :ok <- same(source, report),
         {:ok, source} <- Geometry.inspection_result(source),
         {:ok, base} <- Kinematics.build(source),
         {:ok, moved} <- Geometry.collect(Map.keys(pose), &Kinematics.coordinate(base, &1)) do
      kinematics = Kinematics.drive(base, MapSet.new(moved, & &1.joint))
      values = Map.new(moved, &{{&1.joint, &1.coordinate}, pose[&1.id]})
      frames = Kinematics.frames(kinematics, values)

      with {:ok, models} <-
             Geometry.collect(kinematics.members, fn {name, result} ->
               with {:ok, shape} <-
                      place(result.shape, frames[Kinematics.group(kinematics, name)]),
                    {:ok, placed} <- Geometry.snapshot(shape),
                    do: {:ok, {name, placed}}
             end),
           do:
             {:ok, %{phase: phase.index, progress: progress, pose: pose, models: Map.new(models)}}
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  end

  def pose(_, _), do: {:error, :invalid_argument}

  # The phases of an edited report can lead somewhere else than its events.
  defp recorded(nil, _), do: :ok
  defp recorded(event, pose), do: Options.ensure(event[:pose] == pose, :at)

  # Joints can differ while every part starts in the same place.
  defp same(%{revision: r, configuration: c}, %{source_revision: r, configuration: c}), do: :ok
  defp same(_, _), do: {:error, :revision_mismatch}

  defp position(_, %{at: _, phase: _}), do: Options.conflict(:phase)
  defp position(_, %{at: _, progress: _}), do: Options.conflict(:progress)

  defp position(report, %{at: event}) do
    case report[event] do
      nil -> {:error, :no_event}
      %{phase: index, progress: progress} -> moment(report, index, progress, :at)
      _ -> Options.invalid(:at)
    end
  end

  defp position(report, %{phase: index, progress: progress}),
    do: moment(report, index, progress, :phase)

  defp position(_, %{phase: _}), do: Options.missing(:progress)
  defp position(_, %{progress: _}), do: Options.missing(:phase)
  defp position(_, _), do: Options.missing(:at)

  # A report may have been edited since, so check a named event too.
  defp moment(report, index, progress, key) do
    phase = Enum.find(report.phases, &(&1.index == index))

    if phase != nil and Path.progress?(progress),
      do: {:ok, phase, progress},
      else: Options.invalid(key)
  end
end
