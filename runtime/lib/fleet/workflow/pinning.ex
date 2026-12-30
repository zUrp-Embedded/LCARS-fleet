defmodule Fleet.Workflow.Pinning do
  @moduledoc """
  Pins a long body: the full text is committed in ops, and the surface carries the WHOLE body
  followed by a citation to that exact version. More than ten newline-separated segments
  triggers pinning; a trailing newline counts as an extra segment.

  The surface is never cut. It used to show the first eight lines and point to the rest in
  ops, which no pod mounts: an engineer reworking a verdict read « 39 lignes de plus dans le
  doc cité » and could not read them (beta, 2026-10-11). Its reader is often an agent with the
  forge alone; the ops copy is the citable, versioned reference, not the only full text.

  The citation is also READ back: `resolve/3` turns a posted verdict into the archived text at
  its commit — what the rework brief hands the engineer, the way the brief's pointer becomes
  `~/issues/brief.md`. The forge copy is the fallback, never the order.

  Missing destination or a returned commit error keeps the full body inline.
  Any successful commit result produces a pointer regardless of push state, so
  the link may not be remotely readable. This renderer neither posts to the forge
  nor guarantees eventual publication.
  """

  require Logger

  alias Fleet.Workflow.OpsObjectSync

  # Keep short bodies inline: the pointer itself adds reading overhead.
  @threshold_lines 10

  # Before 2026-10-12 the surface was eight lines under this disclaimer: a cut, never the verdict.
  @cut_disclaimer "Ce qui précède est un résumé, pas le verdict. Ce qui fait foi est le doc " <>
                    "ci-dessous, à ce commit exact — éditer ce résumé ne le change pas."

  @doc """
  Returns body unchanged, or the whole body followed by its version pointer.
  Pinning needs non-nil :work_dir and :ref; these values are not otherwise validated.
  :kind defaults to Doc, :label to emission. A binary :repo delegates the link to
  Fleet.Layout; otherwise the pointer uses <kind>: <ref> @ <sha>. `force: true` pins a short
  body too, for a text whose citable version matters more than its length.

  :author_role names the role whose text this is, passed on to the commit (its author,
  `Fleet.Workflow.OpsObject`); without it the system authors the archive.

  :commit_fun can replace OpsObjectSync.commit_object/4 and receives label:, push: :ops
  and, when given, author_role:. Returned {:error, reason} falls back inline; exceptions,
  unexpected callback results and invalid option types are not rescued.
  """
  @spec render(String.t(), keyword()) :: String.t()
  def render(body, opts \\ []) when is_binary(body) do
    work_dir = Keyword.get(opts, :work_dir)
    ref = Keyword.get(opts, :ref)

    cond do
      not (pinnable?(body) or Keyword.get(opts, :force, false)) -> body
      is_nil(work_dir) or is_nil(ref) -> body
      true -> pin(body, work_dir, ref, opts)
    end
  end

  @doc "Is this body long enough to be worth pinning? Public so a caller can skip the work entirely."
  @spec pinnable?(String.t()) :: boolean()
  def pinnable?(body) when is_binary(body), do: line_count(body) > @threshold_lines

  defp pin(body, work_dir, ref, opts) do
    label = Keyword.get(opts, :label, "emission")
    repo = Keyword.get(opts, :repo)
    commit = Keyword.get(opts, :commit_fun, &OpsObjectSync.commit_object/4)

    commit_opts = [label: label, push: :ops] ++ Keyword.take(opts, [:author_role])

    case commit.(work_dir, ref, body, commit_opts) do
      # Keep the citation for every successful local result, even unobserved/failed push.
      {:ok, sha, _push_state} ->
        pointer_body(body, ref, sha, Keyword.get(opts, :kind, "Doc"), repo)

      {:error, reason} ->
        # Preserve the complete body when the engine returns an error.
        Logger.warning(
          "Emission: #{ref} NOT committed (#{inspect(reason)}) — full body posted inline instead " <>
            "of a pointer that would name nothing"
        )

        body
    end
  end

  defp pointer_body(body, ref, sha, kind, repo) do
    """
    #{String.trim_trailing(body)}

    #{disclaimer(kind)}

    #{pointer_line(kind, ref, sha, repo)}
    """
    |> String.trim_trailing()
    |> Kernel.<>("\n")
  end

  # Missing/non-binary repo retains the legacy pointer notation.
  defp pointer_line(kind, ref, sha, repo) when is_binary(repo),
    do: Fleet.Layout.pointer_line(kind, ref, sha, repo)

  defp pointer_line(kind, ref, sha, _repo), do: "#{kind}: #{ref} @ #{sha}"

  # Name the artifact kind so the disclaimer applies to briefs and verdicts alike.
  defp disclaimer(kind) do
    "Ce #{String.downcase(kind)} est archivé à ce commit exact : ce qui fait foi est la version " <>
      "citée ci-dessous — éditer ce commentaire ne la change pas."
  end

  @read_bound 200_000

  @doc """
  An archived text as a pod is handed it: whole up to #{@read_bound} bytes, then cut on a character
  boundary with a line that says so. A reader is often an agent; one archive is not a fan-out.
  """
  @spec read_bound(String.t()) :: String.t()
  def read_bound(text) when byte_size(text) <= @read_bound, do: text

  def read_bound(text) do
    cut = text |> binary_part(0, @read_bound) |> String.replace_invalid("")
    cut <> "\n\n_(archive tronquée à #{@read_bound} octets)_"
  end

  @doc "What a reader may be told of an archive that did not answer — no path, no git text."
  @spec read_failure(term()) :: String.t()
  def read_failure({:work_dir_missing, _}), do: "ops_face_absent"
  def read_failure(_reason), do: "archived_version_unreadable"

  @doc """
  Reads back the verdict a posted body cites: `{:ok, %{text, ref, sha, surface}}` with the text
  from the project's ops face at that exact commit, `:none` when the body is not a verdict this
  module pinned, or `{:error, reason}` — an ops face absent or a commit it does not hold.

  Only the citation this module writes is read: the LAST line, preceded by the disclaimer, a link
  to this repo's `verdicts/` tree — a review body is forge text, and a pointer the judge quoted in
  its prose, or a human wrote, is an address, not a permission. `surface` says what the forge
  copy is beside the archive: `:same`, `:cut` (a body pinned before the surface carried the whole
  text — its eight lines are not the verdict) or `{:edited, prose}` (it differs: someone wrote on
  the forge after the judge, and that text is the reader's to see too). `:ops_root` defaults to
  `Fleet.Layout.ops_root/0`.
  """
  @spec resolve(String.t() | nil, String.t(), keyword()) ::
          {:ok, %{text: String.t(), ref: String.t(), sha: String.t(), surface: surface()}}
          | :none
          | {:error, term()}
  def resolve(body, repo, opts \\ [])

  def resolve(body, repo, opts) when is_binary(body) and is_binary(repo) do
    # A body saved again through the forge's web editor may come back with CRLF.
    body = String.replace(body, "\r\n", "\n")
    {head, pointer} = last_line(String.trim_trailing(body))

    with {:ok, {ref, sha}} <- own_pointer(pointer, repo),
         {:ok, prose} <- surface_of(head) do
      work_dir =
        Path.join(
          Keyword.get(opts, :ops_root, Fleet.Layout.ops_root()),
          Fleet.Layout.project_name(repo)
        )

      with :ok <- present(work_dir),
           {:ok, text} <- Fleet.Workflow.Git.show(work_dir, sha, ref) do
        {:ok, %{text: text, ref: ref, sha: sha, surface: compare(prose, text)}}
      end
    end
  end

  def resolve(_body, _repo, _opts), do: :none

  @doc """
  Reads back the gate trace a posted COMMENT of issue `number` cites (`gate-verdicts/` — the
  gatekeeper's decision, `StepRunConsumer`): `{:ok, %{text, ref, sha, shown?}}`, `:none`, or
  `{:error, reason}`. `shown?` is true when the comment already carries the whole archived text
  (posted since 2026-10-12): the reader then needs the version, not a second copy.

  A trace is not posted as rendered: the runtime wraps it (« **Architecte** … », « (Non
  récupérable …) », a redirect's rank line), so its citation is not the last line. What is read is
  the LAST citation, after the disclaimer this module writes (current or pre-2026-10-12 form), of
  THIS repo's trace of THIS issue (`gate-verdicts/issue-<number>-<role>.md`) — anyone can comment,
  and a comment must not borrow another ticket's verdict. A pointer without it is text.
  """
  @spec resolve_trace(String.t() | nil, String.t(), pos_integer(), keyword()) ::
          {:ok, %{text: String.t(), ref: String.t(), sha: String.t(), shown?: boolean()}}
          | :none
          | {:error, term()}
  def resolve_trace(body, repo, number, opts \\ [])

  def resolve_trace(body, repo, number, opts)
      when is_binary(body) and is_binary(repo) and is_integer(number) do
    body = String.replace(body, "\r\n", "\n")

    case Regex.scan(trace_citation(repo, number), body, capture: :all_but_first) do
      [] ->
        :none

      found ->
        [disclaimer, sha, ref] = List.last(found)

        work_dir =
          Path.join(
            Keyword.get(opts, :ops_root, Fleet.Layout.ops_root()),
            Fleet.Layout.project_name(repo)
          )

        with :ok <- present(work_dir),
             {:ok, text} <- Fleet.Workflow.Git.show(work_dir, sha, ref) do
          shown? =
            disclaimer != @cut_disclaimer and String.contains?(body, String.trim(text))

          {:ok, %{text: text, ref: ref, sha: sha, shown?: shown?}}
        end
    end
  end

  def resolve_trace(_body, _repo, _number, _opts), do: :none

  defp trace_citation(repo, number) do
    disclaimers =
      Enum.map_join([disclaimer("Verdict"), @cut_disclaimer], "|", &Regex.escape/1)

    Regex.compile!(
      "(#{disclaimers})\\n\\nVerdict: \\[[^\\]\\n]*\\]\\(/#{Regex.escape(repo)}/src/commit/" <>
        "([0-9a-f]{40})/(gate-verdicts/issue-#{number}-[A-Za-z0-9][A-Za-z0-9._-]*\\.md)\\)"
    )
  end

  @typedoc "What the forge copy of a pinned verdict is, beside its archive."
  @type surface :: :same | :cut | {:edited, String.t()}

  defp last_line(body) do
    {lines, last} = body |> String.split("\n") |> Enum.split(-1)
    {lines |> Enum.join("\n") |> String.trim_trailing(), List.first(last, "")}
  end

  # The pointer exactly as `pointer_body/5` writes it for this repo: no legacy form, no other host.
  defp own_pointer(line, repo) do
    case Fleet.Layout.parse_verdict_pointer(line) do
      {:ok, {ref, sha}} = ok ->
        if line == Fleet.Layout.pointer_line("Verdict", ref, sha, repo), do: ok, else: :none

      _ ->
        :none
    end
  end

  defp surface_of(head) do
    whole = "\n\n" <> disclaimer("Verdict")

    cond do
      String.ends_with?(head, whole) ->
        {:ok, binary_part(head, 0, byte_size(head) - byte_size(whole))}

      String.ends_with?(head, "\n\n" <> @cut_disclaimer) ->
        {:ok, :cut}

      true ->
        :none
    end
  end

  defp present(work_dir),
    do: if(File.dir?(work_dir), do: :ok, else: {:error, {:work_dir_missing, work_dir}})

  defp compare(:cut, _text), do: :cut

  defp compare(prose, text) do
    if String.trim(prose) == String.trim(text), do: :same, else: {:edited, prose}
  end

  defp line_count(body), do: body |> String.split("\n") |> length()
end
