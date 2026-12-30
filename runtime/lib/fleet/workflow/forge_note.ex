defmodule Fleet.Workflow.ForgeNote do
  @moduledoc """
  Appends a block of text to one file of a forge branch, as a commit of the system made in an
  engine quarantine and pushed alone: the workshop scratchpad's notes.

  The commit is built on the forge's own tip, never on a pod's branch: what it pushes is the
  forge's history plus this one commit, nothing a pod committed elsewhere. It is built with Git's
  plumbing (`cat-file`, `hash-object`, a private index, `write-tree`, `commit-tree`): no file is
  checked out, so no link in the forge's tree is ever followed. The file must be absent or a
  regular file on the forge (a link or a submodule there is refused, `{:not_a_regular_file, path}`);
  its mode is kept. The block is scanned for the deliverable gate's secret patterns first
  (`{:secret_detected, kind, "note"}`): the text comes from a pod.

  Only what the gesture reads is copied from the forge: the branch's tip commit and its trees, then
  the one blob of the file (`Fleet.PodRepo.Fetch.fetch_forge/3` with `tip_only:`,
  `Fleet.PodRepo.Fetch.fetch_forge_object/4`). The other files of the branch never travel, so the
  note costs the same on a branch that carries hundreds of megabytes of data; their entries are
  kept in the new tree as the forge's tip names them, objects the forge already holds. Both
  copies share a short budget (#{div(30_000, 1000)} s): a hanging forge is a refusal, not a pod
  waiting. The push is never forced; when the forge's branch moved between the read and the push
  (another publication), the gesture runs once more on a fresh copy, and a second refusal is
  returned.
  """

  alias Fleet.Credentials.{ForgeIdentity, Shell}
  alias Fleet.PodRepo.Fetch
  alias Fleet.Workflow.{DeliverableGate, Git}

  @attempts 2
  @fetch_timeout_ms 30_000
  # Under the command output buffer (`Fleet.Credentials.Shell`, 8 MiB): the blob is read whole.
  @max_file_bytes 4 * 1024 * 1024
  @sha ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/

  @doc """
  Appends `block` to `file` on the branch `branch` of the forge repository `forge_url`, as a commit
  of the system with `message`. `{:ok, %{commit: sha, content: file_content_after}}`, or
  `{:error, reason}`: `{:secret_detected, kind, "note"}`, `{:invalid_path, file}`, the refusals of
  `Fleet.PodRepo.Fetch` (`{:quarantine_unavailable, _}`, the forge's fetch), `{:branch_missing,
  branch}`, `{:not_a_regular_file, file}`, `{:file_too_large, file, size}` (past
  #{div(4 * 1024 * 1024, 1024 * 1024)} MiB), `{:note_failed, step, detail}`, and those of
  `Fleet.Workflow.Git.push/3`. Options: `:scratch_root` (as for `Fleet.PodRepo.Fetch.scratch_root/1`).
  """
  @spec append(String.t(), String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{commit: String.t(), content: binary()}} | {:error, term()}
  def append(forge_url, branch, file, block, message, opts \\ []) do
    with :ok <- DeliverableGate.scan_text(block, "note"),
         :ok <- plain_path(file) do
      attempt(forge_url, branch, file, block, message, opts, @attempts)
    end
  end

  # A path relative to the tree's root, no component that climbs or hides: the index takes it as is.
  defp plain_path(file) do
    parts = Path.split(file)

    if is_binary(file) and Path.type(file) == :relative and parts != [] and
         Enum.all?(parts, &plain_component?/1),
       do: :ok,
       else: {:error, {:invalid_path, file}}
  end

  defp plain_component?("."), do: false
  defp plain_component?(".."), do: false
  defp plain_component?(".git"), do: false
  defp plain_component?("-" <> _), do: false
  defp plain_component?(_component), do: true

  defp attempt(forge_url, branch, file, block, message, opts, left) do
    opts
    |> Fetch.scratch_root()
    |> Fetch.with_quarantine(&note_in(&1, forge_url, branch, file, block, message))
    |> case do
      {:error, {:git_push_non_fast_forward, _, _}} when left > 1 ->
        attempt(forge_url, branch, file, block, message, opts, left - 1)

      other ->
        other
    end
  end

  defp note_in(q, forge_url, branch, file, block, message) do
    deadline = System.monotonic_time(:millisecond) + @fetch_timeout_ms

    with :ok <- fetch_branch(q, forge_url, branch),
         {:ok, tip} <- tip(q, branch),
         {:ok, mode, content} <- current(q, forge_url, deadline, tip, file),
         new_content = content <> block,
         {:ok, blob} <- write_blob(q, new_content),
         {:ok, tree} <- tree_with(q, tip, file, mode, blob),
         {:ok, commit} <- commit(q, tree, tip, message),
         {:ok, true} <- Git.push(q, forge_url, "#{commit}:refs/heads/#{branch}") do
      {:ok, %{commit: commit, content: new_content}}
    end
  end

  # Git names a branch the forge lacks this way (the engine's git speaks the C locale).
  defp fetch_branch(q, forge_url, branch) do
    case Fetch.fetch_forge(q, forge_url,
           branch: branch,
           tip_only: true,
           timeout_ms: @fetch_timeout_ms
         ) do
      {:error, {:forge_fetch_failed, _rc, out}} = err ->
        if out =~ "couldn't find remote ref", do: {:error, {:branch_missing, branch}}, else: err

      other ->
        other
    end
  end

  defp tip(q, branch) do
    case git(q, ["rev-parse", "--verify", "-q", "refs/forge/#{branch}"]) do
      {:ok, {out, 0}} -> sha(String.trim(out), "tip")
      {:ok, {_out, 1}} -> {:error, {:branch_missing, branch}}
      other -> failed("tip", other)
    end
  end

  # `<mode> <type> <object>\t<path>`: absent is an empty regular file; only a regular file is
  # appended to, and only its blob is fetched. The tip's blobs are not in the copy, so the entry
  # carries no size (`ls-tree -l` would read the missing blob): the fetched blob gives it.
  defp current(q, forge_url, deadline, tip, file) do
    case git(q, ["ls-tree", "-z", tip, "--", file]) do
      {:ok, {"", 0}} ->
        {:ok, "100644", ""}

      {:ok, {entry, 0}} ->
        case Regex.run(~r/\A(100644|100755) blob ([0-9a-f]+)\t/, entry) do
          [_, mode, oid] -> fetched_blob(q, forge_url, deadline, file, oid, mode)
          nil -> {:error, {:not_a_regular_file, file}}
        end

      other ->
        failed("ls-tree", other)
    end
  end

  # The blob comes within what is left of the gesture's budget.
  defp fetched_blob(q, forge_url, deadline, file, oid, mode) do
    left = deadline - System.monotonic_time(:millisecond)

    if left > 0 do
      with :ok <- Fetch.fetch_forge_object(q, forge_url, oid, timeout_ms: left),
           {:ok, size} <- blob_size(q, oid) do
        sized_blob(q, file, oid, size, mode)
      end
    else
      {:error, {:timeout, @fetch_timeout_ms}}
    end
  end

  defp blob_size(q, oid) do
    case git(q, ["cat-file", "-s", oid]) do
      {:ok, {out, 0}} ->
        case Integer.parse(String.trim(out)) do
          {size, ""} -> {:ok, size}
          _ -> {:error, {:note_failed, "cat-file", :not_a_size}}
        end

      other ->
        failed("cat-file", other)
    end
  end

  # The file is read whole into the engine's memory: past a bound it takes no more notes until it is
  # triaged (`{:file_too_large, file, size}`), rather than an output overflow read as anything else.
  defp sized_blob(_q, file, _oid, size, _mode) when size > @max_file_bytes,
    do: {:error, {:file_too_large, file, size}}

  defp sized_blob(q, _file, oid, size, mode), do: blob(q, oid, size, mode)

  defp blob(q, oid, size, mode) do
    case git(q, ["cat-file", "blob", oid]) do
      {:ok, {content, 0}} when byte_size(content) == size -> {:ok, mode, content}
      {:ok, {_content, 0}} -> {:error, {:note_failed, "cat-file", :size_mismatch}}
      other -> failed("cat-file", other)
    end
  end

  # hash-object reads a file: the content goes to one of the quarantine's own, never through a
  # filter (`--no-filters`).
  defp write_blob(q, content) do
    path = Path.join(q, "note.blob")

    with :ok <- File.write(path, content),
         {:ok, {out, 0}} <- git(q, ["hash-object", "-w", "--no-filters", "--", path]) do
      sha(String.trim(out), "hash-object")
    else
      other -> failed("hash-object", other)
    end
  end

  # The tip's other blobs are not in the copy: the tree names them as the forge's tip does, and
  # `--missing-ok` lets it name objects the forge holds and this copy lacks.
  defp tree_with(q, tip, file, mode, blob) do
    env = [{"GIT_INDEX_FILE", Path.join(q, "note.index")}]

    with {:ok, {_, 0}} <- git(q, ["read-tree", tip], env),
         {:ok, {_, 0}} <-
           git(q, ["update-index", "--add", "--cacheinfo", "#{mode},#{blob},#{file}"], env),
         {:ok, {out, 0}} <- git(q, ["write-tree", "--missing-ok"], env) do
      sha(String.trim(out), "write-tree")
    else
      other -> failed("tree", other)
    end
  end

  defp commit(q, tree, parent, message) do
    %{name: name, email: email} = ForgeIdentity.system_identity()
    identity = ["-c", "user.name=#{name}", "-c", "user.email=#{email}"]

    case git(q, identity ++ ["commit-tree", tree, "-p", parent, "-m", message]) do
      {:ok, {out, 0}} -> sha(String.trim(out), "commit-tree")
      other -> failed("commit-tree", other)
    end
  end

  defp sha(value, step) do
    if value =~ @sha, do: {:ok, value}, else: {:error, {:note_failed, step, :not_a_sha}}
  end

  defp failed(step, {:ok, {out, rc}}),
    do: {:error, {:note_failed, step, {rc, String.slice(out, 0, 300)}}}

  defp failed(_step, {:error, _} = err), do: err

  defp git(q, args, env \\ []) do
    Shell.run("git", Shell.git_safe_config_args() ++ ["-C", q | args],
      env: Fetch.engine_env() ++ env
    )
  end
end
