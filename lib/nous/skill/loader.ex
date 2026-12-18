defmodule Nous.Skill.Loader do
  @moduledoc """
  Loads skills from markdown files with YAML frontmatter.

  File and directory loading accept regular files up to 5 MiB. The loader
  validates the frontmatter before constructing a skill with its instructions.

  ## File Format

      ---
      name: code_review
      description: Reviews code for quality and bugs
      tags: [code, review]
      group: review
      activation: auto
      allowed_tools: [file_read, file_grep]
      priority: 100
      ---

      You are a code review specialist...

  `allowed_tools` confines the agent to the listed tool names while the skill
  is active (see `Nous.Plugins.Skills`). It also accepts a comma- or
  space-separated string (`allowed_tools: file_read, file_grep`). Omit it to leave
  the tool set unrestricted. An empty or null value allows no tools.
  Invalid types reject the skill.

  `model_override` is parsed but **not applied** — requests always use the
  agent's model. A skill that sets it logs a one-time warning.
  """

  alias Nous.Skill

  require Logger

  @doc """
  Load all `.md` skill files from a directory (recursively).

  Considers at most 1,000 paths. Skips files rejected by `load_file/1`.
  """
  @max_skill_files 1_000
  @max_skill_file_bytes 5 * 1024 * 1024

  @spec load_directory(String.t()) :: [Skill.t()]
  def load_directory(path) do
    path = Path.expand(path)

    if File.dir?(path) do
      Path.join(path, "**/*.md")
      |> Path.wildcard()
      |> Enum.take(@max_skill_files)
      |> Enum.flat_map(fn file ->
        case load_file(file) do
          {:ok, skill} ->
            [skill]

          {:error, reason} ->
            Logger.warning("Failed to load skill file #{file}: #{inspect(reason)}")
            []
        end
      end)
    else
      Logger.warning("Skills directory not found: #{path}")
      []
    end
  end

  @doc """
  Load a skill with `status: :loaded` from a regular markdown file.

  Symlinks, files larger than 5 MiB and other read failures return
  `{:error, {:read_failed, path, reason}}`. See `parse_skill/2` for parse errors.
  """
  @spec load_file(String.t()) :: {:ok, Skill.t()} | {:error, term()}
  def load_file(path) do
    path = Path.expand(path)

    with :ok <- check_file(path),
         {:ok, content} <- Nous.YAML.read_regular_file(path, @max_skill_file_bytes) do
      parse_skill(content, path)
    else
      {:error, {:file, reason}} -> {:error, {:read_failed, path, reason}}
      {:error, reason} -> {:error, {:read_failed, path, reason}}
    end
  end

  # Reject links and special files before opening them. The bounded read
  # enforces the cap even if a regular file grows after this check.
  defp check_file(path) do
    case File.lstat(path) do
      {:ok, %{type: type}} when type != :regular ->
        {:error, {:not_regular_file, type}}

      {:ok, %{size: size}} when size > @max_skill_file_bytes ->
        {:error, {:max_bytes_exceeded, size, @max_skill_file_bytes}}

      {:ok, _} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Parse a skill from raw markdown content with YAML frontmatter.

  Returns `{:error, :invalid_frontmatter}` for mistyped fields. `name`,
  `description`, `group` and `model_override` are strings, `priority` is an
  integer, `activation` is `auto` or `manual`, and `tags` and tool lists
  contain only strings. See the module documentation for `allowed_tools`.
  """
  @spec parse_skill(String.t(), String.t() | nil) :: {:ok, Skill.t()} | {:error, term()}
  def parse_skill(content, source_path \\ nil) do
    with {:ok, metadata, body} <- parse_frontmatter(content),
         true <- Enum.all?(metadata, &valid_field?/1) do
      skill = %Skill{
        name: Map.get_lazy(metadata, "name", fn -> path_to_name(source_path) end),
        description: Map.get(metadata, "description", ""),
        tags: parse_tags(Map.get(metadata, "tags", [])),
        group: parse_atom(Map.get(metadata, "group")),
        instructions: String.trim(body),
        activation: if(metadata["activation"] == "auto", do: :auto, else: :manual),
        scope: :project,
        source: :file,
        source_ref: source_path,
        model_override: Map.get(metadata, "model_override"),
        allowed_tools: parse_allowed_tools(Map.fetch(metadata, "allowed_tools")),
        priority: Map.get(metadata, "priority", 100),
        status: :loaded
      }

      {:ok, skill}
    else
      false -> {:error, :invalid_frontmatter}
      {:error, _} = error -> error
    end
  end

  defp valid_field?({key, value}) when key in ~w(name description group model_override),
    do: is_binary(value)

  defp valid_field?({"priority", value}), do: is_integer(value)
  defp valid_field?({"activation", value}), do: value in ["auto", "manual"]
  defp valid_field?({"allowed_tools", value}) when is_binary(value) or is_nil(value), do: true

  defp valid_field?({key, value}) when key in ~w(tags tools allowed_tools),
    do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp valid_field?(_), do: true

  @doc """
  Parse YAML frontmatter from markdown content.

  Returns `{:ok, metadata_map, body}` or `{:error, reason}`.
  """
  @spec parse_frontmatter(String.t()) :: {:ok, map(), String.t()} | {:error, term()}
  def parse_frontmatter(content) do
    # L-2: only treat the leading `---\n...\n---` as frontmatter; if the
    # file doesn't START with `---` then it has no frontmatter (markdown
    # horizontal rules using `---` later in the body shouldn't get treated
    # as a frontmatter delimiter).
    if String.starts_with?(content, "---\n") or String.starts_with?(content, "---\r\n") do
      do_parse_frontmatter(content)
    else
      {:ok, %{}, content}
    end
  end

  defp do_parse_frontmatter(content) do
    case String.split(content, ~r/^---\s*$/m, parts: 3) do
      [_, yaml, body] ->
        case Nous.YAML.read_from_string(yaml) do
          {:ok, metadata} when is_map(metadata) ->
            {:ok, metadata, body}

          {:ok, _} ->
            {:error, :invalid_frontmatter}

          {:error, reason} ->
            {:error, {:yaml_parse_error, reason}}
        end

      _ ->
        # No frontmatter — treat entire content as instructions
        {:ok, %{}, content}
    end
  end

  # Convert file path to skill name (e.g., "priv/skills/code_review.md" -> "code_review")
  defp path_to_name(nil), do: "unnamed"

  defp path_to_name(path) do
    path
    |> Path.basename()
    |> Path.rootname()
  end

  defp parse_tags(tags), do: tags |> Enum.map(&parse_atom/1) |> Enum.reject(&is_nil/1)

  # Skill files come from disk and may be authored by anyone. NEVER call
  # String.to_atom/1 on their frontmatter - atoms are not GC'd and the table
  # is bounded; one malicious or generated skill file can exhaust it and
  # crash the BEAM. Unknown tags are dropped (with a debug log).
  defp parse_atom(nil), do: nil

  defp parse_atom(val) when is_binary(val) do
    String.to_existing_atom(val)
  rescue
    ArgumentError ->
      Logger.debug("Skipping unknown skill tag: #{val}")
      nil
  end

  # Only an absent key leaves the skill unrestricted.
  defp parse_allowed_tools(:error), do: nil

  defp parse_allowed_tools({:ok, nil}) do
    Logger.warning("Empty allowed_tools in skill file; allowing no tools")
    []
  end

  defp parse_allowed_tools({:ok, names}) when is_list(names), do: names

  defp parse_allowed_tools({:ok, value}), do: String.split(value, ~r/[\s,]+/, trim: true)
end
