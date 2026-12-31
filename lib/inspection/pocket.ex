defmodule Smith.Inspection.Pocket do
  @moduledoc false
  alias Smith.Features.Pocket
  alias Smith.{Geometry, Options}
  alias Smith.Inspection.Travel

  @analysis ~w(minimum tolerance resolution method max_evaluations volume_tolerance)a

  def inspect_source(stock, reference, opts) do
    with :ok <- if(Keyword.keyword?(opts), do: :ok, else: Options.malformed()),
         {analysis, options} = Keyword.split(opts, @analysis),
         :ok <- Options.check(analysis, Travel.rules()),
         {:ok, source} <- Geometry.result(stock),
         stock = {source.shape, :unknown},
         {:ok, cut} <- Pocket.analyze(stock, reference, options, &shape/1, :inspect),
         {remaining, _} = cut.shape,
         {:ok, result} <- Geometry.snapshot(remaining),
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
    end
  end

  defp shape(model) do
    with {:ok, result} <- Smith.evaluate(model), do: {:ok, result.shape}
  end

  defp check_paths(cut, result, opts) do
    opts = Keyword.put_new(opts, :resolution, 0.1)
    path = [direction: cut.direction, distance: cut.distance, against: %{stock: result}] ++ opts

    Geometry.collect(cut.parts, fn part ->
      with {:ok, travel} <- Travel.inspect_source(part.shape, path),
           do: {:ok, {part.name, travel}}
    end)
  end
end
