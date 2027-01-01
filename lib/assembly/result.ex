defmodule Smith.Assembly.Result do
  @moduledoc """
  An evaluated assembly and its placed members.

    * `:name` — the original assembly recipe name.
    * `:shape` — an unfused compound of installed manufactured parts.
    * `:revision` — SHA-256 of that compound's serialized BREP.
    * `:configuration` — fingerprint of the evaluated shape, joints, constraints and members.
    * `:entries` — immediate members in insertion order, including subassemblies, references
      and uninstalled extras.
    * `:joints` — this level's evaluated attachment frames.
    * `:connections` — this level's normalized connection parameters and limits.

  Each entry contains `:name`, normalized `:key`, `:kind` (`:part`, `:reference`, or `:assembly`), `:options`, its resolved world `:pose`, and its placed `:result`. Prefer
  `Smith.Assembly.fetch/2` for name/path lookup and `Smith.Assembly.members/1`
  for a flat leaf view. Subassembly entries retain another instance of this
  struct; all descendant results are in final world coordinates. The `:result` of a
  `Smith.Part` is a `Smith.Part.Result`. A leaf's `:local`
  is the shared shape before its world pose is applied. Treat these fields as read-only.

  The assembly revision excludes references, printable extras, and export
  settings. It covers geometry alone, so it stays the same if only a material
  changes. The revision of that `Smith.Part.Result` and `:configuration` do not.
  It does not identify the entire design configuration. Export
  checks every member revision and assigns a separate unique export ID.
  """
  defstruct [:name, :shape, :revision, :configuration, entries: [], joints: [], connections: []]

  @type t :: %__MODULE__{
          name: atom() | String.t(),
          shape: OCEx.Shape.t(),
          revision: String.t(),
          configuration: String.t(),
          entries: [map()],
          joints: [Smith.Assembly.Joint.t()],
          connections: [map()]
        }

  # The installed BREP alone omits references, skipped branches and joint constraints.
  @doc false
  def configuration(result) do
    members =
      for entry <- result.entries do
        {entry.key, entry.kind, Keyword.get(entry.options, :installed, true), entry.pose,
         entry.result.revision, Map.get(entry.result, :configuration),
         get_in(entry, [:local, Access.key(:revision)])}
      end

    {result.revision, result.connections, result.joints, members}
    |> :erlang.term_to_binary([:deterministic])
    |> Smith.Geometry.hash()
  end
end
