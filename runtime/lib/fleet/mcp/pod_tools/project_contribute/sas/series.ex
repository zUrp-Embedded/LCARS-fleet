defmodule Fleet.MCP.PodTools.ProjectContribute.Sas.Series do
  @moduledoc """
  The sort `"series"` of the sas: a series of commits the project prepared on a base B the
  correspondent's target has, pushed in one block on a PLACE — a branch a maintainer opened for us
  at the target (`"designee"`), a new branch at the target (`"neuve"`), a new branch in the
  correspondent's fork (`"fork"`) — then the PR/MR toward the correspondent's base, opened or
  found.
  Its target is the branch. `lcars contribute serie` opens it, time 1: the series read from a
  bundle of the project's published workshop, judged, then RE-SIGNED once (same tree, same order,
  same message but its trailers, the frozen identity), and those commits laid in the sas on B.

  The head stays the re-signed series' head (`pinned_head/1`), as J for `"code"`: the series is
  built and judged at time 1, and `commit-tree` takes the current time — a commit added in the sas
  has passed none of it, and a series rebuilt later would carry other sha than the ones the
  captain approved.

  Two steps, both by the human's CLI (`lcars contribute envoyer-serie`), which reads the approved
  head in the depot the sas hands it, judges it again and checks the place again:

    * `"poussee"` — the series pushed in one block, fast-forward, on the place's single branch
      (`--etape poussee`); a branch that already carries the head is not pushed again. Its result:
      `<host>/<repository> <branch> = <head>`;
    * `"pr"` — the PR/MR toward the base, found, or opened with the sas pull request's text at the
      send, then read back (`--etape pr`). Its result: its URL, the send's; what the read-back
      said (its commits against the series sent, its state, the third party's CI, or « non lue »)
      is noted beside it, as `"relecture"`.

  Every call names the frozen correspondent and hands the CLI the frozen destination: it refuses
  with exit code 5 when the correspondent no longer gives it.
  """

  @behaviour Fleet.MCP.PodTools.ProjectContribute.Sas.Kind

  alias Fleet.MCP.PodTools.Delegation.Console
  alias Fleet.MCP.PodTools.ProjectContribute

  # Each commit is judged again before the push, one secret scan each.
  @send_timeout_ms 30 * 60 * 1000

  # `contribute envoyer-serie`'s exit code when the correspondent no longer gives the frozen
  # destination.
  @destination_changed 5

  @places ["designee", "neuve", "fork"]

  # The push step's last line: `contribute envoyer-serie: <host>/<repository> <branch> = <head>`.
  @pushed ~r/\Acontribute envoyer-serie: (\S+ \S+ = ([0-9a-f]{40}(?:[0-9a-f]{24})?))\s*\z/
  @read_back "contribute envoyer-serie: relecture : "

  @impl true
  def steps, do: ["poussee", "pr"]

  @impl true
  def pinned_head(rec), do: rec["commit"]

  @impl true
  def run_step(step, rec, ctx, opts) when step in ["poussee", "pr"] do
    argv =
      ["contribute", "envoyer-serie", rec["repo"]] ++
        ["--correspondant", to_string(rec["correspondent"])] ++
        ["--place", to_string(rec["place"])] ++
        ["--branche", rec["branch"], "--depot", ctx.depot, "--tete", rec["commit"]] ++
        ["--base", rec["base"], "--titre", ctx.title, "--description-fichier", ctx.text_file] ++
        ["--destination-fichier", ctx.destination_file, "--etape", step]

    outcome(step, rec, cli(opts).(argv, timeout_ms: @send_timeout_ms))
  end

  @doc "Whether `place` is one of the three places of a series."
  @spec place?(term()) :: boolean()
  def place?(place), do: place in @places

  @doc """
  How the captain reads a place: where the push will REALLY be made — the target for a designated
  or a new branch, the correspondent's fork for `"fork"` — and the branch.
  """
  @spec place_text(String.t(), String.t(), map()) :: String.t()
  def place_text(place, branch, %{} = d) do
    case place do
      "designee" ->
        "la branche désignée `#{branch}` de #{d["upstream_repo"]}, ouverte par un mainteneur " <>
          "(sa tête est la base de la série, ou celle que notre envoi précédent y a posée)"

      "neuve" ->
        "une branche neuve `#{branch}` chez la cible #{d["upstream_repo"]}"

      "fork" ->
        "une branche neuve `#{branch}` dans le fork #{d["push_repo"]}"
    end
  end

  @doc "The repository the push goes to: the target, or the correspondent's fork for `\"fork\"`."
  @spec push_repository(String.t(), map()) :: String.t() | nil
  def push_repository("fork", %{} = d), do: d["push_repo"]
  def push_repository(_place, %{} = d), do: d["upstream_repo"]

  @doc "What the read-back after the send said, as the record noted it; nil before it."
  @spec read_back(map()) :: String.t() | nil
  def read_back(rec), do: get_in(rec, ["steps", "pr", "relecture"])

  defp outcome(step, rec, {:ok, {out, 0}}) do
    out = ProjectContribute.clean(out)
    lines = String.split(out, "\n", trim: true)
    result(step, rec, lines |> List.last() |> to_string(), lines, out)
  end

  defp outcome(_step, _rec, {:ok, {out, @destination_changed}}),
    do:
      {:destination_changed, out |> ProjectContribute.clean() |> ProjectContribute.cause_first()}

  defp outcome(_step, _rec, {:ok, {out, _code}}),
    do: {:error, out |> ProjectContribute.clean() |> ProjectContribute.cause_first()}

  defp outcome(_step, _rec, {:error, why}),
    do: {:error, "le geste n'a pas pu tourner (#{inspect(why)})"}

  defp result("poussee", rec, last, _lines, out) do
    head = rec["commit"]

    case Regex.run(@pushed, last) do
      [_, pushed, ^head] ->
        {:ok, pushed}

      _ ->
        {:error,
         "la poussée n'a pas rendu sa ligne (la tête sur la branche) : " <>
           ProjectContribute.cause_first(out)}
    end
  end

  defp result("pr", _rec, last, lines, out) do
    case Regex.run(~r{->\s*(https?://\S+)\s*\z}, last) do
      [_, url] -> {:ok, url, %{"relecture" => read_back_text(lines)}}
      nil -> {:error, "l'envoi n'a pas rendu d'url : " <> ProjectContribute.cause_first(out)}
    end
  end

  defp read_back_text(lines) do
    said =
      for line <- lines,
          String.starts_with?(line, @read_back),
          do: String.replace_prefix(line, @read_back, "")

    case said do
      [] -> "non lue"
      _ -> Enum.join(said, " ; ")
    end
  end

  defp cli(opts), do: Keyword.get(opts, :cli, &Console.run_cli/2)
end
