defmodule Fleet.Pilot.ConflictApply do
  @moduledoc """
  Tier-0 conflict writer: reads the PR's base and feature branches from the forge into an engine
  quarantine, merges the base into a worktree of the feature there, resolves unmerged files, and
  pushes the result to the forge's feature branch, never forced, only after all resolutions and
  the commit succeed. No face is touched (the workshop face is a pod's repository, the code face
  the human's working tree). Review of the resulting head is the caller's responsibility.
  """
  alias Fleet.Conflict
  alias Fleet.PodRepo.Fetch
  alias Fleet.Project.GitOps

  # A mechanical resolution is an act of the system: its identity on both sides.
  defp author, do: Fleet.Credentials.ForgeIdentity.system_identity()

  @doc """
  Merges `:base_branch` (a branch name) into `feature_ref` and pushes it. Returns
  `{:ok, :auto_resolved}` or a returned Git/file/resolution/push error (a feature branch moved
  meanwhile is a refused push, never overwritten). Missing required options raise. Options:
  `:auth` (the forge read, default true), `:base_url` (as for
  `Fleet.Project.Onboard.repo_url/2`), `:scratch_root`.
  """
  @spec apply(String.t(), String.t(), keyword()) :: {:ok, :auto_resolved} | {:error, term()}
  def apply(repo, feature_ref, opts \\ []) do
    base_branch = Keyword.fetch!(opts, :base_branch)

    with {:ok, url} <- Fleet.Project.Onboard.repo_url(repo, Keyword.take(opts, [:base_url])) do
      opts
      |> Fetch.scratch_root()
      |> Fetch.with_quarantine(&apply_in(&1, url, feature_ref, base_branch, opts))
    end
  end

  # The worktree lives inside the quarantine: removing the quarantine removes it.
  defp apply_in(q, url, feature_ref, base_branch, opts) do
    wt = Path.join(q, "worktree")

    with :ok <-
           Fleet.Pilot.ConflictProbe.forge_branches(q, url, [base_branch, feature_ref], opts),
         :ok <-
           GitOps.run(["-C", q, "worktree", "add", "-q", "--detach", wt, forge(feature_ref)]),
         :ok <- merge_and_resolve(wt, base_branch, feature_ref),
         {:ok, sha} <- GitOps.read(["-C", wt, "rev-parse", "HEAD"]),
         {:ok, true} <-
           Fleet.Workflow.Git.push(q, url, "#{sha}:refs/heads/#{feature_ref}") do
      {:ok, :auto_resolved}
    end
  end

  defp forge(branch), do: "refs/forge/" <> branch

  # diff3 supplies the base needed by one_side_change, delete_no_change and
  # non_overlapping. Without it the write path cannot reproduce those probe classifications.
  # The message names the branches: Git's own would name the quarantine's ref.
  defp merge_and_resolve(wt, base_branch, feature_ref) do
    message = "Merge branch '#{base_branch}' into #{feature_ref}"

    case GitOps.run(
           ["-C", wt, "-c", "merge.conflictStyle=diff3", "merge", "--no-edit", "-m", message] ++
             [forge(base_branch)],
           author: author(),
           committer: :author
         ) do
      :ok ->
        :ok

      {:error, {:git_failed, _, _code, _}} ->
        resolve_unmerged(wt, unmerged_files(wt))

      {:error, _} = err ->
        err
    end
  end

  # A failed merge without unmerged files is not a conflict this engine can resolve.
  defp resolve_unmerged(wt, {:ok, []}) do
    _ = GitOps.run(["-C", wt, "merge", "--abort"])
    {:error, :merge_failed}
  end

  defp resolve_unmerged(wt, {:ok, files}) do
    case resolve_all(wt, files) do
      :ok -> GitOps.run(["-C", wt, "commit", "--no-edit"], author: author(), committer: :author)
      {:error, _} = err -> abort(wt, err)
    end
  end

  defp resolve_unmerged(wt, {:error, _} = err), do: abort(wt, err)

  defp unmerged_files(wt) do
    case GitOps.read(["-C", wt, "diff", "--name-only", "--diff-filter=U"]) do
      {:ok, out} -> {:ok, String.split(out, "\n", trim: true)}
      {:error, _} = err -> err
    end
  end

  # The checkout is the PR's content, which pods write: a conflicted path that is a link (or lies
  # under one) is never read nor written through — it is a conflict this engine does not resolve.
  defp resolve_all(wt, files) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      with {:ok, content} <- Fleet.NoFollow.read(wt, file),
           {:ok, %{merged: merged}} when is_binary(merged) <- Conflict.resolve(content),
           :ok <- Fleet.NoFollow.write(wt, file, merged),
           :ok <- GitOps.run(["-C", wt, "add", "--", file]) do
        {:cont, :ok}
      else
        {:ok, %{merged: nil}} -> {:halt, {:error, {:residual, file}}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp abort(wt, err) do
    _ = GitOps.run(["-C", wt, "merge", "--abort"])
    err
  end
end
