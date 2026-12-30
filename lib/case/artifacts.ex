defmodule Smith.Case.Artifacts do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Inspection, Result, Review}
  alias Smith.Assembly.MotionGraph
  alias Smith.Case.Message
  alias Smith.Inspection.Sequence

  @key __MODULE__

  # ExUnit runs setup and the test in one process and empties tmp_dir first.
  def start(dir) when is_binary(dir) do
    Process.put(@key, {dir, 0})
    :ok
  end

  def start(_), do: :ok

  def run(report, whole), do: {report, fn -> run_reviews(report, whole) end}
  def travel(source, travel), do: {travel, fn -> travel_reviews(source, travel) end}

  def contact(source, report, check),
    do: {report, fn -> contact_reviews(source, report, check) end}

  def tolerance(report, model), do: {report, model && fn -> tolerance_reviews(report, model) end}

  def sequence(source, report), do: {report, fn -> sequence_reviews(source, report) end}

  # Presentation must never replace the requirement failure that caused it.
  def write(nil, _), do: []

  def write({report, reviews}, title) do
    case Process.get(@key) do
      nil ->
        []

      {dir, count} ->
        Process.put(@key, {dir, count + 1})
        directory = Path.join(dir, "#{count + 1}-#{slug(title)}")

        json =
          safely(fn ->
            with :ok <- File.mkdir_p(directory),
                 {:ok, json} <- Inspection.json(report),
                 do: save(Path.join(directory, "report.json"), json)
          end)

        lines = [line("Report", json) | review(reviews, directory, title)]
        [Enum.join(lines, "\n")]
    end
  end

  # Arithmetic has nothing to draw.
  defp review(nil, _, _), do: []

  defp review(reviews, directory, title) do
    html =
      with {:ok, attempts} <- safely(reviews),
           do: export(attempts, Path.join(directory, "review.html"), title)

    [line("Review", html)]
  end

  defp save(path, content), do: with(:ok <- File.write(path, content), do: {:ok, path})

  defp line(label, {:ok, path}), do: "#{label}: #{Path.relative_to_cwd(path)}"

  defp line(label, {:partial, path}),
    do: "#{line(label, {:ok, path})} (some evidence could not be drawn; use the report)"

  defp line(label, {:error, reason}), do: "#{label} not written: #{inspect(reason)}"

  # Evidence can be unusable for a view that is still worth seeing, so each
  # attempt drops something. The first is the most complete.
  defp export(attempts, path, title) do
    attempts
    |> Enum.zip(Stream.concat([:ok], Stream.cycle([:partial])))
    |> Enum.reduce_while({:error, :no_review}, fn {{source, opts}, outcome}, _ ->
      case safely(fn -> Review.export(source, [path: path, title: heading(title)] ++ opts) end) do
        {:ok, %{path: path}} -> {:halt, {outcome, path}}
        error -> {:cont, error}
      end
    end)
  end

  defp heading(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # Fail only the artifact, including on an unexpected exception while drawing it.
  defp safely(fun) do
    fun.()
  rescue
    error -> {:error, error}
  end

  defp slug(title) do
    title
    |> String.replace(~r/[^a-zA-Z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, 48)
    |> String.trim("-")
  end

  # A failing joint check needs its controls and pose, not the installed position.
  defp run_reviews(report, whole) do
    case Enum.find(report.checks, &(&1.status != :passed and &1[:joint])) do
      nil ->
        body_reviews(report, whole)

      check ->
        joint_reviews(report.sources[hd(check.models)], check, %{"Requirements" => report})
    end
  end

  defp body_reviews(report, whole) do
    with {:ok, subject} <- subject(report.sources, whole) do
      scenes =
        for %{status: status, models: [_ | _] = names} = check <- report.checks,
            status != :passed,
            is_struct(subject, Assembly) or is_struct(subject, Assembly.Result),
            do: [name: "#{check.index}. #{Message.title(check, [])}", highlight: names]

      evidence = [inspections: %{"Requirements" => report}, references: true]
      {:ok, [{subject, [scenes: scenes] ++ evidence}, {subject, evidence}, {subject, []}]}
    end
  end

  defp subject(_, whole) when not is_nil(whole), do: {:ok, whole}
  defp subject(sources, _) when map_size(sources) == 1, do: {:ok, hd(Map.values(sources))}

  # Separate bodies share one scene in the coordinates they were checked in.
  defp subject(sources, _), do: scene(:model, Enum.sort(sources))

  defp scene(name, pairs) do
    with {:ok, bodies} <-
           Geometry.collect(pairs, fn {name, source} ->
             with {:ok, result} <- body(source), do: {:ok, {name, result}}
           end) do
      Enum.reduce(bodies, Assembly.new(name), fn {part, result}, assembly ->
        Assembly.part(assembly, part, Smith.from_result(result))
      end)
      |> Smith.evaluate()
    end
  end

  defp body(%Result{} = result), do: {:ok, result}
  defp body(%{shape: shape}), do: Geometry.snapshot(shape)
  defp body(recipe), do: with({:ok, result} <- Geometry.result(recipe), do: body(result))

  defp contact_reviews(source, report, %{joint: _} = check),
    do: joint_reviews(source, check, %{"Requirements" => report})

  defp contact_reviews(_, report, _), do: run_reviews(report, nil)

  defp travel_reviews(source, %{joint: _} = travel),
    do: joint_reviews(source, travel, evidence(travel))

  defp travel_reviews(_, %{sources: sources} = travel) do
    fixed = Enum.sort(sources.obstacles)

    with {:ok, start} <- scene(:start, [{"moving", sources.moving} | fixed]),
         {:ok, variants} <- Geometry.collect(events(travel), &variant(travel, &1, fixed)) do
      evidence = [inspections: evidence(travel)]

      {:ok,
       [{start, [variants: variants] ++ evidence}, {start, [variants: variants]}, {start, []}]}
    end
  end

  defp evidence(%{kind: :blocked} = blocked), do: %{"Retention" => blocked}
  defp evidence(travel), do: %{"Travel" => travel}

  # The problems first, then the pose at the end of every phase.
  defp sequence_reviews(source, report) do
    with {:ok, assembly} <- Geometry.inspection_result(source),
         {:ok, %{controls: controls, scenes: steps}} <- Sequence.presentation(report) do
      problems =
        for {_, %{models: [a, b]} = check} <- Enum.take(Message.sequence_problems(report), 3),
            event = Message.sequence_scene(check) do
          verb = if event.interference_mm3 > 0, do: "collide", else: "are too close"
          verb = if check.reason == :not_engaged, do: "do not meet", else: verb
          verb = if check.status == :error, do: "are undecided", else: verb

          [
            name: "#{heading(a)} and #{b} #{verb}",
            pose: Enum.to_list(event.pose),
            highlight: [a, b]
          ]
        end

      base = [references: true, controls: controls]

      {:ok,
       [
         {assembly, base ++ [scenes: Enum.uniq_by(problems, & &1[:name]) ++ steps]},
         {assembly, base},
         {assembly, [references: true]}
       ]}
    end
  end

  # The model is illustrative, so one drawing of each distinct worst design is enough.
  defp tolerance_reviews(report, model) do
    nominal = Map.new(report.inputs, fn {name, input} -> {name, input.nominal} end)

    worst =
      for %{status: status, worst: %{inputs: inputs}, name: name} <- report.responses,
          status == :failed and inputs != nominal,
          do: {"Worst #{name}: #{Message.inputs(inputs)}", inputs}

    with {:ok, start} <- drawing(model.(nominal)),
         {:ok, variants} <-
           Geometry.collect(Enum.uniq_by(worst, &elem(&1, 1)), fn {name, inputs} ->
             with {:ok, result} <- drawing(model.(inputs)), do: {:ok, {name, result}}
           end) do
      {:ok, [{start, [variants: variants, references: true]}, {start, []}]}
    end
  end

  defp drawing(parts) when is_map(parts) and not is_struct(parts),
    do: scene("Nominal", Enum.sort(parts))

  defp drawing(source), do: Geometry.inspection_result(source)

  # One entry per distinct pose, falling back to the closest approach.
  defp events(%{kind: :blocked, first_interference: nil} = travel) do
    [against | _] = travel.obstacles |> Map.keys() |> Enum.sort()
    [end_of_path: %{at: travel.requested_travel, against: against, interference_mm3: 0}]
  end

  defp events(travel) do
    kinds =
      if travel[:kind] == :first_contact,
        do: [:first_contact],
        else: [:first_interference, :first_violation]

    case for(kind <- kinds, event = travel[kind], do: {kind, event}) do
      [] -> [minimum_clearance: travel.minimum_clearance]
      found -> found |> Enum.uniq_by(fn {_, event} -> event.at end) |> Enum.reverse()
    end
  end

  defp variant(travel, {kind, event}, fixed) do
    with {:ok, pose} <- Inspection.travel_pose(travel, at: event.at, against: event.against) do
      overlap = if event.interference_mm3 > 0, do: [{"overlap", pose.intersection}], else: []

      with {:ok, assembly} <- scene(:pose, [{"moving", pose.moving} | fixed] ++ overlap) do
        focus = if overlap == [], do: ["moving", event.against], else: ["overlap"]
        name = event_name(kind, travel, event)
        {:ok, {name, {assembly, scenes: [[name: "Show where", highlight: focus]]}}}
      end
    end
  end

  defp event_name(kind, travel, event) do
    label = kind |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()
    "#{label} · #{Message.position(travel, event.at)}"
  end

  defp joint_reviews(source, travel, inspections) do
    with {:ok, assembly} <- Geometry.inspection_result(source),
         {:ok, controls, id} <- controls(assembly, travel) do
      scenes =
        for {kind, event} <- events(travel) do
          [
            name: event_name(kind, travel, event),
            pose: [{id, Message.coordinate(travel, event.at)}],
            highlight: [event.against]
          ]
        end

      base = [references: true]
      posed = base ++ [controls: controls]

      {:ok,
       [
         {assembly, posed ++ [scenes: scenes, inspections: inspections]},
         {assembly, posed ++ [inspections: inspections]},
         {assembly, base}
       ]}
    end
  end

  # The slider has to reach both the evaluated pose and the whole checked range.
  defp controls(assembly, %{joint: %{path: path, coordinate: key, range: {a, b}, initial: now}}) do
    with {:ok, tree} <- MotionGraph.build(assembly),
         {:ok, %{connection: connection}} <- MotionGraph.fetch(tree, assembly, path) do
      used = {Enum.min([a, b, now]), Enum.max([a, b, now])}

      others =
        for {other, value} <- connection.values,
            other != key,
            do: {other, Map.get(connection.limits, other, {value - 1, value + 1})}

      id = if others == [], do: path, else: "#{path}.#{key}"
      {:ok, [{path, range: [{key, used} | others]}], id}
    end
  end
end
