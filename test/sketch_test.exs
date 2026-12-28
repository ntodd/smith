defmodule Smith.SketchTest do
  use ExUnit.Case, async: true
  alias Smith.{Plane, Sketch}

  defp volume(recipe) do
    assert {:ok, result} = Smith.evaluate(recipe)
    assert {:ok, true} = OCEx.valid?(result.shape)
    assert {:ok, volume} = OCEx.volume(result.shape)
    volume
  end

  test "principal planes have explicit right-handed local axes and offsets" do
    assert {:ok, {2.0, 3.0, 5.0}} = Plane.to_world(Plane.xy(z: 5), {2, 3})
    assert {:ok, {5.0, 2.0, 3.0}} = Plane.to_world(Plane.yz(x: 5), {2, 3})
    assert {:ok, {2.0, 5.0, 3.0}} = Plane.to_world(Plane.xz(y: 5), {2, 3})
    assert Plane.normal(Plane.xz()) == {:ok, {0.0, -1.0, 0.0}}
    plane = Plane.new(origin: {10, 20, 30}, normal: {1, 1, 1}, x_direction: {1, -1, 0})
    assert {:ok, {x, y, z}} = Plane.to_world(plane, {2, 3})
    assert_in_delta x - 10 + (y - 20) + (z - 30), 0, 1.0e-10
    assert_in_delta :math.pow(x - 10, 2) + :math.pow(y - 20, 2) + :math.pow(z - 30, 2), 13, 1.0e-9
  end

  test "rectangles center by default and alignment places their local bounds explicitly" do
    assert {:ok, centered} = Sketch.rectangle(4, 6) |> Smith.extrude(2) |> Smith.evaluate()
    assert OCEx.bounds(centered.shape) == {:ok, {{-2.0, -3.0, 0.0}, {2.0, 3.0, 2.0}}}

    assert {:ok, aligned} =
             Sketch.rectangle(4, 6, align: {:min, :max}, at: {10, 20})
             |> Smith.extrude(2)
             |> Smith.evaluate()

    assert OCEx.bounds(aligned.shape) == {:ok, {{10.0, 14.0, 0.0}, {14.0, 20.0, 2.0}}}
    assert_in_delta volume(Sketch.rectangle(4, 6) |> Smith.extrude(2)), 48, 1.0e-9
  end

  test "circle alignment and negative extrusion respect the plane normal" do
    recipe = Sketch.circle(2, align: {:min, :max}, on: Plane.yz(x: 10)) |> Smith.extrude(-5)
    assert {:ok, result} = Smith.evaluate(recipe)
    assert {:ok, {{lx, ly, lz}, {hx, hy, hz}}} = OCEx.bounds(result.shape)

    for {actual, expected} <- [{lx, 5}, {hx, 10}, {ly, 0}, {hy, 4}, {lz, -4}, {hz, 0}],
        do: assert_in_delta(actual, expected, 1.0e-7)

    assert_in_delta volume(recipe), 20 * :math.pi(), 1.0e-7
  end

  test "a sketch can be reused on arbitrary planes without changing its original" do
    sketch = Sketch.rectangle(4, 6)

    for plane <- [
          Plane.xz(y: 8),
          Plane.new(normal: {0, 0, -1}),
          Plane.new(origin: {10, -20, 30}, normal: {1, 2, 3}, x_direction: {0, 1, 0})
        ] do
      recipe = sketch |> Sketch.on(plane) |> Smith.extrude(5)
      assert_in_delta volume(recipe), 120, 1.0e-7
      {:ok, result} = Smith.evaluate(recipe)
      {:ok, center} = OCEx.center_of_mass(result.shape)
      {:ok, origin} = Plane.to_world(plane, {0, 0})
      {:ok, normal} = Plane.normal(plane)
      {:ok, vertices} = OCEx.vertices(result.shape)

      points =
        Enum.map(vertices, fn vertex ->
          {:ok, point} = OCEx.point(vertex)
          point
        end)

      for {local_axis, low, high} <- [{{1, 0}, -2, 2}, {{0, 1}, -3, 3}] do
        {:ok, endpoint} = Plane.to_world(plane, local_axis)
        direction = for i <- 0..2, do: elem(endpoint, i) - elem(origin, i)

        projections =
          Enum.map(points, fn point ->
            Enum.with_index(direction)
            |> Enum.map(fn {component, i} -> (elem(point, i) - elem(origin, i)) * component end)
            |> Enum.sum()
          end)

        assert_in_delta Enum.min(projections), low, 1.0e-7
        assert_in_delta Enum.max(projections), high, 1.0e-7
      end

      for i <- 0..2,
          do: assert_in_delta(elem(center, i), elem(origin, i) + elem(normal, i) * 2.5, 1.0e-7)
    end

    assert {:ok, face} = Smith.evaluate(sketch)
    assert {:ok, area} = OCEx.area(face.shape)
    assert_in_delta area, 24, 1.0e-8
    assert OCEx.bounds(face.shape) == {:ok, {{-2.0, -3.0, 0.0}, {2.0, 3.0, 0.0}}}
  end

  test "polygon winding does not reverse scalar extrusion and alignment preserves polygon shape" do
    points = [{0, 0}, {4, 0}, {0, 3}]

    for polygon <- [points, Enum.reverse(points)] do
      sketch = Sketch.polygon(polygon, align: {:center, :center}, on: Plane.xy(z: 7))
      assert_in_delta volume(Smith.extrude(sketch, 2)), 12, 1.0e-8
      {:ok, result} = sketch |> Smith.extrude(2) |> Smith.evaluate()
      {:ok, {{_, _, low}, {_, _, high}}} = OCEx.bounds(result.shape)
      assert_in_delta low, 7, 1.0e-8
      assert_in_delta high, 9, 1.0e-8
    end
  end

  test "ordered local line and arc profiles extrude in their plane" do
    sketch =
      Sketch.profile(
        [
          Sketch.arc({0, 0}, 2, 0, 180),
          Sketch.line({-2, 0}, {2, 0})
        ],
        on: Plane.yz(x: 5)
      )

    assert_in_delta volume(Smith.extrude(sketch, 3)), 6 * :math.pi(), 1.0e-7

    assert {:error, _} =
             Sketch.profile([Sketch.line({0, 0}, {1, 0})]) |> Smith.extrude(2) |> Smith.evaluate()
  end

  test "sketch corner fillets have analytic rounded-rectangle area on any plane" do
    for plane <- [Plane.xy(), Plane.new(normal: {1, 2, 3}, x_direction: {1, 0, 0})] do
      recipe = Sketch.rectangle(10, 8, on: plane) |> Sketch.fillet(radius: 2) |> Smith.extrude(3)
      assert_in_delta volume(recipe), (80 - (4 - :math.pi()) * 4) * 3, 1.0e-6
    end

    for points <- [[{0, 0}, {10, 0}, {10, 8}, {0, 8}], [{0, 8}, {10, 8}, {10, 0}, {0, 0}]] do
      assert_in_delta volume(
                        Sketch.polygon(points)
                        |> Sketch.fillet(radius: 2)
                        |> Smith.extrude(3)
                      ),
                      (80 - (4 - :math.pi()) * 4) * 3,
                      1.0e-6
    end
  end

  test "convex triangle fillets use each corner angle" do
    height = 5 * :math.sqrt(3)

    recipe =
      Sketch.polygon([{0, 0}, {10, 0}, {5, height}])
      |> Sketch.fillet(radius: 1)
      |> Smith.extrude(2)

    expected = (25 * :math.sqrt(3) - (3 * :math.sqrt(3) - :math.pi())) * 2
    assert_in_delta volume(recipe), expected, 1.0e-6
  end

  test "inside rounds on an L are tangent in either winding and sketch plane" do
    points = [{0, 0}, {12, 0}, {12, 4}, {4, 4}, {4, 12}, {0, 12}]

    for plane <- [Plane.xy(), Plane.yz(x: 10)], polygon <- [points, Enum.reverse(points)] do
      sketch = Sketch.polygon(polygon, on: plane) |> Sketch.fillet(radius: 1)
      assert_in_delta volume(Smith.extrude(sketch, 3)), 3 * (76 + :math.pi()), 1.0e-6

      assert {:ok, face} = Smith.evaluate(sketch)
      assert {:ok, arcs} = Smith.edges(face, Smith.Selector.type(:circle))
      assert length(arcs) == 6
      {:ok, center} = Plane.to_world(plane, {5, 5})

      assert [inside] =
               Enum.filter(arcs, fn arc ->
                 {:ok, info} = OCEx.edge_info(arc)
                 near?(info.center, center)
               end)

      assert {:ok, info} = OCEx.edge_info(inside)
      assert_in_delta info.radius, 1, 1.0e-8
      assert_in_delta info.length, :math.pi() / 2, 1.0e-8
      {:ok, origin} = Plane.to_world(plane, {0, 0})

      for {fraction, point, direction} <- [{0, {5, 4}, {-1, 0}}, {1, {4, 5}, {0, 1}}] do
        {:ok, expected} = Plane.to_world(plane, point)
        {:ok, tip} = Plane.to_world(plane, direction)
        assert {:ok, sample} = OCEx.edge_sample(inside, fraction)
        assert near?(sample.point, expected)
        assert near?(sample.tangent, Smith.Geometry.vector(tip, origin))
      end
    end
  end

  defp near?(a, b), do: Smith.Geometry.norm(Smith.Geometry.vector(a, b)) < 1.0e-7

  test "an oblique notch retains the straight runs between tangent arcs" do
    points = [{0, 0}, {24, 0}, {24, 14}, {18, 14}, {12, 6}, {6, 14}, {0, 14}]
    sketch = Sketch.polygon(points) |> Sketch.fillet(radius: 1)
    assert {:ok, face} = Smith.evaluate(sketch)
    assert {:ok, lines} = Smith.edges(face, Smith.Selector.type(:line))
    # Each 6-8-10 slope loses 1/2 at its shoulder and 4/3 at the reflex tip.
    lengths = for line <- lines, {:ok, length} = OCEx.length(line), do: length
    assert length(lengths) == 7
    assert Enum.all?(lengths, &(&1 > 0))
    assert Enum.count(lengths, &(abs(&1 - (10 - 0.5 - 4 / 3)) < 1.0e-7)) == 2
  end

  test "an asymmetric notch offsets the area lost at its two different shoulders" do
    points = [{0, 0}, {4, 0}, {2, 1}, {4, 4}, {0, 4}]
    sketch = Sketch.polygon(points) |> Sketch.fillet(radius: 0.1)
    # The three turns on the right have signed half-angle tangents
    # derived from the 2:1 and 2:3 slopes. The two left corners are square.
    bottom = :math.sqrt(5) + 2
    top = (:math.sqrt(13) + 2) / 3
    notch = -8 / (:math.sqrt(65) - 1)
    expected = 12 - 0.01 * (2 + bottom + top + notch - :math.pi())
    assert_in_delta volume(Smith.extrude(sketch, 1)), expected, 1.0e-7
  end

  test "rounding cannot hide a crossing or contact between nonadjacent edges" do
    # The two facing tips would be separated once rounded. The source must be simple too.
    # For a positive gap the closest tips are sqrt(2) * gap apart.
    for gap <- [-0.1, 0, 5.0e-8, 8.0e-8, 0.1] do
      points = [
        {0, 0},
        {-6, 0},
        {-6, -12},
        {12, -12},
        {12, 6},
        {gap, 6},
        {gap, gap},
        {6, gap},
        {6, -6},
        {0, -6}
      ]

      recipe = Sketch.polygon(points) |> Sketch.fillet(radius: 1) |> Smith.extrude(2)

      if gap * :math.sqrt(2) > 1.0e-7 do
        expected = 2 * (248 - 12 * gap + gap * gap + :math.pi())
        assert_in_delta volume(recipe), expected, 1.0e-6
      else
        assert {:error, %Smith.Error{operation: :sketch_extrude, reason: :invalid_fillet}} =
                 Smith.evaluate(recipe)
      end
    end
  end

  test "a notch touching a nonadjacent slope stays invalid under translation and reversal" do
    # The line from (0,0) to (6,8) passes through the original tip at (3,4).
    for dx <- [0, 1.0e-9, 0.0001], at <- [{0, 0}, {0.1, 0.1}] do
      points = [{0, 0}, {6, 8}, {12, 8}, {3 + dx, 4}, {12, 0}]

      for polygon <- [points, Enum.reverse(points)] do
        sketch = Sketch.polygon(polygon, at: at) |> Sketch.fillet(radius: 1)

        if dx == 0.0001 do
          assert {:ok, _} = Smith.evaluate(sketch)
        else
          assert {:error, %Smith.Error{reason: :invalid_fillet}} = Smith.evaluate(sketch)
        end
      end
    end
  end

  test "shallow turns in both directions retain their short circular arcs" do
    # A small sweep can have a shorter arc than the minimum straight edge.
    for y <- [-1.0e-7, 1.0e-7] do
      points = [{0, 0}, {10, y}, {20, 0}, {20, 10}, {0, 10}]
      sketch = Sketch.polygon(points) |> Sketch.fillet(radius: 1)
      assert {:ok, face} = Smith.evaluate(sketch)
      assert {:ok, arcs} = Smith.edges(face, Smith.Selector.type(:circle))
      assert length(arcs) == 5
      lengths = for arc <- arcs, {:ok, length} = OCEx.length(arc), do: length
      assert_in_delta Enum.min(lengths), 2.0e-8, 1.0e-10
      # The shallow triangle changes area by 10*y. The difference in
      # rounding at its three corners is below 2e-8 mm².
      assert_in_delta volume(Smith.extrude(sketch, 1)), 196 + :math.pi() - 10 * y, 1.0e-7
    end
  end

  test "invalid corners, exhausted edges and unsupported profiles keep tagged errors" do
    for points <- [
          [{0, 0}, {8, 0}, {8, 0}, {8, 6}, {0, 6}],
          [{0, 0}, {4, 0}, {8, 0}, {8, 6}, {0, 6}],
          [{0, 0}, {8, 0}, {4, 0}, {4, 6}, {0, 6}],
          [{0, 0}, {8, 0}, {8, 4}, {6, 4}, {6, 10}, {0, 10}],
          [{0, 0}, {8, 0}, {8, 4}, {7, 4}, {7, 10}, {0, 10}],
          [{0, 0}, {12, 10}, {0, 10}, {8, 0}]
        ] do
      assert {:error, %Smith.Error{reason: :invalid_fillet}} =
               Sketch.polygon(points) |> Sketch.fillet(radius: 1) |> Smith.evaluate()
    end

    for radius <- [1.0e-8, 1.0e308] do
      assert {:error, %Smith.Error{reason: :invalid_fillet}} =
               Sketch.polygon([{0, 0}, {10, 0}, {1, 4}])
               |> Sketch.fillet(radius: radius)
               |> Smith.evaluate()
    end

    for sketch <- [Sketch.circle(4), Sketch.profile([Sketch.arc({0, 0}, 4, 0, 360)])] do
      assert {:error, %Smith.Error{reason: :unsupported_sketch_fillet}} =
               sketch |> Sketch.fillet(radius: 1) |> Smith.evaluate()
    end
  end

  @tag :tmp_dir
  test "rounded sketches and plane holes export verified printable files", %{tmp_dir: root} do
    plane = Plane.yz(x: 10)

    model =
      Sketch.rectangle(10, 8, on: plane)
      |> Sketch.fillet(radius: 1)
      |> Smith.extrude(3)
      |> Smith.hole(on: plane, at: {2, 1}, diameter: 2, through: :all)

    assert {:ok, result} = Smith.evaluate(model)

    assert {:ok, files} =
             Smith.export(result, root,
               name: "rounded",
               print_rotation: {{0, 1, 0}, -90},
               on_bed: true
             )

    assert files.verification.mesh.watertight
    assert files.verification.mesh.winding_consistent
    assert files.verification.mesh.components == 1
    assert files.verification.step_relative_volume_error < 1.0e-6
    assert {:ok, _} = :zip.extract(File.read!(files.three_mf), [:memory])
    assert_in_delta volume(model), (80 - (4 - :math.pi()) - :math.pi()) * 3, 1.0e-6
  end

  test "sketch validation returns tagged evaluation errors for unsupported or degenerate inputs" do
    invalid = [
      Sketch.rectangle(0, 2),
      Sketch.circle(-1),
      Sketch.rectangle(2, 3, typo: true),
      Sketch.circle(2, align: :bad),
      Sketch.polygon([{0, 0}, {1, 1}]),
      Sketch.polygon([{0, 0}, {2, 2}, {0, 2}, {2, 0}]),
      Sketch.rectangle(4, 6) |> Sketch.fillet(radius: 3),
      Sketch.circle(4) |> Sketch.fillet(radius: 1),
      Sketch.rectangle(4, 6) |> Sketch.fillet(nil),
      Sketch.rectangle(4, 6) |> Sketch.on(false),
      Sketch.rectangle(4, 6) |> Sketch.fillet(radius: -1),
      Sketch.rectangle(4, 6, on: Plane.new(normal: {0, 0, 0})),
      Sketch.rectangle(4, 6, on: Plane.new(normal: {1, 0, 0}, x_direction: {1, 0, 0})),
      Sketch.rectangle(4, 6, on: Plane.xy(z: 3, origin: {0, 0, 0})),
      Sketch.rectangle(4, 6, on: Plane.xy(typo: 1))
    ]

    for sketch <- invalid,
        do: assert({:error, %Smith.Error{}} = sketch |> Smith.extrude(2) |> Smith.evaluate())

    for height <- [0, :bad],
        do:
          assert(
            {:error, %Smith.Error{}} =
              Sketch.rectangle(2, 3) |> Smith.extrude(height) |> Smith.evaluate()
          )

    assert {:error, _} = Plane.to_world(Plane.xy(), {1, :bad})
  end
end
