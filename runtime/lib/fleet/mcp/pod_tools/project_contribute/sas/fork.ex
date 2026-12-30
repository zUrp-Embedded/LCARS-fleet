defmodule Fleet.MCP.PodTools.ProjectContribute.Sas.Fork do
  @moduledoc """
  The sort `"fork"` of the sas: the fork of the correspondent's target — CREATED (`"creer"`, GitHub
  and GitLab), or an existing copy LINKED as a fork (`"relier"`, GitLab only) —, then the
  correspondent pushing into it. Creating a fork is a public act at the third party, linking one
  shows the link in the target's network: both pass the sas (plan `correspondants-externes.md` §4).
  Its target is the fork asked, `<owner>/<name>`. `lcars contribute fork` opens it, time 1, for a
  correspondent that pushes to its target: changing a fork is a relinking, starfleet's gesture.

  THE GESTURE IS THE HEAD OF THE SAS, as a comment's text is: `fork.json`, alone at its root. The
  captain corrects it by a commit and approves the head he corrected; no head is pinned at the
  opening (`pinned_head/1`), a push after the yes withdraws it.

  Three steps, by the human's CLI (`lcars contribute envoyer-fork`):

    * `"fork"` — the gesture of the approved head, judged and measured again, then made: the fork
      created, or the copy linked — or found already made: the account's fork at the expected
      name, already in the target's network, is taken up, never created twice. Its result: the
      fork's `<owner>/<name>` AS THE FORGE GIVES IT, with the gesture beside it;
    * `"attente"` — the fork is asynchronous: the CLI waits, bounded, until it carries a branch,
      then checks it is in the target's network. A fork not ready in time is a failure that
      touches nothing: the retry waits again, it does not create again;
    * `"correspondant"` — the correspondent now pushes into the fork, its rights and capabilities
      measured again, who and when noted. Its result is the fork's URL, the send's.

  That last write is the only change of a correspondent allowed under a sas, and it is the
  system's (`written_by?/2`): the frozen destination still names the target as the push place,
  and a retry after a write not noted finds the correspondent pushing into the fork this sas
  rendered — the sas and the CLI both read it as this send's own, not as a destination changed.

  Every call names the frozen correspondent and hands the CLI the frozen destination: it refuses
  with exit code 5 when the correspondent no longer gives it.
  """

  @behaviour Fleet.MCP.PodTools.ProjectContribute.Sas.Kind

  alias Fleet.MCP.PodTools.Delegation.Console
  alias Fleet.MCP.PodTools.ProjectContribute

  # The wait for the fork is bounded by the CLI (10 min by default): the step's deadline is above it.
  @send_timeout_ms 20 * 60 * 1000

  # `contribute envoyer-fork`'s exit code when the correspondent no longer gives the frozen
  # destination.
  @destination_changed 5

  @gestures ["creer", "relier"]
  @repo_name ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]*(\/[A-Za-z0-9_][A-Za-z0-9._-]*)+\z/

  # The steps' last lines: `fork <gesture> = <owner/name>`, `prêt = <owner/name>`, `… -> <url>`.
  @forked ~r/\Acontribute envoyer-fork: fork (creer|relier) = (\S+)\s*\z/
  @ready ~r/\Acontribute envoyer-fork: prêt = (\S+)\s*\z/
  @url ~r{->\s*(https?://\S+)\s*\z}

  @impl true
  def steps, do: ["fork", "attente", "correspondant"]

  @impl true
  def pinned_head(_rec), do: nil

  @impl true
  def run_step(step, rec, ctx, opts) when step in ["fork", "attente", "correspondant"] do
    argv =
      ["contribute", "envoyer-fork", rec["repo"]] ++
        ["--correspondant", to_string(rec["correspondent"]), "--etape", step] ++
        ["--destination-fichier", ctx.destination_file, "--sas", to_string(rec["sas"])] ++
        ["--demandeur", to_string(rec["requester"])] ++ step_flags(step, rec, ctx)

    outcome(step, rec, cli(opts).(argv, timeout_ms: @send_timeout_ms))
  end

  # The gesture is read in the approved head; the next steps act on the fork the forge rendered.
  defp step_flags("fork", _rec, ctx), do: ["--depot", ctx.depot, "--tete", ctx.head]

  defp step_flags(_step, rec, _ctx) do
    case rendered(rec) do
      nil -> []
      fork -> ["--fork", fork]
    end
  end

  @doc "Whether `gesture` is one of the two: `creer` or `relier`."
  @spec gesture?(term()) :: boolean()
  def gesture?(gesture), do: gesture in @gestures

  @doc "Whether `target` names a repository, `<owner>/<name>` (subgroups included)."
  @spec target?(term()) :: boolean()
  def target?(target), do: is_binary(target) and Regex.match?(@repo_name, target)

  @doc "The fork as the forge rendered it, once the step `\"fork\"` is noted; nil before."
  @spec rendered(map()) :: String.t() | nil
  def rendered(rec) do
    case get_in(rec, ["steps", "fork", "result"]) do
      name when is_binary(name) -> name
      _ -> nil
    end
  end

  @doc "The gesture made — the approved head's, once noted — else the one launched."
  @spec gesture(map()) :: String.t() | nil
  def gesture(rec), do: get_in(rec, ["steps", "fork", "gesture"]) || rec["gesture"]

  @doc """
  Whether the correspondent's file now pushing elsewhere than its frozen destination is this
  send's own write: it pushes into the fork this sas rendered, and names this sas as who set it.
  """
  @spec written_by?(map(), map()) :: boolean()
  def written_by?(rec, %{} = binding) do
    fork = rendered(rec)

    is_binary(fork) and is_binary(binding["push_repo"]) and
      String.downcase(binding["push_repo"]) == String.downcase(fork) and
      binding["push_sas"] == rec["sas"]
  end

  @doc "How the captain reads the gesture: create the fork `<target>`, or link the copy."
  @spec gesture_text(String.t() | nil, String.t(), map()) :: String.t()
  def gesture_text("relier", target, %{} = d),
    do: "relier la copie `#{target}` comme fork de #{d["upstream_repo"]} (GitLab)"

  def gesture_text(_gesture, target, %{} = d),
    do: "créer le fork `#{target}` de #{d["upstream_repo"]}"

  defp outcome(step, rec, {:ok, {out, 0}}) do
    out = ProjectContribute.clean(out)
    last = out |> String.split("\n", trim: true) |> List.last() |> to_string()
    result(step, rec, last, out)
  end

  defp outcome(_step, _rec, {:ok, {out, @destination_changed}}),
    do:
      {:destination_changed, out |> ProjectContribute.clean() |> ProjectContribute.cause_first()}

  defp outcome(_step, _rec, {:ok, {out, _code}}),
    do: {:error, out |> ProjectContribute.clean() |> ProjectContribute.cause_first()}

  defp outcome(_step, _rec, {:error, why}),
    do: {:error, "le geste n'a pas pu tourner (#{inspect(why)})"}

  defp result("fork", _rec, last, out) do
    with [_, gesture, fork] <- Regex.run(@forked, last),
         true <- target?(fork) do
      {:ok, fork, %{"gesture" => gesture}}
    else
      _ ->
        {:error, "le geste n'a pas rendu le nom du fork : " <> ProjectContribute.cause_first(out)}
    end
  end

  defp result("attente", rec, last, out) do
    fork = rendered(rec)

    case Regex.run(@ready, last) do
      [_, ^fork] ->
        {:ok, fork}

      _ ->
        {:error,
         "l'attente n'a pas dit le fork #{fork} prêt : " <> ProjectContribute.cause_first(out)}
    end
  end

  defp result("correspondant", _rec, last, out) do
    case Regex.run(@url, last) do
      [_, url] ->
        {:ok, url}

      nil ->
        {:error, "le correspondant n'a pas rendu d'url : " <> ProjectContribute.cause_first(out)}
    end
  end

  defp cli(opts), do: Keyword.get(opts, :cli, &Console.run_cli/2)
end
