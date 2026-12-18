defmodule Nous.Tools.FileEdit do
  @moduledoc """
  String replacement editing tool.

  Edits files by finding and replacing exact string matches.
  By default requires `old_string` to be unique in the file
  to prevent unintended changes.

  `deps[:workspace_root]` defaults to the current working directory.
  Both the original and the edited file must fit within 10 MB.
  """

  use Nous.Tool.Schema

  @max_file_bytes 10 * 1024 * 1024

  tool "file_edit",
    description:
      "Edit a file by replacing exact string matches. The old_string must be unique in the file unless replace_all is true.",
    category: :write,
    requires_approval: true do
    param(:file_path, :string, required: true, doc: "Path to the file to edit")
    param(:old_string, :string, required: true, doc: "The exact text to find and replace")
    param(:new_string, :string, required: true, doc: "The replacement text")

    param(:replace_all, :boolean,
      doc: "Replace all occurrences instead of requiring uniqueness. Defaults to false."
    )
  end

  @impl true
  def execute(
        ctx,
        %{"file_path" => file_path, "old_string" => old_string, "new_string" => new_string} =
          args
      ) do
    replace_all = Map.get(args, "replace_all", false)

    with {:ok, safe_path} <- Nous.PathGuard.validate(file_path, ctx),
         {:ok, content} <- read_file(safe_path) do
      occurrences = count_occurrences(content, old_string)

      cond do
        occurrences == 0 ->
          {:error, "old_string not found in #{safe_path}"}

        occurrences > 1 and not replace_all ->
          {:error,
           "old_string found #{occurrences} times in #{safe_path}. " <>
             "Use replace_all: true to replace all occurrences."}

        byte_size(content) + occurrences * (byte_size(new_string) - byte_size(old_string)) >
            @max_file_bytes ->
          {:error,
           "edited file would exceed the 10 MB cap (#{@max_file_bytes} bytes) for file_edit"}

        true ->
          new_content = String.replace(content, old_string, new_string, global: replace_all)

          case File.write(safe_path, new_content) do
            :ok ->
              replaced = if replace_all, do: occurrences, else: 1

              {:ok,
               "Edited #{safe_path} (#{replaced} replacement#{if replaced > 1, do: "s", else: ""})"}

            {:error, reason} ->
              {:error, "Failed to write #{safe_path}: #{inspect(reason)}"}
          end
      end
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "Failed to access #{file_path}: #{inspect(reason)}"}
    end
  end

  defp read_file(path) do
    with {:ok, %File.Stat{size: size, type: type}} <- File.stat(path) do
      cond do
        type != :regular ->
          {:error, "file_edit requires a regular file"}

        size > @max_file_bytes ->
          {:error,
           "file is #{size} bytes, over the 10 MB cap (#{@max_file_bytes} bytes) for file_edit"}

        true ->
          # A growing file must never turn a bounded read into a partial rewrite.
          case File.open(path, [:read, :raw, :binary], &:file.read(&1, size + 1)) do
            {:ok, {:ok, data}} when byte_size(data) == size -> {:ok, data}
            {:ok, :eof} when size == 0 -> {:ok, ""}
            {:ok, {:error, reason}} -> {:error, reason}
            {:ok, _} -> {:error, "file changed while reading; refusing to edit"}
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  # Count without building a list of every match in a repetitive file.
  defp count_occurrences(string, ""), do: String.length(string) + 1

  defp count_occurrences(string, substring) do
    count_occurrences(string, :binary.compile_pattern(substring), 0)
  end

  defp count_occurrences(string, pattern, count) do
    case :binary.match(string, pattern) do
      :nomatch ->
        count

      {pos, len} ->
        rest = binary_part(string, pos + len, byte_size(string) - pos - len)
        count_occurrences(rest, pattern, count + 1)
    end
  end
end
