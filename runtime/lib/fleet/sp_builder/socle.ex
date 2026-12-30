defmodule Fleet.SPBuilder.Socle do
  @moduledoc """
  The posture socle: the system blocks and modop bundle that every role of every installed
  catalogue receives in its prompt, declared once in the system catalogue
  (`sp_builder/socle.yaml`). A catalogue adds on top of it; it never replaces nor withdraws it.

  The declaration and the texts it names are read from the release's own system tree
  (`source_root/0`), never through the catalogue search path nor the `:catalogue_system_root`
  seam — like `priv/cap_profile/baseline/`, no catalogue can supersede them. A catalogue file at
  the relative path of a socle element is never read: `shadows/1` names it, and the canon
  spawn-proof refuses the catalogue at verify and at boot.

  Who an element is due to is read on the profile and the cards, never on the role name: `judge`
  for a profile with `brief_kind: judge` or the `exception_judge` capability, or a role a card of
  its catalogue convokes as a judge (its `jury`, a step with `brief_kind: judge` or a
  `judge_target`); `producer` for the `producer` capability; `all` for every role.

  A block is detected in a prompt by its text (comment header stripped, trailing blanks trimmed):
  a generated draft that composed it already carries it, and nothing is added twice.
  """

  alias Fleet.CapProfile
  alias Fleet.Catalogue

  @type audience :: :all | :judge | :producer

  @type entry :: %{
          id: String.t(),
          kind: :block | :modop,
          for: audience(),
          tree: :sp_blocks | :modops,
          file: Path.t(),
          text: String.t()
        }

  @declaration "sp_builder/socle.yaml"
  @audiences %{"all" => :all, "judge" => :judge, "producer" => :producer}

  @doc "The release's own system catalogue tree, the only place the socle is read from."
  @spec source_root() :: Path.t()
  def source_root, do: Application.app_dir(:lcars_fleet, "priv/catalogue-system")

  @doc "Relative path of the declaration inside a catalogue tree."
  @spec declaration() :: Path.t()
  def declaration, do: @declaration

  @doc """
  The declared socle, texts included, read once from `source_root/0` and cached. A missing or
  malformed declaration, or a named text that is absent or empty, raises: no socle, no pod.
  """
  @spec entries() :: [entry()]
  def entries do
    root = source_root()
    Fleet.SchemaCache.cached({__MODULE__, :entries, root}, fn -> parse!(root) end)
  end

  @doc false
  @spec parse!(Path.t()) :: [entry()]
  def parse!(root) do
    path = Path.join(root, @declaration)

    case YamlElixir.read_from_file(path) do
      {:ok, %{"socle" => items}} when is_list(items) and items != [] ->
        Enum.map(items, &entry!(&1, root, path))

      {:ok, other} ->
        raise "Socle: #{path} declares no `socle:` list (#{inspect(other)}) — no socle, no pod"

      {:error, reason} ->
        raise "Socle: #{path} unreadable (#{inspect(reason)}) — no socle, no pod"
    end
  end

  defp entry!(%{"for" => audience} = item, root, path) do
    for_ = Map.get(@audiences, audience) || bad_entry!(item, path)

    {kind, id, tree, file} =
      case item do
        %{"block" => id} when is_binary(id) -> {:block, id, :sp_blocks, id <> ".md"}
        %{"modop" => id} when is_binary(id) -> {:modop, id, :modops, Path.join(id, "sp.md")}
        _ -> bad_entry!(item, path)
      end

    unless Enum.all?(String.split(id, "/"), &Fleet.Slug.valid?/1), do: bad_entry!(item, path)

    %{id: id, kind: kind, for: for_, tree: tree, file: file, text: text!(root, tree, file, kind)}
  end

  defp entry!(item, _root, path), do: bad_entry!(item, path)

  @spec bad_entry!(term(), Path.t()) :: no_return()
  defp bad_entry!(item, path) do
    raise "Socle: #{path} — entry #{inspect(item)} is not `block: <core/x>` or " <>
            "`modop: <name>` with `for:` one of #{inspect(Map.keys(@audiences))} — " <>
            "no socle, no pod"
  end

  defp text!(root, tree, file, kind) do
    path = Path.join([root, Catalogue.rel(tree), file])

    case File.read(path) do
      {:ok, content} ->
        text = if kind == :block, do: block_body(content), else: content

        if String.trim(text) == "",
          do: raise("Socle: #{path} is empty — no socle, no pod"),
          else: text

      {:error, reason} ->
        raise "Socle: #{path} unreadable (#{inspect(reason)}) — no socle, no pod"
    end
  end

  @doc """
  A block file's composed body: its first HTML comment (the Date header) and the whitespace
  around it removed, trailing blanks trimmed. `Fleet.SPBuilder.Blocks` composes every block so.
  """
  @spec block_body(String.t()) :: String.t()
  def block_body(content) when is_binary(content) do
    content |> String.replace(~r/\A\s*<!--.*?-->\s*/s, "") |> String.trim_trailing()
  end

  @doc "Whether `block` (a name such as `core/evidence`) is a socle block."
  @spec block?(String.t()) :: boolean()
  def block?(block), do: Enum.any?(entries(), &(&1.kind == :block and &1.id == block))

  @doc "The socle text of `id`. Raises for an id the socle does not declare."
  @spec text_of!(String.t()) :: String.t()
  def text_of!(id) do
    case Enum.find(entries(), &(&1.id == id)) do
      %{text: text} -> text
      nil -> raise ArgumentError, "Socle: #{inspect(id)} is not a socle element"
    end
  end

  @doc """
  Whether `path` is the socle's own file for `id` — in the release tree, or in the configured
  system tree — rather than a catalogue's copy at the same relative path.
  """
  @spec own_file?(Path.t(), String.t()) :: boolean()
  def own_file?(path, id) do
    case Enum.find(entries(), &(&1.id == id)) do
      %{tree: tree, file: file} ->
        Path.expand(path) in Enum.map(system_dirs(tree), &Path.expand(Path.join(&1, file)))

      nil ->
        false
    end
  end

  @doc """
  The socle elements due to `profile`, in declaration order. `card_judges` are the roles the
  cards of its catalogue convoke as judges (`card_judges/1`).
  """
  @spec due(CapProfile.t(), [String.t()]) :: [entry()]
  def due(%CapProfile{} = profile, card_judges) when is_list(card_judges) do
    audience = %{
      all: true,
      judge: judge?(profile, card_judges),
      producer: CapProfile.has_capability?(profile, :producer)
    }

    Enum.filter(entries(), &Map.fetch!(audience, &1.for))
  end

  @doc """
  Whether `profile` judges: `brief_kind: judge`, the `exception_judge` capability, or a role the
  cards of its catalogue convoke as a judge.
  """
  @spec judge?(CapProfile.t(), [String.t()]) :: boolean()
  def judge?(%CapProfile{} = profile, card_judges) do
    CapProfile.brief_kind(profile) == "judge" or
      CapProfile.has_capability?(profile, :exception_judge) or
      profile_name(profile) in card_judges
  end

  defp profile_name(%CapProfile{metadata: %{"name" => name}}) when is_binary(name), do: name
  defp profile_name(_profile), do: nil

  @doc """
  The roles the cards of `root` convoke as judges, sorted: every `jury` member, and the role of a
  step that declares `brief_kind: judge`, or a `judge_target` without `brief_kind: worker`. Cards
  are read as raw YAML: their validation belongs to the workflow loader, so an unreadable card
  contributes nothing here.
  """
  @spec card_judges(Path.t()) :: [String.t()]
  def card_judges(root) when is_binary(root) do
    [root, Catalogue.rel(:workflow_maps), "*.yaml"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.flat_map(&judges_of_card/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp judges_of_card(path) do
    case YamlElixir.read_from_file(path) do
      {:ok, %{"spec" => %{} = spec}} -> jury(spec) ++ judging_steps(spec)
      _ -> []
    end
  end

  defp jury(%{"jury" => jury}) when is_list(jury), do: Enum.filter(jury, &is_binary/1)
  defp jury(_spec), do: []

  defp judging_steps(%{"steps" => %{} = steps}) do
    for {_name, %{"role" => role} = step} <- steps, is_binary(role), judging_step?(step), do: role
  end

  defp judging_steps(_spec), do: []

  defp judging_step?(%{"brief_kind" => "judge"}), do: true
  defp judging_step?(%{"brief_kind" => "worker"}), do: false
  defp judging_step?(%{"judge_target" => target}), do: is_binary(target)
  defp judging_step?(_step), do: false

  @doc """
  The socle bundles named in `profile`'s `modop_set.incompatible` — a declaration that would
  withdraw them from the role. Flat names and incompatible pairs both count.
  """
  @spec withdrawn(CapProfile.t()) :: [String.t()]
  def withdrawn(%CapProfile{spec: spec}) do
    named =
      case spec do
        %{"modop_set" => %{"incompatible" => list}} when is_list(list) ->
          List.flatten(list)

        _ ->
          []
      end

    for %{kind: :modop, id: id} <- entries(), id in named, do: id
  end

  @doc """
  The pod prompt: the rendered template, then the socle blocks of `due` that neither it nor the
  draft already carries (each behind a `<!-- socle:<id> -->` marker), then the role's draft.
  Socle bundles travel with the modop fragments of the template, not here.
  """
  @spec assemble(String.t(), String.t(), [entry()]) :: String.t()
  def assemble(sp_md, draft, due) when is_binary(sp_md) and is_binary(draft) do
    carried = sp_md <> "\n" <> draft

    case Enum.filter(due, &(&1.kind == :block and not carries?(carried, &1))) do
      [] ->
        sp_md <> "\n\n---\n\n" <> draft

      added ->
        socle = Enum.map_join(added, "\n\n", &"<!-- socle:#{&1.id} -->\n#{&1.text}")
        sp_md <> "\n\n---\n\n" <> socle <> "\n\n---\n\n" <> draft
    end
  end

  @doc "The ids of the `due` elements whose text `prompt` does not carry, in declaration order."
  @spec missing(String.t(), [entry()]) :: [String.t()]
  def missing(prompt, due) when is_binary(prompt) do
    for entry <- due, not carries?(prompt, entry), do: entry.id
  end

  defp carries?(prompt, %{text: text}), do: String.contains?(prompt, String.trim(text))

  @doc """
  The files of catalogue `root` that sit at the relative path of a socle element or of the
  declaration, as `{id, path}` — none of them is read. The system trees themselves are not
  catalogue copies and are never reported.
  """
  @spec shadows(Path.t()) :: [{String.t(), Path.t()}]
  def shadows(root) when is_binary(root) do
    declaration =
      for path <- [Path.join(root, @declaration)],
          File.exists?(path),
          Path.expand(path) not in system_declarations(),
          do: {"socle.yaml", path}

    elements =
      for entry <- entries(),
          dir <- own_dirs(root, entry.tree),
          path = Path.join(dir, entry.file),
          File.exists?(path),
          do: {entry.id, path}

    declaration ++ elements
  end

  defp system_declarations do
    Enum.map([source_root(), Catalogue.system_root()], &Path.expand(Path.join(&1, @declaration)))
  end

  # The catalogue's own directory for `tree` (its fine override included), never a system one.
  defp own_dirs(root, tree) do
    system = Enum.map(system_dirs(tree), &Path.expand/1)
    root |> Catalogue.tree_scope(tree) |> Enum.reject(&(Path.expand(&1) in system))
  end

  defp system_dirs(tree) do
    rel = Catalogue.rel(tree)
    Enum.uniq([Path.join(source_root(), rel), Path.join(Catalogue.system_root(), rel)])
  end
end
