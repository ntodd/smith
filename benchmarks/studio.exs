# Run with an OCEx build providing OCEx.Raytrace. No external assets.
defmodule StudioBenchmark do
  alias Smith.{Material, Part, Plane, Render, Sketch}

  def fixture do
    base =
      Sketch.rounded_rectangle(56, 32, 6)
      |> Smith.extrude(6)
      |> Smith.fillet(edges: {:parallel, :x}, radius: 1)

    keys = [{-16, :gold, "#FFC446", 7}, {0, :coral, "#FE6051", 10}, {16, :mint, "#3EDFC2", 5}]
    recesses = for {x, _, _, _} <- keys, do: Smith.cylinder(6.5, 3, at: {x, 0, 3})

    part =
      Part.new(:keypad, volume_tolerance: 1.0e-7)
      |> Part.region(:body, Smith.cut_many(base, recesses),
        material: Material.new(:navy, color: "#2C4B72")
      )

    Enum.reduce(keys, part, fn {x, id, color, h}, acc ->
      key = Smith.cylinder(5.65, h, at: {x, 0, 3}) |> Smith.fillet(edges: :all, radius: 1.1)
      Part.region(acc, id, key, material: Material.new(id, color: color))
    end)
  end

  defp measure(result, opts) do
    {setup, {scene, {camera, layers, native}}} =
      :timer.tc(fn ->
        {:ok, scene} = Render.prepare(result, opts)
        {scene, Render.studio_input(scene)}
      end)

    {:ok, rgb, stats} = OCEx.Raytrace.profile(camera, layers, native)
    {encode, png} = :timer.tc(fn -> Render.encode(scene, Render.rows(rgb, camera.width)) end)

    metrics =
      Map.merge(stats, %{
        triangles: Enum.sum(Enum.map(layers, &length(&1.triangles))),
        scene_us: setup,
        png_us: encode,
        transport_us: stats.wall_us - stats.build_us - stats.trace_us
      })

    {metrics, png}
  end

  def run(samples, threads) do
    true = samples in 1..100 and threads in 1..8
    view = Plane.new(normal: {0.55, -1, 0.82}, x_direction: {1, 0.55, 0})
    opts = [view: view, width: 720, height: 540]

    IO.puts(
      "scene,mode,trial,triangles,threads,request_bytes,scene_us,pack_us,build_us,trace_us,transport_us,png_us,peak_bytes,wall_us"
    )

    for {name, recipe} <- [box: Smith.box(42, 24, 7), keypad: fixture()] do
      {:ok, result} = Smith.evaluate(recipe)
      {:ok, raster} = Render.png(result, opts)
      save(name, :raster, raster)

      for i <- 1..samples do
        {total, {:ok, ^raster}} = :timer.tc(fn -> Render.png(result, opts) end)
        IO.puts("#{name},raster,#{i},,,,,,,,,,,#{total}")
      end

      for preset <- [:draft, :final] do
        options = [renderer: :raytrace, quality: preset, threads: threads] ++ opts
        {:ok, reference} = Render.png(result, options)
        save(name, preset, reference)

        for i <- 1..samples do
          {total, {m, ^reference}} = :timer.tc(fn -> measure(result, options) end)

          IO.puts(
            Enum.join(
              [
                name,
                preset,
                i,
                m.triangles,
                threads,
                m.request_bytes,
                m.scene_us,
                m.pack_us,
                m.build_us,
                m.trace_us,
                m.transport_us,
                m.png_us,
                m.peak_bytes,
                total
              ],
              ","
            )
          )
        end

        {pair, [{:ok, ^reference}, {:ok, ^reference}]} =
          :timer.tc(fn ->
            tasks = for _ <- 1..2, do: Task.async(fn -> Render.png(result, options) end)
            Task.await_many(tasks, 130_000)
          end)

        IO.puts("#{name},#{preset}_pair,1,,,,,,,,,,,#{pair}")
      end
    end
  end

  defp save(name, preset, image) do
    File.mkdir_p!("output/studio")
    File.write!("output/studio/#{name}-#{preset}.png", image)
  end
end

[samples, threads] = System.argv()
StudioBenchmark.run(String.to_integer(samples), String.to_integer(threads))
