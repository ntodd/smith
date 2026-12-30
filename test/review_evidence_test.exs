defmodule Smith.ReviewEvidenceTest do
  use ExUnit.Case, async: true
  alias Smith.{Assembly, Inspection, Review, ReviewFile}
  @moduletag :tmp_dir

  @slide [joint: :pin, offset: {7, 1}, tolerance: 0, resolution: 1]

  defp fixture(opts \\ []) do
    plane = Keyword.get(opts, :plane, :xy)

    recipe =
      Assembly.new(:slide)
      |> Assembly.part(:base, Smith.box(1, 1, 1, at: {5, 0, 0}))
      |> Assembly.part(:rod, Smith.box(1, 1, 1))
      |> Assembly.reference(:stop, Smith.box(1, 1, 1, at: {0, 0, Keyword.get(opts, :stop, 4)}))
      |> Assembly.joint(:rail, on: :base, at: plane)
      |> Assembly.joint(:pin, on: :rod, at: plane)
      |> Assembly.connect(:pin,
        to: :rail,
        kind: :cylindrical,
        limits: [offset: {0, Keyword.get(opts, :limit, 8)}, angle: {-90, 90}]
      )

    {:ok, result} = Smith.evaluate(recipe)
    result
  end

  defp export(source, dir, reports, opts \\ []) do
    path = Path.join(dir, "review.html")
    assert {:ok, _} = Review.export(source, [path: path, inspections: reports] ++ opts)
    data = ReviewFile.read!(path)
    [scene] = data["variants"]
    {Map.new(scene["inspections"], &{&1["name"], &1}), data["meshes"]}
  end

  test "print evidence retains measurements and rejects stale process context", %{tmp_dir: dir} do
    model = Smith.box(3, 4, 2, at: {1, 2, 3})
    profile = Smith.PrintProfile.preset(:petg)

    {:ok, r} =
      Inspection.printability(model,
        profile: profile,
        checks: [:unsupported_islands],
        on_bed: false
      )

    {reports, _} = export(model, dir, %{print: r})
    report = reports["print"]
    assert report["profile"]["revision"] == profile.revision
    assert report["placement"]["on_bed"] == false
    assert [%{"findings" => [finding]}] = report["checks"]
    assert finding["status"] == "failed"
    assert finding["supported_ends"] == 0
    assert_in_delta finding["area_mm2"], 12, 1.0e-6
    refute Map.has_key?(finding, "lanes")

    for stale <- [
          %{r | profile: Smith.PrintProfile.preset(:pla)},
          %{r | placement: nil},
          %{r | profile: %{profile | maximum_bridge: 75}}
        ] do
      assert {:error, :revision_mismatch} =
               Review.export(model,
                 path: Path.join(dir, "wrong.html"),
                 inspections: %{print: stale}
               )
    end
  end

  test "whole-print evidence survives a region named model but not a swapped placement", %{
    tmp_dir: dir
  } do
    part =
      Smith.Part.new(:coupon)
      |> Smith.Part.region(:model, Smith.box(3, 4, 0.4),
        material: Smith.Material.new(:ink, color: "#336699")
      )

    {:ok, r} = Inspection.printability(part, checks: [:floor_thickness])
    {reports, _} = export(part, dir, %{check: r})
    assert [%{"status" => "failed"}] = reports["check"]["checks"]

    {:ok, rotated} =
      Inspection.printability(part, checks: [:floor_thickness], build_direction: {1, 0, 0})

    assert {:error, :revision_mismatch} =
             Review.export(part,
               path: Path.join(dir, "swapped.html"),
               inspections: %{print: %{r | placement: rotated.placement}}
             )
  end

  test "a known thickness failure survives incomplete coverage", %{tmp_dir: dir} do
    model = Smith.box(1, 1, 1)

    {:ok, r} =
      Inspection.run(%{part: model},
        checks: [{:thickness, :part, minimum: 2, resolution: 2, max_samples: 2}]
      )

    {reports, _} = export(model, dir, %{probe: r})
    [check] = reports["probe"]["checks"]
    assert check["status"] == "error"
    assert check["measurement_status"] == "failed"
    assert_in_delta check["measured"], 1, 1.0e-6
    assert check["point_a"] != check["point_b"]
  end

  test "descending joint events preserve absolute coordinates and native world intersections", %{
    tmp_dir: dir
  } do
    source = fixture()
    opts = @slide ++ [method: :sampled, against: [:stop]]
    assert {:ok, path} = Inspection.travel(source, opts)
    assert {:ok, hit} = Inspection.interference(path, at: :first_interference)

    {reports, meshes} =
      export(source, dir, %{pin: path}, references: true, controls: [:pin])

    report = reports["pin"]
    assert report["analysis"]["coverage"] == "sampled"
    assert report["analysis"]["clearance_lower_bound"] == nil
    assert report["range"] == [7, 1]
    assert report["slider"] == "pin.offset"
    event = Enum.find(report["events"], &(&1["kind"] == "first_interference"))
    assert event["against"] == "stop"
    assert event["value"] == 4
    assert_in_delta event["interference_mm3"], 1, 1.0e-6
    assert event["mesh"] == hit.revision
    assert Map.has_key?(meshes, hit.revision)
  end

  test "a joint without controls carries its installed coordinate, not the start of travel", %{
    tmp_dir: dir
  } do
    source = fixture()
    assert {:ok, clear} = Inspection.travel(source, @slide ++ [against: [:base]])
    {reports, _} = export(source, dir, %{guide: clear})
    assert reports["guide"]["slider"] == nil
    assert reports["guide"]["joint"]["initial"] == 0
    refute Enum.any?(reports["guide"]["events"], & &1["jump"])

    assert {:error, :revision_mismatch} =
             Review.export(source,
               path: Path.join(dir, "stale.html"),
               inspections: %{guide: put_in(clear, [:joint, :initial], 7)}
             )
  end

  test "a continuous bound and an exhausted budget remain distinct", %{tmp_dir: dir} do
    source = fixture()
    opts = @slide ++ [against: [:base]]
    assert {:ok, clear} = Inspection.travel(source, opts)
    assert {:ok, limited} = Inspection.travel(source, opts ++ [max_evaluations: 1])
    {reports, _} = export(source, dir, %{guide: clear, limited: limited}, controls: [:pin])
    assert reports["guide"]["analysis"]["coverage"] == "continuous"
    assert_in_delta reports["guide"]["analysis"]["clearance_lower_bound"], 4, 1.0e-5
    assert reports["limited"]["analysis"]["coverage"] == "inconclusive"
    assert reports["limited"]["reason"] == "evaluation_limit"
    assert reports["limited"]["analysis"]["exhausted"]
    assert [%{"from" => 0, "to" => 6}] = reports["limited"]["analysis"]["unresolved_intervals"]
  end

  test "same installed shape does not authenticate changed frames, limits, references or snapshots",
       %{
         tmp_dir: dir
       } do
    source = fixture()
    opts = @slide ++ [method: :sampled, against: [:stop]]
    assert {:ok, travel} = Inspection.travel(source, opts)
    path = Path.join(dir, "review.html")

    for altered <- [fixture(stop: 6), fixture(plane: :yz), fixture(limit: 9)] do
      assert source.revision == altered.revision

      assert {:error, :revision_mismatch} =
               Review.export(altered, path: path, references: true, inspections: %{pin: travel})
    end

    for stale <- [
          put_in(travel, [:sources, :moving], travel.sources.obstacles["stop"]),
          put_in(travel, [:joint, :obstacles, "stop"], source.revision),
          put_in(travel, [:motion, :direction], {1, 0, 0})
        ] do
      assert {:error, :revision_mismatch} =
               Review.export(source, path: path, references: true, inspections: %{pin: stale})
    end

    refute File.exists?(path)
  end

  test "named checks include measured samples and replayable joint failures without raw sources",
       %{
         tmp_dir: dir
       } do
    source = fixture()
    {:ok, rod} = Assembly.fetch(source, :rod)

    checks = [
      {:wall_thickness, :rod, minimum: 2, tolerance: 0},
      {:travel, :assembly, [:stop], @slide ++ [method: :sampled]}
    ]

    assert {:ok, run} = Inspection.run(%{assembly: source, rod: rod}, checks: checks)
    {reports, meshes} = export(source, dir, %{fit: run}, references: true, controls: [:pin])
    [wall, travel] = reports["fit"]["checks"]
    assert wall["status"] == "failed"
    assert_in_delta wall["measured"], 1, 1.0e-6
    assert wall["sampling"]["samples"] > 0
    assert travel["slider"] == "pin.offset"
    event = Enum.find(travel["events"], &(&1["kind"] == "first_interference"))
    assert Map.has_key?(meshes, event["mesh"])
    refute Map.has_key?(reports["fit"], "sources")
  end

  test "a cut carries measured floor, wall, extraction coverage and actual removed material", %{
    tmp_dir: dir
  } do
    stock = Smith.box(18, 18, 10)
    tool = Smith.box(4, 4, 3, at: {7, 7, 3})

    assert {:ok, cut} =
             Inspection.pocket(stock, tool,
               clearance: 0.5,
               minimum_floor: 3,
               method: :sampled,
               resolution: 2
             )

    assert {:ok, change} = Inspection.compare(stock, cut.result)
    {reports, meshes} = export(cut.result, dir, %{floor: cut, changes: change})
    assert reports["floor"]["violations"] == ["insufficient_floor"]
    assert_in_delta reports["floor"]["minimum_floor"], 2.5, 1.0e-6
    assert_in_delta reports["floor"]["minimum_wall"], 6.5, 1.0e-6
    assert [%{"analysis" => %{"coverage" => "sampled"}}] = reports["floor"]["travel"]
    assert reports["changes"]["removed"] == change.removed.revision
    assert Map.has_key?(meshes, change.removed.revision)
    assert reports["changes"]["added"] == nil
  end

  test "unrelated diagnostic solids and edited volumes are rejected before export", %{
    tmp_dir: dir
  } do
    stock = Smith.box(18, 18, 10)
    tool = Smith.box(4, 4, 3, at: {7, 7, 3})
    assert {:ok, cut} = Inspection.pocket(stock, tool, method: :sampled, resolution: 2)
    assert {:ok, change} = Inspection.compare(stock, Smith.box(18, 18, 10, at: {1, 0, 0}))
    assert {:ok, unrelated} = Smith.evaluate(Smith.box(4, 4, 7, at: {30, 0, 0}))
    path = Path.join(dir, "review.html")

    for stale <- [
          %{change | added: change.removed},
          %{change | removed: change.added},
          Map.delete(change, :added_revision),
          %{change | added_mm3: 0},
          %{change | removed_mm3: change.removed_mm3 + 1},
          %{cut | removed: unrelated},
          Map.delete(cut, :removed_revision),
          %{cut | removed_volume_mm3: cut.removed_volume_mm3 + 1}
        ] do
      assert {:error, :revision_mismatch} =
               Review.export(stock, path: path, inspections: %{diagnostic: stale})
    end

    refute File.exists?(path)
  end

  test "uninstalled extras cannot supply installed checks or the after stage", %{tmp_dir: dir} do
    recipe =
      Assembly.new(:kit)
      |> Assembly.part(:base, Smith.box(1, 1, 1))
      |> Assembly.part(:coupon, Smith.box(2, 2, 2, at: {5, 0, 0}), installed: false)
      |> Assembly.part(:spare, Smith.box(1, 1, 1), installed: false)

    assert {:ok, assembly} = Smith.evaluate(recipe)
    assert {:ok, base} = Assembly.fetch(assembly, :base)
    assert {:ok, coupon} = Assembly.fetch(assembly, :coupon)
    assert {:ok, spare} = Assembly.fetch(assembly, :spare)

    for {name, extra} <- [coupon: coupon, spare: spare] do
      assert {:ok, run} =
               Inspection.run(%{:base => base, name => extra},
                 checks: [{:clearance, :base, name, [minimum: 0, tolerance: 1.0e-7]}]
               )

      assert {:error, :revision_mismatch} =
               Review.export(assembly,
                 path: Path.join(dir, "review.html"),
                 inspections: %{fit: run}
               )
    end

    assert {:ok, change} = Inspection.compare(base, coupon)
    {reports, _} = export(assembly, dir, %{change: change})
    assert reports["change"]["stage"] == "before"
  end

  test "a free rotation retains degrees and gap units without inventing a joint", %{tmp_dir: dir} do
    source = fixture()
    {:ok, rod} = Assembly.fetch(source, :rod)
    {:ok, base} = Assembly.fetch(source, :base)

    assert {:ok, turn} =
             Inspection.travel(rod,
               against: %{base: base},
               axis: {0, 0, 1},
               origin: {0, 0, 0},
               angle: -90,
               resolution: 1.2,
               tolerance: 0,
               method: :sampled
             )

    {reports, _} = export(source, dir, %{turn: turn})
    assert reports["turn"]["unit"] == "degrees"
    assert reports["turn"]["motion"]["angle"] == -90
    assert reports["turn"]["slider"] == nil
    assert [%{"jump" => false, "measured" => gap}] = reports["turn"]["events"]
    assert_in_delta gap, 5 - :math.sqrt(2), 1.0e-6
  end

  test "a shared model cannot legitimize another stale source or an unrelated comparison", %{
    tmp_dir: dir
  } do
    assembly = fixture()
    {:ok, rod} = Assembly.fetch(assembly, :rod)
    other = Smith.box(2, 2, 2)
    {:ok, run} = Inspection.run(%{rod: rod, base: other})
    {:ok, change} = Inspection.compare(other, Smith.box(3, 3, 3))

    for report <- [run, change] do
      assert {:error, :revision_mismatch} =
               Review.export(assembly,
                 path: Path.join(dir, "review.html"),
                 inspections: %{fit: report}
               )
    end
  end
end
