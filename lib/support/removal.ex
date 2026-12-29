defmodule Smith.Support.Removal do
  @moduledoc false
  alias Smith.{Geometry, Print, Support}

  def check(%Print{} = print, opts) do
    with true <- Geometry.options(opts, [:support, :direction, :volume_tolerance]),
         index when is_integer(index) and index >= 0 <- opts[:support],
         {:ok, setup} <- Print.prepare(print),
         {moving, others} when not is_nil(moving) <- List.pop_at(setup.supports, index) do
      check(
        moving,
        Keyword.put(Keyword.delete(opts, :support), :against, [setup.finished | others])
      )
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_options}
    end
  end

  def check(body, opts) do
    with true <- Geometry.options(opts, [:against, :direction, :volume_tolerance]),
         tolerance when is_number(tolerance) and tolerance >= 0 <-
           Keyword.get(opts, :volume_tolerance, 1.0e-7),
         {:ok, unit} <- Geometry.unit(opts[:direction]),
         {:ok, moving} <- resolve(body),
         [_ | _] = sources <- List.wrap(opts[:against]),
         {:ok, obstacles} <- Geometry.collect(sources, &resolve/1),
         {:ok, {low, _}} <- Geometry.span(moving.shape, unit),
         {:ok, ends} <- Geometry.collect(obstacles, &Geometry.span(&1.shape, unit)),
         distance = max(Enum.max(Enum.map(ends, &elem(&1, 1))) - low, 0) + 1,
         {:ok, solid} <- sweep_source(moving),
         {:ok, swept} <-
           Smith.clearance_envelope(solid, direction: unit, distance: distance)
           |> Smith.evaluate(),
         {:ok, volumes} <- Geometry.collect(obstacles, &intersection(swept.shape, &1)) do
      peak = Enum.max_by(volumes, & &1.interference_mm3)

      {:ok,
       %{
         status: if(peak.interference_mm3 > tolerance, do: :failed, else: :passed),
         coverage: :continuous,
         direction: unit,
         distance: distance,
         source_revision: moving.revision,
         interference_mm3: peak.interference_mm3,
         volume_tolerance: tolerance,
         obstacles: volumes
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_options}
    end
  end

  defp resolve(source) do
    resolved =
      case source do
        %Support{} -> Support.evaluate(source)
        _ -> Geometry.result(source)
      end

    with {:ok, result} <- resolved,
         :ok <- Smith.Inspection.TravelPath.validate(result.shape),
         do: {:ok, result}
  end

  defp sweep_source(%Smith.Result{} = result), do: {:ok, result}
  defp sweep_source(result), do: Geometry.snapshot(result.shape)

  defp intersection(shape, obstacle) do
    with {:ok, common} <- OCEx.common(shape, obstacle.shape),
         {:ok, volume} <- OCEx.volume(common) do
      {:ok, %{revision: obstacle.revision, interference_mm3: volume}}
    end
  end
end
