defmodule Fleet.Pilot.ConflictProbe do
  @moduledoc """
  Tier-0 diagnosis using refs read from the forge into an engine quarantine, raw blobs and
  temporary merge files. Blob/merge/parser failures become conservative residual reports; fetch
  and diff errors propagate. Temporary-file operations can raise. This is a same-path probe,
  not a complete prediction of Git's repository-level merge result.
  """

  require Logger

  # `git merge-file` rend le NOMBRE de conflits, borne a 127 par le contrat de git ; au-dela c'est
  # une erreur de l'outil. La constante nomme la frontiere entre « une reponse » et « une panne ».
  @merge_file_max_conflicts 127

  alias Fleet.Conflict
  alias Fleet.Conflict.Report
  alias Fleet.Credentials.Shell
  alias Fleet.PodRepo.Fetch
  alias Fleet.Project.GitOps

  @type totals :: %{
          trivial: non_neg_integer(),
          complex: non_neg_integer(),
          total: non_neg_integer(),
          writable: non_neg_integer(),
          all_trivial?: boolean(),
          all_writable?: boolean(),
          none_trivial?: boolean()
        }
  @type diagnosis :: %{files: %{String.t() => Report.t()}, totals: totals()}

  @doc "Sums a `path => Report` map into counts and three nonempty routing predicates."
  @spec aggregate(%{String.t() => Report.t()}) :: totals()
  def aggregate(reports) do
    {trivial, complex, total, writable} =
      Enum.reduce(reports, {0, 0, 0, 0}, fn {_p, r}, {tr, cx, to, wr} ->
        {tr + r.stats.trivial, cx + r.stats.complex, to + r.stats.total,
         wr + Map.get(r.stats, :writable, 0)}
      end)

    # Trivial does not imply writable: whitespace and reorder assumptions depend on format.
    %{
      trivial: trivial,
      complex: complex,
      total: total,
      writable: writable,
      all_trivial?: total > 0 and complex == 0,
      all_writable?: total > 0 and writable == total,
      none_trivial?: total > 0 and trivial == 0
    }
  end

  @doc "Pure diagnosis of already-materialized conflict content (`path => marked string`)."
  @spec diagnose(%{String.t() => String.t()}) :: diagnosis()
  def diagnose(contents) when is_map(contents) do
    reports = Map.new(contents, fn {path, content} -> {path, resolve(content)} end)
    %{files: reports, totals: aggregate(reports)}
  end

  @doc """
  Reads the PR's base branch and `feature_ref` from the forge repository of `repo` into an
  engine quarantine, then diagnoses their merge there: no face is touched (the workshop face is
  a pod's repository, the code face the human's working tree). Requires `:base_branch` (a branch
  name). Options: `:auth` (default true), `:base_url` (as for `Fleet.Project.Onboard.repo_url/2`),
  `:scratch_root`.
  """
  @spec probe(String.t(), String.t(), keyword()) :: {:ok, diagnosis()} | {:error, term()}
  def probe(repo, feature_ref, opts) do
    base_branch = Keyword.fetch!(opts, :base_branch)

    with {:ok, url} <- Fleet.Project.Onboard.repo_url(repo, Keyword.take(opts, [:base_url])) do
      opts
      |> Fetch.scratch_root()
      |> Fetch.with_quarantine(&probe_in(&1, url, base_branch, feature_ref, opts))
    end
  end

  defp probe_in(q, url, base_branch, feature_ref, opts) do
    base_ref = "refs/forge/" <> base_branch
    feature = "refs/forge/" <> feature_ref

    with :ok <- forge_branches(q, url, [base_branch, feature_ref], opts),
         {:ok, base} <- GitOps.read(["-C", q, "merge-base", base_ref, feature]) do
      diagnose_refs(q, base, base_ref, feature)
    end
  end

  @doc false
  # The branches the probe and the apply read, each into the quarantine as `refs/forge/<branch>`,
  # under a bounded read each: a hung forge falls through to the producer's rework, it does not
  # hold the review for the forge's default budget. Objects are checked on reception (fsck): a
  # branch whose history carries a malformed object leaves tier 0 unavailable for it.
  @forge_read_ms 120_000

  @spec forge_branches(Path.t(), String.t(), [String.t()], keyword()) :: :ok | {:error, term()}
  def forge_branches(q, url, branches, opts) do
    Enum.reduce_while(branches, :ok, fn branch, :ok ->
      case Fetch.fetch_forge(q, url,
             branch: branch,
             auth: Keyword.get(opts, :auth, true),
             timeout_ms: @forge_read_ms
           ) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:forge, branch, reason}}}
      end
    end)
  end

  @doc """
  Diagnoses the merge of `ours_ref` and `theirs_ref` over `base_ref` in the repo at `dir`, without
  any fetch (the refs must already be present). This is the git-backed core, isolated so it can be
  tested against a plain local repo.
  """
  @spec diagnose_refs(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, diagnosis()} | {:error, term()}
  def diagnose_refs(dir, base_ref, ours_ref, theirs_ref) do
    with {:ok, candidates} <- candidate_files(dir, base_ref, ours_ref, theirs_ref) do
      reports =
        Map.new(candidates, fn path ->
          {path, report_for_file(dir, base_ref, ours_ref, theirs_ref, path)}
        end)

      {:ok, %{files: reports, totals: aggregate(reports)}}
    end
  end

  # Only paths changed on both sides are examined; rename/directory conflicts can escape.
  defp candidate_files(dir, base, ours, theirs) do
    with {:ok, fo} <- GitOps.read(["-C", dir, "diff", "--name-only", base, ours]),
         {:ok, ft} <- GitOps.read(["-C", dir, "diff", "--name-only", base, theirs]) do
      ours_set = fo |> String.split("\n", trim: true) |> MapSet.new()
      both = ft |> String.split("\n", trim: true) |> Enum.filter(&MapSet.member?(ours_set, &1))
      {:ok, both}
    end
  end

  defp report_for_file(dir, base, ours, theirs, path) do
    case {show(dir, base, path), show(dir, ours, path), show(dir, theirs, path)} do
      {{:ok, b}, {:ok, o}, {:ok, t}} ->
        case merge_file(b, o, t) do
          {:ok, content} -> resolve(content)
          :error -> residual_report()
        end

      # Any failed blob read becomes residual; missing content is only one possible cause.
      _ ->
        residual_report()
    end
  end

  # Untrimmed blob read (preserve trailing newline) -- `GitOps.read` would trim it.
  defp show(dir, ref, path) do
    case Shell.git(Shell.git_safe_config_args() ++ ["-C", dir, "show", "#{ref}:#{path}"], env: []) do
      {:ok, {out, 0}} -> {:ok, out}
      _ -> :missing
    end
  end

  # Accept 0 (clean) and 1..127 (conflict counts). Shell combines stderr with stdout:
  # treating tool errors as content would classify their unmarked text as a clean file.
  defp merge_file(base, ours, theirs) do
    tmp = Path.join(System.tmp_dir!(), "lcars-cprobe-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    try do
      pb = Path.join(tmp, "base")
      po = Path.join(tmp, "ours")
      pt = Path.join(tmp, "theirs")
      File.write!(pb, base)
      File.write!(po, ours)
      File.write!(pt, theirs)

      case Shell.git(["merge-file", "-p", "--diff3", po, pb, pt], env: []) do
        {:ok, {out, code}} when code >= 0 and code <= @merge_file_max_conflicts ->
          {:ok, out}

        other ->
          Logger.warning(
            "ConflictProbe: `git merge-file` FAILED (#{inspect(other)}) — traite en residuel " <>
              "conservateur, jamais comme un fichier propre (sa sortie est stdout+stderr fusionnes, " <>
              "donc la lire comme du contenu fusionne comptait une panne d'outil pour un merge sans " <>
              "conflit)"
          )

          :error
      end
    after
      File.rm_rf(tmp)
    end
  end

  defp resolve(content) do
    case Conflict.resolve(content) do
      {:ok, report} ->
        report

      {:error, reason} ->
        Logger.warning(
          "ConflictProbe: marqueurs de conflit NON REFERMES (#{inspect(reason)}) — traite en " <>
            "residuel conservateur, jamais comme un fichier propre (sans quoi ce cas rendrait un " <>
            "rapport identique a celui d'un fichier sans conflit)"
        )

        residual_report()
    end
  end

  # Synthetic residual for unreadable blobs, merge-file failure or unclosed markers;
  # totals record one non-writable conflict, without inventing a hunk or a cause.
  defp residual_report,
    do: %Report{merged: nil, hunks: [], stats: %{trivial: 0, complex: 1, total: 1}}
end
