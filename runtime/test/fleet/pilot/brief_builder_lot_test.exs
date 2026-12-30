defmodule Fleet.Pilot.BriefBuilderLotTest do
  @moduledoc """
  Where a producer's build order (`BriefBuilder.build_brief/8`) says its ticket's lot is: off the
  workshop face, matter beside the code at `refs/lcars/lot`, pinned; on the workshop face, the base
  its workspace starts from. Read from the ticket's own body, so a `Brief:` pointer — which
  replaces the body in the order — does not lose it.
  """
  use ExUnit.Case, async: true

  alias Fleet.Pilot.BriefBuilder
  alias Fleet.Workflow.BriefArtifact

  @moduletag :tmp_dir

  @repo "acme/widget"
  @lot "lcars/lot-morse-ui-v2"
  @sha String.duplicate("ab", 20)
  @beside "## La matière de ton ticket — un lot, à côté du code"
  @base "## La matière de ton ticket — un lot"

  defmodule LotForge do
    def get_issue(_repo, _n, _opts), do: {:ok, %{"body" => "brief sans critères"}}
    def get_predecessor_result(_repo, _n, _opts), do: :none
  end

  # The project's ops face, where the order reads the brief and the architect's arbitrations.
  defp ops_face(tmp) do
    face = Path.join(tmp, "widget")

    unless File.dir?(Path.join(face, ".git")) do
      File.mkdir_p!(face)
      {_, 0} = System.cmd("git", ["init", "-q"], cd: face)
    end

    face
  end

  defp order(body, step_spec, tmp) do
    _ = ops_face(tmp)

    assert {:ok, order, "worker", _mount} =
             BriefBuilder.build_brief(
               %Fleet.CapProfile{
                 kind: "CapabilityProfile",
                 metadata: %{"name" => "engineer"},
                 spec: %{"brief_kind" => "worker"}
               },
               "engineer",
               %BriefBuilder.Access{forge: LotForge, repo: @repo, forge_opts: []},
               42,
               %{"number" => 42, "body" => body},
               {"pipe", "build"},
               step_spec,
               ops_root: tmp
             )

    order
  end

  defp lot_line, do: Fleet.Forge.Protocol.lot_pointer_line(@lot, @sha)

  # A ticket whose brief lives in ops: the order carries the mounted file, not the body.
  defp pointed_body(tmp) do
    face = ops_face(tmp)
    {:ok, %{ref: ref, sha: sha}} = BriefArtifact.commit(face, "LE BRIEF.\n", name_hint: "brf")

    "Résumé.\n\n" <> lot_line() <> "\n" <> Fleet.Layout.brief_pointer_trailer(ref, sha, @repo)
  end

  test "a code ticket's order names refs/lcars/lot and the pinned commit", %{tmp_dir: tmp} do
    text = order("traite le paquet\n\n" <> lot_line(), %{}, tmp)

    assert text =~ @beside
    assert text =~ "`refs/lcars/lot`"
    assert text =~ "`#{@sha}`"
    assert text =~ "`#{@lot}`"
    # how to take the files, and that the lot is not the base
    assert text =~ "git checkout refs/lcars/lot -- <chemin>"
    assert text =~ "ne la fusionne pas"
  end

  test "behind a Brief: pointer the order still says where the lot is", %{tmp_dir: tmp} do
    text = order(pointed_body(tmp), %{"face" => "code"}, tmp)

    assert text =~ "~/issues/brief.md"
    assert text =~ @beside
    assert text =~ "`#{@sha}`"
  end

  test "a workshop ticket's order says the lot is its base", %{tmp_dir: tmp} do
    text = order(lot_line(), %{"face" => "workshop"}, tmp)

    assert text =~ @base
    refute text =~ @beside
    assert text =~ "le lot est ta base"
    assert text =~ "`#{@sha}`"
  end

  test "a ticket without a lot carries no lot section", %{tmp_dir: tmp} do
    refute order("un brief sans lot", %{}, tmp) =~ @base
  end
end
