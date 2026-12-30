defmodule Fleet.MCP.PodTools.ProjectContribute.Sas.Code do
  @moduledoc """
  The sort `"code"` of the sas: the contribution of a commit J to an external branch, the target
  of its send. Two steps, both by the human's CLI (`lcars contribute envoyer`), whose world the
  third party's is:

    * `"poussee"` — J pushed on the branch, fast-forward only (`--etape poussee`); a branch that
      already carries J is not pushed again. Its result: `<host>/<push repo> <branch> = J`;
    * `"pr"` — the external pull request opened with the sas pull request's text at the send, or
      found (an open one keeps its text) (`--etape pr`). Its result: its URL.

  The head stays J (`pinned_head/1`): J is built and checked at time 1 (secret scan, écartés, fast
  forward), a commit added in the sas has passed none of it.

  Every call names the frozen correspondent (`--correspondant`) and hands the CLI the frozen
  destination (`--destination-fichier`): the CLI compares it with the correspondent it reads
  itself, and refuses with exit code 5 when they differ or the correspondent is gone — the check
  the sas makes before the call, again where the push is made.
  """

  @behaviour Fleet.MCP.PodTools.ProjectContribute.Sas.Kind

  alias Fleet.MCP.PodTools.Delegation.Console
  alias Fleet.MCP.PodTools.ProjectContribute

  # The send fetches nothing of the code face: one push, or one pull request call.
  @send_timeout_ms 15 * 60 * 1000

  # `contribute envoyer`'s exit code when the correspondent no longer gives the frozen destination.
  @destination_changed 5

  # The push step's last line: `contribute envoyer: <host>/<push repo> <branch> = J`.
  @pushed ~r/\Acontribute envoyer: (\S+ \S+ = ([0-9a-f]{40}(?:[0-9a-f]{24})?))\s*\z/

  @impl true
  def steps, do: ["poussee", "pr"]

  @impl true
  def pinned_head(rec), do: rec["commit"]

  @impl true
  def run_step(step, rec, ctx, opts) when step in ["poussee", "pr"] do
    argv =
      ["contribute", "envoyer", rec["repo"]] ++
        correspondent(rec) ++
        ["--branche", rec["branch"]] ++
        ["--depot", ctx.depot, "--commit", rec["commit"], "--source", rec["source"]] ++
        ["--titre", ctx.title, "--description-fichier", ctx.text_file] ++
        ["--destination-fichier", ctx.destination_file, "--etape", step]

    outcome(step, rec, cli(opts).(argv, timeout_ms: @send_timeout_ms))
  end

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

  defp result("pr", _rec, last, out) do
    case Regex.run(~r{->\s*(https?://\S+)\s*\z}, last) do
      [_, url] -> {:ok, url}
      nil -> {:error, "l'envoi n'a pas rendu d'url : " <> ProjectContribute.cause_first(out)}
    end
  end

  defp result("poussee", rec, last, out) do
    j = rec["commit"]

    case Regex.run(@pushed, last) do
      [_, pushed, ^j] ->
        {:ok, pushed}

      _ ->
        {:error,
         "la poussée n'a pas rendu sa ligne (J sur la branche) : " <>
           ProjectContribute.cause_first(out)}
    end
  end

  # The correspondent the sas froze: the CLI reads that one, never the project's only one by default.
  defp correspondent(%{"correspondent" => name}) when is_binary(name),
    do: ["--correspondant", name]

  defp correspondent(_rec), do: []

  defp cli(opts), do: Keyword.get(opts, :cli, &Console.run_cli/2)
end
