defmodule Smith.Export do
  @moduledoc """
  Part bundles containing geometry files, a preview mesh, and check results.

  Use `Smith.export/3` or `write/3` with an evaluated part. Each call writes
  a new directory identified by the geometry revision and a random export
  ID. `current.json` points to the latest records by name; previous export
  directories remain available.

  Print placement affects STL and 3MF. STEP and BREP retain the evaluated
  geometry's placement. Print meshes are checked after STL serialization,
  and requested STEP files are reimported and measured. These checks catch
  common export failures; they do not establish dimensional fit, strength,
  printer settings, or freedom from every mesh self-intersection.

  See `write/3` for all options and returned fields, `mesh/3` for the
  precise checks, and the [exporting guide](exporting.html) for examples.
  Assembly exports go through `Smith.export/3`. This module's writers
  accept individual `Smith.Result` and `Smith.Part.Result` values.
  """
  alias Smith.{Geometry, Mesh, Options, Part, Plane, PrintPlacement, Result}
  @type source :: Result.t() | Part.Result.t()

  @doc """
  Writes a checked export bundle for an evaluated `Smith.Result` or `Smith.Part.Result`.

  A material part gets one multipart 3MF with named regions, one base
  material per material ID and a shared build transform. Each region is
  mesh-checked separately against the boundary shells of its solids, so
  an internal material can occupy a closed pocket. STEP, STL, BREP and the
  top-level display mesh use the union. The record adds `:regions` with colored display meshes,
  and verification includes each region's mesh checks and material.

  `root` is an output directory, created as needed. Returns
  `{:ok, record}` after writing files and updating `current.json`.
  `Smith.export/3` delegates here for individual results.

  ## Options

  | Option | Default | Meaning |
  | --- | --- | --- |
  | `:name` | Required | String starting with an ASCII letter/digit; remaining characters may also include `_` or `-` |
  | `:formats` | `[:step, :stl, :three_mf]` | Nonempty unique subset of these formats |
  | `:tolerance` | `0.03` | Print mesh linear deflection in mm |
  | `:angular_tolerance` | `0.5` | Print mesh angular deflection in radians |
  | `:step_tolerance` | `1.0e-6` | Relative STEP volume error threshold; greater than zero and at most `1.0e-5` |
  | `:print_rotation` | `nil` | `{axis, degrees}` about world zero |
  | `:build_direction` | None | Model-space bed normal to align with +Z instead of `:print_rotation` |
  | `:print_offset` | `{0, 0, 0}` | World translation after print rotation |
  | `:on_bed` | `false` | Centers rotated bounds in XY and puts minimum Z at zero |
  | `:display_orientation` | `:print` | `:print` or `:installed` orientation for the preview mesh |
  | `:display_offset` | `{0, 0, 0}` | World translation of the preview mesh only |
  | `:metadata` | `%{}` | JSON-encodable map added to the verification report |

  `:on_bed` cannot be combined with `:print_offset`. Linear and angular
  deflections must exceed 1.0e-7. Metadata tuples become JSON arrays;
  generated verification fields take precedence over colliding metadata keys.

  ## Files and returned record

  Files are placed under `root/name/revision/export_id/`. Requested formats
  produce `model.step`, `model.stl`, and `model.3mf`. `model.brep`,
  `model.json`, and `verification.json` are always written. STEP and BREP
  retain evaluated placement; STL and 3MF use print placement. 3MF contains
  millimeter geometry without printer or slicer settings.

  The record contains `:name`, `:revision`, `:export_id`, `:step`,
  `:stl`, `:three_mf`, native `:volume`, display `:mesh`, and
  `:verification`. Unrequested format paths are `nil`. Paths retain
  the form of `root`: use an absolute root if consuming them elsewhere.
  The display mesh uses fixed 0.03 mm / 0.5 rad settings, independently
  of print mesh settings. It has to pass the print mesh checks once its
  vertices are welded. If it does not, the display mesh has the triangles
  of the checked print mesh instead. Each region is handled on its own.
  Display meshes keep separate vertices per face, `:triangles_per_face`
  and `:face_types`. Vertices shared by faces have identical coordinates.

  ## Checks and failures

  The result's BREP must match its revision. All bundles run `mesh/3`
  checks, even STEP-only bundles. Each requested STEP is read back and
  checked for native validity, solid count, and relative volume error
  strictly below `:step_tolerance`. This is not a boundary-distance or
  dimensional comparison. 3MF is serialized from the checked mesh; it is
  not read back independently by this exporter.

  A wrong option returns a `Smith.Error` that names it. Other failures return
  `{:error, reason}`, including `:revision_mismatch`, `:invalid_metadata`,
  mesh/STEP check errors, and file-system errors. Without a valid display
  mesh the reason is `{:invalid_preview_mesh, reason}`. Failed exports may leave new files, but preserve the
  previous manifest and earlier export directories. Run writers to one
  root sequentially.
  """
  @spec write(source(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def write(result, root, opts)
      when is_binary(root) and (is_struct(result, Result) or is_struct(result, Part.Result)) do
    with {:ok, record} <- write_files(result, root, opts) |> Options.label(:export),
         {:ok, _} <- publish(record, root),
         do: {:ok, record}
  end

  def write(_, _, _), do: {:error, :invalid_argument}

  @doc """
  Writes several part bundles and publishes their records together.

  `entries` is a nonempty list of `{result, options}` pairs. Each result
  is a `Smith.Result` or `Smith.Part.Result`. Options follow `write/3`.
  Names must be distinct.
  Returns `{:ok, records}` in input order.

  Options without a distinct `:name` return a `Smith.Error` naming it. A part write failure
  returns `{:error, {:export_failed, name, reason}}`. Nothing is published
  until every bundle passes, although completed unpublished files may
  remain. This groups exports without creating a named assembly or ZIP.
  """
  @spec write_many([{source(), keyword()}], String.t()) :: {:ok, [map()]} | {:error, term()}
  def write_many(entries, root) when is_list(entries) and is_binary(root) do
    with {:ok, records} <- stage_many(entries, root),
         {:ok, _} <- publish(records, root),
         do: {:ok, records}
  end

  def write_many(_, _), do: {:error, :invalid_argument}

  # An assembly identifies its members in `identities`, in the order of the entries.
  @doc false
  def stage_many(entries, root, identities \\ []) do
    with :ok <- batch_options(entries),
         do:
           entries |> Enum.zip(Stream.concat(identities, Stream.cycle([%{}]))) |> write_all(root)
  end

  defp write_all(entries, root) do
    Enum.reduce_while(entries, {:ok, []}, fn {{result, opts}, identity}, {:ok, records} ->
      case write_files(result, root, opts, identity) |> Options.label(:export) do
        {:ok, record} -> {:cont, {:ok, [record | records]}}
        {:error, reason} -> {:halt, {:error, {:export_failed, opts[:name], reason}}}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      error -> error
    end
  end

  defp write_files(result, root, opts, identity \\ %{}) do
    with :ok <- options(opts),
         {:ok, brep} <- OCEx.to_brep(result.shape),
         :ok <- validate(result, brep),
         {:ok, metadata} <- metadata(Keyword.get(opts, :metadata, %{})),
         {:ok, printable, placement} <-
           PrintPlacement.settle(result.shape, PrintPlacement.options(opts)),
         {:ok, print} <-
           checked_mesh(
             printable,
             Keyword.get(opts, :tolerance, 0.03),
             Keyword.get(opts, :angular_tolerance, 0.5),
             :whole
           ),
         :ok <- check_bed(print, opts),
         {:ok, regions} <- regions(result, placement, opts),
         {:ok, display_mesh} <- union_preview(result.shape, printable, print, placement, opts),
         {:ok, volume} <- OCEx.volume(result.shape) do
      export_id = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
      directory = Path.join([root, opts[:name], result.revision, export_id])
      formats = Keyword.get(opts, :formats, [:step, :stl, :three_mf])
      step = if :step in formats, do: Path.join(directory, "model.step")
      stl = if :stl in formats, do: Path.join(directory, "model.stl")
      three_mf = if :three_mf in formats, do: Path.join(directory, "model.3mf")

      with :ok <- File.mkdir_p(directory),
           {:ok, step_error} <-
             verified_step(result.shape, step, Keyword.get(opts, :step_tolerance, 1.0e-6)),
           :ok <- File.write(Path.join(directory, "model.brep"), brep),
           :ok <- write_optional(stl, fn -> print.stl end),
           :ok <- write_optional(three_mf, fn -> three_mf(result, print, regions, placement) end) do
        record = %{
          name: opts[:name],
          revision: result.revision,
          export_id: export_id,
          step: step,
          stl: stl,
          three_mf: three_mf,
          volume: volume,
          mesh: display_mesh,
          verification:
            Map.merge(metadata, %{
              mesh: print.checks,
              print_placement: placement,
              step_relative_volume_error: step_error,
              step_volume_tolerance: Keyword.get(opts, :step_tolerance, 1.0e-6)
            })
        }

        record =
          record
          |> add_regions(result, regions)
          |> Map.update!(:verification, &Map.merge(&1, identity))

        with :ok <- File.write(Path.join(directory, "model.json"), encode(record)),
             :ok <-
               File.write(Path.join(directory, "verification.json"), encode(record.verification)),
             do: {:ok, record}
      end
    end
  end

  defp validate(%Part.Result{} = result, brep), do: Part.validate(result, brep)

  defp validate(result, brep),
    do: ensure(Geometry.hash(brep) == result.revision, :revision_mismatch)

  # The print mesh of the union is in print coordinates, those of the regions
  # are in model coordinates.
  defp union_preview(shape, printable, print, placement, opts) do
    if opts[:display_orientation] == :installed,
      do: preview(shape, print, &PrintPlacement.unplace(placement, &1), opts),
      else: preview(printable, print, & &1, opts)
  end

  defp region_preview(shape, print, placement, opts) do
    if opts[:display_orientation] == :installed do
      preview(shape, print, & &1, opts)
    else
      with {:ok, printable} <- PrintPlacement.place(shape, placement),
           do: preview(printable, print, &PrintPlacement.point(placement, &1), opts)
    end
  end

  # The native mesher can leave triangles out of a face without an error. Then
  # the preview takes the triangles of the print mesh, which `orient` brings
  # into the display orientation.
  defp preview(shape, print, orient, opts) do
    offset = Keyword.get(opts, :display_offset, {0, 0, 0})

    with {:error, _} <- checked_preview(OCEx.mesh(shape, 0.03, 0.5), print, & &1, offset),
         {:error, reason} <- checked_preview({:ok, print.faces}, print, orient, offset),
         do: {:error, {:invalid_preview_mesh, reason}}
  end

  # Checks the published vertices. Viewers need separate vertices per face for
  # sharp edges, so only the checked copy is welded.
  defp checked_preview({:ok, faces}, print, orient, offset) do
    mesh =
      faces
      |> Mesh.align()
      |> Map.update!(:vertices, fn points -> Enum.map(points, &Plane.add(orient.(&1), offset)) end)

    # Far from the origin, rounding would dominate the signed volume.
    origin = List.first(mesh.vertices, {0, 0, 0})
    local = %{mesh | vertices: Enum.map(mesh.vertices, &Plane.sub(&1, origin))}

    with {:ok, _} <- check_mesh(Mesh.weld(local), print.checks.components, print.volume),
         do: {:ok, mesh}
  end

  defp checked_preview(error, _, _, _), do: error

  defp regions(%Result{}, _, _), do: {:ok, []}

  defp regions(part, placement, opts) do
    Geometry.collect(part.regions, fn r ->
      shape = r.result.shape

      with {:ok, print} <-
             checked_mesh(
               shape,
               Keyword.get(opts, :tolerance, 0.03),
               Keyword.get(opts, :angular_tolerance, 0.5),
               :region
             ),
           {:ok, display} <- region_preview(shape, print, placement, opts) do
        {:ok,
         %{
           name: r.name,
           material: Map.from_struct(r.material),
           revision: r.result.revision,
           mesh: print.mesh,
           checks: print.checks,
           display: display
         }}
      else
        {:error, reason} -> {:error, {:region, r.name, reason}}
      end
    end)
  end

  defp three_mf(%Result{}, print, _, _), do: Mesh.to_3mf(print.mesh)

  defp three_mf(part, _, regions, placement),
    do: Mesh.multipart_3mf(part.name, regions, placement)

  defp add_regions(record, _, []), do: record

  defp add_regions(record, part, regions) do
    checks = Enum.map(regions, &Map.drop(&1, [:mesh, :display]))

    previews =
      Enum.map(regions, fn r -> Map.drop(%{r | mesh: r.display}, [:checks, :display]) end)

    verification =
      Map.merge(record.verification, %{
        regions: checks,
        part: part.name,
        volume_tolerance: part.volume_tolerance
      })

    Map.put(%{record | verification: verification}, :regions, previews)
  end

  @doc """
  Builds a printable mesh and checks its binary STL representation.

  Accepts an `OCEx.Shape`, linear deflection in mm (default 0.03), and
  angular deflection in radians (default 0.5). The shape must contain solids
  and have positive total volume. Native mesh vertices are welded with
  `Smith.Mesh.weld/2`, then serialized as binary STL and parsed back.

  The parsed mesh must have:

    * Exactly two triangles sharing every edge, with opposite edge directions.
    * As many edge-connected triangle components as native solids.
    * Signed volume within 0.5% of native volume (strictly less than 0.005
      relative error).

  Returns `{:ok, %{mesh: mesh, stl: binary, checks: report}}`. The mesh is
  the welded pre-STL mesh; checks describe the parsed STL. The report has
  the fields from `Smith.Mesh.inspect/1`, plus `:relative_volume_error`,
  `:linear_deflection`, and `:angular_deflection`.

  Failures include `:no_solids`, `:non_positive_volume`,
  `:invalid_print_mesh`, and `:mesh_volume_mismatch`. A coarse curved mesh
  can fail the volume check; decrease deflections and retry. Component
  matching also rejects otherwise valid designs with multiple disconnected
  boundary shells per solid, such as a fully enclosed cavity. It is not
  a general self-intersection or manufacturability test.

      iex> {:ok, box} = OCEx.box(2, 3, 4)
      iex> {:ok, print} = Smith.Export.mesh(box)
      iex> {print.checks.watertight, print.checks.components, byte_size(print.stl)}
      {true, 1, 684}

  <div class="smith-doc-preview" data-preview="api-export-0" data-model="box" data-label="Printable box">
  <p>Interactive preview available in HexDocs.</p>
  </div>
  """
  @spec mesh(OCEx.Shape.t(), number(), number()) :: {:ok, map()} | {:error, term()}
  def mesh(shape, tolerance \\ 0.03, angular_tolerance \\ 0.5) do
    with {:ok, print} <- checked_mesh(shape, tolerance, angular_tolerance, :whole),
         do: {:ok, Map.take(print, [:mesh, :stl, :checks])}
  end

  defp checked_mesh(shape, tolerance, angular_tolerance, kind) do
    with {:ok, solids} <- OCEx.solids(shape),
         :ok <- ensure(solids != [], :no_solids),
         {:ok, components} <- component_count(solids, kind),
         {:ok, volume} <- OCEx.volume(shape),
         :ok <- ensure(volume > 0, :non_positive_volume),
         {:ok, raw} <- OCEx.mesh(shape, tolerance, angular_tolerance) do
      mesh = Mesh.weld(raw)
      stl = Mesh.to_stl(mesh)

      with {:ok, checks} <- stl |> Mesh.from_stl() |> check_mesh(components, volume) do
        {:ok,
         %{
           mesh: mesh,
           faces: raw,
           volume: volume,
           stl: stl,
           checks:
             Map.merge(checks, %{
               linear_deflection: tolerance,
               angular_deflection: angular_tolerance
             })
         }}
      end
    end
  end

  defp check_mesh(mesh, components, volume) do
    checks = Mesh.inspect(mesh)
    error = abs(checks.volume / volume - 1)

    with :ok <-
           ensure(
             checks.watertight and checks.winding_consistent and checks.components == components,
             :invalid_print_mesh
           ),
         :ok <- ensure(error < 0.005, :mesh_volume_mismatch),
         do: {:ok, Map.put(checks, :relative_volume_error, error)}
  end

  defp component_count(solids, :whole), do: {:ok, length(solids)}

  # Each closed interior pocket adds one disconnected boundary to its solid.
  # Count only shells belonging to solids, never loose surfaces.
  defp component_count(solids, :region) do
    with {:ok, groups} <- Geometry.collect(solids, &OCEx.shells/1),
         do: {:ok, Enum.sum(Enum.map(groups, &length/1))}
  end

  @doc """
  Updates `current.json` with existing export records.

  Accepts one record map or a nonempty list of records with distinct string
  `:name` values and string `:revision` values. Returns `{:ok, manifest}` with
  the `path` of `current.json` and its size in `bytes`.
  Records with matching names are replaced; unrelated models and assemblies
  remain. Standalone records cannot overwrite assembly-owned part names.

  This function only updates the manifest. It does **not** write or verify
  geometry files, hashes, or paths. Use `write/3` or `write_many/2` for
  the complete checked export flow.

  Malformed records return `:invalid_argument`, malformed existing
  manifests return `:invalid_manifest`, and ownership conflicts return
  `:assembly_part_conflict`. File-system errors are returned unchanged.
  The manifest is replaced through a temporary file; writers to one root
  must run sequentially.
  """
  @spec publish(map() | [map()], String.t()) ::
          {:ok, %{path: String.t(), bytes: pos_integer()}} | {:error, term()}
  def publish(record, root) when is_map(record), do: publish([record], root)

  def publish(records, root) when is_list(records) and is_binary(root),
    do: publish_records(records, root, nil)

  def publish(_, _), do: {:error, :invalid_argument}

  @doc false
  def publish_assembly(report, records, root) do
    with {:ok, [report]} <- normalize_records([report]),
         do: publish_records(records, root, report)
  end

  defp publish_records(records, root, assembly) do
    path = Path.join(root, "current.json")

    with {:ok, records} <- normalize_records(records),
         {:ok, manifest} <- current_manifest(path),
         :ok <- ownership(manifest["models"], records, assembly),
         {:ok, version} <- OCEx.version() do
      models =
        if assembly do
          Enum.reject(manifest["models"], &(&1["assembly"] == assembly["name"]))
        else
          manifest["models"]
        end

      assemblies = Map.get(manifest, "assemblies", [])

      manifest =
        manifest
        |> Map.put("toolkit", version)
        |> Map.put("models", replace_named(models, records))
        |> Map.put(
          "assemblies",
          if(assembly, do: replace_named(assemblies, [assembly]), else: assemblies)
        )

      json = encode(manifest)

      with :ok <- File.mkdir_p(root),
           :ok <- File.write(path <> ".tmp", json),
           :ok <- File.rename(path <> ".tmp", path),
           do: {:ok, %{path: path, bytes: IO.iodata_length(json)}}
    end
  end

  defp ownership(current, records, assembly) do
    names = Enum.map(records, & &1["name"])
    owner = if assembly, do: assembly["name"]

    ensure(
      not Enum.any?(
        current,
        &(&1["name"] in names and
            &1["assembly"] != nil and &1["assembly"] != owner)
      ),
      :assembly_part_conflict
    )
  end

  defp replace_named(current, records) do
    Enum.reduce(records, current, fn record, models ->
      case Enum.find_index(models, &(&1["name"] == record["name"])) do
        nil -> models ++ [record]
        index -> List.replace_at(models, index, record)
      end
    end)
  end

  defp normalize_records(records) do
    valid =
      records != [] and
        Enum.all?(records, fn
          %{name: name, revision: revision} -> is_binary(name) and is_binary(revision)
          _ -> false
        end)

    if valid and unique?(Enum.map(records, & &1.name)),
      do: {:ok, records |> encode() |> JSON.decode!()},
      else: {:error, :invalid_argument}
  rescue
    _ -> {:error, :invalid_argument}
  end

  defp batch_options(entries) do
    if entries != [] and Options.list?(entries),
      do: bundle_options(entries),
      else: Options.label(Options.malformed(), :export)
  end

  defp bundle_options(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn
      {r, opts}, {:ok, names} when is_struct(r, Result) or is_struct(r, Part.Result) ->
        with :ok <- options(opts),
             :ok <- Options.ensure(opts[:name] not in names, :name) do
          {:cont, {:ok, [opts[:name] | names]}}
        else
          {:error, error} -> {:halt, {:error, %{error | part: bundle(opts)}}}
        end

      _, _ ->
        {:halt, Options.malformed()}
    end)
    |> case do
      {:ok, _} -> :ok
      error -> Options.label(error, :export)
    end
  end

  defp bundle(opts),
    do: if(Keyword.keyword?(opts) and is_binary(opts[:name]), do: opts[:name])

  defp unique?(values), do: length(values) == length(Enum.uniq(values))

  defp check_bed(print, opts) do
    if opts[:on_bed] do
      # Curved mesh extrema can differ from exact CAD bounds by the linear deflection.
      vertices = Mesh.from_stl(print.stl).vertices

      bounds =
        for axis <- 0..2 do
          coordinates = Enum.map(vertices, &elem(&1, axis))
          {Enum.min(coordinates), Enum.max(coordinates)}
        end

      tolerance = Keyword.get(opts, :tolerance, 0.03)
      [{lx, hx}, {ly, hy}, {lz, _}] = bounds

      ensure(
        lz >= -1.0e-5 and lz <= tolerance + 1.0e-5 and
          abs(lx + hx) <= 2 * tolerance + 1.0e-5 and
          abs(ly + hy) <= 2 * tolerance + 1.0e-5,
        :invalid_bed_placement
      )
    else
      :ok
    end
  end

  @doc false
  def verified_step(_, nil, _), do: {:ok, nil}

  def verified_step(shape, path, tolerance) do
    with {:ok, volume} <- OCEx.volume(shape),
         {:ok, :ok} <- OCEx.write_step(shape, path),
         do: check_step(path, shape, volume, tolerance)
  end

  defp write_optional(nil, _), do: :ok
  defp write_optional(path, content), do: File.write(path, content.())

  @doc false
  def valid_formats?(formats),
    do:
      Options.list?(formats) and formats != [] and unique?(formats) and
        Enum.all?(formats, &(&1 in [:step, :stl, :three_mf]))

  defp check_step(path, original, volume, tolerance) do
    with {:ok, restored} <- OCEx.read_step(path),
         {:ok, true} <- OCEx.valid?(restored),
         {:ok, before} <- OCEx.solids(original),
         {:ok, after_solids} <- OCEx.solids(restored),
         :ok <- ensure(length(before) == length(after_solids), :step_solid_count_mismatch),
         {:ok, restored_volume} <- OCEx.volume(restored) do
      error = abs(restored_volume / volume - 1)
      with :ok <- ensure(error < tolerance, :step_volume_mismatch), do: {:ok, error}
    else
      {:ok, false} -> {:error, :invalid_shape}
      error -> error
    end
  end

  defp options(opts) do
    positive? = &Options.positive?/1

    rules = [
      :metadata,
      :build_direction,
      :print_rotation,
      :print_offset,
      display_offset: &Geometry.point?/1,
      name: &(is_binary(&1) and Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]*\z/, &1)),
      formats: &valid_formats?/1,
      tolerance: positive?,
      angular_tolerance: positive?,
      step_tolerance: &(positive?.(&1) and &1 <= 1.0e-5),
      on_bed: &is_boolean/1,
      display_orientation: &(&1 in [:print, :installed])
    ]

    with :ok <- Options.check(opts, rules, [:name]),
         do: opts |> PrintPlacement.options() |> PrintPlacement.check()
  end

  defp ensure(true, _), do: :ok
  defp ensure(false, reason), do: {:error, reason}

  defp current_manifest(path) do
    case File.read(path) do
      {:ok, binary} -> decode_manifest(binary)
      {:error, :enoent} -> {:ok, %{"models" => [], "assemblies" => []}}
      error -> error
    end
  end

  defp decode_manifest(binary) do
    case JSON.decode!(binary) do
      %{"models" => models} = manifest when is_list(models) ->
        assemblies = Map.get(manifest, "assemblies", [])

        if named_records?(models) and named_records?(assemblies),
          do: {:ok, manifest},
          else: {:error, :invalid_manifest}

      _ ->
        {:error, :invalid_manifest}
    end
  rescue
    _ -> {:error, :invalid_manifest}
  end

  defp named_records?(records),
    do:
      is_list(records) and
        Enum.all?(records, &(is_map(&1) and is_binary(&1["name"]))) and
        unique?(Enum.map(records, & &1["name"]))

  defp metadata(value) when is_map(value) do
    _ = encode(value)
    {:ok, value}
  rescue
    _ -> {:error, :invalid_metadata}
  end

  defp metadata(_), do: {:error, :invalid_metadata}
  defp encode(value), do: value |> json() |> JSON.encode!()
  defp json(value) when is_tuple(value), do: value |> Tuple.to_list() |> json()
  defp json(value) when is_list(value), do: Enum.map(value, &json/1)
  defp json(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, json(v)} end)
  defp json(value), do: value
end
