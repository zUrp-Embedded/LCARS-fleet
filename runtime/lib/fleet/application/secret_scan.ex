defmodule Fleet.Application.SecretScan do
  @moduledoc """
  Release door of `lcars tool secret-scan`: the secrets and forbidden file names a tree adds over
  another, scanned by the delivery scan's own patterns (`Fleet.Workflow.Deliverable`), for a
  publication that puts out a tree (`lcars publish run`).

  Every parameter comes from the ENVIRONMENT, never from the evaluated expression: a path a pod
  named would otherwise become Elixir code evaluated on the host under the human's identity.

    * `LCARS_SCAN_GIT_DIR` — the repository holding both trees;
    * `LCARS_SCAN_FROM` — the tree before (empty or absent: a first publication);
    * `LCARS_SCAN_TO` — the tree published;
    * `LCARS_SCAN_ADMIT` — exact paths admitted, one per line: shown, not blocking. An admission
      covers the whole path (its other matches are not shown). A path holding a newline or a
      character the report escapes cannot be admitted: it stays refused, and the file is renamed.

  Output, one line per finding: `<admis|REFUS>\\t<path>\\t<kind>\\t<line>\\t<masked excerpt>`, what a
  terminal would interpret escaped (a path is attacker-chosen text printed on a terminal). Exit
  codes: 0 no finding left unadmitted, 3 at least one, 1 the scan could not run (never a clean
  result).
  """

  @hex ~r/\A[0-9a-f]{40,64}\z/

  @doc "Release eval entry: `bin/lcars_fleet eval 'Fleet.Application.SecretScan.eval_main()'`."
  @spec eval_main() :: no_return()
  def eval_main do
    Fleet.ReleaseDoor.claim_stdout!()

    case run(System.get_env()) do
      {:ok, lines, verdict} ->
        Enum.each(lines, &IO.puts/1)
        System.halt(if verdict == :clean, do: 0, else: 3)

      {:error, message} ->
        IO.puts(:stderr, "secret-scan: #{message}")
        System.halt(1)
    end
  end

  @doc """
  The door without its I/O: reads the parameters from `env` and returns the report lines and the
  verdict (`:clean` | `:refused`), or `{:error, message}`.
  """
  @spec run(%{optional(String.t()) => String.t()}) ::
          {:ok, [String.t()], :clean | :refused} | {:error, String.t()}
  def run(env) do
    with {:ok, git_dir} <- git_dir(env),
         {:ok, from} <- tree(env, "LCARS_SCAN_FROM", :empty),
         {:ok, to} <- tree(env, "LCARS_SCAN_TO", nil),
         {:ok, findings} <- scan(git_dir, from, to) do
      admitted = admitted(env)
      lines = Enum.map(findings, &line(&1, admitted))
      refused? = Enum.any?(findings, &(not MapSet.member?(admitted, &1.path)))
      {:ok, lines, if(refused?, do: :refused, else: :clean)}
    end
  end

  defp git_dir(env) do
    case Map.get(env, "LCARS_SCAN_GIT_DIR", "") do
      "" ->
        {:error, "LCARS_SCAN_GIT_DIR absent"}

      dir ->
        if File.dir?(dir),
          do: {:ok, dir},
          else: {:error, "#{inspect(dir)} n'est pas un repertoire"}
    end
  end

  defp tree(env, key, default) do
    case {Map.get(env, key, ""), default} do
      {"", nil} ->
        {:error, "#{key} absent"}

      {"", fallback} ->
        {:ok, fallback}

      {value, _} ->
        if Regex.match?(@hex, value),
          do: {:ok, value},
          else: {:error, "#{key} n'est pas un identifiant d'objet"}
    end
  end

  defp scan(git_dir, from, to) do
    case Fleet.Workflow.Deliverable.scan_tree_change(git_dir, from, to) do
      {:ok, findings} -> {:ok, findings}
      {:error, reason} -> {:error, "scan impossible (#{inspect(reason)})"}
    end
  end

  defp admitted(env) do
    env
    |> Map.get("LCARS_SCAN_ADMIT", "")
    |> String.split("\n", trim: true)
    |> MapSet.new()
  end

  defp line(%{path: path, kind: kind, line: n, excerpt: excerpt}, admitted) do
    verdict = if MapSet.member?(admitted, path), do: "admis", else: "REFUS"
    Enum.join([verdict, printable(path), kind, Integer.to_string(n), printable(excerpt)], "\t")
  end

  # What a terminal would interpret is shown escaped, one escape per code point: C0 controls (ESC,
  # CR, TAB…), DEL, C1 controls (U+009B is a CSI on UTF-8 terminals), the bidi overrides and
  # isolates, and the backslash itself — so two paths never print the same. Invalid UTF-8 is shown
  # as its bytes.
  defp printable(text) do
    if String.valid?(text),
      do: text |> String.to_charlist() |> Enum.map_join(&escape/1),
      else: inspect(text, binaries: :as_binaries)
  end

  defp escape(?\\), do: "\\\\"

  defp escape(c)
       when c < 0x20 or c in 0x7F..0x9F or c in 0x202A..0x202E or c in 0x2066..0x2069 do
    if c < 0x100,
      do: "\\x" <> String.downcase(Base.encode16(<<c>>)),
      else: "\\u" <> String.pad_leading(Integer.to_string(c, 16), 4, "0")
  end

  defp escape(c), do: <<c::utf8>>
end
