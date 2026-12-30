defmodule Smith.Support do
  @moduledoc """
  Sacrificial solids in the finished model's world frame, in millimeters.

  Pass a recipe to `Smith.Print.support/2`, not to a finished-model boolean.
  For example, to support a ceiling at Z=12 with a wall parallel to Y:

      rib = Smith.Support.rib(from: {10, 20, 0}, to: {10, 20, 12},
        width: 8, thickness: 0.45, width_direction: {0, 1, 0}, contact_gap: 0.2)

  `:from` is the center of the base. `:to` is the intended contact point.
  A `:contact_gap` shortens the solid **only at the target**, along this
  axis. Use zero for full contact. For a narrow attachment, specify a
  smaller `:neck_width` and optionally `:neck_height` (default one layer).
  This replaces the last portion of the solid, never extends past the target,
  and requires zero gap. Width is centered along `:width_direction`, which
  must be perpendicular to the axis. The default projects world X onto the
  base plane (world Y near parallel). Thickness follows the other local axis.

  `:profile` defaults to PLA here; a print supplies its own profile where
  omitted. Supply a custom profile explicitly for dimensions below PLA limits.
  Footprint features must accommodate at least one extrusion and the profile's
  minimum feature. Layer dimensions must accommodate at least one layer.
  Coordinates and dimensions are limited to 1,000,000 mm in magnitude.
  These are geometric limits, not guarantees of contact, adhesion, layer
  alignment, break force, or access for removal.
  """
  alias Smith.{Geometry, Options, Plane, PrintProfile, Result}

  defstruct [:kind, :options]
  @type kind :: :rib | :post | :web | :membrane | :tab | :mouse_ear
  @type t :: %__MODULE__{kind: kind(), options: keyword()}
  @type recipe :: t() | {:error, term()}

  @span [:from, :to, :contact_gap, :neck_width, :neck_height, :profile]
  @wall @span ++ [:width, :thickness, :width_direction]
  @sheet [:at, :normal, :thickness, :profile]
  @options %{
    rib: @wall,
    post: [:diameter | @span],
    web: [:pillars | @wall],
    tab: @wall,
    membrane: [:width, :depth, :width_direction | @sheet],
    mouse_ear: [:diameter | @sheet]
  }
  @required %{
    rib: [:from, :to, :width],
    post: [:from, :to, :diameter],
    web: [:from, :to, :width],
    tab: [:from, :to, :width],
    membrane: [:at, :width, :depth],
    mouse_ear: [:at, :diameter]
  }

  @doc """
  A rectangular wall between `:from` and `:to`. Supply `:width`; `:thickness`
  defaults to one printable line. The gap defaults to the profile contact gap
  unless a neck is specified.
  """
  @spec rib(keyword()) :: recipe()
  def rib(opts), do: new(:rib, opts)

  @doc """
  A round post between `:from` and `:to` with the specified `:diameter`.
  Uses the same gap as `rib/1`; `:neck_width` is the tip diameter.
  """
  @spec post(keyword()) :: recipe()
  def post(opts), do: new(:post, opts)

  @doc """
  An open wall with a continuous cap. Same options as `rib/1`, plus
  `:pillars` (2–64, default 3). Square pillars of side `:thickness` are
  evenly spaced across `:width`. The cap is one pillar thickness high.
  Clear slots must fit a printable line and not exceed the profile bridge limit.
  """
  @spec web(keyword()) :: recipe()
  def web(opts), do: new(:web, opts)

  @doc """
  A retention strip between `:from` and `:to`. Like `rib/1`, but with
  `:thickness` defaulting to one layer and `:contact_gap` defaulting to 0.
  For a flat tab on the bed, place the axis half its thickness above the bed.
  """
  @spec tab(keyword()) :: recipe()
  def tab(opts), do: new(:tab, opts)

  @doc """
  A rectangular sacrificial sheet closing an opening. Supply base center
  `:at`, `:width` and `:depth`. `:thickness` (default one layer) extends along
  `:normal` (default +Z). `:width_direction` lies in the sheet plane.
  """
  @spec membrane(keyword()) :: recipe()
  def membrane(opts), do: new(:membrane, opts)

  @doc """
  A circular adhesion disk with base center `:at` and `:diameter`. The disk
  extends `:thickness` (default one layer) along `:normal` (default +Z).
  Use a tab to join it or trim it against the finished part before printing:
  print regions may touch but not occupy the same volume.
  """
  @spec mouse_ear(keyword()) :: recipe()
  def mouse_ear(opts), do: new(:mouse_ear, opts)

  @doc "Evaluates a recipe as a solid in world coordinates, without altering a finished model."
  @spec evaluate(recipe()) :: {:ok, Result.t()} | {:error, term()}
  def evaluate(%__MODULE__{kind: kind, options: opts}) do
    with {:ok, plan} <- dimensions(kind, opts) |> Options.label(:support),
         {:ok, body} <- section(plan, plan.width, plan.height),
         {:ok, body} <- slots(body, plan),
         {:ok, solid} <- neck(body, plan),
         {:ok, placed} <- Plane.place(solid, plan.frame),
         do: Geometry.snapshot(placed)
  end

  def evaluate({:error, _} = error), do: error
  def evaluate(_), do: {:error, :invalid_support}

  @doc """
  Proposes `:ribs` under failed regions in `:from` evidence from
  `Smith.Inspection.bridges/2`. Returns `{:ok, recipes}` for
  `Smith.Print.support/2`. Uses the report's profile and placement.
  Override `:contact_gap` or require a clear exit along `:removal_direction`.
  A gap is not a geometric anchor: a new inspection still sees the span.

  Spacing uses the maximum bridge length. The base must sit entirely on the
  bed or a supporting face. Nonrectangular slopes, insufficient room, partial
  footing, inconclusive coverage, changed revisions, interference, blocked
  removal and more than 128 ribs return tagged errors. Check the resulting
  print and toolpaths; the planner does not simulate deposition or breakage.
  """
  @spec generate(Smith.Measure.source(), keyword()) :: {:ok, [t()]} | {:error, term()}
  def generate(source, opts),
    do: source |> Smith.Support.Plan.generate(opts) |> Options.label(:support_generate)

  @doc """
  Checks straight-line extraction after detachment. Supply `:direction` and
  `:against` (one solid or a list) for a support recipe or solid. For a
  `Smith.Print`, use a zero-based `:support` index instead: the finished
  model and all other supports act as obstacles.

  Returns `{:ok, report}` with `:passed` or `:failed`, or a tagged error if
  the sweep cannot be constructed. `:interference_mm3` is the largest
  **swept** overlap volume for any obstacle, not an instantaneous overlap.
  `:volume_tolerance` defaults to 1.0e-7 mm³. Touching is allowed. This does
  not test break force, flex, friction or access for a removal tool.
  """
  @spec removal(t() | Smith.Measure.source() | Smith.Print.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def removal(body, opts),
    do: body |> Smith.Support.Removal.check(opts) |> Options.label(:support_removal)

  defp new(kind, opts) do
    with {:ok, _} <- dimensions(kind, opts) |> Options.label(:support),
         do: %__MODULE__{kind: kind, options: opts}
  end

  defp dimensions(kind, opts) do
    with {:ok, allowed} <- Map.fetch(@options, kind),
         :ok <- Options.check(opts, allowed, @required[kind]),
         p = Keyword.get_lazy(opts, :profile, fn -> PrintProfile.preset(:pla) end),
         :ok <- PrintProfile.check(p),
         line = max(p.minimum_feature, p.extrusion_width),
         round = kind in [:post, :mouse_ear],
         width = if(round, do: opts[:diameter], else: opts[:width]),
         :ok <- Options.ensure(fits?(width, line), if(round, do: :diameter, else: :width)),
         thickness = thickness(kind, opts, line, p.layer_height),
         :ok <-
           Options.ensure(
             fits?(thickness, if(kind == :tab, do: p.layer_height, else: line)),
             if(kind == :membrane, do: :depth, else: :thickness)
           ),
         {:ok, frame, length} <- extent(kind, opts, p),
         {:ok, neck_height} <- neck_height(opts, width, line, p.layer_height),
         height = length - neck_height,
         :ok <-
           Options.ensure(
             fits?(height, p.layer_height - 1.0e-9),
             cond do
               opts[:neck_height] != nil and fits?(length, p.layer_height) -> :neck_height
               Keyword.has_key?(opts, :to) -> :to
               true -> :thickness
             end
           ),
         pillars = Keyword.get(opts, :pillars, 3),
         :ok <-
           if(kind == :web, do: web(opts, pillars, width, thickness, height, line, p), else: :ok) do
      {:ok,
       %{
         frame: frame,
         kind: kind,
         round: round,
         width: width,
         thickness: thickness,
         height: height,
         neck_height: neck_height,
         neck_width: opts[:neck_width],
         pillars: pillars
       }}
    else
      :error -> {:error, :invalid_support}
      error -> error
    end
  end

  defp thickness(:membrane, opts, _, _), do: opts[:depth]
  defp thickness(:tab, opts, _, layer), do: Keyword.get(opts, :thickness, layer)

  defp thickness(kind, opts, line, _) when kind in [:rib, :web],
    do: Keyword.get(opts, :thickness, line)

  defp thickness(_, _, line, _), do: line

  defp extent(kind, opts, p) when kind in [:membrane, :mouse_ear] do
    height = Keyword.get(opts, :thickness, p.layer_height)

    with :ok <- Options.ensure(point?(opts[:at]), :at),
         :ok <- Options.ensure(fits?(height, p.layer_height), :thickness),
         {:ok, frame} <- frame(opts[:at], Keyword.get(opts, :normal, {0, 0, 1}), :normal, opts),
         do: {:ok, frame, height}
  end

  defp extent(kind, opts, p) do
    default = if kind == :tab or Keyword.has_key?(opts, :neck_width), do: 0, else: p.contact_gap
    gap = Keyword.get(opts, :contact_gap, default)

    with :ok <- Options.ensure(point?(opts[:from]), :from),
         :ok <- Options.ensure(point?(opts[:to]), :to),
         :ok <- Options.ensure(gap == 0 or fits?(gap, 1.0e-6), :contact_gap),
         :ok <-
           if(gap != 0 and Keyword.has_key?(opts, :neck_width),
             do: Options.conflict(:neck_width),
             else: :ok
           ),
         axis = Plane.sub(opts[:to], opts[:from]),
         length = Geometry.norm(axis),
         {:ok, frame} <- frame(opts[:from], axis, :to, opts),
         :ok <-
           Options.ensure(
             gap < length,
             if(Keyword.has_key?(opts, :contact_gap), do: :contact_gap, else: :to)
           ),
         do: {:ok, frame, length - gap}
  end

  defp frame(origin, axis, key, opts) do
    with {:ok, n} <- Options.value(Geometry.unit(axis), key) do
      default = if abs(elem(n, 0)) < 0.99, do: {1, 0, 0}, else: {0, 1, 0}

      with {:ok, u} <-
             opts
             |> Keyword.get(:width_direction, default)
             |> Geometry.unit()
             |> Options.value(:width_direction),
           :ok <-
             Options.ensure(
               not Keyword.has_key?(opts, :width_direction) or abs(Plane.dot(u, n)) < 1.0e-8,
               :width_direction
             ),
           do: Plane.frame(Plane.new(origin: origin, normal: n, x_direction: u))
    end
  end

  defp neck_height(opts, width, line, layer) do
    cond do
      Keyword.has_key?(opts, :neck_width) ->
        h = Keyword.get(opts, :neck_height, layer)

        with :ok <- Options.ensure(fits?(h, layer), :neck_height),
             :ok <-
               Options.ensure(
                 fits?(opts[:neck_width], line) and opts[:neck_width] < width - 1.0e-6,
                 :neck_width
               ),
             do: {:ok, h}

      Keyword.has_key?(opts, :neck_height) ->
        Options.missing(:neck_width)

      true ->
        {:ok, 0}
    end
  end

  # The cap across the top is as thick as a pillar.
  defp web(opts, n, width, t, height, line, p) do
    with :ok <- Options.ensure(n in 2..64, :pillars),
         :ok <- Options.ensure(t >= p.layer_height, :thickness),
         :ok <-
           Options.ensure(
             height - t >= p.layer_height - 1.0e-9,
             if(Keyword.has_key?(opts, :thickness), do: :thickness, else: :to)
           ) do
      gap = (width - n * t) / (n - 1)
      narrow = line > gap + 1.0e-9

      # Two pillars are the fewest, so then only a wider web helps.
      Options.ensure(
        not narrow and gap <= p.maximum_bridge + 1.0e-9,
        if(Keyword.has_key?(opts, :pillars) and not (narrow and n == 2),
          do: :pillars,
          else: :width
        )
      )
    end
  end

  defp fits?(x, minimum), do: is_number(x) and x >= minimum and x > 1.0e-6 and x <= 1_000_000

  defp point?({x, y, z}),
    do:
      is_number(x) and is_number(y) and is_number(z) and
        max(abs(x), max(abs(y), abs(z))) <= 1_000_000

  defp point?(_), do: false

  defp section(%{round: true}, width, height), do: OCEx.cylinder(width / 2, height)

  defp section(%{thickness: depth}, width, height) do
    with {:ok, box} <- OCEx.box(width, depth, height),
         do: OCEx.translate(box, {-width / 2, -depth / 2, 0})
  end

  defp slots(body, %{kind: :web, thickness: t, width: w, height: h, pillars: n}) do
    pitch = (w - t) / (n - 1)

    with {:ok, slot} <- OCEx.box(pitch - t, t, h - t),
         {:ok, tools} <-
           Geometry.collect(0..(n - 2), fn i ->
             OCEx.translate(slot, {-w / 2 + t + i * pitch, -t / 2, 0})
           end),
         do: OCEx.cut_many(body, tools)
  end

  defp slots(body, _), do: {:ok, body}

  defp neck(body, %{neck_height: 0}), do: {:ok, body}

  defp neck(body, plan) do
    with {:ok, tip} <- section(plan, plan.neck_width, plan.neck_height),
         {:ok, placed} <- OCEx.translate(tip, {0, 0, plan.height}),
         {:ok, fused} <- OCEx.fuse(body, placed),
         do: OCEx.clean(fused)
  end
end
