defmodule Smith.Inspection.Printability do
  @moduledoc false
  alias Smith.{Geometry, Inspection, Print, PrintProfile, PrintPlacement}

  @axes [
    top: {0, 0, 1},
    bottom: {0, 0, -1},
    front: {0, -1, 0},
    back: {0, 1, 0},
    left: {-1, 0, 0},
    right: {1, 0, 0}
  ]
  @layers [:bridges, :overhangs, :unsupported_islands]
  @defaults [:wall_thickness, :feature_width, :floor_thickness | @layers]
  @options [
    :checks,
    :profile,
    :features,
    :build_direction,
    :print_rotation,
    :print_offset,
    :on_bed,
    :resolution,
    :max_samples,
    :directions
  ]

  def run(source, opts) do
    with {:ok, input} <- input(source, opts), do: analyze(input, opts, false)
  end

  def orientations(source, opts) do
    with true <-
           Geometry.options(opts, [:candidates | @options -- [:print_rotation, :build_direction]]),
         {names, common} = Keyword.pop(opts, :candidates, Keyword.keys(@axes)),
         {:ok, axes} <- candidates(names),
         {:ok, input} <- input(source, common),
         {:ok, entries} <-
           Geometry.collect(axes, fn {name, up} ->
             with {:ok, r} <- analyze(input, Keyword.put(common, :build_direction, up), true) do
               a = r.layer_analysis
               spans = for f <- a.findings, f.classification == :bridge, do: f.span_mm
               support_area = a.support_required_area_mm2

               {:ok,
                %{
                  orientation: name,
                  build_direction: up,
                  status: r.status,
                  report: r,
                  coverage: a.coverage,
                  height_mm: a.height_mm,
                  bed_contact_area_mm2: a.bed_contact_area_mm2,
                  unsupported_area_mm2: a.unsupported_area_mm2,
                  support_area_mm2: support_area,
                  maximum_bridge_mm:
                    if(a.coverage == :complete, do: Enum.max(spans, fn -> 0.0 end))
                }}
             end
           end) do
      {:ok,
       %{
         source_revision: input.printable.revision,
         profile_revision: input.profile.revision,
         candidates: Enum.sort_by(entries, &rank/1)
       }}
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  defp candidates(names) when length(names) in 1..24 do
    with {:ok, axes} <-
           Geometry.collect(names, fn name ->
             dir = if is_atom(name), do: Keyword.get(@axes, name), else: name
             with {:ok, axis} <- Geometry.unit(dir), do: {:ok, axis}
           end) do
      if Enum.uniq(axes) == axes,
        do: {:ok, Enum.zip(names, axes)},
        else: {:error, :invalid_options}
    end
  end

  defp candidates(_), do: {:error, :invalid_options}

  defp rank(%{coverage: :inconclusive}), do: {true, true, true, nil, nil, nil, nil}

  defp rank(c) do
    {c.coverage != :complete, c.status == :error, c.status == :failed, c.support_area_mm2,
     c.unsupported_area_mm2, -c.bed_contact_area_mm2, c.height_mm}
  end

  defp input(source, opts) do
    with true <- Geometry.options(opts, @options),
         resolution = Keyword.get(opts, :resolution, 0.5),
         true <- is_number(resolution) and resolution > 0,
         true <- Keyword.get(opts, :max_samples, 100_000) in 1..1_000_000,
         checks = Keyword.get(opts, :checks, @defaults),
         true <- checks?(checks),
         {:ok, profile, printable, finished} <- prepare(source, opts) do
      {:ok, %{checks: checks, profile: profile, printable: printable, finished: finished}}
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  defp prepare(%Print{} = print, opts) do
    if Keyword.get(opts, :profile, print.profile) == print.profile do
      with {:ok, setup} <- Print.prepare(print),
           do: {:ok, setup.profile, setup.result, setup.finished}
    else
      {:error, :profile_mismatch}
    end
  end

  defp prepare(source, opts) do
    with profile <- Keyword.get_lazy(opts, :profile, fn -> PrintProfile.preset(:pla) end),
         :ok <- PrintProfile.validate(profile),
         {:ok, result} <- Geometry.result(source),
         {:ok, [_ | _]} <- OCEx.solids(result.shape) do
      {:ok, profile, result, result}
    else
      {:ok, []} -> {:error, :wrong_shape_type}
      error -> error
    end
  end

  defp checks?(checks) when length(checks) > 0 do
    checks == Enum.uniq(checks) and
      Enum.all?(checks, fn
        {kind, opts} when kind in [:wall_thickness, :feature_width, :thickness] ->
          Keyword.keyword?(opts)

        name ->
          name in @defaults
      end)
  end

  defp checks?(_), do: false

  defp analyze(input, opts, compare?) do
    layers? = compare? or Enum.any?(input.checks, &(&1 in @layers))

    with {:ok, placement, layers} <- coverage(input, opts, layers?),
         up = PrintPlacement.up(placement),
         specs =
           for(
             check <- input.checks,
             check not in @layers,
             do: spec(check, input.profile, up, opts)
           ),
         {:ok, base} <-
           Inspection.run(%{model: input.finished},
             profile: input.profile,
             features: %{model: Keyword.get(opts, :features, %{})},
             checks: specs
           ),
         {:ok, report} <- printable_report(base, input) do
      {checks, []} =
        Enum.map_reduce(input.checks, base.checks, fn
          name, remaining when name in @layers ->
            {layer_check(name, layers, input), remaining}

          name, [check | remaining] ->
            kind = if name == :floor_thickness, do: :floor_thickness, else: check.kind

            {Map.merge(check, %{
               kind: kind,
               inspected_revision: input.finished.revision,
               placement: placement,
               source_revision: input.printable.revision,
               profile_revision: input.profile.revision
             }), remaining}
        end)

      checks =
        if compare? and layers.coverage != :complete and
             not Enum.any?(input.checks, &(&1 in @layers)) do
          checks ++
            [
              %{
                kind: :layer_coverage,
                status: :error,
                models: ["model"],
                source_revision: layers.source_revision,
                placement: placement,
                profile_revision: input.profile.revision,
                sampling: layers.sampling,
                coverage: layers.coverage,
                errors: Enum.map(layers.errors, &%{reason: &1})
              }
            ]
        else
          checks
        end

      indexed = Enum.with_index(checks, 1) |> Enum.map(fn {c, i} -> Map.put(c, :index, i) end)

      {:ok,
       %{
         report
         | placement: placement,
           layer_analysis: layers,
           checks: indexed,
           status: status(indexed)
       }}
    end
  end

  defp printable_report(base, %{finished: result, printable: result}), do: {:ok, base}

  defp printable_report(_, input),
    do: Inspection.run(%{model: input.printable}, profile: input.profile)

  defp coverage(input, opts, true) do
    settings = Keyword.drop(opts, [:features, :checks]) |> Keyword.put(:profile, input.profile)
    with {:ok, a} <- Inspection.bridges(input.printable, settings), do: {:ok, a.placement, a}
  end

  defp coverage(input, opts, false) do
    if Keyword.has_key?(opts, :directions) do
      {:error, :invalid_options}
    else
      with {:ok, _, placement} <-
             PrintPlacement.resolve(
               input.printable.shape,
               PrintPlacement.inspection_options(opts)
             ),
           do: {:ok, placement, nil}
    end
  end

  defp spec(:floor_thickness, p, up, opts) do
    {:thickness, :model,
     [
       minimum: p.minimum_floor,
       direction: up,
       resolution: Keyword.get(opts, :resolution, 0.5),
       max_samples: min(100_000, Keyword.get(opts, :max_samples, 100_000))
     ]}
  end

  defp spec({:feature_width, settings}, _, up, _),
    do: {:feature_width, :model, Keyword.put_new(settings, :normal, up)}

  defp spec({kind, settings}, _, _, _), do: {kind, :model, settings}
  defp spec(name, p, up, opts), do: spec({name, []}, p, up, opts)

  defp status(items) do
    cond do
      Enum.any?(items, &(&1.status == :error)) -> :error
      Enum.any?(items, &(&1.status == :failed)) -> :failed
      true -> :passed
    end
  end

  defp layer_check(kind, a, input) do
    findings =
      Enum.filter(a.findings, fn finding ->
        primary =
          case finding.classification do
            :unsupported_island -> :unsupported_islands
            :bridge -> :bridges
            _ -> :overhangs
          end

        kind == primary or (primary not in input.checks and fallback(finding, kind, input.checks))
      end)

    {measured, expected, unit} =
      case kind do
        :bridges -> {max_value(findings, :span_mm), input.profile.maximum_bridge, :mm}
        :overhangs -> {max_value(findings, :angle), input.profile.maximum_overhang, :degrees}
        :unsupported_islands -> {length(findings), 0, :count}
      end

    %{
      kind: kind,
      models: ["model"],
      status: if(a.coverage == :complete, do: status(findings), else: :error),
      source_revision: a.source_revision,
      profile_revision: a.profile_revision,
      placement: a.placement,
      coverage: a.coverage,
      sampling: a.sampling,
      errors: Enum.map(a.errors, &%{reason: &1}),
      findings: Enum.map(findings, &Map.drop(&1, [:lanes, :triangle])),
      measured: if(a.coverage == :complete, do: measured),
      expected: expected,
      unit: unit
    }
  end

  defp fallback(f, :overhangs, _), do: f.status != :passed

  defp fallback(f, :bridges, checks),
    do:
      :overhangs not in checks and
        f.classification in [:partial_bridge, :cantilever, :inconclusive]

  defp fallback(_, _, _), do: false

  defp max_value(findings, key) do
    for f <- findings, is_number(f[key]), reduce: nil do
      nil -> f[key]
      acc -> max(acc, f[key])
    end
  end
end
