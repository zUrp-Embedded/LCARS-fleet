defmodule Fleet.Pilot.BriefBuilderProducerFrameTest do
  @moduledoc """
  What a producer's order carries beside its brief, at build (`BriefBuilder.build_brief/8`) and at
  rework (`BriefBuilder.rework_order/7`): the ticket's `Criteria:` document, at the version the
  PR's judges receive; the order in which its sources prevail; what the PR's judges receive.

  The project's ops face is a real git workspace under the test's tmp dir, the one the judges'
  `criteria.md` is read from: the producer and the juror are built on the same ticket, and the
  test compares what each was handed.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Fleet.Pilot.BriefBuilder
  alias Fleet.Workflow.BriefArtifact

  @moduletag :tmp_dir

  @repo "acme/widget"

  @criteria_heading "## Les critères de ta livraison — ceux que les juges de ta PR appliqueront"
  @unread_heading "## Les critères de ta livraison — NON LUS"
  @sources_heading "## Tes sources, et laquelle prime quand elles se contredisent"
  @judges_heading "## Ce que reçoivent les juges de ta PR"

  # The five rules of the ticket's « Décisions prises », in the order's words (whitespace folded).
  @rules [
    "1. Un arbitrage de l'architecte fait foi sur ce qu'il tranche.",
    "2. Une correction du juge de brief, vérifiée contre la source, l'emporte sur le brief et " <>
      "sur les critères qu'elle corrige.",
    "3. Sur ce que la livraison doit satisfaire, les critères l'emportent sur le brief. Sur la " <>
      "façon de faire, le brief l'emporte.",
    "4. Les documents que le brief cite, ceux de la ready room comme ceux de l'atelier, sont de " <>
      "la matière : ils n'ordonnent que ce que le brief en reprend.",
    "5. Le `CLAUDE.md` du projet donne ses conventions : elles s'appliquent sauf quand une source " <>
      "au-dessus dit autrement."
  ]

  # What the PR's judges receive, the list of the ticket's « Résultat », item by item.
  @judges_items [
    "- les critères : ",
    "- le verdict du juge de brief, quand une étape a jugé le brief : une correction qu'il écrit, " <>
      "vérifiée contre la source, compte pour eux comme un amendement des critères ;",
    "- les arbitrages de l'architecte sur ce ticket ;",
    "- ta note : le `summary` de ton `submit_result`",
    "- ton livrable : le diff de ta branche contre sa base et tes commits"
  ]

  # One forge for every order: the ticket (`_issue`: a `get_issue` answer, or `:raise`), no
  # predecessor payload (git-native deliverable), no review in force, a red CI on the PR's head.
  defmodule FrameForge do
    def get_issue(_repo, _n, opts) do
      case Keyword.get(opts, :_issue, {:ok, %{"body" => "brief sans critères"}}) do
        :raise -> raise "forge down"
        answer -> answer
      end
    end

    def get_predecessor_result(_repo, _n, _opts), do: :none
    def change_request_feedback(_repo, _pr, _opts), do: {:ok, []}
    def get_pull(_repo, _pr, _opts), do: {:ok, %{"head" => %{"sha" => "deadbeef"}}}
    def commit_ci_state(_repo, _sha, _opts), do: {:ok, :failure}
    def commit_ci_failures(_repo, _sha, _opts), do: {:ok, []}
  end

  # ---- helpers --------------------------------------------------------------------------------

  defp profile(role, kind),
    do: %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => role},
      spec: %{"brief_kind" => kind}
    }

  defp access(forge_opts \\ []),
    do: %BriefBuilder.Access{forge: FrameForge, repo: @repo, forge_opts: forge_opts}

  defp ops_face(tmp) do
    work_dir = Path.join(tmp, "widget")
    File.mkdir_p!(work_dir)
    {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)
    work_dir
  end

  defp commit_doc(work_dir, content, opts) do
    {:ok, %{ref: ref, sha: sha}} = BriefArtifact.commit(work_dir, content, opts)
    {ref, sha}
  end

  defp criteria_line({ref, sha}), do: Fleet.Layout.criteria_pointer_line(ref, sha, @repo)

  # A ticket whose brief lives in ops (`Brief:`) and whose criteria are pinned at their first
  # version, a later version of the same document committed after: the judges get the pinned one.
  defp pinned_ticket(tmp) do
    face = ops_face(tmp)
    {brief_ref, brief_sha} = commit_doc(face, "LE BRIEF DU PRODUCTEUR.\n", name_hint: "brf")
    crit = [name_hint: "crit", kind: "judge"]
    pinned = commit_doc(face, "1. CRITÈRE-ÉPINGLÉ\n2. la PR le dit\n", crit)
    _later = commit_doc(face, "CRITÈRE-POSTÉRIEUR\n", crit)

    body =
      "Résumé.\n\n" <>
        criteria_line(pinned) <>
        "\n" <> Fleet.Layout.brief_pointer_trailer(brief_ref, brief_sha, @repo)

    {body, pinned}
  end

  defp build(body, tmp) do
    BriefBuilder.build_brief(
      profile("engineer", "worker"),
      "engineer",
      access(),
      42,
      %{"number" => 42, "body" => body},
      {"pipe", "build"},
      %{},
      ops_root: tmp
    )
  end

  defp build_order(body, tmp) do
    assert {:ok, order, "worker", _mount} = build(body, tmp)
    order
  end

  defp rework(issue_answer, tmp, opts \\ []) do
    BriefBuilder.rework_order(
      "engineer",
      FrameForge,
      @repo,
      7,
      [_issue: issue_answer],
      {"pipe", "build"},
      opts ++ [issue: 42, ticket: 42, ops_root: tmp]
    )
  end

  defp rework_order(issue_answer, tmp, opts \\ []) do
    assert {:ok, order} = rework(issue_answer, tmp, opts)
    order
  end

  defp juror(body, tmp) do
    BriefBuilder.build_brief(
      profile("qualifier", "judge"),
      "qualifier",
      access(_issue: {:ok, %{"body" => body}}),
      42,
      %{},
      {"pipe", "review"},
      %{},
      judge_kind: :juror,
      pr_producer: "engineer",
      ops_root: tmp
    )
  end

  defp flat(text), do: String.replace(text, ~r/\s+/, " ")

  # ---- critère 1 — les critères arrivent au producteur -----------------------------------------

  describe "critère 1 — the build order hands the producer its criteria" do
    test "a Criteria pointer → the order quotes the document at the version the juror is mounted",
         %{tmp_dir: tmp} do
      {body, {ref, sha}} = pinned_ticket(tmp)

      order = build_order(body, tmp)
      assert order =~ @criteria_heading
      assert order =~ "**— Début des critères —**\n\n1. CRITÈRE-ÉPINGLÉ\n2. la PR le dit\n\n"
      refute order =~ "CRITÈRE-POSTÉRIEUR"

      # The juror built on the same ticket is mounted the very document the producer was handed.
      assert {:ok, _juror, "judge", %{ref: ^ref, sha: ^sha, filename: "criteria.md"}} =
               juror(body, tmp)

      # The brief stays the mounted file, and no pin is handed to relay.
      refute order =~ "LE BRIEF DU PRODUCTEUR."
      refute order =~ ref
      refute order =~ sha
    end

    test "an inline brief with a Criteria pointer → the criteria are quoted too",
         %{tmp_dir: tmp} do
      pinned = tmp |> ops_face() |> commit_doc("CRITÈRE-INLINE\n", kind: "judge")

      order = build_order("brief inline\n\n" <> criteria_line(pinned), tmp)
      assert order =~ "brief inline"
      assert order =~ @criteria_heading
      assert order =~ "CRITÈRE-INLINE"
    end

    test "no Criteria pointer → no criteria section; the judges' criteria are said to be the brief",
         %{tmp_dir: tmp} do
      ops_face(tmp)
      order = build_order("brief sans critères", tmp)

      refute order =~ "## Les critères de ta livraison"
      refute order =~ "Début des critères"
      assert flat(order) =~ "- les critères : le brief, qui en tient lieu"
    end

    test "a broken Criteria pointer fails the order, as it fails the juror's dispatch",
         %{tmp_dir: tmp} do
      {ref, sha} = tmp |> ops_face() |> commit_doc("X\n", kind: "judge")

      for pointer <- [{ref, String.duplicate("0", 40)}, {"notes/ailleurs.md", sha}] do
        body = "brief\n\n" <> criteria_line(pointer)

        assert {:error, {:criterion_unavailable, {:criteria_pointer, _}}} = build(body, tmp)
        assert {:error, {:criterion_unavailable, {:criteria_pointer, _}}} = juror(body, tmp)
      end
    end
  end

  describe "critère 1 — the rework order hands the producer its criteria, read from the ticket" do
    test "a Criteria pointer → the order quotes the document at the version the juror is mounted",
         %{tmp_dir: tmp} do
      {body, {ref, sha}} = pinned_ticket(tmp)

      order = rework_order({:ok, %{"body" => body}}, tmp)
      assert order =~ "# Ordre de reprise — engineer — PR #7"
      assert order =~ @criteria_heading
      assert order =~ "**— Début des critères —**\n\n1. CRITÈRE-ÉPINGLÉ\n2. la PR le dit\n\n"
      refute order =~ "CRITÈRE-POSTÉRIEUR"

      assert {:ok, _juror, "judge", %{ref: ^ref, sha: ^sha}} = juror(body, tmp)
    end

    test "every resumption of the producer carries it: review, conflict, architect",
         %{tmp_dir: tmp} do
      {body, _pinned} = pinned_ticket(tmp)

      for opts <- [
            [],
            [conflict: :producer, base_branch: "main"],
            [arch_instruction: "Retire le cache."]
          ] do
        order = rework_order({:ok, %{"body" => body}}, tmp, opts)
        assert order =~ "CRITÈRE-ÉPINGLÉ", inspect(opts)
        assert order =~ @sources_heading, inspect(opts)
        assert order =~ @judges_heading, inspect(opts)
      end
    end

    test "no Criteria pointer → no criteria section", %{tmp_dir: tmp} do
      ops_face(tmp)
      order = rework_order({:ok, %{"body" => "brief sans critères"}}, tmp)

      refute order =~ "## Les critères de ta livraison"
      refute order =~ "Début des critères"
      assert flat(order) =~ "- les critères : le brief, qui en tient lieu"
    end

    test "a broken Criteria pointer fails the order", %{tmp_dir: tmp} do
      {ref, _sha} = tmp |> ops_face() |> commit_doc("X\n", kind: "judge")
      body = "brief\n\n" <> criteria_line({ref, String.duplicate("0", 40)})

      assert {:error, {:criterion_unavailable, {:criteria_pointer, _}}} =
               rework({:ok, %{"body" => body}}, tmp)
    end

    test "a ticket that does not answer → the order is built and says the criteria were not read",
         %{tmp_dir: tmp} do
      ops_face(tmp)

      for answer <- [{:error, :timeout}, :raise] do
        {order, log} = with_log(fn -> rework_order(answer, tmp) end)

        assert order =~ @unread_heading, inspect(answer)
        refute order =~ @criteria_heading
        assert order =~ @judges_heading
        assert log =~ "ticket"
      end
    end

    test "the outsider of an exception pass gets none of it", %{tmp_dir: tmp} do
      {body, _pinned} = pinned_ticket(tmp)

      order =
        rework_order({:ok, %{"body" => body}}, tmp, conflict: :exception, base_branch: "main")

      assert order =~ "Passe d'exception"
      refute order =~ "CRITÈRE-ÉPINGLÉ"
      refute order =~ @sources_heading
      refute order =~ @judges_heading
    end
  end

  # ---- critères 2 et 3 — l'ordre des sources, ce que reçoivent les juges -----------------------

  describe "critères 2 et 3 — the producer's order says which source prevails and what judges get" do
    test "build and rework, with and without criteria", %{tmp_dir: tmp} do
      {body, _pinned} = pinned_ticket(tmp)

      orders = [
        build_order(body, tmp),
        build_order("brief sans critères", tmp),
        rework_order({:ok, %{"body" => body}}, tmp),
        rework_order({:ok, %{"body" => "brief sans critères"}}, tmp)
      ]

      for order <- orders do
        flat = flat(order)
        assert order =~ @sources_heading
        for rule <- @rules, do: assert(flat =~ rule, rule)

        assert order =~ @judges_heading
        for item <- @judges_items, do: assert(flat =~ item, item)

        # Before the runtime's contract floor, which closes the order.
        [_frame, floor] = String.split(order, @judges_heading, parts: 2)
        assert floor =~ "## Le contrat de ta livraison — écrit par le runtime"
      end
    end

    test "with criteria, the judges' criteria are the document, not the brief", %{tmp_dir: tmp} do
      {body, _pinned} = pinned_ticket(tmp)

      for order <- [build_order(body, tmp), rework_order({:ok, %{"body" => body}}, tmp)] do
        assert flat(order) =~ "- les critères : le document ci-dessus, à la même version"
        assert flat(order) =~ "à la même version — pas le brief ;"
      end
    end

    test "the summary is no longer said to be the only voice: the judges read it too",
         %{tmp_dir: tmp} do
      ops_face(tmp)
      order = build_order("brief sans critères", tmp)

      refute order =~ "seule voix"
      assert flat(order) =~ "et auprès des juges de la PR, qui le reçoivent"

      assert flat(order) =~
               "Ton `summary` a donc deux lecteurs : l'humain qui relira la PR, et ces juges."
    end
  end
end
