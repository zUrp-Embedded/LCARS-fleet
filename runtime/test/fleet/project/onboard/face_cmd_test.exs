defmodule Fleet.Project.Onboard.FaceCmdTest do
  @moduledoc """
  The caller chooses the sandbox for the workshop face. The witness is where the two roads part: a
  face given through a link is refused by the sandbox (it binds only a path that resolves to
  itself), where Git on the host would follow the link.
  """
  use ExUnit.Case, async: true

  alias Fleet.Project.Onboard.FaceCmd

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap

  setup %{tmp_dir: tmp} do
    {out, 0} = System.cmd("readlink", ["-f", tmp])
    tmp = String.trim(out)
    face = Path.join(tmp, "face")
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "workshop", face])
    {_, 0} = System.cmd("git", ["-C", face, "remote", "add", "origin", "/forge/o/p.git"])
    link = Path.join(tmp, "link")
    File.ln_s!(face, link)
    %{face: face, link: link}
  end

  test "the workshop face's Git runs in the sandbox", %{face: face, link: link} do
    assert {:ok, "/forge/o/p.git"} =
             FaceCmd.read(face, ["config", "--get", "remote.origin.url"], face_sandbox: true)

    assert {:error, {:face_refused, _}} =
             FaceCmd.read(link, ["config", "--get", "remote.origin.url"], face_sandbox: true)
  end

  test "the other faces run Git on the host", %{link: link} do
    assert {:ok, "/forge/o/p.git"} = FaceCmd.read(link, ["config", "--get", "remote.origin.url"])
  end

  test "for_face/2 gives the sandbox to the workshop face alone", %{face: face} do
    dirs = %{code: "/c", ops: "/o", workshop: face}
    assert FaceCmd.for_face(face, dirs) == [face_sandbox: true]
    assert FaceCmd.for_face("/c", dirs) == [face_sandbox: false]
  end
end
