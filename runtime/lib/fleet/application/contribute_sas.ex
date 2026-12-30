defmodule Fleet.Application.ContributeSas do
  @moduledoc """
  Release door of `lcars tool sas-open`: time 1 of a send, once `lcars contribute run` has built J
  (or `lcars contribute commenter` the head of a comment: `LCARS_SAS_KIND=comment`; or `lcars
  contribute serie` a re-signed series on its base B: `LCARS_SAS_KIND=series`; or `lcars contribute
  fork` the gesture of a fork, `fork.json`: `LCARS_SAS_KIND=fork`) — the sas
  created, the head and its base pushed there, its pull request opened, the record written
  (`Fleet.MCP.PodTools.ProjectContribute.Sas.open/2`). The same door for the gesture typed at a
  terminal and for the one a worker runs: one path.

  Every parameter comes from the ENVIRONMENT (`LCARS_SAS_*`, the destination the sas freezes in
  `LCARS_SAS_CORRESPONDENT` and `LCARS_SAS_DEST_*` as the correspondent gave it to the gesture,
  and `LCARS_CONTRIBUTE_DIR` for the human's contribute directory: a release door runs with
  `HOME=/tmp`), never from the evaluated expression.

  Output: `contribute run: …` (`contribute commenter: …`, `contribute serie: …`, `contribute fork:
  …`) lines, the last one ending in `-> <url of the sas pull request>`, the line a worker reads.
  Exit codes: 0 the sas is open, 3 refused (a previous sas of the same target holds a yes not sent
  yet; a fork while another sas aims at the correspondent, or another sas while a fork does), 1
  anything else — nothing is left behind.
  """

  alias Fleet.MCP.PodTools.ProjectContribute.Sas

  @doc "Release eval entry: `bin/lcars_fleet eval 'Fleet.Application.ContributeSas.eval_open()'`."
  @spec eval_open() :: no_return()
  def eval_open do
    Fleet.ReleaseDoor.claim_stdout!()
    {code, lines} = open(System.get_env())
    Enum.each(lines, fn {device, line} -> IO.puts(device, line) end)
    System.halt(code)
  end

  @doc """
  The door without its halt: the exit code and the lines it prints, each with its device. Starts
  the HTTP pool alone (a tool eval starts no fleet).
  """
  @spec open(%{optional(String.t()) => String.t()}, keyword()) ::
          {non_neg_integer(), [{:stdio | :stderr, String.t()}]}
  def open(env, opts \\ []) do
    case env["LCARS_CONTRIBUTE_DIR"] do
      dir when is_binary(dir) and dir != "" ->
        with_transport(fn ->
          answer(Sas.open(Sas.params_from_env(env), Keyword.put(opts, :dir, dir)))
        end)

      _ ->
        {1, [{:stderr, "contribute run: LCARS_CONTRIBUTE_DIR absent — aucun sas n'est ouvert"}]}
    end
  end

  defp answer({:ok, %{"kind" => "comment"} = rec}) do
    {0,
     [
       {:stdio,
        "contribute commenter: sas #{rec["sas"]} ouvert — RIEN n'est parti chez le tiers : le " <>
          "capitaine lit la PR, corrige la tête s'il veut, l'approuve ou la ferme ; son oui " <>
          "envoie la tête qu'il approuve"},
       {:stdio, "contribute commenter: sas du commentaire #{rec["target"]} -> #{rec["url"]}"}
     ]}
  end

  defp answer({:ok, %{"kind" => "series"} = rec}) do
    {0,
     [
       {:stdio,
        "contribute serie: sas #{rec["sas"]} ouvert — RIEN n'est parti chez le tiers : le " <>
          "capitaine lit chaque commit de la série re-signée, l'approuve ou ferme le sas ; " <>
          "son oui envoie exactement ces commits (tête #{rec["commit"]})"},
       {:stdio, "contribute serie: sas de la série #{rec["branch"]} -> #{rec["url"]}"}
     ]}
  end

  defp answer({:ok, %{"kind" => "fork"} = rec}) do
    {0,
     [
       {:stdio,
        "contribute fork: sas #{rec["sas"]} ouvert — RIEN n'est parti chez le tiers : le " <>
          "capitaine lit le geste (fork.json), le corrige s'il veut, l'approuve ou ferme le sas ; " <>
          "son oui fait le geste de la tête qu'il approuve, puis le correspondant pousse dans le fork"},
       {:stdio, "contribute fork: sas du fork #{rec["target"]} -> #{rec["url"]}"}
     ]}
  end

  defp answer({:ok, rec}) do
    {0,
     [
       {:stdio,
        "contribute run: sas #{rec["sas"]} ouvert — RIEN n'est parti chez le tiers : le " <>
          "capitaine lit la PR, l'approuve, la fusionne ou la ferme ; son oui envoie J " <>
          "(#{rec["commit"]})"},
       {:stdio, "contribute run: sas de la branche #{rec["branch"]} -> #{rec["url"]}"}
     ]}
  end

  defp answer({:refused, why}), do: {3, [{:stderr, "contribute run: " <> why}]}

  defp answer({:error, why}),
    do: {1, [{:stderr, "contribute run: aucun sas n'est ouvert — " <> why}]}

  defp with_transport(fun) do
    with {:ok, _} <- Application.ensure_all_started(:req),
         {:ok, _} <- start_pool() do
      fun.()
    else
      {:error, why} ->
        {1, [{:stderr, "contribute run: la forge est injoignable (#{inspect(why)}) — aucun sas"}]}
    end
  end

  defp start_pool do
    case Supervisor.start_link([Fleet.Forge.finch_spec()], strategy: :one_for_one) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:shutdown, {:failed_to_start_child, _, {:already_started, pid}}}} -> {:ok, pid}
      {:error, _} = err -> err
    end
  end
end
