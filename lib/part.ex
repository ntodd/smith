defmodule Smith.Part.Result do
  @moduledoc """
  One evaluated printable part. The union in `:shape` is used for whole-part
  measurements and single-material output. Each entry in `:regions` holds
  its own `:name`, `:material` and evaluated `:result` in the same frame.
  Treat these fields as read-only. The revision includes geometry, assignments,
  region order and overlap tolerance.
  """
  defstruct [:name, :shape, :regions, :volume_tolerance, :revision]
  @type region :: %{name: String.t(), material: Smith.Material.t(), result: Smith.Result.t()}
  @type t :: %__MODULE__{
          name: String.t(),
          shape: OCEx.Shape.t(),
          regions: [region()],
          volume_tolerance: number(),
          revision: String.t()
        }
end

defmodule Smith.Part do
  @moduledoc """
  A single printable object with named material regions in one coordinate frame.

  Build regions as solid models. They may touch, and a region may have several
  disconnected islands. Solids within one region are fused before testing
  for overlap with other regions. Use `Smith.cut/2` to make space for an insert
  before assigning the two materials, or use `Smith.SVG.inlay/3` to cut and
  fill pockets from layered artwork.
  Preview the part with `Smith.Render` or `Smith.Kino`, and use `Smith.export/3`
  for a single multipart 3MF. STEP and STL represent the union.

  `Smith.Assembly.part/4` places a part in an assembly, where it remains one member.
  Each part has its own palette. An ID must have one color within a part, but
  the parts of an assembly are not compared.

  See the [export guide](exporting.html) for a worked example.
  """
  alias Smith.{Geometry, Material, Model, Options}
  alias Smith.Part.Result
  defstruct [:name, :options, entries: []]
  @opaque t :: %__MODULE__{name: atom() | String.t(), options: keyword(), entries: list()}
  @type failure ::
          {:region_overlap, String.t(), String.t(), float()}
          | {:conflicting_material, String.t()}
          | {:region, String.t(), term()}
          | atom()

  @doc """
  Starts a part recipe. The only option, `:volume_tolerance`, is the maximum
  allowed intersection **per pair** in mm³ (default 0). Tolerated overlaps
  are retained in the original material meshes. Use a small tolerance only
  for numerical noise.

  Part, region and material names are nonblank UTF-8 strings or atoms.
  Names retain their case. Control characters are rejected.
  """
  @spec new(atom() | String.t(), keyword()) :: t()
  def new(name, opts \\ []), do: %__MODULE__{name: name, options: opts}

  @doc """
  Assigns a solid model to a uniquely named region using `material: material`.
  Reuse a `Smith.Material` value to share its 3MF material entry.

  Validation runs in `Smith.evaluate/1`. Invalid definitions return
  `:no_regions`, `:invalid_name`, `:duplicate_region`, `:invalid_material` or
  `{:conflicting_material, id}`, or a `Smith.Error` naming a wrong option. Geometry failures
  return `{:region, name, reason}` or a native error. Excess overlap returns
  `{:region_overlap, first_name, second_name, measured_mm3}`.
  """
  @spec region(t(), atom() | String.t(), Model.t(), keyword()) :: t()
  def region(%__MODULE__{} = part, name, model, opts) do
    %{part | entries: [{name, model, opts} | part.entries]}
  end

  @doc false
  def evaluate(%__MODULE__{} = part) do
    with {:ok, name} <- name(part.name),
         :ok <-
           Options.check(part.options, volume_tolerance: &Options.nonnegative?/1)
           |> Options.label(:part),
         tol = Keyword.get(part.options, :volume_tolerance, 0),
         {:ok, regions} <- Geometry.collect(Enum.reverse(part.entries), &evaluate_region/1),
         :ok <- validate_regions(regions),
         :ok <- intersections(regions, tol),
         {:ok, shape} <- union(Enum.map(regions, & &1.result.shape)),
         {:ok, brep} <- OCEx.to_brep(shape) do
      result = %Result{name: name, shape: shape, volume_tolerance: tol, regions: regions}
      {:ok, %{result | revision: revision(result, brep)}}
    end
  end

  defp evaluate_region({key, model, opts}) do
    with {:ok, name} <- name(key),
         :ok <- region_options(opts, name),
         {:ok, material} <- normalize_material(opts[:material]) do
      with %Model{} <- model,
           {:ok, result} <- Smith.evaluate(model),
           {:ok, result} <- region_solid(result) do
        {:ok, %{name: name, material: material, result: result}}
      else
        {:error, reason} -> {:error, {:region, name, reason}}
        _ -> {:error, {:region, name, :invalid_recipe}}
      end
    end
  end

  defp region_options(opts, name) do
    with {:error, error} <- Options.check(opts, [:material], [:material]),
         do: {:error, %{error | operation: :region, part: name}}
  end

  # A compound preserves overlaps. A region represents the occupied volume
  # of its material, so intersecting members must be counted only once.
  @doc false
  def region_solid(result) do
    with {:ok, solids} <- OCEx.solids(result.shape) do
      case solids do
        [] -> {:error, :no_solids}
        [_] -> {:ok, result}
        _ -> with {:ok, shape} <- union(solids), do: Geometry.snapshot(shape)
      end
    end
  end

  defp name(value) when is_atom(value) and not is_nil(value), do: name(Atom.to_string(value))

  defp name(value) when is_binary(value) do
    if String.valid?(value) and String.trim(value) != "" and
         not Regex.match?(~r/[\p{Cc}\x{FFFE}\x{FFFF}]/u, value),
       do: {:ok, value},
       else: {:error, :invalid_name}
  end

  defp name(_), do: {:error, :invalid_name}

  @doc false
  def normalize_material(%Material{id: id, color: color}) when is_binary(color) do
    with {:ok, id} <- name(id), true <- Regex.match?(~r/\A#[0-9a-fA-F]{6}\z/, color) do
      {:ok, %Material{id: id, color: String.upcase(color)}}
    else
      _ -> {:error, :invalid_material}
    end
  end

  def normalize_material(_), do: {:error, :invalid_material}

  defp validate_regions([]), do: {:error, :no_regions}

  defp validate_regions(regions) do
    materials = Enum.map(regions, & &1.material)
    palette = Map.new(materials, &{&1.id, &1.color})

    cond do
      length(Enum.uniq_by(regions, & &1.name)) != length(regions) ->
        {:error, :duplicate_region}

      conflict = Enum.find(materials, &(palette[&1.id] != &1.color)) ->
        {:error, {:conflicting_material, conflict.id}}

      true ->
        :ok
    end
  end

  defp intersections([], _), do: :ok

  defp intersections([first | rest], tolerance) do
    with :ok <- check_against(first, rest, tolerance), do: intersections(rest, tolerance)
  end

  defp check_against(_, [], _), do: :ok

  defp check_against(a, [b | rest], tolerance) do
    with {:ok, common} <- OCEx.common(a.result.shape, b.result.shape),
         {:ok, volume} <- OCEx.volume(common) do
      if volume > tolerance do
        {:error, {:region_overlap, a.name, b.name, volume}}
      else
        check_against(a, rest, tolerance)
      end
    end
  end

  defp union([single]), do: {:ok, single}

  defp union([first | rest]) do
    with {:ok, fused} <- OCEx.fuse_many(first, rest), do: OCEx.clean(fused)
  end

  @doc false
  def summary(part) do
    for r <- part.regions do
      %{name: r.name, material: Map.from_struct(r.material), revision: r.result.revision}
    end
  end

  defp revision(part, brep), do: signature(part, Geometry.hash(brep))

  defp signature(part, geometry) do
    {part.name, part.volume_tolerance, geometry, summary(part)}
    |> :erlang.term_to_binary([:deterministic])
    |> Geometry.hash()
  end

  # The union is moved like the regions. Fusing the moved regions again could round
  # differently from one instance to the next.
  @doc false
  def transform(%Result{} = part, fun) do
    with {:ok, union} <- Geometry.transform(%Smith.Result{shape: part.shape}, fun),
         {:ok, regions} <-
           Geometry.collect(part.regions, fn region ->
             with {:ok, result} <- Geometry.transform(region.result, fun),
                  do: {:ok, %{region | result: result}}
           end) do
      moved = %{part | shape: union.shape, regions: regions}
      {:ok, %{moved | revision: signature(moved, union.revision)}}
    end
  end

  @doc false
  def validate(part, brep) do
    with {:ok, _} <- Geometry.collect(part.regions, &Geometry.result(&1.result)),
         true <- revision(part, brep) == part.revision do
      :ok
    else
      false -> {:error, :revision_mismatch}
      error -> error
    end
  end

  @doc false
  def layers(part), do: for(r <- part.regions, do: {r.result, Material.rgb(r.material)})
end
