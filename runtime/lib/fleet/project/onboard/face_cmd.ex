defmodule Fleet.Project.Onboard.FaceCmd do
  @moduledoc """
  Git in one face of a project, the sandbox chosen by the caller, who knows which face it holds:
  the workshop face (`face_sandbox: true`) is a pod's repository, its Git runs in the sandbox of
  `Fleet.PodRepo.FaceGit`, which sees only that face; the code and ops faces run Git directly
  (`Fleet.Project.GitOps`, without the forge's credentials). The results have the same shapes.
  """

  alias Fleet.PodRepo.FaceGit
  alias Fleet.Project.GitOps

  @doc "Runs `git <args>` in `dir`. Option `:face_sandbox` (default false)."
  @spec run(Path.t(), [String.t()], keyword()) :: :ok | {:error, term()}
  def run(dir, args, opts \\ []) do
    if sandbox?(opts),
      do: FaceGit.run(dir, args),
      else: GitOps.run(["-C", dir | args], auth: false)
  end

  @doc "Like `run/3`, returning the trimmed output."
  @spec read(Path.t(), [String.t()], keyword()) :: {:ok, String.t()} | {:error, term()}
  def read(dir, args, opts \\ []) do
    if sandbox?(opts),
      do: FaceGit.read(dir, args),
      else: GitOps.read(["-C", dir | args], auth: false)
  end

  @doc "The option for `dir` among a project's faces: the sandbox for its workshop face only."
  @spec for_face(Path.t(), %{required(:workshop) => Path.t(), optional(atom()) => Path.t()}) ::
          keyword()
  def for_face(dir, %{workshop: workshop}), do: [face_sandbox: dir == workshop]

  defp sandbox?(opts), do: Keyword.get(opts, :face_sandbox, false)
end
