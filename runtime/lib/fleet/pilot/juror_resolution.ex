defmodule Fleet.Pilot.JurorResolution do
  @moduledoc """
  The reduced mandate of a PR juror: when the PR's head `H2` only integrates its base branch into
  a head `H1` the whole card jury already approved, the juror judges the RESOLUTION — what `H2`
  changes beyond the mechanical merge of `H1` and the integrated base commit `B` — not the whole
  deliverable again. The verdict is still posted on `H2`: this changes what the juror examines,
  never what it signs, and the merge gate keeps reading verdicts by exact commit.

  `decide/5` returns `{:reduced, info}` only when every step below is established, and `:full`
  otherwise — a reduced mandate given wrongly lets unjudged code through, a full one given wrongly
  only costs a re-judgment:

  1. **Approved head** (`approved_head/4`, on `pull_reviews`, dismissed reviews included): each
     juror of the card has an APPROVED review from its role's account (a login that is a role's
     account AND projects to that juror in the project) on the same commit `H1` ≠ `H2`, with no
     REQUEST_CHANGES from that account after it, whatever its commit or dismissal. The forge's
     branch protection dismisses approvals when `H2` is pushed (`dismiss_stale_approvals`), so a
     dismissed approval counts; the fleet itself never dismisses a review.
  2. **Relation** (`relation/5`, git in an engine quarantine filled from the forge): the forge's
     head branch is exactly `H2`; `H1` is an ancestor of `H2`; `B` = the single merge base of
     `H2` and the base branch is NOT an ancestor of `H1` (`H2` did integrate base commits `H1`
     lacked) and `H1` is not an ancestor of `B`; `git merge-tree --write-tree H1 B` gives the
     mechanical merge `R` (conflicts marked). `git diff R H2` is the resolution: conflict hunks,
     and anything that comes neither from `H1` nor from `B` (an ordinary commit slipped in with
     the merge, a line rewritten outside a conflict) — nothing escapes it.

  Any read that fails, raises or answers outside these shapes is `:full`, logged.
  """

  require Logger

  alias Fleet.Credentials.RoleIdentity
  alias Fleet.Credentials.Shell
  alias Fleet.Forge.Client.Jury
  alias Fleet.Forge.Payload
  alias Fleet.PodRepo.Fetch

  # The order names at most this many files the resolution touches; the diff itself is the source.
  @max_files 100
  @sha ~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\z/

  @type decision :: %{role: String.t(), dismissed: boolean()}
  @type info :: %{
          h1: String.t(),
          h2: String.t(),
          base: String.t(),
          base_branch: String.t(),
          tree: String.t(),
          files: [String.t()],
          conflicts: [String.t()],
          decisions: [decision()]
        }

  @doc """
  The mandate of `role`, a juror of PR `pr` in `repo`, judged by `jury` (the card's juror roles,
  or a function returning them, called once).
  `{:reduced, info}` when the PR's head only integrates its base into a head the whole jury
  approved, `:full` otherwise. `opts`: `:base_url`, `:auth` (default true) and `:scratch_root`,
  as for `Fleet.Pilot.ConflictProbe.probe/3`.
  """
  @spec decide(
          module(),
          String.t(),
          integer(),
          {String.t(), [String.t()] | (-> [String.t()])},
          keyword(),
          keyword()
        ) ::
          {:reduced, info()} | :full
  def decide(forge, repo, pr, {role, jury}, forge_opts, opts \\ []) do
    with true <- Fleet.Opts.exported?(forge, :get_pull, 3),
         true <- Fleet.Opts.exported?(forge, :pull_reviews, 3),
         jury when is_list(jury) <- if(is_function(jury, 0), do: jury.(), else: jury),
         true <- role in jury,
         {:ok, pull} <- forge.get_pull(repo, pr, forge_opts),
         {:ok, %{h2: h2} = heads} <- heads(pull),
         {:ok, reviews} when is_list(reviews) <- forge.pull_reviews(repo, pr, forge_opts),
         {:ok, %{sha: h1, decisions: decisions}} <- approved_head(reviews, jury, h2, repo),
         {:ok, rel} <- forge_relation(repo, h1, heads, opts) do
      {:reduced,
       Map.merge(rel, %{h1: h1, h2: h2, base_branch: heads.base_branch, decisions: decisions})}
    else
      reason -> full(repo, pr, role, reason)
    end
  rescue
    e -> full(repo, pr, role, {:raised, Exception.message(e)})
  end

  defp full(repo, pr, role, reason) do
    Logger.info(
      "JurorResolution: #{repo}##{pr} #{role} → full mandate (#{inspect(reason, limit: 8)})"
    )

    :full
  end

  defp heads(pull) when is_map(pull) do
    h2 = Payload.head_sha(pull)
    head_branch = Payload.head_ref(pull)
    base_branch = Payload.base_ref(pull)

    if is_binary(h2) and h2 =~ @sha and nonempty?(head_branch) and nonempty?(base_branch),
      do: {:ok, %{h2: h2, head_branch: head_branch, base_branch: base_branch}},
      else: {:error, {:pull_shape, h2, head_branch, base_branch}}
  end

  defp heads(other), do: {:error, {:pull_shape, other}}

  defp nonempty?(s), do: is_binary(s) and s != ""

  @doc """
  The commit every juror of `jury` approved, per the rule of the moduledoc, among `reviews` as
  `pull_reviews` projects them (oldest first), `head` excluded. When several commits qualify, the
  one the jury finished approving last. `{:ok, %{sha, decisions}}` or `{:error, reason}`.
  """
  @spec approved_head([map()], [String.t()], String.t(), String.t()) ::
          {:ok, %{sha: String.t(), decisions: [decision()]}} | {:error, term()}
  def approved_head(_reviews, [], _head, _repo), do: {:error, :no_jury}

  def approved_head(reviews, jury, head, repo) do
    indexed = Enum.with_index(reviews)
    per_juror = Map.new(jury, fn juror -> {juror, valid_approvals(indexed, juror, repo)} end)

    common =
      per_juror
      |> Map.values()
      |> Enum.map(&MapSet.new(Map.keys(&1)))
      |> Enum.reduce(&MapSet.intersection/2)
      |> MapSet.delete(head)

    case Enum.max_by(common, &completed_at(per_juror, &1), fn -> nil end) do
      nil ->
        {:error, :no_approved_head}

      sha ->
        {:ok,
         %{
           sha: sha,
           decisions:
             Enum.map(jury, fn juror ->
               {_i, dismissed} = per_juror |> Map.fetch!(juror) |> Map.fetch!(sha)
               %{role: juror, dismissed: dismissed}
             end)
         }}
    end
  end

  # The index at which the last juror approved `sha`: the jury's approval of it completed there.
  defp completed_at(per_juror, sha),
    do: per_juror |> Map.values() |> Enum.map(&elem(Map.fetch!(&1, sha), 0)) |> Enum.max()

  # `commit => {index, dismissed?}` of the juror's role-account APPROVED reviews that no later
  # REQUEST_CHANGES of that account repeals; the latest approval of a commit is kept.
  defp valid_approvals(indexed, juror, repo) do
    own = Enum.filter(indexed, fn {r, _i} -> role_account?(Jury.review_login(r), juror, repo) end)

    last_refusal =
      own
      |> Enum.filter(fn {r, _i} -> Jury.review_state(r) == "REQUEST_CHANGES" end)
      |> Enum.map(fn {_r, i} -> i end)
      |> Enum.max(fn -> -1 end)

    own
    |> Enum.filter(fn {r, i} ->
      commit = Jury.review_commit(r)

      Jury.review_state(r) == "APPROVED" and i > last_refusal and is_binary(commit) and
        commit =~ @sha
    end)
    |> Map.new(fn {r, i} -> {Jury.review_commit(r), {i, Jury.review_dismissed?(r)}} end)
  end

  # A role's account (never a stranger whose login merely reads as the role) that projects to this
  # juror in the project — the jury's own projection (`Fleet.Forge.Client.Jury`).
  defp role_account?(login, juror, repo) when is_binary(login) and login != "" do
    login = String.downcase(login)

    match?({:ok, _}, RoleIdentity.role_of_login(login)) and
      RoleIdentity.role_in(login, repo) == juror
  end

  defp role_account?(_login, _juror, _repo), do: false

  defp forge_relation(repo, h1, heads, opts) do
    with {:ok, url} <- Fleet.Project.Onboard.repo_url(repo, Keyword.take(opts, [:base_url])) do
      opts
      |> Fetch.scratch_root()
      |> Fetch.with_quarantine(&relation_in(&1, url, h1, heads, opts))
    end
  end

  # The PR's base and head branches, read from the forge into the quarantine `q`, then related.
  defp relation_in(q, url, h1, heads, opts) do
    branches = Enum.uniq([heads.base_branch, heads.head_branch])

    with :ok <- Fleet.Pilot.ConflictProbe.forge_branches(q, url, branches, opts) do
      relation(
        q,
        h1,
        heads.h2,
        "refs/forge/" <> heads.base_branch,
        "refs/forge/" <> heads.head_branch
      )
    end
  end

  @doc """
  The relation of `h1`, the base branch `base_ref` and `h2` (the tip of `head_ref`) in the
  repository at `dir`, where both refs are present. `{:ok, %{base, tree, files, conflicts}}` —
  `base` the integrated base commit `B`, `tree` the mechanical merge of `h1` and `B`, `files` the
  paths `git diff tree h2` touches, `conflicts` the paths the mechanical merge left conflicted —
  or `{:error, reason}` for every relation that is not an integration of the base into `h1`, or
  that git cannot decide.
  """
  @spec relation(Path.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok,
           %{base: String.t(), tree: String.t(), files: [String.t()], conflicts: [String.t()]}}
          | {:error, term()}
  def relation(dir, h1, h2, base_ref, head_ref) do
    with {:ok, ^h2} <- rev(dir, head_ref) |> head_is(h2),
         {:ok, ^h1} <- rev(dir, h1),
         :ok <- differ(h1, h2),
         {:ok, true} <- ancestor?(dir, h1, h2) |> required(:h1_not_in_history),
         {:ok, base} <- single_merge_base(dir, h2, base_ref),
         {:ok, false} <- ancestor?(dir, base, h1) |> refused(:base_not_integrated),
         {:ok, false} <- ancestor?(dir, h1, base) |> refused(:h1_in_base),
         {:ok, tree, conflicts} <- merge_tree(dir, h1, base),
         {:ok, files} <- changed(dir, tree, h2) do
      {:ok, %{base: base, tree: tree, files: files, conflicts: conflicts}}
    end
  end

  defp head_is({:ok, sha}, sha), do: {:ok, sha}
  defp head_is({:ok, other}, h2), do: {:error, {:head_moved, other, h2}}
  defp head_is(err, _h2), do: err

  defp differ(sha, sha), do: {:error, :head_is_approved_head}
  defp differ(_h1, _h2), do: :ok

  defp required({:ok, true}, _why), do: {:ok, true}
  defp required({:ok, false}, why), do: {:error, why}
  defp required(err, _why), do: err

  defp refused({:ok, false}, _why), do: {:ok, false}
  defp refused({:ok, true}, why), do: {:error, why}
  defp refused(err, _why), do: err

  defp rev(dir, ref) do
    case git(dir, ["rev-parse", "--verify", "--quiet", "--end-of-options", ref <> "^{commit}"]) do
      {:ok, {out, 0}} -> sha_line(String.trim(out))
      other -> {:error, {:unknown_commit, ref, other}}
    end
  end

  defp sha_line(line), do: if(line =~ @sha, do: {:ok, line}, else: {:error, {:not_a_sha, line}})

  defp ancestor?(dir, a, b) do
    case git(dir, ["merge-base", "--is-ancestor", a, b]) do
      {:ok, {_, 0}} -> {:ok, true}
      {:ok, {_, 1}} -> {:ok, false}
      other -> {:error, {:is_ancestor, a, b, other}}
    end
  end

  # Several merge bases (criss-cross history): which base commit was integrated is not decided.
  defp single_merge_base(dir, h2, base_ref) do
    case git(dir, ["merge-base", "--all", h2, base_ref]) do
      {:ok, {out, 0}} ->
        case String.split(out, "\n", trim: true) do
          [one] -> sha_line(one)
          many -> {:error, {:merge_bases, many}}
        end

      other ->
        {:error, {:merge_base, other}}
    end
  end

  # `git merge-tree --write-tree` (git >= 2.38): exit 0 clean, 1 conflicted, the tree on the first
  # line either way; with `--name-only` the conflicted paths follow, one per line, then a blank line.
  defp merge_tree(dir, h1, base) do
    case git(dir, ["merge-tree", "--write-tree", "--no-messages", "--name-only", h1, base]) do
      {:ok, {out, code}} when code in [0, 1] ->
        [first | rest] = String.split(out, "\n")

        with {:ok, tree} <- sha_line(first) do
          {:ok, tree, rest |> Enum.take_while(&(&1 != "")) |> Enum.uniq()}
        end

      other ->
        {:error, {:merge_tree, other}}
    end
  end

  defp changed(dir, tree, h2) do
    case git(dir, ["diff", "--no-renames", "--no-ext-diff", "--name-only", "-z", tree, h2]) do
      {:ok, {out, 0}} -> {:ok, String.split(out, <<0>>, trim: true)}
      other -> {:error, {:diff, other}}
    end
  end

  defp git(dir, args),
    do: Shell.git(Shell.git_safe_config_args() ++ ["-C", dir | args], env: Fetch.engine_env())

  @doc """
  The order's section for a reduced mandate: the approved head, each juror's decision on it, and
  the commands that show the resolution in the juror's workspace. `outputs_line/0` replaces the
  deliverable's description in the order.
  """
  @spec section(info()) :: String.t()
  def section(%{h1: h1, h2: h2, base: base, tree: tree} = info) do
    """
    ## Mandat réduit : tu juges la résolution d'une intégration de la base

    La tête que tu juges, `#{h2}`, ne fait qu'intégrer la branche de base `#{info.base_branch}`
    dans une tête que **tout le jury de la carte a déjà approuvée**. Ce qui a été approuvé là
    n'est pas à rejuger : tu juges ce que l'intégration a changé au-delà de cette tête et de la
    base.

    - Tête approuvée (H1) : `#{h1}`
    - Décisions du jury sur H1 :
    #{decision_lines(info.decisions)}
    - Commit de la base intégré (B) : `#{base}`
    - Tête à juger (H2) : `#{h2}` — ton verdict porte sur elle, comme toujours.

    Le corps des avis sur H1 ne t'est pas transmis : tu n'as pas à le connaître pour juger la
    résolution, et la forge les a retirés quand H2 a été poussée (la protection de la branche
    retire toute approbation d'une tête dépassée).

    ### Ce que tu juges

    Ce que H2 change au-delà de la fusion mécanique de H1 et de B : la résolution des conflits,
    et tout ce qui ne vient ni de H1 ni de B — un commit ordinaire glissé avec la fusion, une
    ligne réécrite hors conflit, un apport de la base défait. Rien de cela n'échappe au diff
    ci-dessous. Refuse une résolution qui casse l'intention d'un des deux côtés, comme n'importe
    quel défaut.

    Dans ton workspace :

    ```
    git rev-parse HEAD
    R=$(git merge-tree --write-tree --no-messages #{h1} #{base} | head -n 1)
    git diff "$R" #{h2}
    ```

    `HEAD` doit être `#{h2}` et `R` doit valoir `#{tree}` (la fusion mécanique, conflits
    marqués : un conflit résolu apparaît comme ses marqueurs remplacés par la résolution).

    #{conflict_line(info.conflicts)}
    #{files_line(info.files)}

    Si `HEAD` n'est pas H2, si `R` n'est pas cet arbre, ou si l'une de ces commandes échoue, ce
    mandat réduit ne vaut pas : juge le livrable entier (`git diff lcars/base...HEAD`) et dis
    pourquoi dans ton verdict.

    """
  end

  @doc "The deliverable's description in a reduced mandate (the full one is `git diff lcars/base...HEAD`)."
  @spec outputs_line() :: String.t()
  def outputs_line do
    "git-native, MANDAT RÉDUIT — le code à juger est checkout dans TON workspace, mais tu ne " <>
      "rejuges pas tout le livrable : tu juges la résolution de l'intégration de la base, décrite " <>
      "avec ses commandes dans la section « Mandat réduit » plus bas. Juge cette résolution " <>
      "contre le critère ci-dessous."
  end

  defp decision_lines(decisions) do
    Enum.map_join(decisions, "\n", fn %{role: role, dismissed: dismissed} ->
      "  - `#{role}` : APPROVED" <>
        if(dismissed, do: " (avis retiré depuis par la forge)", else: "")
    end)
  end

  defp conflict_line([]),
    do: "La fusion mécanique de H1 et de B est propre : aucun conflit à résoudre."

  defp conflict_line(paths), do: "Fichiers en conflit dans la fusion mécanique : #{names(paths)}."

  defp files_line([]),
    do:
      "Le runtime mesure un diff VIDE : H2 est exactement la fusion mécanique de H1 et de B, " <>
        "sans rien d'autre."

  defp files_line(paths), do: "Fichiers que ce diff touche, selon le runtime : #{names(paths)}."

  defp names(paths) do
    {shown, rest} = Enum.split(paths, @max_files)
    listed = Enum.map_join(shown, ", ", &"`#{&1}`")

    case length(rest) do
      0 -> listed
      n -> listed <> " et #{n} autre(s)"
    end
  end
end
