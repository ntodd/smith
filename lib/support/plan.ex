defmodule Smith.Support.Plan do
  @moduledoc false
  alias Smith.{Geometry, Options, Plane, Print, PrintPlacement, PrintProfile, Support}
  alias Smith.Inspection.RayTree
  @epsilon 1.0e-6
  @max_ribs 128

  def generate(source, opts) do
    rules = [
      :profile,
      :from,
      removal_direction: &match?({:ok, _}, Geometry.unit(&1)),
      strategy: &(&1 == :ribs),
      contact_gap: &Options.nonnegative?/1
    ]

    with :ok <- Options.check(opts, rules, [:from]),
         {:ok, result} <- Geometry.result(source),
         {:ok, analysis} <- analysis(opts[:from]),
         profile = Keyword.get(opts, :profile, analysis.profile),
         :ok <- PrintProfile.check(profile),
         :ok <- validate(analysis, result, profile),
         gap = Keyword.get(opts, :contact_gap, profile.contact_gap),
         line = max(profile.minimum_feature, profile.extrusion_width),
         landing = max(line, profile.bridge_anchor),
         {:ok, body} <- Smith.Boolean.merged(result.shape),
         {:ok, material} <- Smith.Boolean.united(body),
         up = PrintPlacement.up(analysis.placement),
         config = %{
           up: up,
           line: line,
           landing: landing,
           profile: profile,
           gap: gap,
           placement: analysis.placement,
           shape: material
         },
         {:ok, footprints} <- footprints(analysis.findings, config),
         {:ok, ribs} <- Geometry.collect(footprints, &rib(&1, config)),
         :ok <- verify(result, profile, ribs, Keyword.fetch(opts, :removal_direction)) do
      {:ok, ribs}
    end
  end

  defp analysis(%Smith.Inspection{layer_analysis: %{} = a} = report) do
    case report.sources do
      %{"model" => %{revision: rev}}
      when rev == a.source_revision and report.placement == a.placement and
             report.profile == a.profile ->
        analysis(a)

      _ ->
        {:error, :revision_mismatch}
    end
  end

  defp analysis(%{kind: :bridges, analysis_revision: revision} = report) do
    if Smith.Inspection.Bridges.revision(report) == revision,
      do: {:ok, report},
      else: {:error, :revision_mismatch}
  end

  defp analysis(_), do: Options.invalid(:from)

  defp validate(a, result, profile) do
    cond do
      a.source_revision != result.revision or a.profile_revision != profile.revision ->
        {:error, :revision_mismatch}

      a.status == :error or a.coverage != :complete ->
        {:error, :inconclusive_coverage}

      true ->
        :ok
    end
  end

  defp footprints(findings, config) do
    {slopes, flat} =
      findings
      |> Enum.filter(&(&1.status == :failed))
      |> Enum.split_with(&(&1.classification == :overhang))

    groups =
      Enum.group_by(slopes, fn f ->
        {x, y, z} = f.normal
        Enum.map([x, y, z, Plane.dot(f.normal, f.point)], &round(&1 / @epsilon))
      end)

    Enum.reduce_while(flat ++ Map.values(groups), {:ok, []}, fn f, {:ok, acc} ->
      case add_footprints(f, config, acc) do
        {:ok, _} = ok -> {:cont, ok}
        error -> {:halt, error}
      end
    end)
  end

  # Rectangular projected patches can share full-width ribs. Reject gaps
  # or nonrectangular boundaries rather than supporting isolated centroids.
  defp add_footprints([f | _] = slopes, c, acc) do
    across = RayTree.cross(c.up, f.direction)
    points = Enum.flat_map(slopes, & &1.triangle)
    {x0, x1} = Enum.min_max(Enum.map(points, &Plane.dot(&1, f.direction)))
    {y0, y1} = Enum.min_max(Enum.map(points, &Plane.dot(&1, across)))
    area = Enum.reduce(slopes, 0.0, &(&1.area_mm2 + &2))
    width = y1 - y0
    span = x1 - x0
    count = ceil(span / c.profile.maximum_bridge)

    cond do
      abs(width * span - area) > @epsilon * area ->
        {:error, :inconclusive_coverage}

      count + length(acc) > @max_ribs ->
        {:error, :support_limit}

      count < 1 or span < count * c.landing or width < c.line ->
        {:error, :insufficient_space}

      true ->
        grade = 1 / :math.tan(f.angle * :math.pi() / 180)
        y = (y0 + y1) / 2 - Plane.dot(f.point, across)
        base = Plane.add(f.point, Plane.scale(across, y))

        ribs =
          for i <- 1..count do
            dx = x0 + span * i / count - c.landing / 2 - Plane.dot(f.point, f.direction)

            p =
              base
              |> Plane.add(Plane.scale(f.direction, dx))
              |> Plane.add(Plane.scale(c.up, (dx - c.landing / 2) * grade))

            {p, across, width}
          end

        {:ok, ribs ++ acc}
    end
  end

  defp add_footprints(%{lanes: [_ | _] = lanes} = f, c, acc) do
    # A tapered strip can exceed the profile only at its extreme edge, while
    # every sampled center would produce zero ribs or the wrong spacing.
    if Enum.any?(lanes, &(Geometry.norm(Plane.sub(&1.finish, &1.start)) + 1.0e-9 >= f.span_mm)),
      do: lane_footprints(lanes, f, c, acc),
      else: {:error, :inconclusive_coverage}
  end

  defp add_footprints(_, _, _), do: {:error, :inconclusive_coverage}

  defp lane_footprints(lanes, f, c, acc) do
    across = RayTree.cross(c.up, f.direction)
    strips = Enum.sort_by(lanes, &Plane.dot(&1.start, across))

    runs =
      Enum.chunk_while(
        strips,
        [],
        fn
          lane, [] ->
            {:cont, [lane]}

          lane, [last | _] = run ->
            delta = Plane.sub(lane.start, last.start)
            width = (lane.width + last.width) / 2

            if abs(Plane.dot(delta, across) - width) <= @epsilon and
                 abs(Plane.dot(delta, f.direction)) <= @epsilon and
                 abs(Plane.dot(Plane.sub(lane.finish, last.finish), f.direction)) <= @epsilon do
              {:cont, [lane | run]}
            else
              {:cont, run, [lane]}
            end
        end,
        fn run -> {:cont, run, []} end
      )

    Enum.reduce_while(runs, {:ok, acc}, fn [first | _] = run, {:ok, footprints} ->
      last = List.last(run)
      width = Enum.sum(Enum.map(run, & &1.width))
      span = Geometry.norm(Plane.sub(first.finish, first.start))
      start = Plane.add(last.start, Plane.scale(across, (width - last.width) / 2))
      pitch = c.profile.maximum_bridge
      {a, b} = f.anchor_lengths_mm
      left = missing_anchor(a, c.profile)
      right = missing_anchor(b, c.profile)
      available = span - (left + right) * c.landing
      count = max(0, ceil((available - pitch) / (pitch + c.landing)))
      n = count + left + right

      cond do
        n + length(footprints) > @max_ribs ->
          {:halt, {:error, :support_limit}}

        width + @epsilon < c.line or n * c.landing > span + @epsilon ->
          {:halt, {:error, :insufficient_space}}

        true ->
          spacing = (available + c.landing) / (count + 1)

          items =
            for i <- (1 - left)..(count + right)//1 do
              offset = (left - 0.5) * c.landing + spacing * i
              {Plane.add(start, Plane.scale(f.direction, offset)), across, width}
            end

          {:cont, {:ok, items ++ footprints}}
      end
    end)
  end

  defp missing_anchor(length, p) do
    if Smith.Inspection.LayerCoverage.anchored?(length, p.bridge_anchor), do: 0, else: 1
  end

  defp rib({point, across, width}, c) do
    {_, _, height} = PrintPlacement.point(c.placement, point)
    bed = Plane.sub(point, Plane.scale(c.up, height))

    with true <- height > c.gap + c.profile.layer_height - @epsilon,
         {:ok, probe} <- OCEx.edge(bed, point),
         {:ok, material} <- OCEx.common(probe, c.shape),
         {:ok, vertices} <- OCEx.vertices(material),
         {:ok, points} <- Geometry.collect(vertices, &OCEx.point/1),
         below = Enum.filter(points, &(Plane.dot(Plane.sub(point, &1), c.up) > @epsilon)),
         bottom = Enum.max_by([bed | below], &Plane.dot(&1, c.up)),
         true <-
           Plane.dot(Plane.sub(point, bottom), c.up) >= c.gap + c.profile.layer_height - 1.0e-9,
         :ok <- footing(bottom, bed, across, width, c) do
      case Support.rib(
             from: bottom,
             to: point,
             width_direction: across,
             width: max(width, c.line),
             thickness: c.landing,
             contact_gap: c.gap,
             profile: c.profile
           ) do
        %Support{} = support -> {:ok, support}
        error -> error
      end
    else
      false -> {:error, :insufficient_space}
      error -> error
    end
  end

  defp footing(bed, bed, _, _, _), do: :ok

  defp footing(bottom, _, across, width, c) do
    side = Plane.scale(across, width / 2)
    along = Plane.scale(RayTree.cross(c.up, across), c.landing / 2)

    corners =
      for {a, b} <- [{1, 1}, {1, -1}, {-1, -1}, {-1, 1}] do
        bottom |> Plane.add(Plane.scale(side, a)) |> Plane.add(Plane.scale(along, b))
      end

    with {:ok, face} <- Smith.polygon(corners) |> Smith.evaluate(),
         {:ok, common} <- OCEx.common(face.shape, c.shape),
         {:ok, area} <- OCEx.area(common) do
      if area >= width * c.landing * (1 - 1.0e-8), do: :ok, else: {:error, :incomplete_footing}
    end
  end

  defp verify(_, _, [], :error), do: :ok

  defp verify(source, profile, ribs, removal) do
    print = source |> Print.new(profile: profile) |> Print.support(ribs)

    with {:ok, setup} <- Print.prepare(print) do
      case removal do
        :error ->
          :ok

        {:ok, direction} ->
          with {:ok, _} <- Geometry.unit(direction) do
            Enum.reduce_while(setup.supports, :ok, fn support, _ ->
              obstacles = [setup.finished | List.delete(setup.supports, support)]

              case Support.removal(support, against: obstacles, direction: direction) do
                {:ok, %{status: :passed}} -> {:cont, :ok}
                {:ok, _} -> {:halt, {:error, :blocked_removal}}
                error -> {:halt, error}
              end
            end)
          end
      end
    end
  end
end
