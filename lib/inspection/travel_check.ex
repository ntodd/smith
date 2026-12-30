defmodule Smith.Inspection.TravelCheck do
  @moduledoc false
  alias Smith.{Geometry, Options}
  alias Smith.Inspection.Travel

  def check(kind, moving, against, opts, sources) do
    names = if kind == :travel and is_list(against), do: against, else: [against]

    with :ok <- given(opts),
         {:ok, source} <- Geometry.fetch(sources, moving),
         {:ok, targets} <- targets(names, sources, Keyword.has_key?(opts, :joint)),
         {:ok, settings, step} <- settings(kind, opts),
         {:ok, travel} <- Travel.inspect_source(source, [against: targets] ++ settings, step),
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

  defp settings(:travel, opts), do: {:ok, opts, nil}

  defp settings(:first_contact, opts) do
    rules = [expected: &Options.nonnegative?/1, tolerance: &Options.nonnegative?/1]

    # Travel checks the others. Contact has no required gap, so no `:minimum`.
    with :ok <-
           opts
           |> Keyword.take([:expected, :tolerance, :minimum])
           |> Options.check(rules, [:expected, :tolerance]) do
      # Here the tolerance is a position on the path, so half of it is a step along the
      # path. An exact position leaves no interval to resolve, so ask for a resolution.
      step = if opts[:tolerance] > 0, do: opts[:tolerance] / 2
      {:ok, opts |> Keyword.delete(:expected) |> Keyword.put(:tolerance, 0), step}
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

    reason =
      if reason == :inconclusive_contact and t.analysis.exhausted,
        do: :evaluation_limit,
        else: reason

    Map.merge(t, %{
      status: status,
      reason: reason,
      expected: expected,
      tolerance: tolerance,
      measured: event && event.at
    })
  end

  # Everything before the first possible contact is proven clear.
  defp contact(%{analysis: %{possible_contact_from: from}}, nil, _, high)
       when is_number(from) and from > high,
       do: {:failed, :no_contact}

  # A lower bound without a possible contact proves the whole path clear, even when the
  # budget ran out before the closest pose was found.
  defp contact(
         %{analysis: %{possible_contact_from: nil, clearance_lower_bound: lower}},
         nil,
         _,
         _
       )
       when is_number(lower),
       do: {:failed, :no_contact}

  defp contact(%{status: :error}, nil, _, _), do: {:error, :inconclusive_contact}
  defp contact(_, nil, _, _), do: {:failed, :no_contact}

  # An observed contact settles what it can, even when the budget ran out later.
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
