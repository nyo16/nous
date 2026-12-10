defmodule Nous.Eval.Reporter do
  @moduledoc """
  Renders an eval run or a comparison as text.

      Nous.Eval.Reporter.render(run)                        # console text
      Nous.Eval.Reporter.render(comparison, format: :markdown)
      Nous.Eval.Reporter.render(run, format: :json)

  The subject is a `Nous.Eval.Run` (rendered from its `Nous.Eval.Summary`)
  or a `Nous.Eval.Compare` result. Built-in formats:

    * `:console` - `Nous.Eval.Reporter.Console`, plain text with optional
      ANSI colors
    * `:markdown` - `Nous.Eval.Reporter.Markdown`, for PR comments
    * `:json` - `Nous.Eval.Reporter.JSON`, the summary or comparison as
      canonical JSON

  `:format` may also be a module implementing this behaviour. Every
  reporter shows per-scorer metrics, error counts by kind, intervals and the
  minimum detectable effect; none prints traces or agent output.

  A run whose `:summary` already holds a `Nous.Eval.Summary` (its
  `"schema"` key) is rendered from it; otherwise the summary is built from
  the samples.
  """

  alias Nous.Eval.{Compare, Run, Summary}
  alias Nous.Eval.Reporter.Format
  alias Nous.Util

  @doc "Renders `subject`; `opts` are reporter specific."
  @callback render(subject :: Run.t() | Compare.t(), opts :: keyword()) :: iodata()

  @formats %{
    console: Nous.Eval.Reporter.Console,
    markdown: Nous.Eval.Reporter.Markdown,
    json: Nous.Eval.Reporter.JSON
  }

  @doc """
  Renders `subject` with the reporter named by `opts[:format]` (default
  `:console`); the other options go to the reporter.

  Raises `ArgumentError` for an unknown format.
  """
  @spec render(Run.t() | Compare.t(), keyword()) :: iodata()
  def render(subject, opts \\ []) do
    {format, opts} = Keyword.pop(opts, :format, :console)
    reporter(format).render(subject, opts)
  end

  @doc "The built-in format names."
  @spec formats() :: [atom()]
  def formats, do: @formats |> Map.keys() |> Enum.sort()

  defp reporter(format) when is_map_key(@formats, format), do: Map.fetch!(@formats, format)

  defp reporter(module) when is_atom(module) do
    if Util.exports?(module, :render, 2),
      do: module,
      else: raise(ArgumentError, "unknown reporter format: #{inspect(module)}")
  end

  defp reporter(other), do: raise(ArgumentError, "unknown reporter format: #{inspect(other)}")

  # ── Delegated formatting helpers ────────────────────────────────────────

  @doc false
  @spec summary(Run.t()) :: Summary.t()
  defdelegate summary(run), to: Format

  @doc false
  @spec pct(number() | nil) :: String.t()
  defdelegate pct(value), to: Format

  @doc false
  @spec reason_text(map()) :: String.t()
  defdelegate reason_text(reason), to: Format
end
