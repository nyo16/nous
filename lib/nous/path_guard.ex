defmodule Nous.PathGuard do
  @moduledoc """
  Path-traversal & symlink-escape protection for filesystem tools.

  LLMs control the path argument to file tools. Without a guard, a single
  prompt-injected document can read `~/.aws/credentials`, write to
  `~/.ssh/authorized_keys`, or globsweep `/etc/`. This module enforces
  that every path resolves *inside* a configured workspace root.

  ## Configuring the workspace root

  Pass it via the agent's `ctx.deps`:

      agent = Nous.new("openai:gpt-4o-mini", tools: [Nous.Tools.FileRead])
      deps = %{workspace_root: "/srv/agent_workspace/\#{user_id}"}
      Nous.run(agent, "Read README.md", deps: deps)

  When `workspace_root` is unset, the guard defaults to the current
  working directory (`File.cwd!/0`) and logs a warning once per node.
  Set it explicitly per session for multi-tenant deployments.

  ## What's blocked

  - Paths that, after `Path.expand/1`, escape the configured root
  - Symlinks whose target escapes the root
  - Any path containing a NUL byte (defense-in-depth)

  ## Returned path & TOCTOU

  On success `validate/2` returns the **canonical, symlink-resolved** path
  (every existing component dereferenced), not the raw argument. Callers MUST
  open *that* path so they operate on the same inode the guard validated,
  rather than re-traversing an attacker-swappable symlink in the original
  argument.

  This narrows but does not fully eliminate a time-of-check/time-of-use race:
  between `validate/2` returning and the caller opening the path, a writer with
  access to the workspace could still swap a now-resolved component for a
  symlink. Eliminating that window entirely requires `openat`/`O_NOFOLLOW`,
  which the Erlang `:file` API does not expose. The practical mitigation is to
  give each session a dedicated `workspace_root` that no other writer owns.
  """

  require Logger

  @warned_key {__MODULE__, :workspace_root_warned}

  @doc false
  @spec reset_workspace_warning() :: :ok
  def reset_workspace_warning do
    :persistent_term.erase(@warned_key)
    :ok
  end

  @doc """
  Resolve `path` against the configured workspace root and return either
  `{:ok, canonical_path}` or `{:error, reason}` where `reason` is a
  human-readable string suitable to surface back to the LLM.

  `canonical_path` is the symlink-resolved absolute path; callers should open
  it directly (see the "Returned path & TOCTOU" note in the moduledoc).
  """
  @spec validate(String.t(), Nous.RunContext.t() | map() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def validate(path, ctx \\ nil)

  def validate(path, _ctx) when not is_binary(path) do
    {:error, "file_path must be a string"}
  end

  def validate(path, ctx) do
    with :ok <- reject_nul(path),
         {:ok, root} <- workspace_root(ctx),
         {:ok, expanded} <- expand_against(path, root),
         {:ok, absolute} <- absname_against(path, root),
         :ok <- ensure_within(expanded, root),
         {:ok, real_path} <- ensure_no_symlink_escape(absolute, root) do
      {:ok, real_path}
    end
  end

  # ---------------------------------------------------------------------------

  defp reject_nul(path) do
    if String.contains?(path, "\x00") do
      {:error, "file_path contains a NUL byte"}
    else
      :ok
    end
  end

  defp workspace_root(ctx) do
    deps =
      case ctx do
        %{deps: deps} -> deps
        %{} = deps -> deps
        _ -> %{}
      end

    root =
      case Map.get(deps || %{}, :workspace_root) do
        nil -> default_workspace()
        root when is_binary(root) -> root
      end

    {:ok, Path.expand(root)}
  rescue
    File.Error -> {:error, "workspace root is unavailable"}
  end

  defp default_workspace do
    # Serialize only the first use, including parallel tool calls on this node.
    unless :persistent_term.get(@warned_key, false) do
      :global.trans(
        {@warned_key, self()},
        fn ->
          unless :persistent_term.get(@warned_key, false) do
            Logger.warning(
              "deps[:workspace_root] is unset; file tool reads and writes are confined " <>
                "to the current working directory (cwd). Set workspace_root explicitly."
            )

            :persistent_term.put(@warned_key, true)
          end
        end,
        [node()]
      )
    end

    File.cwd!()
  end

  defp expand_against(path, root) do
    expanded =
      cond do
        # Absolute path - expand normalises any embedded `..`/`.`.
        Path.type(path) == :absolute -> Path.expand(path)
        # Relative path - resolve relative to the workspace root.
        true -> Path.expand(path, root)
      end

    {:ok, expanded}
  end

  # The path the symlink resolver must see: absolute, but with `..`/`.` left
  # INTACT. `Path.expand/1` collapses them lexically, which erases exactly the
  # attack the resolver exists to catch — `link/..` where `link -> /etc` expands
  # to the workspace root before anyone notices the symlink. `Path.absname/2`
  # makes the path absolute without touching `..`, so `resolve_real/1` can
  # resolve each component in order and apply `..` to the *resolved* prefix.
  defp absname_against(path, root) do
    absolute =
      case Path.type(path) do
        :absolute -> Path.absname(path)
        _relative -> Path.absname(path, root)
      end

    {:ok, absolute}
  end

  defp ensure_within(expanded, root) do
    # `expanded` may already be symlink-resolved (e.g. a path returned by a
    # previous validate/2 call, as file_glob/file_grep re-validate wildcard
    # results). Such a path won't lexically match an unresolved root, so accept
    # it if it is within either the raw OR the resolved root before rejecting.
    if within?(expanded, root) or within?(expanded, resolved_root(root)) do
      :ok
    else
      {:error,
       "path #{inspect(expanded)} escapes the workspace root #{inspect(root)}; refusing to access"}
    end
  end

  defp resolved_root(root) do
    case resolve_real(root) do
      {:ok, real_root} -> real_root
      _ -> root
    end
  end

  defp within?(path, root) do
    path == root or String.starts_with?(path, root <> "/")
  end

  defp ensure_no_symlink_escape(expanded, root) do
    # Resolve symlinks across EVERY component (not just the leaf), then compare
    # the canonical path against the canonical root. The previous version only
    # lstat'd the final component, so an *intermediate* directory symlink
    # (e.g. `link -> /etc`, accessed as `link/passwd`) escaped the jail because
    # Path.expand never resolves symlinks. Resolving the root too makes the
    # comparison robust to symlinked roots (e.g. macOS `/tmp -> /private/tmp`).
    with {:ok, real_root} <- resolve_real(root),
         {:ok, real_path} <- resolve_real(expanded) do
      if real_path == real_root or String.starts_with?(real_path, real_root <> "/") do
        {:ok, real_path}
      else
        {:error,
         "path #{inspect(expanded)} resolves outside the workspace root via a symlink; refusing to follow"}
      end
    else
      {:error, :symlink_loop} ->
        {:error, "path #{inspect(expanded)} contains a symlink loop; refusing"}
    end
  end

  @max_symlink_depth 40

  @doc """
  Best-effort `realpath(3)`: resolve symlinks component by component for the
  portion of `path` that exists.

  Non-existent trailing components cannot be symlinks, so they are appended
  verbatim — that is what lets `Nous.Tools.FileWrite` create a new file while
  still catching an escaping symlink anywhere above it.

  Returns `{:ok, canonical_path}`, or `{:error, :symlink_loop}` once resolution
  exceeds #{@max_symlink_depth} hops.

  `Path.expand/1` is not a substitute, and is not used here: it collapses `..`
  lexically *before* resolving a preceding symlink, so `<root>/link/..` where
  `link -> /etc` would wrongly resolve back inside the root instead of to `/`.
  That bug is the reason this function exists. `..` and `.` are applied to the
  already-*resolved* prefix, component by component, exactly as the kernel does.

  Shared with `Nous.Sandbox.writable_roots/1`, which needs the same
  canonicalisation to compare roots.

  ## Examples

      iex> {:ok, real} = Nous.PathGuard.resolve_real(System.tmp_dir!())
      iex> Path.type(real)
      :absolute

  """
  @spec resolve_real(String.t()) :: {:ok, String.t()} | {:error, :symlink_loop}
  def resolve_real(path) do
    path
    |> Path.absname()
    |> Path.split()
    |> resolve_components("/", 0)
  end

  defp resolve_components(_remaining, _resolved, hops) when hops > @max_symlink_depth do
    {:error, :symlink_loop}
  end

  defp resolve_components([], resolved, _hops), do: {:ok, resolved}

  defp resolve_components(["/" | rest], resolved, hops),
    do: resolve_components(rest, resolved, hops)

  defp resolve_components(["." | rest], resolved, hops),
    do: resolve_components(rest, resolved, hops)

  # `..` walks the RESOLVED prefix, which is symlink-free by construction, so
  # `Path.dirname/1` is the real parent. `Path.dirname("/") == "/"`, so this
  # cannot climb above the filesystem root.
  defp resolve_components([".." | rest], resolved, hops),
    do: resolve_components(rest, Path.dirname(resolved), hops)

  defp resolve_components([comp | rest], resolved, hops) do
    candidate = Path.join(resolved, comp)

    case File.read_link(candidate) do
      {:ok, target} ->
        # Resolve the link target against the directory holding the link
        # (`Path.absname/2`, not `Path.expand/2`: a target containing `..` must
        # go back through this loop rather than be collapsed lexically), then
        # continue resolving the remaining components from the resolved target.
        resolved_target = Path.absname(target, resolved)
        resolve_components(Path.split(resolved_target) ++ rest, "/", hops + 1)

      _not_a_symlink ->
        # No increment: the budget counts symlink HOPS, the way `realpath(3)`
        # counts them before `ELOOP`. Counting components instead spent the
        # budget on ordinary directories — a symlink-free 34-deep path was
        # refused as `:symlink_loop`, and `Nous.Sandbox.Policy.canonical/1`
        # swallows that error and falls back to the lexical `Path.expand/1` this
        # resolver exists to avoid. Termination is unaffected: this branch always
        # consumes a component.
        resolve_components(rest, candidate, hops)
    end
  end
end
