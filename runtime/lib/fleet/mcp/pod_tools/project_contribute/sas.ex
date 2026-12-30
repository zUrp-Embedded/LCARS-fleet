defmodule Fleet.MCP.PodTools.ProjectContribute.Sas do
  @moduledoc """
  The sas of every send to a third party: a temporary repository of the sas org
  (`LCARS_SAS_ORG`), where a send waits for the captain's yes before it leaves. Every gesture on
  the local forge is the architect's role account's, with its ordinary token (`Client.as_role/2`,
  role `architect`): the captain cannot approve a pull request he opened (Gitea 1.26.1: 422), and
  no privileged token serves a send.

  A send has a SORT (`Fleet.MCP.PodTools.ProjectContribute.Sas.Kind`: its steps at the third
  party), a CORRESPONDENT of the project (`lcars contribute link <project> <name>`: a target on a
  forge of the human's pool, its base, its push place, the public identity) and a target. The
  contribution of code is the sort `"code"` (`Fleet.MCP.PodTools.ProjectContribute.Sas.Code`),
  whose target is the external branch; a comment on an issue or a PR/MR of the correspondent's
  target, with its attachments, is the sort `"comment"`
  (`Fleet.MCP.PodTools.ProjectContribute.Sas.Comment`), whose target is `issue/<n>` or `pr/<n>`
  and whose content is the head of the sas itself; a series of commits the project prepared on a
  base B of the correspondent's target, re-signed and pushed on a place, then its PR/MR, is the
  sort `"series"` (`Fleet.MCP.PodTools.ProjectContribute.Sas.Series`), whose target is the branch
  and whose sas carries B and the re-signed series; the fork of the correspondent's target, created
  or an existing copy linked, then the correspondent pushing into it, is the sort `"fork"`
  (`Fleet.MCP.PodTools.ProjectContribute.Sas.Fork`), whose target is the fork asked and whose head
  carries `fork.json`, the gesture. One record per (project, correspondent, sort, target), kept in the human's 0700 directory (`~/.lcars/contribute/.sas/`): two sends of the same
  sort and target to two correspondents never overwrite each other. A record written before the
  correspondents names none: it keeps its file, is read and shown, can be closed, and is never
  sent — nothing says where it would go.

  What holds for every sort:

    * the DESTINATION is frozen at the opening — the correspondent's name, host, target
      repository, push repository, base branch, public identity, as the correspondent gave them to
      the gesture —, shown to the captain by a comment of the architect's account on the sas pull
      request (its title and body are what leaves: the destination is never written there), and
      compared with the correspondent of that name before every send. A correspondent removed, or
      linked again otherwise, refuses the send: nothing leaves, the sas is kept (the content is in
      it alone), one trace line each time the finding changes; the send goes on by itself once
      the correspondent gives the frozen destination again. While the sas is open, approved or
      failing, `lcars contribute link|unlink` refuses to change that correspondent at all; the
      only write of a correspondent under a sas is the system's, at the end of a fork
      (`Fork.written_by?/2`): the correspondent then pushes into the fork, and its own sas reads
      that write as its own;
    * a FORK moves the correspondent's push place, so the frozen destination of every other sas
      aimed at it: a fork does not open while another sas, open, approved or failing, aims at that
      correspondent, and no other sas opens while a fork does (`open/2`);
    * what leaves is the HEAD of the sas the captain's decisive approval is on (`decide/3`): a
      push after the yes withdraws it. A sort may pin the head from the opening (`"code"`: J);
      once a step has left, the head is pinned for every sort;
    * a send is made of STEPS: each one is noted in the record with its result before the next
      starts, and a retry after a failure starts at the first step not noted;
    * every outcome writes ONE line of the durable trace
      (`~/.lcars/contribute/.trace/<owner__name>.jsonl`), which outlives the sas.

  Two times:

    * `open/2`, time 1 — `lcars contribute run` has built J and calls it through its release door
      (`Fleet.Application.ContributeSas`). A previous sas of the same (sort, target) is replaced
      when it holds no yes (delete, create, check: a 409 is a refusal, never a reuse), refused
      when it does.
      The repository is created empty, Actions off before the first push (and read back), then
      receives the base (what the third party has: U for a new branch, its branch head R for a
      continuation) on `base` and J on `contribution` — no branch is ever named `ops` — and the
      pull request J → base, titled and described for the third party; then the destination's
      comment.
    * `step/2`, time 2 — `Fleet.MCP.SasWarden` reads each record every minute and `decide/3`
      reads the yes. On a yes, the destination is checked, the approved head is fetched from the
      sas — J is not reproducible (`commit-tree` takes the current time), the sas holds the only
      copy — and the sort's steps run: for `"code"`, `lcars contribute envoyer` pushes J to the
      third party, then opens the external pull request with the text the sas pull request
      carries at that moment (or finds it: an open one keeps its text). The sas is then deleted.
      A failure keeps it and is retried, without a new yes, while the approved head is its head.
      A pull request closed without merge is a refusal: nothing leaves, the sas is deleted.

  A trace line carries the outcome (sent, refused, failed, destination changed), the project, the
  correspondent, the sort, the target, the frozen destination, the requester (or `terminal`), the
  head, the account that said yes or closed, the date, the steps' results and the external URL —
  with the bodies of the captain's reviews and comments, which are gone with the sas.

  ⚠ J's commit message is frozen at time 1 (the title and description given then): the captain
  sees it in the sas before saying yes. Only the external pull request's text follows his edits.

  ⚠ Not defended (captain's decision, 2026-11-10): an agent holding the captain's token could
  approve in his place; the trace would not tell. A sas nobody closes stays, without expiry, and
  `info/2` shows it.
  """

  require Logger

  alias Fleet.Credentials.ForgeAuth
  alias Fleet.Credentials.Human
  alias Fleet.Credentials.Shell
  alias Fleet.EventRouter.Bus
  alias Fleet.Forge.Client
  alias Fleet.Forge.Client.Jury
  alias Fleet.Forge.Client.Repo
  alias Fleet.Forge.Payload
  alias Fleet.MCP.PodTools.ProjectContribute
  alias Fleet.MCP.PodTools.ProjectContribute.Sas.Code
  alias Fleet.MCP.PodTools.ProjectContribute.Sas.Comment
  alias Fleet.MCP.PodTools.ProjectContribute.Sas.Fork
  alias Fleet.MCP.PodTools.ProjectContribute.Sas.Series
  alias Fleet.MCP.PodTools.ProjectPublish

  @role "architect"
  @base_branch "base"
  @contribution_branch "contribution"

  # The sorts of send; `opts[:kinds]` adds to them (tests).
  @kinds %{"code" => Code, "comment" => Comment, "series" => Series, "fork" => Fork}
  @kind_name ~r/\A[a-z][a-z0-9-]{0,31}\z/

  # The frozen destination: the correspondent's name, then its file's own keys (`lcars contribute
  # link`). `upstream_repo` is the correspondent's target.
  @destination_keys ~w(correspondent host dest_host upstream_repo push_repo base public_name
                       public_email)
  @correspondent_name ~r/\A[a-z][a-z0-9-]{0,31}\z/

  @git_timeout_ms 5 * 60 * 1000
  # A failed send is retried after 5 min, then twice as late each time, never later than 6 h.
  @retry_base_ms 5 * 60 * 1000
  @retry_max_ms 6 * 60 * 60 * 1000
  @feedback_max_bytes 4_000
  @history_lines 20

  @hex ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/

  @type opts :: keyword()

  # ── time 1 ────────────────────────────────────────────────────────────────────────────────

  @doc """
  The parameters of `open/2`, read from the release door's environment (`LCARS_SAS_*`): the
  door's evaluated expression is a constant.
  """
  # Its sort is `LCARS_SAS_KIND`, `"code"` when absent (`lcars contribute run`), `"comment"` for
  # `lcars contribute commenter`, with its target (`LCARS_SAS_TARGET`), the capabilities measured
  # at the launch (`LCARS_SAS_CAPACITES`, `name=value` words) and the workshop folder its
  # attachments were read from (`LCARS_SAS_PIECES`); `"series"` for `lcars contribute serie`, with
  # its place (`LCARS_SAS_PLACE`), the workshop bundle it was read from (`LCARS_SAS_LOT`), its
  # re-signed commits, oldest first (`LCARS_SAS_SERIE`, words) and what the launch found without
  # refusing (`LCARS_SAS_CONSTATS`, one per line); `"fork"` for `lcars contribute fork`, with its
  # gesture (`LCARS_SAS_GESTE`, `creer` or `relier`), its target the fork asked. The destination is
  # the correspondent the gesture read (`LCARS_SAS_CORRESPONDENT`, `LCARS_SAS_DEST_*`), never one
  # read again here.
  @spec params_from_env(%{optional(String.t()) => String.t()}) :: map()
  def params_from_env(env) do
    %{
      kind: blank_nil(env["LCARS_SAS_KIND"]) || "code",
      target: blank_nil(env["LCARS_SAS_TARGET"]),
      capabilities: capabilities(env["LCARS_SAS_CAPACITES"]),
      pieces: blank_nil(env["LCARS_SAS_PIECES"]),
      place: blank_nil(env["LCARS_SAS_PLACE"]),
      lot: blank_nil(env["LCARS_SAS_LOT"]),
      commits: words(env["LCARS_SAS_SERIE"]),
      findings: lines(env["LCARS_SAS_CONSTATS"]),
      gesture: blank_nil(env["LCARS_SAS_GESTE"]),
      repo: env["LCARS_SAS_REPO"],
      branch: blank_nil(env["LCARS_SAS_BRANCH"]),
      commit: env["LCARS_SAS_COMMIT"],
      source: env["LCARS_SAS_SOURCE"],
      base: env["LCARS_SAS_BASE"],
      title: env["LCARS_SAS_TITLE"],
      description_file: env["LCARS_SAS_DESCRIPTION_FILE"],
      git_dir: env["LCARS_SAS_GIT_DIR"],
      requester: env["LCARS_SAS_REQUESTER"],
      dest: env["LCARS_SAS_DEST"],
      destination: %{
        "correspondent" => env["LCARS_SAS_CORRESPONDENT"],
        "host" => env["LCARS_SAS_DEST_FORGE"],
        "dest_host" => env["LCARS_SAS_DEST_HOST"],
        "upstream_repo" => env["LCARS_SAS_DEST_UPSTREAM"],
        "push_repo" => env["LCARS_SAS_DEST_PUSH"],
        "base" => env["LCARS_SAS_DEST_BASE"],
        "public_name" => env["LCARS_SAS_DEST_NAME"],
        "public_email" => env["LCARS_SAS_DEST_EMAIL"]
      }
    }
  end

  defp blank_nil(s) when is_binary(s) and s != "", do: s
  defp blank_nil(_), do: nil

  # `comment_issue=yes attach=unknown`: what the launch measured, as the gesture wrote it.
  defp capabilities(words) when is_binary(words) and words != "" do
    for word <- String.split(words),
        [k, v] <- [String.split(word, "=", parts: 2)],
        into: %{},
        do: {k, v}
  end

  defp capabilities(_), do: nil

  defp words(text) when is_binary(text) and text != "", do: String.split(text)
  defp words(_), do: nil

  defp lines(text) when is_binary(text) and text != "", do: String.split(text, "\n", trim: true)
  defp lines(_), do: nil

  @doc """
  Time 1: replaces or refuses the previous sas of the same (project, correspondent, sort, target),
  then creates the new one and records it. `params` carry `kind` (default `"code"`), `target`
  (default the branch) and the complete `destination` (the correspondent's keys, its name under
  `"correspondent"`). `{:ok, record}`, `{:refused, why}` (a previous sas holds a yes not sent
  yet: its send is under way, a relaunch would discard it), or `{:error, why}`. Anything created
  before a failure is deleted: a sas without its record could never be sent.
  """
  @spec open(map(), opts()) :: {:ok, map()} | {:refused, String.t()} | {:error, String.t()}
  def open(%{} = params, opts) do
    with {:ok, p} <- check_params(params, opts),
         :ok <- alone(p, opts),
         {:ok, description} <- read_description(p.description_file),
         {:ok, forge} <- forge_opts(opts),
         :ok <- clear_previous(p, forge, opts),
         {:ok, full} <- create(p, forge, opts) do
      undo_on_error(fill(full, p, description, forge, opts), full, forge)
    end
  end

  defp undo_on_error({:ok, _record} = ok, _full, _forge), do: ok

  defp undo_on_error({:error, _why} = err, full, forge) do
    _ = Repo.delete_repo(full, forge)
    err
  end

  defp check_params(params, opts) do
    kind = Map.get(params, :kind) || "code"
    branch = Map.get(params, :branch)
    target = Map.get(params, :target) || branch
    correspondent = get_in(params, [:destination, "correspondent"])

    p =
      Map.merge(params, %{
        kind: kind,
        branch: branch,
        target: target,
        correspondent: correspondent
      })

    case Enum.find(send_checks(p, opts) ++ content_checks(p), fn {ok?, _why} -> not ok? end) do
      nil -> {:ok, Map.put(p, :requester, requester(Map.get(p, :requester)))}
      {_, why} -> {:error, why}
    end
  end

  # What the send is: its project, its sort, its target.
  defp send_checks(%{kind: kind, branch: branch, target: target} = p, opts) do
    [
      {is_binary(p.repo) and String.contains?(p.repo, "/"), "projet absent"},
      {known_kind?(kind, opts), "sorte d'envoi inconnue (#{inspect(kind)})"},
      {kind != "code" or present?(branch), "branche absente"},
      {kind != "code" or target == branch, "la cible d'un envoi de code est sa branche"},
      {present?(target), "cible de l'envoi absente"},
      {kind != "comment" or Comment.target?(target),
       "la cible d'un commentaire est issue/<n> ou pr/<n> (#{inspect(target)})"}
    ] ++ series_checks(p) ++ fork_checks(p)
  end

  # A fork: its target is the fork asked, its gesture one of two.
  defp fork_checks(%{kind: "fork"} = p) do
    [
      {Fork.target?(p.target), "la cible d'un fork est le fork demandé, <owner>/<nom>"},
      {Fork.gesture?(Map.get(p, :gesture)),
       "le geste d'un fork est creer ou relier (#{inspect(Map.get(p, :gesture))})"}
    ]
  end

  defp fork_checks(_p), do: []

  # A series: its target is its branch, its place one of three, its commits the re-signed series
  # that ends at the head laid in the sas.
  defp series_checks(%{kind: "series"} = p) do
    commits = Map.get(p, :commits)

    [
      {present?(p.branch) and p.target == p.branch, "la cible d'une série est sa branche"},
      {Series.place?(Map.get(p, :place)),
       "la place d'une série est designee, neuve ou fork (#{inspect(Map.get(p, :place))})"},
      {is_list(commits) and commits != [] and Enum.all?(commits, &hex?/1) and
         List.last(commits) == p.commit,
       "les commits de la série sont absents, ou ne finissent pas par sa tête"}
    ]
  end

  defp series_checks(_p), do: []

  # What it carries, and where it goes.
  defp content_checks(p) do
    [
      {correspondent?(p.correspondent), "correspondant absent ou mal nommé"},
      {Enum.all?(sources(p), &hex?/1), "J, S ou la base absents"},
      {is_binary(p.title) and String.trim(p.title) != "", "titre absent"},
      {is_binary(p.git_dir) and File.dir?(p.git_dir), "dépôt de travail absent"},
      {complete_destination?(Map.get(p, :destination)),
       "destination incomplète (#{Enum.join(@destination_keys, ", ")} attendus)"}
    ]
  end

  # A fork reads nothing of the project: it has no source.
  defp sources(%{kind: "fork"} = p), do: [p.commit, p.base]
  defp sources(p), do: [p.commit, p.source, p.base]

  # A fork moves the correspondent's push place, so the frozen destination of every other sas aimed
  # at it: no fork opens while another sas of the project aims at that correspondent, and no other
  # sas opens while a fork does. A sas sent or closed does not count; one the captain closed and
  # the warden has not read yet does, the prudent way. The previous sas of the same sort and
  # target is `clear_previous/3`'s.
  defp alone(p, opts) do
    own = record_path(p.repo, p.correspondent, p.kind, p.target, opts)

    blocking =
      for rec <- list_records(opts),
          rec["repo"] == p.repo,
          correspondent_of(rec) == p.correspondent,
          rec["state"] not in ["sent", "refused"],
          p.kind == "fork" or kind_of(rec) == "fork",
          path_of(rec, opts) != own,
          do: rec

    case blocking do
      [] -> :ok
      recs -> {:refused, not_alone(p, recs)}
    end
  end

  defp not_alone(%{kind: "fork"} = p, recs) do
    "un autre sas vise le correspondant #{p.correspondent} (#{named_sas(recs)}) — un fork change " <>
      "sa place de poussée, donc la destination figée de ce sas : aucun fork ne s'ouvre pendant " <>
      "un autre envoi. Attends son envoi, ou fais-le fermer : rien n'est créé."
  end

  defp not_alone(p, recs) do
    "un sas de fork vise le correspondant #{p.correspondent} (#{named_sas(recs)}) — il changera " <>
      "sa place de poussée : aucun autre envoi ne s'ouvre vers lui avant que ce fork soit envoyé " <>
      "ou fermé ; rien n'est créé."
  end

  defp named_sas(recs),
    do: Enum.map_join(recs, " ; ", &"#{&1["url"] || &1["sas"]}, sorte #{kind_of(&1)}")

  defp known_kind?(kind, opts),
    do: is_binary(kind) and Regex.match?(@kind_name, kind) and Map.has_key?(kinds(opts), kind)

  defp present?(s), do: is_binary(s) and s != ""

  defp complete_destination?(%{} = d),
    do: Enum.all?(@destination_keys, &present?(d[&1]))

  defp complete_destination?(_), do: false

  defp correspondent?(name), do: is_binary(name) and Regex.match?(@correspondent_name, name)

  defp hex?(s), do: is_binary(s) and Regex.match?(@hex, s)

  defp requester(pod) when is_binary(pod) and pod != "", do: pod
  defp requester(_), do: "terminal"

  defp read_description(path) when is_binary(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, why} -> {:error, "description illisible (#{inspect(why)})"}
    end
  end

  defp read_description(_), do: {:error, "description absente"}

  defp clear_previous(p, forge, opts) do
    case read_record(p.repo, p.correspondent, p.kind, p.target, opts) do
      nil -> :ok
      %{"state" => s} = rec when s in ["sent", "refused"] -> remove(rec, forge, opts)
      rec -> replace(rec, forge, opts)
    end
  end

  # A sas that holds a yes is being sent: replacing it would drop what the captain approved.
  defp replace(rec, forge, opts) do
    case observe(rec, forge, opts) do
      {:ok, {:yes, yes}, _pull, _reviews} ->
        {:refused,
         "le sas #{what(rec)} (#{rec["url"]}) est APPROUVÉ par #{yes.by} " <>
           "et pas encore envoyé — son envoi part seul, une relance l'écraserait : rien n'est " <>
           "créé. Pour envoyer autre chose, attends cet envoi ou fais fermer ce sas."}

      {:ok, _not_yes, _pull, _reviews} ->
        remove(rec, forge, opts)

      {:error, {:http, 404, _}} ->
        remove(rec, forge, opts)

      {:error, why} ->
        {:error,
         "le sas précédent #{what(rec)} est illisible (#{inspect(why)}) — " <>
           "s'il est approuvé, le remplacer jetterait le oui : rien n'est créé"}
    end
  end

  defp remove(rec, forge, opts) do
    case Repo.delete_repo(rec["sas"], forge) do
      :ok ->
        delete_record(rec, opts)

      {:error, why} ->
        {:error,
         "le sas précédent #{rec["sas"]} ne se supprime pas (#{inspect(why)}) — rien n'est créé"}
    end
  end

  defp create(p, forge, opts) do
    name = sas_name(p.repo)
    full_name = "#{org(opts)}/#{name}"

    settings = [
      org: org(opts),
      private: true,
      auto_init: false,
      default_branch: @base_branch,
      exclusive: true,
      description:
        "Sas : #{p.repo} → #{p.correspondent} (#{dest_line(p.destination)}), #{what(p)}"
    ]

    case Repo.create_repo(name, forge ++ settings) do
      {:ok, ^full_name} ->
        {:ok, full_name}

      {:ok, other} ->
        {:error, "la forge a créé #{inspect(other)}, pas #{full_name} — rien n'est ouvert"}

      {:error, :already_exists} ->
        {:error, "#{full_name} existe déjà — un sas ne se réutilise jamais : rien n'est créé"}

      {:error, why} ->
        {:error, "le sas #{full_name} ne se crée pas (#{inspect(why)})"}
    end
  end

  # The repository name: the project's, readable for the captain, made unique. Gitea allows
  # `[A-Za-z0-9_.-]`, 100 characters.
  defp sas_name(repo) do
    slug = repo |> String.replace("/", "--") |> String.replace(~r/[^A-Za-z0-9_.-]/, "-")
    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    String.slice(slug, 0, 90) <> "-" <> suffix
  end

  defp fill(full, p, description, forge, opts) do
    with :ok <- inert(full, forge),
         :ok <- push(p, full, forge, opts),
         :ok <- check_heads(full, p, forge),
         {:ok, number} <- open_pull(full, p.title, description, forge),
         :ok <- show_destination(full, number, p, forge) do
      record(full, p, number, pull_url(full, number, forge), opts)
    end
  end

  defp record(full, p, number, url, opts) do
    record = %{
      "kind" => p.kind,
      "correspondent" => p.correspondent,
      "target" => p.target,
      "repo" => p.repo,
      "branch" => p.branch,
      "dest" => Map.get(p, :dest) || dest_line(p.destination),
      "destination" => Map.take(p.destination, @destination_keys),
      "steps" => %{},
      "sas" => full,
      "pr" => number,
      "url" => url,
      "commit" => p.commit,
      "source" => p.source,
      "base" => p.base,
      "requester" => p.requester,
      "state" => "open",
      "opened_at" => now_iso(opts),
      "attempts" => 0
    }

    # What a launch saw: the capabilities it measured, the workshop folder or bundle it read, the
    # place and the commits of a series, the gesture of a fork, and what it found without refusing.
    record =
      for {key, field} <- [
            {"capabilities", :capabilities},
            {"pieces", :pieces},
            {"place", :place},
            {"lot", :lot},
            {"commits", :commits},
            {"gesture", :gesture},
            {"findings", :findings}
          ],
          v = Map.get(p, field),
          not is_nil(v),
          into: record,
          do: {key, v}

    case write_record(record, opts) do
      :ok -> {:ok, record}
      {:error, why} -> {:error, "le sas ne s'enregistre pas (#{inspect(why)}) — supprimé"}
    end
  end

  # Actions off BEFORE the first push, and read back with what makes the sas inert and private.
  defp inert(full, forge) do
    case Repo.disable_actions(full, forge) do
      {:ok, %{"has_actions" => false, "empty" => true, "private" => true}} ->
        :ok

      {:ok, answer} ->
        {:error,
         "le sas #{full} n'est pas vide et privé après sa création " <>
           "(#{inspect(Map.take(answer, ["empty", "private"]))}) — supprimé"}

      {:error, why} ->
        {:error, "Actions ne se coupe pas sur #{full} (#{inspect(why)}) — rien n'y est poussé"}
    end
  end

  defp push(p, full, forge, opts) do
    refs = [
      "#{p.base}:refs/heads/#{@base_branch}",
      "#{p.commit}:refs/heads/#{@contribution_branch}"
    ]

    args =
      ["-C", p.git_dir, "-c", "core.hooksPath=/dev/null", "-c", "push.gpgSign=false"] ++
        ["push", "--quiet", git_url(full, forge, opts) | refs]

    case git(args, forge, opts) do
      :ok -> :ok
      {:error, out} -> {:error, "la poussée dans le sas #{full} a échoué : #{out}"}
    end
  end

  defp check_heads(full, p, forge) do
    with {:ok, base} <- Repo.branch_head(full, @base_branch, forge),
         {:ok, j} <- Repo.branch_head(full, @contribution_branch, forge),
         true <- base == p.base and j == p.commit do
      :ok
    else
      false -> {:error, "le sas #{full} ne porte pas ce qui y a été poussé — supprimé"}
      {:error, why} -> {:error, "le sas #{full} est illisible après la poussée (#{inspect(why)})"}
    end
  end

  defp open_pull(full, title, description, forge) do
    opts = Keyword.put(forge, :body, description)

    case Client.open_pr(full, @contribution_branch, @base_branch, title, opts) do
      {:ok, number} when is_integer(number) -> {:ok, number}
      other -> {:error, "la PR du sas #{full} ne s'ouvre pas (#{inspect(other)})"}
    end
  end

  # The captain reads the destination on the sas pull request, in a comment of the architect's
  # account: the title and the body are what leaves, and the captain's own comments are what the
  # trace keeps of his words. Without it, the sas is not shown: it is deleted.
  defp show_destination(full, number, p, forge) do
    case Client.post_comment(full, number, destination_body(p), forge) do
      {:ok, _} -> :ok
      other -> {:error, "la destination ne se montre pas sur la PR du sas (#{inspect(other)})"}
    end
  end

  # A comment leaves from its target, under the human's account: the push place is not where it
  # goes, the capabilities measured at the launch are what the captain reads before his yes.
  defp destination_body(%{kind: "comment"} = p) do
    d = p.destination

    "**Destination figée à l'ouverture de ce sas** — l'envoi ne part que là :\n\n" <>
      "- correspondant : `#{p.correspondent}`\n" <>
      "- envoi : sorte `comment`, cible `#{p.target}` — " <>
      "#{Comment.thread(d["host"], p.target)} de #{d["upstream_repo"]}\n" <>
      "- forge : #{d["dest_host"]} (#{d["host"]})\n" <>
      "- dépôt cible : #{d["upstream_repo"]}\n" <>
      "- identité publique : `#{d["public_name"]} <#{d["public_email"]}>`, le compte de " <>
      "l'humain sur cette forge\n\n" <>
      Comment.capabilities_text(Map.get(p, :capabilities)) <>
      "Ce qui part est le contenu de la tête de ce sas (`commentaire.md`, et `pieces/` s'il y " <>
      "en a), tel que tu l'approuves — pas la description de cette PR.\n\n" <>
      "Si le correspondant `#{p.correspondent}` du projet ne donne plus exactement cette " <>
      "destination au moment de l'envoi (retiré, ou relié autrement), l'envoi est refusé : " <>
      "rien ne part, ce sas est gardé."
  end

  # A series is pushed where its place says — the target, or the correspondent's fork —: the
  # captain reads that repository and that branch, each commit (in the pull request), what the
  # launch measured and found, before his yes.
  defp destination_body(%{kind: "series"} = p) do
    d = p.destination

    "**Destination figée à l'ouverture de ce sas** — l'envoi ne part que là :\n\n" <>
      "- correspondant : `#{p.correspondent}`\n" <>
      "- envoi : sorte `series`, #{length(p.commits)} commit(s), place `#{p.place}` — " <>
      "#{Series.place_text(p.place, p.branch, d)}\n" <>
      "- poussée : #{d["dest_host"]}/#{Series.push_repository(p.place, d)}, branche " <>
      "`#{p.branch}`, une seule ref, en avance rapide, sans force\n" <>
      "- PR/MR : vers la base `#{d["base"]}` de #{d["upstream_repo"]} (#{d["dest_host"]}, " <>
      "#{d["host"]}), avec le titre et la description de cette PR au moment de l'envoi\n" <>
      "- identité publique : `#{d["public_name"]} <#{d["public_email"]}>`, auteur et " <>
      "committer de chaque commit re-signé\n" <>
      "- lot : `#{Map.get(p, :lot)}` de l'atelier publié (commit `#{p.source}`), posé sur " <>
      "`#{p.base}`\n\n" <>
      Comment.capabilities_text(Map.get(p, :capabilities)) <>
      findings_text(Map.get(p, :findings)) <>
      "Ce qui part est la série de ce sas, exactement : ces commits, leurs sha, leur ordre — " <>
      "la tête est épinglée, une poussée dans ce sas n'est pas un oui.\n\n" <>
      "Si le correspondant `#{p.correspondent}` du projet ne donne plus exactement cette " <>
      "destination au moment de l'envoi (retiré, ou relié autrement), l'envoi est refusé : " <>
      "rien ne part, ce sas est gardé."
  end

  # A fork leaves from the target, under the human's account, and changes the correspondent: the
  # captain reads the gesture, what the system writes after it, the capabilities and the findings.
  defp destination_body(%{kind: "fork"} = p) do
    d = p.destination

    "**Destination figée à l'ouverture de ce sas** — l'envoi ne part que là :\n\n" <>
      "- correspondant : `#{p.correspondent}`\n" <>
      "- envoi : sorte `fork`, geste `#{p.gesture}` — #{Fork.gesture_text(p.gesture, p.target, d)}\n" <>
      "- forge : #{d["dest_host"]} (#{d["host"]}), sous le compte de l'humain, identité publique " <>
      "`#{d["public_name"]} <#{d["public_email"]}>`\n" <>
      "- place de poussée du correspondant : aujourd'hui la cible #{d["upstream_repo"]} ; à " <>
      "l'issue de l'envoi, le système la remplace par le fork, sous le nom que la forge rend " <>
      "(pas celui demandé), remesure ses droits et ses capacités et note qui et quand — la " <>
      "seule écriture du correspondant permise sous ce sas\n\n" <>
      Comment.capabilities_text(Map.get(p, :capabilities)) <>
      findings_text(Map.get(p, :findings)) <>
      "Ce qui est exécuté est le geste que décrit `fork.json` dans la tête de ce sas, tel que tu " <>
      "l'approuves — pas la description de cette PR. Corrige-le par un commit, puis approuve la " <>
      "nouvelle tête : il est jugé de nouveau avant l'envoi. Le fork est asynchrone : l'envoi " <>
      "attend qu'il soit prêt, dans une limite bornée, et vérifie qu'il est dans le réseau de la " <>
      "cible.\n\n" <>
      "Si le correspondant `#{p.correspondent}` du projet ne donne plus exactement cette " <>
      "destination au moment de l'envoi (retiré, ou relié autrement), l'envoi est refusé : " <>
      "rien ne part, ce sas est gardé."
  end

  defp destination_body(p) do
    d = p.destination

    "**Destination figée à l'ouverture de ce sas** — l'envoi ne part que là :\n\n" <>
      "- correspondant : `#{p.correspondent}`\n" <>
      "- envoi : sorte `#{p.kind}`, cible `#{p.target}`\n" <>
      "- forge : #{d["dest_host"]} (#{d["host"]})\n" <>
      "- dépôt cible : #{d["upstream_repo"]}, base `#{d["base"]}`\n" <>
      "- dépôt de poussée : #{d["push_repo"]}\n" <>
      "- identité publique : `#{d["public_name"]} <#{d["public_email"]}>`\n\n" <>
      "Si le correspondant `#{p.correspondent}` du projet ne donne plus exactement cette " <>
      "destination au moment de l'envoi (retiré, ou relié autrement), l'envoi est refusé : " <>
      "rien ne part, ce sas est gardé."
  end

  defp findings_text([_ | _] = findings),
    do:
      "Constats du lancement (ils ne refusent pas) :\n\n" <>
        Enum.map_join(findings, "", &"- #{&1}\n") <> "\n"

  defp findings_text(_), do: ""

  defp dest_line(%{} = d), do: "#{d["dest_host"]}/#{d["push_repo"]}"
  defp dest_line(_), do: "le tiers"

  # How the captain and the trace name a send: its branch for code, its sort and target otherwise.
  defp what(%{kind: "code", branch: b}), do: "de la branche #{b}"
  defp what(%{kind: "comment", target: t}), do: "du commentaire #{t}"
  defp what(%{kind: "series", target: t}), do: "de la série #{t}"
  defp what(%{kind: "fork", target: t}), do: "du fork #{t}"
  defp what(%{kind: kind, target: t}), do: "#{kind} #{t}"

  defp what(%{} = rec),
    do: what(%{kind: kind_of(rec), target: target_of(rec), branch: rec["branch"]})

  # Built on the address the runtime reaches the forge at, never the forge's own `html_url`: that
  # one carries whatever host answered (`Fleet.Forge.Payload` keeps no reader for it).
  defp pull_url(full, number, forge) do
    base = String.trim_trailing(forge[:base_url] || configured_base_url(), "/")
    "#{base}/#{full}/pulls/#{number}"
  end

  # ── the yes ───────────────────────────────────────────────────────────────────────────────

  @doc """
  The captain's word on a sas pull request, from its answer (`get_pull`) and its reviews
  (`pull_reviews`, oldest first), for the captain's login (compared without case) and the head the
  yes must be on: `commit`, the pinned head (J for code, or the head a started send left with), or
  nil — then the head the sas carries now, whatever it is:

    * `{:refused, %{via: :closed}}` — closed without merge: a closed pull request always wins,
      approved before or not;
    * `{:refused, %{via: :merged_elsewhere | :merged_without_yes, by: login}}` — merged with
      another head than the pinned one, or by another account without the captain's approval of
      the head;
    * `{:yes, %{via: :merged | :approved, by: login, head: sha}}` — merged by the captain on that
      head; or the captain's LAST decisive review (`APPROVED` or `REQUEST_CHANGES`, not dismissed)
      is `APPROVED` and was given on the head the sas carries — `head` is what leaves;
    * `{:pending, why}` — anything else: no decisive review of the captain, his last one asks for
      changes, his approval is on another commit (a push after his yes withdraws it), or the
      pinned head is no longer the head.
  """
  @spec decide(map(), [map()], %{
          required(:commit) => String.t() | nil,
          required(:captain) => String.t(),
          optional(:label) => String.t()
        }) :: {:yes, map()} | {:refused, map()} | {:pending, String.t()}
  def decide(pull, reviews, %{commit: pinned, captain: captain} = wanted)
      when is_binary(captain) do
    merger = get_in(pull, ["merged_by", "login"])
    head = Payload.head_sha(pull)
    label = Map.get(wanted, :label) || if(pinned, do: "J", else: "la tête du sas")

    facts = %{
      closed?: Payload.state(pull) == "closed",
      merged?: Payload.merged?(pull),
      on_head?: is_binary(head) and (is_nil(pinned) or head == pinned),
      head: head,
      label: label,
      merger: merger,
      by_captain?: same_login?(merger, captain)
    }

    verdict(facts, approval(reviews, captain, pinned || head, label))
  end

  defp verdict(%{closed?: true, merged?: false}, _approval), do: {:refused, %{via: :closed}}

  defp verdict(%{merged?: true, on_head?: false} = f, _approval),
    do: {:refused, %{via: :merged_elsewhere, by: f.merger}}

  defp verdict(%{on_head?: false} = f, _approval),
    do: {:pending, "la tête du sas n'est plus #{f.label} (#{inspect(f.head)})"}

  defp verdict(%{merged?: true, by_captain?: true} = f, _approval),
    do: {:yes, %{via: :merged, by: f.merger, head: f.head}}

  defp verdict(f, {:ok, login}), do: {:yes, %{via: :approved, by: login, head: f.head}}

  defp verdict(%{merged?: true} = f, _approval),
    do: {:refused, %{via: :merged_without_yes, by: f.merger}}

  defp verdict(_f, {:no, why}), do: {:pending, why}

  defp approval(reviews, captain, head, label) do
    last =
      reviews
      |> Enum.filter(&same_login?(Jury.review_login(&1), captain))
      |> Enum.reject(&Jury.review_dismissed?/1)
      |> Enum.filter(&(Jury.review_state(&1) in ["APPROVED", "REQUEST_CHANGES"]))
      |> List.last()

    case last do
      nil ->
        {:no, "aucune revue décisive du capitaine"}

      %{"state" => "REQUEST_CHANGES"} ->
        {:no, "la dernière revue du capitaine demande des changements"}

      %{"commit_id" => ^head, "login" => login} when is_binary(head) ->
        {:ok, login}

      %{"commit_id" => other} ->
        {:no, "l'approbation du capitaine porte sur #{inspect(other)}, pas sur #{label}"}
    end
  end

  defp same_login?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same_login?(_a, _b), do: false

  defp observe(rec, forge, opts) do
    with {:ok, kind} <- kind_module(rec, opts),
         {:ok, captain} <- captain(opts),
         {:ok, pull} <- Client.get_pull(rec["sas"], rec["pr"], forge),
         {:ok, reviews} <- Client.pull_reviews(rec["sas"], rec["pr"], forge) do
      {:ok, decide(pull, reviews, want(kind, rec, captain)), pull, reviews}
    end
  end

  # The head the yes must be on: the sort's own pin, else the head a started send left with.
  defp want(kind, rec, captain) do
    case {kind.pinned_head(rec), started_head(rec)} do
      {nil, nil} ->
        %{commit: nil, captain: captain}

      {nil, started} ->
        %{commit: started, captain: captain, label: "la tête dont l'envoi a commencé"}

      {pinned, _} ->
        %{commit: pinned, captain: captain, label: pinned_label(kind_of(rec))}
    end
  end

  defp pinned_label("series"), do: "la tête de la série"
  defp pinned_label(_kind), do: "J"

  defp started_head(rec) do
    rec |> steps_of() |> Map.values() |> Enum.find_value(&(is_map(&1) && &1["sha"]))
  end

  # ── time 2 ────────────────────────────────────────────────────────────────────────────────

  @doc """
  One pass over every recorded sas: `step/2` each, a failure of one never stopping the others.
  Returns `{"<project> <branch>", outcome}` pairs for code, `{"<project> <sort> <target>",
  outcome}` for another sort.
  """
  @spec tick(opts()) :: [{String.t(), term()}]
  def tick(opts \\ []) do
    for rec <- list_records(opts), do: {label(rec), safe_step(rec, opts)}
  end

  defp label(rec) do
    case kind_of(rec) do
      "code" -> "#{rec["repo"]} #{target_of(rec)}"
      kind -> "#{rec["repo"]} #{kind} #{target_of(rec)}"
    end
  end

  defp safe_step(rec, opts) do
    step(rec, opts)
  rescue
    e ->
      Logger.error("Sas: #{rec["sas"]} RAISED — #{Exception.message(e)}")
      {:error, {:raised, Exception.message(e)}}
  end

  @doc """
  Time 2 for one record: `:pending`, `:waiting` (a failed send before its retry time), `:sent`,
  `:refused`, `:failed`, `:destination_changed` (the correspondent no longer gives the frozen
  destination: nothing left, the sas is kept), `:removed` (a finished sas whose deletion had
  failed, now deleted), or `{:error, why}` when the sas could not be read (nothing is decided,
  the next pass reads again).
  """
  @spec step(map(), opts()) :: atom() | {:error, term()}
  def step(rec, opts \\ [])

  def step(%{"state" => s} = rec, opts) when s in ["sent", "refused"] do
    with {:ok, forge} <- forge_opts(opts),
         :ok <- remove_quiet(rec, forge, opts),
         do: :removed
  end

  def step(rec, opts) do
    with {:ok, forge} <- forge_opts(opts),
         {:ok, decision, pull, reviews} <- observe(rec, forge, opts) do
      act(decision, rec, pull, reviews, forge, opts)
    else
      {:error, why} = err ->
        Logger.warning("Sas: #{rec["sas"]} illisible (#{inspect(why)}) — rien n'est décidé")
        err
    end
  end

  defp act({:pending, _why}, _rec, _pull, _reviews, _forge, _opts), do: :pending

  defp act({:refused, why}, rec, _pull, reviews, forge, opts) do
    by = Map.get_lazy(why, :by, fn -> closer(rec, forge) end)
    feedback = feedback(rec, reviews, forge, opts)
    rec = Map.merge(rec, %{"state" => "refused", "by" => by})
    _ = write_record(rec, opts)
    trace(rec, "refused", %{"by" => by, "detail" => refusal(why), "feedback" => feedback}, opts)
    emit(:"project_contribute.refused", rec, %{"by" => by, "sas_url" => rec["url"]}, opts)
    _ = remove_quiet(rec, forge, opts)
    :refused
  end

  defp act({:yes, yes}, rec, pull, reviews, forge, opts) do
    if due?(rec, opts), do: send_now(rec, yes, pull, reviews, forge, opts), else: :waiting
  end

  defp refusal(%{via: :closed}), do: "fermé sans fusion"
  defp refusal(%{via: :merged_elsewhere}), do: "fusionné sur une autre tête que celle approuvée"
  defp refusal(%{via: :merged_without_yes}), do: "fusionné sans le oui du capitaine"

  defp closer(rec, forge) do
    case Client.closed_by(rec["sas"], rec["pr"], forge) do
      {:ok, login} -> login
      {:error, _} -> nil
    end
  end

  defp due?(%{"state" => "failed", "failed_at" => at, "attempts" => n}, opts)
       when is_integer(n) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, failed_at, _} -> DateTime.diff(now(opts), failed_at, :millisecond) >= retry_delay(n)
      _ -> true
    end
  end

  defp due?(_rec, _opts), do: true

  @doc "How long after its `n`-th failure a send is tried again."
  @spec retry_delay(non_neg_integer()) :: pos_integer()
  def retry_delay(n), do: min(@retry_base_ms * Integer.pow(2, max(n - 1, 0)), @retry_max_ms)

  # The destination first: a send whose correspondent changed fetches nothing and runs no step.
  defp send_now(rec, yes, pull, reviews, forge, opts) do
    with {:ok, kind} <- kind_module(rec, opts),
         :ok <- destination_holds(rec, opts) do
      rec = Map.delete(rec, "destination_error")

      case run_steps(kind, rec, yes, pull, forge, opts) do
        {:ok, rec, url} -> sent(rec, yes, url, reviews, forge, opts)
        {:destination_changed, rec, detail} -> destination_changed(rec, yes, detail, opts)
        {:error, rec, detail} -> failed(rec, yes, detail, opts)
      end
    else
      {:changed, detail} -> destination_changed(rec, yes, detail, opts)
      {:error, detail} -> failed(rec, yes, detail, opts)
    end
  end

  # The approved head from the sas, the text from the sas pull request, then the sort's steps not
  # noted yet, each noted with its result before the next one runs.
  defp run_steps(kind, rec, yes, pull, forge, opts) do
    outcome =
      with_private_dir(fn dir ->
        ctx = %{
          depot: Path.join(dir, "sas.git"),
          head: yes.head,
          title: to_string(Payload.title(pull)),
          text_file: Path.join(dir, "description.md"),
          destination_file: Path.join(dir, "destination.json")
        }

        with :ok <- fetch_head(rec, ctx.depot, yes.head, forge, opts),
             :ok <- write_private(ctx.text_file, to_string(Payload.body(pull))),
             {:ok, json} <- Jason.encode(frozen_destination(rec)),
             :ok <- write_private(ctx.destination_file, json) do
          Enum.reduce_while(kind.steps(), {:ok, rec, nil}, &run_step(kind, &1, &2, ctx, opts))
        end
      end)

    case outcome do
      {:error, why} when is_binary(why) -> {:error, rec, why}
      {:error, why} -> {:error, rec, "envoi impossible (#{inspect(why)})"}
      other -> other
    end
  end

  defp run_step(kind, name, {:ok, rec, _last}, ctx, opts) do
    case steps_of(rec)[name] do
      %{"result" => result} ->
        {:cont, {:ok, rec, result}}

      _ ->
        case kind.run_step(name, rec, ctx, opts) do
          {:ok, result} -> noted(rec, name, result, %{}, ctx.head, opts)
          {:ok, result, learnt} -> noted(rec, name, result, learnt, ctx.head, opts)
          {:destination_changed, detail} -> {:halt, {:destination_changed, rec, detail}}
          {:error, detail} -> {:halt, {:error, rec, detail}}
        end
    end
  end

  # A step that left is noted before anything else: a retry never runs it again.
  defp noted(rec, name, result, learnt, head, opts) do
    step = Map.merge(learnt, %{"result" => result, "sha" => head, "at" => now_iso(opts)})
    rec = Map.put(rec, "steps", Map.put(steps_of(rec), name, step))

    case write_record(rec, opts) do
      :ok ->
        {:cont, {:ok, rec, result}}

      {:error, why} ->
        {:halt,
         {:error, rec,
          "l'étape #{name} a réussi (#{result}) mais ne s'enregistre pas (#{inspect(why)})"}}
    end
  end

  defp fetch_head(rec, depot, head, forge, opts) do
    fetch =
      ["-C", depot, "-c", "transfer.fsckObjects=true", "fetch", "--quiet", "--no-tags"] ++
        [git_url(rec["sas"], forge, opts), "+#{contribution_ref()}:#{contribution_ref()}"]

    with :ok <- git(["init", "--quiet", "--bare", depot], forge, opts),
         :ok <- git(fetch, forge, opts),
         {:ok, now} <- rev_parse(depot, contribution_ref()) do
      if now == head,
        do: :ok,
        else:
          {:error,
           "la tête du sas est #{now}, plus celle approuvée (#{head}) : rien n'est envoyé"}
    else
      {:error, why} -> {:error, "la tête approuvée ne se relit pas dans le sas : #{why}"}
    end
  end

  defp contribution_ref, do: "refs/heads/" <> @contribution_branch

  defp rev_parse(git_dir, ref) do
    case Shell.run("git", ["-C", git_dir, "rev-parse", "--verify", "-q", ref],
           timeout_ms: @git_timeout_ms
         ) do
      {:ok, {out, 0}} -> {:ok, String.trim(out)}
      other -> {:error, "#{ref} illisible (#{inspect(other)})"}
    end
  end

  # Written before anything is told: a sent sas is never sent again, even if its deletion fails.
  defp sent(rec, yes, url, reviews, forge, opts) do
    rec = Map.merge(rec, %{"state" => "sent", "by" => yes.by, "external_url" => url})
    _ = write_record(rec, opts)

    fields = %{
      "by" => yes.by,
      "via" => Atom.to_string(yes.via),
      "url" => url,
      "feedback" => feedback(rec, reviews, forge, opts)
    }

    trace(rec, "sent", fields, opts)
    told = Map.merge(%{"url" => url, "sas_url" => rec["url"]}, told_fields(rec))
    emit(:"project_contribute.done", rec, told, opts)
    _ = remove_quiet(rec, forge, opts)
    :sent
  end

  defp failed(rec, yes, detail, opts) do
    detail = ProjectContribute.bound(detail)
    attempts = (rec["attempts"] || 0) + 1

    rec =
      Map.merge(rec, %{
        "state" => "failed",
        "attempts" => attempts,
        "failed_at" => now_iso(opts),
        "last_error" => detail
      })

    _ = write_record(rec, opts)
    Logger.warning("Sas: #{rec["sas"]} send FAILED (attempt #{attempts}) — #{detail}")
    trace(rec, "failed", %{"by" => yes.by, "attempt" => attempts, "detail" => detail}, opts)

    told =
      "l'envoi approuvé a échoué (tentative #{attempts}) ; le sas #{rec["url"]} est gardé et " <>
        "l'envoi se relance seul, sans nouveau oui, tant que la tête approuvée en est la tête" <>
        done_steps(rec) <> " — #{detail}"

    fields = %{"reason" => "contribute_send", "reason_detail" => told}
    emit(:"project_contribute.failed", rec, fields, opts)
    :failed
  end

  defp done_steps(rec) do
    case rec |> steps_of() |> Map.keys() do
      [] -> ""
      names -> " ; déjà faites, elles ne seront pas refaites : #{Enum.join(names, ", ")}"
    end
  end

  # Nothing leaves, the sas is kept: J is in it alone. Each pass checks again, and the send goes on
  # by itself once the correspondent gives the frozen destination again; the trace and the requester
  # hear of it once per finding, not once per pass.
  defp destination_changed(rec, yes, detail, opts) do
    detail = ProjectContribute.bound(detail)

    if rec["destination_error"] != detail do
      rec = Map.put(rec, "destination_error", detail)
      _ = write_record(rec, opts)
      Logger.warning("Sas: #{rec["sas"]} NOT sent, destination changed — #{detail}")
      trace(rec, "destination_changed", %{"by" => yes.by, "detail" => detail}, opts)

      told =
        "l'envoi approuvé n'est PAS parti : #{detail} — le sas #{rec["url"]} est gardé ; il " <>
          "part seul si le correspondant redonne la destination figée, sinon ferme le sas"

      fields = %{"reason" => "contribute_destination", "reason_detail" => told}
      emit(:"project_contribute.failed", rec, fields, opts)
    end

    :destination_changed
  end

  # ── the frozen destination ────────────────────────────────────────────────────────────────

  @doc """
  Whether the record's correspondent (`<contribute dir>/<owner__name>/<correspondent>.json`) still
  gives its frozen destination, exactly: `:ok`, or `{:changed, why}` naming each key that moved, a
  correspondent removed or unreadable, or a record that names no correspondent (written before
  them: nothing says where it would go). A record written before the frozen destination carries
  only `dest` (`<dest_host>/<push_repo>`): it is compared on that, and nothing else of it can be.
  """
  @spec destination_holds(map(), opts()) :: :ok | {:changed, String.t()}
  def destination_holds(rec, opts) do
    case correspondent_of(rec) do
      nil ->
        {:changed,
         "ce sas ne nomme aucun correspondant (ouvert avant les correspondants) — il ne part " <>
           "pas ; ferme-le"}

      name ->
        case read_binding(rec["repo"], name, opts) do
          {:ok, binding} -> compare_destination(frozen_destination(rec), own_write(rec, binding))
          {:error, why} -> {:changed, "le correspondant #{name} de #{rec["repo"]} est #{why}"}
        end
    end
  end

  defp compare_destination(frozen, binding) do
    now =
      binding
      |> Map.take(@destination_keys)
      |> Map.put("correspondent", binding["name"])
      |> Map.put("dest", dest_line(binding))

    moved =
      for {k, v} <- Enum.sort(frozen), not is_nil(v), now[k] != v do
        "#{k} : #{inspect(v)} → #{inspect(now[k])}"
      end

    case moved do
      [] ->
        :ok

      _ ->
        {:changed,
         "la destination a changé depuis l'ouverture du sas (#{Enum.join(moved, ", ")})"}
    end
  end

  # The one write of a correspondent under a sas, the system's at the end of a fork: the
  # correspondent pushing into the fork THIS sas rendered is its frozen destination still.
  defp own_write(rec, binding) do
    if kind_of(rec) == "fork" and Fork.written_by?(rec, binding),
      do: Map.put(binding, "push_repo", frozen_destination(rec)["push_repo"]),
      else: binding
  end

  # What the record froze: the whole destination, or the `dest` of a record written before it.
  defp frozen_destination(%{"destination" => %{} = d}), do: Map.take(d, @destination_keys)
  defp frozen_destination(rec), do: %{"dest" => rec["dest"]}

  defp read_binding(repo, name, opts) do
    path = correspondent_path(repo, name, opts)

    with {:ok, raw} <- File.read(path),
         {:ok, %{} = binding} <- Jason.decode(raw) do
      {:ok, binding}
    else
      {:error, :enoent} -> {:error, "absent (#{path})"}
      _ -> {:error, "illisible (#{path})"}
    end
  end

  @doc """
  Where the correspondent `name` of a project lives: `<contribute dir>/<owner__name>/<name>.json`,
  as `lcars contribute link` writes it.
  """
  @spec correspondent_path(String.t(), String.t(), opts()) :: Path.t()
  def correspondent_path(repo, name, opts),
    do: Path.join([dir(opts), ProjectPublish.binding_key(repo), name <> ".json"])

  defp remove_quiet(rec, forge, opts) do
    case Repo.delete_repo(rec["sas"], forge) do
      :ok ->
        delete_record(rec, opts)

      {:error, why} = err ->
        Logger.warning("Sas: #{rec["sas"]} NOT deleted (#{inspect(why)}) — retried next pass")
        err
    end
  end

  # What the captain wrote: his reviews' and comments' bodies, bounded, oldest first.
  defp feedback(rec, reviews, forge, opts) do
    case captain(opts) do
      {:ok, captain} -> review_bodies(reviews, captain) ++ comment_bodies(rec, captain, forge)
      {:error, _} -> []
    end
  end

  defp review_bodies(reviews, captain) do
    for r <- reviews,
        same_login?(r["login"], captain),
        String.trim(to_string(r["body"])) != "" do
      %{
        "kind" => "review",
        "state" => r["state"],
        "at" => r["submitted_at"],
        "body" => cap(r["body"])
      }
    end
  end

  defp comment_bodies(rec, captain, forge) do
    case Client.list_comments(rec["sas"], rec["pr"], forge) do
      {:ok, comments} ->
        for c <- comments, same_login?(Payload.author_login(c), captain) do
          %{"kind" => "comment", "at" => Payload.created_at(c), "body" => cap(Payload.body(c))}
        end

      {:error, _} ->
        []
    end
  end

  defp cap(text) do
    text = to_string(text)

    if byte_size(text) <= @feedback_max_bytes,
      do: text,
      else: String.replace_invalid(binary_part(text, 0, @feedback_max_bytes), "") <> " […]"
  end

  # ── contribute_info ───────────────────────────────────────────────────────────────────────

  @doc """
  What `contribute_info` shows of a project's sas: each one in place, by correspondent, sort and
  target (the branch for code), with its frozen destination, the steps already made, its state
  read on the forge now (`ouvert`, `approuvé`, `en échec`, `destination changée`, `envoyé` or
  `fermé` while its deletion is pending, `illisible`), its URL and the captain's reviews and
  comments; and the last lines of the trace, where a sent or refused sas stays once deleted (each
  line with its `state`: `envoyé`, `fermé`, `en échec`, `destination changée`, and its
  `correspondent`).
  """
  @spec info(String.t(), opts()) :: map()
  def info(repo, opts \\ []) when is_binary(repo) do
    records = Enum.filter(list_records(opts), &(&1["repo"] == repo))
    %{"sas" => views(records, opts), "history" => history(repo, opts)}
  end

  # The architect's token is asked only when there is a sas to read.
  defp views([], _opts), do: []

  defp views(records, opts) do
    forge = forge_opts(opts)
    Enum.map(records, &view(&1, forge, opts))
  end

  @view_keys ~w(branch url commit requester opened_at attempts last_error external_url
                destination_error capabilities pieces place lot commits gesture findings)

  defp view(rec, forge, opts) do
    rec
    |> Map.take(@view_keys)
    |> Map.merge(%{
      "correspondent" => correspondent_of(rec),
      "kind" => kind_of(rec),
      "target" => target_of(rec),
      "destination" => frozen_destination(rec),
      "steps" => steps_of(rec)
    })
    |> Map.merge(live(rec, forge, opts))
  end

  defp live(%{"state" => "sent"}, _forge, _opts), do: %{"state" => "envoyé"}
  defp live(%{"state" => "refused"}, _forge, _opts), do: %{"state" => "fermé"}
  defp live(_rec, {:error, why}, _opts), do: %{"state" => "illisible", "error" => inspect(why)}

  defp live(rec, {:ok, forge}, opts) do
    case observe(rec, forge, opts) do
      {:ok, decision, _pull, reviews} ->
        feedback = feedback(rec, reviews, forge, opts)
        Map.merge(%{"state" => state_word(decision, rec), "feedback" => feedback}, why(decision))

      {:error, why} ->
        %{"state" => "illisible", "error" => inspect(why)}
    end
  end

  defp state_word({:yes, _}, %{"destination_error" => e}) when is_binary(e),
    do: "destination changée"

  defp state_word({:yes, _}, %{"state" => "failed"}), do: "en échec"
  defp state_word({:yes, _}, _rec), do: "approuvé"
  defp state_word({:refused, _}, _rec), do: "fermé"
  defp state_word({:pending, _}, _rec), do: "ouvert"

  defp why({:pending, why}), do: %{"waiting_for" => why}
  defp why({:yes, yes}), do: %{"by" => yes.by}
  defp why({:refused, refused}), do: %{"detail" => refusal(refused)}

  defp history(repo, opts) do
    case File.read(trace_path(repo, opts)) do
      {:ok, raw} ->
        raw
        |> String.split("\n", trim: true)
        |> Enum.take(-@history_lines)
        |> Enum.flat_map(&decode_line/1)

      {:error, _} ->
        []
    end
  end

  defp decode_line(line) do
    case Jason.decode(line) do
      {:ok, %{} = entry} -> [Map.put(entry, "state", outcome_word(entry["outcome"]))]
      _ -> []
    end
  end

  defp outcome_word("sent"), do: "envoyé"
  defp outcome_word("refused"), do: "fermé"
  defp outcome_word("failed"), do: "en échec"
  defp outcome_word("destination_changed"), do: "destination changée"
  defp outcome_word(other), do: other

  # ── the records and the trace ─────────────────────────────────────────────────────────────

  @doc "The contribute directory: `opts[:dir]`, else `~/.lcars/contribute` (the correspondents' own)."
  @spec dir(opts()) :: Path.t()
  def dir(opts) do
    Keyword.get_lazy(opts, :dir, fn ->
      Path.join([System.user_home!(), ".lcars", "contribute"])
    end)
  end

  @doc """
  Where the record of a (project, correspondent, sort, target) sas lives. A record written before
  the correspondents (`correspondent` nil) keeps the file name it had: `<project>@<hash>` for code,
  `<project>@<sort>@<hash>` otherwise.
  """
  @spec record_path(String.t(), String.t() | nil, String.t(), String.t(), opts()) :: Path.t()
  def record_path(repo, correspondent, kind, target, opts) do
    key = :crypto.hash(:sha256, target) |> Base.encode16(case: :lower) |> binary_part(0, 16)

    name =
      case correspondent do
        nil when kind == "code" -> key
        nil -> "#{kind}@#{key}"
        _ -> "#{correspondent}@#{kind}@#{key}"
      end

    Path.join([dir(opts), ".sas", "#{ProjectPublish.binding_key(repo)}@#{name}.json"])
  end

  @doc "The durable trace of a project's contributions, one JSON line per outcome."
  @spec trace_path(String.t(), opts()) :: Path.t()
  def trace_path(repo, opts),
    do: Path.join([dir(opts), ".trace", ProjectPublish.binding_key(repo) <> ".jsonl"])

  @doc "The record of a (project, correspondent, sort, target) sas, nil when none or unreadable."
  @spec read_record(String.t(), String.t() | nil, String.t(), String.t(), opts()) :: map() | nil
  def read_record(repo, correspondent, kind, target, opts) do
    with {:ok, raw} <- File.read(record_path(repo, correspondent, kind, target, opts)),
         {:ok, %{} = rec} <- Jason.decode(raw) do
      rec
    else
      _ -> nil
    end
  end

  @doc "Every recorded sas. An unreadable record is logged and left where it is."
  @spec list_records(opts()) :: [map()]
  def list_records(opts) do
    [dir(opts), ".sas", "*.json"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.flat_map(&decode_record/1)
  end

  # A record without `kind` is a code one, written before the sorts: its target is its branch.
  defp decode_record(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, %{"repo" => r, "sas" => s, "pr" => n} = rec}
         when is_binary(r) and is_binary(s) and is_integer(n) <- Jason.decode(raw),
         true <- is_binary(target_of(rec)) do
      [rec]
    else
      other ->
        Logger.warning("Sas: record #{path} unreadable (#{inspect(other)}) — left in place")
        []
    end
  end

  defp write_record(rec, opts) do
    path = path_of(rec, opts)

    with :ok <- private_dirs(Path.dirname(path), opts),
         {:ok, json} <- Jason.encode(rec, pretty: true),
         :ok <- write_private(path <> ".tmp", json),
         :ok <- File.rename(path <> ".tmp", path) do
      :ok
    else
      {:error, why} = err ->
        Logger.error("Sas: record #{label(rec)} NOT written: #{inspect(why)}")
        err
    end
  end

  defp path_of(rec, opts),
    do: record_path(rec["repo"], correspondent_of(rec), kind_of(rec), target_of(rec), opts)

  defp delete_record(rec, opts) do
    case File.rm(path_of(rec, opts)) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, why} -> {:error, "l'enregistrement du sas ne se retire pas (#{inspect(why)})"}
    end
  end

  # Append-only, one JSON object per line. A trace that cannot be written is logged as an error:
  # what happened on the forge is not undone for it.
  defp trace(rec, outcome, fields, opts) do
    path = trace_path(rec["repo"], opts)

    line =
      Map.merge(
        %{
          "at" => now_iso(opts),
          "outcome" => outcome,
          "repo" => rec["repo"],
          "correspondent" => correspondent_of(rec),
          "kind" => kind_of(rec),
          "target" => target_of(rec),
          "branch" => rec["branch"],
          "dest" => rec["dest"],
          "destination" => frozen_destination(rec),
          "steps" => steps_of(rec),
          "requester" => rec["requester"],
          "commit" => rec["commit"],
          "sas" => rec["sas"],
          "sas_url" => rec["url"],
          "url" => nil
        }
        |> Map.merge(sort_fields(rec)),
        fields
      )

    with :ok <- private_dirs(Path.dirname(path), opts),
         {:ok, json} <- Jason.encode(line),
         :ok <- File.write(path, json <> "\n", [:append]),
         :ok <- File.chmod(path, 0o600) do
      :ok
    else
      {:error, why} ->
        Logger.error("Sas: trace of #{rec["repo"]} NOT written (#{inspect(why)}) — #{outcome}")
    end
  end

  # What a sort adds to its trace line: a comment's attachments' URL, beside the comment's.
  defp sort_fields(rec) do
    case kind_of(rec) do
      "comment" ->
        %{"pieces_url" => Comment.pieces_url(rec)}

      "series" ->
        %{
          "place" => rec["place"],
          "commits" => rec["commits"],
          "relecture" => Series.read_back(rec)
        }

      "fork" ->
        %{"gesture" => Fork.gesture(rec), "fork" => Fork.rendered(rec)}

      _ ->
        %{}
    end
  end

  # What the requester is told besides the URL: a series' read-back after the send, a fork's name
  # as the forge gave it — the correspondent's push place from now on.
  defp told_fields(rec) do
    case kind_of(rec) do
      "series" ->
        read_back_field(Series.read_back(rec))

      "fork" ->
        %{"fork" => Fork.rendered(rec), "gesture" => Fork.gesture(rec)}

      _ ->
        %{}
    end
  end

  defp read_back_field(text) when is_binary(text), do: %{"relecture" => text}
  defp read_back_field(_text), do: %{}

  defp private_dirs(dir, opts) do
    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir(opts), 0o700),
         do: File.chmod(dir, 0o700)
  end

  defp write_private(path, content) do
    with :ok <- File.write(path, content), do: File.chmod(path, 0o600)
  end

  defp with_private_dir(fun) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    dir = Path.join(System.tmp_dir!(), "lcars-sas-" <> suffix)

    case File.mkdir(dir) do
      :ok ->
        try do
          with :ok <- File.chmod(dir, 0o700), do: fun.(dir)
        after
          File.rm_rf(dir)
        end

      {:error, why} ->
        {:error, "dossier de travail impossible (#{inspect(why)})"}
    end
  end

  # ── the sorts ─────────────────────────────────────────────────────────────────────────────

  defp kinds(opts), do: Map.merge(@kinds, Keyword.get(opts, :kinds, %{}))

  defp kind_module(rec, opts) do
    kind = kind_of(rec)

    case Map.fetch(kinds(opts), kind) do
      {:ok, module} when is_binary(kind) ->
        if Regex.match?(@kind_name, kind), do: {:ok, module}, else: unknown(kind)

      _ ->
        unknown(kind)
    end
  end

  defp unknown(kind),
    do: {:error, "sorte d'envoi inconnue (#{inspect(kind)}) : rien n'est décidé"}

  # A record written before the sorts is a code one, its target its branch.
  defp kind_of(rec), do: rec["kind"] || "code"
  defp target_of(rec), do: rec["target"] || rec["branch"]

  # A record written before the correspondents names none.
  defp correspondent_of(%{"correspondent" => name}) when is_binary(name), do: name
  defp correspondent_of(_rec), do: nil

  defp steps_of(%{"steps" => %{} = steps}), do: steps
  defp steps_of(_rec), do: %{}

  # ── seams ─────────────────────────────────────────────────────────────────────────────────

  # The architect's account, its ordinary token; `opts[:forge]` replaces it whole (tests).
  defp forge_opts(opts) do
    case Keyword.fetch(opts, :forge) do
      {:ok, forge} -> {:ok, forge}
      :error -> architect_forge()
    end
  end

  defp architect_forge do
    case Client.as_role([], @role) do
      {:ok, forge} -> {:ok, forge}
      {:error, why} -> {:error, "le jeton de l'architecte est indisponible (#{inspect(why)})"}
    end
  end

  defp org(opts), do: Keyword.get_lazy(opts, :org, fn -> Fleet.Facts.get!("LCARS_SAS_ORG") end)

  defp captain(opts) do
    case Keyword.fetch(opts, :captain) do
      {:ok, login} -> {:ok, login}
      :error -> Human.current()
    end
  end

  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
  defp now_iso(opts), do: opts |> now() |> DateTime.to_iso8601()

  defp emit(type, rec, fields, opts) do
    pod = if rec["requester"] in [nil, "terminal"], do: nil, else: rec["requester"]

    ids = %{
      "repo" => rec["repo"],
      "correspondent" => correspondent_of(rec),
      "kind" => kind_of(rec),
      "target" => target_of(rec),
      "branch" => rec["branch"],
      "requester_pod_id" => pod
    }

    emit = Keyword.get(opts, :emit, &Bus.safe_emit/4)
    _ = emit.(:mcp, type, [payload: Map.merge(fields, ids)], context: "Sas: #{rec["repo"]}")
    :ok
  end

  # The git URL prefix of the local forge: `opts[:git_base]`, else the forge's base URL.
  defp git_base(forge, opts) do
    Keyword.get_lazy(opts, :git_base, fn -> forge[:base_url] || configured_base_url() end)
  end

  defp configured_base_url do
    :lcars_fleet |> Application.get_env(:pilot_forge, []) |> Keyword.get(:base_url, "")
  end

  defp git_url(full, forge, opts),
    do: String.trim_trailing(git_base(forge, opts), "/") <> "/" <> full <> ".git"

  # The token reaches git by its environment (`http.<base>.extraheader`), never by its argv.
  defp git(args, forge, opts) do
    env = auth_env(git_base(forge, opts), forge[:token])

    case Shell.run("git", args, timeout_ms: @git_timeout_ms, env: env) do
      {:ok, {_out, 0}} -> :ok
      {:ok, {out, code}} -> {:error, "git rc #{code} : " <> trimmed(out)}
      {:error, why} -> {:error, "git n'a pas pu tourner (#{inspect(why)})"}
    end
  end

  defp trimmed(out), do: out |> ProjectContribute.clean() |> String.trim()

  # `extraheader_env/2` carries GIT_TERMINAL_PROMPT=0 too; without a token, it comes alone.
  defp auth_env(base, token) when is_binary(token) and token != "" do
    if ForgeAuth.safe_prefix?(base),
      do: ForgeAuth.extraheader_env(base, "token " <> token),
      else: [{"GIT_TERMINAL_PROMPT", "0"}]
  end

  defp auth_env(_base, _token), do: [{"GIT_TERMINAL_PROMPT", "0"}]
end
