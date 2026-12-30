defmodule Fleet.Project.OrgTest do
  @moduledoc """
  An org as the public forge shows it: the meta-project is the project whose upstream is the
  org's `<org>.github.io`, its members the projects whose upstream is another repository of the
  org — nobody lists them. The human declares only what the org holds (`owns`). Inert while the lot
  is off; never read as « no org » when it cannot be read.
  """
  # Serial: the lot's switch is node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.Project.Org
  alias Fleet.Support.OrgFixture

  @moduletag :tmp_dir

  @owns ["9_Assets/zurp.yml", "LICENSE", ".github/workflows/"]

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "projects")
    File.mkdir_p!(root)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :project_org_enabled, true)
    {:ok, root: root, o: [code_root: root]}
  end

  defp declare(root, extra \\ []) do
    OrgFixture.declare!(
      root,
      Keyword.merge(
        [meta: "site", members: ~w(basilisk unicorn), others: ~w(kraken), owns: @owns],
        extra
      )
    )
  end

  describe "off (the default)" do
    test "every reader answers :none, whatever the declarations say", %{root: root, o: o} do
      declare(root)
      Application.put_env(:lcars_fleet, :project_org_enabled, false)

      assert Org.declared("fleet/site", o) == :none
      assert Org.org_of("fleet/basilisk", o) == :none
      assert Org.membership("fleet/site", "fleet/basilisk", o) == :not_member
    end

    test "absent from the configuration is off" do
      Application.delete_env(:lcars_fleet, :project_org_enabled)
      refute Org.enabled?()
    end
  end

  describe "an org read from GitHub" do
    setup %{root: root} do
      declare(root)
      :ok
    end

    # ⚖ capitaine, 2026-10-10 : le site est un projet ordinaire, membre de son org, qui en porte la
    # charte ; l'org est menée par starfleet.
    test "the project of the org's site charters it: its members found, not listed, itself among them",
         %{o: o} do
      assert {:ok,
              %{
                meta: "fleet/site",
                members: ["fleet/basilisk", "fleet/site", "fleet/unicorn"],
                owns: ["9_Assets/zurp.yml", "LICENSE", ".github/workflows"]
              }} = Org.declared("fleet/site", o)
    end

    test "a project imported from the org is a member from its import on", %{root: root, o: o} do
      OrgFixture.write!(root, "kaiju", %{"upstream" => "https://github.com/zUrp/kaiju.git"})

      assert {:ok, %{meta: "fleet/site"}} = Org.org_of("fleet/kaiju", o)
      assert {:ok, %{members: members}} = Org.declared("fleet/site", o)
      assert "fleet/kaiju" in members
    end

    test "a member finds its org, the site too; a project of no org is a member of none",
         %{o: o} do
      assert {:ok, %{meta: "fleet/site"}} = Org.org_of("fleet/basilisk", o)
      assert {:ok, %{meta: "fleet/site"}} = Org.org_of("fleet/site", o)
      assert Org.membership("fleet/site", "fleet/site", o) == :member
      assert Org.org_of("fleet/kraken", o) == :none
      assert Org.org_of("fleet/absent", o) == :none
      assert Org.membership("fleet/site", "fleet/unicorn", o) == :member
      assert Org.membership("fleet/site", "fleet/kraken", o) == :not_member
    end

    test "the org's profile (`.github`) is no member: it is the meta-project's output", %{
      root: root,
      o: o
    } do
      OrgFixture.write!(root, "profile", %{"upstream" => "https://github.com/zUrp/.github"})
      assert Org.org_of("fleet/profile", o) == :none
      assert {:ok, %{members: members}} = Org.declared("fleet/site", o)
      refute "fleet/profile" in members
    end

    test "names compare as the forge compares them, case aside", %{root: root, o: o} do
      OrgFixture.write!(root, "kaiju", %{"upstream" => "https://GitHub.com/ZURP/kaiju"})
      assert {:ok, %{meta: "fleet/site"}} = Org.org_of("fleet/kaiju", o)
      assert Org.membership("FLEET/site", "fleet/basilisk", o) == :member
      # a project is its directory on this machine: another owner's name for it is still it
      assert Org.membership("other/site", "fleet/basilisk", o) == :member
      assert Org.membership("fleet/kraken", "fleet/basilisk", o) == :not_member
    end

    test "another GitHub org, another forge: not this org", %{root: root, o: o} do
      OrgFixture.write!(root, "zeta", %{"upstream" => "https://github.com/other/zeta"})
      OrgFixture.write!(root, "gamma", %{"upstream" => "https://gitlab.com/zUrp/gamma"})
      assert Org.org_of("fleet/zeta", o) == :none
      assert Org.org_of("fleet/gamma", o) == :none
    end

    test "a project that is no site leads nothing; owns may be absent", %{root: root, o: o} do
      assert Org.declared("fleet/basilisk", o) == :none
      declare(root, owns: nil)
      assert {:ok, %{owns: []}} = Org.declared("fleet/site", o)
    end
  end

  # Revue 2026-10-08 : sans geste de l'humain, un agent qui importait un `<org>.github.io` créait
  # une org — le périmètre est l'humain.
  describe "the human says which project leads its org" do
    test "an org's site imported without the human's org block leads nothing", %{
      root: root,
      o: o
    } do
      declare(root)
      OrgFixture.write!(root, "site", %{"upstream" => "https://github.com/zUrp/zUrp.github.io"})

      assert Org.declared("fleet/site", o) == :none
      assert Org.org_of("fleet/basilisk", o) == :none
    end

    test "an org block on an upstream that is no site: said, to the members it may concern", %{
      root: root,
      o: o
    } do
      declare(root)

      OrgFixture.write!(root, "site", %{
        "upstream" => "http://github.com/zUrp/zUrp.github.io",
        "org" => %{}
      })

      assert {:error, {:org_meta_not_a_site, _}} = Org.declared("fleet/site", o)

      assert {:error, {:org_invalid, "site", :org_meta_not_a_site}} =
               Org.org_of("fleet/basilisk", o)
    end

    test "a member migrated to another catalogue keeps its org, named by its origin", %{
      root: root,
      o: o
    } do
      declare(root)

      for {dir, owner} <- [{"basilisk", "biz"}, {"site", "fleet"}] do
        git_dir = Path.join([root, dir, ".git"])
        File.mkdir_p!(git_dir)

        File.write!(Path.join(git_dir, "config"), """
        [core]
        \tbare = false
        [remote "origin"]
        \turl = https://forge.local/#{owner}/#{dir}.git
        \tfetch = +refs/heads/*:refs/remotes/origin/*
        """)
      end

      assert {:ok, %{members: ["biz/basilisk", "fleet/site", "fleet/unicorn"]}} =
               Org.declared("fleet/site", o)

      assert Org.membership("fleet/site", "biz/basilisk", o) == :member
      assert {:ok, %{meta: "fleet/site"}} = Org.org_of("biz/basilisk", o)
    end
  end

  describe "what cannot be read, or is not valid, is an error, never a guess" do
    test "an owned path that is not relative to the member's root", %{root: root, o: o} do
      bads = ["/etc/passwd", "../x", "a/../b", "a//b", "./a", "", "/"]
      patterns = ["LICENSE*", "a?b", "[ab]", "a\\b", " a", "a ", "a\nb", "x//"]

      for bad <- bads ++ patterns do
        declare(root, owns: [bad])

        assert {:error, {:org_owns_not_relative_paths, [^bad]}} = Org.declared("fleet/site", o),
               inspect(bad)
      end
    end

    test "a trailing slash is dropped; a path owned twice is an error", %{root: root, o: o} do
      declare(root, owns: ["docs/", "LICENSE"])
      assert {:ok, %{owns: ["docs", "LICENSE"]}} = Org.declared("fleet/site", o)

      declare(root, owns: ["docs/", "docs", "LICENSE"])
      assert {:error, {:org_owns_twice, ["docs"]}} = Org.declared("fleet/site", o)
    end

    test "the org block holds owns only: a key of the old form is said", %{root: root, o: o} do
      OrgFixture.write!(root, "site", %{
        "upstream" => "https://github.com/zUrp/zUrp.github.io",
        "org" => %{"meta" => "fleet/site", "members" => ["fleet/basilisk"]}
      })

      OrgFixture.write!(root, "basilisk", %{"upstream" => "https://github.com/zUrp/basilisk"})

      assert {:error, {:org_unknown_keys, ["members", "meta"]}} = Org.declared("fleet/site", o)
      assert {:error, {:org_unknown_keys, _}} = Org.org_of("fleet/basilisk", o)
    end

    test "a member's own declaration that does not read", %{root: root, o: o} do
      declare(root)
      File.write!(Path.join([root, "basilisk", ".lcars.json"]), "{not json")
      assert {:error, {:declaration_unreadable, "basilisk"}} = Org.org_of("fleet/basilisk", o)
      assert {:error, _} = Org.membership("fleet/site", "fleet/basilisk", o)
    end

    # Revue 2026-10-08 : une déclaration en cours d'édition ne retient que ce qu'elle peut concerner.
    test "a declaration that does not read and may be the site: its org's members are told so",
         %{root: root, o: o} do
      declare(root)

      File.write!(
        Path.join([root, "site", ".lcars.json"]),
        ~s({"upstream": "https://github.com/zUrp/zUrp.github.io", "org": {"own)
      )

      assert {:error, {:org_invalid, "site", {:declaration_unreadable, "site"}}} =
               Org.org_of("fleet/basilisk", o)

      # a project of another org, or of none, is held up by nothing
      OrgFixture.write!(root, "zeta", %{"upstream" => "https://github.com/other/zeta"})
      assert Org.org_of("fleet/zeta", o) == :none
      assert Org.org_of("fleet/kraken", o) == :none
    end

    test "two projects claiming one site: an error naming both", %{root: root, o: o} do
      declare(root)

      OrgFixture.write!(root, "site2", %{
        "upstream" => "https://github.com/zUrp/zurp.github.io",
        "org" => %{}
      })

      assert {:error, {:several_meta_projects, "zUrp", metas}} = Org.org_of("fleet/basilisk", o)
      assert Enum.sort(metas) == ["site", "site2"]
    end

    test "a code root that does not read", %{root: root} do
      declare(root)
      other = Path.join(root, "nowhere")
      OrgFixture.write!(other, "basilisk", %{"upstream" => "https://github.com/zUrp/basilisk"})
      File.chmod!(other, 0o300)
      on_exit(fn -> File.chmod(other, 0o700) end)

      assert {:error, {:code_root_unreadable, _}} =
               Org.org_of("fleet/basilisk", code_root: other)
    end
  end

  test "where a mandate stands, from its ticket's state and labels" do
    assert Org.mandate_outcome("closed", ["stage/merged"]) == "merged"
    assert Org.mandate_outcome("closed", ["stage/retired"]) == "retired"
    assert Org.mandate_outcome("closed", []) == "closed"
    assert Org.mandate_outcome("open", ["lcars-awaits-arch-redirect"]) == "awaits_org"
    assert Org.mandate_outcome("open", []) == "open"
    assert Org.mandate_closed?("retired")
    refute Org.mandate_closed?("awaits_org")
  end

  describe "what a delivery in a member may not touch (lot 5)" do
    setup %{root: root} do
      declare(root)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :project_org_owned_paths, true)
      :ok
    end

    defp unread, do: fn -> flunk("the provenance must not be read") end

    test "outside a mandate of its org: what the org holds", %{o: o} do
      assert Org.off_limits("fleet/basilisk", fn -> :none end, o) ==
               ["9_Assets/zurp.yml", "LICENSE", ".github/workflows"]

      # a provenance naming another project is no mandate of this org
      assert ["9_Assets/zurp.yml" | _] =
               Org.off_limits("fleet/basilisk", fn -> {:ok, "fleet/other"} end, o)
    end

    # The site is a member like any other: what the org holds, it holds there too.
    test "the site, a member: held as the others", %{o: o} do
      assert Org.off_limits("fleet/site", fn -> :none end, o) ==
               ["9_Assets/zurp.yml", "LICENSE", ".github/workflows"]
    end

    test "a mandate of its org: nothing held", %{o: o} do
      assert Org.off_limits("fleet/basilisk", fn -> {:ok, "Fleet/Site"} end, o) == []
    end

    test "a repository in no org, an org holding nothing: nothing, the ticket unread", %{
      root: root,
      o: o
    } do
      assert Org.off_limits("fleet/kraken", unread(), o) == []

      declare(root, owns: nil)
      assert Org.off_limits("fleet/basilisk", unread(), o) == []
    end

    test "what cannot be told is unknown, never « nothing held »", %{root: root, o: o} do
      assert {:unknown, {:provenance_unreadable, :timeout}} =
               Org.off_limits("fleet/basilisk", fn -> {:error, :timeout} end, o)

      File.write!(Path.join([root, "basilisk", ".lcars.json"]), "{not json")
      assert {:unknown, {:org_unreadable, _}} = Org.off_limits("fleet/basilisk", unread(), o)
    end

    test "the guard off, or the org lot: nothing, nothing read", %{o: o} do
      Application.put_env(:lcars_fleet, :project_org_owned_paths, false)
      assert Org.off_limits("fleet/basilisk", unread(), o) == []

      Application.put_env(:lcars_fleet, :project_org_owned_paths, true)
      Application.put_env(:lcars_fleet, :project_org_enabled, false)
      assert Org.off_limits("fleet/basilisk", unread(), o) == []
    end
  end

  test "the declaration schema admits an org block of owns, and refuses another form", %{
    tmp_dir: tmp
  } do
    dir = Path.join(tmp, "decl")
    File.mkdir_p!(dir)

    assert :ok =
             Fleet.Project.Declaration.write(dir,
               workflow_map: "brief-gate",
               justification: "x",
               org_block: %{"owns" => ["LICENSE"]}
             )

    assert {:error, {:invalid_declaration, _}} =
             Fleet.Project.Declaration.write(dir,
               workflow_map: "brief-gate",
               justification: "x",
               org_block: %{"meta" => "fleet/site", "members" => ["fleet/basilisk"]}
             )
  end

  # ⚖ capitaine, 2026-10-10 : starfleet mène les orgs — il les trouve par leur nom GitHub, et les
  # lit toutes, en direct.
  describe "the orgs, for their lead" do
    test "an org found by its GitHub name, case aside; one this machine does not charter is none",
         %{root: root, o: o} do
      declare(root)
      assert {:ok, %{meta: "fleet/site", github: "zUrp"}} = Org.chartered("ZURP", o)
      assert Org.chartered("other", o) == :none

      Application.put_env(:lcars_fleet, :project_org_enabled, false)
      assert Org.chartered("zUrp", o) == :none
      assert Org.all(o) == []
    end

    test "every org, sorted; a charter that does not read is listed, never dropped", %{
      root: root,
      o: o
    } do
      declare(root)
      OrgFixture.declare!(root, org: "Alpha", meta: "alpha-site", members: ~w(alpha-one))

      assert [{:ok, %{github: "Alpha", meta: "fleet/alpha-site"}}, {:ok, %{github: "zUrp"}}] =
               Org.all(o)

      # a charter whose block is not a valid org
      OrgFixture.write!(root, "alpha-site", %{
        "upstream" => "https://github.com/Alpha/Alpha.github.io",
        "org" => %{"members" => ["x"]}
      })

      assert [{:error, {"Alpha", _}}, {:ok, %{github: "zUrp"}}] = Org.all(o)
    end

    # Revue hostile 2026-10-10 : une charte au JSON tronqué disparaissait de la liste.
    test "a charter whose declaration does not even parse: listed as unreadable", %{
      root: root,
      o: o
    } do
      declare(root)

      File.write!(
        Path.join([root, "site", ".lcars.json"]),
        ~s({"upstream": "https://github.com/zUrp/zUrp.github.io", "org": {"own)
      )

      assert [{:error, {"site", _}}] = Org.all(o)
    end

    test "an origin in the scp form names the project as the https one does", %{
      root: root,
      o: o
    } do
      declare(root)

      File.write!(
        Path.join([root, "site", ".git", "config"]),
        "[remote \"origin\"]\n\turl = git@forge.test:fleet/site.git\n"
      )

      assert {:ok, %{meta: "fleet/site"}} = Org.chartered("zUrp", o)
    end

    test "a charter without an origin is named by nothing: refused, never guessed", %{
      root: root,
      o: o
    } do
      declare(root)
      File.rm_rf!(Path.join([root, "site", ".git"]))
      assert {:error, {:charter_origin_unreadable, "site"}} = Org.chartered("zUrp", o)
    end

    test "the lead is the permanent pod of the onboarder role" do
      assert Org.lead_pod_id() == {:ok, Fleet.Spawner.PermanentBoot.pod_id_for("starfleet")}
      assert Fleet.Project.Roles.org_lead_role() == "starfleet"
      assert Fleet.Project.Roles.org_lead_role(org_lead_role: "other") == "other"
    end
  end
end
