defmodule Fleet.MCP.PodTools.Delegation.Console do
  @moduledoc """
  The human's console, for the fleet operator (`:onboarder`, starfleet): `lcars <args>` run on the
  host by the runtime — as the human the BEAM runs as, with their forge pool, their `gh`/`glab`
  authentication and their `~/.lcars` — never reimplemented here. The token never enters the pod:
  the command runs outside it.

  What stays the human's alone. `admiral` (the only door to an unsandboxed pod), `attach` (a
  terminal for a human to sit in), `tool` (the installer's internal doors: `tool verify <root>`
  renders a catalogue tree's templates — code, run as the human — and a pod can lay a tree of its
  choice where the host reads it), and any `--from <tree>` (`project adopt-system --from`: a tree
  the pod names). And the human's auth, publication links and sendings: of `publish` only `list`
  and `status` run here, of `forge` only `list` and `status`; `contribute run` and `contribute
  envoyer` never — `--admettre` and `--admissions` go with them, the pod would clear its own
  refusal. A publication or a send has one door, the MCP tool (`project_publish`, for a send
  `project_contribute`, the architect's), whose worker calls `run_cli/2`: unguarded on purpose.

  The CORRESPONDENTS of a project are the operator's to link (captain, 2026-11-09: « seule la
  config de gh/glab reste au terminal », the link is starfleet's « avec le système qui veille à ce
  que ça soit correct »): `contribute link`, `contribute unlink` run here as gestures, `contribute
  list` as a read — the very gesture of the human's terminal, which measures the account's rights
  on the target and writes a file of ours, nothing at the third party. The pod is named to it as
  the one who linked (`LCARS_CONTRIBUTE_REQUESTER`); the public identity stays the account's, no
  argument sets it. The architect launches the sends (`project_contribute`), the captain approves
  each one in its sas.

  `lcars gh …` and `lcars glab …` run what is LISTED here and nothing else (`@cli_reads`, a list
  of what is allowed: a list of refusals never ends, and let `gh api graphql`, `-f` and `gh repo
  deploy-key add` through). Reads:

    * `gh`: `repo view|list`, `pr list|view|status|checks|diff`, `issue list|view|status`,
      `run list|view`, `release list|view`, `workflow list|view`, `label list`,
      `search code|commits|issues|prs|repos`, `status`;
    * `glab`: `mr list|view|diff`, `issue list|view`, `repo view`, `release list|view`, `ci list`;
    * both: `api <endpoint>` with `--paginate`, `--include`/`-i`, plus `--jq`/`-q` and
      `--template`/`-t` for `gh`, `--hostname` for `glab`; `help`, `version`, `--help`, `--version`.

  A read stays a read and stays on the listed hosts (`@cli_hosts`), so a read also refuses, because
  each of these was measured or read in the CLIs: any other option of `api` (a field, a body, a
  method, a header: `glab api`'s and `gh api`'s POST needs no `-X`), `graphql`; an endpoint that is
  an absolute URL (`glab api http://elsewhere/x` hands `GITLAB_TOKEN` to `elsewhere`) or that serves
  a secret's value (`variables`, `triggers`, a token's segment: a safety net, not the boundary); a
  `--jq` that names `env` (gojq reads the BEAM's environment: `--jq '$ENV.GH_TOKEN'` prints it), and
  any `--jq` outside `gh api`; a host other than the listed ones, by `--hostname`, `--repo` or a
  URL; `--web` (a browser opened on the human's machine).

  One gesture: `gh repo edit <repository>` with `--description`, `--homepage`, `--add-topic`,
  `--remove-topic` — what a repository shows of itself, no other option.

  The console's READS (`list`, `catalogue list|verify`, `forge list|status`, `publish list|status`,
  `project reconcile [check]`, `project adopt-system --check`, `help`, what `gh` and `glab` list as
  reads) run freely. Its GESTURES need a `reason` — logged with the command — and are refused while
  the operator holds a fleet work item (`:console_gesture_during_work_item`): a work item carries
  text other agents wrote, and the human's console answers the human, not a ticket.

  The command reads nothing on its standard input (`Fleet.Credentials.Shell`): a verb that would
  prompt fails instead of waiting. Its exit code and the end of its output are returned as they
  are — a refusal of the console is an answer, not an error of this tool.
  """

  alias Fleet.MCP.PodTools.Delegation.Gate

  require Logger

  @timeout_ms 900_000
  @max_output_bytes 2_000_000
  @tail_lines 400

  # What of `contribute` is the operator's: its correspondents. A send is the architect's tool.
  @contribute_doors ~w(link unlink list ls)

  @doc """
  Runs `lcars <args>` for the fleet operator. `{:ok, %{"exit" => code, "output" => tail}}`, or a
  refusal: not the operator (`:forbidden_not_onboarder`), a verb that is the human's alone
  (`{:console_verb_reserved, verb}`), a gesture without `reason` (`:reason_required`) or during a
  work item.
  """
  @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
  def run(args, state) do
    with {:ok, role} <- Gate.require_onboarder(state),
         {:ok, argv} <- argv(Map.get(args, "args")),
         :ok <- not_reserved(argv),
         kind = kind(argv),
         {:ok, reason} <- reason_for(kind, Map.get(args, "reason")),
         :ok <- no_work_item(kind, state) do
      log(role, kind, argv, reason)
      execute(argv, requester_env(argv, state))
    end
  end

  defp argv([_ | _] = argv) do
    if Enum.all?(argv, &(is_binary(&1) and not String.contains?(&1, <<0>>))),
      do: {:ok, argv},
      else: {:error, {:invalid_arguments, "args: a list of strings"}}
  end

  defp argv(_),
    do: {:error, {:invalid_arguments, "args: the console's words, e.g. [\"publish\", \"list\"]"}}

  defp not_reserved([verb | _]) when verb in ["admiral", "attach", "tool"], do: reserved(verb)

  defp not_reserved([cli | rest]) when cli in ["gh", "glab"], do: cli_allowed(cli, rest)

  defp not_reserved(["publish", sub | _] = argv) when sub in ["list", "status"], do: no_from(argv)

  defp not_reserved(["forge", sub | _] = argv) when sub in ["list", "ls", "status"],
    do: no_from(argv)

  defp not_reserved(["contribute", sub | _] = argv) when sub in @contribute_doors,
    do: no_admission(argv)

  defp not_reserved([verb | rest]) when verb in ["publish", "contribute", "forge"],
    do: reserved(Enum.join([verb | Enum.take(rest, 1)], " "))

  defp not_reserved(argv), do: no_from(argv)

  # Not options of these verbs: the CLI would refuse them too. Named here, the refusal stays the
  # console's whatever the CLI becomes.
  defp no_admission(argv) do
    if Enum.any?(argv, &String.starts_with?(&1, ["--admettre", "--admissions"])),
      do: reserved("contribute --admettre"),
      else: no_from(argv)
  end

  defp no_from(argv) do
    if Enum.any?(argv, &(&1 == "--from" or String.starts_with?(&1, "--from="))),
      do: reserved("--from"),
      else: :ok
  end

  defp reserved(what), do: {:error, {:console_verb_reserved, what}}

  @cli_reads %{
    "gh" => %{
      "repo" => ~w(view list),
      "pr" => ~w(list view status checks diff),
      "issue" => ~w(list view status),
      "run" => ~w(list view),
      "release" => ~w(list view),
      "workflow" => ~w(list view),
      "label" => ~w(list),
      "search" => ~w(code commits issues prs repos)
    },
    "glab" => %{
      "mr" => ~w(list view diff),
      "issue" => ~w(list view),
      "repo" => ~w(view),
      "release" => ~w(list view),
      "ci" => ~w(list)
    }
  }

  # A token goes where the CLI is told to send it: `GITLAB_TOKEN` follows any host (measured on
  # glab 1.53), and a host reached from here is a way out of the pod's egress.
  @cli_hosts %{"gh" => ~w(github.com), "glab" => ~w(gitlab.com gitlab.ostserver.fr)}

  @api_valued %{"gh" => ~w(--jq -q --template -t), "glab" => ~w(--hostname)}
  @api_plain ~w(--paginate --include -i)

  # GET answers with the value itself on these: CI variables and trigger tokens. A net under the
  # list, not the boundary: `projects/X` also carries `runners_token` to a maintainer.
  @api_secret_segments ~w(
    variables secrets triggers access_tokens personal_access_tokens deploy_tokens
  )

  @gh_edit_options ~w(--description --homepage --add-topic --remove-topic)

  defp cli_allowed("gh", ["repo", "edit" | args]), do: repo_edit_allowed(args)
  defp cli_allowed(cli, ["api" | args]), do: api_allowed(cli, args)

  defp cli_allowed(cli, argv) do
    cond do
      not listed_read?(cli, argv) -> reserved(Enum.join([cli | Enum.take(argv, 2)], " "))
      opens_browser?(argv) -> reserved(cli <> " --web")
      Enum.any?(argv, &(&1 =~ ~r/^(--jq|-[a-zA-Z]*q)/)) -> reserved(cli <> " --jq")
      foreign = foreign_word(cli, argv) -> reserved(cli <> " " <> foreign)
      true -> :ok
    end
  end

  defp listed_read?(_cli, [flag]) when flag in ["--help", "--version"], do: true
  defp listed_read?(_cli, [word | _]) when word in ["help", "version"], do: true
  defp listed_read?("gh", ["status" | _]), do: true

  defp listed_read?(cli, [top, sub | _]) do
    @cli_reads |> Map.fetch!(cli) |> Map.get(top, []) |> Enum.member?(sub)
  end

  defp listed_read?(_cli, _argv), do: false

  # `gh run list -w` names a workflow; everywhere else `-w` is `--web`.
  defp opens_browser?(["run", "list" | _]), do: false
  defp opens_browser?(argv), do: Enum.any?(argv, &(&1 =~ ~r/^(--web|-[a-zA-Z]*w)/))

  # `gh search` has no host to name, and its query is free text.
  defp foreign_word(_cli, ["search" | _]), do: nil
  defp foreign_word(cli, argv), do: Enum.find(argv, &foreign_host?(cli, &1))

  defp foreign_host?(cli, word) do
    case named_host(word) do
      nil -> false
      host -> not listed_host?(cli, host)
    end
  end

  defp listed_host?(cli, host) do
    @cli_hosts |> Map.fetch!(cli) |> Enum.member?(String.downcase(to_string(host)))
  end

  # The forms both CLIs read as a host: a URL, `git@host:path`, `host/owner/repo`.
  defp named_host(word) do
    value = String.replace(word, ~r/^(--repo=|-R=?)/, "")

    cond do
      String.contains?(value, "://") -> URI.parse(value).host || value
      scp = Regex.run(~r/^(?:[^\/@\s]+@)?([^:\/\s]+):\S*\//, value) -> Enum.at(scp, 1)
      true -> dotted_owner(String.split(value, "/"))
    end
  end

  defp dotted_owner([first, _, _ | _]), do: if(String.contains?(first, "."), do: first)
  defp dotted_owner(_segments), do: nil

  defp repo_edit_allowed(args) do
    case options(args, @gh_edit_options, []) do
      {:ok, [repo], _values} ->
        if foreign_host?("gh", repo), do: reserved("gh repo edit " <> repo), else: :ok

      {:ok, _positional, _values} ->
        reserved("gh repo edit: exactly one repository")

      {:error, flag} ->
        reserved("gh repo edit " <> flag)
    end
  end

  defp api_allowed(cli, args) do
    case options(args, Map.fetch!(@api_valued, cli), @api_plain) do
      {:ok, [endpoint], values} -> api_read(cli, endpoint, values)
      {:ok, _positional, _values} -> reserved(cli <> " api: exactly one endpoint")
      {:error, flag} -> reserved(cli <> " api " <> flag)
    end
  end

  defp api_read(cli, endpoint, values) do
    cond do
      not readable_endpoint?(endpoint) -> reserved(cli <> " api " <> endpoint)
      Enum.any?(values, &value_refused?(cli, &1)) -> reserved(cli <> " api: option value")
      true -> :ok
    end
  end

  defp readable_endpoint?(endpoint) do
    segments = endpoint_segments(endpoint)

    not String.contains?(endpoint, "://") and segments != ["graphql"] and
      not Enum.any?(segments, &Enum.member?(@api_secret_segments, &1))
  end

  defp endpoint_segments(endpoint) do
    endpoint
    |> String.split(["?", "#"])
    |> hd()
    |> decoded()
    |> String.downcase()
    |> String.split("/", trim: true)
  end

  # `projects/group%2Frepo` is how GitLab names a project.
  defp decoded(path) do
    URI.decode(path)
  rescue
    ArgumentError -> path
  end

  defp value_refused?(_cli, {flag, query}) when flag in ["--jq", "-q"],
    do: to_string(query) =~ ~r/\benv\b/i

  defp value_refused?(cli, {"--hostname", host}), do: not listed_host?(cli, host)
  defp value_refused?(_cli, _option), do: false

  # The words as the CLIs' flag parser reads them, so a flag's value is never taken for a flag nor
  # the reverse: `valued` takes the next word (or `--x=v`, `-xv`), `plain` stands alone, anything
  # else starting with a dash is refused — a cluster, `--`, a flag nobody listed.
  defp options(args, valued, plain), do: options(args, valued, plain, [], [])

  defp options([], _valued, _plain, positional, values),
    do: {:ok, Enum.reverse(positional), values}

  defp options([arg | rest], valued, plain, positional, values) do
    cond do
      not String.starts_with?(arg, "-") ->
        options(rest, valued, plain, [arg | positional], values)

      Enum.member?(plain, arg) ->
        options(rest, valued, plain, positional, values)

      Enum.member?(valued, arg) ->
        {value, rest} = List.pop_at(rest, 0)
        options(rest, valued, plain, positional, [{arg, value} | values])

      joined = joined_value(arg, valued) ->
        options(rest, valued, plain, positional, [joined | values])

      true ->
        {:error, arg}
    end
  end

  defp joined_value(arg, valued) do
    Enum.find_value(valued, fn
      "--" <> _ = flag ->
        case String.split(arg, "=", parts: 2) do
          [^flag, value] -> {flag, value}
          _ -> nil
        end

      flag ->
        if String.starts_with?(arg, flag), do: {flag, String.replace_prefix(arg, flag, "")}
    end)
  end

  # What only reads. Anything not named here is a gesture: the safe direction.
  defp kind(["list" | _]), do: :read
  defp kind(["ls" | _]), do: :read
  defp kind(["help" | _]), do: :read

  # `not_reserved/1` let through of these only the listed reads and this one gesture.
  defp kind(["gh", "repo", "edit" | _]), do: :gesture
  defp kind([cli | _]) when cli in ["gh", "glab"], do: :read
  defp kind(["catalogue", sub | _]) when sub in ["list", "verify"], do: :read
  defp kind(["forge", sub | _]) when sub in ["list", "ls", "status"], do: :read
  defp kind(["publish", sub | _]) when sub in ["list", "status"], do: :read
  defp kind(["contribute", sub | _]) when sub in ["list", "ls"], do: :read
  defp kind(["project", "reconcile"]), do: :read
  defp kind(["project", "reconcile", "check"]), do: :read

  defp kind(["project", "adopt-system" | rest]),
    do: if("--check" in rest, do: :read, else: :gesture)

  defp kind(_argv), do: :gesture

  defp reason_for(:read, _reason), do: {:ok, nil}

  defp reason_for(:gesture, reason) when is_binary(reason) do
    if String.trim(reason) == "", do: reason_required(), else: {:ok, String.trim(reason)}
  end

  defp reason_for(:gesture, _reason), do: reason_required()

  defp reason_required,
    do:
      {:error, {:reason_required, "a console gesture says why, in one sentence: it is the trace"}}

  defp no_work_item(:read, _state), do: :ok

  defp no_work_item(:gesture, %{pod_id: pod_id}) do
    case work_status().(pod_id) do
      {:ok, :assigned} ->
        {:error,
         {:console_gesture_during_work_item,
          "the console answers the human: finish or submit the work item, then ask the human"}}

      _ ->
        :ok
    end
  end

  defp work_status,
    do: Application.get_env(:lcars_fleet, :mcp_console_work_status, &Fleet.TaskQueue.pod_status/1)

  defp log(role, :read, argv, _reason),
    do: Logger.info("FleetOps: #{role} ran `lcars #{Enum.join(argv, " ")}`")

  defp log(role, :gesture, argv, reason) do
    Logger.warning(
      "FleetOps: #{role} ran the console gesture `lcars #{Enum.join(argv, " ")}` at the human's " <>
        "request — #{reason}"
    )
  end

  # The pod who links a correspondent is what the correspondent notes as `linked_by`.
  defp requester_env(["contribute" | _], %{pod_id: pod}) when is_binary(pod) and pod != "",
    do: [{"LCARS_CONTRIBUTE_REQUESTER", pod}]

  defp requester_env(_argv, _state), do: []

  defp execute(argv, env) do
    opts = [timeout_ms: @timeout_ms, max_output_bytes: @max_output_bytes]
    opts = if env == [], do: opts, else: Keyword.put(opts, :env, env)

    case runner().(argv, opts) do
      {:ok, {output, code}} ->
        lines = String.split(output, "\n")

        {:ok,
         %{"exit" => code, "output" => lines |> Enum.take(-@tail_lines) |> Enum.join("\n")}
         |> partial(length(lines) > @tail_lines)}

      # A deadline or a crash says nothing of what the command already did (a push may have
      # landed): the refusal says so, so the caller reads the state before trying again.
      {:error, reason} ->
        {:error,
         {:console_unavailable, inspect(reason),
          "the command may have acted before it stopped: read its state (publish status, " <>
            "forge, the ticket) before running it again"}}
    end
  end

  defp partial(map, true), do: Map.put(map, "partial", true)
  defp partial(map, false), do: map

  defp runner,
    do: Application.get_env(:lcars_fleet, :mcp_console_runner, &run_lcars/2)

  defp run_lcars(argv, opts), do: run_cli(argv, opts)

  @doc """
  `lcars <argv>` on the host, as the human's terminal would start it (`console_env/1`). The one
  path to the human's CLI, for the console and the `project_publish` and `project_contribute`
  workers alike, and for the sas's send (`contribute envoyer`). No guard here, on purpose: `run/2`
  guards the operator's words; the workers run `publish run`, `contribute run` and `contribute
  envoyer` for their MCP tools, which hold their own guards. `opts[:env]` adds variables of the
  caller's own (the contribution's requester) to that environment.
  """
  @spec run_cli([String.t()], keyword()) :: {:ok, {binary(), integer()}} | {:error, term()}
  def run_cli(argv, opts) do
    path = Application.get_env(:lcars_fleet, :mcp_lcars_path, "/usr/local/bin/lcars")
    {extra, opts} = Keyword.pop(opts, :env, [])
    Fleet.Credentials.Shell.run(path, argv, opts ++ [env: extra ++ console_env(System.get_env())])
  end

  # The console as the human's terminal would start it: no prompt, and none of the running
  # release's own variables — `lcars` starts release evals of its own, which would otherwise read
  # the daemon's generated configuration (`RELEASE_SYS_CONFIG`…) or its VM's paths.
  @doc false
  @spec console_env(%{String.t() => String.t()}) :: [{String.t(), String.t() | false}]
  def console_env(inherited) do
    dropped =
      for {k, _v} <- inherited, release_variable?(k), do: {k, false}

    [{"GIT_TERMINAL_PROMPT", "0"} | dropped]
  end

  defp release_variable?("RELEASE_" <> _), do: true
  defp release_variable?(k) when k in ["BINDIR", "ROOTDIR", "EMU", "PROGNAME"], do: true
  defp release_variable?(_k), do: false
end
