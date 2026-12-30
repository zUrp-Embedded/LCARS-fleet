defmodule LcarsCatalogues.Overlay do
  @moduledoc """
  Derives a whole catalogue from a base catalogue and an overlay, without the runtime knowing.

  The overlay directory carries `overlay.yaml` (`removed`: paths taken out of the base, a file
  or a whole tree; `replaced`: `path => sha256` of each base file it replaces) and `files/`,
  mirrored at the catalogue's relative paths: a file absent from the base is an ADDITION, a
  present one REPLACES it whole. The output is an ordinary catalogue, read alone: the rule « a
  catalogue never inherits from a neighbour » holds at runtime, the derivation happens when one
  writes.

  Nothing is written unless the whole generation succeeds:
    - an incoherent overlay is refused (a replaced base file without its pin, a pin without its
      file or naming a file the base does not have, a removal that removes nothing, an overlay
      file under a removed path, a symlink anywhere);
    - a pin that no longer matches the base file is refused, naming the file, the pinned and the
      current fingerprint: the replacement has to be re-read before it is re-pinned;
    - harness material in the output (`Fleet.HarnessMaterial`: `CLAUDE.md`, `CLAUDE.local.md`,
      `.claude`, any depth) is refused, each path named: a delivery cannot carry it, and the only
      way out is a removal in the overlay.

  The role drafts are then recomposed from the output's own blocks, as
  `mix lcars.sp.gen --catalogue` does (only when the output carries an `sp-map.yaml`: without one
  there is nothing to compose). The output replaces `out` only at the end.

  `generate.exs`, next to this file, is the command; the no-drift witness requires this file.
  """

  @manifest "overlay.yaml"
  @files "files"
  @sp_map "sp_builder/sp_blocks/sp-map.yaml"

  @type opts :: [
          base: Path.t(),
          overlay: Path.t(),
          out: Path.t(),
          compose_drafts: (Path.t() -> any())
        ]

  @doc """
  Generates `opts[:out]` from `opts[:base]` and `opts[:overlay]`. Returns `:ok`, or
  `{:error, message}` with every refusal named — and then `out` is untouched.
  `opts[:compose_drafts]` recomposes the drafts of a staged root (default: `mix lcars.sp.gen`).
  """
  @spec generate(opts()) :: :ok | {:error, String.t()}
  def generate(opts) do
    base = opts |> Keyword.fetch!(:base) |> Path.expand()
    overlay = opts |> Keyword.fetch!(:overlay) |> Path.expand()
    out = opts |> Keyword.fetch!(:out) |> Path.expand()
    compose = Keyword.get(opts, :compose_drafts, &compose_drafts/1)
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)

    with {:ok, manifest} <- read_manifest(overlay),
         {:ok, base_files} <- list_files(base, "la base"),
         {:ok, overlay_files} <- list_files(Path.join(overlay, @files), "l'overlay"),
         :ok <- check(manifest, base_files, overlay_files, base) do
      kept = Enum.reject(base_files, &removed?(&1, manifest.removed))
      stage(out, fn stage -> build(stage, base, kept, overlay, overlay_files, compose) end)
    end
  end

  # ─── the overlay ──────────────────────────────────────────────────────────────────────────────

  defp read_manifest(overlay) do
    path = Path.join(overlay, @manifest)

    case YamlElixir.read_from_file(path) do
      {:ok, %{} = raw} -> parse_manifest(raw, path)
      {:ok, _} -> {:error, "#{path} : ce n'est pas une table YAML"}
      {:error, reason} -> {:error, "#{path} illisible : #{inspect(reason)}"}
    end
  end

  defp parse_manifest(raw, path) do
    removed = Map.get(raw, "removed") || []
    replaced = Map.get(raw, "replaced") || %{}

    cond do
      not (is_list(removed) and Enum.all?(removed, &relative?/1)) ->
        {:error, "#{path} : `removed` doit être une liste de chemins relatifs"}

      not (is_map(replaced) and Enum.all?(replaced, &pin?/1)) ->
        {:error,
         "#{path} : `replaced` doit associer un chemin relatif à l'empreinte sha256 " <>
           "(64 hex) du fichier de la base qu'il remplace"}

      true ->
        removed = Enum.map(removed, &normalize/1)
        {:ok, %{removed: removed, replaced: Map.new(replaced, &norm_pin/1)}}
    end
  end

  defp relative?(p) when is_binary(p) and p != "" do
    Path.type(p) == :relative and ".." not in Path.split(p)
  end

  defp relative?(_), do: false

  defp pin?({p, sha}), do: relative?(p) and is_binary(sha) and sha =~ ~r/\A[0-9a-f]{64}\z/

  defp normalize(p), do: p |> Path.split() |> Path.join()
  defp norm_pin({p, sha}), do: {normalize(p), sha}

  defp removed?(rel, removed), do: Enum.any?(removed, &under?(rel, &1))
  defp under?(rel, prefix), do: rel == prefix or String.starts_with?(rel, prefix <> "/")

  # Every refusal at once: the one who regenerates fixes them in one pass, not one per run.
  defp check(manifest, base_files, overlay_files, base) do
    base_set = MapSet.new(base_files)
    over_set = MapSet.new(overlay_files)

    problems =
      Enum.flat_map(manifest.removed, fn r ->
        if Enum.any?(base_files, &under?(&1, r)),
          do: [],
          else: ["retrait sans objet : `#{r}` n'est pas dans la base — retire-le de `removed`"]
      end) ++
        Enum.flat_map(overlay_files, fn f ->
          cond do
            removed?(f, manifest.removed) ->
              ["`files/#{f}` est sous un chemin retiré (`removed`) — l'un des deux est de trop"]

            MapSet.member?(base_set, f) and not Map.has_key?(manifest.replaced, f) ->
              [
                "remplacement non épinglé : `files/#{f}` remplace le fichier de la base, " <>
                  "sans épingle sous `replaced` — après relecture, épingle " <>
                  "`#{f}: #{sha256(Path.join(base, f))}`"
              ]

            true ->
              []
          end
        end) ++
        Enum.flat_map(Enum.sort(manifest.replaced), fn {f, pinned} ->
          cond do
            not MapSet.member?(over_set, f) ->
              ["épingle sans fichier : `replaced` nomme `#{f}`, que `files/` ne porte pas"]

            not MapSet.member?(base_set, f) ->
              [
                "`replaced` nomme `#{f}`, que la base n'a pas : c'est un ajout, il ne " <>
                  "s'épingle pas — retire-le de `replaced`"
              ]

            true ->
              pin_drift(f, pinned, sha256(Path.join(base, f)))
          end
        end)

    case problems do
      [] -> :ok
      _ -> {:error, refusal("l'overlay est refusé", problems)}
    end
  end

  defp pin_drift(_f, pinned, pinned), do: []

  defp pin_drift(f, pinned, current) do
    [
      "le fichier remplacé a changé dans la base : `#{f}` — épinglé #{pinned}, actuel " <>
        "#{current}. Relis `files/#{f}`, reportes-y ce qui doit l'être, puis ré-épingle " <>
        "`#{f}: #{current}`"
    ]
  end

  # ─── the output ───────────────────────────────────────────────────────────────────────────────

  # Built next to `out` (one filesystem, one rename), removed on any failure: a refusal leaves
  # `out` exactly as it was.
  defp stage(out, fun) do
    stage = Path.join(Path.dirname(out), ".#{Path.basename(out)}.generating")
    File.rm_rf!(stage)
    File.mkdir_p!(stage)

    try do
      with :ok <- fun.(stage) do
        File.rm_rf!(out)
        File.rename!(stage, out)
        :ok
      end
    after
      File.rm_rf!(stage)
    end
  end

  defp build(stage, base, kept, overlay, overlay_files, compose) do
    Enum.each(kept, &copy!(Path.join(base, &1), Path.join(stage, &1)))
    Enum.each(overlay_files, &copy!(Path.join([overlay, @files, &1]), Path.join(stage, &1)))

    with :ok <- no_harness(stage) do
      if File.regular?(Path.join(stage, @sp_map)), do: compose.(stage)
      :ok
    end
  end

  defp no_harness(stage) do
    case Fleet.HarnessMaterial.find(stage) do
      {:ok, []} ->
        :ok

      {:ok, found} ->
        paths = Enum.map(found, fn {_kind, path} -> Path.relative_to(path, stage) end)

        {:error,
         refusal(
           "la sortie porte de la matière de harnais — aucune livraison ne peut la porter. " <>
             "Retire chaque chemin par `removed` dans l'overlay",
           paths
         )}

      {:error, reason} ->
        {:error, "la sortie n'a pas pu être parcourue : #{inspect(reason)}"}
    end
  end

  # Bytes and the executable bit, which git keeps: the no-drift witness compares both.
  defp copy!(src, dst) do
    File.mkdir_p!(Path.dirname(dst))
    File.cp!(src, dst)
    File.chmod!(dst, File.stat!(src).mode)
  end

  @doc "Recomposes the drafts of `root` from its blocks — `mix lcars.sp.gen --catalogue <root>`."
  @spec compose_drafts(Path.t()) :: any()
  def compose_drafts(root), do: Mix.Tasks.Lcars.Sp.Gen.run(["--catalogue", root])

  # ─── helpers ──────────────────────────────────────────────────────────────────────────────────

  # Regular files only, relative and sorted, dot-files included. A symlink is refused: copied, it
  # would point where the base pointed; followed, it would import what lies there.
  defp list_files(root, what) do
    if File.dir?(root) do
      entries =
        root
        |> Path.join("**")
        |> Path.wildcard(match_dot: true)
        |> Enum.map(&{&1, File.lstat!(&1).type})

      case for({p, :symlink} <- entries, do: Path.relative_to(p, root)) do
        [] ->
          {:ok, for({p, :regular} <- entries, do: Path.relative_to(p, root)) |> Enum.sort()}

        links ->
          {:error, refusal("#{what} (#{root}) porte des liens symboliques", links)}
      end
    else
      {:error, "#{what} : #{root} n'est pas un répertoire"}
    end
  end

  @doc "sha256 of a file, lowercase hex — the form a pin takes."
  @spec sha256(Path.t()) :: String.t()
  def sha256(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  defp refusal(head, items) do
    Enum.join([head <> " :" | Enum.map(items, &("  - " <> &1))], "\n")
  end
end
