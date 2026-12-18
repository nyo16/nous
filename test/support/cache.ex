defmodule Nous.Test.Cache do
  @moduledoc false

  # Only for synchronous tests. Restore the caller's actual cache state, including
  # a cached nil (distinct from an uninitialized entry).
  @keys %{
    bwrap_path: {Nous.Sandbox.Bwrap, :executable},
    bwrap_grade: {Nous.Sandbox.Bwrap, :grade},
    backend: {Nous.Sandbox, :backend},
    unavailable_until: {Nous.Sandbox, :backend_unavailable_until},
    grep_path: {Nous.Tools.FileGrep, :rg_path},
    delegated: {Nous.Tools.Bash, :cgroup_v2_delegated?},
    confine_warning: {Nous.Hook.Runner, :confine_flag_without_mode_warned},
    model_warning: {Nous.Plugins.Skills, :model_override_warned},
    seed_warning: {Nous.Provider, :seed_dropped, :anthropic}
  }

  def get(name), do: :persistent_term.get(Map.fetch!(@keys, name), :absent)

  def override(name, value) do
    key = Map.fetch!(@keys, name)
    previous = get(name)
    ExUnit.Callbacks.on_exit(fn -> set(key, previous) end)
    set(key, value)
  end

  defp set(key, :absent), do: :persistent_term.erase(key)
  defp set(key, value), do: :persistent_term.put(key, value)
end
