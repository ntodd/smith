defmodule Smith.PrintProfile do
  @moduledoc """
  Measured FDM process limits, dimensional corrections and intended fits.

  Dimensions are millimetres, angles are degrees from vertical. Clearances and
  signed corrections are **per side**, not diametral. Positive clearances leave
  room; negative press fits introduce interference. Positive hole compensation
  increases a hole radius, positive shaft compensation increases a shaft radius.
  `:xy_compensation` is a general outline correction and `:elephant_foot` is
  the first-layer inset. No correction or fit silently changes a recipe or export.

  A compensation corrects the average part; the matching variation is how far one
  part can still differ from it. `:hole_variation`, `:shaft_variation` and
  `:xy_variation` are ± magnitudes per side, and `nil` until you measure them with
  `Smith.Calibration.spread/2`. Use them as inputs to `Smith.Tolerance`. No preset
  has a value, because the spread belongs to your machine.

  The revision identifies the machine, material and every setting, independently
  of model geometry. Presets are starting points for calibration, not promises of
  strength, adhesion, dimensional accuracy or slicer performance.
  """
  alias Smith.Geometry

  @positive ~w(nozzle_diameter extrusion_width layer_height minimum_wall minimum_floor minimum_feature maximum_bridge bridge_anchor)a
  @nonnegative ~w(sliding_clearance contact_gap elephant_foot)a
  @signed ~w(xy_compensation shaft_compensation hole_compensation)a
  @variations ~w(xy_variation shaft_variation hole_variation)a
  @process ~w(material nozzle_diameter extrusion_width layer_height)a
  @keys @positive ++
          @nonnegative ++
          @signed ++ @variations ++ [:press_fit_clearance, :maximum_overhang, :material]
  defstruct name: nil,
            material: :pla,
            revision: nil,
            nozzle_diameter: 0.4,
            extrusion_width: 0.42,
            layer_height: 0.2,
            minimum_wall: 0.84,
            minimum_floor: 0.8,
            minimum_feature: 0.42,
            maximum_bridge: 20.0,
            maximum_overhang: 45.0,
            bridge_anchor: 0.84,
            sliding_clearance: 0.25,
            press_fit_clearance: -0.1,
            contact_gap: 0.2,
            xy_compensation: 0.0,
            shaft_compensation: 0.0,
            hole_compensation: 0.0,
            xy_variation: nil,
            shaft_variation: nil,
            hole_variation: nil,
            elephant_foot: 0.0

  @type t :: %__MODULE__{name: atom() | String.t(), revision: String.t()}
  @type error :: {:error, :invalid_options | :revision_mismatch}

  @doc """
  Defines a profile using the PLA starting values for omitted settings.
  Machine settings (`:nozzle_diameter`, `:layer_height`, `:extrusion_width`)
  and limits (`:minimum_wall`, `:minimum_feature`, `:minimum_floor`,
  `:maximum_bridge`, `:bridge_anchor`) are positive. `:maximum_overhang` is
  0–90°. Use a nonnegative `:sliding_clearance`, `:contact_gap` and
  `:elephant_foot`, and nonpositive `:press_fit_clearance`. Variations are
  nonnegative, or `nil` when unmeasured. Invalid settings, unknown keys or
  duplicates return `{:error, :invalid_options}`.
  """
  @spec new(atom() | String.t(), keyword()) :: t() | error()
  def new(name, opts \\ []), do: configure(%__MODULE__{name: name}, opts)

  @doc "Returns a 0.4 mm nozzle starting profile for `:pla`, `:petg` or `:abs`."
  @spec preset(:pla | :petg | :abs) :: t() | error()
  def preset(:pla), do: new(:pla)

  def preset(:petg),
    do:
      new(:petg,
        material: :petg,
        maximum_bridge: 12,
        maximum_overhang: 40,
        sliding_clearance: 0.35
      )

  def preset(:abs),
    do:
      new(:abs, material: :abs, maximum_bridge: 10, maximum_overhang: 40, sliding_clearance: 0.3)

  def preset(_), do: {:error, :invalid_options}

  @doc """
  Returns a new profile, retaining all settings not explicitly overridden.

  Measured variations describe one process. Changing `:material`,
  `:nozzle_diameter`, `:extrusion_width` or `:layer_height` resets the ones you
  do not supply again to `nil`. Compensations are kept as a starting point.
  """
  @spec override(t(), keyword()) :: t() | error()
  def override(profile, opts) do
    with :ok <- validate(profile),
         %__MODULE__{} = changed <- configure(profile, opts) do
      if Enum.all?(@process, &(Map.fetch!(profile, &1) == Map.fetch!(changed, &1))),
        do: changed,
        else: configure(changed, for(key <- @variations, do: {key, opts[key]}))
    end
  end

  @doc "Checks settings and rejects fields changed outside `override/2` as `:revision_mismatch`."
  @spec validate(t()) :: :ok | error()
  def validate(%__MODULE__{} = profile) do
    case configure(profile, []) do
      ^profile -> :ok
      {:error, _} = error -> error
      _ -> {:error, :revision_mismatch}
    end
  end

  def validate(_), do: {:error, :invalid_options}

  defp configure(base, opts) do
    with true <- Geometry.options(opts, @keys),
         p = struct!(base, opts),
         true <- name?(p.name) and name?(p.material),
         true <- Enum.all?(@positive, &positive?(Map.fetch!(p, &1))),
         true <- Enum.all?(@nonnegative, &nonnegative?(Map.fetch!(p, &1))),
         true <- Enum.all?(@signed, &amount?(Map.fetch!(p, &1))),
         true <-
           Enum.all?(@variations, &(Map.fetch!(p, &1) == nil or nonnegative?(Map.fetch!(p, &1)))),
         true <- amount?(p.press_fit_clearance) and p.press_fit_clearance <= 0,
         true <-
           is_number(p.maximum_overhang) and p.maximum_overhang >= 0 and p.maximum_overhang <= 90 do
      # Leave out unmeasured variations so older profiles keep their revision.
      data = Map.drop(p, [:revision | Enum.filter(@variations, &(Map.fetch!(p, &1) == nil))])
      %{p | revision: Geometry.hash(:erlang.term_to_binary(data, [:deterministic]))}
    else
      false -> {:error, :invalid_options}
    end
  end

  defp positive?(n), do: amount?(n) and n > 0
  defp nonnegative?(n), do: amount?(n) and n >= 0
  defp amount?(n), do: is_number(n) and abs(n) <= 1.7976931348623157e308

  defp name?(name) when is_atom(name),
    do: name not in [nil, true, false] and name?(Atom.to_string(name))

  defp name?(name),
    do:
      is_binary(name) and String.valid?(name) and String.trim(name) != "" and
        not String.contains?(name, <<0>>)
end
