defmodule Smith.Review.Studio do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Options, Part, Plane, Render}

  def build(result, scene, opts) do
    first = hd(Keyword.get(opts, :views, [:isometric]))
    mesh_opts = Keyword.take(opts, [:tolerance, :angular_tolerance])

    case Keyword.fetch(opts, :studio) do
      :error ->
        config = [
          renderer: :raster,
          width: 480,
          height: 360,
          edges: Keyword.get(opts, :edges, false)
        ]

        render(result, scene, [first], config ++ mesh_opts)

      {:ok, studio} ->
        rules = [:width, :height, :quality, :threads, :timeout, views: &valid_views?/1]

        with :ok <- Options.ensure(Keyword.keyword?(studio), :studio),
             :ok <- Options.check(studio, rules) do
          render(
            result,
            scene,
            Keyword.get(studio, :views, [:installed]),
            [renderer: :raytrace] ++ Keyword.delete(studio, :views) ++ mesh_opts
          )
        end
    end
  end

  defp valid_views?(views) when length(views) > 0,
    do: Enum.uniq(views) == views and Enum.all?(views, &view?/1)

  defp valid_views?(_), do: false

  defp view?(view),
    do:
      view in [:installed, :display, :exploded] or
        (is_atom(view) and Render.view_plane(view) != nil)

  defp render(result, scene, views, opts) do
    Geometry.collect(views, fn view ->
      {layout, camera} =
        if view in [:installed, :display, :exploded],
          do: {view, :isometric},
          else: {:installed, view}

      with {:ok, layers} <- layers(result, scene, layout),
           {:ok, png} <- Render.image(layers, [view: camera] ++ opts) do
        {:ok, %{renderer: Keyword.fetch!(opts, :renderer), view: view, png: Base.encode64(png)}}
      end
    end)
  end

  defp layers(%Assembly.Result{} = result, scene, layout) do
    shown = Enum.filter(scene.items, &(&1.enabled or layout != :installed))

    with {:ok, layers} <-
           Geometry.collect(shown, fn item ->
             with {:ok, member} <- Assembly.fetch(result, item.key),
                  {:ok, placed} <- place(member, item, layout),
                  do: {:ok, painted(placed, item)}
           end),
         do: {:ok, Enum.concat(layers)}
  end

  defp layers(result, _, _), do: {:ok, result}

  defp painted(%Part.Result{} = part, _), do: Part.layers(part)
  defp painted(member, item), do: [{member, List.to_tuple(item.color)}]

  defp place(member, _, :installed), do: {:ok, member}

  defp place(member, item, layout) do
    display = List.to_tuple(item.display)

    offset =
      if layout == :display, do: display, else: Plane.add(display, List.to_tuple(item.exploded))

    if offset == {0, 0, 0},
      do: {:ok, member},
      else: Geometry.transform(member, &OCEx.translate(&1, offset))
  end
end
