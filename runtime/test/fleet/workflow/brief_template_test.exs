defmodule Fleet.Workflow.BriefTemplateTest do
  @moduledoc """
  F-23: render a catalogue template, reject missing files/assigns, ship values verbatim.
  """
  # Serial: the per-catalogue cases set the node-global installation config.
  use ExUnit.Case, async: false

  alias Fleet.Workflow.BriefTemplate

  test "renders a real template with all slots filled (substitution without evaluation)" do
    out =
      BriefTemplate.render("work-order-build", %{
        "role" => "engineer",
        "issue" => "3",
        "brief_body" => "Do X.",
        "ci_trial_section" => ""
      })

    assert out =~ "# Ordre de mission — engineer — ticket #3"
    assert out =~ "Do X."
    refute out =~ "{{"
  end

  test "a value carrying {{...}} is DATA: shipped verbatim, never substituted, never refused" do
    # Substitution is NOT evaluation: an injected `{{token}}` is not re-substituted, even when an
    # assign of that name exists.
    out =
      BriefTemplate.render("work-order-build", %{
        "role" => "engineer",
        "issue" => "3",
        "brief_body" => "sneaky {{signature}}",
        "ci_trial_section" => "",
        "signature" => "SIGN"
      })

    assert out =~ "sneaky {{signature}}"
    refute out =~ "SIGN"
  end

  # beta, 2026-10-06 : le reviewer de fleet/zurp-astronomics-site#50 citait `{{product}}`, un jeton des
  # gabarits de README du site ; l'ordre de rework refusait de se construire et le poll du dépôt
  # levait à chaque tick — l'engineer ne recevait jamais la demande de modification.
  test "a rework order whose feedback quotes a README template token is built, the quote intact" do
    out =
      BriefTemplate.render("work-order-rework", %{
        "role" => "engineer",
        "pr" => "50",
        "feedback_section" =>
          "La signature « {{product}} » a encore deux sources dans `content/`."
      })

    assert out =~ "# Ordre de rework — engineer — PR #50"
    assert out =~ "La signature « {{product}} » a encore deux sources"
  end

  test "missing template file → raises (File.Error), never a silent fallback" do
    assert_raise File.Error, fn -> BriefTemplate.render("does-not-exist", %{}) end
  end

  test "token absent from assigns → raises (KeyError) — a calibration error is LOUD" do
    assert_raise KeyError, fn -> BriefTemplate.render("work-order-build", %{"role" => "x"}) end
  end

  describe "a project's orders come from its catalogue" do
    @describetag :tmp_dir

    # Installation config, not HOME: System.user_home!/0 caches the VM's original home.
    setup %{tmp_dir: tmp} do
      dir = Path.join([tmp, "catalogues", "mobile"])
      File.mkdir_p!(Path.join(dir, Fleet.Catalogue.rel(:brief_templates)))
      File.write!(Path.join(dir, "catalogue.yaml"), "api_version: 1\nname: mobile\n")

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [
        Path.join(tmp, "catalogues")
      ])

      {:ok, dir: dir}
    end

    defp own(dir, name, body),
      do:
        File.write!(Path.join([dir, Fleet.Catalogue.rel(:brief_templates), name <> ".md"]), body)

    test "an installed catalogue's own template is the one rendered for its project", %{dir: dir} do
      own(dir, "work-order-rework", "<!-- h -->\nMOBILE rework {{pr}}")

      assert BriefTemplate.render("work-order-rework", %{"pr" => "7"}, repo: "mobile/app") ==
               "MOBILE rework 7"
    end

    test "a template its catalogue does not ship comes from the system's neutral defaults" do
      out =
        BriefTemplate.render(
          "work-order-rework",
          %{"role" => "dev", "pr" => "7", "feedback_section" => "F"},
          repo: "mobile/app"
        )

      assert out =~ "# Ordre de rework — dev — PR #7"

      assert BriefTemplate.path("work-order-rework", "mobile/app") =~
               Fleet.Catalogue.system_root()
    end

    test "a repository outside every catalogue reads the default catalogue", %{dir: dir} do
      own(dir, "work-order-rework", "MOBILE")

      assert BriefTemplate.path("work-order-rework", "lcars/system-repo") ==
               Path.join(Fleet.Catalogue.brief_templates_root(), "work-order-rework.md")

      assert BriefTemplate.path("work-order-rework", nil) ==
               BriefTemplate.path("work-order-rework", "lcars/system-repo")
    end
  end
end
