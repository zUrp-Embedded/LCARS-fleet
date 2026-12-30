defmodule Fleet.MCP.PodTools.Delegation.Workshop do
  @moduledoc """
  Workshop face: root/workspace resolution for lots and scratchpad, and the PUBLICATION of what a
  delegator wrote there.

  A producer never pushes: it holds no forge credential (`Fleet.CapProfile.DisallowedTools`), and
  `git_ops_denied: [push]` in its cap-profile says so, because publication is a system act.
  `publish/1` is that act, named: the runtime publishes what the architect COMMITTED in its face, as a producer's delivery is published — the face's HEAD read by the sandboxed
  upload-pack into an engine quarantine, every commit the forge does not have judged there against
  the forge's own refs (never the face's remote-tracking refs, which the architect writes), pushed
  from the quarantine to the configured forge URL. It commits nothing in the pod's place: the
  commits are the architect's, under its human's identity, and what it has not committed is named
  in the receipt and stays in the face.

  The face is the architect's repository, mounted read-write in its pod: the engine's Git there
  (alignment, status) runs in the sandbox of `Fleet.PodRepo.FaceGit`, which sees only the face.
  What it answers is the face's word; what leaves is judged on the face read again.
  """

  require Logger

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Layout
  alias Fleet.MCP.PodTools.Delegation.Gate
  alias Fleet.PodRepo.FaceGit
  alias Fleet.Project.WorktreeSync
  alias Fleet.Workflow.Deliverable

  # Resolve the project's basename under workshop; this is a layout rule, not an authorization check.
  @doc false
  @spec lot_workspace(String.t()) :: String.t()
  def lot_workspace(repo), do: Path.join(root(), Layout.project_name(repo))

  @doc false
  @spec root() :: String.t()
  def root,
    do: Application.get_env(:lcars_fleet, :mcp_workshop_root) || Layout.workshop_root()

  @doc """
  Publishes the commits of the project's workshop face that the forge does not have.

  LA MEME GARDE QUE POUR UN LIVRABLE court sur ce qui part (`Fleet.Workflow.DeliverableGate`) :
  ascendance, identites (l'humain de l'architecte, le systeme), secrets connus, fichiers de
  credentials par leur nom, chemins de gouvernance. C'est un chemin d'ecriture vers la forge
  declenche par un pod, et la face porte ce qu'un humain y a laisse — un `.env`, une cle, un PDF
  prive. Un refus ne defait RIEN : les commits sont ceux de l'architecte, ils restent dans la face,
  et le pod lit ce qui les a arretes.

  La face est TENUE pendant toute la publication (`WorktreeSync.with_writer_face/3`) : aucun
  alignement ne s'y glisse. Une face ou l'architecte a une operation en cours (fusion, rebase), ou
  hors de sa branche, est refusee avant tout geste (`{:face_busy, branche, quoi}`).

  Ce qui n'est pas commite ne part pas : le recu le nomme (`not_committed`), chemin par chemin tel
  que Git le voit. Rien de commite que la forge n'ait deja : rien a publier, et le recu le dit.
  """
  @spec publish(map()) :: {:ok, map()} | {:error, term()}
  def publish(state) do
    # mcp.tools_gated requires the gate in this public entry point, before payload validation.
    with {:ok, %{repo: repo}} <- Gate.require_architect(state) do
      repo |> publish_face() |> seen_by_pod(repo)
    end
  end

  @doc """
  Brings the workshop face level with the forge before a local writer commits and pushes there.

  ⚠ THE FORGE ALSO MOVES WITHOUT A MERGE: the deck's deposit door commits into the ready room
  through the forge's API. Without this step the architect's next publication is rejected until
  the face catches up (seen on a bench, 2026-09-23: `stale info`). A failure here is logged and
  blocks nothing; the push that follows may then be refused — `publish/2` says so in its receipt,
  and a scratchpad note, already on the forge, says the face has not received it.
  """
  @spec align(String.t(), String.t()) :: :ok | :up_to_date | {:error, term()}
  def align(repo, dir),
    do: logged_align(repo, WorktreeSync.align_before_push(repo, dir, Layout.workshop_branch()))

  defp logged_align(repo, {:error, reason} = err) do
    Logger.warning(
      "Delegation: workshop face of #{repo} could not follow the forge before writing " <>
        "(#{inspect(reason)}) — the push that follows may be refused"
    )

    err
  end

  defp logged_align(_repo, ok), do: ok

  defp publish_face(repo) do
    dir = lot_workspace(repo)

    if File.dir?(dir),
      do: WorktreeSync.with_writer_face(dir, fn -> publish_held(dir, repo) end),
      else: {:error, {:no_workshop_face, dir}}
  end

  # The face is mounted read-write in the architect's pod: its .git is admitted first, and the
  # engine's Git runs there only in the face's sandbox. It is checked idle again after the
  # alignment: what leaves is the architect's HEAD, never a merge the alignment left half done.
  defp publish_held(dir, repo) do
    branch = Layout.workshop_branch()

    with :ok <- Fleet.Credentials.UntrustedRepo.check(dir),
         :ok <- WorktreeSync.idle(dir, branch),
         aligned = logged_align(repo, WorktreeSync.align_held(repo, dir, branch)),
         :ok <- WorktreeSync.idle(dir, branch) do
      # Read before HEAD: a commit made between the two is named or published, never lost from
      # sight. The reading only informs: its failure never holds the commits back.
      loose = not_committed(dir, repo)
      dir |> publish_head(repo, aligned) |> naming(loose)
    end
  end

  # Ce que la forge a deja se lit dans la quarantaine, jamais dans les refs de la face (« rien a
  # publier » y est decide).
  defp publish_head(dir, repo, aligned) do
    case head_sha(dir) do
      {:ok, sha} -> publie(dir, repo, sha, aligned)
      # A face without any commit (`rev-parse --verify -q` exits 1): nothing to publish. Any other
      # failure is said, never read as an empty face.
      {:error, {:git_failed, _, 1, _}} -> {:ok, rien_a_publier()}
      {:error, _} = err -> err
    end
  end

  defp rien_a_publier do
    %{
      "ok" => true,
      "published" => false,
      "why" =>
        "rien à publier : la forge a déjà tous les commits de ta face atelier. Commite tes " <>
          "documents dans l'atelier du projet, puis rappelle-moi."
    }
  end

  # What the architect has not committed did not leave: the receipt names it, whatever the outcome,
  # so a publication never reads as "everything is on the forge" when it is not. A bounded list: an
  # unignored dependency tree would otherwise put tens of thousands of paths in the receipt.
  @named_max 50

  defp naming({:ok, receipt}, {:ok, []}), do: {:ok, receipt}

  defp naming({:ok, receipt}, {:ok, loose}) do
    {named, rest} = Enum.split(loose, @named_max)

    # Beta, 2026-10-04 : l'architecte de basilisk, refusé le 23/09 pour `bad_identity` (le fautif
    # était le commit d'import de la fleet — DeliverableGate.identity_verdict/2), s'était donné la
    # règle « ne jamais commiter », et a défait son édition au lieu de la commiter. Le reçu dit ce
    # qui est vrai, là où il le lit.
    why =
      "ces chemins ne sont pas commités : ils ne sont pas partis et restent dans ta face. " <>
        "Commite ce qui doit partir (git add, git commit), puis rappelle-moi. C'est à toi de " <>
        "commiter : la fleet pose ton identité de commit (celle de ton humain, dans " <>
        "GIT_AUTHOR_* et GIT_COMMITTER_*), et c'est celle que la garde attend. Un refus " <>
        "d'identité nomme le commit fautif : c'est lui, pas le fait de commiter, qui est en cause."

    receipt = Map.merge(receipt, %{"not_committed" => named, "not_committed_why" => why})

    if rest == [],
      do: {:ok, receipt},
      else: {:ok, Map.put(receipt, "not_committed_more", length(rest))}
  end

  defp naming({:ok, receipt}, :unknown) do
    {:ok,
     Map.put(
       receipt,
       "not_committed_unknown",
       "l'état de ta face n'a pas pu être lu : ce qui n'est pas commité n'est pas nommé ici, " <>
         "et seuls tes commits sont partis."
     )}
  end

  defp naming(error, _loose), do: error

  # LE MEME RAIL QU'UN LIVRABLE, ET C'EST LE POINT : `Deliverable.publish/1` verifie (ascendance,
  # identite, secrets connus, fichiers de credentials, chemins de gouvernance) PUIS pousse. Ecrire
  # ici une seconde garde, c'est ecrire une garde qui divergera.
  #
  # Les identites admises : celle de l'humain de l'architecte (ses commits) et celle du systeme (ses
  # fusions d'alignement, ses notes deja sur la forge) — `ForgeIdentity.workshop_emails/0`. The
  # face's HEAD is read by the sandboxed upload-pack into an engine quarantine; every commit the
  # forge does not have is judged there against the forge's own refs, never the face's
  # (`base_sha: :root`), and pushed from the quarantine to the configured forge URL.
  defp publie(dir, repo, sha, aligned) do
    case Fleet.Project.Onboard.repo_url(repo) do
      {:ok, url} -> publie(dir, repo, sha, aligned, url)
      {:error, reason} -> refused(repo, {:forge_url, reason}, aligned)
    end
  end

  defp publie(dir, repo, sha, aligned, url) do
    case Deliverable.publish(%{
           mode: :git_native,
           workspace: dir,
           base_sha: :root,
           allowed_emails: ForgeIdentity.workshop_emails(),
           remote: url,
           local_ref: "HEAD",
           expected_head: sha,
           target_branch: Layout.workshop_branch(),
           push?: true
         }) do
      {:ok, %{pushed?: true}} ->
        {:ok, Map.merge(receipt(sha), %{"pushed" => true})}

      {:error, raison} ->
        if push_missed?(raison),
          do: {:ok, Map.merge(receipt(sha), push_manque(repo, raison, aligned))},
          else: refused(repo, raison, aligned)
    end
  end

  # The forge did not take the push (down, moved on since the alignment and never forced), or the
  # engine could not read the forge or the face: nothing was judged against the pod, the commit
  # stays in the face and leaves with the next publication.
  defp push_missed?({:git_push_failed, _, _}), do: true
  defp push_missed?({:git_push_exit, _}), do: true
  defp push_missed?({:git_push_non_fast_forward, _, _}), do: true
  defp push_missed?({:delivery_unavailable, _}), do: true
  defp push_missed?(_refusal), do: false

  # The forge already has the face's HEAD: nothing to publish, said as such.
  defp refused(_repo, :no_deliverable_commit, _aligned), do: {:ok, rien_a_publier()}

  # The commits are the architect's: nothing is undone, the refusal says what to fix
  # (`Deliverable.remedy/2`), in the words the pod reads.
  defp refused(repo, raison, aligned) do
    Logger.warning(
      "Delegation: publication d'atelier REFUSEE par la garde (#{repo}, #{inspect(raison)}) — " <>
        "les commits restent dans la face, rien n'est defait"
    )

    what_to_do =
      Deliverable.remedy(raison, remedy_base(aligned)) ||
        "ce refus n'est pas de ton ressort : dis-le à ton humain. Rien n'est défait."

    {:error, {:atelier_refuse, pod_visible(raison), what_to_do}}
  end

  # What the forge has of the face is its remote-tracking branch as the alignment just read it from
  # the forge; an alignment that failed may have left it behind, and the gestures then name the
  # base in words rather than a stale ref.
  defp remedy_base({:error, _}), do: []
  defp remedy_base(_aligned), do: [base: "origin/" <> Layout.workshop_branch()]

  # The pod reads the refusal: the gate's (identity, secret, harness file) is its to fix and stays
  # whole; an engine failure carries paths of the host and git's output, which stay in the log.
  defp pod_visible({kind, _detail})
       when kind in [:git_error, :git_timeout, :forge_url, :face_git_unavailable, :face_refused],
       do: {kind, :see_engine_log}

  defp pod_visible({:pod_fetch, detail}) when is_tuple(detail),
    do: {:pod_fetch, elem(detail, 0)}

  defp pod_visible({:git_failed, args, code, _output}),
    do: {:git_failed, args, code, :see_engine_log}

  defp pod_visible({kind, args, _detail}) when kind in [:git_timeout, :git_exit],
    do: {kind, args, :see_engine_log}

  defp pod_visible(raison), do: raison

  # What goes back to the pod outside the gate's refusals: the engine's failures named, their
  # detail (host paths, Git's output) kept in the log.
  defp seen_by_pod({:error, {:atelier_refuse, _, _}} = refusal, _repo), do: refusal

  defp seen_by_pod({:error, raison}, repo) do
    case pod_visible(raison) do
      ^raison ->
        {:error, raison}

      masque ->
        Logger.warning(
          "Delegation: publication d'atelier ECHOUEE (#{repo}, #{inspect(raison)}) — rien n'est " <>
            "parti sur la forge ; les commits restent dans la face"
        )

        {:error, masque}
    end
  end

  defp seen_by_pod(ok, _repo), do: ok

  # The face could not follow the forge before this publication because of what it holds (a
  # conflict, local work in the way): until that is settled, every push is refused, and "the next
  # one wins" would be false. Any other cause (the forge did not answer) may pass next time.
  @stuck [:merge_conflict, :unmerged_after_merge, :local_work_in_the_way, :face_busy]

  # The engine cannot read the forge or the face for a cause that will not pass on its own
  # (credentials refused, repository gone, tool missing): "the next one wins" would be false.
  defp push_manque(repo, {:delivery_unavailable, cause} = raison, _aligned) do
    if Deliverable.transient_unavailability?(cause),
      do: push_manque(repo, raison, :aligned_or_transient),
      else: machine_bloquee(repo, raison)
  end

  defp push_manque(repo, raison, {:error, suivi}) do
    if Enum.member?(@stuck, suivi_court(suivi)),
      do: push_bloque(repo, raison, suivi),
      else: push_manque(repo, raison, :aligned_or_transient)
  end

  defp push_manque(repo, raison, _aligned) do
    Logger.warning(
      "Delegation: atelier COMMITE mais non publie (#{repo}) — #{inspect(raison)} ; " <>
        "le commit reste dans la face locale et part a la publication suivante"
    )

    %{
      "pushed" => false,
      "why" =>
        "commité localement, mais la forge n'a pas pris la publication — dis-le à ton humain " <>
          "et rappelle-moi plus tard : rien n'est perdu, la prochaine publication l'emporte."
    }
  end

  defp machine_bloquee(repo, raison) do
    Logger.error(
      "Delegation: atelier COMMITE mais non publie (#{repo}) — #{inspect(raison)} ; le moteur ne " <>
        "peut pas livrer et ca ne passera pas seul : la machine est a reparer"
    )

    %{
      "pushed" => false,
      "why" =>
        "commité localement, mais le moteur ne peut pas livrer (cause côté machine, qui ne " <>
          "passera pas seule) : dis-le à ton humain. Rien n'est perdu ; publie à nouveau une " <>
          "fois la machine réparée."
    }
  end

  defp push_bloque(repo, raison, suivi) do
    Logger.warning(
      "Delegation: atelier COMMITE mais non publie (#{repo}) — #{inspect(raison)} ; la face " <>
        "n'a pas pu suivre la forge (#{inspect(suivi)})"
    )

    %{
      "pushed" => false,
      "why" =>
        "commité localement, mais la face atelier n'a pas pu suivre la forge " <>
          "(`#{suivi_court(suivi)}`) : tant que ce n'est pas réglé, aucune publication ne passera. " <>
          "Dis-le à ton humain ; rien n'est perdu."
    }
  end

  defp suivi_court(suivi) when is_tuple(suivi), do: elem(suivi, 0)
  defp suivi_court(suivi), do: suivi

  defp receipt(sha), do: %{"ok" => true, "published" => true, "commit" => sha}

  # What the architect has not committed, as Git sees it: staged, modified, untracked (one path
  # per file, never a collapsed directory), each entry `XY <path>`. `-z` : sans lui, Git CITE les
  # noms non-ASCII ou a espaces (`"caf\303\251.md"`), et le recu nommerait un fichier qui n'existe
  # pas sous ce nom-la ; lus sans rogner (un nom peut commencer par une espace). Ignored files are
  # not named: the architect chose to keep them out. Submodules are not entered (their config is
  # not the one `UntrustedRepo` admitted), and the index is not refreshed: no lock taken against
  # the pod's own Git.
  defp not_committed(dir, repo) do
    status =
      ["--no-optional-locks", "status", "--porcelain", "-z", "--untracked-files=all"] ++
        ["--no-renames", "--ignore-submodules=all"]

    case FaceGit.paths(dir, status) do
      {:ok, entries} ->
        {:ok, for(<<_xy::binary-size(3), path::binary>> <- entries, do: path)}

      {:error, reason} ->
        Logger.warning(
          "Delegation: workshop face of #{repo}: uncommitted paths unreadable " <>
            "(#{inspect(reason)}) — the publication goes on, the receipt says so"
        )

        :unknown
    end
  end

  # The face's word: taken only when it is a commit name, never as an option or a range.
  defp head_sha(dir) do
    case FaceGit.read(dir, ["rev-parse", "--verify", "-q", "HEAD"]) do
      {:ok, sha} ->
        if sha =~ ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/,
          do: {:ok, sha},
          else: {:error, {:not_a_commit, "HEAD"}}

      other ->
        other
    end
  end
end
