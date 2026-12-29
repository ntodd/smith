defmodule Smith.Inspection.LayerCoverage do
  @moduledoc false
  alias Smith.PrintPlacement

  @eps 1.0e-7
  @xy [{1.0, 0.0}, {0.0, 1.0}]

  def inspect_layer(facets, plane, config) do
    current = section(facets, plane.height, @eps, {1, 0, 0, 0})
    if current == [], do: throw({:coverage, :missing_section})

    if plane.bed do
      {area(scan(current, hd(@xy), config)), []}
    else
      touching = section(facets, plane.height, -@eps, {0, 1, 0, 0})
      previous = section(facets, plane.previous, @eps, {0, 0, 1, 0})
      edges = current ++ touching ++ previous ++ gaps(facets, plane)
      {0.0, inspect_regions(edges, plane, config)}
    end
  end

  # Another underside inside the slab breaks vertical continuity, even
  # when a detached cap and a lower post fill both sample planes.
  defp gaps(facets, plane) do
    for f <- facets,
        f.type != :other,
        f.low < plane.height - @eps,
        f.high > plane.previous + @eps,
        reduce: [] do
      edges ->
        polygon = [f.a, f.b, f.c] |> clip(plane.previous, 1) |> clip(plane.height, -1)

        {_, edges} =
          Enum.reduce(polygon, {List.last(polygon), edges}, fn {x, y, _} = p, {{a, b, _}, acc} ->
            {p, [{{a, b}, {x, y}, {0, 0, 0, 1}} | acc]}
          end)

        edges
    end
  end

  defp clip(polygon, z, sign) do
    {_, result} =
      Enum.reduce(polygon, {List.last(polygon), []}, fn p, {q, acc} ->
        inside = (elem(p, 2) - z) * sign >= 0

        acc =
          if inside != (elem(q, 2) - z) * sign >= 0 do
            {x, y} = cut(p, q, z)
            [{x, y, z} | acc]
          else
            acc
          end

        {p, if(inside, do: [p | acc], else: acc)}
      end)

    result
  end

  # The two half-open cuts at exactly the roof height separate new material
  # from continuous walls, without stepping over an air gap or a thin skin.
  defp section(facets, z, tolerance, tag) do
    level = z + tolerance

    for f <- facets, f.low <= level, f.high > level, reduce: [] do
      acc ->
        a = elem(f.a, 2) > level
        b = elem(f.b, 2) > level
        c = elem(f.c, 2) > level

        {p, q, r, above} =
          cond do
            b == c -> {f.a, f.b, f.c, a}
            a == c -> {f.b, f.c, f.a, b}
            true -> {f.c, f.a, f.b, c}
          end

        {x, y} = u = cut(p, q, z)
        {s, t} = v = cut(p, r, z)

        cond do
          abs(x - s) + abs(y - t) <= @eps -> acc
          above -> [{u, v, tag} | acc]
          true -> [{v, u, tag} | acc]
        end
    end
  end

  defp cut({x, y, a}, {u, v, b}, z) do
    t = min(1.0, max(0.0, (z - a) / (b - a)))
    {x + (u - x) * t, y + (v - y) * t}
  end

  def parallel?(axes, {x, y}), do: Enum.any?(axes, fn {a, b} -> abs(a * y - b * x) < 1.0e-9 end)

  # The X sweep already split out each unsupported patch. Its strip sides
  # trace that patch's boundary; horizontal edges are covered by @xy. Give
  # each patch its own four additional direction pairs, not a layer quota.
  defp directions(rows) do
    rows
    |> Enum.flat_map(fn %{a: {a, b}, b: {c, d}, lo: lo, hi: hi} ->
      [{b - a, hi - lo}, {d - c, hi - lo}]
    end)
    |> Enum.sort_by(fn {x, y} -> x * x + y * y end, :desc)
    |> Enum.reduce_while([], fn {x, y}, axes ->
      size = :math.sqrt(x * x + y * y)
      sign = if x < 0, do: -1, else: 1
      axis = {a, b} = {sign * x / size, sign * y / size}

      cond do
        length(axes) >= 8 -> {:halt, axes}
        parallel?(@xy, axis) or parallel?(axes, axis) -> {:cont, axes}
        true -> {:cont, [axis, {-b, a} | axes]}
      end
    end)
  end

  # A connected patch must use one direction throughout. Match it across
  # sweeps by an interior point, not by ordering or a possibly exterior centroid.
  defp inspect_regions(edges, plane, config) do
    axes = config.axes || @xy
    # A transverse toolpath alone cannot distinguish an attached patch from
    # an island. Allow orthogonal probes for attachment, never for a pass.
    probe_axes = if config.axes, do: Enum.reject(@xy, &parallel?(axes, &1)), else: []

    sweep = fn axis -> {axis, groups(scan(edges, axis, config))} end
    [{basis, regions} | rest] = shared = Enum.map(axes ++ probe_axes, sweep)

    if Enum.any?(rest, fn {_, parts} -> length(parts) != length(regions) end),
      do: throw({:coverage, :ambiguous_regions})

    for rows <- regions do
      row = Enum.max_by(rows, &row_area/1)
      {a, b} = bounds(row, 0.5)
      witness = xy(basis, (a + b) / 2, (row.lo + row.hi) / 2)
      expected = area(rows)

      local = if config.axes, do: [], else: Enum.map(directions(rows), sweep)

      choices =
        for {axis, parts} <- shared ++ local do
          location = project(axis, witness)

          matches =
            Enum.filter(parts, fn part ->
              config.work.(length(part))
              Enum.any?(part, &inside?(&1, location))
            end)

          case matches do
            [part] ->
              if abs(area(part) - expected) > @eps * max(1, expected),
                do: throw({:coverage, :ambiguous_regions})

              choice(axis, part, config.profile.bridge_anchor)

            _ ->
              throw({:coverage, :ambiguous_regions})
          end
        end

      {allowed, probes} =
        if config.axes, do: Enum.split(choices, length(axes)), else: {choices, []}

      selected = Enum.max_by(allowed, & &1.score)

      if selected.kind == :unsupported_island and
           Enum.any?(probes, &(&1.kind != :unsupported_island)) do
        finding(%{selected | kind: :partial_bridge}, plane, config)
      else
        finding(selected, plane, config)
      end
    end
  end

  defp project({a, b}, {x, y}), do: {a * x + b * y, a * y - b * x}
  defp xy({a, b}, x, y), do: {a * x - b * y, b * x + a * y}

  defp scan(edges, axis, config) do
    config.work.(length(edges))

    lines =
      for {p, q, delta} <- edges,
          {x, lo} = project(axis, p),
          {u, hi} = project(axis, q),
          abs(lo - hi) > @eps do
        if lo < hi, do: {lo, hi, x, u, delta}, else: {hi, lo, u, x, negate(delta)}
      end

    cuts = lines |> Enum.flat_map(fn {lo, hi, _, _, _} -> [lo, hi] end) |> Enum.sort()
    bands(cuts, Enum.sort(lines), [], [], config)
  end

  defp negate({a, b, c, d}), do: {-a, -b, -c, -d}

  # Between successive vertices each boundary is linear. Split again at
  # crossings of different solids so a contact change cannot hide between rows.
  defp bands([lo, hi | tail], pending, active, acc, config) when hi - lo <= @eps,
    do: bands([lo | tail], pending, active, acc, config)

  defp bands([lo, hi | tail], pending, active, acc, config) do
    {enter, later} = Enum.split_while(pending, &(elem(&1, 0) <= lo + @eps))
    active = Enum.filter(enter ++ active, &(elem(&1, 1) >= hi - @eps))
    config.work.(length(active))
    config.samples.(1)

    events =
      for {y, v, x, u, delta} <- active do
        slope = (u - x) / (v - y)
        {{x + (lo - y) * slope, x + (hi - y) * slope}, delta}
      end

    sorted = Enum.sort_by(events, fn {{x, u}, _} -> x + u end)

    case crossing(sorted, lo, hi) do
      nil ->
        rows = runs(sorted, lo, hi)
        config.samples.(length(rows))
        bands([hi | tail], later, active, rows ++ acc, config)

      mid ->
        bands([lo, mid, hi | tail], later, active, acc, config)
    end
  end

  defp bands(_, _, _, acc, _), do: acc

  defp crossing([{{a, b}, _}, {{c, d}, _} = second | rest], lo, hi) do
    if a > c + @eps or b > d + @eps do
      y = lo + (hi - lo) * (a - c) / (a - c + d - b)
      if y > lo + @eps and y < hi - @eps, do: y, else: throw({:coverage, :ambiguous_crossing})
    else
      crossing([second | rest], lo, hi)
    end
  end

  defp crossing(_, _, _), do: nil

  # Nonzero winding unions overlapping solids while retaining reversed cavity
  # boundaries. Only current AND touching AND previous material can anchor.
  defp runs(events, lo, hi) do
    {winding, _, spans} =
      Enum.reduce(events, {{0, 0, 0, 0}, nil, []}, fn
        {at, {i, j, k, g}}, {{now, below, prev, gap}, last, spans} ->
          kind =
            cond do
              now == 0 -> :outside
              below == 0 -> :free
              prev != 0 and gap == 0 -> :anchor
              true -> :outside
            end

          spans =
            cond do
              last == nil or width(last, at) <= @eps -> spans
              match?([{^kind, _, _} | _], spans) -> [{kind, elem(hd(spans), 1), at} | tl(spans)]
              true -> [{kind, last, at} | spans]
            end

          {{now + i, below + j, prev + k, gap + g}, at, spans}
      end)

    if winding != {0, 0, 0, 0}, do: throw({:coverage, :open_section})
    strips(spans, nil, lo, hi, [])
  end

  defp strips([{:free, a, b} = span | rest], right, lo, hi, acc) do
    row = %{lo: lo, hi: hi, a: a, b: b, left: anchor(List.first(rest)), right: anchor(right)}
    strips(rest, span, lo, hi, [row | acc])
  end

  defp strips([span | rest], _, lo, hi, acc), do: strips(rest, span, lo, hi, acc)
  defp strips([], _, _, _, acc), do: acc

  defp anchor({:anchor, {a, b}, {c, d}}), do: {max(c - a, 0.0), max(d - b, 0.0)}
  defp anchor(_), do: {0.0, 0.0}
  defp width({a, b}, {c, d}), do: (c - a + d - b) / 2
  defp row_area(row), do: width(row.a, row.b) * (row.hi - row.lo)
  defp area(rows), do: Enum.reduce(rows, 0.0, &(row_area(&1) + &2))

  # Join strips only across a positive-length common edge. A corner contact
  # neither joins two spans nor turns a separate island into an attached lip.
  defp groups(rows) do
    graph = Map.new(rows, &{&1, []})

    {_, graph} =
      rows
      |> Enum.chunk_by(& &1.lo)
      |> Enum.reduce({[], graph}, fn band, {above, g} ->
        {band, connect(band, above, g)}
      end)

    components(rows, graph, [])
  end

  defp connect([a | as] = lower, [b | bs] = upper, graph) when a.hi == b.lo do
    {l, r} = bounds(a, 1.0)
    {u, v} = bounds(b, 0.0)

    graph =
      if min(r, v) > max(l, u) + @eps do
        graph |> Map.update!(a, &[b | &1]) |> Map.update!(b, &[a | &1])
      else
        graph
      end

    if r < v, do: connect(as, upper, graph), else: connect(lower, bs, graph)
  end

  defp connect(_, _, graph), do: graph

  defp components([row | rows], graph, acc) do
    if Map.has_key?(graph, row) do
      {group, remaining} = visit([row], graph, [])
      components(rows, remaining, [Enum.sort_by(group, &{&1.lo, &1.a}) | acc])
    else
      components(rows, graph, acc)
    end
  end

  defp components([], _, acc), do: acc

  defp visit([row | queue], graph, found) do
    case Map.pop(graph, row) do
      {nil, _} -> visit(queue, graph, found)
      {links, graph} -> visit(links ++ queue, graph, [row | found])
    end
  end

  defp visit([], graph, found), do: {found, graph}

  defp bounds(%{a: {a, b}, b: {c, d}}, t), do: {a + t * (b - a), c + t * (d - c)}

  defp inside?(row, {x, y}) when y >= row.lo - @eps and y <= row.hi + @eps do
    {a, b} = bounds(row, (y - row.lo) / (row.hi - row.lo))
    x >= a - @eps and x <= b + @eps
  end

  defp inside?(_, _), do: false

  def anchored?(length, required), do: length > 0 and length + 1.0e-9 >= required

  defp choice(axis, rows, required) do
    {left, any_left} = reach(rows, :left)
    {right, any_right} = reach(rows, :right)
    ends = Enum.count([left, right], &anchored?(&1, required))

    {kind, rank} =
      cond do
        ends == 2 -> {:bridge, 4}
        any_left and any_right -> {:partial_bridge, 3}
        ends == 1 -> {:cantilever, 2}
        any_left or any_right -> {:partial_bridge, 1}
        true -> {:unsupported_island, 0}
      end

    {span, row, t} =
      rows
      |> Enum.map(fn %{a: {a, b}, b: {c, d}} = row ->
        first = c - a
        last = d - b

        t =
          cond do
            abs(first - last) <= @eps -> 0.5
            first > last -> 0.0
            true -> 1.0
          end

        {max(first, last), row, t}
      end)
      |> Enum.max_by(&elem(&1, 0))

    %{
      axis: axis,
      rows: rows,
      kind: kind,
      ends: ends,
      anchors: {left, right},
      span: span,
      row: row,
      t: t,
      score: {rank, -span}
    }
  end

  defp reach(rows, key) do
    lengths = Enum.map(rows, &Map.fetch!(&1, key))

    {Enum.min(Enum.map(lengths, fn {a, b} -> min(a, b) end)),
     Enum.any?(lengths, fn {a, b} -> max(a, b) > @eps end)}
  end

  # Internal triangulation edges should not force sub-nozzle support strips
  # across an otherwise rectangular footprint.
  defp coalesce(rows) do
    rows
    |> Enum.reduce([], fn
      %{a: {a, b}, b: {c, d}} = row, [prev | rest] = acc ->
        if prev.hi == row.lo and abs(a - b) <= @eps and abs(c - d) <= @eps and
             abs(elem(prev.a, 0) - a) <= @eps and abs(elem(prev.a, 1) - a) <= @eps and
             abs(elem(prev.b, 0) - c) <= @eps and abs(elem(prev.b, 1) - c) <= @eps do
          [%{prev | hi: row.hi} | rest]
        else
          [row | acc]
        end

      row, [] ->
        [row]
    end)
    |> Enum.reverse()
  end

  defp finding(choice, plane, config) do
    placement = config.placement
    {dx, dy} = choice.axis

    world = fn u, v ->
      {x, y} = xy(choice.axis, u, v)
      PrintPlacement.unplace(placement, {x, y, plane.height})
    end

    {a, b} = bounds(choice.row, choice.t)
    y = choice.row.lo + (choice.row.hi - choice.row.lo) * choice.t
    limit = config.profile.maximum_bridge
    passed = choice.kind == :bridge and choice.span <= limit + 1.0e-9

    lanes =
      Enum.flat_map(coalesce(choice.rows), fn row ->
        n = ceil((row.hi - row.lo) / config.resolution)
        config.samples.(n)
        width = (row.hi - row.lo) / n

        for i <- 1..n do
          t = (i - 0.5) / n
          {l, r} = bounds(row, t)
          v = row.lo + (i - 0.5) * width
          %{start: world.(l, v), finish: world.(r, v), width: width}
        end
      end)

    %{
      classification: choice.kind,
      status: if(passed, do: :passed, else: :failed),
      span_mm: choice.span,
      maximum_span_mm: limit,
      direction: PrintPlacement.unrotate(placement, {dx, dy, 0}),
      normal: PrintPlacement.unrotate(placement, {0, 0, -1}),
      start: world.(a, y),
      finish: world.(b, y),
      point: world.((a + b) / 2, y),
      angle: nil,
      area_mm2: area(choice.rows),
      supported_ends: choice.ends,
      anchor_lengths_mm: choice.anchors,
      minimum_anchor_mm: config.profile.bridge_anchor,
      layer: plane.layer,
      previous_height_mm: plane.previous,
      lanes: lanes
    }
  end
end
