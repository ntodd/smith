defmodule Smith.Print do
  @moduledoc """
  A print-only combination of a finished model and sacrificial solids.

      print = Smith.Print.new(ceiling, profile: profile)
              |> Smith.Print.support(ribs)
      {:ok, files} = Smith.export(print, "output", name: "ceiling-print")

  Keep using `ceiling` for assembly, fit inspection and installed exports.
  All components of the print share one placement. STL uses their union;
  3MF keeps each support in a separate named region, including when it
  touches the part. The support color and material name distinguish regions,
  not slicer settings or a requirement for another filament.
  """
  alias Smith.{Export, Geometry, Material, Part, PrintProfile, Result, Support}

  defstruct [:source, :profile, supports: []]
  @type support :: Support.t() | Result.t()
  @type t :: %__MODULE__{source: term(), profile: PrintProfile.t(), supports: [support()]}
  @type recipe :: t() | {:error, term()}
  @type prepared :: %{
          result: Export.source(),
          finished: Export.source(),
          profile: PrintProfile.t(),
          supports: [Result.t()],
          support_regions: [map()]
        }

  @max_supports 128
  @export_options [
    :name,
    :formats,
    :tolerance,
    :angular_tolerance,
    :build_direction,
    :print_rotation,
    :print_offset,
    :on_bed,
    :display_orientation,
    :display_offset,
    :metadata
  ]

  @doc """
  Starts a print in the source model's world frame. Accepts a solid model,
  material part or evaluated result. Geometry is evaluated at preparation.
  The only option is `:profile` (default PLA).
  """
  @spec new(term(), keyword()) :: recipe()
  def new(source, opts \\ []) do
    with true <- Geometry.options(opts, [:profile]),
         profile = Keyword.get_lazy(opts, :profile, fn -> PrintProfile.preset(:pla) end),
         :ok <- PrintProfile.validate(profile) do
      %__MODULE__{source: source, profile: profile}
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  @doc """
  Appends one support or a list in order. Recipes inherit the print profile;
  an explicit profile must match. Already evaluated `Smith.Result` solids
  retain their geometry, without reapplying profile rules. Each must be one
  solid. There is a limit of 128 supports per print because regions are
  checked pairwise. An empty list leaves the print unchanged.
  """
  @spec support(recipe(), support() | [support()] | {:error, term()}) :: recipe()
  def support({:error, _} = error, _), do: error
  def support(%__MODULE__{}, {:error, _} = error), do: error

  def support(%__MODULE__{} = print, value)
      when is_struct(value, Support) or is_struct(value, Result),
      do: support(print, [value])

  def support(%__MODULE__{} = print, values)
      when is_list(values) and length(print.supports) <= @max_supports do
    with :ok <- validate_supports(values, length(print.supports)) do
      if values == [], do: print, else: %{print | supports: print.supports ++ values}
    end
  end

  def support(_, _), do: {:error, :invalid_support}

  @doc """
  Evaluates the source and supports without applying a print transform.
  `:finished` holds the original evaluation; `:result` holds the printable
  union and regions. `:supports` contains individual evaluated supports in
  insertion order, with corresponding `:support_regions` descriptions.

  The finished regions and each support may touch, but any measured positive
  intersection returns `{:error, {:region_overlap, a, b, volume_mm3}}`.
  This also rechecks existing material regions at zero overlap tolerance
  when adding supports. A single-material model occupies one region as in
  `Smith.Part`. No support is clipped or merged into the installed model.
  """
  @spec prepare(recipe()) :: {:ok, prepared()} | {:error, term()}
  def prepare(%__MODULE__{} = print) do
    with :ok <- PrintProfile.validate(print.profile),
         :ok <- validate_supports(print.supports, 0),
         {:ok, finished} <- finished(print.source),
         {:ok, supports} <- Geometry.collect(print.supports, &evaluate(&1, print.profile)),
         {:ok, result, regions} <- combine(finished, supports, print.supports) do
      {:ok,
       %{
         result: result,
         finished: finished,
         profile: print.profile,
         supports: supports,
         support_regions: regions
       }}
    end
  end

  def prepare({:error, _} = error), do: error
  def prepare(_), do: {:error, :invalid_print}

  @doc """
  Writes checked print formats using `Smith.Export.write/3`. Supply `:name`.
  `:formats` defaults to `[:stl, :three_mf]`; STEP is not a print format.
  Placement defaults to `on_bed: true` unless `:print_offset` is supplied.
  The default angular deflection is 0.2 radians for small round supports.

  The bundle's BREP is the prepared result in world coordinates. Verification
  reserves `:print` for the finished revision, profile revision and support
  regions. Export the original result separately for installed geometry.
  """
  @spec export(recipe(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def export(print, root, opts) do
    with true <- Geometry.options(opts, @export_options),
         formats = Keyword.get(opts, :formats, [:stl, :three_mf]),
         true <- print_formats?(formats),
         {:ok, metadata} <- metadata(Keyword.get(opts, :metadata, %{})),
         {:ok, prepared} <- prepare(print) do
      report = %{
        finished_revision: prepared.finished.revision,
        profile_revision: prepared.profile.revision,
        supports: prepared.support_regions
      }

      opts =
        opts
        |> Keyword.put_new(:formats, formats)
        |> Keyword.put_new(:on_bed, not Keyword.has_key?(opts, :print_offset))
        |> Keyword.put_new(:angular_tolerance, 0.2)
        |> Keyword.put(:metadata, Map.put(metadata, :print, report))

      Export.write(prepared.result, root, opts)
    else
      false -> {:error, :invalid_options}
      error -> error
    end
  end

  defp print_formats?(formats) when length(formats) in 1..2,
    do: Export.valid_formats?(formats) and :step not in formats

  defp print_formats?(_), do: false

  defp metadata(value) when is_map(value) and not is_struct(value),
    do: {:ok, Map.delete(value, "print")}

  defp metadata(_), do: {:error, :invalid_metadata}

  defp validate_supports([], _), do: :ok
  defp validate_supports([_ | _], @max_supports), do: {:error, :too_many_supports}

  defp validate_supports([s | rest], count) when is_struct(s, Result) or is_struct(s, Support),
    do: validate_supports(rest, count + 1)

  defp validate_supports([{:error, _} = error | _], _), do: error
  defp validate_supports(_, _), do: {:error, :invalid_support}

  defp finished(source) do
    with {:ok, result} <- Geometry.result(source),
         true <- is_struct(result, Result) or is_struct(result, Part.Result),
         {:ok, solids} <- OCEx.solids(result.shape),
         true <- solids != [] do
      {:ok, result}
    else
      false -> {:error, :invalid_print_source}
      error -> error
    end
  end

  defp evaluate(%Support{options: opts} = recipe, profile) do
    cond do
      not Keyword.keyword?(opts) -> {:error, :invalid_support}
      Keyword.get(opts, :profile, profile) != profile -> {:error, :profile_mismatch}
      true -> Support.evaluate(%{recipe | options: Keyword.put_new(opts, :profile, profile)})
    end
  end

  defp evaluate(%Result{} = result, _) do
    with {:ok, result} <- Geometry.result(result),
         {:ok, solids} <- OCEx.solids(result.shape),
         do: if(match?([_], solids), do: {:ok, result}, else: {:error, :invalid_support})
  end

  defp combine(finished, [], []), do: {:ok, finished, []}

  defp combine(finished, supports, entries) do
    {name, regions} = finished_regions(finished)
    names = MapSet.new(regions, & &1.name)
    ids = MapSet.new(regions, & &1.material.id)
    material = Material.new(unique("Breakaway", ids), color: "#F59E0B")

    base =
      Enum.reduce(regions, Part.new(name), fn r, part ->
        Part.region(part, r.name, Smith.from_result(r.result), material: r.material)
      end)

    {descriptions, part} =
      entries
      |> Enum.zip(supports)
      |> Enum.with_index(1)
      |> Enum.map_reduce(base, fn {{entry, result}, i}, part ->
        region = unique("Support #{i}", names)
        kind = if is_struct(entry, Support), do: entry.kind, else: :evaluated
        description = %{region: region, revision: result.revision, kind: kind}
        {description, Part.region(part, region, Smith.from_result(result), material: material)}
      end)

    with {:ok, result} <- Smith.evaluate(part), do: {:ok, result, descriptions}
  end

  defp finished_regions(%Part.Result{} = part), do: {part.name, part.regions}

  defp finished_regions(%Result{} = result) do
    material = Material.new("Model", color: "#A0A0A0")
    {"Print", [%{name: "Model", result: result, material: material}]}
  end

  defp unique(name, taken) do
    if MapSet.member?(taken, name), do: unique(name <> "_", taken), else: name
  end
end
