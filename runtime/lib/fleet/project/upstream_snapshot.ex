defmodule Fleet.Project.UpstreamSnapshot do
  @moduledoc """
  A READ copy of one ref (a branch or a tag) of a project's upstream, laid in its workshop face
  under `ref/<ref>/`: what an architect, or the fleet operator, reads to study another branch of
  where the project comes from, without that branch entering the fleet. No history, nothing pushed
  to the forge — Gitea runs `.github/workflows` as well as `.gitea/workflows`, so an upstream
  branch pushed there would run its own jobs on this machine's runner — no CI, no ticket.

  The upstream is the project's (`upstream` in its declaration, `Fleet.Project.Declaration`),
  fetched anonymously at depth 1. The copy is data, never doctrine and never a way out:
  instruction material (`Fleet.HarnessMaterial`: `.claude/`, `CLAUDE.md`, `CLAUDE.local.md`) is
  renamed `<name>.upstream-quarantine` — an agent reading a file beside a `CLAUDE.md` would load
  it — and every symbolic link is removed. A `.gitignore` keeps the copy out of the workshop
  face's own history, and `LCARS-SNAPSHOT.md` says where it comes from. Taking the same ref again
  replaces the copy; nothing else in the face is touched. A copy over 500 MB is refused.
  """

  alias Fleet.Credentials.Shell
  alias Fleet.Project.Declaration
  alias Fleet.Project.ReadCopy

  require Logger

  @max_bytes ReadCopy.max_bytes()
  @fetch_timeout_ms 300_000
  @quarantine_suffix ".upstream-quarantine"
  @note "LCARS-SNAPSHOT.md"

  @type result :: %{
          repo: String.t(),
          ref: String.t(),
          commit: String.t(),
          path: String.t(),
          files: non_neg_integer(),
          quarantined: [String.t()],
          links_removed: [String.t()],
          replaced: boolean()
        }

  @doc """
  Takes the snapshot of `ref` of the upstream of `full_name`. Options: `:code_root`,
  `:workshop_root` (defaults: `Fleet.Layout`). Refusals: `:no_upstream`, `{:invalid_ref, ref}`,
  `{:not_on_machine, full_name}`, `{:workshop_absent, path}`, `{:ref_not_found, ref, output}`,
  `{:snapshot_too_large, bytes}`.
  """
  @spec take(String.t(), String.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def take(full_name, ref, opts \\ []) when is_binary(full_name) and is_binary(ref) do
    name = Fleet.Layout.project_name(full_name)
    code = Path.join(Keyword.get(opts, :code_root, Fleet.Layout.code_root()), name)
    workshop = Path.join(Keyword.get(opts, :workshop_root, Fleet.Layout.workshop_root()), name)

    with :ok <- valid_ref(ref),
         :ok <- on_machine(full_name, code),
         {:ok, upstream} <- upstream_of(code),
         :ok <- workshop_present(workshop) do
      refs_dir = Path.join(workshop, "ref")
      File.mkdir_p!(refs_dir)
      staging = Path.join(refs_dir, ".staging-#{System.unique_integer([:positive])}")

      scratch =
        Path.join(System.tmp_dir!(), "lcars-snapshot-#{System.unique_integer([:positive])}")

      try do
        with {:ok, commit} <- fetch(upstream, ref, scratch),
             :ok <- extract(scratch, staging),
             {:ok, links, quarantined} <- ReadCopy.disarm(staging, @quarantine_suffix),
             {:ok, files, bytes} <- ReadCopy.measure(staging),
             :ok <- ReadCopy.within_bound(bytes, @max_bytes) do
          dest = Path.join(refs_dir, ref)
          :ok = write_marks(staging, upstream, ref, commit, quarantined, links)
          replaced = ReadCopy.land(staging, dest)

          Logger.info(
            "Project.UpstreamSnapshot: #{full_name} #{ref} @ #{String.slice(commit, 0, 12)} -> " <>
              "#{dest} (#{files} files, #{length(quarantined)} quarantined)"
          )

          {:ok,
           %{
             repo: full_name,
             ref: ref,
             commit: commit,
             path: dest,
             files: files,
             quarantined: quarantined,
             links_removed: links,
             replaced: replaced
           }}
        end
      after
        _ = File.rm_rf(scratch)
        _ = File.rm_rf(staging)
      end
    end
  end

  # A ref name as a path under ref/: segments of a branch or tag, never `..`, never a leading `-`.
  defp valid_ref(ref) do
    segments = String.split(ref, "/")

    if Regex.match?(~r{\A[A-Za-z0-9][A-Za-z0-9._/-]*\z}, ref) and
         not String.ends_with?(ref, [".lock", "/", "."]) and
         Enum.all?(segments, &plain_segment?/1),
       do: :ok,
       else: {:error, {:invalid_ref, ref}}
  end

  # A guard, never `in` an expression: cover under OTP 27 crashes on the latter (mix.exs).
  defp plain_segment?(segment) when segment in ["", ".", ".."], do: false
  defp plain_segment?(segment), do: not String.starts_with?(segment, ".")

  defp on_machine(full_name, code) do
    if File.dir?(code), do: :ok, else: {:error, {:not_on_machine, full_name}}
  end

  defp upstream_of(code) do
    with {:ok, raw} <- File.read(Path.join(code, Fleet.Layout.project_declaration_file())),
         {:ok, %{"upstream" => url}} when is_binary(url) <- Jason.decode(raw),
         {:ok, url} <- Declaration.upstream_url(url) do
      {:ok, url}
    else
      _ -> {:error, :no_upstream}
    end
  end

  defp workshop_present(workshop) do
    if File.dir?(workshop), do: :ok, else: {:error, {:workshop_absent, workshop}}
  end

  defp fetch(upstream, ref, scratch) do
    with {:ok, {_, 0}} <- git(["init", "-q", "--bare", scratch]),
         {:ok, {_, 0}} <-
           git(["-C", scratch, "fetch", "-q", "--depth", "1", "--no-tags", upstream, ref],
             timeout_ms: @fetch_timeout_ms
           ),
         {:ok, {sha, 0}} <- git(["-C", scratch, "rev-parse", "FETCH_HEAD"]) do
      {:ok, String.trim(sha)}
    else
      {:ok, {out, _code}} -> {:error, {:ref_not_found, ref, String.slice(out, 0, 300)}}
      {:error, reason} -> {:error, {:fetch_failed, reason}}
    end
  end

  defp git(args, opts \\ []), do: Shell.git(Shell.git_safe_config_args() ++ args, opts)

  # The archive is measured BEFORE anything lands in the workshop face, and the staging directory
  # ignores itself from its creation: a `git add -A` in the face during the take stages nothing.
  defp extract(scratch, staging) do
    tar = scratch <> ".tar"
    :ok = ReadCopy.open_staging(staging)

    try do
      case git(["-C", scratch, "archive", "--format=tar", "-o", tar, "FETCH_HEAD"],
             timeout_ms: @fetch_timeout_ms
           ) do
        {:ok, {_, 0}} -> ReadCopy.unpack(tar, staging, @max_bytes, @fetch_timeout_ms)
        {:ok, {out, code}} -> {:error, {:extract_failed, code, String.slice(out, 0, 300)}}
        {:error, reason} -> {:error, {:extract_failed, reason}}
      end
    after
      _ = File.rm(tar)
    end
  end

  defp write_marks(staging, upstream, ref, commit, quarantined, links) do
    File.write!(Path.join(staging, ".gitignore"), "*\n")

    File.write!(Path.join(staging, @note), """
    # Copie de lecture de l'amont

    - Amont : #{upstream}
    - Ref : `#{ref}` — commit `#{commit}`
    - Prise le : #{Date.to_iso8601(Date.utc_today())}

    Ce dossier est une COPIE pour lire : sans historique, hors de la forge, hors de toute CI. On ne
    l'édite pas — une reprise le remplace. Ce qui doit changer dans le projet passe par un ticket.

    Mis en quarantaine (renommés `*#{@quarantine_suffix}`, matériel d'instruction d'un autre dépôt) :
    #{ReadCopy.listed(quarantined)}

    Liens symboliques retirés : #{ReadCopy.listed(links)}
    """)
  end
end
