defmodule Smith.SVG.Geometry do
  @moduledoc false
  alias Smith.SVG.{Document, PathData}
  def unwrap({:ok, value}), do: value
  def unwrap({:error, reason}), do: throw({:svg, reason})

  def build(elements, opts, scale) do
    shapes =
      Enum.flat_map(elements, fn element ->
        try do
          convert(element, opts, scale)
        catch
          {:svg, reason} -> throw({:svg, %{element: element.id || element.index, reason: reason}})
        end
      end)

    union(shapes)
  end

  def union([]), do: OCEx.compound([]) |> unwrap()

  def union([first | rest]),
    do:
      Enum.reduce(rest, first, fn shape, acc -> OCEx.fuse(acc, shape) |> unwrap() end)
      |> OCEx.clean()
      |> unwrap()

  def matrix(element, scale), do: Document.multiply({scale, 0, 0, -scale, 0, 0}, element.matrix)

  def wire(path, close \\ false) do
    {edges, last} =
      Enum.reduce(path.segments, {[], path.start}, fn segment, {edges, last} ->
        {edge, point} =
          case segment do
            {:line, p} ->
              {if(distance(last, p) > 1.0e-7,
                 do: OCEx.edge(p3(last), p3(p)) |> unwrap(),
                 else: nil
               ), p}

            {:bezier, points} ->
              curve =
                if Enum.any?(points, &(distance(hd(points), &1) > 1.0e-7)),
                  do: OCEx.bezier(Enum.map(points, &p3/1)) |> unwrap(),
                  else: nil

              {curve, List.last(points)}

            {:arc, {cx, cy}, rx, ry, angle, start, sweep, p} ->
              curve = OCEx.arc({0, 0, 0}, {0, 0, 1}, {1, 0, 0}, 1, start, sweep) |> unwrap()
              phi = angle * :math.pi() / 180
              c = :math.cos(phi)
              s = :math.sin(phi)

              {OCEx.affine_transform(curve, {rx * c, rx * s, -ry * s, ry * c, cx, cy})
               |> unwrap(), p}
          end

        {if(edge, do: edges ++ [edge], else: edges), point}
      end)

    edges =
      if (close or path.closed) and distance(last, path.start) > 1.0e-7,
        do: edges ++ [OCEx.edge(p3(last), p3(path.start)) |> unwrap()],
        else: edges

    if edges == [], do: nil, else: OCEx.wire(edges) |> unwrap()
  end

  # Keep concentric fills and strokes on exact circles. Sampling only the
  # stroke can leave a thin island between every pair of sample points.
  defp convert(
         %{kind: kind, paths: [%{segments: [{:arc, center, r, r, _, _, _, _}, _]}]} = element,
         opts,
         scale
       )
       when kind in ["circle", "ellipse"] do
    transform = matrix(element, scale)
    {a, b, c, d, _, _} = transform
    u = a * a + b * b
    v = c * c + d * d

    if u > 0 and abs(u - v) < u * 1.0e-12 and abs(a * c + b * d) < u * 1.0e-12 do
      # The transformed centerline is circular, even under reflection.
      factor = :math.sqrt(u)
      circle(element.style, opts, Document.point(transform, center), r * factor, factor)
    else
      convert_paths(element, opts, scale)
    end
  end

  defp convert(element, opts, scale), do: convert_paths(element, opts, scale)

  defp circle(style, opts, center, radius, factor) do
    mode = Keyword.get(opts, :mode, :painted)
    fill = mode in [:fill, :painted] and painted?(style, "fill")

    width =
      if mode in [:strokes, :painted] and painted?(style, "stroke") do
        source = source_width(style)
        opts[:stroke_width] || source * factor
      else
        0
      end

    cond do
      not fill and width == 0 ->
        []

      # Endpoint-to-center conversion can round the radius slightly up.
      # A diameter-wide stroke has no inner edge at native precision.
      fill or radius - width / 2 <= 1.0e-7 ->
        [disk(center, radius + width / 2)]

      true ->
        outer = disk(center, radius + width / 2)
        inner = disk(center, radius - width / 2)
        [OCEx.cut(outer, inner) |> unwrap()]
    end
  end

  defp painted?(style, kind), do: style[kind] != "none" and style[kind <> "-opacity"] != "0"

  defp source_width(style) do
    width = Document.length_value(style["stroke-width"])
    if width < 0, do: throw({:svg, :invalid_stroke_width})
    width
  end

  defp convert_paths(element, opts, scale) do
    mode = Keyword.get(opts, :mode, :painted)
    style = element.style
    tolerance = Keyword.get(opts, :tolerance, 0.01)
    matrix = matrix(element, scale)

    fills =
      if mode in [:fill, :painted] and painted?(style, "fill") do
        wires =
          element.paths
          |> Enum.map(&wire(&1, true))
          |> Enum.reject(&is_nil/1)
          |> Enum.map(&(OCEx.affine_transform(&1, matrix) |> unwrap()))

        if wires == [],
          do: [],
          else: [
            OCEx.planar_fill(
              wires,
              if(style["fill-rule"] == "evenodd", do: :evenodd, else: :nonzero)
            )
            |> unwrap()
          ]
      else
        []
      end

    strokes =
      if mode in [:strokes, :painted] and painted?(style, "stroke") do
        source_width = source_width(style)
        override = opts[:stroke_width]

        if source_width == 0 and override == nil do
          []
        else
          element.paths
          |> Enum.flat_map(fn path ->
            case wire(path) do
              nil ->
                if path.closed or style["stroke-linecap"] == "butt" do
                  []
                else
                  center = if override, do: Document.point(matrix, path.start), else: path.start
                  shape = point_stroke(center, override || source_width, style["stroke-linecap"])

                  [
                    if(override,
                      do: shape,
                      else: OCEx.affine_transform(shape, matrix) |> unwrap()
                    )
                  ]
                end

              wire ->
                args = [
                  cap: enum(style["stroke-linecap"]),
                  join: enum(style["stroke-linejoin"]),
                  miter_limit: PathData.number(style["stroke-miterlimit"])
                ]

                shape =
                  if override do
                    transformed = OCEx.affine_transform(wire, matrix) |> unwrap()

                    OCEx.stroke(transformed, override, args ++ [tolerance: tolerance / 2])
                    |> unwrap()
                  else
                    local_tolerance = tolerance / (2 * max(Document.stretch(matrix), 1.0e-12))

                    OCEx.stroke(wire, source_width, args ++ [tolerance: local_tolerance])
                    |> unwrap()
                    |> OCEx.affine_transform(matrix)
                    |> unwrap()
                  end

                [shape]
            end
          end)
        end
      else
        []
      end

    fills ++ strokes
  end

  defp disk({x, y}, radius) do
    edge = OCEx.circle(radius) |> unwrap()
    wire = OCEx.wire([edge]) |> unwrap()
    OCEx.face(wire) |> unwrap() |> OCEx.translate({x, y, 0}) |> unwrap()
  end

  defp point_stroke(center, width, "round"), do: disk(center, width / 2)

  defp point_stroke({x, y}, width, "square") do
    r = width / 2

    wire(%{
      start: {x - r, y - r},
      segments: [{:line, {x + r, y - r}}, {:line, {x + r, y + r}}, {:line, {x - r, y + r}}],
      closed: true
    })
    |> OCEx.face()
    |> unwrap()
  end

  defp enum("butt"), do: :butt
  defp enum("square"), do: :square
  defp enum("round"), do: :round
  defp enum("bevel"), do: :bevel
  defp enum("miter"), do: :miter
  def p3({x, y}), do: {x, y, 0}
  def distance({x, y}, {a, b}), do: :math.sqrt((x - a) * (x - a) + (y - b) * (y - b))
end
