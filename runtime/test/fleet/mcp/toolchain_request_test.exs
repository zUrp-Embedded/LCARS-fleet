defmodule Fleet.MCP.ToolchainRequestTest do
  @moduledoc """
  Direct toolchain calls with real TaskQueue and a recording writer stub check
  channel-derived addresses, anticipation without work, and queue reads without assignment.
  No socket authorization, actual merge/protection or redispatch is exercised.
  """
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools.Delegation.Toolchain
  alias Fleet.TaskQueue

  # Caller-process state scripts writer outcomes. Recorded messages check presence;
  # selective receives below do not prove branch/file/PR call order.
  defmodule Writer do
    @behaviour Fleet.MCP.PodTools.Delegation.ForgeWriter

    # As Gitea does: a branch cut from the base carries the base's files; one already there keeps
    # its own.
    @impl true
    def create_branch(repo, branch, base, _opts) do
      send(self(), {:create_branch, repo, branch, base})

      if Process.get({:file, branch}) == nil and Process.get({:file, base}) != nil,
        do: Process.put({:file, branch}, Process.get({:file, base}))

      Process.get(:create_branch_result, {:ok, %{}})
    end

    # The files the forge holds, per ref (`{:file, ref}` in the caller's process): absent by default.
    @impl true
    def get_file(_repo, _path, opts) do
      send(self(), {:get_file, opts[:ref]})

      case {Process.get(:get_file_result), Process.get({:file, opts[:ref]})} do
        {{:error, _} = failed, _} -> failed
        {nil, nil} -> {:error, :not_found}
        {nil, file} -> {:ok, file}
      end
    end

    # As Gitea answers: a write over a file already on the branch needs ITS blob sha, else 422.
    @impl true
    def put_file(repo, path, content, opts) do
      send(self(), {:put_file, repo, path, content, opts[:branch]})
      send(self(), {:put_sha, opts[:sha]})

      given = opts[:sha]

      case Process.get({:file, opts[:branch]}) do
        nil -> store(opts[:branch], content)
        %{sha: ^given} -> store(opts[:branch], content)
        _ -> {:error, {:http, 422, "repository file already exists [path: #{path}]"}}
      end
    end

    defp store(branch, content) do
      sha = "sha-" <> Integer.to_string(:erlang.phash2(content))
      Process.put({:file, branch}, %{content: content, sha: sha})
      {:ok, %{}}
    end

    @impl true
    def schedule_auto_merge(repo, index, _opts) do
      send(self(), {:auto_merge_armed, repo, index})
      :ok
    end

    @impl true
    def add_label(repo, issue, label, _opts) do
      send(self(), {:add_label, repo, issue, label})
      Process.get(:add_label_result, {:ok, %{}})
    end

    @impl true
    def post_comment(repo, issue, body, _opts) do
      send(self(), {:post_comment, repo, issue, body})
      Process.get(:post_comment_result, {:ok, %{}})
    end

    @impl true
    def open_pr(repo, head, base, title, opts) do
      send(self(), {:open_pr, repo, head, base, title, Keyword.get(opts, :body, "")})

      # Follow the canonical bare-number result; a map stub previously hid a nil wire PR id.
      {:ok, 412}
    end
  end

  setup do
    prev = Application.get_env(:lcars_fleet, :mcp_forge_client)
    Application.put_env(:lcars_fleet, :mcp_forge_client, Writer)

    # L'ADRESSE du work-item vient de l'IDENTITÉ du pod (le canal) : le résolveur est la couture.
    prev_resolver = Application.get_env(:lcars_fleet, :mcp_pod_resolver)

    Application.put_env(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "engineer", repo: "fleet/morse"}}
    end)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:lcars_fleet, :mcp_forge_client, prev),
        else: Application.delete_env(:lcars_fleet, :mcp_forge_client)

      if prev_resolver,
        do: Application.put_env(:lcars_fleet, :mcp_pod_resolver, prev_resolver),
        else: Application.delete_env(:lcars_fleet, :mcp_pod_resolver)
    end)

    :ok
  end

  defp req(extra \\ %{}) do
    Map.merge(
      %{
        "ecosystem" => "python",
        "evidence" => "ModuleNotFoundError: No module named 'yaml'",
        "apt" => %{"packages" => ["python3-yaml"]}
      },
      extra
    )
  end

  defp enqueue!(pod_id) do
    {:ok, item} =
      TaskQueue.enqueue(pod_id, %{
        # Le format REEL (Pilot.IssueId.compose) — un "412" nu serait refuse par le miroir.
        issue_id: "issue-412",
        role: "engineer",
        brief: "compile le module morse"
      })

    item
  end

  describe "l'identité vient du canal, jamais des arguments" do
    test "sans `pod_id`, la demande est refusée — et typée" do
      # Un manifeste dont on ne connaît pas l'origine est un manifeste qu'aucun humain ne peut
      # juger et qu'aucun merge ne se laisse retracer.
      assert {:error, :pod_id_required} = Toolchain.request_toolchain(req(), nil)
      assert {:error, :pod_id_required} = Toolchain.request_toolchain(req(), "")
    end

    test "un pod sans work-item ET sans identité résolvable est refusé — typé" do
      # L'ABSENCE DE TICKET N'EST PLUS UN REFUS, l'absence d'IDENTITÉ l'est toujours : le manifeste
      # porte le rôle du demandeur, et un rôle inconnu rend la demande injugeable.
      Application.put_env(:lcars_fleet, :mcp_pod_resolver, fn _ -> {:error, :pod_unknown} end)

      assert {:error, :pod_unknown} =
               Toolchain.request_toolchain(req(), "pod-sans-item-#{System.unique_integer()}")
    end
  end

  describe "l'anticipation — une demande qu'aucun ticket ne porte" do
    # Anticipation must be usable before any work item exists, matching the architect grant.

    setup do
      Application.put_env(:lcars_fleet, :mcp_pod_resolver, fn _ ->
        {:ok, %{role: "architect", repo: "fleet/hello-world"}}
      end)

      :ok
    end

    test "un pod sans work-item ouvre quand même la PR" do
      pod = "architect-hello-#{System.unique_integer([:positive])}"

      assert {:ok, %{"status" => "toolchain_requested", "ecosystem" => "python", "pr" => 412}} =
               Toolchain.request_toolchain(req(), pod)

      assert_received {:open_pr, _repo, _head, _base, "[toolchain] python (anticipation)", _body}
    end

    test "la branche est celle du POD, dans un espace de noms qui ne croise pas les work-items" do
      pod = "architect-hello-#{System.unique_integer([:positive])}"
      {:ok, _} = Toolchain.request_toolchain(req(), pod)

      expected = Fleet.Toolchain.branch_for_pod(pod, "python")
      assert_received {:create_branch, _repo, ^expected, _base}
      assert String.starts_with?(expected, "tool_request-pod-")

      # Le préfixe SÉPARE : deux clés d'espaces de noms indépendants ne peuvent pas atterrir sur
      # une même branche et s'écraser l'une l'autre.
      refute expected == Fleet.Toolchain.branch_for(pod, "python")
    end

    # UNE branche, donc UNE PR, par demandeur et par ecosysteme : une demande corrigee avant le merge
    # reecrit la sienne. Une branche par contenu ouvrait une PR de plus a chaque reformulation, et le
    # ticket restait verrouille tant que la perimee n'etait pas fermee a la main.
    test "une seconde demande du même pod, avant le merge, réécrit SA branche avec son sha" do
      pod = "architect-encore-#{System.unique_integer([:positive])}"
      branch = Fleet.Toolchain.branch_for_pod(pod, "python")
      {:ok, _} = Toolchain.request_toolchain(req(), pod)
      assert_received {:put_sha, nil}
      %{sha: first_sha} = Process.get({:file, branch})

      {:ok, _} =
        Toolchain.request_toolchain(req(%{"apt" => %{"packages" => ["python3-venv"]}}), pod)

      assert_received {:create_branch, _, ^branch, _}
      assert_received {:create_branch, _, ^branch, _}
      assert_received {:put_sha, ^first_sha}
      assert Process.get({:file, branch}).content =~ "python3-venv"
    end

    test "AUCUN verrou, AUCUN commentaire — il n'y a pas de ticket à mettre en attente" do
      pod = "architect-hello-#{System.unique_integer([:positive])}"
      {:ok, _} = Toolchain.request_toolchain(req(), pod)

      refute_received {:add_label, _, _, _}
      refute_received {:post_comment, _, _, _}
    end

    test "le corps de PR ne porte PAS de marqueur de work-item, et le dit" do
      pod = "architect-hello-#{System.unique_integer([:positive])}"
      {:ok, _} = Toolchain.request_toolchain(req(), pod)

      assert_received {:open_pr, _repo, _head, _base, _title, body}

      # No workitem marker means the reconciler has no associated issue to drain.
      assert :error = Fleet.Toolchain.parse_workitem_marker(body)

      # Et un admin qui merge doit savoir qu'il n'attend personne : une PR d'anticipation qui
      # ressemblerait à une PR de déblocage ferait espérer un re-dispatch qui n'arrivera jamais.
      assert body =~ "ANTICIPÉE"
      assert body =~ "AUCUN ticket en attente"
    end

    test "le manifeste porte le rôle du demandeur, sans issue ni work-item" do
      pod = "architect-hello-#{System.unique_integer([:positive])}"
      {:ok, _} = Toolchain.request_toolchain(req(), pod)

      assert_received {:put_file, _repo, "ops/toolchains.d/python.yaml", content, _branch}
      assert content =~ "role: architect"
      refute content =~ "work_item:"
      refute content =~ "issue:"
    end
  end

  describe "la lecture du work-item ne MUTE rien" do
    test "l'item reste `pending` — pas d'assignation fantôme" do
      pod = "pod-lecture-#{System.unique_integer([:positive])}"
      item = enqueue!(pod)
      assert item.state == :pending

      {:ok, _} = Toolchain.request_toolchain(req(), pod)

      # get_for_pod would assign and record a poll; this request must only inspect the queue.
      still = Enum.find(TaskQueue.list_active(), &(&1.id == item.id))
      assert still.state == :pending
      assert is_nil(still.assigned_at)
    end
  end

  describe "la forme, et ce qui part sur la forge" do
    test "deux formes déclarées : refus, aucune écriture" do
      pod = "pod-2formes-#{System.unique_integer([:positive])}"
      enqueue!(pod)

      bad = req(%{"sysroot" => %{"arch" => "arm64", "sources" => [], "packages" => []}})

      assert {:error, {:toolchain_form, _}} = Toolchain.request_toolchain(bad, pod)
      refute_received {:create_branch, _, _, _}
      refute_received {:put_file, _, _, _, _}
    end

    # ⚠ UN REFUS NE LAISSE PLUS DE BRANCHE DERRIERE LUI. Mesure du 2026-09-19 sur le banc 2005 : la
    # branche etait creee AVANT que l'adresse du work-item ne soit resolue, et un pod sans depot
    # lie laissait un `tool_request-<id>` sans manifeste ni PR — les `lcars/toolchain-*` orphelines
    # de LCARS-beta. L'adresse ne demande rien a la forge : la resoudre d'abord ne coute rien.
    test "depot du pod NON lie : refus typé, et AUCUNE branche n'est creee" do
      pod = "pod-sans-depot-#{System.unique_integer([:positive])}"
      enqueue!(pod)
      Application.put_env(:lcars_fleet, :mcp_pod_resolver, fn _ -> {:ok, %{role: "engineer"}} end)

      assert {:error, :pod_repo_unbound} = Toolchain.request_toolchain(req(), pod)

      refute_received {:create_branch, _, _, _}
      refute_received {:put_file, _, _, _, _}
      refute_received {:open_pr, _, _, _, _, _}
    end

    test "la séquence est branche -> fichier -> PR, et le fichier va sur la BRANCHE" do
      pod = "pod-sequence-#{System.unique_integer([:positive])}"
      item = enqueue!(pod)

      assert {:ok, %{"status" => "toolchain_requested", "pr" => 412}} =
               Toolchain.request_toolchain(req(), pod)

      branch = Fleet.Toolchain.branch_for(item.id, "python")
      base = Fleet.Toolchain.branch()

      # These selective receives verify call arguments, not order. The manifest must target
      # the request branch rather than the base consumed by reconciliation.
      assert_received {:create_branch, _repo, ^branch, ^base}
      assert_received {:put_file, _repo, "ops/toolchains.d/python.yaml", content, ^branch}
      assert_received {:open_pr, _repo, ^branch, ^base, "[toolchain] python", pr_body}

      # Le lien INVERSE : le corps de la PR nomme le work-item — c'est ce que la seconde passe du
      # réconciliateur lit pour drainer quand la PR se ferme sans faire bouger la branche.
      assert {:ok, "fleet/morse", 412} = Fleet.Toolchain.parse_workitem_marker(pr_body)

      assert content =~ "kind: ecosystem_enable"
      assert content =~ "ecosystem: python"
      # La traçabilité voyage AVEC le document : le merge doit pouvoir être retracé au ticket.
      # (Non cité : `issue-412` commence par une lettre — la citation de yaml_scalar ne vaut que
      # pour les scalaires à tête de chiffre.)
      assert content =~ ~s(issue: issue-412)
      assert content =~ "work_item: "
    end

    test "une branche déjà là n'est pas une erreur — c'est le second appel du même besoin" do
      pod = "pod-retry-#{System.unique_integer([:positive])}"
      enqueue!(pod)
      Process.put(:create_branch_result, {:error, {:http, 409, "already exists"}})

      # Verify this simulated branch conflict still reaches the write, not real PR deduplication.
      assert {:ok, %{"pr" => 412}} = Toolchain.request_toolchain(req(), pod)
      assert_received {:put_file, _, _, _, _}
    end

    test "le manifeste est keyé sur l'écosystème, pas sur la demande" do
      pod = "pod-eco-#{System.unique_integer([:positive])}"
      enqueue!(pod)

      {:ok, _} = Toolchain.request_toolchain(req(%{"ecosystem" => "rust"}), pod)
      assert_received {:put_file, _, "ops/toolchains.d/rust.yaml", _, _}
    end
  end

  # Beta, 2026-10-03 : Ghidra merge sans `bin`, la demande corrigee recevait de la forge
  # « 422 repository file already exists » — l'ecriture sans sha d'un fichier deja la. Toute
  # correction d'une declaration mergee finissait en edition a la main.
  describe "un outil DÉJÀ déclaré — la demande le met à jour" do
    setup do
      Application.put_env(:lcars_fleet, :mcp_pod_resolver, fn _ ->
        {:ok, %{role: "architect", repo: "fleet/maelstrom"}}
      end)

      :ok
    end

    # The declaration merged earlier, as the rail rendered it, on the base (a request branch cut
    # from it carries it, same blob, same sha — the writer double does as Gitea does).
    defp merged!(packages, evidence \\ "ModuleNotFoundError: yaml") do
      merged_doc!(
        Fleet.Toolchain.render(
          req(%{"apt" => %{"packages" => packages}, "evidence" => evidence}),
          role: "engineer"
        )
      )
    end

    defp merged_doc!(old),
      do: Process.put({:file, Fleet.Toolchain.branch()}, %{content: old, sha: "sha-ancienne"})

    defp more(packages), do: req(%{"apt" => %{"packages" => packages}})

    test "un outil déclaré, corrigé : écrit AVEC son sha (plus de 422), et la PR dit « Mise à jour »" do
      pod = "architect-maj-#{System.unique_integer([:positive])}"
      args = more(["python3-yaml", "python3-venv"])
      branch = Fleet.Toolchain.branch_for_pod(pod, "python")
      merged!(["python3-yaml"])

      assert {:ok, %{"status" => "toolchain_requested", "pr" => 412}} =
               Toolchain.request_toolchain(args, pod)

      assert_received {:put_file, _, "ops/toolchains.d/python.yaml", content, ^branch}
      assert content =~ "python3-venv"
      assert_received {:put_sha, "sha-ancienne"}
      assert_received {:open_pr, _, ^branch, _, _, body}
      assert body =~ "Mise à jour"
    end

    test "un outil neuf : écrit sans sha, et la PR ne parle pas de mise à jour" do
      pod = "architect-neuf-#{System.unique_integer([:positive])}"
      {:ok, _} = Toolchain.request_toolchain(req(), pod)

      assert_received {:put_sha, nil}
      assert_received {:open_pr, _, _, _, _, body}
      refute body =~ "Mise à jour"
    end

    test "le MÊME effet (seuls evidence et demandeur changent) : refus nommé, rien n'est créé" do
      pod = "architect-pareil-#{System.unique_integer([:positive])}"
      merged!(["python3-yaml"], "une autre erreur, collée par un autre pod")

      assert {:error, {:toolchain_unchanged, why}} =
               Toolchain.request_toolchain(more(["python3-yaml"]), pod)

      assert why =~ "rien à"
      refute_received {:create_branch, _, _, _}
      refute_received {:put_file, _, _, _, _}
      refute_received {:open_pr, _, _, _, _, _}
    end

    test "une demande qui RETIRE une entrée déclarée : refus qui nomme ce qui est déclaré" do
      pod = "architect-retire-#{System.unique_integer([:positive])}"
      merged!(["python3-dev", "python3-yaml"])

      assert {:error, {:toolchain_removes, why}} =
               Toolchain.request_toolchain(more(["python3-yaml"]), pod)

      assert why =~ "apt.packages: python3-dev"
      refute why =~ "apt.packages: python3-yaml"
      # Le pod ne lit pas la forge : le refus lui rend la déclaration a reprendre ENTIERE.
      assert why =~ "Déclaration actuelle"
      assert why =~ "- python3-dev"
      refute why =~ "ModuleNotFoundError"
      refute_received {:create_branch, _, _, _}
      refute_received {:put_file, _, _, _, _}
    end

    test "un retrait VOULU (`replace: true`) passe, et la PR le nomme en tête pour l'admin" do
      pod = "architect-voulu-#{System.unique_integer([:positive])}"
      merged!(["python3-dev", "python3-yaml"])

      assert {:ok, %{"pr" => 412}} =
               Toolchain.request_toolchain(Map.put(more(["python3-yaml"]), "replace", true), pod)

      assert_received {:put_file, _, _, content, _}
      refute content =~ "python3-dev"
      refute content =~ "replace"
      assert_received {:open_pr, _, _, _, _, body}
      assert body =~ "RETIRE"
      assert body =~ "`apt.packages: python3-dev`"
    end

    defp installer(extra) do
      req()
      |> Map.delete("apt")
      |> Map.put(
        "installer",
        Map.merge(
          %{
            "name" => "idf",
            "url" => "https://example.org/idf.sh",
            "version" => "5.3",
            "sha256" => String.duplicate("a", 64)
          },
          extra
        )
      )
    end

    # La forge rend le numero d'une PR deja ouverte sans en reecrire le corps : le retrait demande
    # par-dessus une demande en attente n'apparaissait nulle part devant l'admin.
    test "un retrait VOULU renvoyé par-dessus SA demande en attente : commenté sur la PR ouverte" do
      pod = "architect-reecrit-#{System.unique_integer([:positive])}"
      merged!(["python3-dev", "python3-yaml"])

      {:ok, _} = Toolchain.request_toolchain(more(["python3-dev", "python3-yaml", "jq"]), pod)
      refute_received {:post_comment, _, _, _}

      {:ok, %{"pr" => 412}} =
        Toolchain.request_toolchain(Map.put(more(["python3-yaml", "jq"]), "replace", true), pod)

      assert_received {:post_comment, _ops, 412, comment}
      assert comment =~ "réécrite"
      assert comment =~ "`apt.packages: python3-dev`"
    end

    test "une demande neuve sur la base, sans demande en attente : aucun commentaire" do
      pod = "architect-seul-#{System.unique_integer([:positive])}"
      merged!(["python3-yaml"])
      {:ok, _} = Toolchain.request_toolchain(more(["python3-yaml", "jq"]), pod)
      refute_received {:post_comment, _, _, _}
    end

    test "un saut de ligne dans un champ lu par le convergeur : refus, rien n'est créé" do
      pod = "architect-nl-#{System.unique_integer([:positive])}"
      injected = installer(%{"version" => "1\nrequested_by: x\negress_hosts:\n  - evil.example"})

      assert {:error, {:toolchain_form, why}} = Toolchain.request_toolchain(injected, pod)
      assert why =~ "installer.version"
      refute_received {:create_branch, _, _, _}

      # L'evidence, elle, est du texte colle tel quel : ses sauts de ligne sont attendus.
      assert {:ok, _} =
               Toolchain.request_toolchain(Map.put(req(), "evidence", "a\n  b\n\tc"), pod)
    end

    test "un CHAMP déclaré omis (env_script) : refus — sans lui, le convergeur retirerait l'env.d" do
      pod = "architect-champ-#{System.unique_integer([:positive])}"

      merged_doc!(
        Fleet.Toolchain.render(installer(%{"env_script" => "export.sh"}), role: "engineer")
      )

      assert {:error, {:toolchain_removes, why}} =
               Toolchain.request_toolchain(installer(%{"version" => "5.4"}), pod)

      assert why =~ "installer.env_script"
      assert why =~ ~r/env_script: "?export\.sh/
      refute_received {:create_branch, _, _, _}
    end

    test "une valeur qui CHANGE (url, sha256) est nommée en tête de la PR, pas noyée dans le diff" do
      pod = "architect-url-#{System.unique_integer([:positive])}"
      merged_doc!(Fleet.Toolchain.render(installer(%{}), role: "engineer"))

      autre =
        installer(%{
          "url" => "https://example.org/autre.sh",
          "sha256" => String.duplicate("b", 64)
        })

      assert {:ok, _} = Toolchain.request_toolchain(autre, pod)
      assert_received {:open_pr, _, _, _, _, body}
      assert body =~ "change"
      assert body =~ "installer.url: https://example.org/idf.sh → https://example.org/autre.sh"
      assert body =~ "installer.sha256:"
    end

    test "une demande qui se rend en un document illisible est refusée — à la création aussi" do
      pod = "architect-illisible-#{System.unique_integer([:positive])}"

      assert {:error, {:toolchain_form, why}} =
               Toolchain.request_toolchain(installer(%{"version" => ~s(1"x)}), pod)

      assert why =~ "illisible"
      refute_received {:create_branch, _, _, _}
      refute_received {:put_file, _, _, _, _}
    end

    test "une demande qui CHANGE de forme (apt -> installer) : refus qui ne fait pas tourner le pod" do
      pod = "architect-forme-#{System.unique_integer([:positive])}"
      merged!(["python3-yaml"])

      assert {:error, {:toolchain_form_change, why}} =
               Toolchain.request_toolchain(installer(%{}), pod)

      assert why =~ "`apt`"
      assert why =~ "`installer`"
      assert why =~ "autre nom d'écosystème"
      refute why =~ "ENTIÈRE"
      refute_received {:create_branch, _, _, _}
    end

    test "le second appel de la même demande : sa branche, son fichier déjà écrit, pas de réécriture" do
      pod = "architect-retry-#{System.unique_integer([:positive])}"
      branch = Fleet.Toolchain.branch_for_pod(pod, "python")
      same = Fleet.Toolchain.render(req(), role: "architect")
      Process.put({:file, branch}, %{content: same, sha: "sha-branche"})
      Process.put(:create_branch_result, {:error, :branch_exists})

      assert {:ok, %{"pr" => 412}} = Toolchain.request_toolchain(req(), pod)
      refute_received {:put_file, _, _, _, _}
      assert_received {:open_pr, _, ^branch, _, _, _}
    end

    test "la lecture de la base échoue : la demande échoue, rien n'est créé" do
      Process.put(:get_file_result, {:error, {:http, 500, "boom"}})
      pod = "architect-down-#{System.unique_integer([:positive])}"

      assert {:error, {:http, 500, _}} = Toolchain.request_toolchain(req(), pod)
      refute_received {:create_branch, _, _, _}
      refute_received {:put_file, _, _, _, _}
    end

    test "chemin work-item : la mise à jour le dit, et le marqueur du ticket reste" do
      pod = "pod-maj-#{System.unique_integer([:positive])}"
      enqueue!(pod)
      merged!(["python3-yaml"])

      assert {:ok, _} = Toolchain.request_toolchain(more(["python3-yaml", "python3-venv"]), pod)
      assert_received {:open_pr, _, _, _, "[toolchain] python", body}
      assert body =~ "Mise à jour"
      assert {:ok, "fleet/maelstrom", 412} = Fleet.Toolchain.parse_workitem_marker(body)
    end
  end

  describe "le verrou du work-item — le lien est écrit sur la forge, dans les deux sens" do
    test "la création pose `lcars-awaits-toolchain` + le commentaire à marqueur sur le ticket" do
      pod = "pod-verrou-#{System.unique_integer([:positive])}"
      enqueue!(pod)

      assert {:ok, %{"pr" => 412}} = Toolchain.request_toolchain(req(), pod)

      lock = Fleet.Toolchain.waiting_label()
      assert_received {:add_label, "fleet/morse", 412, ^lock}
      assert_received {:post_comment, "fleet/morse", 412, body}
      assert body =~ Fleet.Toolchain.marker(412)
    end

    test "échec du VERROU = échec de la demande (fail-loud, le pod ré-émet — chaîne idempotente)" do
      pod = "pod-verrou-ko-#{System.unique_integer([:positive])}"
      enqueue!(pod)
      Process.put(:add_label_result, {:error, {:http, 500, "boom"}})

      assert {:error, {:http, 500, _}} = Toolchain.request_toolchain(req(), pod)
      # Failure must be returned before the comment; prior branch/file/PR effects remain.
      refute_received {:post_comment, _, _, _}
    end

    test "échec du COMMENTAIRE = demande OK quand même (best-effort — le drain se key sur le verrou)" do
      pod = "pod-comment-ko-#{System.unique_integer([:positive])}"
      enqueue!(pod)
      Process.put(:post_comment_result, {:error, :forge_down})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{"pr" => 412}} = Toolchain.request_toolchain(req(), pod)
        end)

      assert log =~ "commentaire de lien NON pos"
    end
  end

  describe "l'auto-merge — UN clic admin, gate par config, DEFAUT OFF" do
    test "defaut : PAS d'armement (sans protection de branche, l'armer mergerait sans signature)" do
      pod = "pod-am-off-#{System.unique_integer([:positive])}"
      enqueue!(pod)
      {:ok, _} = Toolchain.request_toolchain(req(), pod)
      refute_received {:auto_merge_armed, _, _}
    end

    test "config posee (par le geste d'installation, AVEC la protection) : la PR est armee" do
      prev = Application.get_env(:lcars_fleet, :toolchain_auto_merge)
      Application.put_env(:lcars_fleet, :toolchain_auto_merge, true)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:lcars_fleet, :toolchain_auto_merge, prev),
          else: Application.delete_env(:lcars_fleet, :toolchain_auto_merge)
      end)

      pod = "pod-am-on-#{System.unique_integer([:positive])}"
      enqueue!(pod)
      assert {:ok, %{"pr" => 412}} = Toolchain.request_toolchain(req(), pod)
      assert_received {:auto_merge_armed, _repo, 412}
    end
  end

  # als-app, 2026-11-21 : rustup-init est un ELF ; la demande doit pouvoir le dire, et le manifeste
  # écrit sur la forge le porter avec ses arguments.
  describe "un installeur binaire — `run: binary` et ses `args`" do
    defp rustup(extra \\ %{}) do
      req()
      |> Map.delete("apt")
      |> Map.merge(%{"ecosystem" => "rust", "egress_hosts" => ["static.rust-lang.org"]})
      |> Map.put(
        "installer",
        Map.merge(
          %{
            "name" => "rustup-init",
            "url" =>
              "https://static.rust-lang.org/rustup/archive/1.29.3/x86_64-unknown-linux-gnu/rustup-init",
            "version" => "1.29.3",
            "sha256" => String.duplicate("b", 64),
            "run" => "binary",
            "args" => ~w(-y --no-modify-path --profile minimal --default-toolchain 1.83.0),
            "bin" => ["cargo/bin"],
            "env_script" => "cargo/env"
          },
          extra
        )
      )
    end

    defp schema do
      %{input_schema: schema} = Fleet.MCP.PodTools.get_tools()["toolchain_request"]
      ExJsonSchema.Schema.resolve(schema)
    end

    # The wire validates the declared schema before any dispatch (additionalProperties: false).
    test "le schéma déclaré accepte la forme, et refuse un argument qu'un shell lirait" do
      assert :ok = ExJsonSchema.Validator.validate(schema(), rustup())

      for bad <- ["$HOME", "a;b", "a b", "`id`"] do
        assert {:error, _} =
                 ExJsonSchema.Validator.validate(schema(), rustup(%{"args" => ["-y", bad]})),
               "accepté : #{inspect(bad)}"
      end

      assert {:error, _} = ExJsonSchema.Validator.validate(schema(), rustup(%{"run" => "sh"}))
    end

    test "la description dit comment demander rustup — `cargo/`, celui que pose `CARGO_HOME`" do
      tool = Fleet.MCP.PodTools.get_tools()["toolchain_request"]
      %{input_schema: %{"properties" => %{"installer" => inst}}} = tool
      text = to_string(tool[:description] || tool["description"]) <> inst["description"]
      assert text =~ "run: binary"
      assert text =~ "--no-modify-path"
      assert text =~ "--default-toolchain"
      assert text =~ "`bin: [cargo/bin]`"
      assert text =~ "`env_script: cargo/env`"
      # rustup lit son mode sur le nom sous lequel il est lancé (#352)
      assert text =~ "it must be `rustup-init`"
    end

    test "le manifeste écrit sur la forge porte `run` et les arguments, dans l'ordre" do
      pod = "architect-rustup-#{System.unique_integer([:positive])}"

      assert {:ok, %{"status" => "toolchain_requested"}} =
               Toolchain.request_toolchain(rustup(), pod)

      assert_received {:put_file, _, "ops/toolchains.d/rust.yaml", content, _branch}
      assert content =~ "  run: binary\n"

      assert content =~
               ~s(  args:\n    - "-y"\n    - "--no-modify-path"\n    - "--profile"\n)

      assert content =~ ~s(    - minimal\n    - "--default-toolchain"\n    - "1.83.0"\n)
    end

    test "un argument refusé, ou des `args` sans `run: binary` : refus, rien n'est créé" do
      pod = "architect-rustup-bad-#{System.unique_integer([:positive])}"

      assert {:error, {:toolchain_form, why}} =
               Toolchain.request_toolchain(rustup(%{"args" => ["-y", "$(id)"]}), pod)

      assert why =~ "argument d'installeur refusé"

      no_run = update_in(rustup(), ["installer"], &Map.delete(&1, "run"))
      assert {:error, {:toolchain_form, why}} = Toolchain.request_toolchain(no_run, pod)
      assert why =~ "sans `run: binary`"
      refute_received {:create_branch, _, _, _}
    end
  end
end
