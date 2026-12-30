defmodule Fleet.MCP.PodTools.ProjectContribute do
  @moduledoc """
  Worker body for project_contribute tasks under Fleet.MCP.PublishTaskSupervisor. The caller
  enqueues work so the fetches, the scan and the sas do not block its tool turn.

  ONE gesture contributes, for the human and for the runtime: this worker runs
  `lcars contribute run <owner/name> --correspondant C --branche B --titre T --description-fichier
  F [--essai]`, by the console's path and environment (`Delegation.Console.run_cli/2`), the
  requesting pod in `LCARS_CONTRIBUTE_REQUESTER`. The send goes to a CORRESPONDENT of the project
  (`~/.lcars/contribute/<owner__name>/<correspondent>.json`): starfleet links it by its console
  (`lcars contribute link`, the same gesture as the human's terminal), the system measures it, the
  architect launches the send here, the captain approves it in the sas. The resolution of the
  correspondent (`resolve/2`) runs before anything is queued; every other refusal is the CLI's.

  A COMMENT on an issue or a PR/MR of a correspondent's target (`comment_request/1`, the
  `project_comment` tool) is the same gesture's other sort: `lcars contribute commenter
  <owner/name> --correspondant C --sur issue|pr --numero N --texte-fichier F [--pieces <workshop
  folder>] [--essai]` lays the text and the attachments in a sas, as the files of its head.

  A SERIES of commits (`series_request/1`, the `project_series` tool) is its third sort: `lcars
  contribute serie <owner/name> --correspondant C --lot <workshop bundle> --base B --place
  designee|neuve|fork --branche <b> --titre T --description-fichier F [--essai]` reads the series
  from a bundle of the project's published workshop, judges it, re-signs it once and lays B and
  the re-signed commits in a sas.

  A FORK of a correspondent's target (`fork_request/1`, the `project_fork` tool) is its fourth
  sort: `lcars contribute fork <owner/name> --correspondant C (--creer [--nom N] [--espace E] |
  --relier <owner/name>) [--essai]` judges the gesture and lays it in a sas, `fork.json`; on the
  captain's yes the system makes it, waits for the fork, then makes it the correspondent's push
  place.

  NOTHING LEAVES HERE. The gesture builds the commit and lays it in a sas on our forge, a pull
  request the captain reads (`Fleet.MCP.PodTools.ProjectContribute.Sas`): its outcome is
  `project_contribute.sas`, with the sas URL. The send to the third party follows the captain's
  yes, without anyone's second gesture (`Fleet.MCP.SasWarden`), and reports `done`, `failed` or
  `refused` to the same requester. The external token stays in the forge CLI's own store.

  The description travels in a private temporary file, removed after the gesture whatever its end:
  argv is visible to other processes, and the secret scan reads the text from that file. No
  argument reaches `--admettre` or `--admissions`: an agent admitting the finding on its own
  delivery would cancel the scan, so admission stays at the human's terminal.

  Reports sas/done/essai/failed through the lossy Bus, including the requester, and keeps the last
  outcome per project (`info/2`, the `contribute_info` tool, which also lists the project's sas). A
  wake carries one flattened line and a later turn can replace it: the kept outcome is where a dry run is read with its line breaks.
  Output is bounded to its first 4 kB and its last 8 kB, and a cut says so.
  """

  require Logger
  alias Fleet.EventRouter.Bus
  alias Fleet.MCP.PodTools.Delegation.Console
  alias Fleet.MCP.PodTools.ProjectContribute.Sas
  alias Fleet.MCP.PodTools.ProjectPublish

  # Wall deadline: a fetch of the code face and of the upstream, the secret scan of what changes,
  # the sas (created, pushed, its pull request). Shell.run kills the whole process-group at the
  # deadline.
  @contribute_timeout_ms 15 * 60 * 1000

  # Above the écartés and the commit, below its stat and the verdict: both ends of a dry run matter.
  @output_head_bytes 4_000
  @output_tail_bytes 8_000

  @events %{
    "sas" => :"project_contribute.sas",
    "done" => :"project_contribute.done",
    "essai" => :"project_contribute.essai",
    "failed" => :"project_contribute.failed"
  }

  @sha ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/
  @title_max_bytes 200
  @branch_max_bytes 200
  @path_max_bytes 1024
  @number_max 9_999_999_999
  # GitHub refuses a pull request body past 65536 characters.
  @description_max_bytes 64_000

  @doc """
  The contribution a tool call asks for, checked before anything is queued. Only these fields leave
  this function: a `branch` the CLI can take as a value (it judges the ref format), a one-line
  `title`, a non-empty `description`, a boolean `dry_run` — a string there would turn a requested
  dry run into a real contribution —, and the `correspondent` it names, a slug, or nil when it
  names none (`resolve/2` then takes the project's only one).
  """
  @spec request(map()) :: {:ok, map()} | {:error, term()}
  def request(args) when is_map(args) do
    branch = Map.get(args, "branch")
    title = Map.get(args, "title")
    description = Map.get(args, "description")
    dry_run = Map.get(args, "dry_run", false)
    correspondent = Map.get(args, "correspondent")

    cond do
      not valid_branch?(branch) ->
        {:error, {:invalid_branch, "a branch: no leading dash, no space, 200 bytes at most"}}

      not valid_title?(title) ->
        {:error, {:invalid_title, "a title: one line of text, 200 bytes at most"}}

      not valid_description?(description) ->
        {:error, {:invalid_description, "a description: Markdown text, 64000 bytes at most"}}

      not is_boolean(dry_run) ->
        {:error, {:invalid_dry_run, "dry_run: true or false"}}

      not (is_nil(correspondent) or correspondent_name?(correspondent)) ->
        {:error, {:invalid_correspondent, "a correspondent: a slug, [a-z][a-z0-9-], 32 at most"}}

      true ->
        {:ok,
         %{
           "branch" => branch,
           "title" => title,
           "description" => description,
           "dry_run" => dry_run,
           "correspondent" => correspondent
         }}
    end
  end

  @doc """
  The comment a tool call asks for, checked before anything is queued: `on` (`"issue"` or
  `"pr"`), `number` (a positive integer), a non-empty Markdown `text`, `attachments` — nil, or
  the path of a folder of the project's workshop, relative to its root, read as the forge holds
  it —, a boolean `dry_run`, the `correspondent` it names or nil. Its `target` is
  `<on>/<number>`, the key of its sas.
  """
  @spec comment_request(map()) :: {:ok, map()} | {:error, term()}
  def comment_request(args) when is_map(args) do
    on = Map.get(args, "on")
    number = Map.get(args, "number")
    attachments = Map.get(args, "attachments")

    checks = [
      {Enum.member?(["issue", "pr"], on), {:invalid_on, ~s(on: "issue" or "pr")}},
      {valid_number?(number),
       {:invalid_number, "number: a positive integer (the issue's or PR/MR's)"}},
      {valid_description?(Map.get(args, "text")),
       {:invalid_text, "a text: Markdown, 64000 bytes at most"}},
      {is_nil(attachments) or workshop_path?(attachments),
       {:invalid_attachments,
        "attachments: the path of a folder of your workshop, relative to its root " <>
          "(e.g. `amont/mesures`), no `..`, no absolute path"}},
      {is_boolean(Map.get(args, "dry_run", false)), {:invalid_dry_run, "dry_run: true or false"}},
      {optional_correspondent?(Map.get(args, "correspondent")),
       {:invalid_correspondent, "a correspondent: a slug, [a-z][a-z0-9-], 32 at most"}}
    ]

    case Enum.find(checks, fn {ok?, _why} -> not ok? end) do
      {_, why} ->
        {:error, why}

      nil ->
        {:ok,
         %{
           "kind" => "comment",
           "target" => "#{on}/#{number}",
           "on" => on,
           "number" => number,
           "text" => Map.get(args, "text"),
           "attachments" => attachments && String.trim_trailing(attachments, "/"),
           "dry_run" => Map.get(args, "dry_run", false),
           "correspondent" => Map.get(args, "correspondent")
         }}
    end
  end

  @places %{"designated" => "designee", "new" => "neuve", "fork" => "fork"}

  @doc """
  The series a tool call asks for, checked before anything is queued: `bundle` — the path of a git
  bundle in the project's workshop, relative to its root, read as the forge holds it —, `base` —
  B, the full sha of the target's commit the series is posed on —, `place` (`"designated"`, a
  branch a maintainer opened at the target; `"new"`, a new branch at the target; `"fork"`, a new
  branch in the correspondent's fork), `branch`, a one-line `title`, a non-empty `description`, a
  boolean `dry_run`, the `correspondent` it names or nil. Its `target` is its branch, the key of
  its sas; its `place` leaves here in the CLI's words (`designee`, `neuve`, `fork`).
  """
  @spec series_request(map()) :: {:ok, map()} | {:error, term()}
  def series_request(args) when is_map(args) do
    bundle = Map.get(args, "bundle")
    branch = Map.get(args, "branch")

    checks = [
      {workshop_path?(bundle),
       {:invalid_bundle,
        "bundle: the path of a git bundle in your workshop, relative to its root " <>
          "(e.g. `amont/258/serie.bundle`), no `..`, no absolute path"}},
      {is_binary(Map.get(args, "base")) and Regex.match?(@sha, Map.get(args, "base")),
       {:invalid_base, "base: the full sha (40 or 64 hex) of the target's commit B"}},
      {Map.has_key?(@places, Map.get(args, "place")),
       {:invalid_place, ~s(place: "designated", "new" or "fork")}},
      {valid_branch?(branch),
       {:invalid_branch, "a branch: no leading dash, no space, 200 bytes at most"}},
      {valid_title?(Map.get(args, "title")),
       {:invalid_title, "a title: one line of text, 200 bytes at most"}},
      {valid_description?(Map.get(args, "description")),
       {:invalid_description, "a description: Markdown text, 64000 bytes at most"}},
      {is_boolean(Map.get(args, "dry_run", false)), {:invalid_dry_run, "dry_run: true or false"}},
      {optional_correspondent?(Map.get(args, "correspondent")),
       {:invalid_correspondent, "a correspondent: a slug, [a-z][a-z0-9-], 32 at most"}}
    ]

    case Enum.find(checks, fn {ok?, _why} -> not ok? end) do
      {_, why} ->
        {:error, why}

      nil ->
        {:ok,
         %{
           "kind" => "series",
           "target" => branch,
           "branch" => branch,
           "bundle" => String.trim_trailing(bundle, "/"),
           "base" => Map.get(args, "base"),
           "place" => Map.fetch!(@places, Map.get(args, "place")),
           "title" => Map.get(args, "title"),
           "description" => Map.get(args, "description"),
           "dry_run" => Map.get(args, "dry_run", false),
           "correspondent" => Map.get(args, "correspondent")
         }}
    end
  end

  @gestures %{"create" => "creer", "link" => "relier"}
  # A segment of a repository path, as `lcars contribute fork` judges it.
  @fork_name ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,99}\z/
  @namespace ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,99}(\/[A-Za-z0-9_][A-Za-z0-9._-]{0,99})*\z/
  @repo_name ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,99}(\/[A-Za-z0-9_][A-Za-z0-9._-]{0,99})+\z/

  @doc """
  The fork a tool call asks for, checked before anything is queued: `gesture` — `"create"`, the
  fork of the correspondent's target, with an optional `fork_name` and `namespace` (by default
  the account's personal namespace and the target's name), or `"link"`, an existing `copy`
  (`<owner>/<name>`) linked as a fork, GitLab only —, a boolean `dry_run`, the `correspondent` it
  names or nil. Its gesture leaves here in the CLI's words (`creer`, `relier`); its `target`, the
  key of its sas, is the copy, or the fork named when both its namespace and its name are given —
  else the CLI resolves it.
  """
  @spec fork_request(map()) :: {:ok, map()} | {:error, term()}
  def fork_request(args) when is_map(args) do
    gesture = Map.get(args, "gesture")
    name = Map.get(args, "fork_name")
    namespace = Map.get(args, "namespace")
    copy = Map.get(args, "copy")
    create? = gesture == "create"

    checks = [
      {Map.has_key?(@gestures, gesture), {:invalid_gesture, ~s(gesture: "create" or "link")}},
      {is_nil(name) or (create? and matches?(@fork_name, name)),
       {:invalid_fork_name, "fork_name: a repository name, with gesture \"create\" only"}},
      {is_nil(namespace) or (create? and matches?(@namespace, namespace)),
       {:invalid_namespace,
        "namespace: an account, an organization or a group, with gesture \"create\" only"}},
      {if(gesture == "link", do: matches?(@repo_name, copy), else: is_nil(copy)),
       {:invalid_copy, ~s(copy: the <owner>/<name> to link, with gesture "link" only)}},
      {is_boolean(Map.get(args, "dry_run", false)), {:invalid_dry_run, "dry_run: true or false"}},
      {optional_correspondent?(Map.get(args, "correspondent")),
       {:invalid_correspondent, "a correspondent: a slug, [a-z][a-z0-9-], 32 at most"}}
    ]

    case Enum.find(checks, fn {ok?, _why} -> not ok? end) do
      {_, why} ->
        {:error, why}

      nil ->
        {:ok,
         %{
           "kind" => "fork",
           "gesture" => Map.fetch!(@gestures, gesture),
           "target" => fork_target(copy, namespace, name),
           "fork_name" => name,
           "namespace" => namespace,
           "copy" => copy,
           "dry_run" => Map.get(args, "dry_run", false),
           "correspondent" => Map.get(args, "correspondent")
         }}
    end
  end

  defp fork_target(copy, _namespace, _name) when is_binary(copy), do: copy

  defp fork_target(nil, namespace, name) when is_binary(namespace) and is_binary(name),
    do: "#{namespace}/#{name}"

  defp fork_target(_copy, _namespace, _name), do: nil

  defp matches?(regex, value), do: is_binary(value) and Regex.match?(regex, value)

  defp optional_correspondent?(name), do: is_nil(name) or correspondent_name?(name)

  defp valid_number?(n), do: is_integer(n) and n >= 1 and n <= @number_max

  # Enum.member?/2 and comparisons, never `in` joined by `and` (otp#11524, as `ReadyRoom`).
  @not_a_segment ["", ".", ".."]

  defp workshop_path?(path) do
    trimmed = if is_binary(path), do: String.trim_trailing(path, "/"), else: nil

    is_binary(trimmed) and byte_size(trimmed) >= 1 and byte_size(trimmed) <= @path_max_bytes and
      String.valid?(trimmed) and not String.starts_with?(trimmed, "/") and
      not Enum.any?(String.split(trimmed, "/"), &Enum.member?(@not_a_segment, &1)) and
      not String.match?(trimmed, ~r/[\x00-\x1f\x7f]/)
  end

  defp valid_branch?(branch) do
    is_binary(branch) and byte_size(branch) in 1..@branch_max_bytes and
      not String.starts_with?(branch, "-") and not String.match?(branch, ~r/[\s\x00-\x1f\x7f]/)
  end

  defp valid_title?(title) do
    is_binary(title) and String.trim(title) != "" and byte_size(title) <= @title_max_bytes and
      not String.match?(title, ~r/[\x00-\x1f\x7f]/)
  end

  defp valid_description?(description) do
    is_binary(description) and String.trim(description) != "" and
      byte_size(description) <= @description_max_bytes
  end

  defp correspondent_name?(name),
    do: is_binary(name) and Regex.match?(~r/\A[a-z][a-z0-9-]{0,31}\z/, name)

  @doc """
  The correspondent a send goes to, resolved before any work is queued: the one named, which must
  be one of the project's; or, none named, the project's only one. Refused: a project without
  correspondent (`:not_linked`, naming the gesture starfleet makes), one with several and none
  named (`:correspondent_required`, listing them: the omission would choose a destination in the
  launcher's place), a name it does not have (`:unknown_correspondent`, listing them). An
  unreadable correspondent is left to the CLI, which names it.
  """
  @spec resolve(String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def resolve(repo, name) when is_binary(repo) do
    case {correspondents(repo), name} do
      {[], _} ->
        {:error,
         {:not_linked,
          "#{repo} has no correspondent: starfleet links it, at the human's word " <>
            "(`lcars contribute link #{repo} <correspondent> --cible <url>`, the same gesture " <>
            "as the human's terminal) — ask the human, who asks starfleet"}}

      {[only], nil} ->
        {:ok, only}

      {names, nil} ->
        {:error,
         {:correspondent_required,
          "#{repo} has #{length(names)} correspondents (#{Enum.join(names, ", ")}): name the " <>
            "one this send goes to (`correspondent`)"}}

      {names, name} ->
        known(name, names, repo)
    end
  end

  defp known(name, names, repo) do
    if name in names do
      {:ok, name}
    else
      {:error,
       {:unknown_correspondent,
        "#{name} is not a correspondent of #{repo}; its correspondents: #{Enum.join(names, ", ")}"}}
    end
  end

  @doc "The names of a project's correspondents, sorted: one file each, as `lcars` writes them."
  @spec correspondents(String.t()) :: [String.t()]
  def correspondents(repo) when is_binary(repo) do
    case File.ls(correspondents_dir(repo)) do
      {:ok, files} ->
        for f <- Enum.sort(files),
            Path.extname(f) == ".json",
            name = Path.rootname(f),
            correspondent_name?(name),
            do: name

      {:error, _} ->
        []
    end
  end

  @doc """
  Runs a contribution or its dry run and reports the outcome through the Bus, returning :ok on
  handled paths. Rescues exceptions.
  """
  @spec run(String.t(), String.t() | nil, map()) :: :ok
  def run(repo, requester, %{} = request) when is_binary(repo) do
    case gesture(repo, requester, request) do
      {:ok, out} -> report_success(repo, requester, request, clean(out))
      {:exit, _code, out} -> report_refusal(repo, requester, request, clean(out))
      {:error, reason} -> report_error(repo, requester, request, reason)
    end
  rescue
    e -> report_error(repo, requester, request, {:raised, Exception.message(e)})
  end

  defp report_success(repo, requester, %{"dry_run" => true} = request, out) do
    Logger.info("ProjectContribute: #{repo} dry run done")
    report(repo, requester, request, "essai", %{"output" => bound(out)})
  end

  defp report_success(repo, requester, request, out) do
    last_line = out |> String.split("\n", trim: true) |> List.last() |> to_string()

    case Regex.run(~r{->\s*(https?://\S+)\s*\z}, last_line) do
      # The sas's pull request: nothing has left yet, the captain reads it.
      [_, url] ->
        Logger.info("ProjectContribute: #{repo} sas -> #{url}")
        report(repo, requester, request, "sas", %{"url" => url})

      # Nothing to contribute: a success the CLI words on its last line, without url.
      nil ->
        Logger.info("ProjectContribute: #{repo} done without url — #{last_line}")
        report(repo, requester, request, "done", %{"url" => "", "detail" => bound(last_line)})
    end
  end

  defp report_refusal(repo, requester, request, out) do
    detail = cause_first(out)
    Logger.warning("ProjectContribute: #{repo} REFUSED — #{detail}")

    report(repo, requester, request, "failed", %{
      "reason" => "contribute_exit",
      "reason_detail" => detail
    })
  end

  defp report_error(repo, requester, request, reason) do
    {cat, detail} = Fleet.Event.reason_fields(reason)
    Logger.error("ProjectContribute: #{repo} FAILED — #{detail}")

    report(repo, requester, request, "failed", %{
      "reason" => cat,
      "reason_detail" => bound(clean(detail))
    })
  end

  # A fact of the world first: what was pushed is kept before anything tries to tell it.
  defp report(repo, requester, request, outcome, fields) do
    fields =
      fields
      |> Map.merge(%{
        "repo" => repo,
        "correspondent" => Map.get(request, "correspondent"),
        "branch" => Map.get(request, "branch")
      })
      # A comment says its sort and its target: it has no branch.
      |> Map.merge(Map.take(request, ["kind", "target"]))

    record_last(repo, outcome, fields)

    payload = Map.put(fields, "requester_pod_id", requester)

    _ =
      Bus.safe_emit(:mcp, Map.fetch!(@events, outcome), [payload: payload],
        context: "ProjectContribute: #{repo}"
      )

    :ok
  end

  defp gesture(repo, requester, %{"kind" => "comment"} = request) do
    with_description_file(request["text"], fn file ->
      argv =
        ["contribute", "commenter", repo] ++
          correspondent_flag(request) ++
          ["--sur", request["on"], "--numero", Integer.to_string(request["number"])] ++
          ["--texte-fichier", file] ++ pieces_flag(request) ++ essai_flag(request)

      cli(argv, requester)
    end)
  end

  defp gesture(repo, requester, %{"kind" => "series"} = request) do
    with_description_file(request["description"], fn file ->
      argv =
        ["contribute", "serie", repo] ++
          correspondent_flag(request) ++
          ["--lot", request["bundle"], "--base", request["base"]] ++
          ["--place", request["place"], "--branche", request["branch"]] ++
          ["--titre", request["title"], "--description-fichier", file] ++ essai_flag(request)

      cli(argv, requester)
    end)
  end

  defp gesture(repo, requester, %{"kind" => "fork"} = request) do
    argv =
      ["contribute", "fork", repo] ++
        correspondent_flag(request) ++ fork_flags(request) ++ essai_flag(request)

    cli(argv, requester)
  end

  defp gesture(repo, requester, request) do
    with_description_file(request["description"], fn file ->
      argv =
        ["contribute", "run", repo] ++
          correspondent_flag(request) ++
          ["--branche", request["branch"], "--titre", request["title"]] ++
          ["--description-fichier", file] ++ essai_flag(request)

      cli(argv, requester)
    end)
  end

  defp cli(argv, requester) do
    env = [{"LCARS_CONTRIBUTE_REQUESTER", requester_env(requester)}]

    case Console.run_cli(argv, timeout_ms: @contribute_timeout_ms, env: env) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {out, code}} -> {:exit, code, out}
      {:error, _} = err -> err
    end
  end

  defp fork_flags(%{"gesture" => "relier", "copy" => copy}), do: ["--relier", copy]

  defp fork_flags(request) do
    named =
      Enum.flat_map([{"fork_name", "--nom"}, {"namespace", "--espace"}], fn {key, flag} ->
        if is_binary(request[key]), do: [flag, request[key]], else: []
      end)

    ["--creer" | named]
  end

  defp pieces_flag(%{"attachments" => path}) when is_binary(path), do: ["--pieces", path]
  defp pieces_flag(_request), do: []

  defp requester_env(pod) when is_binary(pod) and pod != "", do: pod
  defp requester_env(_pod), do: "terminal"

  defp correspondent_flag(%{"correspondent" => name}) when is_binary(name),
    do: ["--correspondant", name]

  defp correspondent_flag(_request), do: []

  defp essai_flag(%{"dry_run" => true}), do: ["--essai"]
  defp essai_flag(_request), do: []

  # An unguessable directory created by this call and closed before the text enters it: `File.mkdir`
  # fails on a name someone else holds under the shared tmp, it does not reuse it.
  defp with_description_file(description, fun) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    dir = Path.join(System.tmp_dir!(), "lcars-contribute-" <> suffix)
    file = Path.join(dir, "description.md")

    case File.mkdir(dir) do
      :ok ->
        try do
          with :ok <- File.chmod(dir, 0o700),
               :ok <- File.write(file, description),
               :ok <- File.chmod(file, 0o600) do
            fun.(file)
          else
            {:error, why} -> {:error, {:description_file, why}}
          end
        after
          File.rm_rf(dir)
        end

      {:error, why} ->
        {:error, {:description_file, why}}
    end
  end

  # The cause on the first line, tidied of the CLI's own prefix, then what it judged above it (the
  # scan's findings, the conflicting paths, git's own words). An output that names no cause travels
  # as it is: the failure never loses what was said. The sas's send reads its outcome the same way.
  @doc false
  @spec cause_first(String.t()) :: String.t()
  def cause_first(out) do
    lines = String.split(out, "\n", trim: true)

    ordered =
      case lines |> Enum.reverse() |> Enum.find(&String.match?(&1, ~r/contribute [\w-]+: /)) do
        nil -> lines
        cause -> [String.replace_prefix(cause, "lcars: ", "") | List.delete(lines, cause)]
      end

    ordered |> Enum.join("\n") |> bound()
  end

  # The CLI's bytes are not promised UTF-8: an event, a wake and a JSON file need text.
  @doc false
  @spec clean(String.t()) :: String.t()
  def clean(text), do: String.replace_invalid(text, "?")

  # A cut can fall inside a character: its two sides drop the broken bytes.
  @doc false
  @spec bound(String.t()) :: String.t()
  def bound(text) when byte_size(text) <= @output_head_bytes + @output_tail_bytes, do: text

  def bound(text) do
    size = byte_size(text)
    head = binary_part(text, 0, @output_head_bytes)
    tail = binary_part(text, size - @output_tail_bytes, @output_tail_bytes)
    cut = size - @output_head_bytes - @output_tail_bytes

    String.replace_invalid(head, "") <>
      "\n[… sortie tronquée : #{cut} octets retirés ici …]\n" <>
      String.replace_invalid(tail, "")
  end

  # Beside the correspondents, the human's alone (0700), in a hidden directory their listing does not see.
  # A write that fails is logged, never raised: what was pushed must not read as failed for it.
  defp record_last(repo, outcome, fields) do
    path = last_path(repo)
    dir = Path.dirname(path)
    stamp = %{"outcome" => outcome, "at" => DateTime.to_iso8601(DateTime.utc_now())}

    with {:ok, json} <- Jason.encode(Map.merge(fields, stamp)),
         :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(Path.dirname(dir), 0o700),
         :ok <- File.chmod(dir, 0o700),
         :ok <- File.write(path <> ".tmp", json),
         :ok <- File.chmod(path <> ".tmp", 0o600),
         :ok <- File.rename(path <> ".tmp", path) do
      :ok
    else
      {:error, why} ->
        Logger.warning("ProjectContribute: #{repo} outcome NOT recorded (#{inspect(why)})")
    end
  end

  defp contribute_dir, do: Path.join([System.user_home!(), ".lcars", "contribute"])

  # `lcars` names the directory the same way (`_contrib_projet_dir`).
  defp correspondents_dir(repo),
    do: Path.join(contribute_dir(), ProjectPublish.binding_key(repo))

  @doc "Where `run/3` keeps a project's last contribution outcome."
  @spec last_path(String.t()) :: Path.t()
  def last_path(repo) when is_binary(repo),
    do: Path.join([contribute_dir(), ".last", ProjectPublish.binding_key(repo) <> ".json"])

  @doc """
  What `contribute_info` answers about a project: its correspondents as `lcars contribute link`
  wrote them (each one's name, forge and host, target, base, push place, public identity, the
  capabilities measured with the date of the measure, who linked it and when, who set its push
  place and when once a fork was sent through the sas — no secret lives there), the last outcome kept by `run/3`, and its sas (`Sas.info/2`: each one in place with its
  correspondent, its state and the captain's words, and the trace's last lines). `"linked"` says
  whether it has any; an unreadable correspondent is said, never skipped. `opts` reach
  `Sas.info/2`.
  """
  @spec info(String.t(), keyword()) :: map()
  def info(repo, opts \\ []) when is_binary(repo) do
    correspondents = Enum.map(correspondents(repo), &read_correspondent(repo, &1))

    %{
      "repo" => repo,
      "linked" => correspondents != [],
      "correspondents" => correspondents,
      "last" => read_last(repo),
      "sas" => Sas.info(repo, opts)
    }
  end

  defp read_correspondent(repo, name) do
    path = Path.join(correspondents_dir(repo), name <> ".json")

    with {:ok, raw} <- File.read(path),
         {:ok, %{} = c} <- Jason.decode(raw) do
      correspondent_view(name, c)
    else
      {:error, why} when is_atom(why) -> %{"name" => name, "error" => inspect(why)}
      _ -> %{"name" => name, "error" => "unreadable"}
    end
  end

  defp correspondent_view(name, %{} = c) do
    measure = if is_map(c["measure"]), do: c["measure"], else: %{}

    %{
      "name" => name,
      "forge" => c["forge"],
      "host" => c["host"],
      "dest_host" => c["dest_host"],
      "target" => c["upstream_repo"],
      "base" => c["base"],
      "push_repo" => c["push_repo"],
      "fork" => fork_of(c["push_repo"], c["upstream_repo"]),
      "public_name" => c["public_name"],
      "public_email" => c["public_email"],
      "identity_source" => c["identity_source"],
      "capabilities" => c["capabilities"],
      "measured_at" => measure["at"],
      "measure" => Map.delete(measure, "at"),
      "linked_by" => c["linked_by"],
      "linked_at" => c["linked_at"],
      # Who set the push place, when a fork sent through the sas did: the system, for whom, when.
      "push_by" => c["push_by"],
      "push_for" => c["push_for"],
      "push_at" => c["push_at"]
    }
  end

  # The CLI writes the target itself as `push_repo` when there is no fork; names compare without
  # case.
  defp fork_of(push, target) when is_binary(push) and is_binary(target) do
    if String.downcase(push) == String.downcase(target), do: nil, else: push
  end

  defp fork_of(_push, _target), do: nil

  defp read_last(repo) do
    with {:ok, raw} <- File.read(last_path(repo)),
         {:ok, %{} = last} <- Jason.decode(raw) do
      last
    else
      _ -> nil
    end
  end
end
