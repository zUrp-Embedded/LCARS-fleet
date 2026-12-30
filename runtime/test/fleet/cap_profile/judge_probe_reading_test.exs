defmodule Fleet.CapProfile.JudgeProbeReadingTest do
  @moduledoc """
  The PR judges read the red a `relevant` probe hands them, not only its verdict.

  A `relevant` proves that the suite turns red without the delivered code, not that the tests of
  the criteria do: any red test is enough, and a suite that stops at its first failure plays none
  after it (starust #88, run 10107). What the judges are told, wherever they read about the probe:

    - the order of `qualifier` and `reviewer`, rendered as the pods receive it — its probe section
      is the catalogue's `gate-brief-probe`, for a profile granted `run_probe`;
    - their system prompts (`method/test-evidence-review`, `method/review-conformance`), in fleet
      and in the regenerated embedded;
    - embedded's copy of `gate-brief-probe`, the system default one, and the `run_probe` tool's
      own description.

  Each says that `relevant` is not a proof of the criteria, to set the failed tests of the excerpt
  against the criteria, and to say in the verdict which criteria that red does not cover. Prose
  wraps anywhere: texts are compared with their whitespace folded.
  """
  # Serial: a case installs the repository's catalogues in the node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.CapProfile
  alias Fleet.Pilot.BriefBuilder

  @repo_root Path.expand("../../../..", __DIR__)
  @fleet Path.join(@repo_root, "runtime/priv/catalogue")
  @embedded Path.join(@repo_root, "catalogues/embedded")
  @system_probe Path.join(
                  @repo_root,
                  "runtime/priv/catalogue-system/workflow/brief_templates/gate-brief-probe.md"
                )

  @pr_judges ["qualifier", "reviewer"]

  # The instruction, in the words every text shares.
  @instruction [
    "prouve que la suite rougit sans le code livré, pas que les tests",
    "rougissent",
    "`suite_output`",
    "non fiable",
    "Confronte les tests en échec de",
    "aux critères",
    "un critère dont aucun test n'a rougi",
    "n'est pas prouvé par la sonde",
    "dit quels critères ne sont pas couverts par ce rouge"
  ]

  # The words that said otherwise, and must not come back.
  @retired ["**elle le prouve**", "`relevant` (elle le prouve)", "la suite prouve le code livré"]

  defp flat(text), do: String.replace(text, ~r/\s+/, " ")

  defp holds!(text, where) do
    folded = flat(text)

    for phrase <- @instruction do
      assert String.contains?(String.downcase(folded), String.downcase(phrase)),
             "#{where} lost: #{phrase}"
    end

    for phrase <- @retired do
      refute folded =~ phrase, "#{where} still says: #{phrase}"
    end
  end

  # Issue 42 as the forge gives it: no thread, no predecessor payload, an inline criterion.
  defmodule Forge do
    @moduledoc false
    def get_predecessor_result(_repo, _n, _opts), do: :none
    def get_issue(_repo, 42, _opts), do: {:ok, %{"body" => "CRITÈRE : la constante vaut 512."}}
    def list_comments(_repo, 42, _opts), do: {:ok, []}
    def change_request_feedback(_repo, _pr, _opts), do: {:ok, []}
    def get_pull(_repo, _pr, _opts), do: {:error, :not_stubbed}
  end

  defp resolved!(role, root) do
    assert {:ok, profile} = CapProfile.resolve(CapProfile, role, [], root),
           "#{role} does not resolve in #{root}"

    profile
  end

  # The order a PR juror of `repo` receives on issue 42's deliverable.
  defp judge_order(role, root, repo) do
    profile = resolved!(role, root)
    assert "run_probe" in CapProfile.mcp_fleet_tools(profile), "#{role} of #{root}: no run_probe"

    {:ok, order, "judge", _mount} =
      BriefBuilder.build_brief(
        profile,
        role,
        %BriefBuilder.Access{forge: Forge, repo: repo, forge_opts: []},
        42,
        %{},
        {"pipe", "review"},
        %{},
        judge_kind: :juror,
        pr_producer: "engineer"
      )

    order
  end

  describe "the order of each PR judge, rendered" do
    setup do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [
        Path.join(@repo_root, "catalogues")
      ])

      :ok
    end

    for {name, root, repo} <- [
          {"fleet", @fleet, "acme/widget"},
          {"embedded", @embedded, "embedded/widget"}
        ],
        role <- @pr_judges do
      test "#{role} of #{name}: a relevant is set against the criteria" do
        order = judge_order(unquote(role), unquote(root), unquote(repo))
        assert order =~ "mcp__fleet__run_probe"
        holds!(order, "the order of #{unquote(role)} of #{unquote(name)}")
      end
    end
  end

  describe "the system prompts of each PR judge" do
    for {name, root} <- [{"fleet", @fleet}, {"embedded", @embedded}], role <- @pr_judges do
      test "#{role} of #{name}" do
        sp = unquote(role) |> Fleet.SPBuilder.sp_draft_path(unquote(root)) |> File.read!()
        holds!(sp, "the prompt of #{unquote(role)} of #{unquote(name)}")
      end
    end
  end

  describe "every other text that tells a judge what a probe means" do
    test "the probe section of fleet, of embedded, and the system default" do
      for root <- [@fleet, @embedded] do
        path = Path.join([root, "workflow/brief_templates/gate-brief-probe.md"])
        holds!(File.read!(path), path)
      end

      holds!(File.read!(@system_probe), @system_probe)
    end

    test "the run_probe tool's description" do
      %{description: description} = Fleet.MCP.PodTools.get_tools()["run_probe"]
      holds!(description, "run_probe's description")
    end
  end
end
