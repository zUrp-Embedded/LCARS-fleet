defmodule Fleet.Workflow.BriefTemplate do
  @moduledoc """
  F-23 template loader: inert token substitution for human-editable calibration prose.
  Reads templates on every render, strips leading HTML-comment headers and substitutes the
  template's {{word}} tokens once. A token of the template without its assign raises. A value is
  DATA, shipped verbatim: a `{{word}}` it carries (an issue body, a judge's feedback quoting a
  README template) is neither substituted nor refused — a refusal would leave the order
  unbuildable and the project's poll raising at every tick. Other brace syntax is untouched.

  A template is resolved for a project: its catalogue's `workflow/brief_templates`, then the
  system catalogue's neutral defaults. Without a repository, or for one outside every installed
  catalogue (system repositories), the default catalogue stands in for the project's. Prompt
  EEx templates are not read here: they stay with the default root, where trust is decided.
  """

  alias Fleet.Catalogue

  @doc """
  Renders name.md with string-keyed assigns, without evaluating them. `opts[:repo]` (owner/name)
  selects the project's catalogue. Name is joined as supplied, without confinement validation;
  extra assigns are ignored. A template found in neither scope raises File.Error.
  """
  @spec render(String.t(), %{String.t() => String.t()}, keyword()) :: String.t()
  def render(name, assigns, opts \\ []) when is_binary(name) and is_map(assigns) do
    # One pass over the TEMPLATE: what a replacement inserts is never scanned again, so every
    # `{{word}}` of the template is resolved here or raises (KeyError), and every `{{word}}` left
    # in the result came from a value.
    name
    |> path(Keyword.get(opts, :repo))
    |> File.read!()
    |> strip_header()
    |> then(&Regex.replace(~r/\{\{(\w+)\}\}/, &1, fn _, token -> Map.fetch!(assigns, token) end))
  end

  @doc "The file a project's template resolves to, or the path that was expected in its catalogue."
  @spec path(String.t(), String.t() | nil) :: Path.t()
  def path(name, repo) do
    root = Catalogue.root_for_repo(repo) || Catalogue.root()
    file = name <> ".md"

    case Catalogue.find_in(Catalogue.tree_scope(root, :brief_templates), file) do
      found when is_binary(found) -> found
      nil -> Path.join([root, Catalogue.rel(:brief_templates), file])
    end
  end

  # GO-7 lineage header is file metadata, not rendered content.
  defp strip_header(content),
    do: String.replace(content, ~r/\A(?:<!--.*?-->\n)+/s, "")
end
