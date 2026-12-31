defmodule Smith.Inspection do
  @moduledoc """
  Named geometry snapshots, explicit checks, and reports for scripts and agents.

  `run/2` evaluates named sources once and records their revisions, bounds,
  validity, area, volume, and topology counts. Checks return measured values
  and tolerances; failed requirements are `:failed`, while missing geometry,
  invalid checks, and kernel failures are `:error`. Neither is a passing check.
  A successful `{:ok, report}` means the report was produced: inspect its status.

  Names describe snapshots you supply, not persistent face identities. Rebuild
  selections after edits. `topology/3` exposes bounded pages of geometry metadata
  without native resource handles. No renderer or Livebook is required.

  See [inspection and validation](inspection.html) for a complete script.
  """
  alias Smith.{Assembly, Geometry, Measure, Options, Result}
  alias Smith.Inspection.Rules
  import Smith.Geometry, only: [fetch: 2]

  defstruct [
    :status,
    :revision,
    :models,
    :checks,
    :profile,
    :placement,
    :layer_analysis,
    sources: %{},
    diagnostics: %{}
  ]

  @opaque t :: %__MODULE__{
            status: :passed | :failed | :error,
            revision: String.t(),
            profile: Smith.PrintProfile.t() | nil,
            placement: Smith.PrintPlacement.t() | nil,
            layer_analysis: map() | nil,
            models: map(),
            checks: [map()],
            sources: map(),
            diagnostics: map()
          }
  @type name :: atom() | String.t()
  @type check ::
          {:topology, name(), :solids | :faces | :edges | :vertices, keyword()}
          | {:bounds, name(), OCEx.bounds3(), keyword()}
          | {:contained | :clearance, name(), name(), keyword()}
          | {:travel, name(), name() | [Assembly.member_path()], keyword()}
          | {:first_contact, name(), Assembly.member_path(), keyword()}
          | {:measurement, name(), Measure.t(), keyword()}
          | {:wall_thickness | :feature_width | :overhang | :thickness, name(), keyword()}

  @doc """
  Inspects a nonempty map of named sources and evaluates ordered checks.

  `:checks` defaults to `[]`. With a `Smith.PrintProfile` in `:profile`,
  wall thickness, feature width and overhang checks inherit the corresponding
  limit and a numerical tolerance of 1.0e-6. Explicit limits take precedence.
  Without a profile the existing explicit limits and tolerances are required.

  To inspect a detail separately, supply `features: %{model_name => %{name => definition}}`
  and select `only: [name]` or `except: [name]` on one of those three checks.
  Use `{:added, before, target_revision}` for an additive operation, or
  `{:added, before, after_stage, target_revision}` for an intermediate addition.
  Other definitions include `{:region, name}`, `{:solid, reference}`,
  `{:bounds, {low, high}}` and `{:face, selector}`. An absent or ambiguous
  binding is a check error; names are not persistent topology identifiers.

  Supported checks:

    * `{:bounds, name, {low, high}, tolerance: mm}` — the model's native
      bounding box must stay inside that envelope, allowing the stated margin.
    * `{:contained, candidate, container, tolerance: amount}` — subtracts the
      container and measures excess volume (mm³), area (mm²), or length (mm),
      according to the candidate's highest dimension. The container must have
      solids. Empty candidates are an error, not vacuously contained.
    * `{:clearance, a, b, minimum: mm, tolerance: mm}` — minimum material
      distance, allowing the linear tolerance. Both inputs must contain solids.
      Positive interference volume also fails, using `volume_tolerance: mm3`
      (default 1.0e-7). Zero distance alone cannot distinguish contact from overlap.
    * `{:travel, moving, obstacles, opts}` — use `travel/2` with one named
      obstacle or a list of them. With `joint:`, `moving` names an assembly and the
      obstacles are member paths within it. `measured` is the smallest
      observed gap in mm; `travel_unit` identifies motion coordinates.
    * `{:first_contact, moving, obstacle, opts}` — require contact within
      `expected:` ± `tolerance:` in path units. The entire possible first
      contact window must fit. A missing stop or initial penetration fails;
      an ambiguous crossing is `:error`. Without a `resolution:` the path is
      divided into steps of half a positive tolerance. Sampled checks cover
      only their grid.
    * `{:topology, name, :solids | :faces | :edges | :vertices, expected: count}`
      — requires an exact topology count, useful for one solid or a connected
      section represented by one face. Counts are representation-dependent.
    * `{:measurement, name, measurement, expected: number, tolerance: number}`
      — compares a `Smith.Measure` to its target in the measurement's units.
      The measurement revision must match the named source.
    * `{:thickness, name, opts}` — check a local window as in `thickness/2`.
    * `{:wall_thickness, name, minimum: mm, tolerance: mm}` — estimates the
      narrowest material span along inward facet normals.
    * `{:feature_width, name, normal: vector, minimum: mm, tolerance: mm}` —
      estimates material spans in planes perpendicular to the given normal.
      Checks each material region separately so a flush inlay remains visible.
    * `{:overhang, name, build_direction: vector, maximum: degrees, tolerance: degrees}` —
      checks downward-facing slopes from 0° (vertical wall) to 90° (flat
      underside). To exempt contact, supply both `reference_point: {x,y,z}`
      and `contact_tolerance: mm`. All three facet vertices must be within that
      distance of the plane through the point perpendicular to the build direction.

  These last three checks sample tessellated solids and report the worst
  observation with its location, source revision and sampling resolution.
  Set `deflection: mm` (default 0.05, minimum 0.001) for tessellation and
  `subdivisions: n` (1–16, default 1) for n² initial width samples per eligible
  triangle. Fine details can fall between samples. Oblique hits with too
  little perpendicular depth can make a check inconclusive. See the
  [inspection guide](inspection.html) for the methods, limits and errors.

  Material parts report the union's measurements and an ordered list of
  named regions with their material IDs, colors and geometry revisions.
  Names normalize to strings; atom/string duplicates are rejected. Invalid
  options and source evaluation failures return `{:error, reason}`. Failures
  while executing a check are recorded with their reason in the report.
  Each check includes `elapsed_ms` to expose expensive validations.
  No defaults silently relax geometric requirements.
  """
  @spec run(%{name() => Measure.source()}, keyword()) :: {:ok, t()} | {:error, term()}
  def run(sources, opts \\ []), do: sources |> evaluate(opts) |> Options.label(:run)

  @doc false
  def evaluate(sources, opts) do
    with :ok <- if(is_map(sources) and map_size(sources) > 0, do: :ok, else: Options.malformed()),
         :ok <- Options.check(opts, [:features, :profile, checks: &Options.list?/1]),
         {:ok, pairs} <- Geometry.names(sources),
         {:ok, evaluated} <-
           Geometry.collect(pairs, fn {name, source} ->
             with {:ok, result} <- Geometry.inspection_result(source), do: {:ok, {name, result}}
           end),
         snapshots = Map.new(evaluated),
         {:ok, config} <- Rules.options(opts, snapshots),
         {:ok, summaries} <-
           Geometry.collect(evaluated, fn {name, result} ->
             with {:ok, summary} <- summary(result), do: {:ok, {name, summary}}
           end) do
      {checks, diagnostics} =
        Keyword.get(opts, :checks, [])
        |> Enum.with_index(1)
        |> Enum.map_reduce(%{}, fn {spec, index}, diagnostics ->
          {microseconds, outcome} = :timer.tc(fn -> inspect_check(spec, snapshots, config) end)

          case outcome do
            {:ok, value, geometry} ->
              {Map.merge(value, %{index: index, elapsed_ms: microseconds / 1000}),
               if(geometry, do: Map.put(diagnostics, index, geometry), else: diagnostics)}

            {:error, reason} ->
              failure =
                Map.merge(reason(reason), %{
                  index: index,
                  status: :error,
                  elapsed_ms: microseconds / 1000
                })

              {Map.merge(failure, error_context(spec, snapshots)), diagnostics}
          end
        end)

      status =
        cond do
          Enum.any?(checks, &(&1.status == :error)) -> :error
          Enum.any?(checks, &(&1.status == :failed)) -> :failed
          true -> :passed
        end

      revision =
        evaluated
        |> Enum.map(fn {n, r} -> {n, r.revision} end)
        |> :erlang.term_to_binary()
        |> Geometry.hash()

      {:ok,
       %__MODULE__{
         status: status,
         revision: revision,
         models: Map.new(summaries),
         profile: config.profile,
         checks: checks,
         sources: snapshots,
         diagnostics: diagnostics
       }}
    end
  end

  # The check itself is the context here, so keep its reason a plain atom.
  defp reason(%Smith.Error{step: nil, reason: :invalid_options, option: option}),
    do: %{reason: :invalid_options, option: option}

  defp reason(:invalid_options), do: %{reason: :invalid_options, option: nil}
  defp reason(reason), do: %{reason: reason}

  @doc """
  Checks the minimum observed material span in a model-space `within: {low, high}`
  window. Supply `:resolution` in mm and `:minimum` in mm. The window selects
  probes, not cut faces. Use `mode: :directional` with `:direction`, `:normal`
  for surface normals, or `:section` with a plane `:normal` for in-plane widths.

  `{:ok, report}` includes the measured span, `:point_a`, `:point_b`, sampling
  evidence and the model revision. A sampled pass is not a global minimum.
  Use `Smith.Measure.thickness_at/2` for one specific location.
  """
  @spec thickness(Measure.source(), keyword()) :: {:ok, map()} | {:error, term()}
  def thickness(source, opts),
    do: source |> Smith.Inspection.Thickness.inspect_source(opts) |> Options.label(:thickness)

  @doc """
  Checks one model or `Smith.Print` against its print profile (default PLA).

  `:checks` defaults to `[:wall_thickness, :feature_width, :floor_thickness,
  :bridges, :overhangs, :unsupported_islands]`. The first three inspect the
  finished model; floor thickness samples material intervals along the build
  direction, including ceilings. Layer checks share one `bridges/2` analysis
  of the printable geometry. A qualifying bridge never fails just because
  its underside is horizontal. Inspection errors are not passes.

  Supply `:features` as a map of names to `run/2` feature definitions.
  Use `{:wall_thickness, except: [:legend]}` or `{:feature_width, only: [:legend]}`
  for scoped checks, and `{:thickness, opts}` for a local `thickness/2` check.
  Placement and sampling options are as in `bridges/2`. One report can be
  inspected in `Smith.Review` or passed to `Smith.Support.generate/2`.
  """
  @spec printability(Measure.source() | Smith.Print.t(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def printability(source, opts \\ []),
    do: source |> Smith.Inspection.Printability.run(opts) |> Options.label(:printability)

  @doc """
  Compares build directions using `printability/2`. `:candidates` defaults to
  `[:top, :bottom, :front, :back, :left, :right]` (+Z, −Z, −Y, +Y, −X, +X).
  Each entry names the direction pointing away from the bed. Custom unit
  directions are accepted too. Supply neither rotation nor build direction.

  Entries include the report, bed contact, projected areas, height and
  maximum bridge span. Complete passing checks rank ahead of failures and
  incomplete results; then prefer less support, less unsupported area,
  greater bed contact and lower height. This does not predict print time.
  """
  @spec orientations(Measure.source() | Smith.Print.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def orientations(source, opts \\ []),
    do: source |> Smith.Inspection.Printability.orientations(opts) |> Options.label(:orientations)

  @doc """
  Inspects unsupported spans against `:profile` (default `Smith.PrintProfile.preset(:pla)`).

  Flat undersides are compared with material touching the underside and
  the preceding layer. A bridge needs at least `:bridge_anchor` mm of
  continuous support at each end across one common direction. The longest
  free span in that direction must fit `:maximum_bridge`. Partial bridges,
  cantilevers and unsupported islands are failures. Slopes are reported
  separately as overhangs. Measurements and lane endpoints use model
  coordinates even when `:build_direction` or `:print_rotation` is supplied.

  Uses export placement, defaulting to bed alignment unless `:print_offset`
  is supplied. To constrain bridge direction give `:directions`, a list of
  nonparallel vectors perpendicular to the build direction. `:resolution`
  defaults to extrusion width in mm, `:max_samples` to 100000 (up to
  1000000). `coverage: :complete` means the requested mesh analysis ran,
  not that a slicer will choose these paths. Incomplete coverage is an error
  in the report. Malformed options return a `Smith.Error`.
  """
  @spec bridges(Measure.source(), keyword()) :: {:ok, map()} | {:error, term()}
  def bridges(source, opts \\ []),
    do: source |> Smith.Inspection.Bridges.inspect_source(opts) |> Options.label(:bridges)

  @doc """
  Inspects rigid motion against the solids in `against:`.

  Give one source, a list, or a map of names. A list assigns names `"1"`, `"2"`,
  etc., and a single source is `"1"`. Sources are evaluated once.
  Mixed compounds with loose faces, edges or vertices return `:wrong_shape_type`.
  Compound solids are united before measurement so overlapping material counts once.

  Use `direction:` (normalized world vector) and positive `distance:` in mm,
  or `origin:`, `axis:` and signed `angle:` in degrees. `at` and travel lengths
  are positions on the path in those units, counted from the start, even for a
  clockwise turn.

  `resolution:` (required) is the finest step between poses in **mm**, given as how
  far any point of the body may move. For a turn, Smith converts it with the
  farthest corner of the body's bounding box. As for clearance, `minimum:` (default
  0 mm) allows the linear `tolerance:` (default 1.0e-6 mm); `volume_tolerance:`
  (default 1.0e-7 mm³) independently limits overlap.

  Alternatively, pass an assembly with `joint:` naming the source of a
  connection, `against:` with a stationary member's name or slash path, or a list
  of member paths, and one absolute
  range: `offset: {start, finish}` or `angle: {start, finish}`. Both ends
  must respect the limits (`:joint_limit`). Cylindrical movement preserves
  the other coordinate. Rigid, ball and wrong-coordinate requests return
  `:unsupported_joint_motion`. A nested path can be `:ambiguous_joint` if
  the same source controls connections at two levels. Installed descendants,
  dependent members and hardware references follow the motion; disabled
  branches are excluded. Obstacles cannot include moving members or overlap
  another selected subtree (`:moving_obstacle`, `:overlapping_obstacles`).

  `method: :adaptive` bounds the change in distance between poses, subject
  to native precision. It bisects uncertain intervals down to `resolution:`.
  `:continuous` means the whole path was bounded clear. A measured failure gives
  `status: :failed`, whatever else is undecided. Without one, unresolved intervals
  give `status: :error`, not a pass.
  `method: :sampled` checks only an evenly spaced grid including both ends,
  spacing at most `resolution:`. `max_evaluations:` (1–100000, default 10000)
  caps poses per obstacle. Running out is never a pass: `analysis.exhausted` is
  `true`, and the reason is `:evaluation_limit` unless a failure was measured first.

  `{:ok, travel}` includes `status`, per-name `obstacles`, and `analysis`.
  `minimum_clearance`, `maximum_interference` and interval maxima are observations,
  not exact extrema. `maximum_interference` is the largest overlap, including one
  within `volume_tolerance:`, or `nil` if no pose overlapped.
  `first_violation`, `first_contact` (within 1.0e-7 mm, including overlap)
  and `first_interference` give the first observed event or `nil`. Their `bracket`
  spans the previous and current observation. `compliant_travel` and
  `unobstructed_travel` end at the preceding sample for a violation and
  interference respectively, capped at any earlier unresolved interval
  for that condition. Without an observation or proof, the limit is `nil`.
  Earlier events can hide in unresolved intervals
  or between grid samples. `interference_intervals` groups consecutive
  interfering observations; it does not prove continuous engagement.

  Invalid options, invalid geometry and native failures return tagged errors.
  """
  @spec travel(Measure.source(), keyword()) :: {:ok, map()} | {:error, term()}
  def travel(source, opts),
    do: source |> Smith.Inspection.Travel.inspect_source(opts) |> Options.label(:travel)

  @doc """
  Measures the material gap to the body in `against:` without stating a requirement.

  Returns `:measured` (mm), the nearest points `:point_a` and `:point_b`,
  `:interference_mm3`, the `:bounds` of any overlap and both `:revisions`.
  Overlapping bodies measure 0.0 mm, as do bodies in contact: read the
  interference volume to tell them apart. A distance says nothing about how
  deep the parts intersect. Overlapping members within one input count once.
  Both inputs need solids, otherwise returns `:wrong_shape_type`.

      iex> peg = Smith.box(2, 2, 2)
      iex> wall = Smith.box(2, 2, 2, at: {2.5, 0, 0})
      iex> {:ok, gap} = Smith.Inspection.clearance(peg, against: wall)
      iex> {gap.measured, gap.interference_mm3}
      {0.5, 0.0}
  """
  @spec clearance(Measure.source(), against: Measure.source()) :: {:ok, map()} | {:error, term()}
  def clearance(source, opts),
    do: source |> Smith.Inspection.Clearance.query(opts) |> Options.label(:clearance)

  @doc """
  Inspects a proposed `Smith.pocket/3` in the original, uncut stock.

  Accepts the modeling options plus `travel/2` analysis settings: `minimum:`
  (default 0 mm), `tolerance:` (1.0e-6 mm), `resolution:` (0.1 mm),
  `method:`, `max_evaluations:` and `volume_tolerance:`. The motion and
  obstacle come from the proposed cut. `clearance:` sizes the cutter;
  `minimum:` specifies the required travel gap, independently of its design.

  `{:ok, report}` includes snapshots `result`, `envelope` and `removed`,
  `removed_revision`, `removed_volume_mm3`, `minimum_floor`, `minimum_wall` and `protected`
  (removed volume by name in mm³). A missing boundary has distance `nil`.
  `distance` and `direction` describe the common pull. `travel` contains
  a check against the remaining stock for each reference, keyed by string
  name or `"tool"` for a single shape. `minimum_clearance` is the smallest
  **observed** gap in mm. Check coverage before inferring a continuous fit.

  `status: :failed` lists known `violations` even when the modeling operation
  would reject the cut. Without a measured violation, inconclusive travel
  gives `:error`, not `:passed`. At zero clearance adaptive verification may
  be inconclusive. A sampled pass covers only the requested grid. Invalid
  inputs and cuts that cannot be built return `{:error, reason}`.
  """
  @spec pocket(Measure.source(), Smith.Model.t() | Result.t() | map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def pocket(stock, reference, opts \\ []),
    do:
      stock
      |> Smith.Inspection.Pocket.inspect_source(reference, opts)
      |> Options.label(:pocket)

  @doc """
  Replays a travel observation as evaluated `moving`, `obstacle` and
  `intersection` geometry, with its position `at` and `progress`.

  Use one of:

    * `at:` with an event: `:first_contact`, `:first_interference`, `:first_violation`,
      `:minimum_clearance` or `:maximum_interference`. An event that did not happen
      returns `{:error, :no_event}`.
    * `at:` with a position on the path, in mm or degrees from its start.
    * `progress:` from 0 to 1, a share of the path.

  `against:` selects one obstacle. It is required for a position or progress when
  there are several.
  """
  @spec travel_pose(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def travel_pose(travel, opts),
    do: travel |> Smith.Inspection.Travel.pose(opts) |> Options.label(:travel_pose)

  @doc """
  Inspects a declared `Smith.Motion` of several joints for collisions.

  In every phase, each installed part and hardware reference that moves relative
  to another is checked against it. Nothing has to be listed. Parts may move
  together: distances are measured between bodies that are both in motion.

      {:ok, report} =
        Smith.Inspection.sequence(box, motion, minimum: 0.2, resolution: 0.1)

  Options:

    * `:minimum` (default 0 mm), `:tolerance` (default 1.0e-6 mm) and
      `:volume_tolerance` (default 1.0e-7 mm³) are as in `travel/2`.
    * `:resolution` (required, mm), as in `travel/2`: the finest step between poses,
      given as how far two parts can move relative to each other. To prove a gap
      clear it must be at most twice the difference between that gap and `:minimum`.
    * `:max_evaluations`: total poses measured, default 10000.
    * `:contact` and `:ignore`: pairs for every phase, as in `Smith.Motion.move/3`,
      such as `contact: [lid: :shell]`.

  ## Pairs

  Each pair in a phase has a `policy`:

    * `:clear`, the default: must keep `:minimum`. Adaptive bounds cover the whole
      phase. Two parts in contact have no gap to bound, so they come out undecided.
    * `:contact`: may touch but not overlap. Checked at samples no farther apart
      than `:resolution`, so a thin obstacle between samples can be missed.
    * `:engage`: like `:contact`, and must be touching within `:tolerance` when the
      phase ends. Otherwise the pair fails with reason `:not_engaged`, also when
      neither part moves in that phase. Declare it per phase in `Smith.Motion.move/3`.
    * `:ignore`: not checked. Listed in the report with status `:unchecked`.

  ## Report

  `{:ok, report}` means that a report was produced. Read its `status`:

    * `:passed`: every checked pair met its policy.
    * `:failed`: at least one pair collided, came too close or did not engage.
      Other pairs, and the rest of the path, may still be undecided.
    * `:error`: no violation was found, but a pair is undecided. `reason` is
      `:inconclusive_travel`, `:evaluation_limit`, or `:no_moving_pairs` when there
      was nothing to check.

  `analysis.coverage` is `:continuous` when the whole motion was bounded,
  `:sampled` when a `:contact` or `:engage` pair passed on samples, and
  `:inconclusive` when part of it is undecided. `analysis.exhausted` says whether
  `:max_evaluations` ran out. `analysis.clearance_lower_bound` is
  the proven gap of all `:clear` pairs in mm.

  The report has the events of `travel/2`, or `nil`: `minimum_clearance`,
  `first_contact`, `first_violation`, `first_interference` and
  `maximum_interference`. The first two cover the `:clear` pairs, since the others are
  meant to touch. Events are what was **measured**, so a problem can begin slightly
  before its event. No `:clear` pair comes closer than
  `analysis.clearance_lower_bound`, and `minimum_clearance` is within `:resolution` of
  the true minimum unless `:max_evaluations` ran out. A pair that was `:not_engaged`
  has its gap under `end` in its check instead.

  Each event names its `models`, `phase`, `progress` from 0 to 1 within the phase, the
  `pose` of all coordinates, the `measured` gap, `interference_mm3` and the points in
  world coordinates. The coordinates of a phase can have different units, so there is
  no `at` as in a travel.

  `phases` holds the poses, status and `checks` of each phase. A phase in which no pair
  was checked has status `:unchecked` and coverage `:none`. A check settled by bounding
  boxes alone has no `minimum_clearance`. `unchecked` lists the pairs you left out in
  some phase (`:ignored`) and those that never move relative to each other (`:static`),
  with the `phases` concerned. A pass says nothing about them.

  Smith checks rigid parts along the path you declare. It does not search for a path,
  and it does not model forces, flexing, friction or gravity. A bad phase returns a
  `Smith.Error` with operation `:move`, the phase as `step` and the coordinate as
  `part`. Reasons include `:unknown_joint`, `:joint_limit`, `:ambiguous_coordinate`,
  `:unknown_part` and `:conflicting_pair`. Parts so far from the world origin (about
  50 m), or angles so large, that rounding could use up the margin of the bounds return
  `{:error, :numerical_failure}`.
  """
  @spec sequence(Measure.source(), Smith.Motion.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def sequence(assembly, motion, opts),
    do: assembly |> Smith.Inspection.Sequence.run(motion, opts) |> Options.label(:sequence)

  @doc """
  Returns every part of a `sequence/3` report at one moment of the motion.

  Use `at:` with an event of `travel_pose/2`, such as `at: :first_violation`, or
  `phase: 2, progress: 0.5` for a phase number and progress from 0 to 1. Returns
  `phase`, `progress`, the `pose` of the coordinates and `models`, a map of named
  results. Pass `models` to `run/2` or a renderer. An event that did not happen
  returns `{:error, :no_event}`. A report whose source has other parts or joints than
  the ones it inspected returns `{:error, :revision_mismatch}`.
  """
  @spec sequence_pose(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def sequence_pose(report, opts),
    do: report |> Smith.Inspection.Sequence.pose(opts) |> Options.label(:sequence_pose)

  @doc """
  Returns the common material at a `travel_pose/2` position for rendering.
  Takes the same options. A pose without overlap gives an empty intersection.
  """
  @spec interference(map(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def interference(travel, opts) do
    with {:ok, pose} <-
           travel |> Smith.Inspection.Travel.pose(opts) |> Options.label(:interference),
         do: {:ok, pose.intersection}
  end

  @doc """
  Returns a bounded page of face or edge metadata for a source snapshot.

  Options are `selector: :all`, `offset: 0`, and `limit: 20` (1–100).
  Returns revision, total matches, items, and `next_offset` (nil at the end).
  Items follow native topology order; offsets are meaningful only within the
  same revision. Each includes a zero-based index and geometry metadata.
  Refine selectors to keep inspection output small. Callback exceptions propagate.
  """
  @spec topology(Measure.source(), :faces | :edges, keyword()) :: {:ok, map()} | {:error, term()}
  def topology(source, kind, opts \\ []) do
    rules = [:selector, offset: &(is_integer(&1) and &1 >= 0), limit: &(&1 in 1..100)]

    with :ok <- if(kind in [:faces, :edges], do: :ok, else: Options.malformed()),
         :ok <- Options.check(opts, rules),
         offset = Keyword.get(opts, :offset, 0),
         limit = Keyword.get(opts, :limit, 20),
         {:ok, result} <- Geometry.result(source),
         {:ok, shapes} <-
           result.shape
           |> Smith.Selector.select(kind, Keyword.get(opts, :selector, :all))
           |> Options.value(:selector),
         {:ok, items} <-
           shapes
           |> Enum.slice(offset, limit)
           |> Enum.with_index(offset)
           |> Geometry.collect(fn {shape, index} ->
             with {:ok, info} <-
                    apply(OCEx, if(kind == :faces, do: :face_info, else: :edge_info), [shape]),
                  do: {:ok, Map.put(info, :index, index)}
           end) do
      {:ok,
       %{
         revision: result.revision,
         total: length(shapes),
         items: items,
         next_offset: if(offset + length(items) < length(shapes), do: offset + length(items))
       }}
    end
    |> Options.label(:topology)
  end

  @doc """
  Computes added and removed solid material between two stages.

  Returns `added` and `removed` as evaluated results, `added_revision`,
  `removed_revision`, both source revisions and both volumes in mm³.
  Empty differences are valid results with zero
  volume. Both stages must contain solids. Boolean comparison can be expensive
  for coincident spline surfaces; this performs actual geometry operations,
  not a bounding-box or mesh comparison.
  """
  @spec compare(Measure.source(), Measure.source()) :: {:ok, map()} | {:error, term()}
  def compare(before_source, after_source) do
    with {:ok, a} <- Geometry.result(before_source),
         {:ok, b} <- Geometry.result(after_source),
         :ok <- solids(a.shape),
         :ok <- solids(b.shape),
         {:ok, before} <- Smith.Boolean.merged(a.shape),
         {:ok, current} <- Smith.Boolean.merged(b.shape),
         {:ok, {added, _}} <- Smith.Boolean.cut(current, [before]),
         {:ok, {removed, _}} <- Smith.Boolean.cut(before, [current]),
         {:ok, added_result} <- Geometry.snapshot(added),
         {:ok, removed_result} <- Geometry.snapshot(removed),
         {:ok, av} <- OCEx.volume(added),
         {:ok, rv} <- OCEx.volume(removed) do
      {:ok,
       %{
         added: added_result,
         removed: removed_result,
         added_revision: added_result.revision,
         removed_revision: removed_result.revision,
         added_mm3: av,
         removed_mm3: rv,
         before_revision: a.revision,
         after_revision: b.revision
       }}
    end
  end

  @doc """
  Serializes a report as JSON without native handles or renderer dependencies.

  Includes schema version 1, millimeter units, status, source revisions, model
  summaries, and check outcomes. Coordinates become arrays. The report revision
  identifies its named geometry set, not its checks or artifact options.

  Also accepts a `travel/2` report. Its JSON has `"kind": "travel"` and omits
  the native snapshots needed by `travel_pose/2`. A `Smith.Tolerance` report has
  `"kind": "tolerance"` and lists its responses and errors with their inputs. A
  `sequence/3` report has `"kind": "sequence"` and omits the assembly.
  """
  @spec json(t() | Smith.Tolerance.t() | map()) :: {:ok, String.t()} | {:error, term()}
  def json(%__MODULE__{} = report) do
    data = %{
      schema_version: 1,
      units: "mm",
      status: report.status,
      revision: report.revision,
      models: report.models,
      checks: report.checks
    }

    data = if report.profile, do: Map.put(data, :profile, report.profile), else: data
    data = if report.placement, do: Map.put(data, :placement, report.placement), else: data
    {:ok, data |> Geometry.json() |> JSON.encode!()}
  end

  def json(%{motion: %{}, obstacles: %{}, analysis: %{}, status: _} = travel) do
    data =
      travel
      |> Map.delete(:sources)
      |> Map.merge(%{schema_version: 1, units: "mm", kind: Map.get(travel, :kind, :travel)})

    {:ok, data |> Geometry.json() |> JSON.encode!()}
  end

  def json(%Smith.Tolerance{} = report) do
    # A callback can return any term as its reason.
    errors =
      for %{reason: reason} = error <- report.errors do
        if is_atom(reason) or is_struct(reason, Smith.Error),
          do: error,
          else: %{error | reason: inspect(reason)}
      end

    data =
      Map.merge(%{report | errors: errors}, %{schema_version: 1, units: "mm", kind: "tolerance"})

    {:ok, data |> Geometry.json() |> JSON.encode!()}
  end

  def json(%{kind: :sequence, phases: _} = report) do
    data = report |> Map.delete(:source) |> Map.merge(%{schema_version: 1, units: "mm"})
    {:ok, data |> Geometry.json() |> JSON.encode!()}
  end

  def json(_), do: {:error, :invalid_argument}

  @doc """
  Writes a report and headless PNG views into a new directory beneath `root`.

  Options: `views: [:isometric]`, `width: 640`, `height: 480`, and
  `sections: []` (a list of `Smith.Plane` values). Each source receives each
  view. Sections are evaluated with `Smith.section/2` and rendered separately.
  Excess material from failed containment checks and the first observed
  interference in travel checks receive red diagnostic images. The JSON
  manifest links every artifact to its geometry revision.

  Returns `{:ok, %{directory: path, report: path, artifacts: list}}`.
  A unique subdirectory prevents a later run from overwriting an earlier
  report. On failure, no report.json is written, though partial images may
  remain. Model names never become filesystem paths. PNGs are tessellated
  observations. Report measurements use the BREP except for the three
  explicitly sampled checks documented in `run/2`.
  """
  @spec write(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def write(report, root, opts \\ [])

  def write(%__MODULE__{} = report, root, opts) when is_binary(root) do
    views? = &(Options.list?(&1) and Enum.all?(&1, fn view -> Smith.Render.view_plane(view) end))
    rules = [:width, :height, views: views?, sections: &Options.list?/1]

    with :ok <- Options.check(opts, rules),
         views = Keyword.get(opts, :views, [:isometric]),
         sections = Keyword.get(opts, :sections, []),
         directory =
           Path.join(
             root,
             report.revision <> "-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
           ),
         :ok <- File.mkdir_p(directory),
         {:ok, artifacts} <-
           write_images(report, directory, views, sections, Keyword.take(opts, [:width, :height])),
         {:ok, json} <- json(report),
         data = JSON.decode!(json) |> Map.put("artifacts", Geometry.json(artifacts)),
         path = Path.join(directory, "report.json"),
         :ok <- File.write(path, JSON.encode!(data)) do
      {:ok, %{directory: directory, report: path, artifacts: artifacts}}
    end
    |> Options.label(:inspection_write)
  end

  def write(_, _, _), do: {:error, :invalid_argument}

  defp write_images(report, directory, views, sections, opts) do
    jobs =
      Enum.sort(report.sources)
      |> Enum.flat_map(fn {name, result} ->
        Enum.map(views, &{name, result, {:view, &1}}) ++
          Enum.map(sections, &{name, result, {:section, &1}})
      end)

    jobs =
      jobs ++
        Enum.map(Enum.sort(report.diagnostics), fn {index, result} ->
          {"check-#{index}", result, {:diagnostic, :isometric}}
        end)

    jobs
    |> Enum.with_index(1)
    |> Geometry.collect(fn {{name, source, {kind, view}}, index} ->
      with {:ok, result} <-
             if(kind == :section,
               do: section(source, view),
               else: {:ok, source}
             ),
           file = "view-#{index}.png",
           {:ok, _} <-
             Smith.Render.save(
               result,
               Path.join(directory, file),
               opts ++
                 [
                   view: view,
                   color: if(kind == :diagnostic, do: {210, 55, 45}, else: {62, 153, 183})
                 ]
             ) do
        {:ok,
         %{
           model: name,
           kind: kind,
           view: view,
           source_revision: source.revision,
           geometry_revision: result.revision,
           path: file
         }}
      end
    end)
  end

  defp section(%Assembly.Result{} = assembly, view),
    do: section(%Result{shape: assembly.shape, revision: assembly.revision}, view)

  defp section(%Smith.Part.Result{} = part, view) do
    with {:ok, union} <- Geometry.snapshot(part.shape), do: section(union, view)
  end

  defp section(source, view),
    do: source |> Smith.from_result() |> Smith.section(view) |> Smith.evaluate()

  defp error_context({kind, name, _}, sources)
       when kind in [:wall_thickness, :feature_width, :overhang, :thickness] and
              (is_atom(name) or is_binary(name)) do
    model = to_string(name)
    context = if String.valid?(model), do: %{kind: kind, models: [model]}, else: %{kind: kind}

    case Map.fetch(sources, model) do
      {:ok, source} -> Map.put(context, :source_revision, source.revision)
      :error -> context
    end
  end

  defp error_context(_, _), do: %{}

  defp summary(%Smith.Part.Result{} = part) do
    with {:ok, summary} <- geometry_summary(part) do
      {:ok,
       Map.merge(summary, %{
         name: part.name,
         regions: Smith.Part.summary(part),
         volume_tolerance: part.volume_tolerance
       })}
    end
  end

  defp summary(%Assembly.Result{} = result), do: geometry_summary(result)
  defp summary(%Result{} = result), do: geometry_summary(result)

  defp geometry_summary(result) do
    with {:ok, valid} <- OCEx.valid?(result.shape),
         {:ok, volume} <- OCEx.volume(result.shape),
         {:ok, area} <- OCEx.area(result.shape),
         {:ok, counts} <-
           Geometry.collect([:solids, :faces, :edges, :vertices], fn kind ->
             with {:ok, items} <- apply(OCEx, kind, [result.shape]),
                  do: {:ok, {kind, length(items)}}
           end) do
      {:ok,
       %{
         revision: result.revision,
         valid: valid,
         volume_mm3: volume,
         area_mm2: area,
         bounds: bounds(result.shape),
         topology: Map.new(counts)
       }}
    end
  end

  defp bounds(shape) do
    case OCEx.bounds(shape) do
      {:ok, b} -> b
      {:error, :empty_shape} -> nil
    end
  end

  defp solids(shape) do
    case OCEx.solids(shape) do
      {:ok, [_ | _]} -> :ok
      {:ok, []} -> {:error, :wrong_shape_type}
      error -> error
    end
  end

  defp amount(shape, kind), do: apply(OCEx, kind, [shape])

  defp dimension(shape) do
    with {:ok, s} <- OCEx.solids(shape),
         {:ok, f} <- OCEx.faces(shape),
         {:ok, e} <- OCEx.edges(shape) do
      cond do
        s != [] -> {:ok, {:volume, :mm3}}
        f != [] -> {:ok, {:area, :mm2}}
        e != [] -> {:ok, {:length, :mm}}
        true -> {:error, :empty_shape}
      end
    end
  end

  defp tolerance(opts, extra \\ [], required \\ []) do
    with :ok <- Options.check(opts, [{:tolerance, &amount?/1} | extra], [:tolerance | required]),
         do: {:ok, opts[:tolerance]}
  end

  defp amount?(n), do: Options.nonnegative?(n)

  defp outcome(kind, names, measured, expected, tolerance, passed, extra),
    do:
      Map.merge(
        %{
          kind: kind,
          models: Enum.map(names, &to_string/1),
          measured: measured,
          expected: expected,
          tolerance: tolerance,
          status: if(passed, do: :passed, else: :failed)
        },
        extra
      )

  defp check({:topology, name, kind, opts}, sources)
       when kind in [:solids, :faces, :edges, :vertices] do
    with :ok <- Options.check(opts, [expected: &(is_integer(&1) and &1 >= 0)], [:expected]),
         {:ok, result} <- fetch(sources, name),
         {:ok, items} <- apply(OCEx, kind, [result.shape]) do
      {:ok,
       outcome(
         :topology,
         [name],
         length(items),
         opts[:expected],
         0,
         length(items) == opts[:expected],
         %{unit: :count, topology: kind}
       ), nil}
    end
  end

  defp check({kind, moving, against, opts}, sources) when kind in [:travel, :first_contact],
    do: Smith.Inspection.TravelCheck.check(kind, moving, against, opts, sources)

  defp check({:contained, a, b, opts}, sources) do
    with {:ok, tol} <- tolerance(opts),
         {:ok, a_result} <- fetch(sources, a),
         {:ok, b_result} <- fetch(sources, b),
         :ok <- solids(b_result.shape),
         {:ok, {kind, unit}} <- dimension(a_result.shape),
         {:ok, inner} <- Smith.Boolean.merged(a_result.shape),
         {:ok, outer} <- Smith.Boolean.merged(b_result.shape),
         {:ok, {outside, _}} <- Smith.Boolean.cut(inner, [outer]),
         {:ok, excess} <- amount(outside, kind),
         {:ok, diagnostic} <- Geometry.snapshot(outside) do
      value =
        outcome(:contained, [a, b], excess, 0, tol, excess <= tol, %{
          unit: unit,
          bounds: bounds(outside)
        })

      {:ok, value, if(excess > tol, do: diagnostic)}
    end
  end

  defp check({:clearance, a, b, opts}, sources) do
    rules = [minimum: &amount?/1, volume_tolerance: &amount?/1]

    with {:ok, tol} <- tolerance(opts, rules, [:minimum]),
         minimum = opts[:minimum],
         vt = Keyword.get(opts, :volume_tolerance, 1.0e-7),
         {:ok, a_result} <- fetch(sources, a),
         {:ok, b_result} <- fetch(sources, b),
         {:ok, distance, volume, _} <- Smith.Inspection.Clearance.between(a_result, b_result) do
      extra =
        Map.merge(distance, %{unit: :mm, interference_mm3: volume, volume_tolerance: vt})
        |> Map.delete(:distance)

      {:ok,
       outcome(
         :clearance,
         [a, b],
         distance.distance,
         minimum,
         tol,
         distance.distance + tol >= minimum and volume <= vt,
         extra
       ), nil}
    end
  end

  defp check({:bounds, name, {low, high}, opts}, sources) do
    with {:ok, tol} <- tolerance(opts),
         true <-
           Geometry.point?(low) and Geometry.point?(high) and
             Enum.all?(0..2, &(elem(low, &1) <= elem(high, &1))),
         {:ok, result} <- fetch(sources, name),
         {:ok, {a, b}} <- OCEx.bounds(result.shape) do
      excess =
        Enum.flat_map(0..2, fn i -> [elem(low, i) - elem(a, i), elem(b, i) - elem(high, i), 0] end)
        |> Enum.max()

      {:ok,
       outcome(:bounds, [name], {a, b}, {low, high}, tol, excess <= tol, %{
         unit: :mm,
         excess_mm: excess
       }), nil}
    else
      false -> {:error, :invalid_bounds}
      error -> error
    end
  end

  defp check({:measurement, name, %Measure{} = m, opts}, sources) do
    with {:ok, tol} <- tolerance(opts, [expected: &Options.number?/1], [:expected]),
         {:ok, result} <- fetch(sources, name),
         true <- result.revision == m.source_revision do
      {:ok,
       outcome(
         :measurement,
         [name],
         m.value,
         opts[:expected],
         tol,
         abs(m.value - opts[:expected]) <= tol,
         %{unit: m.unit, measurement: m}
       ), nil}
    else
      false -> {:error, :revision_mismatch}
      error -> error
    end
  end

  defp check({:thickness, name, opts}, sources) do
    with {:ok, result} <- fetch(sources, name),
         {:ok, check} <- Smith.Inspection.Thickness.inspect_source(result, opts) do
      {:ok, Map.put(check, :models, [to_string(name)]), nil}
    end
  end

  defp check(_, _), do: {:error, :invalid_check}

  defp inspect_check({kind, name, opts}, sources, config)
       when kind in [:wall_thickness, :feature_width, :overhang] do
    with {:ok, result} <- fetch(sources, name),
         {:ok, %{measured: measured} = extra, opts} <-
           Rules.measure(result, name, kind, opts, config) do
      tolerance = opts[:tolerance]

      target = if kind == :overhang, do: opts[:maximum], else: opts[:minimum]

      passed =
        cond do
          is_nil(measured) -> false
          kind == :overhang -> measured <= target + tolerance
          true -> measured + tolerance >= target
        end

      value = outcome(kind, [name], measured, target, tolerance, passed, extra)
      {:ok, sampled_status(value), nil}
    end
  rescue
    ArithmeticError -> {:error, :numerical_failure}
  end

  defp inspect_check(spec, sources, _), do: check(spec, sources)

  defp sampled_status(check) do
    status =
      cond do
        is_nil(check.measured) ->
          nil

        check.status == :failed ->
          :failed

        check.shortest_excluded &&
            check.shortest_excluded.depth_mm + check.tolerance < check.expected ->
          :inconclusive

        true ->
          :passed
      end

    case check.errors do
      [error | _] ->
        Map.merge(check, %{status: :error, reason: error.reason, measurement_status: status})

      [] when status == :inconclusive ->
        Map.merge(check, %{status: :error, reason: :inconclusive_width})

      [] ->
        check
    end
  end
end
