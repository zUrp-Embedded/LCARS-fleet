# Regenerates `catalogues/embedded/` from fleet (`runtime/priv/catalogue/`) and this overlay.
#
#   cd runtime && LCARS_TOOL_EVAL=1 mix run --no-start ../catalogues/embedded-overlay/generate.exs
#
# `--out <dir>` writes elsewhere (the tree is then a scratch copy, not the committed one). Exit 0
# when the tree is written, 1 on a refusal — every refusal named, and nothing written. The rules
# are in `generator.exs`; the no-drift witness is `runtime/test/fleet/catalogue_embedded_test.exs`.
# `LCARS_TOOL_EVAL=1` keeps `config/runtime.exs` out of the deployment guards: this is a tool run,
# not a fleet boot.

Code.require_file("generator.exs", __DIR__)

repo = Path.expand("../..", __DIR__)

{opts, _rest, invalid} = OptionParser.parse(System.argv(), strict: [out: :string])

if invalid != [] do
  IO.puts(:stderr, "usage: generate.exs [--out <dir>] — option(s) inconnue(s)")
  System.halt(2)
end

out = opts[:out] || Path.join(repo, "catalogues/embedded")

case LcarsCatalogues.Overlay.generate(
       base: Path.join(repo, "runtime/priv/catalogue"),
       overlay: __DIR__,
       out: out
     ) do
  :ok ->
    IO.puts("embedded généré : #{out} — à commiter avec ce qui l'a changé")

  {:error, message} ->
    IO.puts(:stderr, "embedded NON généré, rien n'est écrit :\n" <> message)
    System.halt(1)
end
