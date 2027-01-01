defmodule Smith.Render do
  @moduledoc """
  Headless orthographic PNG observations of evaluated geometry.

  Uses OCEx tessellation and an Elixir software depth buffer by default.
  An optional CPU ray tracer adds soft shadows and highlights. Neither path needs a
  browser, GPU, display server, Python, or Kino. Images are mesh observations,
  not metrology: use `Smith.Measure` and `Smith.Inspection` for BREP checks.
  Material parts use their region colors and include the assignments in PNG metadata,
  on their own or as installed members of an assembly.
  Independent opaque layers support colored stage differences.
  """
  alias Smith.{Assembly, Geometry, Measure, Options, Plane}
  @type view :: :isometric | :top | :bottom | :front | :back | :left | :right | Plane.t()
  @type color :: {0..255, 0..255, 0..255}
  @type source :: Measure.source() | [{Measure.source(), color()}]

  @doc """
  Renders a source, or a list of `{source, rgb}` layers, to a PNG binary.

  Options:

    * `renderer: :raster` — use `:raytrace` for opaque studio lighting with
      contact shadows, ambient occlusion and highlights. Requires an OCEx
      build with the ray tracer. See [studio previews](inspection.html#studio-previews).
    * Ray tracing accepts `quality: :draft` or `:final`, `threads:` from 1 to 8
      and `timeout:` from 1 to 120000 ms for the native job. Defaults are
      draft, up to eight online schedulers and 60000 ms. Final is limited to
      1,048,576 pixels. Edge overlays, clipping and wire-only layers return
      `:unsupported_edges`, `:unsupported_clip` and `:unsupported_wire`.
    * `view: :isometric` — named view or explicit `Smith.Plane`. Top looks
      from +Z, front from −Y, right from +X. Opposite views reverse those axes.
      Plane-local X is screen-right and local Y screen-up.
    * `width: 640`, `height: 480` — integer pixel dimensions, 32–2048 each,
      with at most 2,097,152 pixels. The model fits with a 6% margin.
    * `color: {62, 153, 183}` — default surface RGB; explicit layers override it.
    * `tolerance: 0.03`, `angular_tolerance: 0.3` — OCEx mesh deflections.
    * `edges: false` — draw sampled native edges with depth testing.
    * `clip: {plane, :positive | :negative}` — discard material on the other
      side for observation. Clipping does not cap the mesh or alter geometry;
      use `Smith.section/2` for a measured section face.

  The rasterizer uses flat shading and depth testing. Both paths fit the same
  camera and opaque layers. A missing native helper returns `:renderer_unavailable`.
  A busy helper pool returns `:renderer_busy`. No automatic fallback occurs.
  Scenes exceeding the studio layer or mesh limits return `:invalid_scene`.
  Empty layers retain their revisions without contributing surfaces.
  PNG metadata records source revisions and view. Empty geometry returns
  `:empty_shape`. A wrong option returns a `Smith.Error` that names it; geometry
  failures propagate. Rendering runs synchronously in the calling process.
  """
  @spec png(source(), keyword()) :: {:ok, binary()} | {:error, term()}
  def png(source, opts \\ []), do: source |> image(opts) |> Options.label(:render)

  @doc false
  def image(source, opts) do
    with {:ok, scene} <- prepare(source, opts),
         {:ok, rows} <- pixels(scene) do
      {:ok, encode(scene, rows)}
    end
  end

  @doc false
  def prepare(source, opts) do
    with {:ok, config} <- config(opts),
         {:ok, frame} <- Plane.frame(view_plane(config.view)),
         {:ok, clip} <- clip_frame(config.clip),
         {:ok, {layers, identity}} <- scene(source, config),
         :ok <- supported(layers, config),
         points =
           Enum.flat_map(layers, fn layer -> layer.mesh.vertices ++ List.flatten(layer.lines) end),
         true <- points != [] do
      projected = Enum.map(points, &project(&1, frame))
      low = for i <- 0..2, do: projected |> Enum.map(&elem(&1, i)) |> Enum.min()
      high = for i <- 0..2, do: projected |> Enum.map(&elem(&1, i)) |> Enum.max()
      [xmin, ymin, zmin] = low
      [xmax, ymax, zmax] = high

      scale =
        min(
          config.width * 0.88 / max(xmax - xmin, 1.0e-9),
          config.height * 0.88 / max(ymax - ymin, 1.0e-9)
        )

      screen = fn point ->
        {x, y, z} = project(point, frame)

        {config.width / 2 + (x - (xmin + xmax) / 2) * scale,
         config.height / 2 - (y - (ymin + ymax) / 2) * scale,
         (z - zmin) / max(zmax - zmin, 1.0e-9)}
      end

      fit = %{x: (xmin + xmax) / 2, y: (ymin + ymax) / 2, z: (zmin + zmax) / 2, scale: scale}

      {:ok,
       %{
         frame: frame,
         fit: fit,
         config: config,
         layers: layers,
         identity: identity,
         screen: screen,
         clip: clip
       }}
    else
      false -> {:error, :empty_shape}
      error -> error
    end
  end

  defp supported(layers, %{renderer: :raytrace}) do
    cond do
      Enum.any?(layers, &(&1.mesh.triangles == [] and &1.lines != [])) ->
        {:error, :unsupported_wire}

      Enum.all?(layers, &(&1.mesh.triangles == [])) ->
        {:error, :empty_shape}

      not Code.ensure_loaded?(OCEx.Raytrace) ->
        {:error, :renderer_unavailable}

      true ->
        :ok
    end
  end

  defp supported(_, _), do: :ok

  @doc false
  def studio_input(%{frame: f, fit: fit, config: c, layers: layers}) do
    center =
      f.origin
      |> Geometry.add(Geometry.scale(f.u, fit.x))
      |> Geometry.add(Geometry.scale(f.v, fit.y))
      |> Geometry.add(Geometry.scale(f.n, fit.z))

    camera = %{
      width: c.width,
      height: c.height,
      right: f.u,
      up: f.v,
      view: f.n,
      center: center,
      span: c.width / fit.scale
    }

    # Purely subtractive or additive comparisons have an empty side.
    # Keep all revision identities, but send only surfaces to OCEx.
    meshes =
      for %{mesh: %{triangles: [_ | _]} = mesh, color: color} <- layers,
          do: Map.put(mesh, :color, color)

    {camera, meshes, [quality: c.quality, timeout: c.timeout, threads: c.threads]}
  end

  defp pixels(%{config: %{renderer: :raytrace}} = scene) do
    {camera, meshes, opts} = studio_input(scene)

    with {:ok, rgb} <- OCEx.Raytrace.render(camera, meshes, opts),
         do: {:ok, rows(rgb, camera.width)}
  end

  defp pixels(%{config: config, frame: frame, layers: layers, screen: screen, clip: clip}) do
    buffer = :atomics.new(config.width * config.height, signed: false)

    for layer <- layers do
      vertices = List.to_tuple(layer.mesh.vertices)

      for {i, j, k} <- layer.mesh.triangles do
        world = Enum.map([i, j, k], &elem(vertices, &1))
        [a, b, c] = Enum.map(world, screen)
        rgb = shade(world, layer.color, frame)
        distances = Enum.map(world, &clip_distance(&1, clip))
        triangle(buffer, [a, b, c], distances, rgb, config)
      end
    end

    for layer <- layers,
        line <- layer.lines,
        [a, b] <- Enum.chunk_every(line, 2, 1, :discard) do
      edge(
        buffer,
        screen.(a),
        screen.(b),
        clip_distance(a, clip),
        clip_distance(b, clip),
        config
      )
    end

    rows =
      for y <- 0..(config.height - 1) do
        pixels =
          for x <- 0..(config.width - 1), into: <<>> do
            pixel = :atomics.get(buffer, y * config.width + x + 1)
            rgb = if pixel == 0, do: 0xF0F5FA, else: Bitwise.band(pixel, 0xFFFFFF)
            <<rgb::24>>
          end

        <<0, pixels::binary>>
      end

    {:ok, rows}
  end

  @doc false
  def rows(rgb, width) do
    stride = width * 3
    for <<row::binary-size(^stride) <- rgb>>, do: [0, row]
  end

  @doc false
  def encode(%{config: config, layers: layers, identity: identity}, rows) do
    identity =
      case config.renderer do
        :raster -> identity
        :raytrace -> Map.merge(identity, %{renderer: :raytrace, quality: config.quality})
      end

    metadata =
      Map.merge(identity, %{
        revisions: Enum.map(layers, & &1.revision),
        view: Geometry.json(config.view),
        units: "mm",
        tolerance: config.tolerance,
        clip: Geometry.json(config.clip)
      })
      |> JSON.encode!()

    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk("IHDR", <<config.width::32, config.height::32, 8, 2, 0, 0, 0>>) <>
      metadata_chunk(identity, metadata) <>
      chunk("IDAT", :zlib.compress(IO.iodata_to_binary(rows))) <> chunk("IEND", <<>>)
  end

  # Region names can contain arbitrary UTF-8. PNG tEXt is Latin-1 only.
  defp metadata_chunk(%{regions: _}, json),
    do: chunk("iTXt", "Smith" <> <<0, 0, 0, 0, 0>> <> json)

  defp metadata_chunk(_, json), do: chunk("tEXt", "Smith" <> <<0>> <> json)

  @doc "Writes a PNG after successful rendering. The parent directory must exist; returns `{:ok, path}` or a tagged error."
  @spec write(source(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def write(source, path, opts \\ []),
    do: source |> save(path, opts) |> Options.label(:render)

  @doc false
  def save(source, path, opts) do
    with {:ok, png} <- image(source, opts), :ok <- File.write(path, png), do: {:ok, path}
  end

  @doc false
  def view_plane(:top), do: Plane.xy()
  def view_plane(:bottom), do: Plane.new(normal: {0, 0, -1})
  def view_plane(:front), do: Plane.xz()
  def view_plane(:back), do: Plane.new(normal: {0, 1, 0}, x_direction: {-1, 0, 0})
  def view_plane(:right), do: Plane.yz()
  def view_plane(:left), do: Plane.new(normal: {-1, 0, 0}, x_direction: {0, -1, 0})
  def view_plane(:isometric), do: Plane.new(normal: {1, -1, 1}, x_direction: {1, 1, 0})
  def view_plane(%Plane{} = plane), do: plane
  def view_plane(_), do: nil

  defp config(opts) do
    defaults = %{
      renderer: :raster,
      quality: :draft,
      threads: min(System.schedulers_online(), 8),
      timeout: 60_000,
      view: :isometric,
      width: 640,
      height: 480,
      color: {62, 153, 183},
      tolerance: 0.03,
      angular_tolerance: 0.3,
      edges: false,
      clip: nil
    }

    with :ok <- Options.check(opts, rules()) do
      c = Map.merge(defaults, Map.new(opts))

      with :ok <-
             if(c.width * c.height <= 2_097_152,
               do: :ok,
               else: Options.conflict(:height)
             ),
           do: renderer(c, opts)
    end
  end

  defp rules do
    [
      renderer: &(&1 in [:raster, :raytrace]),
      quality: &(&1 in [:draft, :final]),
      threads: &(&1 in 1..8),
      timeout: &(&1 in 1..120_000),
      view: &(view_plane(&1) != nil),
      width: &(&1 in 32..2048),
      height: &(&1 in 32..2048),
      color: &color?/1,
      tolerance: &deflection?/1,
      angular_tolerance: &deflection?/1,
      edges: &is_boolean/1,
      clip: &clip?/1
    ]
  end

  defp deflection?(value), do: Options.number?(value) and value > 1.0e-7
  defp clip?(nil), do: true
  defp clip?({%Plane{}, keep}), do: keep in [:positive, :negative]
  defp clip?(_), do: false

  defp renderer(%{renderer: :raster} = c, opts) do
    case Enum.find([:quality, :threads, :timeout], &Keyword.has_key?(opts, &1)) do
      nil -> {:ok, c}
      key -> Options.conflict(key)
    end
  end

  defp renderer(%{renderer: :raytrace} = c, _) do
    cond do
      c.edges -> {:error, :unsupported_edges}
      c.clip != nil -> {:error, :unsupported_clip}
      c.quality == :final and c.width * c.height > 1_048_576 -> Options.conflict(:quality)
      true -> {:ok, c}
    end
  end

  defp color?({r, g, b}), do: Enum.all?([r, g, b], &(is_integer(&1) and &1 in 0..255))
  defp color?(_), do: false

  defp scene({:ok, source}, config), do: scene(source, config)

  defp scene(source, config)
       when is_struct(source, Smith.Part) or is_struct(source, Smith.Part.Result) do
    with {:ok, part} <- Geometry.result(source),
         {:ok, layers} <- layers(Smith.Part.layers(part), config) do
      {:ok, {layers, %{revision: part.revision, regions: Smith.Part.summary(part)}}}
    end
  end

  defp scene(%Assembly{} = recipe, config),
    do: with({:ok, assembly} <- Smith.evaluate(recipe), do: scene(assembly, config))

  defp scene(%Assembly.Result{} = assembly, config) do
    case Assembly.layers(assembly, config.color) do
      nil ->
        plain(assembly, config)

      sources ->
        with {:ok, _} <- Geometry.inspection_result(assembly),
             {:ok, layers} <- layers(sources, config) do
          identity = %{revision: assembly.revision, regions: Assembly.regions(assembly)}
          {:ok, {layers, identity}}
        end
    end
  end

  defp scene(source, config), do: plain(source, config)

  defp plain(source, config),
    do: with({:ok, layers} <- layers(source, config), do: {:ok, {layers, %{}}})

  defp layers(source, %{renderer: :raytrace}) when is_list(source) and length(source) > 64,
    do: {:error, :invalid_scene}

  defp layers(source, config) do
    sources = if is_list(source), do: source, else: [{source, config.color}]

    Geometry.collect(sources, fn
      {source, color} ->
        with true <- color?(color),
             {:ok, result} <- Geometry.result(source),
             {:ok, mesh} <- OCEx.mesh(result.shape, config.tolerance, config.angular_tolerance),
             {:ok, lines} <-
               if(config.edges or mesh.triangles == [],
                 do: OCEx.polylines(result.shape, config.tolerance, config.angular_tolerance),
                 else: {:ok, []}
               ) do
          {:ok, %{mesh: mesh, lines: lines, color: color, revision: result.revision}}
        else
          false -> {:error, :invalid_options}
          error -> error
        end

      _ ->
        {:error, :invalid_options}
    end)
  end

  defp project(point, frame) do
    p = Geometry.vector(point, frame.origin)
    {Geometry.dot(p, frame.u), Geometry.dot(p, frame.v), Geometry.dot(p, frame.n)}
  end

  defp clip_frame(nil), do: {:ok, nil}

  defp clip_frame({%Plane{} = plane, keep}) when keep in [:positive, :negative] do
    with {:ok, frame} <- Plane.frame(plane),
         do: {:ok, {frame, if(keep == :positive, do: 1, else: -1)}}
  end

  defp clip_distance(_, nil), do: 1.0

  defp clip_distance(point, {frame, sign}),
    do: Geometry.dot(Geometry.vector(point, frame.origin), frame.n) * sign

  defp shade([a, b, c], color, frame) do
    {ux, uy, uz} = Geometry.vector(b, a)
    {vx, vy, vz} = Geometry.vector(c, a)
    n = {uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx}
    n = Geometry.scale(n, 1 / max(Geometry.norm(n), 1.0e-12))
    n = if Geometry.dot(n, frame.n) < 0, do: Geometry.scale(n, -1), else: n

    light =
      Geometry.add(
        frame.n,
        Geometry.add(Geometry.scale(frame.u, -0.4), Geometry.scale(frame.v, 0.7))
      )

    brightness = 0.32 + 0.68 * max(0, Geometry.dot(n, light) / Geometry.norm(light))
    [r, g, b] = color |> Tuple.to_list() |> Enum.map(&round(&1 * brightness))
    r * 65536 + g * 256 + b
  end

  defp triangle(buffer, [{ax, ay, az}, {bx, by, bz}, {cx, cy, cz}], [ad, bd, cd], color, c) do
    denominator = (by - cy) * (ax - cx) + (cx - bx) * (ay - cy)
    xmin = max(0, floor(min(ax, min(bx, cx))))
    xmax = min(c.width - 1, ceil(max(ax, max(bx, cx))))
    ymin = max(0, floor(min(ay, min(by, cy))))
    ymax = min(c.height - 1, ceil(max(ay, max(by, cy))))

    if abs(denominator) > 1.0e-12 and xmin <= xmax and ymin <= ymax do
      for y <- ymin..ymax, x <- xmin..xmax do
        a = ((by - cy) * (x + 0.5 - cx) + (cx - bx) * (y + 0.5 - cy)) / denominator
        b = ((cy - ay) * (x + 0.5 - cx) + (ax - cx) * (y + 0.5 - cy)) / denominator
        d = 1 - a - b

        if a >= -1.0e-9 and b >= -1.0e-9 and d >= -1.0e-9 and a * ad + b * bd + d * cd >= 0,
          do: pixel(buffer, x, y, a * az + b * bz + d * cz, color, c.width)
      end
    end
  end

  defp edge(buffer, {ax, ay, az}, {bx, by, bz}, ad, bd, c) do
    count = max(1, ceil(max(abs(bx - ax), abs(by - ay))))

    for i <- 0..count do
      t = i / count
      x = round(ax + (bx - ax) * t)
      y = round(ay + (by - ay) * t)

      if x >= 0 and x < c.width and y >= 0 and y < c.height and ad + (bd - ad) * t >= 0,
        do: pixel(buffer, x, y, az + (bz - az) * t + 1.0e-5, 0x243440, c.width)
    end
  end

  defp pixel(buffer, x, y, z, color, width) do
    depth = round(max(0, min(1.01, z)) * 1_000_000_000) + 1
    value = depth * 16_777_216 + color
    index = y * width + x + 1
    if value > :atomics.get(buffer, index), do: :atomics.put(buffer, index, value)
  end

  defp chunk(kind, data),
    do: <<byte_size(data)::32, kind::binary, data::binary, :erlang.crc32(kind <> data)::32>>
end
