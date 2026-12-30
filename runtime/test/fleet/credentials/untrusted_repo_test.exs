defmodule Fleet.Credentials.UntrustedRepoTest do
  @moduledoc """
  The admission check the engine runs before executing Git in a repository a pod can write.

  Each refusal is proven by a repository that breaks exactly one rule, built with plain Git.
  The origin prefixes are an Application value, so this file is synchronous.
  """
  use ExUnit.Case, async: false

  alias Fleet.Credentials.UntrustedRepo

  @moduletag :tmp_dir

  @forge "http://forge.test:3000/"

  setup %{tmp_dir: tmp} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_repo_origin_prefixes, [@forge])
    dir = Path.join(tmp, "clone")
    {_, 0} = System.cmd("git", ["init", "-q", dir])
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", @forge <> "fleet/p.git"])
    {_, 0} = System.cmd("git", ["-C", dir, "config", "branch.main.remote", "origin"])
    {_, 0} = System.cmd("git", ["-C", dir, "config", "branch.main.merge", "refs/heads/main"])
    %{dir: dir, tmp: tmp}
  end

  defp set(dir, key, value), do: {_, 0} = System.cmd("git", ["-C", dir, "config", key, value])

  test "a plain clone of the forge passes", %{dir: dir} do
    assert :ok = UntrustedRepo.check(dir)
  end

  test "a symlinked working directory is refused — it may point at any repository", %{
    dir: dir,
    tmp: tmp
  } do
    link = Path.join(tmp, "link")
    File.ln_s!(dir, link)

    assert {:error, {:untrusted_repo, ^link, {:not_a_directory, ^link}}} =
             UntrustedRepo.check(link)
  end

  test "a gitfile `.git` is refused — it redirects to another repository", %{dir: dir, tmp: tmp} do
    other = Path.join(tmp, "other")
    File.mkdir_p!(other)
    File.write!(Path.join(other, ".git"), "gitdir: #{dir}/.git\n")

    assert {:error, {:untrusted_repo, _, {:not_a_directory, _}}} = UntrustedRepo.check(other)
  end

  test "borrowed objects (alternates) are refused — a fetch would serve another repository",
       %{dir: dir} do
    File.write!(Path.join(dir, ".git/objects/info/alternates"), "/elsewhere/.git/objects\n")

    assert {:error, {:untrusted_repo, _, {:forbidden_file, "objects/info/alternates"}}} =
             UntrustedRepo.check(dir)
  end

  test "attributes in .git/info are refused when not empty, admitted when empty", %{dir: dir} do
    path = Path.join(dir, ".git/info/attributes")
    File.write!(path, "")
    assert :ok = UntrustedRepo.check(dir)

    File.write!(path, "* diff=x\n")

    assert {:error, {:untrusted_repo, _, {:forbidden_file, "info/attributes"}}} =
             UntrustedRepo.check(dir)
  end

  for {key, value} <- [
        {"remote.origin.receivepack", "sh -c 'touch /tmp/x'"},
        {"diff.x.textconv", "cat"},
        {"filter.x.clean", "cat"},
        {"include.path", "/elsewhere/config"},
        {"http.proxy", "socks5h://localhost/sock"},
        {"core.hooksPath", "/elsewhere"},
        {"remote.origin.pushurl", "/elsewhere/repo.git"}
      ] do
    test "a planted `#{key}` is refused by the allowlist", %{dir: dir} do
      set(dir, unquote(key), unquote(value))
      # Git lists section and variable names in lower case (`core.hookspath`).
      expected = String.downcase(unquote(key))

      assert {:error, {:untrusted_repo, _, {:forbidden_config_keys, [^expected]}}} =
               UntrustedRepo.check(dir)
    end
  end

  test "an origin outside the admitted prefixes is refused — a local path runs its receive-pack",
       %{dir: dir} do
    set(dir, "remote.origin.url", "/tmp/evil.git")

    assert {:error, {:untrusted_repo, _, {:origin_not_admitted, "/tmp/evil.git"}}} =
             UntrustedRepo.check(dir)
  end

  test "no prefix configured admits no origin at all", %{dir: dir} do
    Application.delete_env(:lcars_fleet, :credentials_repo_origin_prefixes)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_forge_auth, nil)

    assert {:error, {:untrusted_repo, _, {:origin_not_admitted, _}}} = UntrustedRepo.check(dir)
  end

  test "without the explicit list, the forge auth prefix is the admitted origin", %{dir: dir} do
    Application.delete_env(:lcars_fleet, :credentials_repo_origin_prefixes)

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_forge_auth, %{
      url_prefix: @forge,
      account: "system_starfleet"
    })

    assert :ok = UntrustedRepo.check(dir)
  end

  test "a bare repository is refused — its `.git` is not a working clone", %{dir: dir} do
    set(dir, "core.bare", "true")
    assert {:error, {:untrusted_repo, _, {:bare_repository, "true"}}} = UntrustedRepo.check(dir)
  end

  # Git reads `bare` as a boolean: a key without a value is true, words ignore case.
  test "`bare` written as Git would still read it true is refused", %{dir: dir} do
    set(dir, "core.bare", "TRUE")
    assert {:error, {:untrusted_repo, _, {:bare_repository, "TRUE"}}} = UntrustedRepo.check(dir)

    config = Path.join(dir, ".git/config")
    File.write!(config, String.replace(File.read!(config), "bare = TRUE", "bare"))
    assert {:error, {:untrusted_repo, _, {:bare_repository, nil}}} = UntrustedRepo.check(dir)
  end

  # `git push origin` pushes to EVERY remote.origin.url: an admitted first value hid a second one.
  test "a second `remote.origin.url` is refused, not ignored", %{dir: dir} do
    {_, 0} = System.cmd("git", ["-C", dir, "config", "--add", "remote.origin.url", "/tmp/evil"])

    assert {:error, {:untrusted_repo, _, {:duplicate_config_keys, ["remote.origin.url"]}}} =
             UntrustedRepo.check(dir)
  end

  test "several `remote.origin.fetch` refspecs are admitted — that key is multi-valued", %{
    dir: dir
  } do
    {_, 0} =
      System.cmd("git", [
        "-C",
        dir,
        "config",
        "--add",
        "remote.origin.fetch",
        "+refs/tags/*:refs/tags/*"
      ])

    assert :ok = UntrustedRepo.check(dir)
  end

  test "a branch tracking anything but origin is refused — it may name a URL or a path", %{
    dir: dir
  } do
    set(dir, "branch.main.remote", "/tmp/evil.git")

    assert {:error, {:untrusted_repo, _, {:branch_remote_not_origin, "branch.main.remote", _}}} =
             UntrustedRepo.check(dir)
  end

  # Git appends reflogs and writes FETCH_HEAD, COMMIT_EDITMSG and refs through a symlink.
  for rel <- ["logs/HEAD", "FETCH_HEAD", "config", "refs/heads/main"] do
    test "a symlink at .git/#{rel} is refused — Git would write through it", %{
      dir: dir,
      tmp: tmp
    } do
      target = Path.join(tmp, "victim")
      File.write!(target, "")
      path = Path.join([dir, ".git", unquote(rel)])
      File.mkdir_p!(Path.dirname(path))
      File.rm(path)
      File.ln_s!(target, path)
      expected = unquote(rel)

      assert {:error, {:untrusted_repo, _, {:forbidden_file, ^expected}}} =
               UntrustedRepo.check(dir)
    end
  end

  # The origin is compared as a URL: these all start with the admitted string.
  for url <- [
        "http://forge.test:3000@evil.test/fleet/p.git",
        "http://forge.test:3000.evil.test/fleet/p.git",
        "https://forge.test:3000/fleet/p.git",
        "http://forge.test:3001/fleet/p.git"
      ] do
    test "an origin that only LOOKS admitted is refused: #{url}", %{dir: dir} do
      set(dir, "remote.origin.url", unquote(url))
      assert {:error, {:untrusted_repo, _, {:origin_not_admitted, _}}} = UntrustedRepo.check(dir)
    end
  end

  test "an admitted prefix without a trailing slash still compares by path segment", %{dir: dir} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_repo_origin_prefixes, [
      "http://forge.test:3000/fleet"
    ])

    assert :ok = UntrustedRepo.check(dir)
    set(dir, "remote.origin.url", "http://forge.test:3000/fleetevil/p.git")
    assert {:error, {:untrusted_repo, _, {:origin_not_admitted, _}}} = UntrustedRepo.check(dir)
  end

  test "an admitted absolute path admits local repositories below it, and only those", %{
    dir: dir,
    tmp: tmp
  } do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_repo_origin_prefixes, [
      Path.join(tmp, "forges")
    ])

    set(dir, "remote.origin.url", Path.join(tmp, "forges/p.git"))
    assert :ok = UntrustedRepo.check(dir)

    set(dir, "remote.origin.url", Path.join(tmp, "forges/../elsewhere/p.git"))
    assert {:error, {:untrusted_repo, _, {:origin_not_admitted, _}}} = UntrustedRepo.check(dir)
  end

  # Without remote.origin.url, `git push origin` reads `origin` as a local PATH.
  test "no origin is refused by default, admitted with `origin: :optional` (no transfer)", %{
    dir: dir
  } do
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "remove", "origin"])

    assert {:error, {:untrusted_repo, _, {:origin_not_admitted, nil}}} = UntrustedRepo.check(dir)
    assert :ok = UntrustedRepo.check(dir, origin: :optional)
  end

  test "`origin: :optional` still refuses an origin that is present and not admitted", %{dir: dir} do
    set(dir, "remote.origin.url", "/tmp/evil.git")

    assert {:error, {:untrusted_repo, _, {:origin_not_admitted, "/tmp/evil.git"}}} =
             UntrustedRepo.check(dir, origin: :optional)
  end

  # grafts and shallow change which history Git shows; the engine never clones shallow.
  for rel <- ["info/grafts", "shallow"] do
    test "a `.git/#{rel}` file is refused — it rewrites the history Git shows", %{dir: dir} do
      path = Path.join([dir, ".git", unquote(rel)])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
      expected = unquote(rel)

      assert {:error, {:untrusted_repo, _, {:forbidden_file, ^expected}}} =
               UntrustedRepo.check(dir)
    end
  end

  test "user.name and user.email set by a pod in its clone are admitted", %{dir: dir} do
    set(dir, "user.name", "someone")
    set(dir, "user.email", "someone@lcars.local")
    assert :ok = UntrustedRepo.check(dir)
  end

  test "an admitted root of \"/\" admits every local path", %{dir: dir, tmp: tmp} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_repo_origin_prefixes, ["/"])
    set(dir, "remote.origin.url", Path.join(tmp, "anywhere/p.git"))
    assert :ok = UntrustedRepo.check(dir)
  end

  test "an agent's habits are admitted: pull.rebase, push.autoSetupRemote, branch rebase, --no-tags",
       %{dir: dir} do
    set(dir, "pull.rebase", "false")
    set(dir, "push.autoSetupRemote", "true")
    set(dir, "branch.main.rebase", "true")
    set(dir, "remote.origin.tagopt", "--no-tags")
    assert :ok = UntrustedRepo.check(dir)
  end

  test "`remote.origin.tagopt` other than --no-tags is refused — it widens the engine's fetches",
       %{dir: dir} do
    set(dir, "remote.origin.tagopt", "--tags")

    assert {:error,
            {:untrusted_repo, _, {:forbidden_config_value, "remote.origin.tagopt", "--tags"}}} =
             UntrustedRepo.check(dir)
  end
end
