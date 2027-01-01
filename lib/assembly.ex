defmodule Smith.Assembly do
  @moduledoc """
  Named solid parts and reference geometry with explicit placement.

  An assembly is a deferred value. Add members with `part/4` and
  `reference/4`, then call `Smith.evaluate/1`. Equal member recipes are
  evaluated once per assembly evaluation; each member gets its own placement.
  Use `subassembly/4` to place another assembly and retain its members.
  Equal leaf recipes share one evaluation across the entire tree. There is
  no global cache. Named attachment frames and directed connections provide
  rigid, revolute, linear, cylindrical, and ball poses; closed linkages are not solved.

      iex> foot = Smith.box(10, 10, 4)
      iex> recipe =
      ...>   Smith.Assembly.new(:pair)
      ...>   |> Smith.Assembly.part(:left, foot)
      ...>   |> Smith.Assembly.part(:right, foot, position: {20, 0, 0})
      iex> {:ok, assembly} = Smith.evaluate(recipe)
      iex> {:ok, solids} = OCEx.solids(assembly.shape)
      iex> length(solids)
      2

  <div class="smith-doc-preview" data-preview="api-assembly-0" data-model="assembly" data-label="Pair assembly">
  <p>Interactive preview available in HexDocs.</p>
  </div>

  The evaluated compound contains installed manufactured parts, without
  fusing them. References and `installed: false` extras are available
  through `fetch/2` but excluded from that compound. All members must
  contain at least one solid.

  See [assemblies](assemblies.html) for print placement, separate part
  exports, metadata, and assembly reports. A `Smith.Part` with several
  materials can be a member too, as shown in
  [parts with several materials](assemblies.html#parts-with-several-materials).
  """
  alias Smith.{Error, Geometry, Model, Options, Part}
  alias Smith.Assembly.{Frame, Joint, Result}
  defstruct [:name, entries: [], joints: [], connections: []]

  @type t :: %__MODULE__{
          name: atom() | String.t(),
          entries: [map()],
          joints: [map()],
          connections: [map()]
        }

  @doc """
  Creates an empty named assembly recipe.

  Names are atoms or strings beginning with an ASCII letter or digit,
  followed by letters, digits, underscores, or hyphens. Validation occurs
  at evaluation. Add at least one installed part before evaluating;
  otherwise the result is `{:error, :no_installed_parts}`.
  """
  @spec new(atom() | String.t()) :: t()
  def new(name), do: %__MODULE__{name: name}

  @doc """
  Adds a named manufactured part to an assembly recipe.

  `recipe` is a `Smith.Model` or a `Smith.Part`. It must evaluate to geometry
  containing at least one solid. Multiple solids are allowed. Names follow `new/1`
  and must be unique across parts and references, after replacing underscores
  with hyphens. Names remain case-sensitive.

  A `Smith.Part` is one member, however many material regions it has. The regions
  share its placement, print options and offsets, and it exports as one 3MF.
  Its union counts for geometry checks, STL and STEP. The member evaluates to a
  `Smith.Part.Result`, and a failed region is named by its path, such as
  `"tile/cap"`.

  ## Options

    * `:position` — translation in the parent frame `{x, y, z}` in mm, default zero.
    * `:rotation` — `{axis_vector, degrees}` about the parent-frame origin,
      applied before `:position`. Default: no rotation.
    * `:installed` — default `true`. Set `false` for a printable extra
      excluded from the installed compound and assembly preview.
    * `:print` — keyword list controlling print placement, described below.
    * `:display_offset` — world offset for the exported preview mesh,
      default zero. Applied by `view/2` in display and exploded modes.
    * `:exploded_offset` — world offset stored in export metadata, default
      zero. Added to display placement by `view/2` in exploded mode.
      Rendering the assembly directly still shows installed geometry.

  Print placement starts from the **installed shape**. Within `:print`,
  `:rotation` uses `{axis_vector, degrees}` about world zero, followed by
  `:offset` (a world translation). Alternatively, `on_bed: true` centers
  the rotated bounds in XY and places minimum Z at zero. It cannot be
  combined with `:offset`. Defaults apply no print transform.

  Options are checked during evaluation; unknown or duplicate keys fail
  with a `Smith.Error` identifying this part. Print placement is applied
  only at export, so geometrically invalid print transforms can fail there.
  """
  @spec part(t(), atom() | String.t(), Model.t() | Part.t(), keyword()) :: t()
  def part(assembly, name, recipe, opts \\ []), do: add(assembly, :part, name, recipe, opts)

  @doc """
  Adds named reference geometry that is excluded from print output.

  Accepts the same names as `part/4` and a solid-containing `Smith.Model`,
  but only the `:position` and `:rotation` options. References are
  evaluated and can fail an assembly build. Retrieve one with `fetch/2`.

  References are absent from the installed compound and its Kino preview.
  When STEP is requested, export writes them into a separate
  `references-DO-NOT-PRINT.step`. They never enter the print pack.
  """
  @spec reference(t(), atom() | String.t(), Model.t(), keyword()) :: t()
  def reference(assembly, name, recipe, opts \\ []),
    do: add(assembly, :reference, name, recipe, opts)

  @doc """
  Adds a named instance of another assembly.

  Child positions and rotations are relative to this instance. Each child
  rotates before translating; the parent transform applies afterwards.
  The same subassembly can be reused under different names and placements.
  Names must be unique among siblings, including parts and references.

  Options are `:position`, `:rotation`, `:installed`,
  `:display_offset`, and `:exploded_offset`, with the defaults from
  `part/4`. Setting `installed: false` excludes the whole branch
  from the parent's installed shape; manufactured leaves still get print
  files. References remain references at every depth.

  Print options belong to leaf parts and operate on their final world shapes.
  Display and exploded offsets are world vectors: offsets at ancestor and
  leaf levels add without rotation. They affect export metadata, not geometry.
  Retrieve an instance or leaf with `fetch/2`; enumerate leaves with
  `members/1`. A subassembly must contain an installed manufactured part
  when evaluated on its own. Invalid recipes return `:invalid_subassembly`.
  """
  @spec subassembly(t(), atom() | String.t(), t(), keyword()) :: t()
  def subassembly(assembly, name, recipe, opts \\ []),
    do: add(assembly, :assembly, name, recipe, opts)

  @doc """
  Defines a named attachment frame on an immediate assembly member.

  Required `on:` names a part, reference, or subassembly at this level.
  `at:` is a `Smith.Plane` or `:xy`, `:xz`, or `:yz`;
  it defaults to `:xy`. The frame is in that member's original recipe
  coordinates, before its placement. Its normal is local Z and its X direction
  fixes rotational alignment. Names are unique in the assembly's joint namespace.

  Frames follow their members through placement and connections. Refer to a
  child assembly's joint with a path such as `[:module, :pin]`. Joint
  definitions and connections are validated when the assembly is evaluated.
  """
  @spec joint(t(), atom() | String.t(), keyword()) :: t()
  def joint(%__MODULE__{} = assembly, name, opts),
    do: %{assembly | joints: assembly.joints ++ [%{name: name, options: opts}]}

  @doc """
  Attaches one member to another in a single call.

  This is `joint/3` on both members and `connect/3` between them:

      iex> recipe =
      ...>   Smith.Assembly.new(:cabinet)
      ...>   |> Smith.Assembly.part(:case, Smith.box(40, 30, 20))
      ...>   |> Smith.Assembly.part(:door, Smith.box(1, 30, 20, at: {40.5, 0, 0}))
      ...>   |> Smith.Assembly.attach(:door,
      ...>     on: :case,
      ...>     at: Smith.Plane.new(normal: {0, 0, -1}, origin: {40.5, 0, 0}),
      ...>     kind: :revolute,
      ...>     limits: [angle: {0, 120}]
      ...>   )
      iex> {:ok, cabinet} = Smith.evaluate(recipe)
      iex> {:ok, open} = Smith.Assembly.pose(cabinet, door: 90)
      iex> [%{from: from, to: to, values: values}] = open.connections
      iex> {from, to, values}
      {"door", "door-mount", %{angle: 90}}

  `member` moves. It is a part, reference or subassembly at this level, and so is the
  member it is attached to.

  ## Options

    * `:on`: the member that `member` follows. Required.
    * `:at`: a `Smith.Plane` in the original coordinates of the `:on` member, or `:xy`,
      `:xz` or `:yz`. Its normal is the axis to turn about or slide along. Default `:xy`.
    * `:by`: the plane of `member` that comes to lie on `:at`, in the original
      coordinates of `member`. The default is `:at`, which leaves two parts that were
      drawn in place where they are.
    * `:kind`, `:angle`, `:offset`, `:angles` and `:limits`: the motion, as in
      `connect/3`. The default `:rigid` fixes the part.
    * `:name`: the name of the joint. Default: the member's name.

  `pose/2` and `Smith.Motion.move/3` use this name for the coordinate, or with a suffix
  such as `"door.angle"` if the kind has several. A rigid attachment has none.

  The joint on the other member is called `"<name>-mount"`. Both joints can be fetched
  and can carry other connections. A name that is taken returns `:duplicate_joint`.

  A member can have one connection, and it replaces the member's own `:position` and
  `:rotation`. For a joint inside a nested assembly, use `connect/3`.

  Mistakes are reported by `Smith.evaluate/1` as a `Smith.Error` with operation
  `:attach` and the member as `part`.
  """
  @spec attach(t(), atom() | String.t(), keyword()) :: t()
  def attach(%__MODULE__{} = assembly, member, opts) do
    # Evaluation expands it, so that mistakes surface there, like all others.
    attachment = %{attach: member, options: opts}

    %{
      assembly
      | joints: assembly.joints ++ [attachment],
        connections: assembly.connections ++ [attachment]
    }
  end

  @doc """
  Connects a moving attachment frame to a target frame.

  Use `attach/3` instead if neither joint exists yet.

  `source` and required `to:` are joint names or paths to joints in
  nested instances. The source's top-level member moves as a rigid unit,
  including all descendants, references, and extras. The target stays attached
  to its member. Matching frames align both normals and X directions; there
  is no implicit face-to-face reversal. Use opposing local planes when needed.
  The connection overrides the source member's initial placement.

  ## Motion options

  | `kind:` | Coordinates | Meaning |
  | --- | --- | --- |
  | `:rigid` (default) | none | Coincident frames |
  | `:revolute` | `angle:` | Rotation around target local Z, degrees |
  | `:linear` | `offset:` | Translation along target local Z, mm |
  | `:cylindrical` | `angle:`, `offset:` | Both motions |
  | `:ball` | `angles: {x, y, z}` | Rotations about fixed target X, then Y, then Z, degrees |

  All coordinates default to zero. Optional `limits:` supplies inclusive
  `{min, max}` pairs keyed by `:angle`/`:offset`, or by
  `:x`/`:y`/`:z` for a ball. Unspecified limits are unbounded.
  Out-of-range values return `:joint_limit`; they are not clamped.

  Each moving member may have one connection. Dependencies are resolved in
  target-first order, independent of declaration order. Self-connections,
  multiple connections for one member, and cycles fail explicitly. Connections
  inside a subassembly resolve before parent-level connections move that instance.
  This calculates a pose, not a physical simulation or general constraint solver;
  collisions, clearances, loads, and closed linkages are not solved.

  The coordinates given here are where the assembly starts. Use `pose/2` to move the
  evaluated assembly to others.
  """
  @spec connect(t(), member_path(), keyword()) :: t()
  def connect(%__MODULE__{} = assembly, source, opts),
    do: %{assembly | connections: assembly.connections ++ [%{from: source, options: opts}]}

  @doc """
  Returns a named joint's evaluated world frame and owning member path.

  Accepts a name, slash path, or list as in `fetch/2`. Nested lookup
  prefixes the owner path but leaves the world frame unchanged. Unknown joints
  return `{:error, :unknown_joint}`. The returned `Smith.Assembly.Joint`
  is a snapshot. `pose/2` returns an assembly with moved joints.
  """
  @spec fetch_joint(Result.t(), member_path()) :: {:ok, Joint.t()} | {:error, :unknown_joint}
  def fetch_joint(%Result{} = result, name), do: Joint.fetch(result, name)

  defp add(%__MODULE__{} = assembly, kind, name, recipe, opts),
    do: %{
      assembly
      | entries: assembly.entries ++ [%{name: name, kind: kind, recipe: recipe, options: opts}]
    }

  @doc """
  Returns a member in final world coordinates.

  Works for manufactured parts, uninstalled printable extras, and references.
  Atom and string names match after underscores become hyphens. Unknown
  names return `{:error, :unknown_part}`. Print and display transforms
  do not affect the fetched geometry.

  A subassembly returns a `Smith.Assembly.Result`; a leaf returns a
  `Smith.Result`, or a `Smith.Part.Result` if its recipe is a `Smith.Part`.
  The regions of that result are in world coordinates too.

  Use a list such as `[:left, :foot]` or a slash path such as `"left/foot"`
  to address descendants. Fetching from a returned subassembly uses paths
  relative to it, but its geometry remains in world coordinates. Empty paths
  and descent through a leaf return `:unknown_part`.
  Use `fetch_member/2` for the member's options and pose as well.

      iex> recipe =
      ...>   Smith.Assembly.new(:mount)
      ...>   |> Smith.Assembly.part(:left_foot, Smith.box(2, 3, 4),
      ...>     position: {10, 0, 0}
      ...>   )
      iex> {:ok, assembly} = Smith.evaluate(recipe)
      iex> {:ok, foot} = Smith.Assembly.fetch(assembly, "left-foot")
      iex> OCEx.bounds(foot.shape)
      {:ok, {{10.0, 0.0, 0.0}, {12.0, 3.0, 4.0}}}
      iex> Smith.Assembly.fetch(assembly, :missing)
      {:error, :unknown_part}

  <div class="smith-doc-preview" data-preview="api-assembly-1" data-model="foot" data-label="Fetched foot">
  <p>Interactive preview available in HexDocs.</p>
  </div>
  """
  @type member_path :: atom() | String.t() | [atom() | String.t()]
  @spec fetch(Result.t(), member_path()) ::
          {:ok, Smith.Result.t() | Part.Result.t() | Result.t()} | {:error, :unknown_part}
  def fetch(%Result{} = result, name), do: fetch_path(result, path(name))

  defp fetch_path(%Result{} = result, [name | rest]) do
    case Enum.find(result.entries, &(&1.key == name)) do
      nil -> {:error, :unknown_part}
      entry when rest == [] -> {:ok, entry.result}
      entry -> fetch_path(entry.result, rest)
    end
  end

  defp fetch_path(_, _), do: {:error, :unknown_part}

  @doc """
  Returns one member as `members/1` describes it: the geometry in `:result`, with
  its `:path`, `:key`, `:kind`, world `:pose`, `:options` and whether it is
  `:installed` and `:enabled`.

  Takes the paths of `fetch/2`, which returns the `:result` alone, and has the same
  errors. A subassembly can be fetched too. Its `:kind` is `:assembly`.

      iex> recipe =
      ...>   Smith.Assembly.new(:mount)
      ...>   |> Smith.Assembly.part(:foot, Smith.box(2, 3, 4), position: {10, 0, 0})
      iex> {:ok, assembly} = Smith.evaluate(recipe)
      iex> {:ok, foot} = Smith.Assembly.fetch_member(assembly, :foot)
      iex> {foot.kind, foot.installed, foot.pose.origin}
      {:part, true, {10, 0, 0}}
  """
  @spec fetch_member(Result.t(), member_path()) :: {:ok, map()} | {:error, :unknown_part}
  def fetch_member(%Result{} = result, name),
    do: find_member(result, path(name), [], true, {0, 0, 0}, {0, 0, 0})

  defp find_member(%Result{} = result, [name | rest], prefix, enabled, display, exploded) do
    case Enum.find(result.entries, &(&1.key == name)) do
      nil ->
        {:error, :unknown_part}

      entry ->
        member = member(entry, prefix, enabled, display, exploded)
        {display, exploded} = {member.options[:display_offset], member.options[:exploded_offset]}

        if rest == [],
          do: {:ok, member},
          else: find_member(entry.result, rest, member.path, member.enabled, display, exploded)
    end
  end

  defp find_member(_, _, _, _, _, _), do: {:error, :unknown_part}

  @doc """
  Moves the joints of an evaluated assembly to new coordinates.

  `targets` is a keyword list, a map or a list of `{coordinate, value}` pairs.
  Coordinates are named as in `Smith.Motion.move/3`: by joint for a joint with one
  coordinate, and with a suffix otherwise, such as `"pin.offset"` or `"wrist.x"`.
  Values are absolute, in mm or degrees, and must respect the joint's limits. Joints
  you leave out keep their coordinates.

      iex> plane = Smith.Plane.yz()
      iex> recipe =
      ...>   Smith.Assembly.new(:slide)
      ...>   |> Smith.Assembly.part(:rail, Smith.box(20, 2, 2))
      ...>   |> Smith.Assembly.part(:cart, Smith.box(4, 2, 2, at: {0, 0, 2}))
      ...>   |> Smith.Assembly.joint(:start, on: :rail, at: plane)
      ...>   |> Smith.Assembly.joint(:drive, on: :cart, at: plane)
      ...>   |> Smith.Assembly.connect(:drive, to: :start, kind: :linear, limits: [offset: {0, 16}])
      iex> {:ok, slide} = Smith.evaluate(recipe)
      iex> {:ok, moved} = Smith.Assembly.pose(slide, drive: 10)
      iex> {:ok, cart} = Smith.Assembly.fetch(moved, :cart)
      iex> OCEx.bounds(cart.shape)
      {:ok, {{10.0, 0.0, 2.0}, {14.0, 2.0, 4.0}}}
      iex> {:error, error} = Smith.Assembly.pose(slide, drive: 17)
      iex> {error.part, error.reason}
      {"drive", :joint_limit}

  Returns a new `Smith.Assembly.Result` and leaves the original alone. No recipe is
  evaluated: the parts keep the shapes they have, so this is the quick way to try
  many poses of one design. Everything that rides on a joint follows it, including
  references, printable extras, attachment frames and further joints.

  The geometry is that of a recipe with these coordinates, within floating-point
  rounding. The revision covers the exact numbers, so it can differ from that of the
  recipe. An assembly that was edited after evaluation returns `:revision_mismatch`.

  Errors are a `Smith.Error` with operation `:pose` and the coordinate as `part`,
  with the reasons of a `Smith.Motion`, such as `:unknown_joint`, `:joint_limit` or
  `:ambiguous_coordinate`. A pose is not checked for collisions; use
  `Smith.Inspection.sequence/3` for the way there, or `Smith.Inspection.run/2` for
  the pose itself. The `pose` of a sequence event can be given as `targets`.
  """
  @spec pose(Result.t(), Smith.Motion.targets()) :: {:ok, Result.t()} | {:error, term()}
  def pose(%Result{} = result, targets), do: Smith.Assembly.Pose.run(result, targets)
  def pose(_, _), do: {:error, :invalid_argument}

  @doc """
  Lists all leaf members in depth-first insertion order.

  Returns `{:ok, members}`. Each map contains normalized `:path`
  segments, a slash-separated `:key`, the original leaf `:name`,
  `:kind` (`:part` or `:reference`), its world-space `:result`,
  `:options`, and effective `:installed`. A manufactured leaf is
  installed only if it and all its ancestor instances are installed;
  references are never installed manufactured geometry. `:enabled` also
  includes references whose ancestor instances are installed.

  The `:result` of a `Smith.Part` is a `Smith.Part.Result`. Its `:regions` have the
  name, material and placed geometry of each region, so this is the place to read
  which material goes where. Compare materials by ID, since two may share a color.

  Options include accumulated world display/exploded offsets and effective
  installed status. Print options are unchanged. This is the same leaf view
  used by assembly export. Neither enumeration nor lookup evaluates recipes.
  """
  @spec members(Result.t()) :: {:ok, [map()]}
  def members(%Result{} = result), do: {:ok, leaves(result, [], true, {0, 0, 0}, {0, 0, 0})}

  @doc """
  Builds a geometry snapshot of an evaluated assembly for inspection.

  Returns `{:ok, %Smith.Result{}}`, suitable for `Smith.Kino.render/2`.
  The mode selects which manufactured parts and offsets to show:

    * `:installed` (default) reuses the installed shape and its revision.
    * `:display` includes all manufactured leaves, including uninstalled
      extras, and applies their accumulated `:display_offset`.
    * `:exploded` adds accumulated `:exploded_offset` to the display offset.

  Nested placement and joint connections have already been resolved. Offsets
  are world vectors; parent and leaf offsets add without rotation. References
  are excluded in all modes. Fetch a reference with `fetch/2` to inspect it.

  This does not reevaluate recipes or apply print transforms. It preserves the
  assembly and returns an unfused snapshot with a matching BREP revision. Export
  the original assembly to retain part names, separate files, and print placement;
  the view is only a combined shape, without assembly metadata or materials.
  `Smith.Review.export/2` shows the same layouts in the colors of the materials.

  Revision and native geometry failures return tagged errors. An unsupported
  mode returns a `Smith.Error` with reason `:invalid_options`; an unevaluated input returns
  `:invalid_argument`.
  """
  @spec view(Result.t(), :installed | :display | :exploded) ::
          {:ok, Smith.Result.t()} | {:error, term()}
  def view(result, mode \\ :installed)

  def view(%Result{} = result, mode) when mode in [:installed, :display, :exploded] do
    with :ok <- validate_result(result), do: view_shape(result, mode)
  end

  def view(%Result{}, _), do: Options.label(Options.malformed(), :view)
  def view(_, _), do: {:error, :invalid_argument}

  defp view_shape(result, :installed),
    do: {:ok, %Smith.Result{shape: result.shape, revision: result.revision}}

  defp view_shape(result, mode) do
    {:ok, members} = members(result)

    members
    |> Enum.filter(&(&1.kind == :part))
    |> Enum.reduce_while({:ok, []}, fn member, {:ok, shapes} ->
      display = Keyword.fetch!(member.options, :display_offset)
      exploded = Keyword.fetch!(member.options, :exploded_offset)
      offset = if mode == :exploded, do: Smith.Plane.add(display, exploded), else: display

      case OCEx.translate(member.result.shape, offset) do
        {:ok, shape} -> {:cont, {:ok, [shape | shapes]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, shapes} ->
        with {:ok, shape} <- OCEx.compound(Enum.reverse(shapes)),
             {:ok, brep} <- OCEx.to_brep(shape),
             do: {:ok, %Smith.Result{shape: shape, revision: hash(brep)}}

      error ->
        error
    end
  end

  # The installed members as colored layers, or nil if none of them has materials.
  @doc false
  def layers(%Result{} = result, color) do
    installed = installed(result)

    if Enum.any?(installed, &is_struct(&1.result, Part.Result)) do
      Enum.flat_map(installed, fn
        %{result: %Part.Result{} = part} -> Part.layers(part)
        %{result: result} -> [{result, color}]
      end)
    end
  end

  # The regions behind those layers. The revision of an assembly covers geometry
  # alone, so this also tells apart two that differ only in their materials.
  @doc false
  def regions(%Result{} = result) do
    for %{key: key, result: %Part.Result{} = part} <- installed(result),
        region <- Part.summary(part),
        do: Map.put(region, :part, key)
  end

  defp installed(result) do
    {:ok, members} = members(result)
    Enum.filter(members, & &1.installed)
  end

  defp leaves(result, prefix, enabled, display, exploded) do
    Enum.flat_map(result.entries, fn entry ->
      member = member(entry, prefix, enabled, display, exploded)
      {display, exploded} = {member.options[:display_offset], member.options[:exploded_offset]}

      if entry.kind == :assembly,
        do: leaves(entry.result, member.path, member.enabled, display, exploded),
        else: [member]
    end)
  end

  # An entry with the options and offsets of its ancestors taken into account.
  defp member(entry, prefix, enabled, display, exploded) do
    path = prefix ++ [entry.key]
    offset = &Smith.Plane.add(&1, Keyword.get(entry.options, &2, {0, 0, 0}))
    enabled = enabled and Keyword.get(entry.options, :installed, true)
    installed = enabled and entry.kind != :reference

    options =
      entry.options
      |> Keyword.put(:installed, installed)
      |> Keyword.put(:display_offset, offset.(display, :display_offset))
      |> Keyword.put(:exploded_offset, offset.(exploded, :exploded_offset))

    Map.merge(entry, %{
      path: path,
      key: Enum.join(path, "/"),
      enabled: enabled,
      installed: installed,
      options: options
    })
  end

  @doc false
  def evaluate(%__MODULE__{} = assembly) do
    case evaluate_cached(assembly, %{}) do
      {:ok, result, _cache} -> {:ok, result}
      error -> error
    end
  end

  defp build(%__MODULE__{} = assembly, cache) do
    with true <- valid_name?(assembly.name),
         :ok <- validate_entries(assembly.entries),
         {:ok, entries, cache} <- evaluate_entries(assembly.entries, cache),
         {:ok, entries, joints, connections} <-
           Joint.resolve(entries, assembly.joints, assembly.connections, &move_entry/2),
         {:ok, result} <- rebuild(assembly.name, entries, joints, connections) do
      {:ok, result, cache}
    else
      false -> {:error, :invalid_assembly_name}
      error -> error
    end
  end

  defp build(recipe, cache) do
    with {:ok, result} <- Smith.evaluate(recipe), do: {:ok, result, cache}
  end

  # One level of a result, from members that are already in place.
  @doc false
  def rebuild(name, entries, joints, connections) do
    with {:ok, result} <- collect(name, entries) do
      result = %{result | joints: joints, connections: connections}
      {:ok, %{result | configuration: Result.configuration(result)}}
    end
  end

  @doc false
  def validate_result(%Result{} = result) do
    with true <- result.configuration == Result.configuration(result),
         :ok <- check_revisions(result.entries),
         {:ok, rebuilt} <- collect(result.name, result.entries),
         {:ok, brep} <- OCEx.to_brep(result.shape),
         true <- rebuilt.revision == result.revision and hash(brep) == result.revision do
      :ok
    else
      false -> {:error, :revision_mismatch}
      error -> error
    end
  end

  defp check_revisions(entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case check_result(entry.result) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_result(%Result{} = result), do: validate_result(result)
  defp check_result(result), do: with({:ok, _} <- Geometry.result(result), do: :ok)

  defp validate_entries(entries) do
    Enum.reduce_while(entries, {:ok, MapSet.new()}, fn entry, {:ok, names} ->
      reason =
        cond do
          not valid_name?(entry.name) ->
            :invalid_part_name

          MapSet.member?(names, key(entry.name)) ->
            :duplicate_part

          entry.kind == :assembly and not match?(%__MODULE__{}, entry.recipe) ->
            :invalid_subassembly

          entry.kind != :assembly and not leaf?(entry) ->
            :invalid_part_model

          true ->
            with :ok <- check_options(entry.kind, entry.options), do: nil
        end

      case reason do
        nil -> {:cont, {:ok, MapSet.put(names, key(entry.name))}}
        {:error, error} -> {:halt, {:error, %{error | operation: :assembly, part: entry.name}}}
        reason -> {:halt, failure(entry.name, reason)}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  # References are never printed, so they have no use for materials.
  defp leaf?(%{recipe: %Model{}}), do: true
  defp leaf?(%{kind: kind, recipe: recipe}), do: kind == :part and is_struct(recipe, Part)

  defp evaluate_entries(entries, cache) do
    Enum.reduce_while(entries, {:ok, [], cache}, fn entry, {:ok, results, cache} ->
      with {:ok, base, cache} <- evaluate_cached(entry.recipe, cache),
           {:ok, result} <- place(base, entry.options),
           {:ok, solids} when solids != [] <- OCEx.solids(result.shape) do
        evaluated =
          entry
          |> Map.delete(:recipe)
          |> Map.merge(%{
            key: key(entry.name),
            result: result,
            pose: Frame.placement(entry.options)
          })

        # All instances of a leaf share one unplaced shape, even after joint solving.
        evaluated =
          if entry.kind == :assembly, do: evaluated, else: Map.put(evaluated, :local, base)

        {:cont, {:ok, [evaluated | results], cache}}
      else
        {:error, %Error{} = error} ->
          # The name may be what is wrong, and then it need not be a string.
          part =
            if error.part,
              do: key(entry.name) <> "/" <> (key(error.part) || inspect(error.part)),
              else: entry.name

          {:halt, {:error, %{error | part: part}}}

        {:error, {:region, name, reason}} ->
          part = key(entry.name) <> "/" <> key(name)
          {:halt, {:error, region_failure(part, reason)}}

        {:error, reason} ->
          {:halt, failure(entry.name, reason)}

        {:ok, []} ->
          {:halt, failure(entry.name, :no_solids)}
      end
    end)
    |> case do
      {:ok, entries, cache} -> {:ok, Enum.reverse(entries), cache}
      error -> error
    end
  end

  # A failed recipe keeps the operation and step that failed.
  defp region_failure(part, %Error{} = error), do: %{error | part: part}
  defp region_failure(part, reason), do: %Error{part: part, operation: :region, reason: reason}

  defp evaluate_cached(recipe, cache) do
    case Map.fetch(cache, recipe) do
      {:ok, result} ->
        {:ok, result, cache}

      :error ->
        with {:ok, result, cache} <- build(recipe, cache),
             do: {:ok, result, Map.put(cache, recipe, result)}
    end
  end

  defp move_entry(entry, frame) do
    with {:ok, result} <- place(entry.result, Frame.options(frame)),
         do: {:ok, %{entry | result: result, pose: Frame.compose(frame, entry.pose)}}
  end

  defp place(%Result{} = result, opts) do
    frame = Frame.placement(opts)

    Enum.reduce_while(result.entries, {:ok, []}, fn entry, {:ok, entries} ->
      case place(entry.result, opts) do
        {:ok, child} ->
          {:cont,
           {:ok, [%{entry | result: child, pose: Frame.compose(frame, entry.pose)} | entries]}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} ->
        joints = Joint.placed(result.joints, frame)
        rebuild(result.name, Enum.reverse(entries), joints, result.connections)

      error ->
        error
    end
  end

  defp place(result, opts) do
    if Keyword.has_key?(opts, :rotation) or Keyword.has_key?(opts, :position) do
      Geometry.transform(result, fn shape ->
        with {:ok, shape} <- rotate(shape, opts[:rotation]),
             do: OCEx.translate(shape, Keyword.get(opts, :position, {0, 0, 0}))
      end)
    else
      {:ok, result}
    end
  end

  defp collect(name, entries) do
    shapes =
      for entry <- entries,
          entry.kind in [:part, :assembly],
          Keyword.get(entry.options, :installed, true),
          do: entry.result.shape

    if shapes == [] do
      {:error, :no_installed_parts}
    else
      # OCEx checks the validity of every shape it returns.
      with {:ok, shape} <- OCEx.compound(shapes),
           {:ok, brep} <- OCEx.to_brep(shape),
           do:
             {:ok,
              %Result{
                name: name,
                entries: Enum.map(entries, &bind_instance/1),
                shape: shape,
                revision: hash(brep)
              }}
    end
  end

  defp bind_instance(%{kind: :assembly} = entry), do: entry

  defp bind_instance(entry) do
    # The BREP revision covers the placed shape, not the local mesh or its transform.
    Map.put(entry, :instance, {entry.local, entry.pose, entry.result})
  end

  defp check_options(kind, opts) do
    placement = [position: &vector?/1, rotation: &rotation?/1]

    manufactured = [
      installed: &is_boolean/1,
      display_offset: &vector?/1,
      exploded_offset: &vector?/1
    ]

    rules =
      case kind do
        :part -> [:print | placement ++ manufactured]
        :assembly -> placement ++ manufactured
        :reference -> placement
      end

    with :ok <- Options.check(opts, rules), do: check_print(Keyword.get(opts, :print, []))
  end

  defp check_print(opts) do
    rules = [rotation: &rotation?/1, offset: &vector?/1, on_bed: &is_boolean/1]

    with :ok <- Options.ensure(Keyword.keyword?(opts), :print),
         :ok <- Options.check(opts, rules) do
      if opts[:on_bed] == true and Keyword.has_key?(opts, :offset),
        do: Options.conflict(:offset),
        else: :ok
    end
  end

  defp vector?(value), do: Options.point?(value)
  defp rotation?(nil), do: true

  defp rotation?({{x, y, z} = axis, degrees}),
    do: vector?(axis) and Options.number?(degrees) and x * x + y * y + z * z > 0

  defp rotation?(_), do: false
  defp rotate(shape, nil), do: {:ok, shape}
  defp rotate(shape, {axis, degrees}), do: OCEx.rotate(shape, {0, 0, 0}, axis, degrees)

  defp failure(part, reason),
    do: {:error, %Error{part: part, operation: :assembly, reason: reason}}

  defp hash(brep), do: :crypto.hash(:sha256, brep) |> Base.encode16(case: :lower)

  @doc false
  def path_key(name) do
    case path(name) do
      [] -> nil
      parts -> Enum.join(parts, "/")
    end
  end

  defp path(name) when is_binary(name), do: path(String.split(name, "/"))
  defp path(name) when is_atom(name), do: path([name])

  defp path(parts) when is_list(parts) and length(parts) >= 0 do
    if parts != [] and Enum.all?(parts, &valid_name?/1), do: Enum.map(parts, &key/1), else: []
  end

  defp path(_), do: []

  @doc false
  def key(name) when is_atom(name) or is_binary(name),
    do: name |> to_string() |> String.replace("_", "-")

  def key(_), do: nil
  @doc false
  def valid_name?(name),
    do: is_binary(key(name)) and Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]*\z/, key(name))
end
