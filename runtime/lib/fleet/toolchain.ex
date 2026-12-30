defmodule Fleet.Toolchain do
  use Boundary, deps: [Fleet.Labels], exports: []

  @moduledoc """
  Renders toolchain requests and their forge correlation keys for MCP and the reconciler.
  Callers open a PR containing the rendered manifest; human approval precedes reconciliation
  and privileged convergence. This module neither calls the forge nor installs tools.

  ⚠ THIS RAIL SERVES PODS, NOT CI. A pod is sandboxed and reaches the network through an egress
  proxy: an agent cannot download its own toolchain, which is why a privileged, human-approved
  gesture exists at all. A CI job has network — it declares its toolchain with a setup action
  (`erlef/setup-beam`, `actions/setup-*`), the way every forge does it. That the rail does not
  reach the runner is the separation working, not a gap to close.

  `ecosystem` identifies the manifest; `evidence` explains the request to the human approver.
  MCP supplies the input schema, while `validate_form/1` separately requires one of apt
  (container packages), installer (SDK store), or sysroot (target tree). Combining forms
  would bundle distinct effects and leave their execution order unspecified.
  """

  alias Fleet.Labels

  @forms ~w(apt installer sysroot)

  # Opens the part of a manifest written for the human who signs (`declared_effect/1` stops there).
  @evidence_comment "# — POUR L'HUMAIN QUI SIGNE. Jamais lu par l'exécuteur."

  @typedoc "Request map supplied by MCP; field validation is external to this type."
  @type request :: map()

  @doc """
  Renders YAML in stable key order, preserving list order so retries produce reviewable diffs.
  Evidence appears last as a literal block for the human approver. Call `validate_form/1` first;
  rendering itself selects the first map-valued form and does not validate field contents.
  This renderer does not escape quotes, backslashes or newlines in ordinary scalar fields.
  """
  @spec render(request(), keyword()) :: String.t()
  def render(req, meta \\ []) when is_map(req) do
    [
      "# Généré par le rail toolchain — NE PAS ÉDITER À LA MAIN.",
      "# Ce que tu approuves en mergeant : le convergeur appliquera EXACTEMENT ce document,",
      "# au SHA de ce merge, sur tous les conteneurs qui suivent cette branche.",
      "kind: ecosystem_enable",
      "ecosystem: #{yaml_scalar(req["ecosystem"])}",
      form_block(req),
      hosts_block(req["egress_hosts"]),
      requested_by_block(meta),
      evidence_block(req["evidence"])
    ]
    |> Enum.reject(&(&1 == nil))
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  @doc """
  What merging the manifest `new` over the declaration `old` would change. A request REPLACES its
  ecosystem's declaration, and the converger reads its text line by line (`sed`/`awk`, not a YAML
  parser): what it applies is the rendered document above `requested_by` and `evidence`
  (`declared_effect/1`), and only that part is read here — `evidence` is pasted text, never parsed.
    * `:same` — that text is byte-identical: a merge would only rewrite who asked and why.
    * `{:form_change, old_form, new_form}` — a declaration holds one form; changing it is not an
      update.
    * `{:unreadable, :new}` — the request renders to a document that does not read back.
    * `{:update, removed, changed}` — `removed`: what `new` omits of `old`, a field
      (`installer.env_script`) or a list entry (`apt.packages: x`); gone from the declaration, it
      is gone from what the converger applies. `changed`: the fields whose value moves
      (`installer.url: a → b`). An `old` that does not read as a YAML map (edited by hand) is
      `{:update, [], []}`: replacing it with the rendered form is what makes it readable again.
  """
  @spec compare(String.t(), String.t()) ::
          :same
          | {:form_change, String.t(), String.t()}
          | {:unreadable, :new}
          | {:update, [String.t()], [String.t()]}
  def compare(old, new) when is_binary(old) and is_binary(new) do
    if declared_effect(old) == declared_effect(new),
      do: :same,
      else: judge_change(read(old), read(new))
  end

  @doc "Whether a rendered manifest's applied part reads back as a YAML map."
  @spec readable?(String.t()) :: boolean()
  def readable?(text) when is_binary(text), do: match?({:ok, _}, read(text))

  @doc """
  The part of a rendered manifest the converger acts on: everything above `requested_by` and the
  evidence comment, which `render/2` puts last.
  """
  @spec declared_effect(String.t()) :: String.t()
  def declared_effect(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.take_while(
      &(not String.starts_with?(&1, ["requested_by:", @evidence_comment, "evidence:"]))
    )
    |> Enum.join("\n")
    |> String.trim_trailing()
  end

  defp judge_change(_old, :error), do: {:unreadable, :new}
  defp judge_change(:error, _new), do: {:update, [], []}

  defp judge_change({:ok, o}, {:ok, n}) do
    case {form_of(o), form_of(n)} do
      {f, f} -> diff(leaves(o), leaves(n))
      {nil, _} -> {:update, [], []}
      {old_form, new_form} -> {:form_change, old_form, new_form}
    end
  end

  # Only the applied part: an `evidence` pasted verbatim (a trace whose first line is indented)
  # must not make a declaration unreadable, and with it every later drop unguarded.
  defp read(text) do
    case YamlElixir.read_from_string(declared_effect(text)) do
      {:ok, %{} = doc} -> {:ok, doc}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp form_of(doc), do: Enum.find(@forms, &is_map(doc[&1]))

  defp diff({o_fields, o_entries}, {n_fields, n_entries}) do
    gone_fields = for {path, _} <- o_fields, not Map.has_key?(n_fields, path), do: path

    gone_entries =
      for {path, entry} <- MapSet.difference(o_entries, n_entries), do: "#{path}: #{entry}"

    changed =
      for {path, was} <- o_fields,
          Map.has_key?(n_fields, path),
          n_fields[path] != was,
          do: "#{path}: #{was} → #{n_fields[path]}"

    {:update, Enum.sort(gone_fields ++ gone_entries), Enum.sort(changed)}
  end

  # Fields by path with their value, list entries as `{path, entry}`, both read as text (a
  # hand-written `2048` is the rendered `"2048"`). An empty value (`bin:` rendered from `[]`) is
  # no field: filling it later drops nothing.
  defp leaves(doc, prefix \\ "", acc \\ {%{}, MapSet.new()}) do
    Enum.reduce(doc, acc, fn {k, v}, {fields, entries} = acc ->
      path = prefix <> to_string(k)

      case v do
        nil -> acc
        m when is_map(m) -> leaves(m, path <> ".", acc)
        l when is_list(l) -> {fields, Enum.into(l, entries, &{path, entry_text(&1)})}
        x -> {Map.put(fields, path, entry_text(x)), entries}
      end
    end)
  end

  defp entry_text(v) when is_binary(v), do: v
  defp entry_text(v) when is_number(v) or is_atom(v), do: to_string(v)
  defp entry_text(v), do: inspect(v)

  @doc """
  Requires exactly one map-valued apt, installer or sysroot field. The current wire schema
  leaves this exclusivity check to the caller; choosing a form silently would change the request.
  An installer is also checked against what the converger will do with it (`validate_installer/1`).
  No field the converger reads may carry a control character (`evidence` is never read by it).
  """
  @spec validate_form(request()) :: :ok | {:error, {:toolchain_form, String.t()}}
  def validate_form(req) when is_map(req) do
    with :ok <- no_control_chars(Map.take(req, @forms ++ ["egress_hosts"]), "") do
      validate_one_form(req)
    end
  end

  # ⚠ UN SAUT DE LIGNE DANS UN CHAMP DEVIENT DES LIGNES DU MANIFESTE. `render/2` n'echappe rien, et
  # le convergeur lit le texte ligne a ligne : une `version` portant « \nrequested_by: x\negress_hosts:
  # \n  - h » ajoutait un hote que le convergeur lit et que `compare/2`, qui s'arrete a
  # `requested_by:`, ne voyait pas.
  defp no_control_chars(v, path) when is_map(v),
    do: first_error(v, fn {k, x} -> no_control_chars(x, path <> to_string(k) <> ".") end)

  defp no_control_chars(v, path) when is_list(v),
    do: first_error(v, &no_control_chars(&1, path))

  defp no_control_chars(v, path) when is_binary(v) do
    if v =~ ~r/[\x00-\x1F\x7F]/,
      do:
        {:error,
         {:toolchain_form,
          "`#{String.trim_trailing(path, ".")}` porte un caractère de contrôle (saut de ligne, " <>
            "tabulation…) — il se rendrait en lignes que le convergeur lirait"}},
      else: :ok
  end

  defp no_control_chars(_v, _path), do: :ok

  defp first_error(enum, check) do
    Enum.reduce_while(enum, :ok, fn x, :ok ->
      case check.(x) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp validate_one_form(req) do
    case Enum.filter(@forms, &is_map(req[&1])) do
      ["installer"] ->
        validate_installer(req["installer"])

      [_one] ->
        :ok

      [] ->
        {:error,
         {:toolchain_form,
          "aucune forme déclarée — il en faut exactement une parmi #{Enum.join(@forms, ", ")}"}}

      many ->
        {:error,
         {:toolchain_form,
          "#{length(many)} formes déclarées (#{Enum.join(many, ", ")}) — il en faut exactement " <>
            "une : elles agissent sur des endroits différents, et deux dans un même diff feraient " <>
            "approuver un effet pour un autre"}}
    end
  end

  @archives ~w(zip tar.gz tar.xz)
  @archive_url ~r/\.(zip|tar|tar\.gz|tgz|tar\.xz|txz|tar\.bz2|tbz2|tar\.zst|tzst|7z)\z/
  @bin_dir ~r/\A[A-Za-z0-9._-]+(\/[A-Za-z0-9._-]+)*\z/

  # ⚠ UNE ARCHIVE N'EST PAS UN SCRIPT. Sans `archive`, le convergeur joue l'url par `sh` : un zip y
  # echoue a chaque passe (beta, 2026-09-26 -> 10-03, Ghidra et ESP-IDF). Refuse ICI, l'agent le lit
  # tout de suite ; le convergeur porte la meme garde pour un manifeste pose a la main.
  defp validate_installer(inst) do
    Enum.find_value(
      [
        &env_script_refusal/1,
        &run_refusal/1,
        &args_refusal/1,
        &archive_refusal/1,
        &bin_refusal/1
      ],
      :ok,
      & &1.(inst)
    )
  end

  # `run: binary`: an official ELF installer (rustup-init), executed by the converger WITHOUT a
  # shell, with exactly the `args` of the manifest. The converger refuses the same combinations
  # (exit 2, which freezes the head for every ecosystem): refused here, the pod reads it at once.
  defp run_refusal(inst) do
    case {inst["run"], inst["archive"]} do
      {nil, _} ->
        nil

      {"binary", nil} ->
        nil

      {"binary", _archive} ->
        {:error,
         {:toolchain_form,
          "`run: binary` et `archive` s'excluent — un binaire s'exécute, une archive s'extrait"}}

      {other, _} ->
        {:error,
         {:toolchain_form, "run #{inspect(other)} refusé — `binary`, ou absent pour un script"}}
    end
  end

  # The converger's pattern, character for character: nothing a shell would read otherwise.
  @installer_arg ~r/\A[A-Za-z0-9._+=:,@\/-]+\z/

  defp args_refusal(%{"args" => args} = inst) when is_list(args) and args != [] do
    bad = Enum.find(args, &(not is_binary(&1) or not Regex.match?(@installer_arg, &1)))

    case {bad, inst["run"]} do
      {nil, "binary"} ->
        nil

      {nil, _run} ->
        {:error,
         {:toolchain_form,
          "`args` sans `run: binary` — seuls les installeurs binaires reçoivent des arguments"}}

      {_bad, _run} ->
        {:error,
         {:toolchain_form,
          "argument d'installeur refusé #{inspect(bad)} — lettres, chiffres et " <>
            ". _ + = : , @ / - seulement (ni espace, ni quote, ni métacaractère du shell)"}}
    end
  end

  defp args_refusal(%{"args" => args}) when not is_nil(args) and not is_list(args),
    do: {:error, {:toolchain_form, "`args` est une liste d'arguments"}}

  defp args_refusal(_inst), do: nil

  # Sourced in root by the converger: a path relative to the tree, never one that climbs out.
  defp env_script_refusal(%{"env_script" => script}) when not is_nil(script) do
    unless is_binary(script) and bin_dir?(script) do
      {:error,
       {:toolchain_form,
        "env_script refusé #{inspect(script)} — un chemin relatif à l'arbre installé, sans « .. »"}}
    end
  end

  defp env_script_refusal(_inst), do: nil

  defp archive_refusal(inst) do
    archive = inst["archive"]
    # Read as the converger reads it: without its query or fragment, without case.
    url = (inst["url"] || "") |> String.split(["?", "#"], parts: 2) |> hd() |> String.downcase()

    cond do
      archive not in [nil | @archives] ->
        {:error,
         {:toolchain_form, "archive « #{archive} » inconnue — #{Enum.join(@archives, ", ")}"}}

      is_nil(archive) and Regex.match?(@archive_url, url) ->
        {:error,
         {:toolchain_form,
          "l'url est une ARCHIVE : déclare `archive` (#{Enum.join(@archives, ", ")}) — sans lui, " <>
            "elle serait jouée comme un script d'installation"}}

      true ->
        nil
    end
  end

  defp bin_refusal(inst) do
    case Enum.find(List.wrap(inst["bin"]), &(not is_binary(&1) or not bin_dir?(&1))) do
      nil ->
        nil

      bad ->
        {:error,
         {:toolchain_form,
          "dossier `bin` refusé #{inspect(bad)} — un chemin relatif à l'arbre installé, sans « .. »"}}
    end
  end

  defp bin_dir?(dir),
    do: Regex.match?(@bin_dir, dir) and ".." not in String.split(dir, "/")

  # Request branches are a named family on the system repo, and the ONLY branches the runtime ever
  # creates there; the reconciler deletes them once their PR is merged or refused. A `/` after the
  # protected name is impossible in git (a ref cannot be both a file and a directory), hence `-`.
  @request_prefix "tool_request-"

  @doc """
  The request branch name for a work item and an ecosystem — stable, so a retry lands on the SAME
  branch instead of opening a second pull request for one need.

  ⚠ THE ECOSYSTEM IS PART OF THE NAME. One branch per requester gathered every later request into
  the first one's PR: beta's `[toolchain] esp-idf (anticipation)` carried four manifests (esp-idf,
  ghidra, java, node) under a title naming one, and each later request failed to open its own PR.
  """
  @spec branch_for(String.t(), String.t()) :: String.t()
  def branch_for(work_item_id, ecosystem) when is_binary(work_item_id) and is_binary(ecosystem),
    do: @request_prefix <> slug(work_item_id) <> "-" <> slug(ecosystem)

  @doc """
  True for a branch of the request family — what the reconciler may delete once drained. Never
  the protected branch itself, never a branch of another family.
  """
  @spec request_branch?(String.t()) :: boolean()
  def request_branch?(name) when is_binary(name),
    do: String.starts_with?(name, @request_prefix) and name != @request_prefix

  @doc """
  Stable branch for a request without a work item, using a pod-specific prefix.
  The prefix distinguishes equal pod/work-item slugs; it does not guarantee uniqueness for
  arbitrary inputs (a work-item slug beginning with `pod-` can overlap this namespace).
  """
  @spec branch_for_pod(String.t(), String.t()) :: String.t()
  def branch_for_pod(pod_id, ecosystem) when is_binary(pod_id) and is_binary(ecosystem),
    do: @request_prefix <> "pod-" <> slug(pod_id) <> "-" <> slug(ecosystem)

  # Collapse byte-wise replacements of non-ASCII characters into readable separators.
  # Slugging is lossy: distinct input keys can produce the same branch suffix.
  defp slug(key) do
    key
    |> String.replace(~r/[^A-Za-z0-9._-]/, "-")
    |> String.replace(~r/-{2,}/, "-")
    |> String.trim("-")
  end

  @doc """
  Sysadmin repository: `:lcars_fleet, :pilot_ops_repo`, default `lcars/_ops`.
  Keep this key/default aligned with IncidentRegistry.Escalation so requests and incidents
  reach the same repo. The reader is repeated because MCP cannot depend on Pilot.
  """
  @spec ops_repo() :: String.t()
  def ops_repo, do: Application.get_env(:lcars_fleet, :pilot_ops_repo, "lcars/_ops")

  @doc """
  Protected manifest branch, fixed by design as `tool_request`.
  Provisioning, protection, convergence and the BEAM must agree; the contract checker
  `toolchain.branch_single_source` checks the shell copies against this name. Do not add a
  setting read by only part of that chain. This branch is separate from runtime-writable ops:
  protecting ops would break incident-registry writes.
  """
  @spec branch() :: String.t()
  def branch, do: "tool_request"

  @doc """
  One manifest path per ecosystem, so later requests amend the same declaration.
  The caller must validate the ecosystem before using it as this path component.
  """
  @spec manifest_path(String.t()) :: String.t()
  def manifest_path(ecosystem) when is_binary(ecosystem),
    do: "ops/toolchains.d/" <> ecosystem <> ".yaml"

  @doc """
  Parses an integer from `issue-<n>`, otherwise `:error`.
  Mirrors Fleet.Pilot.IssueId's format across a dependency boundary; keep the round-trip witness.
  """
  @spec workitem_issue_number(String.t() | nil) :: {:ok, integer()} | :error
  def workitem_issue_number("issue-" <> rest) do
    case Integer.parse(rest) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  def workitem_issue_number(_), do: :error

  @doc """
  Hidden issue-body marker linking a work item to its PR, preserved on the forge across restarts.
  """
  @spec marker(integer()) :: String.t()
  def marker(pr) when is_integer(pr), do: "<!-- lcars-toolchain:#{pr} -->"

  @doc """
  Hidden PR-body marker linking back to the waiting issue. The reconciler needs it for
  closure without merge, which does not move the protected branch head.
  """
  @spec workitem_marker(String.t(), integer()) :: String.t()
  def workitem_marker(repo, issue) when is_binary(repo) and is_integer(issue),
    do: "<!-- lcars-toolchain-workitem:#{repo}##{issue} -->"

  @doc """
  Reads a `workitem_marker/2` back from a PR body. `:error` when absent or malformed — a PR toward
  the protected branch that carries no marker is not OURS (posée à la main) : le drain la saute.
  """
  @spec parse_workitem_marker(String.t() | nil) :: {:ok, String.t(), integer()} | :error
  def parse_workitem_marker(body) when is_binary(body) do
    case Regex.run(~r/<!-- lcars-toolchain-workitem:([^#\s]+)#(\d+) -->/, body) do
      [_, repo, n] -> {:ok, repo, String.to_integer(n)}
      _ -> :error
    end
  end

  def parse_workitem_marker(_), do: :error

  @doc """
  Label for work awaiting a toolchain request, defined by `Fleet.Labels.awaits_toolchain/0`.
  """
  @spec waiting_label() :: String.t()
  def waiting_label, do: Labels.awaits_toolchain()

  defp form_block(req) do
    Enum.find_value(@forms, fn form ->
      case req[form] do
        m when is_map(m) -> form <> ":\n" <> map_block(m, "  ")
        _ -> nil
      end
    end)
  end

  defp hosts_block(nil), do: nil
  defp hosts_block([]), do: nil

  defp hosts_block(hosts) when is_list(hosts),
    do: "egress_hosts:\n" <> Enum.map_join(hosts, "\n", &("  - " <> yaml_scalar(&1)))

  defp requested_by_block(meta) do
    fields =
      [issue: meta[:issue], role: meta[:role], work_item: meta[:work_item_id]]
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)

    case fields do
      [] ->
        nil

      f ->
        "requested_by:\n" <> Enum.map_join(f, "\n", fn {k, v} -> "  #{k}: #{yaml_scalar(v)}" end)
    end
  end

  # A literal block preserves diagnostic quotes, colons and backslashes without scalar escaping.
  defp evidence_block(nil), do: nil
  defp evidence_block(""), do: nil

  defp evidence_block(text) when is_binary(text) do
    body =
      text
      |> String.split("\n")
      |> Enum.map_join("\n", &("  " <> &1))

    # `|2-`, AN EXPLICIT INDENTATION: without it YAML takes the block's indentation from its first
    # line, and a trace pasted verbatim whose first line is indented breaks the whole document.
    @evidence_comment <> "\nevidence: |2-\n" <> body
  end

  defp map_block(map, indent) do
    map
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.map_join("\n", fn
      {k, v} when is_list(v) ->
        "#{indent}#{k}:\n" <> Enum.map_join(v, "\n", &("#{indent}  - " <> yaml_scalar(&1)))

      {k, v} ->
        "#{indent}#{k}: #{yaml_scalar(v)}"
    end)
  end

  # Quote numeric-looking strings such as versions. This is not a general YAML escaper;
  # some MCP fields (version, sources, paths) accept strings without character restrictions.
  defp yaml_scalar(v) when is_integer(v), do: Integer.to_string(v)

  defp yaml_scalar(v) when is_binary(v) do
    if Regex.match?(~r/\A[A-Za-z][A-Za-z0-9._\/-]*\z/, v), do: v, else: "\"" <> v <> "\""
  end

  defp yaml_scalar(v), do: "\"" <> to_string(v) <> "\""
end
