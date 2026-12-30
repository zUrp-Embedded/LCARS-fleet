defmodule Fleet.Workflow.DeliverableGate do
  @moduledoc """
  Reads Git ancestry, author/committer emails, optional coauthor trailers and per-commit diffs.
  Deliverable.publish stops before push on a returned failure. Checks are sequential Git reads:
  with a SHA as head they all judge that commit, with the default HEAD each reads it anew; what
  counts as published (`:published`) is read at each check either way. Metadata matches do not
  authenticate who created a commit.
  Secret scanning recognizes configured patterns only, with the limits described in scan_secrets/2.
  """

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Credentials.Shell

  @git_timeout_ms 15_000
  # The content scan: git writing the patch, then the scan reading it, each bounded by this.
  @scan_timeout_ms 120_000
  # The patch file's ceiling (prlimit --fsize): past it, a refusal that says so.
  @scan_max_patch_bytes 1_073_741_824
  @scan_read_bytes 1_048_576
  # A line longer than this is scanned in windows, overlapping by @scan_overlap bytes.
  @scan_window 1_048_576
  @scan_overlap 4_096
  # What a lookbehind of the patterns reads before a match: `%XX`, three bytes.
  @scan_context 3

  # Fixed safe-config arguments and per-call timeout; the injected runner can override execution.
  @hooks_off Shell.git_safe_config_args()
  # Git's empty tree: the attributes source of a diff (see scan_secret_content) and the « before »
  # of a first publication (scan_tree_change).
  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

  # Distinctive prefixes reduce false positives at a blocking gate. Unprefixed 40-hex Gitea
  # tokens resemble Git SHAs, so credential isolation must not rely on this scan detecting them.
  @secret_patterns [
    {~r/sk-ant-[A-Za-z0-9_\-]{8,}/, "anthropic_key"},
    # JWT-like prefix/segments, without signature or payload validation. It starts where a run of
    # token characters starts — or right after a JSON escape (`\n`) or a URL-encoded byte (`%3D`),
    # which glue a token to letters: unanchored, `eyJeyJeyJ…` without a dot was tried from every
    # position, quadratic on a blob a pod chose (a 1.2 MB one took 134 s).
    {~r/(?:(?<![A-Za-z0-9_\-])|(?<=\\[ntr])|(?<=%[0-9A-Fa-f]{2}))eyJ[A-Za-z0-9_\-]{20,}\.[A-Za-z0-9_\-]{10,}/,
     "jwt_token"},
    # Bounded: a header is a few words; unbounded, padding spaces would stretch a match past the
    # streamed scan's window overlap.
    {~r/-----BEGIN [A-Z ]{0,64}PRIVATE KEY-----/, "private_key"},
    {~r/AKIA[0-9A-Z]{16}/, "aws_access_key"},
    # Include OAuth/tooling and GitLab families, not just classic ghp_. Length floors avoid
    # assuming one fixed token size, but character classes do not cover every possible format.
    {~r/gh[pousr]_[A-Za-z0-9]{20,}/, "github_token"},
    {~r/github_pat_[A-Za-z0-9_]{20,}/, "github_pat_fine_grained"},
    {~r/glpat-[A-Za-z0-9_\-]{20,}/, "gitlab_pat"},
    {~r/gloas-[A-Za-z0-9_\-]{20,}/, "gitlab_oauth_secret"},
    {~r/xox[baprs]-[A-Za-z0-9\-]{10,}/, "slack_token"},
    {~r/AIza[0-9A-Za-z_\-]{35}/, "google_api_key"}
  ]

  # Files forbidden in a diff (creds/secrets by name): the name of a path component, and what lies
  # under it (`.env.d/app.conf` is refused like `.env`). A `.env` name that ENDS in
  # `.example`, `.sample`, `.template` or `.dist` (`.env.example`, `.env.local.example`) is the
  # template a project ships on purpose (names, no values): it passes; its content is still scanned
  # like any added line. `.env.example.bak` is a copy, not a template.
  @secret_file_re ~r/(^|\/)(\.credentials\.json|\.env(?!(?:\.[^\/]+)?\.(?:example|sample|template|dist)$)(\..+)?|\.netrc|\.tok|id_rsa.*|.*\.pem|.*\.key)$/

  # What the refusal of a base that is not an ancestor adds when the head shares no commit with
  # it: the mark `remedy/2` reads to tell another lineage from a rewrite.
  @no_common_ancestor "no common ancestor"

  @type reason ::
          {:base_not_ancestor, String.t()}
          | {:bad_identity, [String.t()], [String.t()]}
          | {:missing_coauthor_trailer, String.t(), [String.t()]}
          | {:secret_detected, String.t(), String.t()}
          | {:forbidden_path_in_diff, String.t()}
          | {:off_limits_path, String.t()}
          | {:octopus_merge, String.t()}
          | {:git_error, term()}
          | {:git_timeout, term()}

  @doc """
  First error in order: ancestry, identity, optional trailer, filenames, then added-text patterns.
  Identity/trailer traversal is first-parent from a base (every parent under `:root`); secret scans
  traverse the full range, a merge showing only its own resolution, root commits included; all skip
  what the forge already has. Empty ranges can pass. expected_role nil skips trailer checking;
  other non-binary values have no clause.

  Options (also taken by each check): `:head`, the commit judged (default `"HEAD"`, read at each
  command; a SHA pins it); `:off_limits`, paths relative to the root that this delivery may not
  touch — added, changed, removed or moved, each path covering what lies under it — because they
  are held by another authority than the delivery's (the org of a member project; default `[]`:
  `{:off_limits_path, path}`); `:published`, the revision arguments naming what the forge already has.
  Its default, `["--remotes=origin"]`, is the workspace's remote-tracking refs: refs a pod can
  write in its own repository, so a caller judging a pod's work passes the forge's refs read into
  an engine quarantine (`Fleet.Workflow.Deliverable` does).

  A base of `:root` judges every commit of the head the forge does not have, root commit included
  (a face's unpublished work, a lot, a history adopted into a new repository). There is no ancestry
  to check.
  """
  @type base :: String.t() | :root

  @spec verify(Path.t(), base(), [String.t()], String.t() | nil, keyword()) ::
          {:ok, :verified} | {:error, reason()}
  def verify(workspace, base_sha, allowed_emails, expected_role \\ nil, opts \\ []) do
    with :ok <- check_base_ancestor(workspace, base_sha, opts),
         :ok <- check_identity(workspace, base_sha, allowed_emails, opts),
         :ok <- maybe_check_trailer(workspace, base_sha, expected_role, opts),
         :ok <- scan_secrets(workspace, base_sha, opts) do
      {:ok, :verified}
    end
  end

  # Trailer checking is opt-in through expected_role, independent of publication mode.
  defp maybe_check_trailer(_workspace, _base_sha, nil, _opts), do: :ok

  defp maybe_check_trailer(workspace, base_sha, role, opts) when is_binary(role),
    do: check_coauthor_trailer(workspace, base_sha, role, opts)

  defp head(opts), do: Keyword.get(opts, :head, "HEAD")
  defp published(opts), do: Keyword.get(opts, :published, ["--remotes=origin"])

  # The commits judged, before what the forge already has is taken out.
  defp range(:root, opts), do: head(opts)
  defp range(base_sha, opts), do: "#{base_sha}..#{head(opts)}"

  @doc """
  The revision arguments naming the commits whose diffs the secret scan renders: those of the
  range judged (from `base_sha`, or the whole history of the head under `:root`), but what the
  forge already has. Options `:head` and `:published`, as for `verify/5`.
  """
  @spec revisions(base(), keyword()) :: [String.t()]
  def revisions(base_sha, opts \\ []), do: [range(base_sha, opts), "--not" | published(opts)]

  # Identity follows the first parent from a base (A0); a history the forge has none of is judged
  # whole, side branches included: nothing of it was gated before.
  defp traversal(:root), do: "--topo-order"
  defp traversal(_base_sha), do: "--first-parent"

  @doc """
  Scans a text the engine is about to write to the forge for the configured secret patterns
  (`{:secret_detected, kind, where}`), as the diff scan does for added lines.
  """
  @spec scan_text(String.t(), String.t()) :: :ok | {:error, reason()}
  def scan_text(text, where) when is_binary(text), do: refuse_secret(text, where)

  @typedoc """
  One finding of `scan_tree_change/3`: the path, the kind (a secret pattern's name,
  `"secret_file"` for a forbidden file name, `"too_large"` for a blob the scan could not read
  whole), the 1-based line of the first match (0 when not a content match) and a MASKED excerpt.
  """
  @type tree_finding :: %{
          path: String.t(),
          kind: String.t(),
          line: non_neg_integer(),
          excerpt: String.t()
        }

  @tree_blob_max_bytes 33_554_432

  @doc """
  Scans what `to_tree` adds over `from_tree` (`:empty` for a first publication) in the repository
  at `git_dir`: the content a publication of `to_tree` puts out that was not out before. The same
  secret patterns and forbidden file names as the delivery scan; not the governance paths
  (`.claude`, nested `CLAUDE.md`), which a published tree carries on purpose.

  No path is ever read from a patch (quoted names, and an added line can mimic a file header):
  `diff-tree -r -z --raw --no-renames` gives the added and modified blobs as NUL-separated paths
  and ids, and each blob is scanned WHOLE, binary included. A submodule entry has no blob here. A
  blob larger than #{@tree_blob_max_bytes} bytes is a `"too_large"` finding, never a clean scan.
  Returns every finding (the caller decides what it admits), or the git failure.
  """
  @spec scan_tree_change(Path.t(), String.t() | :empty, String.t()) ::
          {:ok, [tree_finding()]} | {:error, reason()}
  def scan_tree_change(git_dir, from_tree, to_tree) when is_binary(to_tree) do
    from = if from_tree == :empty, do: @empty_tree, else: from_tree

    with :ok <- object_id(from),
         :ok <- object_id(to_tree),
         {:ok, blobs} <- tree_diff(git_dir, from, to_tree) do
      scan_changed_blobs(git_dir, blobs)
    end
  end

  @object_id ~r/\A([0-9a-f]{40}|[0-9a-f]{64})\z/
  defp object_id(id) do
    if is_binary(id) and Regex.match?(@object_id, id),
      do: :ok,
      else: {:error, {:git_error, "not an object id: #{inspect(id)}"}}
  end

  # The scan's git reads NO configuration but the repository's own: no global or system file (a
  # `trace2` target in a planted `~/.gitconfig` writes onto the output), no inherited `GIT_*`
  # variable at all (traces, repository redirections, config parameters: removed by prefix, not
  # by a list that ages), no ambiguous-ref warning. The repository is declared safe on the command
  # line (the only non-file place git honours `safe.directory`): the door may run under another
  # uid than the repository's owner. What still reaches the merged output makes the strict parser
  # below refuse, never skip an entry.
  defp scan_env do
    inherited = for {k, _} <- System.get_env(), String.starts_with?(k, "GIT_"), do: {k, false}

    inherited ++
      [
        {"GIT_CONFIG_GLOBAL", "/dev/null"},
        {"GIT_CONFIG_NOSYSTEM", "1"},
        {"GIT_TERMINAL_PROMPT", "0"}
      ]
  end

  defp scan_git(git_dir, args, opts) do
    runner =
      Application.get_env(:lcars_fleet, :workflow_deliverable_gate_git_runner, &Shell.git/2)

    runner.(
      @hooks_off ++
        [
          "-C",
          git_dir,
          "-c",
          "safe.directory=#{git_dir}",
          "-c",
          "core.warnAmbiguousRefs=false" | args
        ],
      [timeout_ms: @git_timeout_ms, env: scan_env()] ++ opts
    )
  end

  # A diff-tree line is ~110 bytes: this ceiling lets a first publication of several hundred
  # thousand files through; beyond it the output overflows and the scan refuses.
  @tree_diff_max_bytes 67_108_864

  defp tree_diff(git_dir, from, to) do
    args = [
      "diff-tree",
      "-r",
      "-z",
      "--raw",
      "--no-renames",
      "--no-abbrev",
      "--end-of-options",
      from,
      to
    ]

    case scan_git(git_dir, args, max_output_bytes: @tree_diff_max_bytes) do
      {:ok, {out, 0}} -> changed_blobs(out)
      {:ok, {out, rc}} -> {:error, classify_git_error(out, rc)}
      {:error, {:timeout, ms}} -> {:error, {:git_timeout, "diff-tree (#{ms}ms)"}}
      {:error, reason} -> {:error, {:git_error, reason}}
    end
  end

  # `:<mode> <mode> <id> <id> <status>` NUL `<path>` NUL, per entry, and NOTHING else: the output is
  # consumed whole, and any byte that is not an entry (a warning git wrote on the merged stream) is
  # a refusal — a skipped entry would be a secret passed off as clean. Added, modified and
  # type-changed entries whose new side is a blob (never a gitlink `160000`) are scanned.
  @raw_entry ~r/\A:([0-7]{6}) ([0-7]{6}) ([0-9a-f]{40,64}) ([0-9a-f]{40,64}) ([AMTD])\x00([^\x00]+)\x00/
  defp changed_blobs(out), do: changed_blobs(out, [])

  defp changed_blobs("", acc), do: {:ok, Enum.reverse(acc)}

  defp changed_blobs(out, acc) do
    case Regex.run(@raw_entry, out, capture: :all) do
      [whole, _src_mode, dst_mode, _src, dst, status, path] ->
        rest = binary_part(out, byte_size(whole), byte_size(out) - byte_size(whole))
        # Enum.member?, not `in … and`: OTP 27's cover refuses to compile that form.
        scanned? =
          Enum.member?(["A", "M", "T"], status) and
            not Enum.member?(["160000", "000000"], dst_mode)

        changed_blobs(rest, if(scanned?, do: [{path, dst} | acc], else: acc))

      nil ->
        {:error,
         {:git_error,
          "unreadable diff-tree output: #{inspect(binary_part(out, 0, min(80, byte_size(out))))}"}}
    end
  end

  defp scan_changed_blobs(git_dir, blobs) do
    Enum.reduce_while(blobs, {:ok, []}, fn {path, id}, {:ok, acc} ->
      name_hit =
        if Regex.match?(@secret_file_re, path),
          do: [%{path: path, kind: "secret_file", line: 0, excerpt: ""}],
          else: []

      case read_blob(git_dir, id) do
        {:ok, content} ->
          {:cont, {:ok, Enum.reverse(name_hit ++ content_hits(path, content), acc)}}

        :too_large ->
          {:cont, {:ok, Enum.reverse(name_hit ++ [too_large(path)], acc)}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, Enum.reverse(found)}
      err -> err
    end
  end

  defp too_large(path), do: %{path: path, kind: "too_large", line: 0, excerpt: ""}

  defp read_blob(git_dir, id) do
    case scan_git(git_dir, ["cat-file", "blob", id], max_output_bytes: @tree_blob_max_bytes) do
      {:ok, {content, 0}} -> {:ok, content}
      {:ok, {out, rc}} -> {:error, classify_git_error(out, rc)}
      {:error, {:output_overflow, _, _}} -> :too_large
      {:error, {:timeout, ms}} -> {:error, {:git_timeout, "cat-file (#{ms}ms)"}}
      {:error, reason} -> {:error, {:git_error, reason}}
    end
  end

  # The first match of each pattern in a blob, located by line and shown masked: enough for the
  # human to find it and decide, never the secret itself on a terminal.
  defp content_hits(path, content) do
    Enum.flat_map(@secret_patterns, fn {pattern, kind} ->
      case Regex.run(pattern, content, return: :index) do
        [{at, len} | _] ->
          line = content |> binary_part(0, at) |> :binary.matches("\n") |> length() |> Kernel.+(1)
          [%{path: path, kind: kind, line: line, excerpt: mask(binary_part(content, at, len))}]

        nil ->
          []
      end
    end)
  end

  defp mask(match), do: binary_part(match, 0, min(byte_size(match), 6)) <> "…"

  @doc """
  Requires `base_sha` to be an ancestor of the head (option `:head`, default HEAD); `:root` has none
  to check.
  """
  @spec check_base_ancestor(Path.t(), base(), keyword()) :: :ok | {:error, reason()}
  def check_base_ancestor(workspace, base_sha, opts \\ [])

  def check_base_ancestor(_workspace, :root, _opts), do: :ok

  def check_base_ancestor(workspace, base_sha, opts) do
    # Git owns rc classification; this gate shapes diagnostics.
    case Fleet.Workflow.Git.ancestor?(workspace, base_sha, head(opts)) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        # Failure-only head/parent detail distinguishes amend from a reset.
        {:error,
         {:base_not_ancestor,
          "#{String.slice(to_string(base_sha), 0, 12)} ⊄ #{head_label(opts)}=" <>
            head_diag(workspace, head(opts)) <> lineage_diag(workspace, base_sha, head(opts))}}

      {:error, {:git_timeout, _} = e} ->
        {:error, e}

      {:error, {:git_error, _} = e} ->
        {:error, e}

      # Unknown results remain hard git errors.
      {:error, other} ->
        {:error, {:git_error, "merge-base: #{inspect(other)}"}}
    end
  end

  # Best-effort failure diagnostic; it cannot replace the already-known result.
  # A pinned commit is not the repository's HEAD: the refusal says which one it judged.
  defp head_label(opts), do: if(head(opts) == "HEAD", do: "HEAD", else: "head")

  defp head_diag(workspace, rev) do
    case rev_parse_short(workspace, rev) do
      {:ok, head} ->
        case rev_parse_short(workspace, rev <> "~1") do
          {:ok, parent} -> "#{head} (parent #{parent})"
          _ -> "#{head} (root)"
        end

      _ ->
        "unreadable"
    end
  end

  # ⚠ NOT EVERY BASE THAT IS NOT AN ANCESTOR WAS REWRITTEN. A head with no commit in common with
  # its base comes from another lineage — a workspace cut from an orphan lot, an orphan branch —,
  # and the remedy it needs is not the one of an amend or a rebase (`remedy/2`): told « something
  # rewrote the history, tell your human », asterion's producer stopped on a lot it had not
  # rewritten (asterion#78, 2026-11-29). Failure-only, like `head_diag/2`: a merge-base that cannot
  # be read says nothing, and the refusal stands either way.
  defp lineage_diag(workspace, base_sha, rev) do
    case Shell.git(
           Shell.git_safe_config_args() ++ ["merge-base", to_string(base_sha), rev],
           cd: workspace,
           timeout_ms: 5_000
         ) do
      {:ok, {_, 1}} -> " (#{@no_common_ancestor})"
      _ -> ""
    end
  end

  # Split calls keep a root HEAD's absent parent from poisoning its own SHA.
  defp rev_parse_short(workspace, ref) do
    case Shell.git(
           Shell.git_safe_config_args() ++ ["rev-parse", "--short=12", ref],
           cd: workspace,
           timeout_ms: 5_000
         ) do
      {:ok, {out, 0}} -> {:ok, String.trim(out)}
      _ -> :error
    end
  end

  @doc """
  Requires each FIRST-PARENT commit author and committer email to be allowed (every commit of the
  history under a `:root` base: nothing of it was gated before); empty range is valid.

  ALREADY-PUBLISHED commits are not judged. The runtime writes on the shared faces a producer
  delivers from — a workshop scratchpad note, a publication of the face — and the producer inherits
  those commits by aligning: it can neither remove them nor sign them, and judging them as ITS
  identity refused a delivery for someone else's commit (measured 2026-09-16 on the bench).

  What is skipped is decided by a FACT THE POD CANNOT PRODUCE: the commit is reachable from what
  the forge already has (option `:published`). An identity-based exemption would not be that
  fact — `user.email` is one `git -c` away for anyone holding Bash, so any pod could have signed its
  own work with the runtime's name and delivered it unattributed. The default, the workspace's
  remote-tracking refs, is that fact only where the pod cannot write them; a producer's delivery is
  judged in the engine's quarantine, against the forge's refs read into it.

  When `:published` names no commit (a workspace without remote-tracking refs), nothing is
  skipped and the whole range is judged.
  """
  # A0: do not demand this producer's identity on commits imported from another merge parent.
  # First-parent ancestry is the chosen cut, not proof that other parents were previously gated.
  @spec check_identity(Path.t(), base(), [String.t()], keyword()) :: :ok | {:error, reason()}
  def check_identity(workspace, base_sha, allowed, opts \\ []) do
    case git(
           workspace,
           [
             "log",
             traversal(base_sha),
             range(base_sha, opts),
             # What the forge already has is not this delivery's work: not judged here.
             "--not"
           ] ++ published(opts) ++ ["--format=%h%x1f%s%x1f%ae%x1f%ce%x1e"]
         ) do
      {out, 0} -> identity_verdict(out, allowed)
      {out, rc} -> {:error, classify_git_error(out, rc)}
    end
  end

  defp identity_verdict("", _allowed), do: :ok

  # The refusal names the COMMITS, not only the addresses: a pod that sees only an email guesses which
  # commit carries it. On 2026-09-23 an architect read `bad_identity: captain@<host>` after its own edit
  # and wrote itself a rule never to commit — the offender was the fleet's own import commit.
  defp identity_verdict(out, allowed) do
    allowed_set = MapSet.new(allowed)

    offending =
      out
      |> String.split("\x1e", trim: true)
      |> Enum.map(&String.split(String.trim_leading(&1, "\n"), "\x1f"))
      |> Enum.flat_map(fn
        [sha, subject, ae, ce] ->
          # Exact membership after trimming; an empty email is rejected unless "" is allowed.
          case Enum.reject([String.trim(ae), String.trim(ce)], &MapSet.member?(allowed_set, &1)) do
            [] -> []
            bad -> [{"#{sha} #{subject}", bad}]
          end

        _malformed ->
          []
      end)

    case offending do
      [] ->
        :ok

      _ ->
        emails =
          offending |> Enum.flat_map(&elem(&1, 1)) |> Enum.map(&label_email/1) |> Enum.uniq()

        {:error, {:bad_identity, emails, Enum.map(offending, &elem(&1, 0))}}
    end
  end

  # Render rejected empty identity fields visibly.
  defp label_email(""), do: "<empty-email>"
  defp label_email(e), do: e

  @doc """
  Requires a Git-parsed Co-authored-by value equal to the expected role's trailer, name and
  address, on each first-parent commit. The trailer is the mark the hook of the role's clone
  writes, not an authentication: a pod can write any trailer.

  ALREADY-PUBLISHED commits are skipped, for the same reason as in `check_identity/3`: the runtime
  writes on the shared faces a producer delivers from, and demanding this producer's trailer on
  someone else's commit refuses a delivery for a note it did not write. Reachability from what the
  forge already has (option `:published`) is the cut — a fact of the forge, not a string the pod
  can write.
  """
  # Same first-parent cut as identity so sibling producers need not carry this role's trailer.
  @spec check_coauthor_trailer(Path.t(), base(), String.t(), keyword()) ::
          :ok | {:error, reason()}
  def check_coauthor_trailer(workspace, base_sha, expected_role, opts \\ [])
      when is_binary(expected_role) do
    # F-03: use Git's trailer parser rather than searching the whole commit message. The whole
    # value, name and address: `LCARS-engineer` must not accept `LCARS-engineer-x`.
    # The value after the key, whatever the key's case (git's `key=` below ignores it too).
    [_key, needle] = String.split(ForgeIdentity.coauthor_trailer(expected_role), ": ", parts: 2)

    # NUL separates commits, unit separator splits SHA and trailer values.
    case git(
           workspace,
           [
             "log",
             "--first-parent",
             range(base_sha, opts),
             # What the forge already has is not this delivery's work: not judged here.
             "--not"
           ] ++
             published(opts) ++ ["--format=%H%x1f%(trailers:key=Co-authored-by,valueonly)%x00"]
         ) do
      {out, 0} ->
        missing =
          out
          |> String.split(<<0>>, trim: true)
          |> Enum.flat_map(&uncovered_sha(&1, needle))

        case missing do
          [] -> :ok
          shas -> {:error, {:missing_coauthor_trailer, expected_role, shas}}
        end

      {out, rc} ->
        {:error, classify_git_error(out, rc)}
    end
  end

  @doc """
  Scans per-commit filenames and added text, catching introduction then removal that a net diff
  would miss. Full range traversal includes side-parent commits, except what the forge already has
  (option `:published`, as for the identity check: not this delivery's work). A merge shows only
  what it adds to its parents' automatic merge (`--diff-merges=remerge`: a conflict resolution, or
  an evil merge), never what it brings in from a parent; a merge of three or more parents, which
  that rendering skips, is refused (`{:octopus_merge, sha}`). Filenames are listed raw (`-z`, no
  quoting) with both sides of a move (`--no-renames`). Text keeps + lines except +++ lines, which also drops additions
  whose content begins ++. Binary/non-added content, passwords, connection strings and
  unrecognized token formats are outside the scan. :ok is no detected match, not a clean bill.
  Existing base content and dirty worktree files are not scanned.
  """
  @spec scan_secrets(Path.t(), base(), keyword()) :: :ok | {:error, reason()}
  def scan_secrets(workspace, base_sha, opts \\ []) do
    revisions = revisions(base_sha, opts)

    with :ok <- refuse_octopus(workspace, revisions),
         :ok <- scan_secret_filenames(workspace, revisions, Keyword.get(opts, :off_limits, [])) do
      scan_secret_content(workspace, revisions)
    end
  end

  # A remerge diff shows nothing for a merge of three or more parents (git skips it with a
  # warning and exits 0): such a merge could carry anything unseen. Refused, never scanned blind.
  defp refuse_octopus(workspace, revisions) do
    case git(workspace, ["rev-list", "--min-parents=3" | revisions]) do
      # Only object names count: a warning git prints on the same stream is no merge.
      {out, 0} ->
        case Regex.run(~r/^[0-9a-f]{40,64}$/m, out) do
          nil -> :ok
          [sha] -> {:error, {:octopus_merge, sha}}
        end

      {out, rc} ->
        {:error, classify_git_error(out, rc)}
    end
  end

  # Belt and braces: whatever git declines to render is not a clean scan. Git's own warning line,
  # never a diff line (those start with +, -, a space or @) that happens to quote it; in a `-z`
  # listing it follows a NUL rather than a newline.
  defp skipped_render?(out),
    do: Regex.match?(~r/(?:\A|[\n\x00])diff: warning: Skipping remerge-diff/, out)

  defp scan_secret_filenames(workspace, revisions, off_limits) do
    # --diff-merges changes merge rendering; it does not restrict traversal to --first-parent.
    case git(
           workspace,
           [
             "log",
             "-p",
             # A root commit's content is scanned whatever the host's log.showRoot says.
             "--root",
             "--no-textconv",
             "--no-ext-diff",
             "--name-only",
             # Both sides of a move: renamed away, the declaration would not be listed at all.
             "--no-renames",
             # Paths as they are: git otherwise QUOTES a non-ASCII or odd name
             # (`"\303\251/CLAUDE.md"`), which no check below would recognise.
             "-z",
             "--diff-merges=remerge",
             "--pretty=format:"
           ] ++ revisions
         ) do
      {out, 0} ->
        # BL-6-16: reuse the filename listing for governance-path checks, including deletions.
        if skipped_render?(out),
          do: {:error, {:git_error, "a merge was not rendered: " <> String.trim(out)}},
          else: out |> listed_paths() |> forbidden_file(off_limits)

      {out, rc} ->
        {:error, classify_git_error(out, rc)}
    end
  end

  # NUL-separated paths. stderr shares the stream: a warning of git's would stick to the first
  # path and hide it, so each line of an entry is judged too — a name with a newline costs at most
  # a refusal, never a pass.
  defp listed_paths(out) do
    out
    |> String.split(<<0>>, trim: true)
    |> Enum.flat_map(&[&1 | String.split(&1, "\n", trim: true)])
    |> Enum.uniq()
  end

  # The instruction files the fleet's harness loads from where it works, the same kinds a clone
  # is cleared of (`Fleet.HarnessMaterial`, `bin/workspace_provision.sh`): a producer never sees
  # them, so refusing them costs no legitimate delivery. Compared as the harness finds them, case
  # included (Linux). The deposit door renames at least these on the way in (`HARNESS_NAMES` in
  # `services/catalogue-executor.py`, which adds other vendors' names): the wall
  # `layout.deposit_names_single_source` holds that every name refused here is renamed there.
  @harness_files Fleet.Layout.harness_instruction_files()
  # At the root, the project's own documentation: what a pod reads of it is decided by the engine
  # (`Fleet.Spawner.Pod.Scaffold`), not by the harness finding it.
  @root_documentation [Fleet.Layout.project_instructions_file()]

  @doc "Harness instruction files a delivery may not carry below the root."
  @spec harness_files() :: [String.t()]
  def harness_files, do: @harness_files

  @doc """
  What the pod does about a refusal of this gate, in plain words (the text the pod reads, in the
  operator's language), or nil for a reason that is not the pod's to fix (an engine failure, a
  timeout). Nothing the pod committed is undone by a refusal: this says what to change. Option
  `:base`: the ref or commit the forge already has (the refused range starts after it), named in
  the gestures; without it they name it in words.

  Every commit is judged, so a later commit that removes a file does not help: the pod redoes its
  local, unpublished commits when it still has them (`git reset --soft` on the base, then a new
  commit; its files stay as they are), or else simply delivers nothing of the kind next time (a
  producer redispatched may start from a fresh clone). A file that was already there is put back
  in the INDEX only (`git reset -q <base> -- <path>`): a clone hides some of them from the working
  tree on purpose, and a checkout would bring them back for the harness to load. The fleet never
  rewrites what the forge has.
  """
  @spec remedy(term(), keyword()) :: String.t() | nil
  def remedy(reason, opts \\ [])

  def remedy({:forbidden_path_in_diff, path}, opts) do
    segments = Path.split(path)
    restore = "remets l'entrée de `#{path}` telle que la forge l'a"

    cond do
      ".claude" in segments ->
        "`#{path}` est (ou est sous) `.claude`, la configuration d'un harnais d'agent : il ne se " <>
          "livre pas. S'il vient de toi, renomme `.claude` en `.claude.safety` (`git mv`) ; s'il " <>
          "existait déjà, n'y touche pas. Puis #{redo(opts, restore, path)}."

      segments == [Fleet.Layout.project_declaration_file()] ->
        "`#{path}` est la déclaration du projet : une livraison ne la change pas. Pour la sortir " <>
          "de ta livraison : #{redo(opts, restore, path)}. Si elle doit changer, dis-le à ton " <>
          "humain."

      true ->
        "`#{path}` est un fichier de consignes que le harnais d'un agent charge de lui-même : il " <>
          "ne se livre pas sous ce nom. S'il vient de toi, renomme-le `#{path}.safety` " <>
          "(`git mv`) ; s'il existait déjà, n'y touche pas. Puis #{redo(opts, restore, path)}."
    end
  end

  def remedy({:off_limits_path, path}, opts),
    do:
      "`#{path}` est détenu par l'org dont ton projet est membre : seul un mandat de l'org le " <>
        "change, et ton ticket n'en est pas un. Pour le sortir de ta livraison : " <>
        "#{redo(opts, "remets-le tel que la forge l'a", path)}. S'il doit changer, dis-le à ton " <>
        "architecte : c'est à l'org de le demander."

  def remedy({:secret_detected, "blacklisted_file", path}, opts),
    do:
      "`#{path}` porte un nom de fichier de secrets : il ne se livre pas, même vide. Sors-le du " <>
        "dépôt (`git rm --cached` le garde sur ton disque), puis #{redo(opts)}. Un modèle sans " <>
        "valeurs se nomme `.env.example` (ou `.sample`, `.template`, `.dist`)."

  def remedy({:secret_detected, kind, _where}, opts),
    do:
      "une ligne ajoutée ressemble à un secret (`#{kind}`) : retire-la du fichier, puis " <>
        "#{redo(opts)}. Si c'est un faux positif (un exemple, une documentation), dis-le à ton " <>
        "humain plutôt que de le déguiser."

  def remedy({:bad_identity, emails, commits}, opts),
    do:
      "ces commits portent une identité qui n'est ni celle de ton humain ni celle du système " <>
        "(#{Enum.join(emails, ", ")}) : #{Enum.join(commits, ", ")}. Ne pose pas `user.name` ni " <>
        "`user.email` toi-même, l'environnement de ton pod porte la bonne identité ; puis " <>
        "#{redo(opts)}."

  def remedy({:missing_coauthor_trailer, role, commits}, opts),
    do:
      "ces commits n'ont pas le trailer de ton rôle (`LCARS-#{role}`) : " <>
        "#{Enum.join(commits, ", ")}. Le hook de ton dépôt le pose ; ne le contourne pas " <>
        "(`core.hooksPath`, message réécrit après coup), puis #{redo(opts)}."

  def remedy({:base_not_ancestor, detail}, opts) do
    if is_binary(detail) and String.contains?(detail, @no_common_ancestor) do
      other_lineage_remedy(Keyword.get(opts, :base) || "refs/lcars/base")
    else
      "ta branche ne descend plus de la base qu'on t'a donnée : quelque chose a réécrit " <>
        "l'historique. Ne réécris rien de ce qui est publié ; dis-le à ton humain."
    end
  end

  def remedy({:octopus_merge, sha}, opts),
    do:
      "le commit #{sha} fusionne trois branches ou plus : la garde ne sait pas le lire. Refais " <>
        "cette fusion en fusions successives de deux branches, après #{redo(opts)}."

  def remedy({:head_moved, _judged, _now}, _opts),
    do:
      "ta branche a bougé pendant le jugement : ce qui a été jugé n'est plus ce que tu portes. " <>
        "Rien n'est perdu ; la publication suivante prendra ta tête actuelle."

  def remedy(_reason, _opts), do: nil

  defp other_lineage_remedy(base),
    do:
      "ta branche n'a aucun ancêtre commun avec la base qu'on t'a donnée (`#{base}`) : elle " <>
        "vient d'une autre lignée — un lot, une branche orpheline —, personne n'a rien " <>
        "réécrit. Ta livraison doit descendre de cette base : crée une branche depuis elle " <>
        "(`git switch -c <branche> #{base}`), reportes-y ton travail (`git checkout " <>
        "<ton-commit> -- <chemin>` pour des fichiers, `git cherry-pick` pour des commits), " <>
        "commite, puis relivre. Ne fusionne pas l'autre lignée : ses commits ne sont pas les " <>
        "tiens. La matière d'un lot se prend fichier par fichier " <>
        "(`git checkout refs/lcars/lot -- <chemin>`)."

  defp base_ref(opts), do: Keyword.get(opts, :base) || "<dernier commit publié>"

  # A file removed with `rm` alone stays in the index, and the new commit carries it again. The
  # repair is conditional: a producer redispatched may no longer hold the refused commits.
  defp redo(opts), do: redo_text(base_ref(opts), "")

  defp redo(opts, restore, path) do
    base = base_ref(opts)

    redo_text(
      base,
      " ; pour un fichier qui existait déjà, #{restore} (`git reset -q #{base} -- #{path}`, " <>
        "l'index seul : ton disque ne bouge pas)"
    )
  end

  defp redo_text(base, step) do
    "si ces commits sont encore dans ton dépôt, refais-les : `git reset --soft #{base}`#{step}, " <>
      "puis un commit neuf (retire un fichier par `git rm`, jamais par `rm` seul) — tes fichiers " <>
      "restent tels quels ; sinon, veille à ce que ta prochaine livraison n'en porte rien"
  end

  # Producers must not change their governance: any .claude component, a harness file below the
  # root (or a CLAUDE.local.md anywhere), or the root .lcars.json. That declaration selects
  # pipeline_default, hence the next ticket's jury/CI. Nested .lcars.json is not the declaration.
  # A last component named .claude is refused whatever it is: a path does not tell a regular file
  # from a link to a directory, which a clone would remove. Direct human edits outside this
  # publication path are not governed by this check.
  defp forbidden_governance_path?(path) do
    segments = Path.split(path)

    ".claude" in segments or harness_file_here?(segments) or
      segments == [Fleet.Layout.project_declaration_file()]
  end

  defp harness_file_here?(segments) do
    name = List.last(segments)

    cond do
      not Enum.member?(@harness_files, name) -> false
      length(segments) > 1 -> true
      true -> not Enum.member?(@root_documentation, name)
    end
  end

  # --no-textconv: a textconv driver runs a command AND replaces the text scanned here — a
  # pod-declared one would both execute on the host and hide a secret from this scan.
  # --text with attributes read from the EMPTY tree: a committed `* -diff` (or `binary`) turns every
  # file into "Binary files differ" and the scan would see no line at all. The delivery's own
  # attributes never decide what this scan reads.
  # Only ADDED lines are scanned, so only they are rendered: --irreversible-delete omits a deleted
  # file's content (its header stays), --find-renames shows a move as a move whatever the host's
  # diff.renames says.
  # NEVER HELD WHOLE IN MEMORY: what a delivery adds has no size limit of its own (a 38 MB CAD file
  # is a legitimate addition). Git writes the patch to a file of the engine's (`--output`), its
  # size bounded by the kernel (`prlimit --fsize`, @scan_max_patch_bytes: past it, a refusal that
  # says so); the file is then read in @scan_read_bytes chunks, line by line, stopping at the first
  # secret. A port could not do this: it cannot slow git down, so git's output would pile up in
  # the mailbox. Every pattern stays within a line (no class admits a
  # newline): a line scanned alone matches as it did in the joined text. A line longer than
  # @scan_window is scanned in windows overlapping by @scan_overlap, so a secret cut by a window
  # boundary is still seen whole in one window — a secret shorter than the overlap; a longer one
  # in a line over @scan_window can be missed. Each window after the first starts
  # @scan_context bytes early, matched from past them: a lookbehind reads the real bytes before
  # it, never the window's edge. Of several secrets, the first met is named, not the first
  # pattern of the list.
  defp scan_secret_content(workspace, revisions) do
    with {:ok, dir} <- scan_dir() do
      patch = Path.join(dir, "patch")

      try do
        with :ok <- write_patch(workspace, revisions, patch) do
          scan_patch(patch)
        end
      after
        File.rm_rf(dir)
      end
    end
  end

  defp write_patch(workspace, revisions, patch) do
    writer =
      Application.get_env(
        :lcars_fleet,
        :workflow_deliverable_gate_patch_writer,
        &write_patch_bounded/2
      )

    args =
      @hooks_off ++
        [
          "-C",
          workspace,
          "-c",
          "attr.tree=#{@empty_tree}",
          "log",
          "-p",
          "--root",
          "--text",
          "--no-textconv",
          "--no-ext-diff",
          "--find-renames",
          "--irreversible-delete",
          "--unified=0",
          "--diff-merges=remerge",
          "--pretty=format:",
          "--output=#{patch}"
        ] ++ revisions

    result = writer.(args, timeout_ms: @scan_timeout_ms)

    if too_large?(patch),
      do:
        {:error,
         {:git_error,
          "the delivery's patch exceeds #{@scan_max_patch_bytes} bytes: too large to scan for secrets"}},
      else: written(result)
  end

  defp written({:ok, {_out, 0}}), do: :ok
  defp written({:ok, {out, rc}}), do: {:error, classify_git_error(out, rc)}

  defp written({:error, {:timeout, ms}}),
    do: {:error, classify_git_error("git timeout (#{ms}ms)", 124)}

  defp written({:error, reason}),
    do: {:error, classify_git_error("git shell error: #{inspect(reason)}", 125)}

  # The kernel bounds the file git writes: past the limit, git is killed (SIGXFSZ).
  defp write_patch_bounded(args, opts) do
    Shell.run(
      "prlimit",
      ["--fsize=#{@scan_max_patch_bytes}", "--", "git" | args],
      [env: [{"GIT_NO_LAZY_FETCH", "1"}, {"GIT_TEMPLATE_DIR", ""}]] ++ opts
    )
  end

  defp too_large?(patch) do
    case File.stat(patch) do
      {:ok, %File.Stat{size: size}} -> size >= @scan_max_patch_bytes
      {:error, _} -> false
    end
  end

  # A directory of the engine's own, 0700, under a name nobody can guess: an existing one is never
  # taken over nor removed — another name is drawn.
  defp scan_dir(tries \\ 3)
  defp scan_dir(0), do: {:error, {:git_error, "no private directory for the secret scan"}}

  defp scan_dir(tries) do
    name = "lcars-scan-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    dir = Path.join(System.tmp_dir!(), name)

    case File.mkdir(dir) do
      :ok ->
        case File.chmod(dir, 0o700) do
          :ok -> {:ok, dir}
          {:error, reason} -> {:error, {:git_error, "secret scan directory: #{inspect(reason)}"}}
        end

      {:error, :eexist} ->
        scan_dir(tries - 1)

      {:error, reason} ->
        {:error, {:git_error, "secret scan directory: #{inspect(reason)}"}}
    end
  end

  # A regular file: each read returns at once, the scan's own deadline checked between them.
  defp scan_patch(patch) do
    deadline = System.monotonic_time(:millisecond) + @scan_timeout_ms

    case File.open(patch, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          read_patch(fd, %{line: :fresh, pend: "", lead: 0}, deadline)
        after
          File.close(fd)
        end

      {:error, reason} ->
        {:error, {:git_error, "patch unreadable: #{inspect(reason)}"}}
    end
  end

  defp read_patch(fd, state, deadline) do
    if System.monotonic_time(:millisecond) > deadline,
      do: {:error, {:git_timeout, "secret scan past its #{@scan_timeout_ms} ms"}},
      else: read_next(fd, :file.read(fd, @scan_read_bytes), state, deadline)
  end

  defp read_next(fd, {:ok, data}, state, deadline) do
    case scan_chunk(data, state) do
      {:cont, state} -> read_patch(fd, state, deadline)
      {:halt, %{found: found}} -> verdict(found)
    end
  end

  defp read_next(_fd, :eof, state, _deadline), do: verdict(scan_line_end(state))

  defp read_next(_fd, {:error, reason}, _state, _deadline),
    do: {:error, {:git_error, "patch unreadable: #{inspect(reason)}"}}

  defp verdict(nil), do: :ok
  defp verdict(:skipped), do: {:error, {:git_error, "a merge was not rendered"}}
  defp verdict(kind), do: {:error, {:secret_detected, kind, "diff added lines"}}

  # The line being read: `:fresh` while its start is still in `pend`, then `:added` or `:other`
  # once known — a long line's start may have been scanned and dropped already; `lead` bytes at
  # the head of `pend` are context only, already scanned.
  defp scan_chunk(chunk, state) do
    scan_lines(String.split(state.pend <> chunk, "\n"), state)
  end

  defp scan_lines([last], state), do: scan_pending(%{state | pend: last})

  defp scan_lines([line | rest], state) do
    case scan_line(state.line, line, state.lead) do
      nil -> scan_lines(rest, %{state | line: :fresh, lead: 0})
      found -> {:halt, Map.put(state, :found, found)}
    end
  end

  # An unfinished line past a window: its full windows are scanned now, the overlap kept, and
  # the next window starting @scan_context bytes early for the lookbehinds.
  defp scan_pending(%{pend: pend} = state)
       when byte_size(pend) > @scan_window + @scan_overlap do
    kind = line_kind(state.line, pend)

    found =
      if kind == :added,
        do: scan_text_kind(binary_part(pend, 0, @scan_window + @scan_overlap), state.lead)

    if found do
      {:halt, Map.put(state, :found, found)}
    else
      from = @scan_window - @scan_context
      rest = binary_part(pend, from, byte_size(pend) - from)
      scan_pending(%{state | line: kind, pend: rest, lead: @scan_context})
    end
  end

  defp scan_pending(state), do: {:cont, state}

  # The last line, when the output does not end with a newline.
  defp scan_line_end(%{pend: ""}), do: nil
  defp scan_line_end(%{line: line, pend: pend, lead: lead}), do: scan_line(line, pend, lead)

  defp scan_line(line, text, lead) do
    case line_kind(line, text) do
      :added -> scan_text_kind(text, lead)
      :skipped -> :skipped
      :other -> nil
    end
  end

  # An added line, not a file header; git's own warning that it did not render a merge (never a
  # diff line, which starts with +, -, a space or @).
  defp line_kind(:fresh, "+++" <> _), do: :other
  defp line_kind(:fresh, "+" <> _), do: :added
  defp line_kind(:fresh, "diff: warning: Skipping remerge-diff" <> _), do: :skipped
  defp line_kind(:fresh, _), do: :other
  defp line_kind(known, _text), do: known

  # Matched from `lead` on: the bytes before it are seen by a lookbehind, never matched.
  defp scan_text_kind(text, lead) do
    Enum.find_value(@secret_patterns, fn {re, kind} ->
      if Regex.run(re, text, offset: lead, capture: :none), do: kind
    end)
  end

  defp git(workspace, args) do
    # Shell kills the git process group at the deadline; timeout remains distinct from git failure.
    runner =
      Application.get_env(
        :lcars_fleet,
        :workflow_deliverable_gate_git_runner,
        &Shell.git/2
      )

    case runner.(@hooks_off ++ ["-C", workspace] ++ args, timeout_ms: @git_timeout_ms) do
      {:ok, {out, code}} -> {out, code}
      {:error, {:timeout, ms}} -> {"git timeout (#{ms}ms)", 124}
      {:error, {:exit, reason}} -> {"git exec error: #{inspect(reason)}", 125}
      # Preserve future Shell errors as hard git failures.
      {:error, reason} -> {"git shell error: #{inspect(reason)}", 125}
    end
  end

  # First matching pattern in declaration order, with its kind rather than the matched secret.
  defp refuse_secret(texte, ou) do
    case Enum.find_value(@secret_patterns, &matched_secret_kind(&1, texte)) do
      nil -> :ok
      kind -> {:error, {:secret_detected, kind, ou}}
    end
  end

  # Governance rejection precedes the secret-filename blacklist so the diagnostic names that rule.
  defp forbidden_file(files, off_limits) do
    cond do
      f = Enum.find(files, &forbidden_governance_path?/1) ->
        {:error, {:forbidden_path_in_diff, f}}

      f = Enum.find(files, &off_limits?(&1, off_limits)) ->
        {:error, {:off_limits_path, f}}

      f = Enum.find(files, &Regex.match?(@secret_file_re, &1)) ->
        {:error, {:secret_detected, "blacklisted_file", f}}

      true ->
        :ok
    end
  end

  # A held path covers itself and what lies under it, compared as git lists it (case included).
  defp off_limits?(path, off_limits),
    do: Enum.any?(off_limits, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  defp matched_secret_kind({re, kind}, texte), do: if(Regex.match?(re, texte), do: kind)

  # Chunks without the expected separator are ignored, not reported as missing trailers.
  defp uncovered_sha(chunk, needle) do
    case String.split(chunk, <<0x1F>>, parts: 2) do
      [sha, values] ->
        couvert? =
          values
          |> String.split("\n", trim: true)
          |> Enum.any?(&(String.trim(&1) == needle))

        if couvert?, do: [], else: [String.trim(sha)]

      _ ->
        []
    end
  end

  # Synthetic rc 124 denotes timeout; all other nonzero codes are git errors.
  defp classify_git_error(out, 124), do: {:git_timeout, String.trim(out)}
  defp classify_git_error(out, _rc), do: {:git_error, String.trim(out)}
end
