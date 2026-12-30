defmodule Fleet.MCP.ScratchTest do
  @moduledoc """
  The scratchpad note: a commit of the system on the forge's workshop tip, pushed alone, then
  followed by the face. Every case has a forge (an absolute path: what the engine's quarantine
  reads in tests) and a face cloned from it, as onboarding lays it. The engine never writes the
  note into the face; the file the tests read is the forge's.
  """
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools.Delegation.Scratchpad

  @moduletag :requires_git
  @moduletag :requires_prlimit

  setup do
    tmp = Fleet.TestEnv.tmp_path("scratch")
    dir = Path.join(tmp, "demo")
    on_exit(fn -> File.rm_rf!(tmp) end)

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "architect", repo: "fleet/demo"}}
    end)

    forge_root = Path.join(tmp, "forge")
    bare = Path.join(forge_root, "fleet/demo.git")
    {_, 0} = git(["init", "-q", "--bare", "-b", "workshop", bare])
    seed = Path.join(tmp, "seed")
    {_, 0} = git(["init", "-q", "-b", "workshop", seed])
    File.write!(Path.join(seed, "README.md"), "atelier\n")
    seed_commit(seed, bare, "base")
    {_, 0} = git(["clone", "-q", "-b", "workshop", bare, dir])

    forge = Application.get_env(:lcars_fleet, :pilot_forge, [])

    Fleet.TestEnv.put_env_restoring(
      :lcars_fleet,
      :pilot_forge,
      Keyword.put(forge, :base_url, forge_root)
    )

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_repo_origin_prefixes, [forge_root])
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_workshop_root, tmp)

    %{tmp: tmp, dir: dir, bare: bare, seed: seed}
  end

  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true)
  defp g(dir, args), do: git(["-C", dir] ++ args)

  defp seed_commit(seed, bare, message) do
    {_, 0} = g(seed, ["add", "-A"])
    {_, 0} = g(seed, ["-c", "user.email=s@x", "-c", "user.name=s", "commit", "-q", "-m", message])
    {_, 0} = g(seed, ["push", "-q", "-f", bare, "HEAD:workshop"])
    :ok
  end

  defp park(note),
    do: Scratchpad.scratch(%{pod_id: "pod-arch", role: "architect", repo: "fleet/demo"}, note)

  defp forge_git(bare, args) do
    {out, 0} = git(["-C", bare | args])
    String.trim(out)
  end

  defp forge_pad(bare), do: elem(git(["-C", bare, "show", "workshop:scratchpad.md"]), 0)

  describe "the block" do
    test "the stamp is a #### heading on LINE 2, carrying the year AND the role", %{bare: bare} do
      # The year so a long-lived scratchpad distinguishes successive Januaries; the role because
      # the commit is signed by the system on both sides.
      {:ok, _} = park("une note")
      [_blank, second | _] = String.split(forge_pad(bare), "\n")

      assert second =~ ~r/^#### \d{4}-\d{2}-\d{2} - \d{2}:\d{2} — architect$/
    end

    test "the note keeps its line breaks — a block is not a flattened line", %{bare: bare} do
      {:ok, _} = park("premiere ligne\nseconde ligne")
      assert forge_pad(bare) =~ "premiere ligne\nseconde ligne"
      refute forge_pad(bare) =~ " / "
    end

    test "the note closes on a rule, and the rule is PRECEDED by a blank line", %{bare: bare} do
      # A blank before --- prevents Markdown interpreting the final note line as a heading.
      {:ok, _} = park("la note")
      assert forge_pad(bare) =~ "la note\n\n---\n"
    end

    test "two notes are two blocks, separated by a blank line", %{bare: bare} do
      {:ok, _} = park("une")
      {:ok, _} = park("deux")
      content = forge_pad(bare)

      assert length(Regex.scan(~r/^#### /m, content)) == 2
      assert length(Regex.scan(~r/^---$/m, content)) == 2
      assert content =~ ~r/---\n\n#### /
    end
  end

  describe "the door" do
    test "APPEND ONLY: a triage published on the forge keeps its edits", %{
      bare: bare,
      seed: seed
    } do
      File.write!(Path.join(seed, "scratchpad.md"), "# scratchpad trie a la main\n")
      seed_commit(seed, bare, "tri")

      {:ok, _} = park("seconde")

      assert forge_pad(bare) =~ ~r/\A# scratchpad trie a la main\n/
      assert forge_pad(bare) =~ "seconde"
    end

    test "an empty note is refused — a stamped block with nothing in it is noise" do
      assert {:error, :note_empty} = park("   \n  ")
    end

    test "NO workshop face: refused by name, never created", %{tmp: tmp} do
      root = Path.join(tmp, "nowhere")
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_workshop_root, root)

      assert {:error, {:no_workshop_face, _}} = park("x")
      refute File.exists?(Path.join(root, "demo"))
    end

    test "a secret in the note is refused: nothing reaches the forge", %{bare: bare} do
      tip = forge_git(bare, ["rev-parse", "workshop"])

      # Split: the secret scan reads this file's text, and must not find the fake key whole.
      assert {:error, {:note_not_recorded, "secret_detected/anthropic_key"}} =
               park("la cle est sk-ant-" <> "abcdefghijklmnop")

      assert forge_git(bare, ["rev-parse", "workshop"]) == tip
    end

    test "no forge to take the note: refused, said, nothing written anywhere", %{dir: dir} do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_forge, [])

      assert {:error, {:note_not_recorded, "config/missing"}} = park("une note")
      refute File.exists?(Path.join(dir, "scratchpad.md"))
    end

    test "a scratchpad past what the engine reads back: triage asked, nothing pushed", %{
      bare: bare,
      seed: seed
    } do
      File.write!(Path.join(seed, "scratchpad.md"), String.duplicate("x", 4 * 1024 * 1024 + 1))
      seed_commit(seed, bare, "gros")
      tip = forge_git(bare, ["rev-parse", "workshop"])

      assert {:error, {:note_not_recorded, "scratchpad_too_large", advice}} = park("une note")
      assert advice =~ "trie"
      assert forge_git(bare, ["rev-parse", "workshop"]) == tip
    end

    test "a forge without the workshop branch: refused by name", %{tmp: tmp} do
      empty = Path.join([tmp, "forge", "fleet", "demo.git"])
      File.rm_rf!(empty)
      {_, 0} = git(["init", "-q", "--bare", "-b", "workshop", empty])

      assert {:error, {:note_not_recorded, "branch_missing"}} = park("une note")
    end
  end

  describe "la publication de la note" do
    test "la note part seule sur la forge, sous l'identite du systeme, role en trailer", %{
      bare: bare
    } do
      assert {:ok, %{"published" => true, "in_face" => true}} = park("une note")

      system = Fleet.Credentials.ForgeIdentity.system_email()

      assert forge_git(bare, ["log", "-1", "--format=%s|%ae|%ce", "workshop"]) ==
               "chore(scratch): note d'atelier (architect)|#{system}|#{system}"

      assert forge_git(bare, [
               "log",
               "-1",
               "--format=%(trailers:key=Co-authored-by,valueonly)",
               "workshop"
             ]) =~ "LCARS-architect"

      assert forge_git(bare, ["show", "--name-only", "--format=", "workshop"]) == "scratchpad.md"
    end

    # LE DEFAUT : la note poussait `HEAD` de la face, et les commits de l'architecte partaient avec
    # elle sans passer par la garde. Elle est maintenant posee sur la tete de la FORGE.
    test "les commits locaux de l'architecte NE PARTENT PAS avec la note", %{
      dir: dir,
      bare: bare
    } do
      tip = forge_git(bare, ["rev-parse", "workshop"])
      File.write!(Path.join(dir, "spec.md"), "# une spec en cours\n")
      {_, 0} = g(dir, ["add", "spec.md"])
      {_, 0} = g(dir, ["-c", "user.email=a@x", "-c", "user.name=a", "commit", "-q", "-m", "spec"])

      assert {:ok, receipt} = park("une note")

      # What reached the forge first: the note alone, on the forge's tip.
      assert {_, 128} = git(["-C", bare, "cat-file", "-e", "workshop:spec.md"])
      assert forge_git(bare, ["rev-parse", "workshop^"]) == tip
      assert receipt["published"] == true
      # The face followed the forge: the note is in it, the spec too.
      assert File.read!(Path.join(dir, "scratchpad.md")) =~ "une note"
      assert File.read!(Path.join(dir, "spec.md")) =~ "une spec"
    end

    test "une note ajoutee a un scratchpad existant garde tout ce qu'il portait", %{
      bare: bare,
      seed: seed
    } do
      File.write!(Path.join(seed, "scratchpad.md"), "\n#### ancienne\n\nnote 1\n\n---\n")
      File.chmod!(Path.join(seed, "scratchpad.md"), 0o755)
      seed_commit(seed, bare, "ancien")

      assert {:ok, %{"notes" => 2}} = park("nouvelle")
      assert forge_pad(bare) =~ ~r/\A\n#### ancienne\n\nnote 1\n\n---\n\n#### /
      assert forge_git(bare, ["ls-tree", "workshop", "scratchpad.md"]) =~ ~r/^100755 /
    end

    test "un lien a la place du scratchpad sur la forge : rien n'est suivi, rien n'est ecrit", %{
      tmp: tmp,
      bare: bare,
      seed: seed
    } do
      victim = Path.join(tmp, "victim")
      File.write!(victim, "intact\n")
      File.ln_s!(victim, Path.join(seed, "scratchpad.md"))
      seed_commit(seed, bare, "lien")
      tip = forge_git(bare, ["rev-parse", "workshop"])

      assert {:error, {:note_not_recorded, "not_a_regular_file"}} = park("une note")
      assert File.read!(victim) == "intact\n"
      assert forge_git(bare, ["rev-parse", "workshop"]) == tip
    end
  end

  describe "the nudge rides on the receipt" do
    test "the receipt counts NOTES, not lines" do
      {:ok, r1} = park("une")
      assert r1["notes"] == 1

      {:ok, r2} = park("deux\navec un retour")
      assert r2["notes"] == 2
    end

    test "under the threshold the receipt stays a receipt" do
      {:ok, r} = park("une")
      refute Map.has_key?(r, "next")
    end
  end

  describe "the face is pod-writable" do
    test "the engine never writes the face: a scratchpad link there points nowhere it writes", %{
      tmp: tmp,
      dir: dir
    } do
      victim = Path.join(tmp, "victim")
      File.write!(victim, "intact\n")
      File.ln_s!(victim, Path.join(dir, "scratchpad.md"))

      assert {:ok, %{"published" => true}} = park("une note")
      assert File.read!(victim) == "intact\n"
    end

    test "a planted key in the face: the note is published, no Git runs in the face", %{
      dir: dir,
      bare: bare
    } do
      {_, 0} = g(dir, ["config", "core.hooksPath", "/elsewhere"])
      {head, 0} = g(dir, ["rev-parse", "HEAD"])

      assert {:ok, %{"published" => true, "in_face" => false, "why" => why}} = park("une note")
      assert why =~ "untrusted_repo/forbidden_config_keys"
      refute why =~ dir
      assert forge_pad(bare) =~ "une note"
      assert elem(g(dir, ["rev-parse", "HEAD"]), 0) == head
    end

    test "a face WITHOUT its own .git: the note is on the forge only, no commit in a parent", %{
      tmp: tmp,
      dir: dir,
      bare: bare
    } do
      File.rm_rf!(Path.join(dir, ".git"))
      # The face sits inside a repository: Git run in the face would commit into THIS one.
      {_, 0} = git(["init", "-q", tmp])

      {_, 0} =
        g(tmp, [
          "-c",
          "user.email=h@x",
          "-c",
          "user.name=h",
          "commit",
          "-q",
          "--allow-empty",
          "-m",
          "p"
        ])

      assert {:ok, %{"published" => true, "in_face" => false}} = park("une note")
      assert forge_pad(bare) =~ "une note"
      {count, 0} = g(tmp, ["rev-list", "--count", "HEAD"])
      assert String.trim(count) == "1"
    end

    test "local edits of the scratchpad in the face: the note waits outside, said", %{
      dir: dir,
      bare: bare
    } do
      {:ok, _} = park("premiere")
      File.write!(Path.join(dir, "scratchpad.md"), "# tri en cours\n")

      assert {:ok, %{"published" => true, "in_face" => false, "why" => why}} = park("seconde")
      assert why =~ "scratchpad.md"
      assert why =~ "workshop_publish"
      assert forge_pad(bare) =~ "seconde"
      assert File.read!(Path.join(dir, "scratchpad.md")) == "# tri en cours\n"
    end
  end
end
