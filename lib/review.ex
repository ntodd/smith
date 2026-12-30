defmodule Smith.Review do
  @moduledoc """
  A standalone, offline HTML review of a Smith model, part or assembly.

  Open the file in a modern WebGL browser. No Smith installation, network,
  Livebook session or companion assets are required. The file contains
  extractable tessellated geometry, not source recipes, native shapes or STEP.
  A mesh is a visual approximation, not a measurement or a clearance check.
  """
  alias Smith.{Geometry, Options}
  alias Smith.Review.{Evidence, HTML, Motion, Presets, Scene, Sequence, Studio}

  @cameras [:isometric, :top, :bottom, :front, :back, :left, :right]
  @views [:installed, :display, :exploded | @cameras]
  @presentation [:controls, :scenes, :annotations, :inspections, :sequence, :studio]

  @doc """
  Writes a single HTML file to the required `:path` in an existing directory.

  Pass a recipe, evaluated result or `{:ok, result}`. Optional `:title` defaults
  to the design name. `:views` is an ordered, nonempty list of distinct cameras
  (`:isometric`, `:top`, `:bottom`, `:front`, `:back`, `:left`, `:right`) and
  assembly layouts (`:installed`, `:display`, `:exploded`). The first opens
  initially. Changing layout fits the model without changing the camera angle.
  Display and exploded layouts include uninstalled extras; see `Smith.Assembly.view/2`.
  These extras are in the file even when hidden. Pick a component or select it
  in the tree to hide it, isolate it or make it translucent.
  Set `edges: true` to show native edges. `:tolerance`
  and `:angular_tolerance` control tessellation as in `Smith.Kino.render/2`.
  Assembly references are excluded unless you set `references: true` or pass a
  `sequence:`, which was checked against them.

  * `controls: [:slide, "head/turn"]` enables connected joints by their source
    path. Supply `controls: [slide: [label: "Lift", range: {0, 30}, step: 1]]`
    to customize. Each range must include the evaluated coordinate and stay
    within the native limits. Supply finite ranges for unbounded coordinates.
    Cylindrical joints expose `.offset` and `.angle`, balls `.x`, `.y`, `.z`;
    a coordinate list such as `range: [offset: {0, 30}, angle: {-90, 90}]`
    sets distinct ranges. Linear units are mm; angles are degrees.
  * `scenes: [[name: "Raised", pose: [slide: 20], view: :front]]` restores
    the installed baseline, then applies the named absolute coordinates.
    Other options are `:layout`, `:highlight` (member paths), and
    `clip: {plane, :positive | :negative}`.
  * `annotations: [[on: :lid, at: {2, 5, 0}, text: "Handle"]]` attaches a
    note in local coordinates. Without `:on`, the point is in world space.
  * `variants: [taller: model]` embeds other designs, not scale factors.
    A variant can instead be `{model, presentation_options}`. Controls,
    scenes and annotations belong only to their own design. Names are unique.
    A bad variant fails the entire export.
  * `inspections: %{stroke: report}` includes precomputed `Smith.Inspection`
    travel, run, pocket and comparison reports for this design. Joint events
    within an exported slider's range restore the inspected coordinates.
    Only the original installed configuration can show applicable evidence.
    Sampled results do not certify the gaps between samples. Reports can
    include extractable difference and interference meshes. Stale geometry
    or motion settings return `{:error, :revision_mismatch}`.
  * `sequence: report` plays a `Smith.Inspection.sequence/3` report. It adds a
    timeline, a button for every phase and either the problems found or the
    closest approach, and pauses at each problem. Pairs you ignored are listed.
    The joints it moves get controls unless you list them in `:controls`; a range
    that is too short for the motion returns `:joint_limit`. References are
    included unless `references: false`, which still leaves their names in the
    report. It must come from this evaluated design (`:revision_mismatch`).
  * `studio: [views: [:installed, :exploded], quality: :final]` adds selectable
    ray-traced stills of the exported pose. Accepts `:width`, `:height`,
    `:threads` and `:timeout` as in `Smith.Render.png/2`. Without `:studio`,
    a small raster preview is embedded for browsers without WebGL. A requested
    studio render never silently falls back to raster.

  Returns tagged errors for invalid controls, scenes, annotations, duplicate
  names, missing joint ranges, unknown members or joints, and limit violations.
  The browser applies rigid poses; it never evaluates recipes or solves contacts.

  On success returns the path, byte count, geometry revision and a SHA-256
  export ID covering the data and viewer. Changing the file name alone doesn't
  change that ID. Returns a `Smith.Error` naming a bad option, `{:error, :revision_mismatch}`
  or the underlying modeling, native or file error. A failed export does not
  overwrite an existing file.
  """
  @spec export(term(), keyword()) ::
          {:ok,
           %{path: String.t(), bytes: pos_integer(), revision: String.t(), export_id: String.t()}}
          | {:error, term()}
  def export(source, opts), do: source |> write(opts) |> Options.label(:review)

  defp write(source, opts) do
    with :ok <- Options.check(opts, rules(), [:path]),
         {:ok, result} <- Geometry.inspection_result(source),
         {:ok, scene} <- design(result, opts),
         {:ok, variants} <- variants(Keyword.get(opts, :variants, []), opts),
         designs = [scene | variants],
         true <- Enum.uniq_by(designs, & &1.name) == designs do
      meshes = Enum.reduce(designs, %{}, &Map.merge(&2, &1.meshes))

      data = %{
        title: Keyword.get(opts, :title, scene.name),
        views: Keyword.get_lazy(opts, :views, fn -> default_views(designs) end),
        edges: Keyword.get(opts, :edges, false),
        variants: Enum.map(designs, &Map.delete(&1, :meshes)),
        meshes: meshes
      }

      HTML.write(data, opts[:path])
    else
      # A variant shares its name with the installed design or another variant.
      false -> Options.invalid(:variants)
      error -> error
    end
  end

  defp default_views(designs) do
    if Enum.any?(designs, & &1.assembly),
      do: [:installed, :exploded, :isometric, :top, :front, :right],
      else: @cameras
  end

  defp design(result, opts) do
    with {:ok, opts} <- Sequence.options(result, opts),
         {:ok, scene} <- Scene.build(result, opts),
         {:ok, motion} <-
           result
           |> Motion.build(Keyword.get(opts, :controls, []), scene.items)
           |> Options.value(:controls),
         {:ok, stills} <- Studio.build(result, scene, opts),
         scene = Map.merge(scene, motion) |> Map.put(:stills, stills),
         {:ok, sequence} <- Sequence.build(scene, opts[:sequence]),
         {:ok, presets} <-
           Presets.build(result, scene, Keyword.take(opts, [:scenes, :annotations])),
         {:ok, evidence} <-
           result
           |> Evidence.build(
             scene,
             Keyword.get(opts, :inspections, %{}),
             Keyword.take(opts, [:tolerance, :angular_tolerance])
           )
           |> Options.value(:inspections) do
      meshes = Map.merge(scene.meshes, evidence.meshes)

      {:ok,
       Map.merge(scene, presets)
       |> Map.merge(%{meshes: meshes, inspections: evidence.inspections, sequence: sequence})}
    end
  end

  defp variants(list, opts) when length(list) >= 0 do
    common = Keyword.drop(opts, @presentation)

    Geometry.collect(list, fn
      {key, entry} when (is_atom(key) and not is_nil(key)) or is_binary(key) ->
        {source, local} =
          case entry do
            {:ok, _} -> {entry, []}
            {:error, _} -> {entry, []}
            {model, config} -> {model, config}
            model -> {model, []}
          end

        with true <- text?(to_string(key)),
             :ok <- Options.check(local, @presentation),
             {:ok, result} <- Geometry.inspection_result(source),
             {:ok, scene} <- design(result, local ++ common) do
          {:ok, %{scene | name: String.trim(to_string(key))}}
        else
          false -> Options.invalid(:variants)
          error -> error
        end

      _ ->
        Options.invalid(:variants)
    end)
  end

  defp variants(_, _), do: Options.invalid(:variants)

  defp rules do
    [
      :variants,
      path: &text?/1,
      title: &text?/1,
      views: &views?/1,
      edges: &is_boolean/1,
      references: &is_boolean/1,
      tolerance: &Options.positive?/1,
      angular_tolerance: &Options.positive?/1
    ] ++ @presentation
  end

  defp views?(views) when length(views) in 1..length(@views)//1,
    do: views == Enum.uniq(views) and Enum.all?(views, &(&1 in @views))

  defp views?(_), do: false

  defp text?(s),
    do:
      is_binary(s) and String.valid?(s) and String.trim(s) != "" and
        not String.contains?(s, <<0>>)
end
