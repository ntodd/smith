defmodule Smith.Calibration do
  @moduledoc """
  Printable gauges for selecting measured `Smith.PrintProfile` settings.

  A coupon's `model` is an ordinary `Smith.Model` containing a row of samples
  on Z = 0. `samples` lists them from left to right (+X), with a one-based
  `index`, tested `value` in mm, left edge `x` and a separate `model` at the
  origin. Print individual samples if the row won't fit. Keep the order or
  mark the undersides before taking them off the bed; no font is needed.

      profile = Smith.PrintProfile.preset(:pla)
      ladder = Smith.Calibration.clearance_ladder(profile: profile, range: {0.05, 0.5, 0.05})
      {:ok, gauges} = Smith.evaluate(ladder.model)
      {:ok, files} = Smith.export(gauges, "gauges", name: "sliding", formats: [:stl])
      # If the fourth pair slides freely without excessive play:
      tuned = Smith.Calibration.apply_sample(profile, ladder, 4)

  Print unscaled in the supplied orientation with the intended material,
  layer height and process. Disable generated supports, automatic rearrangement
  and duplicate slicer corrections. Inspect after cooling; repeat marginal
  tests. Values are absolute settings, not deltas to add to the old profile.

  ## Reading the gauges

    * `:hole_compensation` and `:shaft_compensation` vary the radius of a
      nominal 6 mm bore or pin. Measure away from the first layer with a
      plug gauge or calipers. Select the sample closest to 6 mm, separately
      for each. For an uncorrected sample, a direct estimate for
      `Smith.PrintProfile.override/2` is `(6 - measured_diameter) / 2`,
      not the diameter error. Positive corrections enlarge either radius.
    * `:sliding_fit` and `:press_fit` print a loose pin behind each socket.
      The profile's hole and shaft corrections are already in these models;
      calibrate those first. Try each pin in its own socket. Choose the
      smallest free-running clearance or the least interference that holds
      without damage. Values are per side, negative for interference.
    * `:lettering` tests a raised 4 × 6 mm block H. Choose the thinnest
      continuous, readable stroke with open spaces as `:minimum_feature`.
      This is a stroke limit, not a font size or a structural wall limit.
    * `:bridge` tests a clear span between two piers. Inspect the underside
      for sag or broken lines; choose the longest reliable span for
      `:maximum_bridge`. Keep the slicer's bridge direction across the gap.
    * `:support_gap` puts a disposable web below a 12 mm bridge. Choose the
      smallest vertical `:contact_gap` that releases cleanly and still gives
      an acceptable underside. Zero is fused. Use whole layers and check the
      sliced preview; slicers can round gaps away.
    * `:elephant_foot` insets the bottom radius of a 10 mm puck, tapering to
      nominal over one layer. Choose the smallest inset that eliminates the
      first-layer lip without leaving an undersized edge.

  These are process-specific measurements, not predictions of fit or strength.

  ## Measuring repeatability

  A ladder finds the best average setting. To learn how much parts differ from
  each other, print the same feature several times and give the readings to
  `spread/2`. `Smith.Tolerance` can then check a design against that variation.
  """
  alias Smith.{Geometry, Options, PrintProfile}

  @series %{
    sliding_fit: {:sliding_clearance, 0, 2, {0.05, 0.5, 0.05}},
    press_fit: {:press_fit_clearance, -2, 0, {-0.25, 0, 0.05}},
    hole_compensation: {:hole_compensation, -2, 2, {-0.2, 0.3, 0.05}},
    shaft_compensation: {:shaft_compensation, -2, 2, {-0.3, 0.2, 0.05}},
    lettering: {:minimum_feature, 0.001, 1.999, {0.2, 0.8, 0.1}},
    bridge: {:maximum_bridge, 0.001, 1000, 5..30//5},
    support_gap: {:contact_gap, 0, 5.999, :layers},
    elephant_foot: {:elephant_foot, 0, 2, {0, 0.4, 0.05}}
  }
  @limit 32

  # Two-sided normal tolerance factors for 95% of parts with 95% confidence and
  # 3 to 30 samples, by exact integration over the sample mean, rounded up.
  @factors [9.789, 6.342, 5.077, 4.423, 4.020, 3.746, 3.546, 3.394, 3.273, 3.175] ++
             [3.094, 3.025, 2.965, 2.914, 2.869, 2.829, 2.793, 2.761, 2.732, 2.705] ++
             [2.681, 2.659, 2.638, 2.619, 2.602, 2.585, 2.570, 2.555]
  @factor @factors |> Enum.with_index(3) |> Map.new(fn {k, n} -> {n, k} end)

  defstruct [:kind, :profile_revision, :model, :samples, :revision]

  @type kind ::
          :sliding_fit
          | :press_fit
          | :hole_compensation
          | :shaft_compensation
          | :lettering
          | :bridge
          | :support_gap
          | :elephant_foot
  @type sample :: %{index: pos_integer(), value: float(), x: number(), model: Smith.Model.t()}
  @type t :: %__MODULE__{
          kind: kind(),
          profile_revision: String.t(),
          model: Smith.Model.t(),
          samples: [sample()],
          revision: String.t()
        }

  @doc """
  Builds a paired pin and socket ladder. `:fit` is `:sliding` (default) or
  `:press`; `:profile` and `:range` are as in `coupon/2`.

      Smith.Calibration.clearance_ladder(fit: :press, range: [-0.15, -0.1, -0.05])
  """
  @spec clearance_ladder(keyword()) :: t() | PrintProfile.error()
  def clearance_ladder(opts \\ []) do
    kinds = %{sliding: :sliding_fit, press: :press_fit}

    with :ok <- Options.check(opts, [:profile, :range, fit: &is_map_key(kinds, &1)]) do
      build(kinds[Keyword.get(opts, :fit, :sliding)], opts)
    end
    |> Options.label(:clearance_ladder)
  end

  @doc """
  Builds the selected gauge using `:profile` (default PLA). `:range` accepts
  an integer range, `{first, last, step}` in mm, or a list in print order.
  Steps stop at or before the end, as in `Range`. Supply 1–32 distinct
  values at 0.001 mm resolution. Defaults sweep representative values;
  support gaps default to one, two and three profile layers.

  Fits and radius corrections allow up to 2 mm magnitude; corrected radii
  must be 1–5 mm. Letter strokes must be positive and below 2 mm, spans
  positive and at most 1000 mm, gaps nonnegative and below 6 mm, and foot
  insets 0–2 mm. Values outside those limits
  return a `Smith.Error` naming `:range`.

      Smith.Calibration.coupon(:bridge, range: 5..25//5)
      Smith.Calibration.coupon(:support_gap, range: {0.1, 0.4, 0.1})
  """
  @spec coupon(kind(), keyword()) :: t() | PrintProfile.error()
  def coupon(kind, opts \\ []) do
    with :ok <- if(is_map_key(@series, kind), do: :ok, else: Options.malformed()),
         :ok <- Options.check(opts, [:profile, :range]) do
      build(kind, opts)
    end
    |> Options.label(:coupon)
  end

  @doc """
  Stores the value selected by its one-based printed index in a new profile.
  Use the original profile and unedited coupon; a changed revision returns
  `{:error, :revision_mismatch}`. Generate the next gauge with the new profile.
  """
  @spec apply_sample(PrintProfile.t(), t(), pos_integer()) ::
          PrintProfile.t() | PrintProfile.error()
  def apply_sample(%PrintProfile{} = profile, %__MODULE__{} = coupon, index)
      when index in 1..@limit do
    with true <-
           profile.revision == coupon.profile_revision and revision(coupon) == coupon.revision,
         %{index: ^index, value: value} <- Enum.at(coupon.samples, index - 1) do
      {field, _, _, _} = Map.fetch!(@series, coupon.kind)
      PrintProfile.override(profile, [{field, value}])
    else
      false -> {:error, :revision_mismatch}
      nil -> no_sample()
    end
  end

  def apply_sample(_, _, _), do: no_sample()

  defp no_sample, do: Options.label(Options.malformed(), :apply_sample)

  @doc """
  Estimates a radius correction and the remaining variation from repeated prints.

  `readings` are measured diameters in mm of at least three separately printed
  copies of one feature. `:modeled` is the diameter that was drawn, including any
  compensation already in the model. `:resolution` is the smallest step of the
  instrument (default 0.01 mm).

      iex> {:ok, spread} = Smith.Calibration.spread([5.86, 5.9, 5.88, 5.84, 5.92], modeled: 6)
      iex> {Float.round(spread.compensation, 3), Float.round(spread.variation, 3)}
      {0.06, 0.08}

  `:compensation` is the absolute per-side setting that centers the average on the
  nominal. `:variation` is the ± per-side band expected to hold 95% of parts, with
  95% confidence, once that correction is applied. A full width or height varies by
  twice as much. Store both for the measured process:

      Smith.PrintProfile.override(profile,
        hole_compensation: spread.compensation,
        hole_variation: spread.variation
      )

  The result also has the `:mean`, the standard `:deviation`, the number of
  `:samples` and the `:factor` applied to the deviation. With three samples that
  factor is 9.8; with ten it is 3.4, so a few more prints usually tighten the band
  more than better calipers do. The deviation is at least the rounding error of the
  instrument, so identical readings do not claim a perfect printer.

  The band assumes normally distributed parts from an unchanged process. Repeated
  readings of one part measure your calipers instead, and copies from one plate do
  not show how prints differ between days, spools and bed positions. It covers this
  feature, size and axis, and 1 part in 20 can still fall outside.

  Fewer than three readings, nonpositive values or unknown options return
  a `Smith.Error` with reason `:invalid_options`.
  """
  @spec spread([number()], keyword()) ::
          {:ok,
           %{
             compensation: float(),
             variation: float(),
             mean: float(),
             deviation: float(),
             samples: pos_integer(),
             factor: float()
           }}
          | {:error, Smith.Error.t()}
  def spread([_, _, _ | _] = readings, opts) do
    rules = [modeled: &Options.positive?/1, resolution: &Options.positive?/1]

    with :ok <- Options.check(opts, rules, [:modeled]) |> Options.label(:spread),
         true <- Enum.all?(readings, &Options.positive?/1) do
      modeled = opts[:modeled]
      resolution = Keyword.get(opts, :resolution, 0.01)
      n = length(readings)
      mean = Enum.sum(readings) / n
      squares = readings |> Enum.map(&((&1 - mean) ** 2)) |> Enum.sum()
      # A rounded reading has at least a uniform error over one step.
      deviation = max(:math.sqrt(squares / (n - 1)), resolution / :math.sqrt(12))
      factor = Map.fetch!(@factor, min(n, 30))

      {:ok,
       %{
         compensation: (modeled - mean) / 2,
         variation: factor * deviation / 2,
         mean: mean,
         deviation: deviation,
         samples: n,
         factor: factor
       }}
    else
      false -> too_few()
      error -> error
    end
  end

  def spread(_, _), do: too_few()

  # The readings are an argument, so no option is at fault.
  defp too_few, do: Options.label(Options.malformed(), :spread)

  defp build(kind, opts) do
    profile = Keyword.get_lazy(opts, :profile, fn -> PrintProfile.preset(:pla) end)
    {_, low, high, default} = Map.fetch!(@series, kind)

    with :ok <- PrintProfile.check(profile),
         range = Keyword.get_lazy(opts, :range, fn -> default_range(default, profile) end),
         [_ | _] = values <- expand(range),
         true <- Enum.all?(values, &(&1 >= low and &1 <= high)),
         true <- length(values) == length(Enum.uniq(values)),
         true <- feasible?(kind, values, profile) do
      {samples, _} =
        Enum.map_reduce(values, {1, 0}, fn value, {index, x} ->
          {model, width} = gauge(kind, value, profile)
          {%{index: index, value: value, x: x, model: model}, {index + 1, x + width + 3}}
        end)

      row = Smith.compound(for s <- samples, do: Smith.translate(s.model, {s.x, 0, 0}))

      coupon = %__MODULE__{
        kind: kind,
        profile_revision: profile.revision,
        samples: samples,
        model: row
      }

      %{coupon | revision: revision(coupon)}
    else
      {:error, _} = error -> error
      # Default ranges suit every ordinary profile, so blame an unusual one.
      _ -> Options.invalid(if(Keyword.has_key?(opts, :range), do: :range, else: :profile))
    end
  end

  defp revision(coupon) do
    coupon |> Map.delete(:revision) |> :erlang.term_to_binary([:deterministic]) |> Geometry.hash()
  end

  defp default_range(:layers, %{layer_height: h}) when h < 2, do: [h, 2 * h, 3 * h]
  defp default_range(range, _), do: range

  defp feasible?(fit, values, p) when fit in [:sliding_fit, :press_fit] do
    abs(p.shaft_compensation) <= 2 and abs(p.hole_compensation) <= 4 and
      Enum.all?(values, &(abs(p.hole_compensation + &1) <= 2))
  end

  defp feasible?(kind, _, p) when kind in [:bridge, :support_gap], do: p.bridge_anchor <= 1000
  defp feasible?(:elephant_foot, _, p), do: p.layer_height >= 0.001 and p.layer_height <= 3.999
  defp feasible?(_, _, _), do: true

  # Step in integer micrometres so an inclusive decimal endpoint is never lost.
  defp expand({first, last, step}) do
    with a when is_integer(a) <- microns(first),
         b when is_integer(b) <- microns(last),
         d when is_integer(d) and d != 0 <- microns(step) do
      range = a..b//d
      if Range.size(range) in 1..@limit, do: Enum.map(range, &(&1 / 1000)), else: []
    else
      _ -> []
    end
  end

  defp expand(%Range{first: a, last: b, step: d})
       when is_integer(a) and is_integer(b) and is_integer(d),
       do: expand({a, b, d})

  defp expand(list) when length(list) in 1..@limit do
    units = Enum.map(list, &microns/1)
    if nil in units, do: [], else: Enum.map(units, &(&1 / 1000))
  end

  defp expand(_), do: []

  defp microns(x) when is_number(x) and abs(x) <= 1000 do
    n = round(x * 1000)
    if abs(x - n / 1000) < 1.0e-10, do: n
  end

  defp microns(_), do: nil

  defp gauge(kind, value, p) when kind in [:sliding_fit, :press_fit] do
    socket = plate(3 + p.hole_compensation + value)
    pin = Smith.cylinder(3 + p.shaft_compensation, 8, at: {6, 19, 0})
    {Smith.compound([socket, pin]), 12}
  end

  defp gauge(:hole_compensation, value, _), do: {plate(3 + value), 12}

  defp gauge(:shaft_compensation, value, _) do
    r = 3 + value
    {Smith.cylinder(r, 8, at: {r, r, 0}), 2 * r}
  end

  defp gauge(:lettering, stroke, _) do
    stems = for x <- [2, 6 - stroke], do: Smith.box(stroke, 6, 0.6, at: {x, 2, 1.2})
    bar = Smith.box(4 - 2 * stroke, stroke, 0.6, at: {2 + stroke, 5 - stroke / 2, 1.2})
    {Smith.fuse(Smith.box(8, 10, 1.2), [bar | stems]), 8}
  end

  defp gauge(:bridge, span, p), do: arch(span, max(2, p.bridge_anchor))

  defp gauge(:support_gap, gap, p) do
    anchor = max(2, p.bridge_anchor)
    {roof, width} = arch(12, anchor)
    web = Smith.box(8, 6, 6 - gap, at: {anchor + 2, 0, 0})
    part = if gap == 0, do: Smith.fuse(roof, web), else: Smith.compound([roof, web])
    {part, width}
  end

  defp gauge(:elephant_foot, inset, _) when inset == 0,
    do: {Smith.cylinder(5, 4, at: {5, 5, 0}), 10}

  defp gauge(:elephant_foot, inset, %{layer_height: h}) do
    foot = Smith.cone(5 - inset, 5, h, at: {5, 5, 0})
    {Smith.fuse(foot, Smith.cylinder(5, 4 - h, at: {5, 5, h})), 10}
  end

  defp plate(radius) do
    Smith.cut(Smith.box(12, 12, 4), Smith.cylinder(radius, 6, at: {6, 6, -1}))
  end

  defp arch(span, anchor) do
    width = span + 2 * anchor
    opening = Smith.box(span, 8, 7, at: {anchor, -1, -1})
    {Smith.cut(Smith.box(width, 6, 7), opening), width}
  end
end
