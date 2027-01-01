defmodule Smith.Review.Evidence do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Inspection, Part, Result}
  alias Smith.Inspection.{JointMotion, Motion}

  @events [
    :first_contact,
    :first_violation,
    :first_interference,
    :minimum_clearance,
    :maximum_interference
  ]
  @mismatch {:error, :revision_mismatch}
  @invalid {:error, :invalid_options}

  def build(_, _, inspections, _) when inspections == %{},
    do: {:ok, %{inspections: [], meshes: %{}}}

  def build(result, scene, inspections, mesh_opts)
      when is_map(inspections) and not is_struct(inspections) do
    # Keep excluded names so they cannot fall back to an identical installed part.
    names =
      case result do
        %Assembly.Result{} ->
          {:ok, members} = Assembly.members(result)
          Map.new(members, &{&1.key, nil})

        _ ->
          %{}
      end

    leaves =
      Enum.reduce(scene.items, names, fn item, names ->
        Map.put(names, item.key, if(item.enabled, do: item.revision))
      end)

    revisions = for {_, rev} <- leaves, rev, into: MapSet.new([result.revision]), do: rev
    ctx = %{result: result, controls: scene.controls, leaves: leaves, revisions: revisions}

    with {:ok, pairs} <- Geometry.names(inspections),
         {:ok, records} <- Geometry.collect(pairs, &named(&1, ctx)),
         {:ok, meshes} <- meshes(records, mesh_opts) do
      {:ok, %{inspections: Enum.map(records, &elem(&1, 0)), meshes: meshes}}
    end
  end

  def build(_, _, _, _), do: @invalid

  defp named({name, report}, ctx) do
    with true <- text?(name),
         {:ok, {data, overlays}} <- summarize(report, ctx),
         true <- safe?(data) do
      {:ok, {Map.put(data, :name, name), overlays}}
    else
      false -> @invalid
      error -> error
    end
  end

  defp meshes(records, opts) do
    records
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.uniq_by(& &1.revision)
    |> Geometry.collect(fn result ->
      with {:ok, mesh} <- Smith.Kino.Data.build(result, opts) do
        {:ok, {result.revision, Map.take(mesh, [:vertices, :triangles, :lines, :edge_lines])}}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      error -> error
    end
  end

  defp summarize(%Inspection{} = run, ctx)
       when is_map(run.sources) and is_map(run.models) and is_list(run.checks) do
    with true <- map_size(run.sources) > 0 and map_size(run.sources) == map_size(run.models),
         model_ctx = model_context(run, ctx),
         {:ok, models} <-
           Geometry.collect(Enum.sort(run.sources), &model(&1, run.models, model_ctx)),
         true <- revision(models) == run.revision,
         true <- is_nil(run.profile) or Smith.PrintProfile.validate(run.profile) == :ok,
         true <- Enum.all?(run.checks, &print_context?(&1, run)),
         {:ok, checks} <- Geometry.collect(run.checks, &check(&1, ctx, run.sources)) do
      data = %{
        kind: :run,
        status: run.status,
        revision: run.revision,
        profile: run.profile && Map.take(run.profile, [:name, :material, :revision]),
        placement: run.placement && Map.take(run.placement, [:rotation, :offset, :on_bed]),
        models: models,
        checks: Enum.map(checks, &elem(&1, 0))
      }

      {:ok, {data, Enum.flat_map(checks, &elem(&1, 1))}}
    else
      false -> @mismatch
      error -> error
    end
  end

  defp summarize(
         %{
           added: added,
           removed: removed,
           added_mm3: a,
           removed_mm3: r,
           before_revision: before,
           after_revision: after_rev
         } = change,
         ctx
       )
       when is_number(a) and is_number(r) do
    with true <- before in ctx.revisions or after_rev in ctx.revisions,
         %{added_revision: added_rev, removed_revision: removed_rev} <- change,
         :ok <- diagnostic(added, added_rev, a),
         :ok <- diagnostic(removed, removed_rev, r) do
      data = %{
        kind: :compare,
        before_revision: before,
        after_revision: after_rev,
        stage: if(after_rev in ctx.revisions, do: :after, else: :before),
        added_mm3: a,
        removed_mm3: r,
        added: if(a > 0, do: added.revision),
        removed: if(r > 0, do: removed.revision)
      }

      {:ok, {data, for({v, shape} <- [{a, added}, {r, removed}], v > 0, do: shape)}}
    else
      {:error, _} = error -> error
      _ -> @mismatch
    end
  end

  defp summarize(
         %{
           source_revision: stock,
           result: %Result{} = cut,
           removed: removed,
           travel: paths,
           status: status,
           minimum_floor: _,
           minimum_wall: _,
           protected: protected,
           violations: violations
         } = pocket,
         ctx
       )
       when status in [:passed, :failed, :error] and is_map(paths) and map_size(paths) > 0 and
              is_map(protected) and is_list(violations) do
    with true <- cut.revision in ctx.revisions or stock in ctx.revisions,
         %{removed_revision: removed_rev, removed_volume_mm3: volume} <- pocket,
         :ok <- snapshot(cut),
         :ok <- diagnostic(removed, removed_rev, volume),
         {:ok, travels} <- Geometry.collect(Enum.sort(paths), &withdrawal(&1, cut)) do
      data =
        pocket
        |> Map.take([
          :status,
          :source_revision,
          :minimum_floor,
          :minimum_wall,
          :violations,
          :protected,
          :minimum_clearance,
          :removed_volume_mm3,
          :direction,
          :distance
        ])
        |> Map.merge(%{
          kind: :pocket,
          result_revision: cut.revision,
          removed: removed.revision,
          stage: if(cut.revision in ctx.revisions, do: :cut, else: :stock),
          travel: travels
        })

      {:ok, {data, [removed]}}
    else
      {:error, _} = error -> error
      _ -> @mismatch
    end
  end

  defp summarize(%{sources: %{}, motion: %{}, obstacles: %{}} = path, ctx),
    do: travel(path, ctx, nil)

  defp summarize(_, _), do: @invalid

  # Printability always binds "model" to the entire part, even when a
  # material region has that name. Ordinary named runs use region identity.
  defp model_context(%{placement: %{}}, %{result: %Part.Result{revision: rev}} = ctx),
    do: %{ctx | leaves: Map.put(ctx.leaves, "model", rev)}

  defp model_context(_, ctx), do: ctx

  defp model({name, %{revision: rev} = source}, models, ctx) when is_binary(name) do
    with true <- text?(name) and matches?(name, rev, ctx) and materials?(source, ctx.result),
         %{revision: ^rev} = summary <- models[name],
         :ok <- snapshot(source) do
      {:ok,
       summary
       |> Map.take([:revision, :valid, :volume_mm3, :area_mm2, :bounds])
       |> Map.put(:name, name)}
    else
      {:error, _} = error -> error
      _ -> @mismatch
    end
  end

  defp model(_, _, _), do: @mismatch

  defp matches?(name, revision, ctx) do
    key = if is_struct(ctx.result, Assembly.Result), do: Assembly.path_key(name), else: name

    case Map.fetch(ctx.leaves, key) do
      {:ok, member} -> member == revision
      :error -> revision in ctx.revisions
    end
  end

  # Parts carry their materials in the revision. An assembly does not.
  defp materials?(%Assembly.Result{} = source, %Assembly.Result{} = result),
    do: Assembly.regions(source) == Assembly.regions(result)

  defp materials?(_, _), do: true

  defp revision(models) do
    models |> Enum.map(&{&1.name, &1.revision}) |> :erlang.term_to_binary() |> Geometry.hash()
  end

  defp print_context?(%{} = check, run) do
    (is_nil(check[:profile_revision]) or
       (not is_nil(run.profile) and check.profile_revision == run.profile.revision)) and
      (is_nil(check[:placement]) or check.placement == run.placement)
  end

  defp print_context?(_, _), do: false

  defp check(
         %{
           kind: :measurement,
           measurement: %Smith.Measure{
             kind: :thickness,
             points: [a, b],
             source_revision: revision
           }
         } = c,
         ctx,
         sources
       ) do
    c
    |> Map.delete(:measurement)
    |> Map.merge(%{point_a: a, point_b: b, source_revision: revision})
    |> check(ctx, sources)
  end

  defp check(%{kind: kind, motion: %{}} = check, ctx, sources)
       when kind in [:travel, :first_contact],
       do: travel(check, ctx, sources)

  defp check(%{status: status} = c, _, sources) when status in [:passed, :failed, :error] do
    with true <- valid_check_source?(c, sources) do
      data =
        Map.take(c, [
          :index,
          :kind,
          :status,
          :models,
          :measured,
          :unit,
          :expected,
          :tolerance,
          :point,
          :point_a,
          :point_b,
          :feature,
          :mode,
          :within,
          :coverage,
          :topology,
          :excess_mm,
          :region,
          :measurement_status,
          :interference_mm3,
          :volume_tolerance,
          :source_revision
        ])

      data = if is_atom(c[:reason]), do: Map.put(data, :reason, c[:reason]), else: data

      data =
        if is_map(c[:sampling]) do
          sampling =
            Map.take(c.sampling, [
              :samples,
              :resolution,
              :resolution_mm,
              :deflection_mm,
              :subdivisions,
              :excluded_samples
            ])

          Map.put(data, :sampling, sampling)
        else
          data
        end

      data =
        if c[:errors], do: Map.put(data, :errors, Enum.map(c.errors, &sample_error/1)), else: data

      data =
        if c[:findings],
          do: Map.put(data, :findings, Enum.map(c.findings, &finding/1)),
          else: data

      {:ok, {with_scope(data, c), []}}
    else
      false -> @mismatch
    end
  end

  defp check(_, _, _), do: @invalid

  defp sample_error(reason) when is_atom(reason), do: %{reason: reason}
  defp sample_error(error), do: Map.take(error, [:reason, :region, :solid_index, :feature])

  defp with_scope(data, %{scope: %{mode: mode, names: names}}),
    do: Map.put(data, :scope, %{mode: mode, names: names})

  defp with_scope(data, _), do: data

  defp finding(finding) do
    finding
    |> Map.take([
      :classification,
      :status,
      :reason,
      :layer,
      :span_mm,
      :maximum_span_mm,
      :angle,
      :maximum_angle,
      :point,
      :start,
      :finish,
      :area_mm2,
      :supported_ends,
      :anchor_lengths_mm,
      :feature
    ])
    |> with_scope(finding)
  end

  defp valid_check_source?(%{source_revision: rev, models: [name]}, sources),
    do: match?(%{revision: ^rev}, sources[name])

  defp valid_check_source?(%{findings: _}, _), do: false

  defp valid_check_source?(%{status: :error}, _), do: true

  defp valid_check_source?(%{models: names}, sources) when is_list(names),
    do: Enum.all?(names, &Map.has_key?(sources, &1))

  defp valid_check_source?(_, _), do: false

  defp withdrawal(
         {name, %{requested_travel: length, obstacles: %{"stock" => %{revision: rev}}} = path},
         %{revision: rev}
       )
       when is_binary(name) do
    with :ok <- retained(path),
         {:ok, {record, []}} <- path_record(path, nil, {0, length}) do
      {:ok, Map.put(record, :name, name)}
    end
  end

  defp withdrawal(_, _), do: @mismatch

  defp travel(
         %{
           joint: %{path: path, coordinate: key, range: {a, b} = range} = joint,
           source_revision: rev,
           geometry_revision: geometry,
           motion: motion,
           obstacles: obstacles
         } = t,
         %{result: %Assembly.Result{revision: rev} = assembly} = ctx,
         sources
       )
       when key in [:angle, :offset] and is_number(a) and is_number(b) and is_map(obstacles) do
    opts = [{key, range}, joint: path, against: Map.keys(obstacles)]

    # The installed compound omits references and cannot identify the joint axis or limits.
    with {:ok, moving, fixed, settings, ^joint} <- JointMotion.resolve(assembly, opts),
         true <- Map.take(ctx.leaves, Map.keys(joint.moving)) == joint.moving,
         true <- Map.take(ctx.leaves, Map.keys(joint.obstacles)) == joint.obstacles,
         {:ok, material} <- Part.region_solid(moving),
         {:ok, ^motion} <- Motion.new(material.shape, settings),
         true <- material.revision == geometry,
         {:ok, pairs} <- Geometry.collect(fixed, &obstacle(&1, obstacles)),
         {:ok, replay} <- replay(t, sources, material, Map.new(pairs)) do
      slider = Enum.find(ctx.controls, &(&1.joint == path and &1.coordinate == key))
      path_record(replay, slider, range)
    else
      _ -> @mismatch
    end
  end

  defp travel(%{joint: _}, _, _), do: @mismatch

  defp travel(
         %{source_revision: rev, obstacles: obstacles, requested_travel: length} = t,
         ctx,
         sources
       )
       when is_map(obstacles) and is_number(length) do
    with true <- rev in ctx.revisions,
         true <-
           Enum.all?(obstacles, fn
             {name, %{revision: r}} when is_binary(name) -> matches?(name, r, ctx)
             _ -> false
           end),
         :ok <- if(is_nil(sources), do: retained(t), else: check_path(t, sources)) do
      path_record(t, nil, {0, length})
    else
      false -> @mismatch
      error -> error
    end
  end

  defp travel(_, _, _), do: @invalid

  defp obstacle({name, %{revision: rev} = result}, obstacles) do
    with %{revision: ^rev, geometry_revision: geometry} <- obstacles[name],
         {:ok, %{revision: ^geometry} = material} <- Part.region_solid(result) do
      {:ok, {name, material}}
    else
      _ -> @mismatch
    end
  end

  # Inspection.run drops replay snapshots. Recover them from the re-resolved assembly only.
  defp replay(t, nil, _, _) do
    with :ok <- retained(t), do: {:ok, t}
  end

  defp replay(%{models: [name], source_revision: rev} = t, sources, moving, fixed) do
    case sources[name] do
      %Assembly.Result{revision: ^rev} ->
        {:ok, Map.put(t, :sources, %{moving: moving, obstacles: fixed})}

      _ ->
        @mismatch
    end
  end

  defp replay(_, _, _, _), do: @mismatch

  defp check_path(%{models: [name | _], source_revision: rev, obstacles: obstacles}, sources) do
    if match?(%{revision: ^rev}, sources[name]) and
         Enum.all?(obstacles, fn {key, %{revision: r}} ->
           match?(%{revision: ^r}, sources[key])
         end) do
      :ok
    else
      @mismatch
    end
  end

  defp check_path(_, _), do: @mismatch

  defp retained(%{
         geometry_revision: rev,
         obstacles: obstacles,
         sources: %{moving: %{revision: rev} = moving, obstacles: fixed}
       })
       when is_map(fixed) and map_size(fixed) == map_size(obstacles) do
    with :ok <- snapshot(moving),
         {:ok, _} <-
           Geometry.collect(fixed, fn
             {name, %{revision: r} = result} ->
               with %{geometry_revision: ^r} <- obstacles[name],
                    :ok <- snapshot(result),
                    do: {:ok, r}

             _ ->
               @mismatch
           end) do
      :ok
    else
      _ -> @mismatch
    end
  end

  defp retained(_), do: @mismatch

  defp diagnostic(%Result{revision: rev} = result, rev, volume)
       when is_number(volume) and volume >= 0 do
    with :ok <- snapshot(result),
         {:ok, measured} <- OCEx.volume(result.shape),
         true <- measured == volume do
      :ok
    else
      false -> @mismatch
      error -> error
    end
  end

  defp diagnostic(_, _, _), do: @mismatch

  defp snapshot(%{__struct__: type, shape: %OCEx.Shape{}} = result)
       when type in [Result, Part.Result, Assembly.Result] do
    with {:ok, _} <- Geometry.inspection_result(result), do: :ok
  end

  defp snapshot(_), do: @mismatch

  defp path_record(
         %{
           analysis:
             %{
               coverage: coverage,
               method: method,
               resolution: resolution,
               evaluations: evaluations,
               unresolved_intervals: intervals
             } = analysis,
           obstacles: obstacles,
           motion: %{unit: unit, length: length},
           unit: reported,
           requested_travel: length,
           status: status,
           minimum_clearance: %{},
           first_interference: _,
           first_contact: _,
           first_violation: _
         } = path,
         slider,
         {a, b}
       )
       when coverage in [:continuous, :sampled, :inconclusive] and is_list(intervals) and
              method in [:sampled, :adaptive] and is_integer(evaluations) and
              is_number(resolution) and
              status in [:passed, :failed, :error] and unit in [:mm, :degrees] and
              length == abs(b - a) and length > 0 and map_size(obstacles) > 0 do
    with true <- Map.get(path, :travel_unit, reported) == unit,
         true <-
           coverage == :inconclusive or
             (intervals == [] and coverage == :sampled == (method == :sampled)),
         {:ok, targets} <- Geometry.collect(Enum.sort(obstacles), &target/1),
         {:ok, spans} <- Geometry.collect(intervals, &interval(&1, path)),
         {:ok, events} <- events(path, slider, a, b),
         {:ok, meshes} <- intersections(path, events) do
      info =
        Map.take(analysis, [
          :coverage,
          :exhausted,
          :method,
          :resolution,
          :evaluations,
          :clearance_lower_bound
        ])

      actions =
        Enum.map(events, fn event ->
          mesh = meshes[{event.against, event.at}]
          Map.put(event, :mesh, mesh && mesh.revision)
        end)

      record =
        path
        |> Map.take([
          :source_revision,
          :geometry_revision,
          :joint,
          :index,
          :models,
          :status,
          :reason,
          :minimum,
          :expected,
          :tolerance,
          :volume_tolerance,
          :compliant_travel,
          :unobstructed_travel
        ])
        |> Map.merge(%{
          kind: Map.get(path, :kind, :travel),
          unit: unit,
          range: [a, b],
          analysis: Map.put(info, :unresolved_intervals, spans),
          obstacles: targets,
          motion: Map.take(path.motion, [:direction, :axis, :origin, :angle]),
          slider: slider && slider.id,
          events: actions
        })

      {:ok, {record, Map.values(meshes)}}
    else
      false -> @mismatch
      error -> error
    end
  end

  defp path_record(_, _, _), do: @invalid

  defp target({name, %{revision: rev, geometry_revision: geometry}}) when is_binary(name),
    do: {:ok, %{name: name, revision: rev, geometry_revision: geometry}}

  defp target(_), do: @mismatch

  defp interval(%{against: name, from: a, to: b}, path)
       when is_number(a) and is_number(b) and a >= 0 and a <= b and b <= path.requested_travel and
              is_map_key(path.obstacles, name),
       do: {:ok, %{against: name, from: a, to: b}}

  defp interval(_, _), do: @invalid

  defp events(path, slider, a, b) do
    @events
    |> Enum.reject(
      &(is_nil(path[&1]) or (&1 == :maximum_interference and is_nil(path.first_interference)))
    )
    |> Geometry.collect(fn kind ->
      case path[kind] do
        %{at: at, against: name, measured: gap, interference_mm3: volume} = event
        when is_map_key(path.obstacles, name) and is_number(at) and at >= 0 and
               at <= path.requested_travel and is_number(gap) and is_number(volume) ->
          value = if at == path.requested_travel, do: b, else: a + if(b > a, do: at, else: -at)
          jump = slider != nil and slider.min <= value and value <= slider.max

          {:ok,
           %{
             kind: kind,
             against: name,
             at: at,
             value: value,
             measured: gap,
             interference_mm3: volume,
             bracket: event[:bracket],
             jump: jump
           }}

        _ ->
          @invalid
      end
    end)
  end

  defp intersections(path, events) do
    poses = for e <- events, e.jump and e.interference_mm3 > 0, do: {e.against, e.at}

    with {:ok, pairs} <-
           Geometry.collect(Enum.uniq(poses), fn {name, at} = key ->
             with {:ok, hit} <- Inspection.interference(path, at: at, against: name),
                  do: {:ok, {key, hit}}
           end),
         do: {:ok, Map.new(pairs)}
  end

  defp text?(text),
    do: String.valid?(text) and String.trim(text) != "" and not Regex.match?(~r/\p{Cc}/u, text)

  defp safe?(v) when is_number(v), do: abs(v) <= 1.7976931348623157e308
  defp safe?(v) when is_atom(v), do: true
  defp safe?(v) when is_binary(v), do: text?(v)
  defp safe?(v) when is_tuple(v), do: safe?(Tuple.to_list(v))
  defp safe?(v) when is_list(v), do: Enum.all?(v, &safe?/1)

  defp safe?(v) when is_map(v) and not is_struct(v),
    do: Enum.all?(v, fn {k, x} -> safe?(k) and safe?(x) end)

  defp safe?(_), do: false
end
