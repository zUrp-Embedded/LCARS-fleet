defmodule Mix.Tasks.Lcars.Catalogue.Roles do
  use Boundary, classify_to: Fleet.Application

  @shortdoc "Prints the forge roster a catalogue declares — logins, or the recipe's input JSON"

  @moduledoc """
  Prints forge identities declared by a catalogue, including non-spawnable ReservedSeats.

    mix lcars.catalogue.roles <root>           # one role login per line
    mix lcars.catalogue.roles <root> --tfvars  # JSON for *.auto.tfvars.json

  The JSON includes roles, writers, judges and externals; see Fleet.Roster for
  the projection. Release equivalents are `roles` and `roles-tfvars`.

  Shell consumers capture stdout as data. The task redirects the default Logger
  handler to stderr; roster errors and empty results exit 1 without a payload.
  """

  use Mix.Task

  @impl Mix.Task
  def run(argv) do
    # The installer parses stdout as JSON; redirect Logger before any work.
    Fleet.ReleaseDoor.claim_stdout!()

    {opts, args, _} = OptionParser.parse(argv, switches: [tfvars: :boolean])

    case args do
      [root] ->
        _ = Mix.Task.run("loadpaths")

        if Keyword.get(opts, :tfvars, false),
          do: report_tfvars(Fleet.Roster.tfvars(root), root),
          else: report_logins(Fleet.Roster.report(root))

      _ ->
        Mix.raise("usage: mix lcars.catalogue.roles <catalogue-root> [--tfvars]")
    end
  end

  # The same report as the release's `lcars tool roles` (Fleet.Roster.eval_main/1).
  defp report_logins({:ok, logins}), do: for(login <- logins, do: IO.puts(login))
  defp report_logins({:error, line}), do: fail(line)

  defp report_tfvars({:ok, %{"roles" => []}}, root),
    do: fail("catalogue #{root}: no role declares a forge identity — nothing to enroll")

  defp report_tfvars({:ok, vars}, _root), do: IO.puts(Jason.encode!(vars, pretty: true))

  defp report_tfvars({:error, reason}, root),
    do: fail("catalogue #{root}: roster unreadable (#{inspect(reason)})")

  @spec fail(String.t()) :: no_return()
  defp fail(line) do
    Mix.shell().error(line)
    exit({:shutdown, 1})
  end
end
