defmodule Smith.PrintTest do
  use ExUnit.Case, async: true
  import Smith.Test.ThreeMF
  alias Smith.{Material, Mesh, Part, Print, PrintProfile, Support}

  defp ceiling, do: Smith.box(10, 4, 2, at: {0, 0, 10})

  defp rib(x, opts \\ []) do
    Support.rib([from: {x, 2, 0}, to: {x, 2, 10}, width: 2, thickness: 1] ++ opts)
  end

  test "preparation accepts both recipes and pre-evaluated supports without changing the finished model" do
    profile = PrintProfile.new(:draft, contact_gap: 0.4)
    assert {:ok, finished} = Smith.evaluate(ceiling())
    assert {:ok, right} = Support.evaluate(rib(8, contact_gap: 0.6))
    plain = Print.new(finished, profile: profile)
    print = Print.support(plain, [rib(2), right])

    assert {:ok, %{finished: ^finished, result: supported, supports: [left, ^right]}} =
             Print.prepare(print)

    assert_volume(left, 2 * 9.6)
    assert_volume(supported, 80 + 2 * (9.6 + 9.4))
    assert {:ok, %{supports: [], result: ^finished}} = Print.prepare(plain)
    assert_volume(finished, 80)
  end

  @tag :tmp_dir
  test "a contacting neck fuses in STL but stays independently identifiable in 3MF and verification",
       %{tmp_dir: root} do
    assert {:ok, finished} = Smith.evaluate(ceiling())
    profile = PrintProfile.preset(:pla)
    print = Print.new(finished, profile: profile) |> Print.support(rib(2, neck_width: 1))

    assert {:ok, files} =
             Smith.export(print, root, name: "braced", metadata: %{job: 7, print: :stale})

    assert is_nil(files.step)
    assert files.verification.mesh.watertight
    checks = files.stl |> File.read!() |> Mesh.from_stl() |> Mesh.inspect()
    assert checks.components == 1
    assert_in_delta checks.volume, 80 + 2 * 9.8 + 0.2, 1.0e-5

    report =
      files.stl
      |> Path.dirname()
      |> Path.join("verification.json")
      |> File.read!()
      |> JSON.decode!()

    assert report["job"] == 7
    assert report["print"]["finished_revision"] == finished.revision
    assert report["print"]["profile_revision"] == profile.revision

    assert [%{"kind" => "rib", "region" => region, "revision" => revision}] =
             report["print"]["supports"]

    assert Enum.any?(report["regions"], &(&1["name"] == region and &1["revision"] == revision))
    objects = files.three_mf |> model_xml() |> one("resources") |> children("object")
    assert Enum.any?(objects, &(&1.attrs["name"] == region))

    assert {:ok, installed} = Smith.export(finished, root, name: "installed", formats: [:step])
    assert {:ok, restored} = OCEx.read_step(installed.step)
    assert {:ok, volume} = OCEx.volume(restored)
    assert_in_delta volume, 80, 1.0e-6
  end

  @tag :tmp_dir
  test "STL and each 3MF material share print placement, preserving the air gap and region identities",
       %{tmp_dir: root} do
    part =
      Part.new(:ceiling)
      |> Part.region(:left, Smith.box(5, 4, 2, at: {0, 0, 10}),
        material: Material.new(:red, color: "#CC0000")
      )
      |> Part.region(:right, Smith.box(5, 4, 2, at: {5, 0, 10}),
        material: Material.new(:blue, color: "#0000BB")
      )

    print = part |> Print.new() |> Print.support(rib(2, contact_gap: 0.2))

    assert {:ok, files} =
             Print.export(print, root, name: "colored", print_rotation: {{0, 1, 0}, 90})

    stl = files.stl |> File.read!() |> Mesh.from_stl()
    assert Mesh.inspect(stl).components == 2
    assert_vertex(stl, {-6, -0.5, 7})
    assert_vertex(stl, {3.8, 0.5, 9})
    assert_vertex(stl, {4, 2, 0})

    archive = model_xml(files.three_mf)
    resources = one(archive, "resources")
    [%{region: name}] = files.verification.print.supports
    transform = one(one(archive, "build"), "item").attrs["transform"]
    materials = one(resources, "basematerials").children

    placed =
      for object <- children(resources, "object"),
          index = object.attrs["pindex"],
          index != nil,
          into: %{} do
        base = Enum.fetch!(materials, String.to_integer(index))
        {object.attrs["name"], {base.attrs["name"], read_mesh(one(object, "mesh"), transform)}}
      end

    assert %{
             "left" => {"red", left},
             "right" => {"blue", right},
             ^name => {support_material, brace}
           } = placed

    refute support_material in ["red", "blue"]
    assert_vertex(left, {4, 2, 10})
    assert_vertex(right, {4, 2, 0})
    assert_vertex(brace, {-6, -0.5, 7})
    assert_vertex(brace, {3.8, 0.5, 9})
  end

  test "an existing material tolerance cannot excuse overlapping a thin support" do
    part =
      Part.new(:ceiling, volume_tolerance: 5)
      |> Part.region("Support 1", ceiling(), material: Material.new(:Breakaway, color: "#0000AA"))

    print = Print.new(part)

    assert {:ok, %{result: placed, support_regions: [%{region: name}]}} =
             print |> Print.support(rib(2)) |> Print.prepare()

    refute name == "Support 1"
    assert [%{material: %{id: "Breakaway"}}, %{material: support_material}] = placed.regions
    refute support_material.id == "Breakaway"

    overlap = Support.tab(from: {2, 2, 9}, to: {2, 2, 10.5}, width: 2, thickness: 0.5)

    assert {:error, {:region_overlap, "Support 1", _, volume}} =
             print |> Print.support(overlap) |> Print.prepare()

    assert_in_delta volume, 0.5, 1.0e-7
  end

  test "preparation rejects incompatible profiles and bounds pairwise support checks" do
    print = Print.new(ceiling())
    petg = PrintProfile.preset(:petg)

    assert {:error, :profile_mismatch} =
             print |> Print.support(rib(2, profile: petg)) |> Print.prepare()

    assert {:error, :too_many_supports} = Print.support(print, List.duplicate(rib(2), 129))
  end

  @tag :tmp_dir
  test "overlap, stale evidence and unsupported formats cannot publish a print", %{tmp_dir: root} do
    plain = Print.new(ceiling())
    collision = Support.rib(from: {2, 2, 0}, to: {2, 2, 11}, width: 2, thickness: 1)

    assert {:error, {:region_overlap, _, _, volume}} =
             plain |> Print.support(collision) |> Print.prepare()

    assert_in_delta volume, 1.6, 1.0e-6
    double = plain |> Print.support(rib(2)) |> Print.support(rib(3))
    assert {:error, {:region_overlap, _, _, _}} = Print.export(double, root, name: "double")
    assert {:ok, support} = Support.evaluate(rib(2))

    assert {:error, :revision_mismatch} =
             plain |> Print.support([%{support | revision: "stale"}]) |> Print.prepare()

    assert {:error, _} = Print.support(plain, [rib(1), :not_geometry])
    assert {:error, _} = Print.new(ceiling(), profile: :invalid)

    assert {:error, _} =
             plain
             |> Print.support(rib(2))
             |> Print.export(root, name: "bad", formats: [:stl, :step])

    refute File.exists?(Path.join(root, "current.json"))
  end

  defp assert_volume(result, expected) do
    assert {:ok, volume} = OCEx.volume(result.shape)
    assert_in_delta volume, expected, 1.0e-6
  end

  defp assert_vertex(mesh, {x, y, z}) do
    assert Enum.any?(mesh.vertices, fn {a, b, c} ->
             abs(a - x) < 1.0e-5 and abs(b - y) < 1.0e-5 and abs(c - z) < 1.0e-5
           end)
  end
end
