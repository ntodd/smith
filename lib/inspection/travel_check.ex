defmodule Smith.Inspection.TravelCheck do
  @moduledoc false
  alias Smith.{Geometry, Options}
  alias Smith.Inspection.Travel

  def check(kind, moving, against, opts, sources) do
    names = if kind == :first_contact, do: [against], else: against

    with :ok <- given(opts),
         {:ok, source} <- Geometry.fetch(sources, moving),
         {:ok, targets} <- targets(names, sources, Keyword.has_key?(opts, :joint)),
         {:ok, settings} <- settings(kind, opts),
         {:ok, travel} <- Travel.inspect_source(source, [against: targets] ++ settings),
         {:ok, diagnostic} <- diagnostic(kind, travel) do
      models =
        if Map.has_key?(travel, :joint),
          do: [to_string(moving)],
          else: [to_string(moving) | Enum.sort(Map.keys(travel.obstacles))]

      check =
        travel
        |> Map.delete(:sources)
        |> Map.merge(%{kind: kind, models: models, travel_unit: travel.unit})

      {:ok, outcome(kind, check, opts), diagnostic}
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  end

  # The check tuple names the obstacles, so they are not an option here.
  defp given(opts) do
    cond do
      not Keyword.keyword?(opts) -> Options.malformed()
      Keyword.has_key?(opts, :against) -> Options.unknown(:against)
      true -> :ok
    end
  end

  defp targets(names, _, true) when length(names) > 0, do: {:ok, names}

  defp targets(names, sources, false) when length(names) > 0 do
    with {:ok, pairs} <-
           Geometry.collect(names, fn name ->
             with {:ok, source} <- Geometry.fetch(sources, name),
                  do: {:ok, {to_string(name), source}}
           end),
         map = Map.new(pairs) do
      if length(pairs) == map_size(map), do: {:ok, map}, else: {:error, :duplicate_name}
    end
  end

  defp targets(_, _, _), do: Options.malformed()

  defp settings(:travel, opts), do: {:ok, opts}

  defp settings(:first_contact, opts) do
    rules = [expected: &Options.nonnegative?/1, tolerance: &Options.nonnegative?/1]

    # Travel checks the others. Contact has no required gap, so no `:minimum`.
    with :ok <-
           opts
           |> Keyword.take([:expected, :tolerance, :minimum])
           |> Options.check(rules, [:expected, :tolerance]) do
      tolerance = opts[:tolerance]
      settings = opts |> Keyword.delete(:expected) |> Keyword.put(:tolerance, 0)

      # An exact position leaves no interval to resolve, so ask for one.
      {:ok,
       if(tolerance > 0,
         do: Keyword.put_new(settings, :resolution, tolerance / 2),
         else: settings
       )}
    end
  end

  defp diagnostic(:travel, %{first_interference: event} = travel) when event != nil,
    do: Smith.Inspection.interference(travel, at: :first_interference)

  defp diagnostic(_, _), do: {:ok, nil}

  defp outcome(:travel, t, _) do
    Map.merge(t, %{measured: t.minimum_clearance.measured, expected: t.minimum, unit: :mm})
  end

  defp outcome(:first_contact, t, opts) do
    event = t.first_contact
    expected = opts[:expected]
    tolerance = opts[:tolerance]
    {status, reason} = contact(t, event, expected - tolerance, expected + tolerance)

    Map.merge(t, %{
      status: status,
      reason: reason,
      expected: expected,
      tolerance: tolerance,
      measured: event && event.at
    })
  end

  defp contact(%{reason: :evaluation_limit}, _, _, _), do: {:error, :evaluation_limit}
  defp contact(%{status: :error}, nil, _, _), do: {:error, :inconclusive_contact}
  defp contact(_, nil, _, _), do: {:failed, :no_contact}

  defp contact(t, event, low, high) do
    earliest = t.analysis.possible_contact_from || elem(event.bracket, 0)

    cond do
      event.at == 0 and event.interference_mm3 > 0 -> {:failed, :initial_interference}
      event.at < low or earliest > high -> {:failed, :unexpected_contact}
      earliest >= low and event.at <= high -> {:passed, nil}
      true -> {:error, :inconclusive_contact}
    end
  end
end
