defmodule Fleet.Workflow.StepOutputs do
  @moduledoc """
  Derives output-existence and size facts from a step's declared paths, judged on what the
  producer DELIVERS: the regular files its delivered commit tracks, as `view/4` sees them in an
  engine quarantine (`Fleet.PodRepo.Delivery.listing/4`). Nothing is read in the pod's tree: a
  file left on disk but never committed is not delivered, and no link is ever followed.
  GateEngine drops whatever the pod reports under these keys and sets them from derive/2 only,
  for a step whose gate rules cite them (`judged_patterns/1`).

  A declared path is a glob over paths relative to the repository root. Each {...} segment becomes
  * first: dates have no prescribed format. `*` and `?` match within one path segment, `**`
  matches across segments wherever it stands, `[...]` is a class of one character other than `/`
  (`[!...]` and `[^...]` negate it, a `]` right after the opening bracket is a member, `-` makes a
  range). A backslash is a literal character, never an escape. Dot files match like any other.
  Matching is on valid UTF-8 paths; a path that is not valid UTF-8 matches no pattern. Absolute
  paths, `..` components, a `/` or a `[:` inside a class, a class the matcher cannot compile and a
  glob with no literal directory before it (`*.md`, `**/x.md`: the whole repository would be
  listed) are refused (`patterns/1`, which the workflow-map loader also applies). A literal path
  at the root (`README.md`) is its own prefix.

  Every declared pattern must match a delivered file for outputs_exist; every pattern must have at
  least one nonempty match for outputs_non_empty. Files can predate this step; these facts
  establish neither authorship nor content quality.

  Missing, nil or empty outputs produce no facts (%{}). A refused declaration and no view of the
  delivered commit (none taken, or a refused one) log a reason and set both facts false.
  """

  require Logger

  alias Fleet.PodRepo.Delivery

  @doc """
  Names of system-derived facts. This function does not modify pod results; GateEngine drops these
  keys from what a pod reports and sets them only from derive/2.
  """
  @spec system_keys() :: [String.t()]
  def system_keys, do: ["outputs_exist", "outputs_non_empty"]

  @doc """
  The declared output patterns of a step spec: `{:ok, patterns}` (nonempty), `:none` when the step
  declares none (missing, nil or empty `outputs`), or `{:error, reason}` for a declaration that is
  not a list of strings, escapes the repository, holds a pattern that cannot be matched or one
  that would list the whole repository.
  """
  @spec patterns(map()) :: {:ok, [String.t()]} | :none | {:error, String.t()}
  def patterns(spec) when is_map(spec) do
    case Map.get(spec, "outputs") do
      nil -> :none
      [] -> :none
      declared -> check_declared(declared)
    end
  end

  defp check_declared(declared) do
    cond do
      not (is_list(declared) and Enum.all?(declared, &is_binary/1)) ->
        {:error, "malformed `outputs` (expected a list of strings, got #{inspect(declared)})"}

      Enum.any?(declared, &escapes?/1) ->
        {:error,
         "a declared output escapes the repository (absolute path or `..`): #{inspect(declared)}"}

      bad = Enum.find(declared, &match?({:error, _}, compile(&1))) ->
        {:error, "declared output #{inspect(bad)} is not a supported glob"}

      wide = Enum.find(declared, &(glob?(&1) and literal_prefix(&1) == "")) ->
        {:error,
         "declared output #{inspect(wide)} names no literal directory before its first glob: " <>
           "the whole repository would have to be listed"}

      true ->
        {:ok, declared}
    end
  end

  @doc """
  The patterns a gate judges: `{:ok, patterns}` when the step declares outputs and a rule of its
  gate cites a system key (`system_keys/0`); `:none` when it declares none, or no rule reads the
  facts (they would be derived for nothing; a soft gate evaluates no rule); `{:error, reason}` for
  a refused declaration a rule reads.
  """
  @spec judged_patterns(map()) :: {:ok, [String.t()]} | :none | {:error, String.t()}
  def judged_patterns(spec) when is_map(spec) do
    if cited?(Map.get(spec, "gate")), do: patterns(spec), else: :none
  end

  # A soft gate evaluates no rule: it hands the step to a gatekeeper.
  defp cited?(%{"type" => "soft"}), do: false
  defp cited?(%{"rules" => rules}), do: inspect(rules) =~ ~r/\boutputs_(exist|non_empty)\b/
  defp cited?(_no_rules), do: false

  # Refuse path shape separately from missing files, even if .. would stay inside the root.
  defp escapes?(path) do
    Path.type(path) != :relative or ".." in Path.split(path)
  end

  @doc """
  What the pod at `workspace` delivers, as far as the `declared` patterns go: `{:ok, %{"head" =>
  sha, "files" => [[path, size], ...]}}`, where `files` keeps, for each pattern, one matching file
  (a nonempty one when there is one) — enough for derive/2 and small enough to travel in a
  payload. `repo_url` is the forge repository.

  Refusals are those of `Fleet.PodRepo.Delivery.listing/4`, unchanged: `{:delivery_unavailable,
  _}` says nothing about the pod; the others are about what its repository holds. `declared` must
  have passed `patterns/1`. Options as for the listing.
  """
  @spec view(Path.t(), String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def view(workspace, repo_url, declared, opts \\ []) do
    with {:ok, %{head: head, files: files}} <-
           Delivery.listing(workspace, repo_url, Enum.map(declared, &literal_prefix/1), opts) do
      kept =
        declared
        |> Enum.flat_map(fn pattern -> representative(files, pattern) end)
        |> Enum.uniq()

      {:ok, %{"head" => head, "files" => Enum.map(kept, fn {path, size} -> [path, size] end)}}
    end
  end

  @doc "The commit a view saw (the map `view/4` returns), or nil for no view or a refused one."
  @spec viewed_commit(map() | nil) :: String.t() | nil
  def viewed_commit(%{"head" => sha}) when is_binary(sha), do: sha
  def viewed_commit(_no_view), do: nil

  defp representative(files, pattern) do
    hit? = matcher(pattern)
    matching = Enum.filter(files, fn {path, _size} -> hit?.(path) end)

    case Enum.find(matching, fn {_path, size} -> size > 0 end) || List.first(matching) do
      nil -> []
      file -> [file]
    end
  end

  # The leading directories of a pattern that hold no glob character: the listing needs nothing
  # outside them. A pattern without any glob character is its own prefix.
  defp literal_prefix(pattern) do
    segments = pattern |> expand_placeholders() |> String.split("/")

    if Enum.any?(segments, &glob?/1) do
      segments
      |> Enum.take_while(&(not glob?(&1)))
      |> Enum.map_join(&(&1 <> "/"))
    else
      Enum.join(segments, "/")
    end
  end

  defp glob?(pattern), do: pattern |> expand_placeholders() |> String.contains?(["*", "?", "["])

  @doc """
  Derives `%{"outputs_exist" => bool, "outputs_non_empty" => bool}` from `spec["outputs"]`,
  judged on `delivered` (the map of a view, `%{"error" => kind}` for a refused one, or nil when
  none was taken). Returns %{} for no declaration. Requires a map spec.
  """
  @spec derive(map(), map() | nil) :: %{optional(String.t()) => boolean()}
  def derive(spec, delivered) when is_map(spec) do
    case patterns(spec) do
      :none -> %{}
      {:error, reason} -> loud(reason)
      {:ok, declared} -> judge(declared, delivered)
    end
  rescue
    # A failed derivation must not look like an absent declaration.
    e -> loud("derivation raised (#{Exception.message(e)})")
  end

  defp judge(declared, %{"files" => files}) when is_list(files) do
    matched = Enum.map(declared, &sizes_for(files, &1))

    %{
      "outputs_exist" => Enum.all?(matched, &(&1 != [])),
      "outputs_non_empty" => Enum.all?(matched, fn sizes -> Enum.any?(sizes, &(&1 > 0)) end)
    }
  end

  defp judge(_declared, other),
    do: loud("no view of the delivered commit (#{describe(other)}) — declared outputs unchecked")

  @doc """
  What the gate of `spec` saw of each declared output on `delivered`, in words, for a failure
  notice and the producer's next order — or nil when no rule of its gate reads the output facts.

  Each declared pattern is named with `{n}` replaced by `n`, the ticket (the other placeholders
  stay as declared), and its state as the gate judged it, on the glob: `présent`, `absent` (no
  delivered file matches) or `vide` (only empty files match). When the gate could not judge —
  no declaration, a refused one, no view of the delivered commit — it says so and why, and names
  no state. Nothing delivered is ever named: only what the card declares.
  """
  @spec report(map(), map() | nil, integer() | nil) :: String.t() | nil
  def report(spec, delivered, n) when is_map(spec) do
    if cited?(Map.get(spec, "gate")), do: report_cited(spec, delivered, n)
  rescue
    e -> "outputs non vérifiés : la dérivation a levé (#{Exception.message(e)})"
  end

  defp report_cited(spec, delivered, n) do
    case patterns(spec) do
      :none ->
        "le step ne déclare aucun output : la porte n'a rien pu vérifier, ses faits sont faux"

      {:error, reason} ->
        "outputs non vérifiés : la déclaration de la carte est refusée (#{reason})"

      {:ok, declared} ->
        report_judged(declared, delivered, n)
    end
  end

  defp report_judged(declared, %{"files" => files}, n) when is_list(files) do
    Enum.map_join(declared, "\n", fn pattern ->
      "- `#{resolve(pattern, n)}` : #{state(sizes_for(files, pattern))}"
    end)
  end

  defp report_judged(declared, other, n) do
    "outputs non vérifiés : aucune vue du commit livré (#{describe(other)}). Attendus : " <>
      Enum.map_join(declared, ", ", &"`#{resolve(&1, n)}`")
  end

  defp state([]), do: "absent"
  defp state(sizes), do: if(Enum.any?(sizes, &(&1 > 0)), do: "présent", else: "vide")

  # Display only: the gate judges `{n}` as `*`, like every placeholder.
  defp resolve(pattern, n) when is_integer(n), do: String.replace(pattern, "{n}", to_string(n))
  defp resolve(pattern, _n), do: pattern

  defp describe(nil), do: "none taken: only a producer's delivered commit is viewed"
  defp describe(%{"error" => kind}), do: "refused: #{kind}"
  defp describe(other), do: "unreadable: #{inspect(other, limit: 5)}"

  defp sizes_for(files, pattern) do
    hit? = matcher(pattern)
    for [path, size] <- files, is_binary(path), is_integer(size), hit?.(path), do: size
  end

  @doc """
  Whether `pattern` is a glob this module can read (the syntax above), whatever its literal prefix:
  a matcher over paths already in hand (a diff) lists nothing, so `**/*.md` is admitted here.
  """
  @spec glob_valid?(term()) :: boolean()
  def glob_valid?(pattern) when is_binary(pattern) and pattern != "",
    do: not escapes?(pattern) and match?({:ok, _}, compile(pattern))

  def glob_valid?(_), do: false

  @doc "Whether the repository-relative `path` matches the glob `pattern` (false for an unreadable one)."
  @spec glob_match?(String.t(), String.t()) :: boolean()
  def glob_match?(pattern, path) when is_binary(pattern) and is_binary(path),
    do: matcher(pattern).(path)

  defp matcher(pattern) do
    case compile(pattern) do
      {:ok, rx} -> fn path -> String.valid?(path) and Regex.match?(rx, path) end
      {:error, _} -> fn _path -> false end
    end
  end

  defp expand_placeholders(pattern), do: Regex.replace(~r/\{[^}]*\}/, pattern, "*")

  # A glob as a regular expression over a whole path.
  defp compile(pattern) do
    with {:ok, source} <- translate(expand_placeholders(pattern), ""),
         {:ok, rx} <- Regex.compile("\\A" <> source <> "\\z", "su") do
      {:ok, rx}
    else
      _ -> {:error, pattern}
    end
  end

  defp translate("", acc), do: {:ok, acc}
  defp translate("**/" <> rest, acc), do: translate(rest, acc <> "(?:.*/)?")
  defp translate("**" <> rest, acc), do: translate(rest, acc <> ".*")
  defp translate("*" <> rest, acc), do: translate(rest, acc <> "[^/]*")
  defp translate("?" <> rest, acc), do: translate(rest, acc <> "[^/]")

  defp translate("[" <> rest, acc) do
    {negated?, rest} =
      case rest do
        "!" <> r -> {true, r}
        "^" <> r -> {true, r}
        r -> {false, r}
      end

    # A `]` right after the opening bracket is a member, not the end of the class.
    {first, rest} =
      case rest do
        "]" <> r -> {"]", r}
        r -> {"", r}
      end

    case String.split(rest, "]", parts: 2) do
      [members, tail] ->
        with {:ok, class} <- class(first <> members, negated?),
             do: translate(tail, acc <> class)

      [_unclosed] ->
        :error
    end
  end

  defp translate(<<c::utf8, rest::binary>>, acc),
    do: translate(rest, acc <> Regex.escape(<<c::utf8>>))

  defp translate(_invalid_utf8, _acc), do: :error

  # One character other than `/`: a class never crosses a segment.
  defp class(members, negated?) do
    if members == "" or String.contains?(members, ["/", "[:"]) do
      :error
    else
      escaped = String.replace(members, ["\\", "[", "]", "^"], &("\\" <> &1))
      {:ok, if(negated?, do: "[^/" <> escaped <> "]", else: "[" <> escaped <> "]")}
    end
  end

  defp loud(reason) do
    Logger.warning("StepOutputs: #{reason} — outputs_exist/outputs_non_empty forced false")
    %{"outputs_exist" => false, "outputs_non_empty" => false}
  end
end
