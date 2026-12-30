defmodule Smith.Case do
  @moduledoc """
  Write a design's requirements as ordinary ExUnit tests.

      defmodule EnclosureTest do
        use Smith.Case

        setup_all do
          %{enclosure: evaluate!(Enclosure.assembly())}
        end

        test "the lid slides clear of the rails", %{enclosure: enclosure} do
          assert_travel enclosure,
            joint: :lid_travel, offset: {0, 114}, against: [:shell],
            minimum: 0.25, resolution: 0.25
        end
      end

  `use Smith.Case` takes the same options as `ExUnit.Case` and imports the
  assertions below. Each one runs a `Smith.Inspection` check and returns its
  report, so a test can make further assertions about coverage or events.

  Leave `async: true` off modules that check geometry. Native calls run one at a
  time, so concurrent tests finish no sooner, and the time each one spends waiting
  counts toward its own ExUnit timeout.

  ## Failed, or not established

  An assertion passes only when the inspection reports `:passed`. The message
  separates two other outcomes:

    * **Requirement failed**: a measurement violates the requirement. The
      message gives the measured and required values, where it happened and
      the first offending pose.
    * **Requirement not established**: the check could not decide, for example
      because of an unresolved interval, an unknown name or a kernel error.
      The design might still be correct. Resolve the check; do not relax it.

  A pass is exactly as strong as its report. Travel uses adaptive bounds unless
  you ask for `method: :sampled`, which covers only the sampled poses.

  ## Artifacts

  A failure writes `report.json` and, where the geometry supports it, an offline
  `review.html` opened on the evaluated design with the failure as a scene or
  variant. The message prints both paths. They live in ExUnit's `:tmp_dir` for
  that test, which ExUnit empties each time it runs the test. Renamed, excluded
  or deleted tests leave their old files behind, so trust the paths in the current
  output and not a search of `tmp/`. Tag a test, `describe` or module with
  `tmp_dir: false` to write nothing. Assertions made in `setup_all` or another
  process also skip artifacts. An artifact that cannot be written is noted in the
  message and never replaces the original failure.

  See [executable requirements](requirements.html) for a worked example.
  """
  alias Smith.{Assembly, Geometry, Inspection, Tolerance}
  alias Smith.Case.{Artifacts, Message}

  @type member :: atom() | String.t() | [atom() | String.t()]
  @type sources :: %{(atom() | String.t()) => Smith.Measure.source()} | Smith.Measure.source()

  @doc false
  defmacro __using__(opts) do
    quote do
      use ExUnit.Case, unquote(opts)
      import Smith.Case
      @moduletag :tmp_dir

      setup context do
        Smith.Case.Artifacts.start(context[:tmp_dir])
      end
    end
  end

  @doc """
  Evaluates a recipe, failing the test with the modeling error if it cannot be built.

  Assertions accept recipes too, but each one would build the model again. Evaluate
  once in `setup_all` when several tests share a design.
  """
  @spec evaluate!(term()) :: Smith.Result.t() | Smith.Part.Result.t() | Assembly.Result.t()
  def evaluate!(source) do
    case Geometry.inspection_result(source) do
      {:ok, result} -> result
      {:error, reason} -> unresolved("the model could not be built", reason)
    end
  end

  @doc """
  Requires every check in `Smith.Inspection.run/2` to pass.

  Takes the same named sources and options. An absent or empty `:checks` list
  fails: it would otherwise pass without inspecting anything. All failed and
  inconclusive checks appear in one message.

      assert_inspection %{plate: plate}, checks: [
        {:topology, :plate, :solids, expected: 1},
        {:bounds, :plate, {{0, 0, 0}, {40, 24, 6}}, tolerance: 1.0e-6}
      ]
  """
  @spec assert_inspection(%{(atom() | String.t()) => Smith.Measure.source()}, keyword()) ::
          Inspection.t()
  def assert_inspection(sources, opts) do
    specs = if Keyword.keyword?(opts), do: Keyword.get(opts, :checks, [])

    cond do
      specs in [nil, []] ->
        unresolved("no checks were requested", bad_option({:missing, :checks}))

      not named?(sources) ->
        unresolved("inspection needs a map of named models", bad_option())

      true ->
        inspect_sources(sources, opts, nil, nil)
    end
  end

  @doc """
  Requires a material gap of at least `:minimum` mm between two bodies.

  `sources` is a map of names to models, or an assembly whose members are
  addressed by path. Overlap fails even when `:minimum` is 0, using
  `:volume_tolerance` (default 1.0e-7 mm³). `:tolerance` defaults to 1.0e-6 mm
  to absorb floating-point error; it is not a manufacturing allowance.

      assert_clearance %{pin: pin, socket: socket}, :pin, :socket, minimum: 0.2
      assert_clearance assembly, "head/screw", :cover, minimum: 0.5
  """
  @spec assert_clearance(sources(), member(), member(), keyword()) :: Inspection.t()
  def assert_clearance(sources, a, b, opts),
    do: pair(sources, :clearance, a, b, opts)

  @doc """
  Requires one shape to lie entirely inside another.

  Measures the material outside: mm³ for solids, mm² for faces and mm for
  curves. `:tolerance` uses that unit and defaults to 1.0e-6. Sources are
  named as in `assert_clearance/4`.
  """
  @spec assert_contained(sources(), member(), member(), keyword()) :: Inspection.t()
  def assert_contained(sources, inner, outer, opts \\ []),
    do: pair(sources, :contained, inner, outer, opts)

  @doc """
  Requires a rigid motion to keep its distance from the named obstacles.

  Takes the options of `Smith.Inspection.travel/2` and returns its report.
  `:tolerance` defaults to 1.0e-6 mm. For joint travel, `against:` also accepts a
  single member name.

  The default adaptive method passes only if the whole path is bounded clear.
  Parts that slide in contact have no positive bound, so exclude the guide
  surface from `against:` or request `method: :sampled` and accept its coverage.
  """
  @spec assert_travel(Smith.Measure.source(), keyword()) :: map()
  def assert_travel(source, opts) do
    {source, opts} = motion(source, opts)

    case Inspection.travel(source, opts) do
      {:ok, %{status: :passed} = travel} ->
        travel

      {:ok, travel} ->
        fail(
          travel.status,
          Message.travel_title(travel),
          Message.travel(travel),
          Artifacts.travel(source, travel)
        )

      {:error, reason} ->
        unresolved("travel", reason)
    end
  end

  @doc """
  Requires a moving body to first touch one obstacle at `:expected` ± `:tolerance`.

  Takes the options of `Smith.Inspection.travel/2`, with exactly one obstacle in
  `against:` in any of its forms. Both values are progress along the path, in mm
  or degrees from its start, not a permitted gap. The whole possible contact
  window must fit. Returns the check.

  This locates a stop. It does not show that the stop holds: a grazing touch
  also counts as contact. Pair it with `assert_blocked/2` for retention.
  """
  @spec assert_first_contact(Smith.Measure.source(), keyword()) :: map()
  def assert_first_contact(source, opts) do
    {source, opts} = motion(source, opts, nil)
    {sources, moving, obstacle, opts} = contact_sources(source, opts)
    spec = {:first_contact, moving, obstacle, opts}

    case Inspection.run(sources, checks: [spec]) do
      {:ok, %{status: :passed, checks: [check]}} ->
        check

      {:ok, %{checks: [%{motion: _} = check]} = report} ->
        fail(
          check.status,
          Message.contact_title(check),
          Message.contact(check),
          Artifacts.contact(source, report, check)
        )

      {:ok, %{checks: [check]}} ->
        unresolved("first contact", check_reason(check))

      {:error, reason} ->
        unresolved("first contact", reason)
    end
  end

  @doc """
  Requires material in the way of a rigid motion.

  Use it for retention and free play: a latched lid should not be able to slide
  2 mm. Takes the options of `Smith.Inspection.travel/2` except `:minimum`, and
  passes once any inspected pose *after* the start overlaps an obstacle by more than
  `:volume_tolerance` (default 1.0e-7 mm³). One such pose is enough, because the
  body would have to pass through it. Touching is not blocking. A design that
  already overlaps by more than that at the start fails.

  `:method` defaults to `:sampled` and `:resolution` to 1/20 of the path. Coarse
  sampling can only miss an obstruction and fail, never pass wrongly.

  Returns the travel evidence with `kind: :blocked` and a `status` and `reason`
  that answer this question instead of the travel one. `first_interference` is
  the obstruction.

  This is a statement about rigid geometry along one path. It says nothing about
  flexing, breaking force or escape in another direction.

      # At most 0.5 mm of play once closed
      assert_blocked lid, joint: :lid_travel, offset: {0, 0.5}, against: [:latch]
  """
  @spec assert_blocked(Smith.Measure.source(), keyword()) :: map()
  def assert_blocked(source, opts) do
    {source, opts} = motion(source, opts)

    if Keyword.has_key?(opts, :minimum),
      do:
        unresolved(
          "minimum: belongs to assert_travel, not blocked travel",
          bad_option({:unknown, :minimum})
        )

    case Inspection.travel(source, sampling(opts)) do
      {:ok, travel} ->
        blocked = retention(travel)

        if blocked.status != :passed do
          title = Message.travel_title(blocked, "is blocked by")

          fail(
            blocked.status,
            title,
            Message.unblocked(blocked),
            Artifacts.travel(source, blocked)
          )
        end

        blocked

      {:error, reason} ->
        unresolved("blocked travel", reason)
    end
  end

  # Clear travel and retention are opposite questions, so a travel status would
  # contradict the assertion. One obstruction decides this one; its absence is
  # only known once the whole requested path was examined.
  defp retention(travel) do
    {status, reason} =
      case travel do
        %{first_interference: %{at: at}} when at > 0 -> {:passed, nil}
        %{first_interference: %{}} -> {:failed, :initial_interference}
        %{analysis: %{coverage: :inconclusive}} -> {:error, travel.reason}
        _ -> {:failed, :unobstructed}
      end

    Map.merge(travel, %{kind: :blocked, status: status, reason: reason})
  end

  @doc """
  Requires a declared sequence of joint movements to work.

  Takes the arguments of `Smith.Inspection.sequence/3` and returns its report.
  `:tolerance` defaults to 1.0e-6 mm and `:minimum` to 0. Every moving part is
  checked against every other part, so there is no list of obstacles to forget.

      motion =
        Smith.Motion.new()
        |> Smith.Motion.move([catch_travel: -2], name: "Press the catch")
        |> Smith.Motion.move([lid_travel: 74], name: "Slide the lid out")

      assert_sequence box, motion, minimum: 0.2, resolution: 0.25

  Parts that slide in contact need `contact: [lid: :shell]`. The message suggests
  it when a pair touches and nothing says whether it should.
  """
  @spec assert_sequence(Smith.Measure.source(), Smith.Motion.t(), keyword()) :: map()
  def assert_sequence(source, motion, opts) do
    {source, opts} = motion(source, opts)

    case Inspection.sequence(source, motion, Keyword.put_new(opts, :minimum, 0)) do
      {:ok, %{status: :passed} = report} ->
        report

      {:ok, report} ->
        {title, lines} = Message.sequence(report)
        fail(report.status, title, lines, Artifacts.sequence(source, report))

      {:error, reason} ->
        unresolved("motion sequence", reason)
    end
  end

  @doc """
  Requires a model or `Smith.Print` to pass its print profile checks.

  Takes the options of `Smith.Inspection.printability/2`. A pass covers those
  geometric rules and samples. It does not predict the slicer's output.
  """
  @spec assert_printability(Smith.Measure.source() | Smith.Print.t(), keyword()) :: Inspection.t()
  def assert_printability(source, opts \\ []) do
    case Inspection.printability(source, opts) do
      {:ok, report} -> verdict(report, "printability with profile #{report.profile.name}", nil)
      {:error, reason} -> unresolved("printability", reason)
    end
  end

  @doc """
  Requires a fit to hold across the variation of its dimensions.

  Takes the arguments of `Smith.Tolerance.analyze/3` and returns its report. The
  message names the worst design and estimates which nominal to change.

  The function you analyze is evaluated many times, so prefer arithmetic when the
  fit is a simple stack of dimensions. Add `model:`, a function from the same
  inputs to a recipe, an assembly or a map of named parts, to draw the nominal
  design beside the worst one when the requirement fails. It illustrates the
  result and is not part of the check.

      assert_tolerance [rail: {12, 0.1}, slot: {12.6, 0.15}],
                       &%{gap: (&1.slot - &1.rail) / 2},
                       assume: :worst_at_limits,
                       requirements: [gap: [minimum: 0.15]]
  """
  @spec assert_tolerance(Tolerance.inputs(), (map() -> term()), keyword()) :: Tolerance.t()
  def assert_tolerance(inputs, fun, opts) do
    {model, opts} = if Keyword.keyword?(opts), do: Keyword.pop(opts, :model), else: {nil, opts}

    case Tolerance.analyze(inputs, fun, opts) do
      {:ok, %{status: :passed} = report} ->
        report

      {:ok, report} ->
        {title, lines} = Message.tolerance(report)
        fail(report.status, title, lines, Artifacts.tolerance(report, model))

      {:error, reason} ->
        unresolved("tolerance analysis", reason)
    end
  end

  defp pair(sources, kind, a, b, opts) do
    title = Message.pair_title(kind, Message.name(a), Message.name(b))

    with true <- Keyword.keyword?(opts),
         {:ok, named, [a, b], whole} <- select(sources, [a, b]) do
      spec = {kind, a, b, Keyword.put_new(opts, :tolerance, 1.0e-6)}
      inspect_sources(named, [checks: [spec]], title, whole)
    else
      false -> unresolved(title, bad_option())
      {:error, reason} -> unresolved(title, reason)
    end
  end

  # An assembly supplies its members by path and is reviewed as a whole.
  defp select(source, paths) do
    if named?(source) do
      {:ok, source, paths, nil}
    else
      with {:ok, result} <- Geometry.inspection_result(source),
           %Assembly.Result{} <- result,
           {:ok, members} <-
             Geometry.collect(paths, fn path ->
               with {:ok, member} <- Assembly.fetch(result, path),
                    do: {:ok, {Message.name(path), member}}
             end) do
        {:ok, Map.new(members), Enum.map(members, &elem(&1, 0)), result}
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_assembly}
      end
    end
  end

  defp named?(sources), do: is_map(sources) and not is_struct(sources)

  defp inspect_sources(sources, opts, title, whole) do
    case Inspection.run(sources, opts) do
      {:ok, report} -> verdict(report, title, whole, Keyword.fetch!(opts, :checks))
      {:error, reason} -> unresolved(title || "inspection", reason)
    end
  end

  defp verdict(report, title, whole, specs \\ [])
  defp verdict(%{status: :passed} = report, _, _, _), do: report

  defp verdict(report, title, whole, specs) do
    {title, lines} = Message.run(report, title, specs)
    fail(report.status, title, lines, Artifacts.run(report, whole))
  end

  # Evaluate once: a failure needs the same snapshot for its review.
  defp motion(source, opts, tolerance \\ 1.0e-6) do
    if not Keyword.keyword?(opts), do: unresolved("options must be a keyword list", bad_option())
    repeated = List.first(Keyword.keys(opts) -- Enum.uniq(Keyword.keys(opts)))

    if repeated,
      do: unresolved("each option must be named once", bad_option({:duplicate, repeated}))

    against = opts[:against]
    opts = if tolerance, do: Keyword.put_new(opts, :tolerance, tolerance), else: opts
    single? = against != nil and (is_atom(against) or is_binary(against))
    {evaluate!(source), if(single?, do: Keyword.put(opts, :against, [against]), else: opts)}
  end

  # Free obstacles need names that cannot collide with the moving body.
  defp contact_sources(source, opts) do
    {against, opts} = Keyword.pop(opts, :against)
    joint? = Keyword.has_key?(opts, :joint)

    case against do
      [name] when joint? ->
        {%{"assembly" => source}, "assembly", name, opts}

      [obstacle] ->
        {%{"moving" => source, "obstacle" => obstacle}, "moving", "obstacle", opts}

      %{} when map_size(against) == 1 and not joint? and not is_struct(against) ->
        [{name, obstacle}] = Map.to_list(against)
        name = if name in [:moving, "moving"], do: "obstacle", else: name
        {%{"moving" => source, name => obstacle}, "moving", name, opts}

      _ ->
        unresolved("first contact: name exactly one obstacle", bad_option({:invalid, :against}))
    end
  end

  defp sampling(opts) do
    length = Enum.find_value([:distance, :angle, :offset], &extent(opts[&1]))
    opts = Keyword.put_new(opts, :method, :sampled)
    if length, do: Keyword.put_new(opts, :resolution, length / 20), else: opts
  end

  defp extent({a, b}) when is_number(a) and is_number(b) and a != b, do: abs(b - a)
  defp extent(n) when is_number(n) and n != 0, do: abs(n)
  defp extent(_), do: nil

  defp bad_option(option \\ nil), do: %Smith.Error{reason: :invalid_options, option: option}

  defp check_reason(%{option: option}), do: bad_option(option)
  defp check_reason(check), do: check.reason

  defp unresolved(title, reason), do: fail(:error, title, Message.reason(reason), nil)

  defp fail(status, title, lines, evidence) do
    headline =
      if status == :failed, do: "Requirement failed: ", else: "Requirement not established: "

    message =
      Enum.join(
        [headline <> title, Enum.map_join(lines, "\n", &("  " <> &1))] ++
          Artifacts.write(evidence, title),
        "\n\n"
      )

    {:current_stacktrace, trace} = Process.info(self(), :current_stacktrace)
    # Point at the test, not at this module.
    trace = Enum.drop_while(trace, fn {module, _, _, _} -> module in [Process, __MODULE__] end)
    :erlang.raise(:error, ExUnit.AssertionError.exception(message: message), trace)
  end
end
