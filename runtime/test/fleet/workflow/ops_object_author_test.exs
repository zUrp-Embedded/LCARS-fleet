defmodule Fleet.Workflow.OpsObjectAuthorTest do
  @moduledoc """
  Two identities on an ops commit: the author is the role that wrote the content, the committer
  is always the system. Read from the commit itself (`%an <%ae>`, `%cn <%ce>`), in a local repo.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Workflow.{OpsObject, OpsObjectSync}

  @moduletag :tmp_dir

  # The default catalogue's roles, named with their catalogue: a bare role can be ambiguous while
  # another test installs more catalogues.
  @scoper {"fleet", "scoper"}
  @qualifier {"fleet", "qualifier"}

  defp git_init(dir) do
    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    :ok
  end

  defp identities(dir, sha) do
    {out, 0} = System.cmd("git", ["show", "-s", "--format=%an <%ae>%n%cn <%ce>", sha], cd: dir)
    [author, committer] = out |> String.trim() |> String.split("\n")
    %{author: author, committer: committer}
  end

  defp system do
    %{name: name, email: email} = ForgeIdentity.system_identity()
    "#{name} <#{email}>"
  end

  defp account(role_ref) do
    {:ok, login} = Fleet.CapProfile.forge_login(role_ref)
    login
  end

  defp commit!(dir, ref, content, opts) do
    {:ok, sha, _push} = OpsObject.commit_object(dir, ref, content, [label: "verdict"] ++ opts)
    sha
  end

  test "author_role: the role's forge account authors the object, the system commits it",
       %{tmp_dir: tmp} do
    git_init(tmp)
    sha = commit!(tmp, "verdicts/issue-1-scoper.md", "verdict\n", author_role: @scoper)

    login = account(@scoper)
    refute login == ForgeIdentity.system_identity().name, "the fixture must discriminate"

    assert identities(tmp, sha) == %{
             author: "#{login} <#{ForgeIdentity.forge_email(login)}>",
             committer: system()
           }
  end

  test "no author_role: the system is author AND committer", %{tmp_dir: tmp} do
    git_init(tmp)
    sha = commit!(tmp, "briefs/issue-1-engineer.md", "order\n", [])

    assert identities(tmp, sha) == %{author: system(), committer: system()}
  end

  test "an explicit :author changes the author only — the committer stays the system",
       %{tmp_dir: tmp} do
    git_init(tmp)
    sha = commit!(tmp, "x.md", "x\n", author: {"someone", "someone@lcars.local"})

    assert identities(tmp, sha) == %{author: "someone <someone@lcars.local>", committer: system()}
  end

  test "one account, one identity: a role's objects share an author, another role's differ",
       %{tmp_dir: tmp} do
    git_init(tmp)
    a = commit!(tmp, "verdicts/issue-1-scoper.md", "one\n", author_role: @scoper)
    b = commit!(tmp, "gate-verdicts/issue-2-scoper.md", "two\n", author_role: @scoper)
    c = commit!(tmp, "verdicts/issue-1-qualifier.md", "three\n", author_role: @qualifier)

    assert identities(tmp, a).author == identities(tmp, b).author
    refute identities(tmp, a).author == identities(tmp, c).author
    login = account(@qualifier)
    assert identities(tmp, c).author == "#{login} <#{login}@lcars.local>"
  end

  test "a role that does not resolve: the object is archived under the system, and it is said",
       %{tmp_dir: tmp} do
    git_init(tmp)
    ghost = [author_role: {"fleet", "no-such-role"}]

    {sha, log} = with_log(fn -> commit!(tmp, "verdicts/issue-1-ghost.md", "ghost\n", ghost) end)

    assert identities(tmp, sha) == %{author: system(), committer: system()}
    assert File.read!(Path.join(tmp, "verdicts/issue-1-ghost.md")) == "ghost\n"
    assert log =~ "author of verdicts/issue-1-ghost.md NOT resolved"
  end

  test "a nil role (author_role/2 of a non-binary role) archives under the system, said",
       %{tmp_dir: tmp} do
    git_init(tmp)
    assert OpsObjectSync.author_role("fleet/proj", nil) == nil

    {sha, log} = with_log(fn -> commit!(tmp, "v.md", "v\n", author_role: nil) end)

    assert identities(tmp, sha).author == system()
    assert log =~ "NOT resolved"
  end

  test "author_role/2 is the project's forge key of the role" do
    assert OpsObjectSync.author_role("fleet/proj", "scoper") == {"fleet", "scoper"}
    assert OpsObjectSync.author_role(nil, "scoper") == "scoper"
  end

  test "through the serializer's entry point, the author still reaches the commit",
       %{tmp_dir: tmp} do
    git_init(tmp)

    {:ok, sha, _} =
      OpsObjectSync.commit_object(tmp, "verdicts/issue-3-scoper.md", "s\n",
        label: "verdict",
        author_role: @scoper
      )

    login = account(@scoper)
    assert identities(tmp, sha).author == "#{login} <#{login}@lcars.local>"
    assert identities(tmp, sha).committer == system()
  end
end
