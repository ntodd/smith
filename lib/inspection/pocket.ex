defmodule Smith.Inspection.Pocket do
  @moduledoc false
  alias Smith.Features.Pocket
  alias Smith.Geometry
  alias Smith.Inspection.Travel

  @analysis ~w(minimum tolerance resolution method max_evaluations volume_tolerance)a

  def inspect_source(stock, reference, opts) do
    with true <- Keyword.keyword?(opts),
         {analysis, options} = Keyword.split(opts, @analysis),
         true <- Geometry.options(analysis, @analysis),
         {:ok, source} <- Geometry.result(stock),
         {:ok, cut} <- Pocket.analyze(source.shape, reference, options, &shape/1, :inspect),
         {:ok, result} <- Geometry.snapshot(cut.shape),
         {:ok, removed} <- Geometry.snapshot(cut.removed),
         {:ok, envelope} <- Geometry.snapshot(cut.envelope),
         {:ok, checks} <- check_paths(cut, result, analysis) do
      violations =
        if Enum.any?(checks, fn {_, t} -> t.first_violation != nil end),
          do: [:insufficient_clearance | cut.violations],
          else: cut.violations

      status =
        cond do
          violations != [] -> :failed
          Enum.any?(checks, fn {_, t} -> t.status == :error end) -> :error
          true -> :passed
        end

      minimum =
        checks |> Enum.map(fn {_, travel} -> travel.minimum_clearance.measured end) |> Enum.min()

      {:ok,
       %{
         source_revision: source.revision,
         result: result,
         envelope: envelope,
         removed: removed,
         removed_revision: removed.revision,
         direction: cut.direction,
         distance: cut.distance,
         removed_volume_mm3: cut.removed_volume_mm3,
         minimum_floor: cut.minimum_floor,
         minimum_wall: cut.minimum_wall,
         protected: cut.protected,
         status: status,
         violations: violations,
         travel: Map.new(checks),
         minimum_clearance: minimum
       }}
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  defp shape(model) do
    with {:ok, result} <- Smith.evaluate(model), do: {:ok, result.shape}
  end

  defp check_paths(cut, result, opts) do
    opts = Keyword.merge([tolerance: 1.0e-6, resolution: 0.1], opts)
    path = [direction: cut.direction, distance: cut.distance, against: %{stock: result}] ++ opts

    Geometry.collect(cut.parts, fn part ->
      with {:ok, travel} <- Travel.inspect_source(part.shape, path),
           do: {:ok, {part.name, travel}}
    end)
  end
end
