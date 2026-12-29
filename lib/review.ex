defmodule Smith.Review do
  @moduledoc """
  A standalone, offline HTML review of a Smith model, part or assembly.

  Open the file in a modern WebGL browser. No Smith installation, network,
  Livebook session or companion assets are required. The file contains
  extractable tessellated geometry, not source recipes, native shapes or STEP.
  A mesh is a visual approximation, not a measurement or a clearance check.
  """
  alias Smith.Geometry
  alias Smith.Review.{HTML, Scene}

  @cameras [:isometric, :top, :bottom, :front, :back, :left, :right]
  @views [:installed, :display, :exploded | @cameras]
  @options [:path, :title, :views, :edges, :references, :tolerance, :angular_tolerance]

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
  Assembly references are excluded unless `references: true`.

  On success returns the path, byte count, geometry revision and a SHA-256
  export ID covering the data and viewer. Changing the file name alone doesn't
  change that ID. Returns `{:error, :invalid_options}`, `{:error, :revision_mismatch}`
  or the underlying modeling, native or file error. A failed export does not
  overwrite an existing file.
  """
  @spec export(term(), keyword()) ::
          {:ok,
           %{path: String.t(), bytes: pos_integer(), revision: String.t(), export_id: String.t()}}
          | {:error, term()}
  def export(source, opts) do
    with true <- Geometry.options(opts, @options),
         views = Keyword.get(opts, :views, @cameras),
         true <- valid?(opts, views),
         {:ok, result} <- Geometry.inspection_result(source),
         {:ok, scene} <- Scene.build(result, opts) do
      {meshes, scene} = Map.pop!(scene, :meshes)

      data = %{
        title: Keyword.get(opts, :title, scene.name),
        views: Keyword.get(opts, :views, default_views(result)),
        edges: Keyword.get(opts, :edges, false),
        variants: [scene],
        meshes: meshes
      }

      HTML.write(data, opts[:path])
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  defp default_views(%Smith.Assembly.Result{}),
    do: [:installed, :exploded, :isometric, :top, :front, :right]

  defp default_views(_), do: @cameras

  defp valid?(opts, views) do
    text?(opts[:path]) and text?(Keyword.get(opts, :title, "Model")) and
      is_list(views) and views != [] and views == Enum.uniq(views) and
      Enum.all?(views, &(&1 in @views)) and
      Enum.all?([:edges, :references], &is_boolean(Keyword.get(opts, &1, false))) and
      Enum.all?([:tolerance, :angular_tolerance], fn key ->
        value = Keyword.get(opts, key, 1)
        is_number(value) and value > 0
      end)
  end

  defp text?(s),
    do:
      is_binary(s) and String.valid?(s) and String.trim(s) != "" and
        not String.contains?(s, <<0>>)
end
