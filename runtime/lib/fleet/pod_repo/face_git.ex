defmodule Fleet.PodRepo.FaceGit do
  @moduledoc """
  The engine's Git in a face a pod writes (the architect's workshop face), run in a sandbox that
  sees only that face: `bin/face_git.sh`. The face's `.git` is the pod's; Git run there on the host
  would execute what it designates (filters, textconv, fsmonitor, a transport its configuration
  names) and write through the links it holds (`COMMIT_EDITMSG`, `MERGE_MSG`, `FETCH_HEAD`, the ref
  logs). In the sandbox, with no network, no token and an empty environment, all of that stays in
  the face.

  `run/3` and `read/3` take Git's arguments without `-C` (the directory is the script's word) and
  return what `Fleet.Project.GitOps` returns: `:ok` or `{:ok, trimmed_output}` (Git's stdout only:
  a warning never mixes into a list of paths), else `{:git_failed, first_args, code, output_head}`
  (stdout, then Git's stderr prefixed with `sandbox| `), `{:git_timeout, first_args, ms}`,
  `{:git_exit, first_args, reason}`. `paths/3` reads a `-z` list untrimmed. The sandbox's own
  refusals are named: `{:face_refused, tail}` (the face is not a canonical directory) and
  `{:face_git_unavailable, detail}` (the engine's side: the script, bwrap, the copy, a sandbox that
  did not start). What comes out is the face's word: the engine never judges a publication on it
  (it reads the face again through `Fleet.PodRepo.Delivery`).

  Every command carries the system identity (the ref logs name it; a caller's own `-c user.*`
  comes after and wins) and no automatic housekeeping (a `gc` detached by Git would die with the
  sandbox, half done). The environment is empty: the human's global Git configuration does not
  apply, its `core.excludesFile` included; the face's own ignore rules do, as for the architect's
  Git in its pod.

  `fetch_forge/4` brings one branch of the forge into the face as `refs/remotes/origin/<branch>`
  and `FETCH_HEAD`: the forge is read into the engine's lasting copy for that face
  (`Fleet.PodRepo.Fetch.with_lasting_copy/3`), which the sandbox then fetches from, read-only. The
  copy outlives the follow: it already holds the face's history and the forge's branch as the
  previous follow read them, so a follow costs what is new to it (the face's commits since then,
  read through the sandboxed upload-pack; the forge's, read from the forge), not the face's
  history. A follow that cannot start from it — no copy yet, a copy unusable, a face that no
  longer holds what the engine read from it — copies the face's history whole, and says so in
  the log.
  """

  require Logger

  alias Fleet.Credentials.{ForgeIdentity, Shell}
  alias Fleet.PodRepo.Fetch

  @default_timeout_ms 30_000
  # The forge sends only what the engine's copy lacks (the copy holds the face's history and the
  # forge's branch as the last follow read them); a first alignment of a large branch still has
  # room.
  @forge_timeout_ms 120_000
  # The face's history read whole into a copy that knows nothing of it yet (a first follow): the
  # budget of any copy of `Fleet.PodRepo.Fetch`. A follow that starts from its copy reads only the
  # face's new commits, within the default 30 s.
  @first_read_timeout_ms 600_000
  # The face's HEAD as the engine last read it, in its copy.
  @face_ref "refs/pod/head"
  # In the copy: its full copy was said in the log (once per copy).
  @full_copy_mark "lcars-full-copy-said"
  @sha ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/
  @refused_rc 64
  @unavailable_rc 69
  @no_housekeeping ["-c", "gc.auto=0", "-c", "maintenance.auto=false"]

  @doc """
  Runs `git <args>` in the face `face`, in the sandbox. Options: `:copy` (an engine quarantine the
  sandbox sees read-only), `:timeout_ms` (default #{@default_timeout_ms}), `:script_path` (default
  from configuration).
  """
  @spec run(Path.t(), [String.t()], keyword()) :: :ok | {:error, term()}
  def run(face, args, opts \\ []) do
    case exec(face, args, opts) do
      {:ok, _out} -> :ok
      {:error, _} = err -> err
    end
  end

  @doc "Like `run/3`, returning the trimmed output on success."
  @spec read(Path.t(), [String.t()], keyword()) :: {:ok, String.t()} | {:error, term()}
  def read(face, args, opts \\ []) do
    case exec(face, args, opts) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Lists the paths a `-z` command prints (`diff --name-only -z`, `ls-files -z`): the output split
  on NUL, never trimmed (a path may begin or end with a space).
  """
  @spec paths(Path.t(), [String.t()], keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def paths(face, args, opts \\ []) do
    case exec(face, args, opts) do
      {:ok, out} -> {:ok, String.split(out, <<0>>, trim: true)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Reads the branch `branch` of the forge repository `forge_url` into the engine's lasting copy for
  this face, then fetches it from there into the face: `refs/remotes/origin/<branch>` and
  `FETCH_HEAD`. `{:ok, sha}`, the branch's commit as the ENGINE read it in its copy (never what the
  face's `FETCH_HEAD` says afterwards), or `{:error, {:forge, reason}}` (the copy or the forge:
  `Fleet.PodRepo.Fetch`), or the refusals of `run/3`. Options: those of `run/3`, `:scratch_root`,
  `:forge_timeout_ms` (the forge's read, default #{div(@forge_timeout_ms, 1000)} s).

  The copy is the face's own (named by the face, the forge and the branch: no other face's
  objects are ever shown to this one's sandbox). Before it is used, the face is asked, in its
  sandbox, whether it still holds the commit the engine last read from it; a face that does not
  (rewritten, recreated) gets its copy emptied and read again whole: what the engine kept never
  stands for what the face no longer has. Whatever the copy holds, the face's own fetch from it
  negotiates with the face, which receives what IT lacks.
  """
  @spec fetch_forge(Path.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def fetch_forge(face, forge_url, branch, opts \\ []) do
    opts
    |> Fetch.scratch_root()
    |> Fetch.with_lasting_copy(
      copy_name(face, forge_url, branch),
      &forge_into(&1, &2, face, forge_url, branch, opts)
    )
    |> case do
      {:error, {:copy_unavailable, _} = reason} -> {:error, {:forge, reason}}
      other -> other
    end
  end

  defp copy_name(face, forge_url, branch),
    do: Base.encode16(:crypto.hash(:sha256, [face, 0, forge_url, 0, branch]), case: :lower)

  # The copy first takes what the face holds and it lacks, through the sandboxed upload-pack (no
  # Git in the face on the host): the forge then sends only what the copy lacks.
  defp forge_into(copy, opened, face, forge_url, branch, opts) do
    with {:ok, known} <- known_face(copy, opened, face, opts) do
      :ok = read_face(copy, face, known)

      refspec = "+refs/forge/#{branch}:refs/remotes/origin/#{branch}"
      in_face = Keyword.put(opts, :copy, copy)

      with :ok <- forge_fetch(copy, forge_url, branch, opts),
           {:ok, sha} <- forge_tip(copy, branch),
           :ok <- run(face, ["fetch", "--no-tags", copy, refspec], in_face) do
        {:ok, sha}
      end
    end
  end

  # `:known`: the copy holds the face's history as the last follow read it, and the face still
  # holds that commit. Otherwise why the face's history is read whole.
  defp known_face(_copy, {:made, cause}, _face, _opts), do: {:ok, {:unknown, cause}}

  defp known_face(copy, :kept, face, opts) do
    case copy_commit(copy, @face_ref) do
      nil -> {:ok, {:unknown, :never_read}}
      sha -> still_held(copy, face, sha, opts)
    end
  end

  # The face's word, read in its sandbox: it decides only what the engine copies, never what the
  # face receives (its own fetch negotiates that).
  defp still_held(copy, face, sha, opts) do
    case run(face, ["cat-file", "-e", sha <> "^{commit}"], Keyword.delete(opts, :copy)) do
      :ok ->
        {:ok, :known}

      {:error, {:git_failed, _, _, _}} ->
        case Fetch.renew_lasting_copy(copy) do
          :ok -> {:ok, {:unknown, {:face_lost, sha}}}
          {:error, reason} -> {:error, {:forge, reason}}
        end

      {:error, _} = err ->
        err
    end
  end

  # A face that cannot be read leaves the copy as it was: the forge sends what the copy lacks.
  defp read_face(copy, face, :known) do
    case Fetch.fetch(copy, face, "HEAD", timeout_ms: @default_timeout_ms) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "FaceGit: #{face} — its new commits could not be read into the engine's copy " <>
            "(#{inspect(reason)}); the forge sends what the copy lacks"
        )

        :ok
    end
  end

  defp read_face(copy, face, {:unknown, cause}) do
    outcome = Fetch.fetch(copy, face, "HEAD", timeout_ms: @first_read_timeout_ms)
    say_full_copy(copy, face, cause, outcome)
  end

  # Said once per copy: a face that cannot be read is not said again at every follow.
  defp say_full_copy(copy, face, cause, outcome) do
    mark = Path.join(copy, @full_copy_mark)

    if File.exists?(mark), do: :ok, else: say_full_copy_once(mark, face, cause, outcome)
  end

  defp say_full_copy_once(mark, face, cause, outcome) do
    Logger.warning(
      "FaceGit: #{face} — FULL COPY: the engine's copy does not start from this face's " <>
        "history (#{cause_text(cause)}); this follow reads it " <>
        "whole#{outcome_text(outcome)}. Said once for this copy"
    )

    # A mark that cannot be written only makes the next follow of this copy say it again.
    _ = File.touch(mark)
    :ok
  end

  defp cause_text(:absent), do: "first follow of this face"
  defp cause_text(:never_read), do: "the face was never read into it"

  defp cause_text({:unusable, detail}),
    do: "its copy was unusable (#{inspect(detail)}) and was made again"

  defp cause_text({:face_lost, sha}),
    do: "the face no longer holds #{sha}, read from it before: its history was replaced"

  defp outcome_text({:ok, _}), do: ""

  defp outcome_text({:error, reason}),
    do: ", and the face could not be read (#{inspect(reason)}): the forge sends the whole branch"

  defp forge_fetch(copy, forge_url, branch, opts) do
    case Fetch.fetch_forge(copy, forge_url,
           branch: branch,
           timeout_ms: Keyword.get(opts, :forge_timeout_ms, @forge_timeout_ms)
         ) do
      :ok -> :ok
      {:error, reason} -> {:error, {:forge, reason}}
    end
  end

  defp forge_tip(copy, branch) do
    case read_copy(copy, "refs/forge/#{branch}") do
      {:ok, {out, 0}} ->
        sha = String.trim(out)
        if sha =~ @sha, do: {:ok, sha}, else: {:error, {:forge, {:not_a_commit, branch}}}

      other ->
        {:error, {:forge, {:branch_unreadable, branch, other}}}
    end
  end

  defp copy_commit(copy, ref) do
    with {:ok, {out, 0}} <- read_copy(copy, ref),
         sha = String.trim(out),
         true <- sha =~ @sha do
      sha
    else
      _ -> nil
    end
  end

  defp read_copy(copy, ref) do
    Shell.run(
      "git",
      Shell.git_safe_config_args() ++
        ["-C", copy, "rev-parse", "--verify", "-q", ref <> "^{commit}"],
      env: Fetch.engine_env()
    )
  end

  defp exec(face, args, opts) do
    script = Keyword.get_lazy(opts, :script_path, &script_path/0)
    copy = Keyword.get(opts, :copy) || "-"
    head = Enum.take(args, 3)

    # Named before anything runs, rather than read from an exit code.
    if executable?(script) do
      %{name: name, email: email} = ForgeIdentity.system_identity()
      identity = ["-c", "user.name=#{name}", "-c", "user.email=#{email}"]

      script
      |> Shell.run(
        [face, copy | Shell.git_safe_config_args() ++ @no_housekeeping ++ identity ++ args],
        env: [{"TMPDIR", script_tmp(opts)}],
        timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms)
      )
      |> result(head)
    else
      {:error, {:face_git_unavailable, {:script_unavailable, script}}}
    end
  end

  # The script's two small files (its sandbox's start mark, bwrap's stderr) go to a directory of
  # the engine: a script killed at its deadline cannot remove them, the next call sweeps them.
  @stale_s 600

  defp script_tmp(opts) do
    dir = Path.join(Fetch.scratch_root(opts), "face-git")
    _ = File.mkdir_p(dir)
    _ = File.chmod(dir, 0o700)
    cutoff = System.os_time(:second) - @stale_s

    _ =
      case File.ls(dir) do
        {:ok, names} ->
          for name <- names,
              path = Path.join(dir, name),
              match?({:ok, %File.Stat{mtime: m}} when m < cutoff, File.lstat(path, time: :posix)),
              do: File.rm(path)

        {:error, _} ->
          :ok
      end

    dir
  end

  defp result({:ok, {out, 0}}, _head), do: {:ok, out}

  # The script's refusals come before the sandbox, on a line of their own. The pod can make Git
  # print anything, never exit with these codes (no hook runs, a driver's failure is Git's 1): the
  # code, not the text, is what tells a refusal from Git.
  defp result({:ok, {"face_git.sh: unavailable: " <> _ = out, @unavailable_rc}}, _head),
    do: {:error, {:face_git_unavailable, tail(out)}}

  defp result({:ok, {"face_git.sh: " <> _ = out, @refused_rc}}, _head),
    do: {:error, {:face_refused, tail(out)}}

  defp result({:ok, {out, code}}, head),
    do: {:error, {:git_failed, head, code, String.slice(out, 0, 500)}}

  defp result({:error, {:timeout, ms}}, head), do: {:error, {:git_timeout, head, ms}}
  defp result({:error, {:exit, reason}}, head), do: {:error, {:git_exit, head, reason}}
  defp result({:error, reason}, head), do: {:error, {:git_exit, head, reason}}

  defp executable?(path) do
    match?(
      {:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0,
      File.stat(path)
    )
  end

  defp tail(out) do
    length = String.length(out)
    if length > 500, do: String.slice(out, length - 500, 500), else: out
  end

  defp script_path do
    Application.get_env(:lcars_fleet, :pod_repo_face_git_path, "/usr/local/bin/face_git.sh")
  end
end
