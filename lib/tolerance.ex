defmodule Smith.Tolerance do
  @moduledoc """
  Checks a fit or dimension across the variation its parts are allowed.

  `analyze/3` evaluates a function of named dimensions at combinations of their
  limits, reports the lowest and highest result, and compares them with your
  requirements. The function can be arithmetic or can build and measure a model:

      iex> {:ok, report} =
      ...>   Smith.Tolerance.analyze(
      ...>     [rail: {12, 0.1}, slot: {12.6, 0.15}],
      ...>     fn d -> %{gap: (d.slot - d.rail) / 2} end,
      ...>     assume: :worst_at_limits,
      ...>     requirements: [gap: [minimum: 0.15]]
      ...>   )
      iex> [gap] = report.responses
      iex> {report.status, Float.round(gap.nominal, 3), Float.round(gap.low.value, 3), Float.round(gap.margin, 3)}
      {:passed, 0.3, 0.175, 0.025}

  ## Inputs

  Each input is `name: {nominal, tolerance}`. The tolerance is a magnitude for
  ± variation, or `{minus, plus}` for two different magnitudes. Use 0 for an
  exact dimension. Inputs vary independently. If one cause moves several
  dimensions, such as a printer that makes every wall 0.05 mm fat, make the cause
  the input and use it in each dimension. Two inputs would count it twice.

  Take tolerances from measurements or from a drawing. An unmeasured value from
  `Smith.PrintProfile` is `nil` and returns `:unmeasured_variation`.

  ## The assumption you must state

  A finite number of evaluations cannot prove what happens between them, so
  `:assume` is required:

    * `:worst_at_limits`: you state that the extremes occur when every input sits
      at one of its limits. Then all combinations of limits are a worst-case
      analysis (`coverage: :worst_case`). This holds for sums and differences of
      dimensions and for any response that only rises or only falls with each
      input. The nominal and each input alone at its limits are evaluated as
      well. If one of those is worse than every combination of limits, the
      assumption is wrong and the report is an `:error`. No such contradiction
      is not a proof.
    * `:nothing`: evaluates a grid of `:levels` values per input and reports
      `coverage: :sampled`. A pass covers those designs only.

  ## Reading a report

  Always read `status`: `analyze/3` returns `{:ok, report}` for a failed fit too.

    * `:passed`: every evaluated design meets every requirement, within `coverage`.
    * `:failed`: at least one design inside the tolerances violates a requirement.
    * `:error`: a design could not be built or measured, or the assumption was
      contradicted. `errors` lists each `response`, `reason` and the `inputs`
      that caused it. A response with a known violation keeps its own `:failed`
      status.

  Each entry in `responses` has the `nominal` value and the `low` and `high`
  extremes with the inputs that produced them. `margin` is the distance to the
  nearest `limit`, negative for a violation. `sensitivities` compares the worst
  design with the one that has a single input moved to its other limit, largest
  `effect` first. That is the input's whole band: making a ± dimension exact
  recovers about half of it. `rate` is the change per unit of the input. For a
  violation, `estimated_shift` is the change to that one nominal that would remove
  it if the response were linear. It is an estimate: apply it and analyze again.
  It is `nil` when the results spread wider than a `minimum:` and `maximum:`
  allow, because only less variation can fix that.

  Overlapping bodies have no distance between them. An overlap fails any
  requirement on a clearance, including a `maximum:` alone, with
  `limit: :overlap`. It has no margin, rate or estimate.

  See [tolerances and print variation](tolerances.html) for complete examples.
  """
  alias Smith.{Geometry, Measure, Options}

  defstruct [:status, :reason, :coverage, :evaluations, :inputs, :responses, :errors]

  @type tolerance :: number() | {minus :: number(), plus :: number()}
  @type inputs :: [{atom(), {nominal :: number(), tolerance()}}]
  @type point :: %{value: number(), interference_mm3: number(), inputs: %{atom() => float()}}
  @type sensitivity :: %{
          input: atom(),
          effect: number() | nil,
          rate: number() | nil,
          estimated_shift: number() | nil
        }
  @type response :: %{
          name: atom(),
          status: :passed | :failed | :error | :unchecked,
          reason: atom() | nil,
          unit: atom() | nil,
          nominal: number() | nil,
          low: point() | nil,
          high: point() | nil,
          minimum: number() | nil,
          maximum: number() | nil,
          tolerance: number() | nil,
          limit: :minimum | :maximum | :overlap | nil,
          margin: number() | nil,
          worst: point() | nil,
          sensitivities: [sensitivity()]
        }
  @type t :: %__MODULE__{
          status: :passed | :failed | :error,
          reason: nil | :evaluation_failed | :assumption_contradicted,
          coverage: :worst_case | :sampled,
          evaluations: pos_integer(),
          inputs: %{atom() => %{nominal: float(), low: float(), high: float()}},
          responses: [response()],
          errors: [%{response: atom() | nil, reason: term(), inputs: %{atom() => float()}}]
        }

  @limits [
    minimum: &Options.number?/1,
    maximum: &Options.number?/1,
    tolerance: &Options.nonnegative?/1,
    volume_tolerance: &Options.nonnegative?/1
  ]

  @doc """
  Evaluates `fun` across the variation of `inputs` and checks its responses.

  `fun` receives a map of input values and returns a map of named responses. A
  response is a number, a `Smith.Measure`, or a `Smith.Inspection.clearance/2`
  measurement, bare or in an `{:ok, value}` tuple. `{:error, reason}`, for one
  response or for the whole result, is kept as an error at those inputs.
  Exceptions are not caught.

  Options:

    * `:assume` (required): `:worst_at_limits` or `:nothing`; see above.
    * `:requirements` (required): `[name: [minimum: 0.15, maximum: 0.5]]`, with at
      least one limit each. `:tolerance` (default 1.0e-6) absorbs floating-point
      error in the response's unit and `:volume_tolerance` (default 1.0e-7 mm³)
      does so for overlap. Neither is a manufacturing allowance.
    * `:levels`: samples per input for `assume: :nothing`, at least 2 (default 3).
      The nominal is always included.
    * `:max_evaluations`: default 1024. Combinations double with every input, so
      nine varying inputs need 531 evaluations. Exceeding it returns
      `:evaluation_limit` before anything runs.

  Returns `:missing_assumption`, `:unmeasured_variation` or `:evaluation_limit`
  for a question it cannot ask, or a `Smith.Error` naming a bad option. Its
  `:part` is the requirement's name when that is where the option is.
  """
  @spec analyze(
          inputs(),
          (%{atom() => float()} -> map() | {:ok, map()} | {:error, term()}),
          keyword()
        ) ::
          {:ok, t()} | {:error, atom() | Smith.Error.t()}
  def analyze(inputs, fun, opts),
    do: inputs |> evaluate(fun, opts) |> Options.label(:tolerance)

  defp evaluate(inputs, fun, opts) do
    rules = [
      :assume,
      :requirements,
      levels: &(is_integer(&1) and &1 >= 2),
      max_evaluations: &(is_integer(&1) and &1 > 0)
    ]

    with :ok <- if(is_function(fun, 1), do: :ok, else: Options.malformed()),
         :ok <- Options.check(opts, rules, [:requirements]),
         {:ok, inputs} <- inputs(inputs),
         {:ok, requirements} <- requirements(opts[:requirements]),
         {:ok, coverage, levels} <- assumption(opts),
         budget = Keyword.get(opts, :max_evaluations, 1024),
         {:ok, points} <- points(coverage, inputs, levels, budget) do
      nominal = nominal(inputs)
      samples = Enum.map(points, &{&1, normalize(fun.(&1))})
      {:ok, report(samples, nominal, inputs, requirements, coverage)}
    end
  end

  defp inputs([_ | _] = inputs) do
    if Keyword.keyword?(inputs) and
         length(inputs) == length(Enum.uniq_by(inputs, &elem(&1, 0))),
       do: Geometry.collect(inputs, &input/1),
       else: {:error, :invalid_options}
  end

  defp inputs(_), do: {:error, :invalid_options}

  defp input({_, {_, nil}}), do: {:error, :unmeasured_variation}
  defp input({name, {n, {minus, plus}}}), do: band(name, n, minus, plus)
  defp input({name, {n, amount}}), do: band(name, n, amount, amount)
  defp input(_), do: {:error, :invalid_options}

  defp band(name, n, minus, plus)
       when is_number(n) and is_number(minus) and is_number(plus) and minus >= 0 and plus >= 0,
       do: {:ok, {name, %{nominal: n / 1, low: n - minus / 1, high: n + plus / 1}}}

  defp band(_, _, minus, plus) when nil in [minus, plus], do: {:error, :unmeasured_variation}
  defp band(_, _, _, _), do: {:error, :invalid_options}

  defp requirements([_ | _] = requirements) do
    if Keyword.keyword?(requirements) and
         Geometry.options(requirements, Keyword.keys(requirements)),
       do: Geometry.collect(requirements, &requirement/1),
       else: Options.invalid(:requirements)
  end

  defp requirements(_), do: Options.invalid(:requirements)

  defp requirement({name, opts}) do
    with :ok <- Options.check(opts, @limits),
         limits = Map.merge(%{tolerance: 1.0e-6, volume_tolerance: 1.0e-7}, Map.new(opts)),
         :ok <- bounded(limits[:minimum], limits[:maximum]) do
      {:ok, {name, limits}}
    else
      {:error, error} -> {:error, %{error | operation: :tolerance, part: name}}
    end
  end

  defp bounded(nil, nil), do: Options.missing(:minimum)
  defp bounded(low, high) when nil in [low, high] or low <= high, do: :ok
  defp bounded(_, _), do: Options.conflict(:maximum)

  defp assumption(opts) do
    case {Keyword.fetch(opts, :assume), Keyword.fetch(opts, :levels)} do
      {:error, _} -> {:error, :missing_assumption}
      {{:ok, :worst_at_limits}, :error} -> {:ok, :worst_case, nil}
      {{:ok, :nothing}, :error} -> {:ok, :sampled, 3}
      {{:ok, :nothing}, {:ok, n}} -> {:ok, :sampled, n}
      {{:ok, :worst_at_limits}, {:ok, _}} -> Options.conflict(:levels)
      _ -> Options.invalid(:assume)
    end
  end

  defp nominal(inputs), do: Map.new(inputs, fn {name, i} -> {name, i.nominal} end)

  # The nominal and each input alone cannot establish a worst case, but they can
  # expose a response whose extreme is not at a limit.
  defp points(:worst_case, inputs, _, budget) do
    axes = for {name, i} <- inputs, do: {name, Enum.uniq([i.low, i.high])}

    with {:ok, corners} <- product(axes, budget) do
      nominal = nominal(inputs)
      single = for {name, values} <- axes, value <- values, do: %{nominal | name => value}
      points = Enum.uniq([nominal | corners] ++ single)
      if length(points) <= budget, do: {:ok, points}, else: {:error, :evaluation_limit}
    end
  end

  # Refuse a fine grid before building it.
  defp points(:sampled, inputs, levels, budget) do
    if levels <= budget do
      product(for({name, i} <- inputs, do: {name, steps(i, levels)}), budget)
    else
      {:error, :evaluation_limit}
    end
  end

  # Rounding must not turn the middle of the grid into a second nominal.
  defp steps(%{nominal: nominal, low: low, high: high}, levels) do
    band = high - low
    inner = for k <- 1..(levels - 2)//1, do: low + band * k / (levels - 1)
    Enum.uniq([nominal, low, high | Enum.reject(inner, &(abs(&1 - nominal) <= band * 1.0e-9))])
  end

  # Count first: a long input list must not be enumerated just to be refused.
  defp product(axes, budget) do
    count = Enum.reduce(axes, 1, fn {_, values}, n -> n * length(values) end)

    if count <= budget do
      {:ok,
       Enum.reduce(axes, [%{}], fn {name, values}, points ->
         for point <- points, value <- values, do: Map.put(point, name, value)
       end)}
    else
      {:error, :evaluation_limit}
    end
  end

  defp normalize({:ok, responses}), do: normalize(responses)
  defp normalize({:error, reason}), do: {:error, reason}

  defp normalize(responses) when is_map(responses) and not is_struct(responses) do
    if Enum.all?(responses, fn {name, _} -> is_atom(name) end),
      do: Map.new(responses, fn {name, value} -> {name, value(value)} end),
      else: {:error, :invalid_response}
  end

  defp normalize(_), do: {:error, :invalid_response}

  defp value({:ok, value}), do: value(value)
  defp value({:error, reason}), do: {:error, reason}
  # Only a clearance has an overlap to measure.
  defp value(n) when is_number(n), do: {n, nil, nil}
  defp value(%Measure{value: n, unit: unit}) when is_number(n), do: {n, nil, unit}

  defp value(%{kind: :clearance, measured: n, interference_mm3: volume})
       when is_number(n) and is_number(volume),
       do: {n, volume, :mm}

  defp value(_), do: {:error, :invalid_response}

  defp report(samples, nominal, inputs, requirements, coverage) do
    failed = for {point, {:error, reason}} <- samples, do: error(nil, reason, point)
    built = for {point, %{} = responses} <- samples, do: {point, responses}
    required = Keyword.keys(requirements)
    names = built |> Enum.flat_map(fn {_, r} -> Map.keys(r) end) |> Enum.uniq() |> Enum.sort()

    {responses, errors} =
      (required ++ (names -- required))
      |> Enum.map(fn name ->
        {found, errors} = collect(name, built)
        complete? = errors == [] and failed == []
        limits = requirements[name] || %{}
        {response(name, found, complete?, limits, nominal, inputs, coverage), errors}
      end)
      |> Enum.unzip()

    errors = failed ++ Enum.concat(errors)

    {status, reason} =
      cond do
        errors != [] ->
          {:error, :evaluation_failed}

        Enum.any?(responses, &(&1.reason == :assumption_contradicted)) ->
          {:error, :assumption_contradicted}

        Enum.any?(responses, &(&1.status == :failed)) ->
          {:failed, nil}

        true ->
          {:passed, nil}
      end

    %__MODULE__{
      status: status,
      reason: reason,
      coverage: coverage,
      evaluations: length(samples),
      inputs: Map.new(inputs),
      responses: responses,
      errors: errors
    }
  end

  defp error(name, reason, point), do: %{response: name, reason: reason, inputs: point}

  # A response that disappears or changes unit is not comparable across designs.
  defp collect(name, built) do
    unit =
      Enum.find_value(built, :none, fn {_, responses} ->
        case responses[name] do
          {n, _, u} when is_number(n) -> {:unit, u}
          _ -> nil
        end
      end)

    {found, errors} =
      Enum.reduce(built, {[], []}, fn {point, responses}, {found, errors} ->
        case Map.get(responses, name, {:error, :missing_response}) do
          {n, volume, u} when unit == {:unit, u} ->
            {[%{value: n, interference_mm3: volume || 0.0, inputs: point} | found], errors}

          {_, _, _} ->
            {found, [error(name, :unit_mismatch, point) | errors]}

          {:error, reason} ->
            {found, [error(name, reason, point) | errors]}
        end
      end)

    clearance? =
      Enum.any?(built, fn {_, r} -> match?({_, volume, _} when volume != nil, r[name]) end)

    unit = with {:unit, u} <- unit, do: u, else: (_ -> nil)

    {%{unit: unit, found: Enum.reverse(found), clearance?: clearance?}, Enum.reverse(errors)}
  end

  defp response(name, measured, complete?, limits, nominal, inputs, coverage) do
    %{unit: unit, found: found, clearance?: clearance?} = measured
    # Overlap measures 0 mm, so the larger volume is the worse of two overlaps.
    low = Enum.min_by(found, &{&1.value, -&1.interference_mm3}, fn -> nil end)
    high = Enum.max_by(found, &{&1.value, -&1.interference_mm3}, fn -> nil end)
    at_nominal = Enum.find(found, &(&1.inputs == nominal))

    {limit, worst, margin} =
      if found == [], do: {nil, nil, nil}, else: binding(low, high, found, limits)

    # Parts must not overlap, so a clearance has a lower limit even without `minimum:`.
    sides = [low: clearance? or limits[:minimum] != nil, high: limits[:maximum] != nil]

    wrong =
      if limits != %{} and coverage == :worst_case and complete? and
           contradicted?(found, inputs, limits.tolerance, sides),
         do: :assumption_contradicted

    {status, reason} =
      cond do
        limits == %{} -> {:unchecked, nil}
        limit == :overlap or (margin && margin < -limits.tolerance) -> {:failed, wrong}
        not complete? or found == [] -> {:error, :evaluation_failed}
        wrong -> {:error, wrong}
        true -> {:passed, nil}
      end

    %{
      name: name,
      status: status,
      reason: reason,
      unit: unit,
      nominal: at_nominal && at_nominal.value,
      low: low,
      high: high,
      minimum: limits[:minimum],
      maximum: limits[:maximum],
      tolerance: limits[:tolerance],
      limit: limit,
      margin: margin,
      worst: worst,
      sensitivities:
        if(worst,
          do:
            sensitivities(
              worst,
              found,
              inputs,
              limits,
              (status == :failed and fits?(low, high, limits)) && margin
            ),
          else: []
        )
    }
  end

  defp binding(_, _, _, limits) when limits == %{}, do: {nil, nil, nil}

  defp binding(low, high, found, limits) do
    overlap = Enum.max_by(found, & &1.interference_mm3)

    if overlap.interference_mm3 > limits.volume_tolerance do
      {:overlap, overlap, nil}
    else
      [
        limits[:minimum] && {:minimum, low, low.value - limits.minimum},
        limits[:maximum] && {:maximum, high, limits.maximum - high.value}
      ]
      |> Enum.filter(& &1)
      |> Enum.min_by(&elem(&1, 2))
    end
  end

  defp contradicted?(found, inputs, tolerance, sides) do
    {corners, others} =
      Enum.split_with(found, fn point ->
        Enum.all?(inputs, fn {name, i} -> point.inputs[name] in [i.low, i.high] end)
      end)

    {low, high} = corners |> Enum.map(& &1.value) |> Enum.min_max()

    Enum.any?(others, fn %{value: value} ->
      (sides[:low] and value < low - tolerance) or (sides[:high] and value > high + tolerance)
    end)
  end

  # Moving a nominal shifts both extremes. It cannot fit a spread into a smaller range.
  defp fits?(low, high, %{minimum: minimum, maximum: maximum, tolerance: tolerance}),
    do: high.value - low.value <= maximum - minimum + 2 * tolerance

  defp fits?(_, _, _), do: true

  defp sensitivities(worst, found, inputs, limits, margin) do
    apart = Map.new(found, &{&1.inputs, &1.interference_mm3 <= limits.volume_tolerance})
    values = Map.new(found, &{&1.inputs, &1.value})

    for {name, %{low: low, high: high}} <- inputs, low != high do
      from = worst.inputs[name]
      to = if from - low > high - from, do: low, else: high

      moved = %{worst.inputs | name => to}

      if apart[worst.inputs] && apart[moved] do
        effect = values[moved] - worst.value
        rate = effect / (to - from)
        %{input: name, effect: effect, rate: rate, estimated_shift: shift(margin, effect, rate)}
      else
        %{input: name, effect: nil, rate: nil, estimated_shift: nil}
      end
    end
    |> Enum.sort_by(&if(&1.effect, do: -abs(&1.effect), else: 0))
  end

  # `effect` points away from the violated limit, so its sign gives the direction.
  defp shift(margin, effect, rate) when is_number(margin) and margin < 0 and effect != 0,
    do: if(effect > 0, do: -margin, else: margin) / rate

  defp shift(_, _, _), do: nil
end
