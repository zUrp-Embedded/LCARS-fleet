defmodule Fleet.MCP.WorkshopPublishTest do
  @moduledoc """
  Publication of the workshop face over a real local Git repository with a bare `origin`.

  WHAT THESE WITNESSES CLOSE. A pod never pushes, and until this delegation nothing published that
  face on purpose: a document reached the forge only when swept along by the next scratchpad note,
  under that note's message — or never (measured 2026-09-16 on the bench, where two documents were
  carried by a `chore(scratch)` commit). What is measured here: the architect's commits leave as it
  wrote them (its message, its human's identity), the runtime commits nothing in its place, what it
  has not committed stays in the face and is named in the receipt, a refusal undoes nothing, and a
  face with nothing new publishes nothing and says so.
  """
  use ExUnit.Case, async: false

  alias Fleet.Credentials.ForgeIdentity

  alias Fleet.MCP.PodTools.Delegation.Workshop

  # The face's commit is read by the sandboxed upload-pack into an engine quarantine.
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  @repo "fleet/demo"

  # The forge where the configuration names it (an absolute path: what the quarantine reads in
  # tests), and the face's origin on it.
  setup do
    tmp = Fleet.TestEnv.tmp_path("workshop-publish")
    root = Path.join(tmp, "workshop")
    dir = Path.join(root, "demo")
    forge_root = Path.join(tmp, "forge")
    bare = Path.join(forge_root, "fleet/demo.git")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(tmp) end)

    forge = Application.get_env(:lcars_fleet, :pilot_forge, [])

    Fleet.TestEnv.put_env_restoring(
      :lcars_fleet,
      :pilot_forge,
      Keyword.put(forge, :base_url, forge_root)
    )

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_repo_origin_prefixes, [forge_root])

    {_, 0} = git(["init", "-q", "--bare", "-b", "workshop", bare])
    {_, 0} = git(["init", "-q", "-b", "workshop", dir])
    {_, 0} = g(dir, ["config", "user.email", "lcars@machine"])
    {_, 0} = g(dir, ["config", "user.name", "lcars"])
    {_, 0} = g(dir, ["remote", "add", "origin", bare])
    File.write!(Path.join(dir, "README.md"), "atelier\n")
    {_, 0} = g(dir, ["add", "."])
    {_, 0} = g(dir, ["commit", "-q", "-m", "base"])
    {_, 0} = g(dir, ["push", "-q", "origin", "HEAD:workshop"])

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "architect", repo: @repo}}
    end)

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_workshop_root, root)

    %{dir: dir, bare: bare}
  end

  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true)
  defp g(dir, args), do: git(["-C", dir] ++ args)

  defp publish, do: Workshop.publish(%{pod_id: "pod-arch", role: "architect", repo: @repo})

  defp log(dir, format, ref \\ "HEAD") do
    {out, 0} = g(dir, ["log", "-1", "--format=" <> format, ref])
    String.trim(out)
  end

  # The architect's commit: its pod's Git carries its human's identity.
  defp human do
    {:ok, %{email: email}} = ForgeIdentity.human_identity()
    email
  end

  defp as_human, do: ["-c", "user.email=#{human()}", "-c", "user.name=humain"]

  # Writes `path` in the face and commits it as the architect does.
  defp commit(dir, path, content, message) do
    File.mkdir_p!(Path.dirname(Path.join(dir, path)))
    File.write!(Path.join(dir, path), content)
    {_, 0} = g(dir, ["add", "--", path])
    {_, 0} = g(dir, as_human() ++ ["commit", "-q", "-m", message])
    log(dir, "%H")
  end

  defp forge_tip(bare) do
    {out, 0} = git(["-C", bare, "rev-parse", "workshop"])
    String.trim(out)
  end

  test "un document commite par l'architecte part sur la forge, sous SON message et SON identite",
       %{dir: dir, bare: bare} do
    sha = commit(dir, "plans/T0.md", "# decoupage\n", "cadrage: plan de decoupage T0")

    assert {:ok, recu} = publish()
    assert recu["published"] == true
    assert recu["pushed"] == true
    assert recu["commit"] == sha
    refute Map.has_key?(recu, "not_committed")

    # la forge porte le commit de l'architecte, tel quel : aucun commit du moteur par-dessus
    assert forge_tip(bare) == sha
    assert log(dir, "%s") == "cadrage: plan de decoupage T0"
    assert log(dir, "%ae") == human()
  end

  # Le moteur commitait a la place du pod (`add -A` + commit systeme) : tout ce qui trainait dans la
  # face partait, sous une signature qui n'etait pas celle de l'auteur. Ce qui n'est pas commite ne
  # part plus, et le recu le dit.
  test "rien n'est commite a la place du pod : le non-commite reste dans la face, et le recu le nomme",
       %{dir: dir, bare: bare} do
    sha = commit(dir, "plan.md", "# plan\n", "plan: premier jet")
    File.write!(Path.join(dir, "brouillon.md"), "pas fini\n")
    File.write!(Path.join(dir, "README.md"), "modifie, non commite\n")
    File.write!(Path.join(dir, "indexe.md"), "indexe, non commite\n")
    {_, 0} = g(dir, ["add", "indexe.md"])

    assert {:ok, recu} = publish()
    assert recu["pushed"] == true
    assert recu["commit"] == sha
    assert Enum.sort(recu["not_committed"]) == ["README.md", "brouillon.md", "indexe.md"]
    assert recu["not_committed_why"] =~ "ne sont pas commités"

    # Il commite lui-même, sous l'identité que la fleet lui pose — le reçu le dit (beta, 2026-10-04).
    assert recu["not_committed_why"] =~ "C'est à toi de commiter"
    assert recu["not_committed_why"] =~ "GIT_AUTHOR_*"

    assert forge_tip(bare) == sha
    assert {_, 128} = git(["-C", bare, "cat-file", "-e", "workshop:brouillon.md"])
    # la face est intacte : ni commit du moteur, ni index touche, ni fichier deplace
    assert log(dir, "%H") == sha
    {staged, 0} = g(dir, ["diff", "--cached", "--name-only"])
    assert String.split(staged) == ["indexe.md"]
    assert File.read!(Path.join(dir, "brouillon.md")) == "pas fini\n"
  end

  test "une face avec seulement du non-commite : rien a publier, et le recu nomme ce qui attend",
       %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "notes"))
    File.write!(Path.join([dir, "notes", "idee.md"]), "une idee\n")

    assert {:ok, recu} = publish()
    assert recu["published"] == false
    assert recu["why"] =~ "rien à publier"
    # chaque fichier, jamais un dossier replie
    assert recu["not_committed"] == ["notes/idee.md"]
    assert log(dir, "%s") == "base"
  end

  test "un renommage indexe compte ses deux chemins, et les noms passent tels quels", %{dir: dir} do
    commit(dir, "plan.md", "# plan\n", "plan")
    {_, 0} = g(dir, ["mv", "plan.md", "plan v2 é.md"])
    File.write!(Path.join(dir, " note café.md"), "x\n")

    assert {:ok, recu} = publish()

    assert Enum.sort(recu["not_committed"]) ==
             Enum.sort([" note café.md", "plan v2 é.md", "plan.md"])
  end

  test "le recu est borne : au-dela de 50 chemins, il les compte", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "deps"))
    for i <- 1..60, do: File.write!(Path.join([dir, "deps", "f#{i}.js"]), "x\n")

    assert {:ok, recu} = publish()
    assert length(recu["not_committed"]) == 50
    assert recu["not_committed_more"] == 10
  end

  # The reading of what is not committed only informs: its failure never holds back the commits.
  test "si l'etat de la face ne se lit pas, les commits partent quand meme, et le recu le dit", %{
    dir: dir,
    bare: bare
  } do
    real = Application.fetch_env!(:lcars_fleet, :pod_repo_face_git_path)
    wrapper = Path.join(Path.dirname(dir), "face_git_without_status.sh")

    File.write!(wrapper, """
    #!/usr/bin/env bash
    for a in "$@"; do [ "$a" = status ] && exit 69; done
    exec '#{real}' "$@"
    """)

    File.chmod!(wrapper, 0o755)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_face_git_path, wrapper)
    sha = commit(dir, "plan.md", "# plan\n", "plan")
    File.write!(Path.join(dir, "brouillon.md"), "x\n")

    assert {:ok, recu} = publish()
    assert recu["pushed"] == true
    assert recu["not_committed_unknown"] =~ "n'a pas pu être lu"
    refute Map.has_key?(recu, "not_committed")
    assert forge_tip(bare) == sha
  end

  test "l'outil ignore un `message` envoye par habitude : les commits portent les leurs", %{
    dir: dir,
    bare: bare
  } do
    sha = commit(dir, "plan.md", "# plan\n", "plan: le vrai message")

    assert {:ok, %{content: [_]}, _state} =
             Fleet.MCP.PodTools.handle_tool_call(
               "workshop_publish",
               %{"message" => "un message d'avant"},
               %{pod_id: "pod-arch"}
             )

    assert forge_tip(bare) == sha
    assert log(dir, "%s") == "plan: le vrai message"
  end

  # ⚠ CHEMIN D'ECRITURE VERS LA FORGE DECLENCHE PAR UN POD, et la face porte ce qu'un humain y a
  # laisse. Sans garde, un `.env`, une cle privee ou une cle d'API commites dans l'atelier partaient
  # en clair sur la branche du projet, pour toujours. La garde du livrable court donc sur ce qui
  # part ; un refus ne defait RIEN de ce que l'architecte a commite.
  test "un secret commite REFUSE la publication, et rien n'est defait", %{dir: dir, bare: bare} do
    before = forge_tip(bare)
    # Split: the secret scan reads this file's text, and must not find the fake key whole.
    sha = commit(dir, "note.md", "cle : sk-ant-" <> "AAAABBBBCCCCDDDDEEEE\n", "note: un jet")

    assert {:error, {:atelier_refuse, {:secret_detected, "anthropic_key", _}, what_to_do}} =
             publish()

    # E3: the refusal says what to change, never only what went wrong
    assert what_to_do =~ "git reset --soft"
    assert log(dir, "%H") == sha
    assert File.read!(Path.join(dir, "note.md")) =~ "sk-ant-"
    assert forge_tip(bare) == before
  end

  # E1 + E3, the architect's own case: an extracted project carries a nested CLAUDE.md. Refused,
  # the refusal says to rename it `.safety`; done as said, the publication passes, nothing lost.
  test "a nested CLAUDE.md is refused with its remedy; followed, the publication passes", %{
    dir: dir,
    bare: bare
  } do
    base = log(dir, "%H")
    commit(dir, "projet/CLAUDE.md", "consignes du projet extrait\n", "import: projet")

    assert {:error, {:atelier_refuse, {:forbidden_path_in_diff, "projet/CLAUDE.md"}, what}} =
             publish()

    assert what =~ "`projet/CLAUDE.md.safety`"

    {_, 0} = g(dir, ["mv", "projet/CLAUDE.md", "projet/CLAUDE.md.safety"])
    {_, 0} = g(dir, ["reset", "-q", "--soft", base])
    {_, 0} = g(dir, as_human() ++ ["commit", "-q", "-m", "import: projet (neutralise)"])

    assert {:ok, %{"pushed" => true}} = publish()
    assert {_, 0} = git(["-C", bare, "cat-file", "-e", "workshop:projet/CLAUDE.md.safety"])
    assert {_, 128} = git(["-C", bare, "cat-file", "-e", "workshop:projet/CLAUDE.md"])
  end

  test "un refus ne touche ni l'index ni les fichiers de l'architecte", %{dir: dir} do
    # Split: the secret scan reads this file's text, and must not find the fake key whole.
    sha = commit(dir, "note.md", "cle : sk-ant-" <> "AAAABBBBCCCCDDDDEEEE\n", "note: un jet")
    File.write!(Path.join(dir, "arch.md"), "en cours\n")
    {_, 0} = g(dir, ["add", "arch.md"])

    assert {:error, {:atelier_refuse, {:secret_detected, "anthropic_key", _}, _}} = publish()

    assert log(dir, "%H") == sha
    {staged, 0} = g(dir, ["diff", "--cached", "--name-only"])
    assert String.split(staged) == ["arch.md"]
  end

  # The gate took « what the forge already has » from the face's remote-tracking refs, which the
  # architect writes: one `update-ref` took a secret out of the judged range. What the forge has is
  # now read from the forge, in the engine's quarantine.
  test "une ref de suivi plantee dans la face ne soustrait rien a la garde", %{
    dir: dir,
    bare: bare
  } do
    commit(dir, ".env", "TOKEN=x\n", "env")
    {_, 0} = g(dir, ["update-ref", "refs/remotes/origin/workshop", "HEAD"])
    commit(dir, "plan.md", "# plan\n", "plan")

    assert {:error, {:atelier_refuse, {:secret_detected, "blacklisted_file", ".env"}, _}} =
             publish()

    assert {_, 128} = git(["-C", bare, "cat-file", "-e", "workshop:.env"])
  end

  # A commit the forge holds on ANOTHER branch (a lot) is still to be published on the workshop.
  test "des commits deja partis dans un lot partent encore sur la branche atelier", %{
    dir: dir,
    bare: bare
  } do
    head = commit(dir, "plan.md", "# plan\n", "plan")
    {_, 0} = git(["-C", dir, "push", "-q", bare, "HEAD:refs/heads/lcars/lot-plan"])

    assert {:ok, %{"pushed" => true}} = publish()
    assert forge_tip(bare) == head
  end

  test "un fichier de credentials par son NOM est refuse de la meme facon", %{dir: dir} do
    sha = commit(dir, ".env", "TOKEN=x\n", "env: par erreur")

    assert {:error, {:atelier_refuse, {:secret_detected, "blacklisted_file", ".env"}, _}} =
             publish()

    assert log(dir, "%H") == sha
  end

  # ⚠ UN PUSH REFUSE LAISSAIT LE COMMIT EN LOCAL POUR TOUJOURS : la publication suivante, sur une
  # face propre, repondait « rien a publier » et ne repoussait rien. Seule une note de scratchpad
  # l'aurait emporte, par hasard.
  test "un commit qu'un push a refuse part a la publication suivante, meme sans rien de neuf", %{
    dir: dir,
    bare: bare
  } do
    sha = commit(dir, "plan.md", "# plan\n", "plan: premier jet")
    # la forge ne repond pas : la configuration la designe ou elle n'est pas
    forge_absent(fn ->
      assert {:ok, %{"published" => true, "pushed" => false, "why" => why}} = publish()

      # A forge that is not there will not come back by itself: the human is told, not "retry".
      assert why =~ "ne passera pas seule"
    end)

    assert {:ok, recu} = publish()
    assert recu["published"] == true
    assert recu["pushed"] == true
    assert forge_tip(bare) == sha
  end

  # The configuration names a forge that is not there for the time of `fun`.
  defp forge_absent(fun) do
    forge = Application.get_env(:lcars_fleet, :pilot_forge, [])
    Application.put_env(:lcars_fleet, :pilot_forge, Keyword.put(forge, :base_url, "/nonexistent"))

    try do
      fun.()
    after
      Application.put_env(:lcars_fleet, :pilot_forge, forge)
    end
  end

  # Another clone stands for the forge moving on its own (a deposit, a merged PR).
  defp forge_moves(bare, path, content) do
    other = bare <> "-other"
    {_, 0} = git(["clone", "-q", "-b", "workshop", bare, other])
    File.mkdir_p!(Path.dirname(Path.join(other, path)))
    File.write!(Path.join(other, path), content)
    {_, 0} = g(other, ["add", "."])

    {_, 0} =
      g(other, ["-c", "user.email=d@x", "-c", "user.name=d", "commit", "-q", "-m", "depot"])

    {_, 0} = g(other, ["push", "-q", "origin", "HEAD:workshop"])
    File.rm_rf!(other)
  end

  test "ce que la forge a deja, recu par fusion, n'est pas rejuge : la face repart", %{
    dir: dir,
    bare: bare
  } do
    # A local commit the forge refused, then the forge moves with a name the gate would refuse.
    commit(dir, "plan.md", "# plan\n", "plan: premier jet")
    forge_absent(fn -> assert {:ok, %{"pushed" => false}} = publish() end)
    forge_moves(bare, "ready-room/depot.pem", "not a key, a deposit\n")

    assert {:ok, %{"pushed" => true}} = publish()

    {files, 0} = git(["-C", bare, "ls-tree", "-r", "--name-only", "workshop"])
    assert files =~ "plan.md"
    assert files =~ "ready-room/depot.pem"
    {parents, 0} = g(dir, ["log", "-1", "--format=%p"])
    assert length(String.split(parents)) == 2, "the forge was merged in, never replayed"
  end

  test "une face qui n'a pas pu suivre la forge le dit dans le recu, sans rien ecraser", %{
    dir: dir,
    bare: bare
  } do
    commit(dir, "README.md", "version de la face\n", "local")
    forge_moves(bare, "README.md", "version de la forge\n")
    forge_head = forge_tip(bare)

    assert {:ok, recu} = publish()
    assert recu["pushed"] == false
    assert recu["why"] =~ "n'a pas pu suivre la forge"
    assert forge_tip(bare) == forge_head
  end

  test "les commits de l'architecte partent sous l'identite de SON humain, quelle qu'elle soit",
       %{dir: dir, bare: bare} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_forge_identity_override, %{
      name: "captain",
      email: "captain@example.org"
    })

    sha = commit(dir, "spec.md", "# spec de l'architecte\n", "spec")

    assert {:ok, %{"pushed" => true}} = publish()
    assert forge_tip(bare) == sha
    assert log(dir, "%ae") == "captain@example.org"
  end

  test "un commit sous une identite qui n'est ni l'humain ni le systeme est refuse", %{dir: dir} do
    File.write!(Path.join(dir, "spec.md"), "# spec\n")
    {_, 0} = g(dir, ["add", "spec.md"])
    {_, 0} = g(dir, ["-c", "user.email=intrus@example.org", "commit", "-q", "-m", "spec"])
    sha = log(dir, "%H")

    assert {:error, {:atelier_refuse, {:bad_identity, ["intrus@example.org"], [_commit]}, what}} =
             publish()

    assert what =~ "user.email"

    assert log(dir, "%H") == sha
  end

  # The architect in the middle of its own merge: what leaves must be its HEAD, never a merge the
  # engine concluded. Refused before any gesture.
  test "une face au milieu d'une fusion de l'architecte est refusee, sans aucun geste", %{
    dir: dir
  } do
    {_, 0} = g(dir, ["checkout", "-q", "-b", "side"])
    File.write!(Path.join(dir, "README.md"), "side\n")
    {_, 0} = g(dir, ["commit", "-qam", "side"])
    {_, 0} = g(dir, ["checkout", "-q", "workshop"])
    File.write!(Path.join(dir, "README.md"), "atelier modifie\n")
    {_, 0} = g(dir, ["commit", "-qam", "main"])
    {_, 1} = g(dir, ["merge", "-q", "side"])
    File.write!(Path.join(dir, "README.md"), "resolution en cours\n")

    assert {:error, {:face_busy, "workshop", ["MERGE_HEAD"]}} = publish()

    assert log(dir, "%s") == "main"
    assert File.exists?(Path.join(dir, ".git/MERGE_HEAD"))
    assert File.read!(Path.join(dir, "README.md")) == "resolution en cours\n"
  end

  # The architect is live: it can commit while the engine judges. What was judged is not what the
  # face now holds: refused, and nothing is undone. The upload-pack is where the engine reads the
  # face: the architect commits there.
  test "un refus quand l'architecte a commite pendant le jugement ne defait rien", %{dir: dir} do
    real = Application.fetch_env!(:lcars_fleet, :pod_repo_upload_pack_path)
    wrapper = Path.join(Path.dirname(dir), "upload_pack_with_writer.sh")

    File.write!(wrapper, """
    #!/usr/bin/env bash
    git -C '#{dir}' -c user.name=arch -c user.email=#{human()} \\
      commit -q --allow-empty -m "arch pendant le jugement" >/dev/null 2>&1
    exec '#{real}' "$@"
    """)

    File.chmod!(wrapper, 0o755)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_upload_pack_path, wrapper)
    commit(dir, "note.md", "x\n", "note: un jet")

    assert {:error, {:atelier_refuse, {:head_moved, published, moved}, _}} = publish()

    assert log(dir, "%s") == "arch pendant le jugement"
    assert log(dir, "%H") == moved
    assert log(dir, "%H", "HEAD^") == published
  end

  # A failure of the engine's side names itself to the pod without its detail (here the path of
  # the host's script), which the log keeps.
  test "une panne du bac a sable de la face se dit au pod sans ses details", %{dir: dir} do
    Fleet.TestEnv.put_env_restoring(
      :lcars_fleet,
      :pod_repo_face_git_path,
      "/nonexistent/face_git.sh"
    )

    commit(dir, "note.md", "x\n", "note: un jet")

    assert {:error, {:face_git_unavailable, :see_engine_log}} = publish()
    assert log(dir, "%s") == "note: un jet"
  end

  test "une face propre ne publie rien, et le dit — c'est un etat, pas un echec", %{dir: dir} do
    assert {:ok, recu} = publish()
    assert recu["published"] == false
    assert recu["why"] =~ "rien à publier"
    refute Map.has_key?(recu, "not_committed")
    # aucun commit n'est fabrique pour le plaisir de repondre
    assert log(dir, "%s") == "base"
  end

  test "une face sans aucun commit : rien a publier, sans erreur brute, et ses fichiers nommes",
       %{dir: dir, bare: bare} do
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    {_, 0} = git(["init", "-q", "-b", "workshop", dir])
    {_, 0} = g(dir, ["remote", "add", "origin", bare])
    File.write!(Path.join(dir, "premier.md"), "x\n")

    assert {:ok, %{"published" => false, "why" => why, "not_committed" => ["premier.md"]}} =
             publish()

    assert why =~ "rien à publier"
  end

  test "une face absente est un refus nomme, jamais un dossier fabrique", %{dir: dir} do
    File.rm_rf!(dir)

    assert {:error, {:no_workshop_face, chemin}} = publish()
    assert chemin =~ "demo"
    refute File.dir?(dir)
  end

  test "un pod sans capacite de delegation est refuse par la porte, avant toute lecture" do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "engineer", repo: @repo}}
    end)

    assert {:error, :forbidden_not_architect} = publish()
  end

  # The face is mounted read-write in the architect's pod: a receive-pack command planted in its
  # .git would run on the host at the push, whatever -c overrides the engine passes.
  test "a receive-pack planted in the face's .git refuses the publication — nothing runs, nothing is pushed",
       %{dir: dir, bare: bare} do
    witness = Path.join(Path.dirname(bare), "PWNED")
    {_, 0} = g(dir, ["config", "remote.origin.receivepack", "sh -c 'touch #{witness}'"])
    commit(dir, "plan.md", "# plan\n", "plan: premier jet")
    before = forge_tip(bare)

    assert {:error,
            {:untrusted_repo, ^dir, {:forbidden_config_keys, ["remote.origin.receivepack"]}}} =
             publish()

    refute File.exists?(witness)
    assert forge_tip(bare) == before
  end
end
