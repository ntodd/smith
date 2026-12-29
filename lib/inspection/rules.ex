defmodule Smith.Inspection.Rules do
  @moduledoc false
  alias Smith.{Geometry, PrintProfile}
  alias Smith.Inspection.{Scope, Sampling}

  def options(opts, sources) do
    with {:ok, profile} <- profile(Keyword.fetch(opts, :profile)),
         features when is_map(features) and not is_struct(features) <-
           Keyword.get(opts, :features, %{}),
         {:ok, pairs} <- Geometry.names(features),
         {:ok, bindings} <- Geometry.collect(pairs, &bind(&1, sources)) do
      {:ok, %{profile: profile, features: registries(bindings, Keyword.get(opts, :checks, []))}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_options}
    end
  end

  defp profile(:error), do: {:ok, nil}

  defp profile({:ok, p}) do
    with :ok <- PrintProfile.validate(p), do: {:ok, p}
  end

  defp bind({name, definitions}, sources)
       when is_map(definitions) and not is_struct(definitions) do
    with {:ok, result} <- Geometry.fetch(sources, name),
         {:ok, _} <- Geometry.names(definitions),
         do: {:ok, {name, result, definitions}}
  end

  defp bind(_, _), do: {:error, :invalid_options}

  # Resolve only snapshots with scoped checks. Keep failures in the registry
  # too, so they remain check errors and a later rule cannot rebind a selector.
  defp registries([], _), do: %{}

  defp registries(bindings, checks) do
    requested =
      for {kind, name, opts} <- checks,
          kind in [:wall_thickness, :feature_width, :overhang],
          is_atom(name) or is_binary(name),
          Keyword.keyword?(opts) and scoped?(opts),
          into: MapSet.new(),
          do: to_string(name)

    for {name, result, definitions} <- bindings, MapSet.member?(requested, name), into: %{} do
      {name, Scope.resolve_features(result, definitions)}
    end
  end

  defp scoped?(opts), do: Keyword.has_key?(opts, :only) or Keyword.has_key?(opts, :except)

  def measure(result, name, kind, opts, config) do
    if Keyword.keyword?(opts) do
      opts = defaults(opts, kind, config.profile)

      measured =
        if scoped?(opts) do
          Scope.measure(result, kind, opts, Map.get(config.features, to_string(name), {:ok, %{}}))
        else
          Sampling.measure(result, kind, opts)
        end

      with {:ok, extra} <- measured, do: {:ok, extra, opts}
    else
      {:error, :invalid_options}
    end
  end

  defp defaults(opts, _, nil), do: opts

  defp defaults(opts, kind, p) do
    {key, value} =
      case kind do
        :wall_thickness -> {:minimum, p.minimum_wall}
        :feature_width -> {:minimum, p.minimum_feature}
        :overhang -> {:maximum, p.maximum_overhang}
      end

    opts |> Keyword.put_new(key, value) |> Keyword.put_new(:tolerance, 1.0e-6)
  end
end
