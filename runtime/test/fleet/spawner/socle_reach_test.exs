defmodule Fleet.Spawner.SocleReachTest do
  @moduledoc """
  The socle reaches the prompt of every role, as the spawn assembles it (`CanonProof.prompt/2`):
  a role of `fleet` whose draft is generated, a role of `web-demo` whose draft is written by
  hand, starfleet, and a role of a fixture catalogue — and an installed catalogue that does not
  conform is refused by the proof the boot plays. Serial: catalogue selection and images are
  global.
  """
  use ExUnit.Case, async: false

  alias Fleet.Spawner.CanonProof
  alias Fleet.SPBuilder.Socle

  @web_demo Path.expand("../../../../catalogues/web-demo", __DIR__)

  setup do
    on_exit(fn ->
      Fleet.CapProfile.Image.unpublish()
      Fleet.SPBuilder.Image.unpublish()
    end)

    :ok
  end

  # The catalogue taken whole, images published, as `mix lcars.catalogue.verify` reads it.
  defp under_catalogue(root, fun) do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_root, root)
    :ok = Fleet.CapProfile.publish_image!()
    :ok = Fleet.SPBuilder.publish_image!()
    fun.()
  end

  defp prompt!(role, root \\ nil) do
    assert {:ok, prompt} = CanonProof.prompt(role, root)
    prompt
  end

  defp occurrences(prompt, id),
    do: prompt |> String.split(String.trim(Socle.text_of!(id))) |> length() |> Kernel.-(1)

  defp assert_socle(prompt, ids, refused \\ []) do
    for id <- ids do
      assert occurrences(prompt, id) == 1, "#{id}: #{occurrences(prompt, id)} copies"
    end

    for id <- refused, do: assert(occurrences(prompt, id) == 0, "#{id} is not due here")
  end

  @producer ~w(core/evidence core/producer-output adresser-un-agent)
  @judge ~w(core/evidence core/judge-verdict adresser-un-agent)

  test "a fleet producer with a generated draft: its socle, each once — nothing added twice" do
    prompt = prompt!("engineer")

    assert_socle(prompt, @producer, ~w(core/judge-verdict))
    refute prompt =~ "<!-- socle:", "the generated draft already carries its blocks"
  end

  test "a fleet judge: the verdict block reaches it" do
    assert_socle(prompt!("qualifier"), @judge)
  end

  test "starfleet, written by hand: the composition adds the socle its draft does not carry" do
    prompt = prompt!("starfleet")
    assert_socle(prompt, ~w(core/evidence adresser-un-agent), ~w(core/producer-output))
  end

  test "web-demo, four hand-written drafts and no modop declared: each role receives its socle" do
    under_catalogue(@web_demo, fn ->
      assert_socle(prompt!("dev", @web_demo), @producer, ~w(core/judge-verdict))
      assert_socle(prompt!("writer", @web_demo), @producer, ~w(core/judge-verdict))

      for judge <- ~w(code-reviewer spec-reviewer) do
        assert_socle(prompt!(judge, @web_demo), @judge, ~w(core/producer-output))
      end

      # The draft is still the author's, and it comes last.
      draft = File.read!(Path.join(@web_demo, "sp_builder/sp_drafts/agent-dev-base.md"))
      assert String.ends_with?(prompt!("dev", @web_demo), draft)
    end)
  end

  @tag :tmp_dir
  test "a fixture catalogue's role, a draft of three words, receives its socle", %{
    tmp_dir: tmp
  } do
    root = Path.join(tmp, "fixture")
    File.cp_r!(@web_demo, root)
    File.write!(Path.join(root, "sp_builder/sp_drafts/agent-dev-base.md"), "# Dev, sans plus.\n")

    under_catalogue(root, fn ->
      prompt = prompt!("dev", root)
      assert_socle(prompt, @producer)
      assert String.ends_with?(prompt, "# Dev, sans plus.\n")
    end)
  end

  @tag :tmp_dir
  test "an INSTALLED catalogue that replaces a socle block is refused by the boot's proof", %{
    tmp_dir: tmp
  } do
    install = Path.join(tmp, "installed")
    root = Path.join(install, "web-demo")
    File.mkdir_p!(install)
    File.cp_r!(@web_demo, root)
    shadow = Path.join(root, "sp_builder/sp_blocks/core/evidence.md")
    File.mkdir_p!(Path.dirname(shadow))
    File.write!(shadow, "## Preuve — quand on a le temps\n")

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [install])
    :ok = Fleet.CapProfile.publish_image!()
    :ok = Fleet.SPBuilder.publish_image!()

    error = assert_raise RuntimeError, fn -> CanonProof.prove_all!() end
    assert error.message =~ "catalogue `web-demo`"
    assert error.message =~ "`core/evidence`"
    assert error.message =~ shadow
    assert error.message =~ ~r/roles it is due to: [^)]*\bdev\b/
  end
end
