defmodule Fleet.Support.OrgFixture do
  use Boundary, deps: [], exports: []

  @moduledoc """
  An organisation of projects on disk, as `Fleet.Project.Org` reads it: project directories under
  a code root, each with a declaration whose `upstream` is a GitHub repository. The meta-project's
  upstream is `<org>.github.io`; its `org` block carries `owns` when given.
  """

  @doc """
  Writes the declarations of `meta` (the org's site) and of each member under `root`, the GitHub
  org being `org`. `others` are project directories with no upstream (in no org). Returns `root`.
  """
  @spec declare!(Path.t(), keyword()) :: Path.t()
  def declare!(root, opts) do
    org = Keyword.get(opts, :org, "zUrp")
    meta = Keyword.fetch!(opts, :meta)

    # The human's gesture: the meta-project's `org` block, with what the org holds when given.
    meta_block =
      case Keyword.get(opts, :owns) do
        nil -> %{"org" => %{}}
        owns -> %{"org" => %{"owns" => owns}}
      end

    write!(
      root,
      meta,
      Map.put(meta_block, "upstream", "https://github.com/#{org}/#{org}.github.io")
    )

    # The site's code face knows its fleet name by its origin, as on a machine: an org found by its
    # GitHub name (`Org.chartered/2`) names its site by it, with no other name to fall back on.
    origin!(root, meta, Keyword.get(opts, :owner, "fleet"))

    for m <- Keyword.get(opts, :members, []),
        do: write!(root, m, %{"upstream" => "https://github.com/#{org}/#{m}"})

    for o <- Keyword.get(opts, :others, []), do: write!(root, o, %{})
    root
  end

  @doc "Writes `dir`'s `.git/config` with an origin on this machine's forge, `<owner>/<dir>`."
  @spec origin!(Path.t(), String.t(), String.t()) :: :ok
  def origin!(root, dir, owner) do
    File.mkdir_p!(Path.join([root, dir, ".git"]))

    File.write!(
      Path.join([root, dir, ".git", "config"]),
      "[remote \"origin\"]\n\turl = https://forge.test/#{owner}/#{dir}.git\n"
    )
  end

  @doc "Writes one project's declaration under `root` (`pipeline_default` added)."
  @spec write!(Path.t(), String.t(), map()) :: :ok
  def write!(root, dir, fields) do
    File.mkdir_p!(Path.join(root, dir))

    File.write!(
      Path.join([root, dir, ".lcars.json"]),
      Jason.encode!(Map.merge(%{"pipeline_default" => "brief-gate"}, fields))
    )
  end
end
