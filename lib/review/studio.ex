defmodule Smith.Review.Studio do
  @moduledoc false
  alias Smith.{Assembly, Geometry, Plane, Render}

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
        with true <-
               Geometry.options(studio, [:views, :width, :height, :quality, :threads, :timeout]),
             [_ | _] = views <- Keyword.get(studio, :views, [:installed]),
             true <- valid_views?(views) do
          render(
            result,
            scene,
            views,
            [renderer: :raytrace] ++ Keyword.delete(studio, :views) ++ mesh_opts
          )
        else
          _ -> {:error, :invalid_options}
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
           {:ok, png} <- Render.png(layers, [view: camera] ++ opts) do
        {:ok, %{renderer: Keyword.fetch!(opts, :renderer), view: view, png: Base.encode64(png)}}
      end
    end)
  end

  defp layers(%Assembly.Result{} = result, scene, layout) do
    scene.items
    |> Enum.filter(&(&1.enabled or layout != :installed))
    |> Geometry.collect(fn item ->
      with {:ok, member} <- Assembly.fetch(result, item.key),
           {:ok, placed} <- place(member, item, layout) do
        {:ok, {placed, List.to_tuple(item.color)}}
      end
    end)
  end

  defp layers(result, _, _), do: {:ok, result}

  defp place(member, _, :installed), do: {:ok, member}

  defp place(member, item, layout) do
    display = List.to_tuple(item.display)

    offset =
      if layout == :display, do: display, else: Plane.add(display, List.to_tuple(item.exploded))

    if offset == {0, 0, 0} do
      {:ok, member}
    else
      with {:ok, shape} <- OCEx.translate(member.shape, offset), do: Geometry.snapshot(shape)
    end
  end
end
