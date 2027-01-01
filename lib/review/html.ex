defmodule Smith.Review.HTML do
  @moduledoc false
  alias Smith.Geometry

  @scripts ~w(kino/toolbar.js kino/viewport.js review/components.js review/motion.js review/presentation.js review/evidence.js review/sequence.js review/studio.js review/viewer.js review/boot.js)
  @styles ~w(review/viewer.css review/components.css review/presentation.css review/evidence.css review/sequence.css review/studio.css)

  def write(data, path) do
    with {:ok, scripts} <- assets(@scripts),
         {:ok, styles} <- assets(@styles) do
      meshes = Map.new(data.meshes, fn {id, mesh} -> {id, pack(mesh)} end)

      payload =
        %{data | meshes: meshes}
        |> Geometry.json()
        |> JSON.encode_to_iodata!()
        |> :zlib.gzip()
        |> Base.encode64()

      document = document(payload, scripts, styles)
      id = Geometry.hash(document)
      html = ["<!doctype html>\n<meta name=smith-export content=\"", id, "\">\n", document]

      with :ok <- replace(path, html) do
        {:ok,
         %{
           path: path,
           bytes: IO.iodata_length(html),
           export_id: id,
           revision: hd(data.variants).revision
         }}
      end
    end
  end

  defp pack(%{triangle_colors: colors} = mesh) do
    mesh
    |> Map.delete(:triangle_colors)
    |> pack()
    |> Map.put(:triangle_colors, Base.encode64(IO.iodata_to_binary(colors)))
  end

  defp pack(mesh) do
    %{
      vertices: Base.encode64(points(mesh.vertices)),
      triangles:
        Base.encode64(
          for [a, b, c] <- mesh.triangles,
              into: <<>>,
              do: <<a::little-32, b::little-32, c::little-32>>
        ),
      lines: lines(mesh.lines),
      edge_lines: lines(mesh.edge_lines)
    }
  end

  defp points(points),
    do:
      for(
        [x, y, z] <- points,
        into: <<>>,
        do: <<x::float-little-64, y::float-little-64, z::float-little-64>>
      )

  defp lines(lines) do
    for(line <- lines, into: <<>>, do: <<length(line)::little-32, points(line)::binary>>)
    |> Base.encode64()
  end

  defp assets(names) do
    with {:ok, files} <-
           Geometry.collect(names, &File.read(Application.app_dir(:smith, "priv/" <> &1))) do
      # HTML parsing normalizes newlines before computing the script's CSP hash.
      {:ok,
       files |> Enum.map(&String.replace(&1, ["\r\n", "\r"], "\n")) |> Enum.intersperse("\n")}
    end
  end

  # Only the shipped module is executable. All user data is base64, including labels.
  defp document(payload, scripts, styles) do
    hash = Base.encode64(:crypto.hash(:sha256, scripts))

    [
      """
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; base-uri 'none'; form-action 'none'; img-src data: blob:; style-src 'unsafe-inline'; script-src 'sha256-#{hash}'">
      <title>Smith review</title>
      """,
      "<style>",
      styles,
      "</style>",
      ~s(<body><main id="review"><p role="status">Opening model…</p></main>),
      ~s(<noscript>Enable JavaScript in a WebGL browser to review this model.</noscript>),
      ~s(<script id="payload" type="application/octet-stream">),
      payload,
      "</script>",
      ~s(<script type="module">),
      scripts,
      "</script></body>"
    ]
  end

  defp replace(path, html) do
    temp =
      Path.join(
        Path.dirname(path),
        ".smith-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}.tmp"
      )

    with {:ok, io} <- File.open(temp, [:write, :exclusive, :binary]) do
      try do
        written = with :ok <- File.chmod(temp, 0o600), do: IO.binwrite(io, html)
        closed = File.close(io)
        with :ok <- written, :ok <- closed, do: File.rename(temp, path)
      after
        File.rm(temp)
      end
    end
  end
end
