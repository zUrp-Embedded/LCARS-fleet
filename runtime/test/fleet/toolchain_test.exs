defmodule Fleet.ToolchainTest do
  @moduledoc """
  Stable manifests for human review, correlation keys and the renderer/converger round-trip.
  """
  use ExUnit.Case, async: true

  alias Fleet.Toolchain

  defp apt(pkgs),
    do: %{"ecosystem" => "python", "evidence" => "boom", "apt" => %{"packages" => pkgs}}

  describe "validate_form/1 — exactement une forme, et un refus plutôt qu'une réparation" do
    test "une forme : accepté" do
      assert :ok = Toolchain.validate_form(apt(["python3-venv"]))
    end

    test "aucune forme : refusé, et le message nomme les trois" do
      assert {:error, {:toolchain_form, msg}} =
               Toolchain.validate_form(%{"ecosystem" => "python", "evidence" => "x"})

      assert msg =~ "aucune forme"
      assert msg =~ "apt" and msg =~ "installer" and msg =~ "sysroot"
    end

    test "deux formes : refusé — on n'en choisit PAS une pour le pod" do
      req =
        apt(["a"])
        |> Map.put("sysroot", %{"arch" => "arm64", "sources" => [], "packages" => []})

      assert {:error, {:toolchain_form, msg}} = Toolchain.validate_form(req)
      assert msg =~ "2 formes"
    end
  end

  defp installer(fields) do
    %{
      "ecosystem" => "ghidra",
      "evidence" => "analyzeHeadless: command not found",
      "installer" =>
        Map.merge(
          %{
            "name" => "ghidra",
            "version" => "11.4.2",
            "sha256" => String.duplicate("a", 64),
            "url" =>
              "https://github.com/NationalSecurityAgency/ghidra/releases/download/x/ghidra.zip"
          },
          fields
        )
    }
  end

  # beta, 2026-09-26 -> 10-03 : le zip de Ghidra joué par `sh` à chaque passe du convergeur.
  describe "validate_form/1 — un installeur est ce que le convergeur en fera" do
    test "une archive déclarée, avec ses dossiers bin : acceptée" do
      req = installer(%{"archive" => "zip", "bin" => ["ghidra_11.4.2_PUBLIC/support"]})
      assert :ok = Toolchain.validate_form(req)
      assert Toolchain.render(req) =~ "  archive: zip\n"
      assert Toolchain.render(req) =~ "  bin:\n    - ghidra_11.4.2_PUBLIC/support"
    end

    test "une url d'archive sans `archive` : refusée, elle serait jouée comme un script" do
      assert {:error, {:toolchain_form, msg}} = Toolchain.validate_form(installer(%{}))
      assert msg =~ "ARCHIVE"
    end

    # Relecture hostile, 2026-10-03 : la casse et une requête cachaient l'archive.
    test "une url d'archive en majuscules, ou suivie d'une requête, reste une archive" do
      for url <- ["https://e.org/G.ZIP", "https://e.org/g.zip?raw=1", "https://e.org/g.tar.zst"] do
        assert {:error, {:toolchain_form, _}} =
                 Toolchain.validate_form(installer(%{"url" => url}))
      end
    end

    test "un env_script qui remonte hors de l'arbre : refusé — il est sourcé en root" do
      req = installer(%{"url" => "https://sh.rustup.rs", "env_script" => "../../etc/profile"})
      assert {:error, {:toolchain_form, msg}} = Toolchain.validate_form(req)
      assert msg =~ "env_script"
    end

    test "un format d'archive inconnu : refusé" do
      assert {:error, {:toolchain_form, _}} =
               Toolchain.validate_form(installer(%{"archive" => "rar"}))
    end

    test "un dossier bin qui remonte hors de l'arbre : refusé" do
      req = installer(%{"archive" => "zip", "bin" => ["../../usr/bin"]})
      assert {:error, {:toolchain_form, msg}} = Toolchain.validate_form(req)
      assert msg =~ "bin"
    end

    test "un script d'installation (pas une archive) reste accepté sans `archive`" do
      req = installer(%{"url" => "https://sh.rustup.rs"})
      assert :ok = Toolchain.validate_form(req)
    end
  end

  @rustup_args ~w(-y --no-modify-path --profile minimal --default-toolchain 1.83.0)

  # What a shell would read otherwise: the converger refuses each of them with the same pattern.
  @refused_args [
    "$HOME",
    "$(id)",
    "`id`",
    "a;b",
    "a|b",
    "a&b",
    "*",
    "a?",
    "~",
    "a b",
    "a'b",
    ~s(a"b),
    "a>b",
    "{a,b}",
    "a\\b",
    ""
  ]

  defp rustup(fields) do
    installer(
      Map.merge(
        %{
          "name" => "rustup-init",
          "version" => "1.29.3",
          "url" =>
            "https://static.rust-lang.org/rustup/archive/1.29.3/x86_64-unknown-linux-gnu/rustup-init",
          "run" => "binary",
          "args" => @rustup_args,
          "bin" => ["cargo/bin"],
          "env_script" => "cargo/env"
        },
        fields
      )
    )
  end

  # als-app, 2026-11-21 : `rustup-init` est un ELF, le convergeur l'a refusé (« pas de #! »).
  describe "validate_form/1 — un installeur binaire, et ses arguments" do
    test "un ELF déclaré `run: binary`, avec ses arguments : accepté, et rendu tel quel" do
      req = rustup(%{})
      assert :ok = Toolchain.validate_form(req)
      out = Toolchain.render(req)
      assert out =~ "  run: binary\n"

      assert out =~ ~s(  args:\n    - "-y"\n    - "--no-modify-path"\n    - "--profile"\n)
      assert out =~ ~s(    - minimal\n    - "--default-toolchain"\n    - "1.83.0"\n)
    end

    test "un argument qui porte un métacaractère ou une expansion : refusé, comme au convergeur" do
      for bad <- @refused_args do
        result = Toolchain.validate_form(rustup(%{"args" => ["-y", bad]}))
        assert {:error, {:toolchain_form, msg}} = result
        assert msg =~ "argument d'installeur refusé", "accepté : #{inspect(bad)}"
      end
    end

    test "des `args` sans `run: binary` : refusés — un script ne reçoit pas d'arguments" do
      req = update_in(rustup(%{}), ["installer"], &Map.delete(&1, "run"))
      assert {:error, {:toolchain_form, msg}} = Toolchain.validate_form(req)
      assert msg =~ "sans `run: binary`"
    end

    test "`run: binary` avec `archive` : refusé — un binaire s'exécute, une archive s'extrait" do
      assert {:error, {:toolchain_form, msg}} =
               Toolchain.validate_form(rustup(%{"archive" => "tar.gz"}))

      assert msg =~ "s'excluent"
    end

    test "un `run` inconnu : refusé" do
      assert {:error, {:toolchain_form, msg}} = Toolchain.validate_form(rustup(%{"run" => "sh"}))
      assert msg =~ "run"
    end

    test "`run: binary` sans arguments reste une forme valide" do
      assert :ok = Toolchain.validate_form(rustup(%{"args" => []}))
    end
  end

  describe "render/2 — le diff doit dire la vérité" do
    test "l'ordre des clefs est STABLE d'un rendu à l'autre" do
      req = %{
        "ecosystem" => "python",
        "evidence" => "ModuleNotFoundError: No module named 'yaml'",
        "apt" => %{"packages" => ["python3-yaml", "python3-dev"]},
        "egress_hosts" => ["pypi.org", "files.pythonhosted.org"]
      }

      assert Toolchain.render(req) == Toolchain.render(req)
    end

    test "les listes gardent l'ordre reçu — ce n'est pas un ensemble" do
      out = Toolchain.render(apt(["b-pkg", "a-pkg"]))
      b = :binary.match(out, "b-pkg") |> elem(0)
      a = :binary.match(out, "a-pkg") |> elem(0)
      assert b < a
    end

    test "`evidence` est rendu EN DERNIER et en bloc littéral" do
      out =
        Toolchain.render(Map.put(apt(["x"]), "evidence", "erreur: pas de wheel\n  ligne deux"))

      assert out =~ "evidence: |2-"

      assert out =~ "  erreur: pas de wheel"
      assert String.trim_trailing(out) |> String.ends_with?("  ligne deux")
    end

    # Une trace collee VERBATIM commence souvent par des espaces : sans indentation explicite, YAML
    # la prenait pour celle du bloc, et la ligne suivante, moins indentee, cassait le document.
    test "une `evidence` dont la PREMIÈRE ligne est indentée se relit, mot pour mot" do
      trace = "    File \"x.py\", line 3\nModuleNotFoundError: yaml"
      out = Toolchain.render(Map.put(apt(["x"]), "evidence", trace))
      assert {:ok, %{"evidence" => ^trace}} = YamlElixir.read_from_string(out)
    end

    test "les scalaires ambigus sont cités, les autres non" do
      req = %{
        "ecosystem" => "rust",
        "evidence" => "x",
        "installer" => %{
          "name" => "rustup",
          "url" => "https://sh.rustup.rs",
          "version" => "1.27",
          "sha256" => String.duplicate("a", 64)
        }
      }

      out = Toolchain.render(req)
      # A numeric version must remain a string in YAML.
      assert out =~ ~s(version: "1.27")
      assert out =~ "name: rustup"
    end

    test "une source apt avec `: ` est citée — sinon elle ouvre un mapping" do
      req = %{
        "ecosystem" => "cross-arm64",
        "evidence" => "x",
        "sysroot" => %{
          "arch" => "arm64",
          "sources" => ["deb http://deb.debian.org/debian bookworm main"],
          "packages" => ["libssl-dev"]
        }
      }

      assert Toolchain.render(req) =~ ~s(- "deb http://deb.debian.org/debian bookworm main")
    end

    test "l'en-tête dit ce que le merge engage" do
      out = Toolchain.render(apt(["x"]))
      assert out =~ "NE PAS ÉDITER"
      assert out =~ "au SHA de ce merge"
    end

    test "`requested_by` porte la traçabilité quand elle est fournie, et rien sinon" do
      with_meta = Toolchain.render(apt(["x"]), issue: 412, role: "engineer", work_item_id: "wi-1")
      assert with_meta =~ "requested_by:"
      assert with_meta =~ "issue: 412"

      refute Toolchain.render(apt(["x"])) =~ "requested_by:"
    end

    test "pas d'hôtes déclarés : pas de bloc vide dans le document" do
      refute Toolchain.render(apt(["x"])) =~ "egress_hosts"
    end
  end

  describe "les clefs de corrélation" do
    test "la branche est STABLE pour un work-item — un retry ne rouvre pas une seconde PR" do
      assert Toolchain.branch_for("wi-42", "python") == Toolchain.branch_for("wi-42", "python")
      assert Toolchain.branch_for("wi-42", "python") =~ "tool_request-"
    end

    # beta : une branche par demandeur, et la PR « esp-idf » portait quatre manifestes.
    test "deux écosystèmes, deux branches — une PR ne porte jamais une demande qu'elle ne nomme pas" do
      refute Toolchain.branch_for("wi-42", "java") == Toolchain.branch_for("wi-42", "ghidra")

      refute Toolchain.branch_for_pod("pod-a", "java") ==
               Toolchain.branch_for_pod("pod-a", "ghidra")
    end

    test "un work-item au nom exotique donne quand même un nom de branche valide" do
      assert Toolchain.branch_for("wi/42 étrange", "python") == "tool_request-wi-42-trange-python"
    end

    test "UN fichier par écosystème, pas un par demande" do
      assert Toolchain.manifest_path("python") == Toolchain.manifest_path("python")
      assert Toolchain.manifest_path("python") == "ops/toolchains.d/python.yaml"
      refute Toolchain.manifest_path("node") == Toolchain.manifest_path("python")
    end

    test "le marqueur est un commentaire HTML — invisible rendu, exact dans le corps" do
      assert Toolchain.marker(412) == "<!-- lcars-toolchain:412 -->"
    end

    test "le verrou d'attente est celui de Fleet.Labels, pas une chaîne recopiée" do
      assert Toolchain.waiting_label() == Fleet.Labels.awaits_toolchain()
      refute Toolchain.waiting_label() == Fleet.Labels.awaits_arch()
    end

    test "le dépôt est celui du domaine sysadmin, la branche n'est PAS `ops`" do
      assert Toolchain.ops_repo() == "lcars/_ops"
      assert Toolchain.branch() == "tool_request"
      refute Toolchain.branch() == "ops"
    end
  end

  describe "LE ROUND-TRIP écrivain↔lecteur — le témoin que la classe de panne exige" do
    # Feed actual render output to the real script parser: isolated fixtures missed a 4-space
    # writer / 2-space reader mismatch that silently produced an empty package list.
    @tag :requires_toolchain_script
    test "render/2 → list_under du convergeur : les paquets ressortent identiques" do
      manifest =
        Toolchain.render(
          %{
            "ecosystem" => "python",
            "evidence" => "boom",
            "apt" => %{"packages" => ["python3-yaml", "python3-venv"]}
          },
          issue: "issue-7",
          role: "engineer",
          work_item_id: "wi-1"
        )

      script = Path.expand("bin/lcars-toolchain-converge")

      # test_helper excludes :requires_toolchain_script when the script is unavailable in the
      # build context. Do not replace that with an empty successful body or an opaque shell exit 127.
      shell = """
      set -euo pipefail
      eval "$(sed -n '/^block_under()/,/^}/p' #{script})"
      eval "$(sed -n '/^list_under()/,/^}/p' #{script})"
      list_under "$(block_under "$(cat)" apt)" "  packages"
      """

      tmp = Fleet.TestEnv.tmp_path("roundtrip")
      File.write!(tmp <> ".sh", shell)
      File.write!(tmp <> ".yaml", manifest)

      on_exit(fn ->
        File.rm(tmp <> ".sh")
        File.rm(tmp <> ".yaml")
      end)

      {out, 0} = System.cmd("bash", ["-c", "bash #{tmp}.sh < #{tmp}.yaml"])
      assert String.split(out, "\n", trim: true) == ["python3-yaml", "python3-venv"]
    end

    # The quotes the renderer puts around `-y` must not reach the executable: what the converger
    # passes is what the pod asked for, entry for entry.
    @tag :requires_toolchain_script
    test "render/2 → list_under du convergeur : les arguments d'un installeur binaire ressortent identiques" do
      manifest = Toolchain.render(rustup(%{}), role: "architect")
      script = Path.expand("bin/lcars-toolchain-converge")

      shell = """
      set -euo pipefail
      eval "$(sed -n '/^block_under()/,/^}/p' #{script})"
      eval "$(sed -n '/^list_under()/,/^}/p' #{script})"
      list_under "$(block_under "$(cat)" installer)" "  args"
      """

      tmp = Fleet.TestEnv.tmp_path("roundtrip-args")
      File.write!(tmp <> ".sh", shell)
      File.write!(tmp <> ".yaml", manifest)

      on_exit(fn ->
        File.rm(tmp <> ".sh")
        File.rm(tmp <> ".yaml")
      end)

      {out, 0} = System.cmd("bash", ["-c", "bash #{tmp}.sh < #{tmp}.yaml"])
      assert String.split(out, "\n", trim: true) == @rustup_args
    end
  end

  describe "compare/2 — ce qu'un merge changerait pour le convergeur" do
    defp ghidra(extra, meta \\ [role: "architect"]) do
      Toolchain.render(
        Map.merge(
          %{
            "ecosystem" => "ghidra",
            "evidence" => "analyzeHeadless: command not found",
            "installer" => %{
              "name" => "ghidra",
              "url" => "https://example.org/ghidra.zip",
              "archive" => "zip",
              "version" => "12.1.4",
              "sha256" => String.duplicate("d", 64)
            },
            "egress_hosts" => ["example.org"]
          },
          extra
        ),
        meta
      )
    end

    defp with_bin(extra \\ %{}) do
      inst = %{
        "name" => "ghidra",
        "url" => "https://example.org/ghidra.zip",
        "archive" => "zip",
        "version" => "12.1.4",
        "sha256" => String.duplicate("d", 64),
        "bin" => ["ghidra_12.1.4_PUBLIC/support"]
      }

      ghidra(Map.put(extra, "installer", inst))
    end

    test "Ghidra sans `bin`, puis avec : une mise à jour, rien de retiré ni de changé" do
      assert {:update, [], []} = Toolchain.compare(ghidra(%{}), with_bin())
    end

    # Le cas de beta : l'evidence d'un pod est une trace collee telle quelle, souvent indentee en
    # tete. Lue avec le reste, elle rendait la declaration illisible — et tout retrait passait.
    test "une `evidence` collée qui casse le YAML ne désarme pas la garde des retraits" do
      raw =
        String.replace(
          with_bin(),
          ~r/evidence: \|2-\n.*/s,
          "evidence: |-\n      Traceback\n  KeyError: x\n"
        )

      assert {:error, _} = YamlElixir.read_from_string(raw)

      assert {:update, ["egress_hosts: example.org"], []} =
               Toolchain.compare(raw, with_bin(%{"egress_hosts" => []}))
    end

    test "seuls evidence et demandeur changent : le même effet" do
      other = ghidra(%{"evidence" => "autre"}, role: "engineer", issue: "issue-9")
      assert ghidra(%{}) != other
      assert :same = Toolchain.compare(ghidra(%{}), other)
    end

    test "un hôte d'egress retiré est nommé" do
      assert {:update, ["egress_hosts: example.org"], []} =
               Toolchain.compare(with_bin(), with_bin(%{"egress_hosts" => []}))
    end

    test "un ancien document illisible n'est jamais « le même »" do
      assert {:update, [], []} = Toolchain.compare("::: pas du yaml :::\n  - [", with_bin())
      assert {:update, [], []} = Toolchain.compare("juste une chaine\n", with_bin())
    end

    test "une liste rendue VIDE puis remplie ne retire rien" do
      empty = with_bin(%{}) |> String.replace(~r/  bin:\n    - \S+\n/, "  bin:\n")
      assert {:update, [], []} = Toolchain.compare(empty, with_bin())
    end

    # Le convergeur lit le TEXTE (sed/awk) : une liste en flux, il ne la voit pas. Un manifeste
    # retouche a la main n'est donc jamais « le meme » que le rendu, meme si le YAML dit pareil.
    test "un manifeste retouché à la main (liste en flux) : un changement, jamais « le même »" do
      edited = String.replace(with_bin(), ~r/bin:\n\s+- (\S+)/, "bin: [\\1]")
      refute edited == with_bin()
      assert {:update, [], []} = Toolchain.compare(edited, with_bin())
    end

    test "un CHAMP omis (archive) est un retrait, une autre valeur ne l'est pas" do
      no_archive =
        with_bin()
        |> String.split("\n")
        |> Enum.reject(&String.contains?(&1, "archive:"))
        |> Enum.join("\n")

      assert {:update, ["installer.archive"], []} = Toolchain.compare(with_bin(), no_archive)

      bumped = String.replace(with_bin(), ~s(version: "12.1.4"), ~s(version: "12.2"))
      refute bumped == with_bin()

      assert {:update, [], ["installer.version: 12.1.4 → 12.2"]} =
               Toolchain.compare(with_bin(), bumped)

      # Une version dont le dossier `bin` change RETIRE l'ancienne entree : c'est dit, et c'est
      # au demandeur de le confirmer (`replace`), pas a cette fonction de le deviner.
      assert {:update, ["installer.bin: ghidra_12.1.4_PUBLIC/support"], _} =
               Toolchain.compare(with_bin(), String.replace(with_bin(), "12.1.4", "12.2"))
    end

    test "un entier écrit à la main est l'entrée rendue entre guillemets, pas un retrait" do
      apt = fn pkgs -> Toolchain.render(%{"ecosystem" => "x", "apt" => %{"packages" => pkgs}}) end
      by_hand = String.replace(apt.(["2048"]), ~s("2048"), "2048")
      refute by_hand == apt.(["2048"])
      assert {:update, [], []} = Toolchain.compare(by_hand, apt.(["2048", "jq"]))
    end

    test "une autre forme se dit comme telle" do
      apt = Toolchain.render(%{"ecosystem" => "ghidra", "apt" => %{"packages" => ["ghidra"]}})
      assert {:form_change, "apt", "installer"} = Toolchain.compare(apt, with_bin())
    end
  end
end
