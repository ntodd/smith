defmodule Smith.Material do
  @moduledoc """
  A reusable material identity and its sRGB preview color.

  The ID becomes the 3MF base material name. Two different materials may
  have the same color. A physical filament slot is a slicer choice.
  """
  defstruct [:id, :color]
  @type t :: %__MODULE__{id: atom() | String.t(), color: String.t()}

  @doc """
  Defines a material for use with `Smith.Part.region/4`.

  Supply an atom or string ID and a six-digit RGB string such as
  `Smith.Material.new(:shell, color: "#0055AA")`. Part evaluation normalizes
  atom IDs to strings and hex colors to uppercase.
  """
  @spec new(atom() | String.t(), keyword()) :: t()
  def new(id, opts) do
    color = if Smith.Geometry.options(opts, [:color]), do: opts[:color]
    %__MODULE__{id: id, color: color}
  end

  @doc false
  def rgb(%__MODULE__{color: "#" <> hex}) do
    <<r, g, b>> = Base.decode16!(hex)
    {r, g, b}
  end
end
