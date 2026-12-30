defmodule Fleet.Project.Onboard.SystemProject do
  @moduledoc """
  Adopts LCARS itself as a project of the fleet it installs (⚖ user 2026-09-16).

  The tree a machine was installed from is its own source; carrying it as a project puts it where
  every other project lives — a forge repository, three faces, the same labels and the same
  protection — so the fleet can work on it with the tools it gives everyone else.

  ## What this door adds to `Adopt.adopt_project/2`

  Nothing about publishing: it delegates. What it owns is the DECISION of which project that is
  (`Fleet.Layout.system_project/0`, in the bundled catalogue's org) and the fact that a machine
  that already carries it is a machine with nothing to do — not a machine in error. An installer
  replays; a boot replays; neither may fail because the work was done last time.

  ## The labels, which the publishing path does not lay

  The repository is created by the forge structure gesture (`forge-gestures.sh apply`, with the
  master token), so `adopt_project/2` finds it there and its `finish_adopt` — the only place an
  adopted project gets its protocol labels — never runs for it. The labels are therefore converged
  here, from the same code (`Fleet.Forge.Client.ensure_protocol_labels/2`): by the gesture through
  `eval_labels/1` at every pass, and by `adopt/1` when the forge already carries the repository.
  Neither path pushes: on a replay, `main` is the project's own work. `state/1` measures them, so
  the installer's `check` says when one is missing.

  ## What it refuses, and why it says so rather than guessing

  A code face that is not a git repository, or has no `main`, is not something to publish under
  the system's name: `adopt_project/2` refuses it, and the refusal names the directory. A forge
  that cannot be read is not a forge that carries nothing.

  **Last revised**: 2026-09-17
  """

  alias Fleet.Catalogue
  alias Fleet.Forge.Client, as: ForgeClient
  alias Fleet.Layout
  alias Fleet.Project.GitOps
  alias Fleet.Project.Onboard

  require Logger

  @typedoc "What a pass did: the project was published, it was already there, or nothing was found."
  @type outcome :: {:ok, :adopted | :already | :seeded} | {:error, term()}

  @doc """
  Adopts the system project if the machine carries its source and the forge does not have it yet.

  Returns `{:ok, :adopted}` when this pass published it, `{:ok, :already}` when the forge already
  carries it (idempotent replay), and an error otherwise. The org is the bundled catalogue's:
  LCARS is a project of the catalogue that installs it, not of the system org — the system org
  carries no project.
  """
  @spec adopt(keyword()) :: outcome()
  def adopt(opts \\ []) do
    name = Keyword.get(opts, :name, Layout.system_project())
    org = Keyword.get(opts, :org, Catalogue.bundled_name())
    onboard = Keyword.get(opts, :onboard, Onboard)

    case seed_code_face(name, opts) do
      :ok ->
        publish(name, org, onboard, opts)

      {:error, reason} = err ->
        Logger.warning(
          "SystemProject: #{org}/#{name} NOT adopted (#{inspect(reason)}) — the code face could " <>
            "not be seeded, and nothing was published."
        )

        err
    end
  end

  # ⚠ LA FACE DE CODE EST UN FAIT DU LAYOUT, PAS DE L'INSTALLEUR. `/home/projects/<projet>` est fixé
  # par `Fleet.Layout`, et le rail conteneur y clone la source à l'init. Le rail POSTE, lui, n'y
  # mettait rien : la machine était installée depuis l'arbre de l'opérateur, et l'adoption refusait
  # en `no_local_main` — mesuré le 2026-09-17 sur le banc 2003, où le module 67 restait en dérive à
  # chaque passe. L'installeur sait D'OÙ vient sa source et le passe en `:from` ; où elle va reste
  # une décision d'ici.
  #
  # UN ARBRE DÉJÀ LÀ N'EST JAMAIS TOUCHÉ : semer par-dessus le travail de quelqu'un est la seule
  # faute irréparable de cette porte.
  @spec seed_code_face(String.t(), keyword()) :: :ok | {:error, term()}
  defp seed_code_face(name, opts) do
    from = Keyword.get(opts, :from)
    code = Onboard.Faces.face_dirs(name, opts).code

    org = Keyword.get(opts, :org, Catalogue.bundled_name())

    cond do
      is_nil(from) -> :ok
      depot_avec_travail?(code) -> :ok
      depot_sans_commit?(code) -> finir_commit(code, from, org, name)
      File.dir?(Path.join(from, ".git")) -> clone_code_face(from, code, org, name)
      arbre_non_vide?(from) -> commit_code_face(from, code, org, name)
      true -> {:error, {:not_adoptable, {:no_source_tree, from}}}
    end
  end

  # Un repertoire VIDE n'est pas une source : sans ce garde, le commit du kit echouerait plus bas,
  # et le refus parlerait de git au lieu de parler de l'arbre qu'on lui a donne.
  defp arbre_non_vide?(from) do
    match?({:ok, [_ | _]}, File.ls(from))
  end

  # ⚠ « UN ARBRE DEJA LA N'EST JAMAIS TOUCHE » VAUT POUR DU TRAVAIL, PAS POUR UN DEMI-GESTE. Un
  # depot qui ne porte AUCUN commit n'est le travail de personne : c'est une passe qui s'est
  # arretee entre `git init` et `git commit`. Mesure du 2026-09-18 sur LCARS-beta, ou le commit
  # avait echoue faute d'identite : la face gardait un `.git` vide, et cette porte la voyait
  # « deja la » — a chaque passe, pour toujours, avec un refus qui parlait de `main` manquant.
  defp depot_avec_travail?(code) do
    File.dir?(Path.join(code, ".git")) and
      match?({:ok, _}, GitOps.read(["-C", code, "rev-parse", "--verify", "--quiet", "HEAD"]))
  end

  defp depot_sans_commit?(code), do: File.dir?(Path.join(code, ".git"))

  defp finir_commit(code, from, org, name) do
    with :ok <- GitOps.run(["-C", code, "add", "-A"], auth: false),
         :ok <-
           GitOps.run(["-C", code, "commit", "-q", "-m", kit_message(from || code)],
             auth: false,
             author: Onboard.Faces.onboard_author(),
             committer: :author
           ),
         :ok <- ensure_main(code),
         :ok <- point_origin(code, org, name) do
      Logger.info("SystemProject: half-built code face at #{code} completed (first commit).")
      :ok
    else
      {:error, reason} -> {:error, {:not_adoptable, {:seed_failed, code, reason}}}
    end
  end

  # ⚠ UN KIT N'A PAS D'HISTOIRE, ET CE N'EST PAS UNE PANNE (⚖ user 2026-09-16, lot 7). Une machine
  # posee par kit (un tar, sans `.git`) porte quand meme sa propre source : un SEUL commit, « l'arbre
  # qui a installe cette machine », a la revision que le kit estampille. Mesure du 2026-09-17 sur
  # LCARS-beta, installee par kit : sans ce chemin, le module 67 derivait a chaque passe sur un
  # `no_source_tree` qui accusait un arbre parfaitement present.
  defp commit_code_face(from, code, org, name) do
    with :ok <- copy_tree(from, code),
         :ok <- GitOps.run(["-C", code, "init", "-q", "-b", "main"], auth: false),
         :ok <- GitOps.run(["-C", code, "add", "-A"], auth: false),
         # ⚠ L'IDENTITE DU COMMIT EST CELLE DE L'ONBOARDING, comme pour les trois faces. Sans elle,
         # git prend celle du compte qui joue — et un siege qui n'a pas configure la sienne fait
         # mourir le commit en « Author identity unknown » (mesure du 2026-09-18 sur LCARS-beta).
         :ok <-
           GitOps.run(["-C", code, "commit", "-q", "-m", kit_message(from)],
             auth: false,
             author: Onboard.Faces.onboard_author(),
             committer: :author
           ),
         :ok <- point_origin(code, org, name) do
      Logger.info(
        "SystemProject: code face built at #{code} from the kit tree #{from} (one commit)."
      )

      :ok
    else
      {:error, reason} -> {:error, {:not_adoptable, {:seed_failed, code, reason}}}
    end
  end

  defp copy_tree(from, code) do
    File.mkdir_p!(Path.dirname(code))

    case File.cp_r(from, code) do
      {:ok, _} -> :ok
      {:error, reason, path} -> {:error, {:copy_failed, path, reason}}
    end
  end

  # La revision que le kit estampille, quand il en porte une : elle fait la difference entre « la
  # source de cette machine » et « un arbre ».
  defp kit_message(from) do
    rev =
      case File.read(Path.join(from, ".source-revision")) do
        {:ok, raw} -> String.trim(raw)
        _ -> ""
      end

    "chore(system): the tree this machine was installed from" <>
      if(rev == "", do: "", else: " (#{rev})")
  end

  defp clone_code_face(from, code, org, name) do
    # `--no-hardlinks` : la face doit survivre a la suppression de l'arbre de l'operateur. Et
    # l'`origin` local qu'un clone laisse derriere ne reste pas : le remote de cette face est le
    # depot de la forge, celui que le geste d'installation a pose.
    #
    # `--single-branch` : sans lui, la face herite de TOUTES les branches de l'arbre de l'operateur
    # — ses passes, ses worktrees d'agents. Mesure du 2026-09-19 : il tient aussi sur un clone
    # local, refspec compris. La branche de l'operateur reste (`ensure_main` nomme, il ne deplace
    # rien), mais elle reste SEULE.
    with :ok <-
           GitOps.run(["clone", "--no-hardlinks", "--single-branch", from, code], auth: false),
         :ok <- ensure_main(code),
         :ok <- point_origin(code, org, name) do
      Logger.info("SystemProject: code face seeded at #{code} from #{from}.")
      :ok
    else
      {:error, reason} -> {:error, {:not_adoptable, {:seed_failed, code, reason}}}
    end
  end

  # L'origin de la face : le depot de la forge quand on sait l'adresser, sinon AUCUN. Un origin qui
  # pointe vers l'arbre d'un operateur survivrait a sa suppression et ferait croire a un amont.
  # ⚠ `set-url` EXIGE UN REMOTE QUI EXISTE, `add` EXIGE QU'IL N'EXISTE PAS, et RETIRER CE QUI
  # N'EXISTE PAS est une erreur pour git. Les trois verbes se trompent de cible sur le mauvais etat
  # de depart, et le refus parle alors de `remote` au lieu de parler de la face. Mesure du
  # 2026-09-18 sur LCARS-beta : un arbre fraichement initialise (le cas du kit) n'a aucun origin, et
  # `set-url` y mourait en « No such remote 'origin' ». On LIT d'abord, on ecrit ensuite.
  defp point_origin(code, org, name) do
    present? =
      match?({:ok, _}, GitOps.read(["-C", code, "remote", "get-url", "origin"], auth: false))

    case Application.get_env(:lcars_fleet, :credentials_forge_auth) do
      %{url_prefix: base} when is_binary(base) and base != "" ->
        # ⚠ L'URL CHANGE DE MONDE, LE REFSPEC DOIT SUIVRE. Il vient du clone de l'arbre de
        # l'operateur et designe les branches de CET arbre ; pointe sur le depot de la forge, il y
        # rapatriera les faces `ops` et `workshop` au premier fetch nu. Mesure du 2026-09-19 sur le
        # banc VIERGE 2005 : la face de code du projet du systeme portait
        # `+refs/heads/*:refs/remotes/origin/*`, parce que sur CE chemin l'adoption ne se joue pas —
        # le depot existe deja, pose par la structure de la forge — et que c'est elle qui
        # resserrait. Ici le resserrage ne depend de personne.
        #
        # `Faces.set_origin/4` porte deja le « on LIT d'abord, on ecrit ensuite » : l'ecrire une
        # seconde fois ici en ferait deux verites d'un meme geste.
        Onboard.Faces.set_origin(
          code,
          "#{String.trim_trailing(base, "/")}/#{org}/#{name}.git",
          Layout.code_branch()
        )

      _ when present? ->
        GitOps.run(["-C", code, "remote", "remove", "origin"], auth: false)

      _ ->
        :ok
    end
  end

  # `main` de la face est la revision dont CETTE machine a ete installee : l'arbre de l'operateur
  # est sur sa branche a lui, et un clone en herite. On nomme, on ne deplace rien.
  defp ensure_main(code) do
    case GitOps.read(["-C", code, "rev-parse", "--verify", "--quiet", "refs/heads/main"]) do
      {:ok, _sha} -> :ok
      {:error, _} -> GitOps.run(["-C", code, "switch", "-c", "main"], auth: false)
    end
  end

  defp publish(name, org, onboard, opts) do
    case onboard.adopt_project(name, Keyword.merge(opts, org: org)) do
      {:ok, _result} ->
        Logger.info(
          "SystemProject: #{org}/#{name} adopted — the source this machine was installed from is " <>
            "now a project of its own fleet, with its three faces."
        )

        {:ok, :adopted}

      # The forge already carries it: a replayed installation, or a second boot. Nothing to
      # publish, and nothing wrong — this door exists to be replayed. What the publishing path
      # never laid on it are the protocol labels (see the moduledoc): they converge here, and
      # nothing is pushed.
      {:error, {:repo_already_exists, _full}} ->
        case labels(Keyword.merge(opts, name: name, org: org)) do
          :ok ->
            Logger.info(
              "SystemProject: #{org}/#{name} already on the forge — nothing to adopt; its " <>
                "protocol labels are in place."
            )

            {:ok, :already}

          {:error, reason} = err ->
            Logger.warning(
              "SystemProject: #{org}/#{name} is on the forge WITHOUT its protocol labels " <>
                "(#{inspect(reason)}) — the forge structure gesture lays them with the master token."
            )

            err
        end

      # ⚠ LE DEPOT A SON POSEUR, ET CE N'EST PAS CETTE PORTE. `forge-gestures.sh apply` le cree et y
      # pousse la source pendant l'installation, avec le jeton master ; ici, le jeton viendrait du
      # rail d'autorite, qui ne sert QUE les humains de la flotte — sur un poste neuf il n'y en a
      # pas encore (`not_a_worker`, mesure du 2026-09-17, banc 2003). Une forge qu'on ne peut ni
      # joindre ni prouver n'est donc PAS une panne de cette porte : la face est en place, et le
      # depot est l'affaire du geste. Tout autre refus remonte.
      {:error, {cause, _}} when cause in [:forge_preflight_failed, :forge_unverifiable] ->
        Logger.info(
          "SystemProject: #{org}/#{name} — code face in place; the repository is posed by the " <>
            "install gesture (forge-gestures apply), which holds the master token."
        )

        {:ok, :seeded}

      {:error, reason} = err ->
        Logger.warning(
          "SystemProject: #{org}/#{name} NOT adopted (#{inspect(reason)}) — the machine keeps its " <>
            "source either way; what is missing is the project on the forge."
        )

        err
    end
  end

  @doc """
  Converges the protocol labels of the system project's repository — the ones every adopted
  project gets from `finish_adopt` — and verifies them by readback. Writes labels only: no git,
  no push. A label at another color than the code's is repainted (`ensure_protocol_labels/2`).

  `:ensure_labels` and `:forge_opts` are the seams `Fleet.Project.Onboard.Repo` already takes.
  """
  @spec labels(keyword()) :: :ok | {:error, {:protocol_labels, term()}}
  def labels(opts \\ []) do
    name = Keyword.get(opts, :name, Layout.system_project())
    org = Keyword.get(opts, :org, Catalogue.bundled_name())
    repo = Keyword.get(opts, :onboard_repo, Fleet.Project.Onboard.Repo)

    repo.seed_protocol_labels("#{org}/#{name}", opts)
  end

  # Release eval: no fleet booted, so no HTTP pool — without it the first forge read dies on
  # `unknown registry: Fleet.Forge.Finch` (measured on LCARS-beta, 2026-10-18, `adopt-system --check`).
  defp start_transport do
    {:ok, _sup} = Supervisor.start_link([Fleet.Forge.finch_spec()], strategy: :one_for_one)
    :ok
  end

  # L'arbre dont la machine a ete installee : seul l'installeur (ou l'init du conteneur) le sait, et
  # il le passe par l'environnement parce que ces portes sont des `eval` sans argument.
  defp source_opts do
    case System.get_env("LCARS_SYSTEM_SOURCE") do
      dir when is_binary(dir) and dir != "" -> [from: dir]
      _ -> []
    end
  end

  @doc """
  Measures without writing: does the forge already carry the system project, and does this machine
  carry its source?

  This is what a `check` verb needs — a module that recomposed the address in shell would hold a
  second writing of it. `:present` the forge has it with every protocol label,
  `{:labels_missing, names}` it has it without those, `:absent` it does not (and the source is
  here to publish), `:no_source` there is nothing to publish, and an error when the forge cannot
  be read: an unreadable forge carries no answer.
  """
  @spec state(keyword()) ::
          {:ok, :present | :absent | :no_source | :seeded | {:labels_missing, [String.t()]}}
          | {:error, term()}
  def state(opts \\ []) do
    name = Keyword.get(opts, :name, Layout.system_project())
    org = Keyword.get(opts, :org, Catalogue.bundled_name())
    repo = Keyword.get(opts, :onboard_repo, Fleet.Project.Onboard.Repo)
    dirs = Fleet.Project.Onboard.Faces.face_dirs(name, opts)

    case repo.require_forge_absent("#{org}/#{name}", opts) do
      {:error, {:repo_already_exists, _}} ->
        labels_state("#{org}/#{name}", opts)

      :ok ->
        # une face absente que l'apply SEMERA n'est pas une machine sans source : ce qui manque est
        # le depot sur la forge, et `check` doit le dire comme tel — sinon le module 67 reste en
        # « rien a publier » sur une machine qui a tout ce qu'il faut.
        if publiable?(dirs, opts), do: {:ok, :absent}, else: {:ok, :no_source}

      # meme regle que pour l'adoption : une forge illisible ne dit rien de la FACE, qui est ce que
      # cette porte tient. Le depot, lui, est mesure par le geste de structure.
      {:error, {cause, _}} when cause in [:forge_preflight_failed, :forge_unverifiable] ->
        if git_tree?(dirs.code), do: {:ok, :seeded}, else: {:ok, :no_source}

      {:error, _} = err ->
        err
    end
  end

  # « Conforme » = tous les labels de protocole presents ; leur couleur n'est pas mesuree ici, elle
  # est realignee par la convergence. Une liste illisible ne dit pas qu'ils sont la.
  defp labels_state(full_name, opts) do
    missing = Keyword.get(opts, :missing_labels, &ForgeClient.missing_protocol_labels/2)

    case missing.(full_name, Keyword.get(opts, :forge_opts, [])) do
      {:ok, []} -> {:ok, :present}
      {:ok, names} -> {:ok, {:labels_missing, names}}
      {:error, reason} -> {:error, {:labels_unverifiable, reason}}
    end
  end

  # Y a-t-il de quoi publier : la face est deja un arbre git, ou l'appelant en nomme un a semer.
  defp publiable?(dirs, opts) do
    from = Keyword.get(opts, :from)
    git_tree?(dirs.code) or (is_binary(from) and git_tree?(from))
  end

  defp git_tree?(dir), do: File.dir?(Path.join(dir, ".git"))

  @doc """
  Release door that MEASURES: prints one line and exits 0, whatever the state — a measure is not
  a verdict. `check` of the installer module reads this.
  """
  @spec eval_state() :: no_return()
  def eval_state do
    start_transport()
    Fleet.ReleaseDoor.claim_stdout!()
    name = Layout.system_project()
    org = Catalogue.bundled_name()

    case state(source_opts()) do
      {:ok, :present} -> IO.puts("ALREADY #{org}/#{name}")
      {:ok, {:labels_missing, m}} -> IO.puts("UNLABELED #{org}/#{name} #{Enum.join(m, ",")}")
      {:ok, :seeded} -> IO.puts("SEEDED #{org}/#{name}")
      {:ok, :absent} -> IO.puts("ABSENT #{org}/#{name}")
      {:ok, :no_source} -> IO.puts("NOSOURCE #{org}/#{name}")
      {:error, reason} -> IO.puts("UNREADABLE #{org}/#{name} #{inspect(reason)}")
    end

    System.halt(0)
  end

  @doc """
  Release door for the installer and the container boot: prints one line and exits.

  Exit 0 adopted or already there, 1 refused. The line is what a module relays as its verdict, so
  it names the object and what happened to it, never a bare status.
  """
  @spec eval_adopt() :: no_return()
  def eval_adopt do
    start_transport()
    Fleet.ReleaseDoor.claim_stdout!()
    name = Layout.system_project()
    org = Catalogue.bundled_name()

    case adopt(source_opts()) do
      {:ok, :adopted} ->
        IO.puts("ADOPTED #{org}/#{name}")
        System.halt(0)

      {:ok, :already} ->
        IO.puts("ALREADY #{org}/#{name}")
        System.halt(0)

      {:ok, :seeded} ->
        IO.puts("SEEDED #{org}/#{name}")
        System.halt(0)

      {:error, {:protocol_labels, reason}} ->
        IO.puts(:stderr, "UNLABELED #{org}/#{name} #{inspect(reason)}")
        System.halt(1)

      {:error, reason} ->
        IO.puts(:stderr, "REFUSED #{org}/#{name} #{inspect(reason)}")
        System.halt(1)
    end
  end

  @doc """
  Release door for the forge structure gesture, which holds the master token (passed as
  `FORGE_TOKEN`) and names the org it posed the repository in: converges the system project's
  protocol labels, prints one line and exits — 0 `LABELED <org>/<name>`, 1 `UNLABELED` on stderr.
  """
  @spec eval_labels(String.t()) :: no_return()
  def eval_labels(org) when is_binary(org) do
    start_transport()
    Fleet.ReleaseDoor.claim_stdout!()
    name = Layout.system_project()

    case labels(name: name, org: org) do
      :ok ->
        IO.puts("LABELED #{org}/#{name}")
        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "UNLABELED #{org}/#{name} #{inspect(reason)}")
        System.halt(1)
    end
  end
end
