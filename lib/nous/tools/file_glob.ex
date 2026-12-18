defmodule Nous.Tools.FileGlob do
  @moduledoc """
  File pattern matching tool.

  Finds files matching glob patterns using `Path.wildcard/2`.
  Results are sorted by modification time (most recent first).
  `deps[:workspace_root]` defaults to the current working directory.
  Absolute patterns must be inside the workspace; `..` components are rejected.
  """

  use Nous.Tool.Schema

  @default_limit 200

  tool "file_glob",
    description: "Find files matching a glob pattern (e.g. \"**/*.ex\", \"lib/**/*.exs\").",
    category: :search do
    param(:pattern, :string,
      required: true,
      doc: "Glob pattern to match files (e.g. \"**/*.ex\")"
    )

    param(:path, :string, doc: "Base directory to search from. Defaults to current directory.")
  end

  @impl true
  def execute(ctx, %{"pattern" => pattern} = args) do
    base = Map.get(args, "path", ".")

    with {:ok, safe_base} <- Nous.PathGuard.validate(base, ctx),
         {:ok, matches} <- expand_pattern(pattern, safe_base, ctx) do
      files =
        matches
        # Wildcards can match symlinks even when the literal prefix was safe.
        |> Enum.filter(fn f ->
          match?({:ok, _}, Nous.PathGuard.validate(f, ctx)) and File.regular?(f)
        end)
        |> sort_by_mtime()
        |> Enum.take(@default_limit)

      if files == [] do
        {:ok, "No files matched pattern: #{pattern}"}
      else
        {:ok, Enum.join(files, "\n")}
      end
    end
  end

  defp expand_pattern(pattern, base, ctx) do
    cond do
      String.contains?(pattern, <<0>>) ->
        {:error, "glob pattern contains a NUL byte"}

      ".." in Path.split(String.replace(pattern, "\\.", ".")) ->
        {:error, "glob pattern cannot contain .. segments that escape the workspace root"}

      true ->
        absolute? = Path.type(pattern) == :absolute
        full_pattern = if absolute?, do: pattern, else: Path.join(base, pattern)

        case Nous.PathGuard.validate(full_pattern, ctx) do
          {:ok, safe_pattern} ->
            {:ok, Path.wildcard(safe_pattern, match_dot: false)}

          {:error, reason} when absolute? ->
            {:error, reason}

          {:error, _} ->
            # Relative patterns with an escaping symlink in the literal prefix
            # have no eligible matches. Do not enumerate the target directory.
            {:ok, []}
        end
    end
  end

  defp sort_by_mtime(files) do
    Enum.sort_by(files, fn file ->
      case File.stat(file, time: :posix) do
        {:ok, %{mtime: mtime}} -> -mtime
        _ -> 0
      end
    end)
  end
end
