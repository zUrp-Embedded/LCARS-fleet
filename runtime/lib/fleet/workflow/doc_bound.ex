defmodule Fleet.Workflow.DocBound do
  @moduledoc """
  The DOC BOUND of a project: what a ticket of a card whose merge is `forced_within_bound` (the
  `doc` card) may change, judged by the machine on the REAL diff — at the scribe's delivery
  (`view/4`, a system fact of the step gate), then again on the head the pilot is about to merge.

  WHERE IT COMES FROM (`Fleet.Project.Declaration.doc_bound/2`, the one reader): the project's
  `.lcars.json` under `doc_bound` when it declares one — it REPLACES the catalogue's entirely, no
  key-by-key merge, narrower paths narrow and wider paths widen; otherwise the DEFAULT its
  catalogue declares under `doc_bound` in `catalogue.yaml` (`Fleet.Catalogue.doc_bound/1`), which a
  project without any `.lcars.json` takes too. A declared bound that is invalid, or a declaration
  that cannot be read, never falls back on the default: it refuses the card, with its cause.

      "doc_bound": {"paths": ["README.md", "docs/**"], "max_lines": 400, "max_files": 20}

  - `paths` (required, nonempty): globs over repository-relative paths, in the syntax of
    `Fleet.Workflow.StepOutputs` (`*`, `?`, `**`, `[...]`). Every changed path — added, modified,
    removed, both sides of a move — must match one of them.
  - `max_lines` (required, ≥ 1): the size of the diff base → head, lines added plus lines removed.
    A binary file counts no line.
  - `max_files` (optional, ≥ 1): the number of changed paths.

  There is NO DEFAULT IN THE CODE, for any key: the only default is the one a catalogue declares,
  whole, and a bound is never completed with values written here. A project whose catalogue
  declares no bound, and that declares none itself, has no doc card (`issue_create` refuses it); a
  bound absent at merge time is an escalation. A catalogue's bound is validated at boot by these
  same rules (`Fleet.Workflow.CatalogueGuards.validate_doc_bound!/1`).

  THE HARD FLOOR is refused even when `paths` covers it (`floor?/1`): the root `.lcars.json` (the
  declaration that holds this very bound), anything under `.gitea/` (the project's CI and probes —
  the CI is what this card's merge stands on), the harness instruction files
  (`Fleet.Workflow.DeliverableGate.harness_files/0`, the root `CLAUDE.md` among them) and anything
  under a `.claude` directory. A bound — a catalogue's or a project's — cannot open a way around
  the jury of the code card.

  Neither place can be widened by a ticket of the project it bounds: every delivery that touches
  the root `.lcars.json` is refused (`Fleet.Workflow.DeliverableGate`), so only the project's human
  changes a project's bound, outside the rail; the catalogue's lives in the shipped catalogue, out
  of every project's reach, and changes by a ticket of lcars-fleet put in production by a deploy.
  """

  require Logger

  alias Fleet.Credentials.Shell
  alias Fleet.PodRepo.Delivery
  alias Fleet.Workflow.{DeliverableGate, StepOutputs}

  @key "doc_bound"
  @fact "diff_within_bound"
  @git_timeout_ms 60_000
  @max_diff_bytes 16_777_216

  @enforce_keys [:paths, :max_lines]
  defstruct [:paths, :max_lines, :max_files]

  @type t :: %__MODULE__{
          paths: [String.t()],
          max_lines: pos_integer(),
          max_files: pos_integer() | nil
        }

  @typedoc "One changed path: lines added, lines removed (0 and 0 for a binary file)."
  @type entry :: {String.t(), non_neg_integer(), non_neg_integer()}

  @type refusal ::
          {:floor, String.t()}
          | {:outside, String.t()}
          | {:too_large, non_neg_integer(), pos_integer()}
          | {:too_many_files, non_neg_integer(), pos_integer()}

  @doc "The declaration key that carries the bound."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The system fact a step gate cites to judge a delivery against the bound."
  @spec fact() :: String.t()
  def fact, do: @fact

  @doc "System-owned gate facts: a pod reporting them under these names is ignored."
  @spec system_keys() :: [String.t()]
  def system_keys, do: [@fact]

  @doc "Whether a step's gate evaluates a rule that cites the bound's fact (a soft gate never does)."
  @spec cited?(term()) :: boolean()
  def cited?(%{"type" => "soft"}), do: false

  def cited?(%{"rules" => rules}) when is_list(rules),
    do: Enum.any?(rules, &(is_binary(&1) and &1 =~ ~r/\b#{@fact}\b/))

  def cited?(_), do: false

  @doc """
  Reads the declaration's `doc_bound` block: `{:ok, bound}`, or `{:error, why}` (in words) for a
  block that is not a bound. The same rules as the declaration schema, held here too because the
  readers of an existing `.lcars.json` do not validate it whole.
  """
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(%{"paths" => paths, "max_lines" => max_lines} = block) do
    max_files = Map.get(block, "max_files")

    with :ok <- known_keys(block),
         :ok <- check_paths(paths),
         :ok <- check_count("max_lines", max_lines),
         :ok <- if(is_nil(max_files), do: :ok, else: check_count("max_files", max_files)) do
      {:ok, %__MODULE__{paths: paths, max_lines: max_lines, max_files: max_files}}
    end
  end

  def parse(other) when is_map(other), do: {:error, "`paths` and `max_lines` are required"}
  def parse(_other), do: {:error, "`#{@key}` must be an object"}

  defp known_keys(block) do
    case Map.keys(block) -- ["paths", "max_lines", "max_files"] do
      [] -> :ok
      extra -> {:error, "unknown key(s) #{inspect(extra)}"}
    end
  end

  defp check_paths(paths) when is_list(paths) and paths != [] do
    cond do
      not Enum.all?(paths, &is_binary/1) ->
        {:error, "`paths` must be a nonempty list of globs"}

      bad = Enum.find(paths, &(not StepOutputs.glob_valid?(&1))) ->
        {:error, "`paths` holds #{inspect(bad)}, not a repository-relative glob"}

      true ->
        :ok
    end
  end

  defp check_paths(_paths), do: {:error, "`paths` must be a nonempty list of globs"}

  defp check_count(_key, n) when is_integer(n) and n >= 1, do: :ok
  defp check_count(key, _n), do: {:error, "`#{key}` must be an integer ≥ 1"}

  @doc "Whether `path` is under the hard floor, refused whatever the bound's `paths` say."
  @spec floor?(String.t()) :: boolean()
  def floor?(path) when is_binary(path) do
    segments = Path.split(path)

    segments == [Fleet.Layout.project_declaration_file()] or
      List.first(segments) == ".gitea" or
      ".claude" in segments or
      List.last(segments) in DeliverableGate.harness_files()
  end

  @doc """
  Judges a diff (`measure/4`'s entries) against the bound, first refusal in this order: a path of
  the floor, a path outside `paths`, the size, the number of files. An empty diff passes.
  """
  @spec check(t(), [entry()]) :: :ok | {:error, refusal()}
  def check(%__MODULE__{} = bound, entries) when is_list(entries) do
    paths = Enum.map(entries, &elem(&1, 0))
    lines = Enum.reduce(entries, 0, fn {_path, added, removed}, acc -> acc + added + removed end)

    cond do
      path = Enum.find(paths, &floor?/1) ->
        {:error, {:floor, path}}

      path = Enum.find(paths, &(not covered?(bound, &1))) ->
        {:error, {:outside, path}}

      lines > bound.max_lines ->
        {:error, {:too_large, lines, bound.max_lines}}

      is_integer(bound.max_files) and length(paths) > bound.max_files ->
        {:error, {:too_many_files, length(paths), bound.max_files}}

      true ->
        :ok
    end
  end

  defp covered?(%__MODULE__{paths: globs}, path),
    do: Enum.any?(globs, &StepOutputs.glob_match?(&1, path))

  @doc "What the producer changes about a refusal, in the operator's language: the path, or the sizes."
  @spec remedy(refusal()) :: String.t()
  def remedy({:floor, path}),
    do:
      "`#{path}` est sous le plancher dur de la carte doc (déclaration du projet, `.gitea/`, " <>
        "fichiers de consignes du harnais, `.claude`) : aucune borne ne l'ouvre. Sors-le de ta " <>
        "livraison ; s'il doit changer, c'est un ticket de code, pas un ticket doc — dis-le dans " <>
        "ton `summary`."

  def remedy({:outside, path}),
    do:
      "`#{path}` est hors de la borne doc de ce projet (`doc_bound.paths` de son `.lcars.json`, " <>
        "ou à défaut de son catalogue). Sors-le de ta livraison : ne change que des chemins de la " <>
        "borne. S'il doit changer, c'est un ticket de code — dis-le dans ton `summary`."

  def remedy({:too_large, lines, max}),
    do:
      "ta livraison change #{lines} lignes (ajoutées + retirées) pour #{max} permises par la " <>
        "borne doc de ce projet (`doc_bound.max_lines`). Réduis-la sous #{max} lignes ; ce qui ne " <>
        "tient pas dans la borne est un autre ticket."

  def remedy({:too_many_files, files, max}),
    do:
      "ta livraison change #{files} fichiers pour #{max} permis par la borne doc de ce projet " <>
        "(`doc_bound.max_files`). Réduis-la à #{max} fichiers au plus ; le reste est un autre ticket."

  @doc "The refusal in one clause, for an escalation that names its cause."
  @spec describe(refusal()) :: String.t()
  def describe({:floor, path}), do: "`#{path}` est sous le plancher dur de la carte doc"
  def describe({:outside, path}), do: "`#{path}` est hors de la borne doc du projet"

  def describe({:too_large, lines, max}),
    do: "le diff change #{lines} lignes pour #{max} permises par la borne"

  def describe({:too_many_files, files, max}),
    do: "le diff change #{files} fichiers pour #{max} permis par la borne"

  @doc """
  The diff of `head` against its merge base with `base` (both revisions of the repository
  `git_dir`): one entry per changed path, both sides of a move apart (`--no-renames`), never
  through a textconv or external diff driver. Option `:env` (default `[]`) is the git environment.
  `{:error, reason}` when git fails or prints a line the parser does not know.
  """
  @spec measure(Path.t(), String.t(), String.t(), keyword()) ::
          {:ok, [entry()]} | {:error, term()}
  def measure(git_dir, base, head, opts \\ []) do
    args =
      Shell.git_safe_config_args() ++
        [
          "-C",
          git_dir,
          "diff",
          "--numstat",
          "-z",
          "--no-renames",
          "--no-textconv",
          "--no-ext-diff",
          "#{base}...#{head}",
          "--"
        ]

    case Shell.run("git", args,
           env: Keyword.get(opts, :env, []),
           timeout_ms: @git_timeout_ms,
           max_output_bytes: @max_diff_bytes
         ) do
      {:ok, {out, 0}} -> parse_numstat(String.split(out, <<0>>, trim: true), [])
      {:ok, {out, rc}} -> {:error, {:diff_failed, rc, String.slice(out, 0, 300)}}
      {:error, reason} -> {:error, {:diff_failed, reason}}
    end
  end

  defp parse_numstat([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_numstat([entry | rest], acc) do
    case Regex.run(~r/\A(\d+|-)\t(\d+|-)\t(.+)\z/s, entry) do
      [_, added, removed, path] ->
        parse_numstat(rest, [{path, count(added), count(removed)} | acc])

      nil ->
        {:error, {:diff_unparsed, String.slice(entry, 0, 200)}}
    end
  end

  defp count("-"), do: 0
  defp count(n), do: String.to_integer(n)

  @doc """
  The scribe's delivery, judged against the bound: the pod's `HEAD` is fetched into an engine
  quarantine with the forge's branches (`Fleet.PodRepo.Delivery.with_delivery/5`), and its diff
  is measured against the forge's code branch there — what the pod's PR will show, never what its
  repository says of itself. `bound` is the project's, as read when the completion arrived
  (`Fleet.Project.Declaration.doc_bound/2`'s result).

  `{:ok, %{"head" => sha, "bound" => verdict}}` where `verdict` is `%{"verdict" => "within"}` or
  `%{"verdict" => "outside", "remedy" => text}`; a project without a readable bound gives
  `%{"verdict" => "absent", "remedy" => text}` without fetching anything. Refusals are those of
  the delivery; a diff the engine could not measure is `{:delivery_unavailable, {:diff, reason}}`.
  Options as for the delivery.

  The quarantine copies the forge's commits and trees, not its blobs (`forge_blobs: :read`), then
  brings the blobs the measure reads, both sides of each changed path
  (`Fleet.PodRepo.Delivery.fetch_diff_blobs/3`; `{:delivery_unavailable, {:forge_blobs, _}}` when
  it cannot): a file the delivery does not change stays on the forge.
  """
  @spec view(Path.t(), String.t(), {:ok, t()} | {:error, term()}, keyword()) ::
          {:ok, map()} | {:error, term()}
  def view(workspace, repo_url, bound, opts \\ [])

  def view(workspace, repo_url, {:ok, %__MODULE__{} = bound}, opts) do
    opts = Keyword.put(opts, :forge_blobs, :read)

    Delivery.with_delivery(workspace, repo_url, "HEAD", opts, fn d ->
      base = "refs/forge/#{Fleet.Layout.code_branch()}"

      with :ok <- Delivery.fetch_diff_blobs(d, ["#{base}...#{d.head}"]),
           do: measured(bound, d, base)
    end)
  end

  def view(_workspace, _repo_url, {:error, why}, _opts),
    do: {:ok, %{"bound" => %{"verdict" => "absent", "remedy" => absent_remedy(why)}}}

  defp measured(bound, d, base) do
    case measure(d.quarantine, base, d.head, env: Fleet.PodRepo.Fetch.engine_env()) do
      {:ok, entries} -> {:ok, %{"head" => d.head, "bound" => verdict(check(bound, entries))}}
      {:error, reason} -> {:error, {:delivery_unavailable, {:diff, reason}}}
    end
  end

  defp verdict(:ok), do: %{"verdict" => "within"}
  defp verdict({:error, refusal}), do: %{"verdict" => "outside", "remedy" => remedy(refusal)}

  defp absent_remedy(why),
    do:
      "le projet ne déclare plus de borne doc lisible (#{describe_absence(why)}) : rien n'est à " <>
        "corriger de ton côté. Rends `blocked` en le disant : la borne est l'affaire de l'humain " <>
        "du projet."

  @doc "Why a project has no usable bound, in words (`Fleet.Project.Declaration.doc_bound/2`'s errors)."
  @spec describe_absence(term()) :: String.t()
  def describe_absence(:absent),
    do: "aucune clé `#{@key}` dans son `.lcars.json`, et son catalogue n'en déclare aucune"

  def describe_absence(:no_declaration),
    do: "aucun `.lcars.json`, et son catalogue ne déclare aucune borne"

  def describe_absence({:invalid, why}), do: "`#{@key}` invalide : #{why}"
  def describe_absence({:unreadable, why}), do: "`.lcars.json` illisible (#{inspect(why)})"

  def describe_absence({:catalogue_invalid, why}),
    do: "la borne par défaut de son catalogue est invalide : #{why}"

  def describe_absence({:catalogue_unreadable, why}),
    do: "le manifeste de son catalogue est illisible (#{inspect(why)})"

  def describe_absence(other), do: inspect(other)

  @doc """
  The gate fact from a delivery view (`payload["delivered"]`): `%{"diff_within_bound" => true}`
  only for a view whose verdict is `within`; false for any other verdict, a refused view or none.
  """
  @spec derive(map() | nil) :: %{String.t() => boolean()}
  def derive(%{"bound" => %{"verdict" => "within"}}), do: %{@fact => true}

  def derive(other) do
    Logger.info(
      "DocBound: delivery not within the doc bound (#{summary(other)}) — #{@fact} false"
    )

    %{@fact => false}
  end

  @doc "What the scribe changes, read from a delivery view whose verdict is not `within`."
  @spec delivered_remedy(map() | nil) :: String.t()
  def delivered_remedy(%{"bound" => %{"remedy" => text}}) when is_binary(text), do: text

  def delivered_remedy(%{"error" => kind}),
    do:
      "ta livraison n'a pas pu être lue (`#{kind}`) : la borne doc n'a rien pu mesurer. Vérifie " <>
        "que ton travail est commité, puis rends à nouveau."

  def delivered_remedy(_none),
    do:
      "la borne doc n'a pas pu être mesurée sur ta livraison : vérifie que ton travail est commité."

  defp summary(%{"bound" => %{"verdict" => v}}), do: v
  defp summary(%{"error" => kind}), do: "refused: #{kind}"
  defp summary(nil), do: "no view taken"
  defp summary(other), do: inspect(other, limit: 5)
end
