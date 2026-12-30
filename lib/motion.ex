defmodule Smith.Motion do
  @moduledoc """
  A declared sequence of joint movements: press the catch, slide the lid, lift the tray.

      motion =
        Smith.Motion.new()
        |> Smith.Motion.move([catch_travel: -2], name: "Press the catch")
        |> Smith.Motion.move([lid_travel: 74], name: "Slide the lid out")
        |> Smith.Motion.move([tray_lift: 30], name: "Lift the tray")

  Each `move/3` is one phase. A phase starts where the previous one ended and the
  first starts at the evaluated pose. `Smith.Inspection.sequence/3` then checks
  every part that moves against every other part, through every phase.

  ## Coordinates

  Targets are absolute joint coordinates in mm or degrees, not steps. Joints are
  named as in `Smith.Review` poses: by path for a joint with one coordinate
  (`:lid_travel`, `"door/hinge"`), and with a suffix for the others: `"pin.offset"`
  and `"pin.angle"` for a cylindrical joint, `"wrist.x"`, `"wrist.y"` and
  `"wrist.z"` for a ball joint. Coordinates you leave out keep their value.

  Coordinates in one move travel together, in proportion. Starting from zero,
  `move([crank: 360, slide: 5])` advances the slide 1 mm for every 72° of crank.
  Use separate moves for things that happen one after the other. Angles are not
  wrapped: 360 is a full turn from 0, not no motion.

  Smith checks the motion you declare. It does not find a path, work out which
  part drives another, or model force, flexing, friction or gravity.

  See [coordinated motion](motion.html) for complete examples.
  """
  alias Smith.{Assembly, Error, Geometry, Options}
  alias Smith.Assembly.Kinematics

  defstruct phases: []

  @type coordinate :: atom() | String.t() | [atom() | String.t()]
  @type targets :: keyword() | map() | [{coordinate(), number()}]
  @type pair :: {coordinate(), coordinate()}
  @opaque t :: %__MODULE__{phases: [map()]}

  @policies [:contact, :engage, :ignore]

  @doc "Starts an empty sequence at the evaluated pose of the assembly it is used with."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Adds a phase that moves joints to absolute coordinates.

  `targets` is a keyword list, a map or a list of `{coordinate, value}` pairs.
  Options:

    * `:name`: shown in reports and reviews. Defaults to "Phase 1" and so on.
    * `:contact`: pairs that may touch in this phase, such as a slide on its rail.
      They must still not overlap.
    * `:engage`: pairs that must be touching when the phase ends.
    * `:ignore`: pairs not to check in this phase, such as a snap hook that flexes.

  Pairs name parts or subassemblies: `contact: [lid: :shell]` or
  `contact: [{"door/leaf", :frame}]`. See `Smith.Inspection.sequence/3` for what
  each one means. Targets, limits and names are checked against the assembly there.
  """
  @spec move(t(), targets(), keyword()) :: t()
  def move(%__MODULE__{phases: phases} = motion, targets, opts \\ []) do
    phase = %{index: length(phases) + 1, targets: targets, opts: opts}
    %{motion | phases: phases ++ [phase]}
  end

  # Resolves every phase to absolute poses keyed by {joint, coordinate}.
  @doc false
  def resolve(%__MODULE__{phases: [_ | _] = phases}, kinematics) do
    with {:ok, phases} <- Geometry.collect(phases, &phase(&1, kinematics)),
         :ok <- unique(phases) do
      coordinates =
        for phase <- phases, {c, _} <- phase.targets, uniq: true, do: c

      start = Map.new(coordinates, &{{&1.joint, &1.coordinate}, &1.value})

      {phases, _} =
        Enum.map_reduce(phases, start, fn phase, from ->
          to = for {c, v} <- phase.targets, into: from, do: {{c.joint, c.coordinate}, v}
          {phase |> Map.delete(:targets) |> Map.merge(%{from: from, to: to}), to}
        end)

      {:ok, Enum.sort_by(coordinates, & &1.id), phases}
    end
  end

  def resolve(%__MODULE__{}, _), do: {:error, :empty_motion}
  def resolve(_, _), do: {:error, :invalid_motion}

  defp phase(%{index: index, targets: targets, opts: opts}, kinematics) do
    with :ok <- Options.check(opts, [{:name, &Options.text?/1} | @policies]),
         {:ok, [_ | _] = targets} <- targets(targets, kinematics),
         name = Keyword.get(opts, :name, "Phase #{index}") do
      policies = for key <- @policies, into: %{}, do: {key, Keyword.get(opts, key, [])}
      {:ok, %{index: index, name: String.trim(name), targets: targets, policies: policies}}
    else
      {:error, {coordinate, reason}} -> error(index, coordinate, reason)
      {:error, reason} -> error(index, nil, reason)
      _ -> error(index, nil, :invalid_options)
    end
  end

  # Coordinates with their new values, or `{:error, {coordinate, reason}}`.
  @doc false
  def targets(targets, kinematics) do
    with {:ok, targets} <- entries(targets),
         {:ok, targets} <- Geometry.collect(targets, &target(&1, kinematics)),
         :ok <- distinct(targets),
         do: {:ok, targets}
  end

  defp entries(targets) when is_list(targets) and length(targets) >= 0, do: {:ok, targets}

  defp entries(targets) when is_map(targets) and not is_struct(targets),
    do: {:ok, Map.to_list(targets)}

  defp entries(_), do: {:error, :invalid_options}

  defp target({name, value}, kinematics) do
    with true <- Options.number?(value),
         {:ok, coordinate} <- Kinematics.coordinate(kinematics, name) do
      case coordinate do
        %{id: id, limit: {low, high}} when value < low or value > high ->
          {:error, {id, :joint_limit}}

        _ ->
          {:ok, {coordinate, value}}
      end
    else
      false ->
        {:error, reason} = Options.invalid(name)
        {:error, {label(name), reason}}

      {:error, reason} ->
        {:error, {label(name), reason}}
    end
  end

  defp target(_, _), do: {:error, :invalid_options}

  # Two spellings of one joint would otherwise let the later value win.
  defp distinct(targets) do
    ids = Enum.map(targets, fn {c, _} -> c.id end)

    case ids -- Enum.uniq(ids) do
      [] -> :ok
      [id | _] -> {:error, {id, :duplicate_coordinate}}
    end
  end

  defp unique(phases) do
    if length(Enum.uniq_by(phases, & &1.name)) == length(phases),
      do: :ok,
      else: {:error, :duplicate_name}
  end

  defp label(name) do
    case Assembly.path_key(name) do
      path when path != nil -> path
      _ when is_atom(name) and name != nil -> to_string(name)
      _ -> if is_binary(name) and String.valid?(name), do: name, else: inspect(name)
    end
  end

  defp error(index, part, %Error{operation: nil} = error),
    do: {:error, %{error | operation: :move, step: index, part: part}}

  defp error(index, part, reason),
    do: {:error, %Error{operation: :move, step: index, part: part, reason: reason}}
end
