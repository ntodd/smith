defmodule Smith.Case.Message do
  @moduledoc false
  alias Smith.Assembly

  @units %{mm: " mm", mm2: " mm²", mm3: " mm³", degrees: "°", count: ""}
  @lower [:clearance, :wall_thickness, :feature_width, :floor_thickness, :thickness]
  @upper [:overhang, :overhangs, :bridges]

  def name(name) when is_atom(name), do: Atom.to_string(name)
  def name(name) when is_binary(name), do: name
  def name(path) when is_list(path), do: Assembly.path_key(path) || inspect(path)
  def name(other), do: inspect(other)

  def pair_title(:clearance, a, b), do: "clearance of #{a} and #{b}"
  def pair_title(:contained, a, b), do: "#{a} contained in #{b}"

  def number(n) when is_integer(n), do: Integer.to_string(n)

  def number(n) when is_float(n) do
    if n == 0 or abs(n) >= 1.0e-4 do
      rounded = Float.round(n, 6)
      if rounded == trunc(rounded), do: "#{trunc(rounded)}", else: "#{rounded}"
    else
      Float.to_string(n)
    end
  end

  def number(other), do: inspect(other)

  def quantity(n, unit), do: number(n) <> Map.fetch!(@units, unit)

  # Kernel noise such as -7.0e-16 is not a location.
  def point(point) do
    coordinates =
      for n <- Tuple.to_list(point), do: number(if(abs(n) < 1.0e-6, do: 0, else: n))

    "(#{Enum.join(coordinates, ", ")})"
  end

  def reason(%Smith.Error{} = error) do
    rows([
      {"reason", inspect(error.reason)},
      {"operation", inspect(error.operation)},
      {"step", error.step},
      {"part", error.part && name(error.part)}
    ])
  end

  def reason(reason), do: rows([{"reason", inspect(reason)}, {"next", request(reason)}])

  defp request(:unmeasured_variation),
    do: "measure it with Smith.Calibration.spread/2, or state a tolerance"

  defp request(:missing_assumption),
    do: "add assume: :worst_at_limits or assume: :nothing; see Smith.Tolerance"

  defp request(_), do: nil

  # Align one block of label/value pairs, dropping those without a value.
  defp rows(rows) do
    rows = Enum.reject(rows, &is_nil(elem(&1, 1)))
    width = Enum.reduce(rows, 11, fn {label, _}, w -> max(w, String.length(label) + 2) end)
    for {label, value} <- rows, do: String.pad_trailing(label, width) <> to_string(value)
  end

  def run(%{checks: [check]}, nil, specs), do: {title(check, specs), check(check)}
  def run(%{checks: [check]}, title, [_]), do: {title, check(check)}

  def run(report, title, specs) do
    problems = Enum.reject(report.checks, &(&1.status == :passed))
    count = "#{length(problems)} of #{length(report.checks)} checks did not pass"

    lines =
      Enum.flat_map(problems, fn check ->
        head = "[#{check.index}] #{check.status} · #{title(check, specs)}"
        [head | Enum.map(check(check), &("    " <> &1))] ++ [""]
      end)

    {if(title, do: "#{title}, #{count}", else: count), Enum.drop(lines, -1)}
  end

  # Errors carry no kind or names, so fall back to the request.
  def title(%{motion: %{}, kind: :first_contact} = check, _), do: contact_title(check)
  def title(%{motion: %{}} = check, _), do: travel_title(check)

  def title(%{kind: kind, models: [a, b]}, _) when kind in [:clearance, :contained],
    do: pair_title(kind, a, b)

  def title(%{kind: kind, models: names}, _), do: "#{kind} of #{Enum.join(names, ", ")}"

  def title(check, specs) do
    case Enum.at(specs, check.index - 1) do
      {kind, a, b, _} when kind in [:clearance, :contained] ->
        pair_title(kind, name(a), name(b))

      spec when is_tuple(spec) and tuple_size(spec) > 1 ->
        "#{name(elem(spec, 0))} of #{name(elem(spec, 1))}"

      _ ->
        "check"
    end
  end

  defp check(%{kind: :first_contact, motion: %{}} = check), do: contact(check)
  defp check(%{motion: %{}} = check), do: travel(check)

  defp check(%{kind: :clearance, measured: measured} = c) do
    overlap = c.interference_mm3 > c.volume_tolerance

    rows([
      {"measured", quantity(measured, :mm)},
      {"overlap", if(overlap, do: overlap(c))},
      {"required", limit(c)},
      {"short by", shortfall(c)},
      {if(overlap, do: "at", else: "between"),
       if(overlap, do: point(c.point_a), else: "#{point(c.point_a)} and #{point(c.point_b)}")}
    ])
  end

  defp check(%{kind: :contained, measured: measured} = c) do
    rows([
      {"outside", quantity(measured, c.unit)},
      {"allowed", quantity(c.tolerance, c.unit)},
      {"within", box(c.bounds)}
    ])
  end

  defp check(%{kind: :bounds, measured: measured} = c) do
    rows([
      {"measured", box(measured)},
      {"envelope", box(c.expected)},
      {"beyond by", quantity(c.excess_mm, :mm)}
    ])
  end

  defp check(%{kind: kind, measured: measured, expected: expected} = c)
       when kind in [:topology, :measurement] and is_number(measured) do
    allowed = if c.tolerance > 0, do: " ± #{quantity(c.tolerance, c.unit)}"

    rows([
      {"measured", "#{quantity(measured, c.unit)}#{suffix(c)}"},
      {"expected", "#{quantity(expected, c.unit)}#{suffix(c)}#{allowed}"}
    ])
  end

  defp check(check) do
    unit = check[:unit] || :mm

    rows([
      {"reason", check[:reason] && inspect(check.reason)},
      {"measured",
       if(is_number(check[:measured]), do: quantity(check.measured, unit) <> sampled(check))},
      {"required", if(is_number(check[:expected]), do: limit(check))},
      {"short by", shortfall(check)},
      {"at", location(check)}
    ]) ++ problems(check[:errors] || []) ++ findings(check[:findings] || [])
  end

  defp suffix(%{topology: kind}), do: " #{kind}"
  defp suffix(_), do: ""
  defp sampled(%{sampling: _}), do: " (worst sample)"
  defp sampled(_), do: ""

  defp overlap(c),
    do: "#{quantity(c.interference_mm3, :mm3)} (allowed #{quantity(c.volume_tolerance, :mm3)})"

  defp limit(%{kind: kind, expected: expected} = c) when kind in @lower,
    do: "at least #{quantity(expected, c[:unit] || :mm)}"

  defp limit(%{kind: kind, expected: expected} = c) when kind in @upper,
    do: "at most #{quantity(expected, c[:unit] || :mm)}"

  defp limit(%{expected: expected} = c), do: quantity(expected, c[:unit] || :mm)

  defp shortfall(%{kind: kind, measured: measured, expected: expected, tolerance: tolerance})
       when kind in @lower and is_number(measured) and is_number(expected) and
              measured + tolerance < expected,
       do: quantity(expected - measured, :mm)

  defp shortfall(_), do: nil

  defp location(%{point_a: a, point_b: b}) when is_tuple(a) and is_tuple(b),
    do: "#{point(a)} to #{point(b)}"

  defp location(%{point: point}) when is_tuple(point), do: point(point)
  defp location(_), do: nil

  defp problems(errors) do
    errors
    |> Enum.flat_map(&List.wrap(&1[:reason]))
    |> Enum.uniq()
    |> Enum.map(&{"not checked", inspect(&1)})
    |> rows()
  end

  # Layer checks report regions instead of one scalar.
  defp findings(findings) do
    problems = Enum.reject(findings, &(&1.status == :passed))

    lines =
      for f <- Enum.take(problems, 3) do
        detail =
          [
            f[:layer] && "layer #{f.layer}",
            f[:span_mm] && "span #{quantity(f.span_mm, :mm)}",
            f[:angle] && "slope #{quantity(f.angle, :degrees)}",
            f[:area_mm2] && "area #{quantity(f.area_mm2, :mm2)}",
            f[:reason] && inspect(f.reason),
            is_tuple(f[:point]) && "at #{point(f.point)}"
          ]
          |> Enum.filter(& &1)
          |> Enum.join(", ")

        "#{f.classification}: #{detail}"
      end

    more = length(problems) - length(lines)
    if more > 0, do: lines ++ ["and #{more} more"], else: lines
  end

  defp box(nil), do: nil
  defp box({low, high}), do: "#{point(low)} to #{point(high)}"

  def travel_title(travel, relation \\ "against") do
    subject = if travel[:joint], do: "travel of #{travel.joint.path} ", else: "travel "
    subject <> relation <> " " <> obstacles(travel)
  end

  def contact_title(check) do
    subject = if check[:joint], do: "first contact of #{check.joint.path}", else: "first contact"
    subject <> " with " <> obstacles(check)
  end

  defp obstacles(travel), do: travel.obstacles |> Map.keys() |> Enum.sort() |> Enum.join(", ")

  def travel(travel) do
    closest = travel.minimum_clearance

    rows(
      [
        {"reason", travel.reason && inspect(travel.reason)},
        {"closest",
         "#{quantity(closest.measured, :mm)} from #{closest.against} at #{position(travel, closest.at)}"},
        {"required", "at least #{quantity(travel.minimum, :mm)}"}
      ] ++
        events(travel, [:first_violation, :first_contact, :first_interference]) ++
        [{"coverage", coverage(travel)}] ++ unresolved(travel) ++ [{"next", advice(travel)}]
    )
  end

  # A violation needs a design change; an undecided path needs a better question.
  defp advice(%{reason: :inconclusive_travel}),
    do: "try a smaller resolution:, or method: :sampled if the parts slide in contact"

  defp advice(%{reason: :evaluation_limit}),
    do: "raise max_evaluations: or use a coarser resolution:"

  defp advice(_), do: nil

  def contact(check) do
    rows(
      [
        {"reason", check.reason && inspect(check.reason)},
        {"measured", check.measured && position(check, check.measured)},
        {"expected",
         "#{position(check, check.expected)} ± #{quantity(check.tolerance, check.motion.unit)}"}
      ] ++ unresolved(check)
    )
  end

  def unblocked(%{reason: :initial_interference} = travel) do
    rows([
      {"reason", "the body already interferes at the start of the path"}
      | events(travel, [:first_interference])
    ])
  end

  def unblocked(travel) do
    closest = travel.minimum_clearance

    reason =
      if travel.reason == :unobstructed,
        do: "nothing obstructed the #{travel.analysis.method} poses",
        else: inspect(travel.reason)

    rows(
      [
        {"reason", reason},
        {"path", interval(travel, 0, travel.requested_travel)},
        {"closest",
         "#{quantity(closest.measured, :mm)} from #{closest.against} at #{position(travel, closest.at)}"},
        {"coverage", coverage(travel)}
      ] ++ unresolved(travel) ++ [{"next", advice(travel)}]
    )
  end

  def sequence(%{reason: :no_moving_pairs}) do
    {"motion sequence",
     rows([
       {"reason", ":no_moving_pairs"},
       {"next", "nothing was checked: move a joint, or remove ignore: from a pair that matters"}
     ])}
  end

  def sequence(report) do
    [{phase, check} | more] = sequence_problems(report)
    [a, b] = check.models
    count = length(report.phases)
    event = sequence_event(check)

    {~s(motion of #{a} and #{b} in phase #{phase.index} of #{count}, "#{phase.name}"),
     rows(
       [
         {"reason", check.reason && inspect(check.reason)},
         gap(event),
         then_overlap(check, event),
         {"pose", event && pose(event.pose, report.coordinates)},
         {"near", event && point(event.point_a)},
         {"required", permitted(check, report)},
         {"coverage", sequence_coverage(check, report)},
         {"next", sequence_advice(check, report)}
       ] ++ others(more)
     )}
  end

  # Known violations come first, in the order the motion reaches them.
  def sequence_problems(report) do
    for(
      phase <- report.phases,
      check <- phase.checks,
      check.status in [:failed, :error],
      do: {phase, check}
    )
    |> Enum.sort_by(fn {phase, check} ->
      event = check.first_violation || check.first_interference
      {check.status == :error, phase.index, if(event, do: event.at, else: 1)}
    end)
  end

  # What settled the check: its first problem, or else the pose that says most.
  def sequence_event(%{reason: :not_engaged} = check), do: check.end

  def sequence_event(check),
    do: check.first_violation || check.first_interference || check.minimum_clearance

  # A picture of the collision says more than the moment the gap became too small.
  def sequence_scene(check),
    do: (check.reason != :not_engaged && check.first_interference) || sequence_event(check)

  defp gap(nil), do: {"measured", nil}

  defp gap(%{interference_mm3: volume} = event) do
    into = "#{number(Float.round(event.at * 100.0, 1))}% into the phase"

    if volume > 0,
      do: {"overlap", "#{quantity(volume, :mm3)}, #{into}"},
      else: {"gap", "#{quantity(event.measured, :mm)}, #{into}"}
  end

  # A near miss on the way to a collision should not read as a tight fit.
  defp then_overlap(%{first_interference: %{} = later}, %{interference_mm3: volume})
       when volume == 0,
       do: {"then", later |> gap() |> Tuple.to_list() |> Enum.join(" ")}

  defp then_overlap(_, _), do: {"then", nil}

  defp pose(pose, coordinates),
    do: Enum.map_join(coordinates, ", ", &"#{&1.id} #{quantity(pose[&1.id], &1.unit)}")

  defp permitted(%{policy: :engage}, _), do: "touching when the phase ends"
  defp permitted(%{policy: :contact}, _), do: "no overlap"
  defp permitted(_, %{minimum: minimum}) when minimum == 0, do: "no overlap"
  defp permitted(_, %{minimum: minimum}), do: "at least #{quantity(minimum, :mm)}"

  defp sequence_coverage(%{coverage: :continuous}, _), do: "the whole phase"

  defp sequence_coverage(%{coverage: :sampled}, report),
    do: "sampled at most #{quantity(report.analysis.resolution, :mm)} apart"

  defp sequence_coverage(check, _) do
    parts = Enum.map_join(check.unresolved, ", ", &"#{percent(&1.from)} to #{percent(&1.to)}")
    "undecided from #{parts} of the phase"
  end

  defp percent(at), do: "#{number(Float.round(at * 100.0, 1))}%"

  defp sequence_advice(%{reason: :inconclusive_travel, models: [a, b]} = check, report) do
    if check.first_contact,
      do: "declare contact: #{pair(a, b)} if they are meant to touch",
      else: resolution(report)
  end

  defp sequence_advice(check, _), do: advice(check)

  # Between two samples the parts can approach by half their spacing, so the
  # tightest undecided pair sets the resolution for all of them. One that is at the
  # minimum has nothing to spare, but may still settle: boxes can bound it exactly.
  defp resolution(report) do
    finer =
      for {_, %{reason: :inconclusive_travel, first_contact: nil} = c} <-
            sequence_problems(report),
          spare = c.minimum_clearance.measured + report.tolerance - report.minimum,
          step = Float.floor(2.0 * spare + 1.0e-9, 3),
          step > 0,
          do: step

    if finer != [],
      do: "try resolution: #{number(Enum.min(finer))} or less",
      else: "the gap is at the minimum; lower minimum: or widen the gap"
  end

  defp pair(a, b) do
    if Regex.match?(~r/^[a-z_][a-z0-9_]*$/, a) and Regex.match?(~r/^[a-z_][a-z0-9_]*$/, b),
      do: "[#{a}: :#{b}]",
      else: "[{#{inspect(a)}, #{inspect(b)}}]"
  end

  defp others(problems) do
    shown =
      for {phase, %{models: [a, b]} = check} <- Enum.take(problems, 3) do
        label = if check.status == :failed, do: "also failed", else: "undecided"
        {label, "#{a} and #{b} in phase #{phase.index}"}
      end

    more = length(problems) - length(shown)
    shown ++ [{"and", if(more > 0, do: "#{more} more")}]
  end

  def tolerance(report) do
    judged = Enum.reject(report.responses, &(&1.status == :unchecked))

    case Enum.reject(judged, &(&1.status == :passed)) do
      [response] ->
        {"#{response.name} across tolerances", response(response) ++ footer(report)}

      problems ->
        lines =
          Enum.flat_map(problems, fn response ->
            head = "#{response.status} · #{response.name}"
            [head | Enum.map(response(response), &("    " <> &1))] ++ [""]
          end)

        count = "#{length(problems)} of #{length(judged)} responses across tolerances"
        {count, lines ++ footer(report)}
    end
  end

  def inputs(inputs),
    do: inputs |> Enum.sort() |> Enum.map_join(", ", fn {name, n} -> "#{name} #{number(n)}" end)

  defp response(r) do
    unit = r.unit || :count
    short = if r.margin && r.margin < 0, do: quantity(-r.margin, unit)

    rows(
      [
        {"reason", r.reason && inspect(r.reason)},
        {"worst", r.worst && "#{worst(r, unit)} at #{inputs(r.worst.inputs)}"},
        {"required", required(r, unit)},
        {if(r.limit == :maximum, do: "over by", else: "short by"), short},
        {"nominal", r.nominal && quantity(r.nominal, unit)}
      ] ++
        if(r.status == :failed, do: contributions(r, unit), else: []) ++
        [{"next", next(r, unit)}]
    )
  end

  defp next(%{reason: :assumption_contradicted}, _),
    do:
      "use assume: :nothing with more levels:, or narrow the inputs; the extreme is not at a limit"

  # No nominal can place this spread inside the allowed range.
  defp next(%{status: :failed, minimum: low, maximum: high, margin: margin} = r, unit)
       when is_number(low) and is_number(high) and is_number(margin) do
    spread = r.high.value - r.low.value

    if spread > high - low + 2 * r.tolerance,
      do:
        "reduce the variation; results span #{quantity(spread, unit)} and the requirement allows #{quantity(high - low, unit)}"
  end

  defp next(_, _), do: nil

  defp worst(%{limit: :overlap, worst: worst}, _),
    do: "overlap #{quantity(worst.interference_mm3, :mm3)}"

  defp worst(%{worst: worst}, unit), do: quantity(worst.value, unit)

  defp required(r, unit) do
    [
      r.minimum && "at least #{quantity(r.minimum, unit)}",
      r.maximum && "at most #{quantity(r.maximum, unit)}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" and ")
  end

  defp contributions(r, unit) do
    for %{effect: effect} = s <- r.sensitivities, effect, abs(effect) > r.tolerance do
      moves = "moves it #{quantity(abs(effect), unit)}"

      {s.input,
       if(s.estimated_shift,
         do:
           "#{moves}; about #{signed(s.estimated_shift)} on its nominal would fix it (estimate)",
         else: moves
       )}
    end
    |> Enum.map(fn {input, text} -> {Atom.to_string(input), text} end)
  end

  defp signed(n) when n > 0, do: "+" <> number(n)
  defp signed(n), do: number(n)

  defp footer(report) do
    shown =
      for e <- Enum.take(report.errors, 3),
          do: {"could not evaluate", "#{inputs(e.inputs)}: #{inspect(e.reason)}"}

    more = length(report.errors) - length(shown)

    coverage =
      if report.coverage == :worst_case,
        do: "all combinations of limits, #{report.evaluations} designs",
        else: "#{report.evaluations} sampled designs, nothing between them"

    rows(
      shown ++
        [{"could not evaluate", if(more > 0, do: "#{more} more")}, {"coverage", coverage}]
    )
  end

  defp events(travel, kinds) do
    for kind <- kinds, event = travel[kind] do
      gap =
        if event.interference_mm3 > 0,
          do: "overlap #{quantity(event.interference_mm3, :mm3)}",
          else: "gap #{quantity(event.measured, :mm)}"

      {kind |> Atom.to_string() |> String.replace("_", " "),
       "#{position(travel, event.at)}, #{gap}, #{event.against} near #{point(event.point_a)}"}
    end
  end

  # Evaluations count every obstacle, so they are not a number of poses.
  defp coverage(%{analysis: %{coverage: :sampled} = a} = travel),
    do:
      "sampled at most #{quantity(a.resolution, travel.motion.unit)} apart, nothing between the poses"

  defp coverage(%{analysis: %{method: :sampled} = a}),
    do: "incomplete after #{a.evaluations} evaluations"

  defp coverage(%{analysis: a}), do: "#{a.coverage}, #{a.evaluations} evaluations"

  defp unresolved(travel) do
    spans = travel.analysis.unresolved_intervals

    shown =
      for s <- Enum.take(spans, 4),
          do: {"unresolved", "#{interval(travel, s.from, s.to)} against #{s.against}"}

    more = length(spans) - length(shown)
    if more > 0, do: shown ++ [{"unresolved", "and #{more} more intervals"}], else: shown
  end

  # Joint events are absolute coordinates; free paths only have progress.
  def position(%{joint: joint} = travel, at),
    do: "#{joint.coordinate} #{quantity(coordinate(travel, at), travel.motion.unit)}"

  def position(travel, at), do: "#{quantity(at, travel.motion.unit)} along the path"

  defp interval(%{joint: joint} = travel, a, b),
    do:
      "#{joint.coordinate} #{number(coordinate(travel, a))} to #{quantity(coordinate(travel, b), travel.motion.unit)}"

  defp interval(travel, a, b), do: "#{number(a)} to #{quantity(b, travel.motion.unit)}"

  def coordinate(%{joint: %{range: {a, b}}, requested_travel: length}, at) do
    cond do
      at == length -> b
      b > a -> a + at
      true -> a - at
    end
  end
end
