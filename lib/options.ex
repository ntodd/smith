defmodule Smith.Options do
  @moduledoc false
  alias Smith.Error

  # No length, angle or tolerance is this large. Keeps later arithmetic finite.
  @limit 1.0e100

  # Rules are allowed keys, each optionally paired with a predicate for its value:
  #
  #     check(opts, [:name, tolerance: &nonnegative?/1], [:tolerance])
  #
  # Reports the first problem in a fixed order, so one mistake gives one answer:
  # a malformed list, a repeated key, an unknown key, a missing key, a bad value.
  def check(opts, rules, required \\ []) do
    with :ok <- names(opts, rules),
         :ok <- all(required, &Keyword.has_key?(opts, &1), :missing) do
      Enum.find_value(rules, :ok, fn
        {key, valid?} ->
          with {:ok, value} <- Keyword.fetch(opts, key),
               false <- valid?.(value),
               do: invalid(key),
               else: (_ -> nil)

        _ ->
          nil
      end)
    end
  end

  # The first part of `check/3`, for when the keys decide what is required.
  def names(opts, rules) do
    with :ok <- if(is_list(opts) and Keyword.keyword?(opts), do: :ok, else: malformed()),
         keys = Keyword.keys(opts),
         :ok <- all(keys -- Enum.uniq(keys), fn _ -> false end, :duplicate),
         do: all(keys, &allowed?(rules, &1), :unknown)
  end

  def missing(key), do: error({:missing, key})
  def unknown(key), do: error({:unknown, key})
  def invalid(key), do: error({:invalid, key})
  # Each value is fine alone, but this key cannot join the others that were given.
  def conflict(key), do: error({:conflict, key})
  def duplicate(key), do: error({:duplicate, key})
  def malformed, do: error(nil)

  # Checks one value after defaults are applied, or a rule spanning two options.
  def ensure(true, _), do: :ok
  def ensure(false, key), do: invalid(key)

  # Names the option whose value a shared helper rejected.
  def value({:error, :invalid_options}, key), do: invalid(key)
  def value({:error, %Error{operation: nil, reason: :invalid_options}}, key), do: invalid(key)
  def value(result, _), do: result

  # Public functions add their own name. An inner public call has already added
  # its name, which is the more useful one.
  def label({:error, :invalid_options}, operation), do: label(malformed(), operation)

  def label({:error, %Error{operation: nil, reason: :invalid_options} = error}, operation),
    do: {:error, %{error | operation: operation}}

  def label(result, _), do: result

  def number?(n), do: is_number(n) and abs(n) <= @limit
  def positive?(n), do: number?(n) and n > 0
  def nonnegative?(n), do: number?(n) and n >= 0
  def point?({x, y, z}), do: number?(x) and number?(y) and number?(z)
  def point?(_), do: false
  def list?(list), do: is_list(list) and not List.improper?(list)
  def text?(text), do: is_binary(text) and String.valid?(text) and String.trim(text) != ""

  defp error(option), do: {:error, %Error{reason: :invalid_options, option: option}}

  defp all(keys, valid?, kind) do
    Enum.find_value(keys, :ok, fn key -> if not valid?.(key), do: error({kind, key}) end)
  end

  defp allowed?(rules, key), do: Enum.any?(rules, &(&1 == key or match?({^key, _}, &1)))
end
