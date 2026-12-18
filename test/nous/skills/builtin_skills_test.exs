defmodule Nous.Skills.BuiltinSkillsTest do
  use ExUnit.Case, async: true

  alias Nous.Skill
  alias Nous.Skill.Registry

  # Every compiled `Nous.Skills.<Name>` module. The application's module list
  # is the source of truth for "what is on disk".
  defp skill_modules do
    {:ok, modules} = :application.get_key(:nous, :modules)

    Enum.filter(modules, &match?(["Nous", "Skills", _name], Module.split(&1)))
  end

  defp builtin_registry do
    groups = skill_modules() |> Enum.map(& &1.group()) |> Enum.uniq()
    Registry.resolve(Enum.map(groups, &{:group, &1}))
  end

  defp agent, do: Nous.Agent.new("openai:test-model")
  defp ctx, do: Nous.Agent.Context.new()

  test "every skill module builds a valid %Nous.Skill{}" do
    modules = skill_modules()
    assert modules != []

    for module <- modules do
      skill = Skill.from_module(module)

      assert %Skill{source: :module, source_ref: ^module, status: :loaded} = skill
      assert is_binary(skill.name) and String.trim(skill.name) != "", inspect(module)

      assert is_binary(skill.description) and String.trim(skill.description) != "",
             inspect(module)

      assert is_atom(skill.group) and not is_nil(skill.group), inspect(module)
      assert Enum.all?(skill.tags, &is_atom/1), inspect(module)

      if match?({:on_match, _}, skill.activation) do
        {:on_match, matcher} = skill.activation
        assert is_boolean(matcher.("an input that names no skill at all"))
      end
    end
  end

  test "skill names are unique" do
    names = Enum.map(skill_modules(), & &1.name())
    assert names -- Enum.uniq(names) == []
  end

  test "the registry's built-in list is exactly the modules on disk" do
    registry = builtin_registry()

    registered =
      registry
      |> Registry.list()
      |> Enum.map(&Registry.get(registry, &1))

    assert Enum.all?(registered, &(&1.scope == :builtin))

    assert registered |> Enum.map(& &1.source_ref) |> Enum.sort() == Enum.sort(skill_modules())
  end

  test "activating each built-in yields non-empty instructions and well-formed tools" do
    registry = builtin_registry()
    agent = agent()
    ctx = ctx()

    for name <- Registry.list(registry) do
      {instructions, tools, updated} = Registry.activate(registry, name, agent, ctx)

      assert is_binary(instructions) and String.trim(instructions) != "", name
      assert Registry.active?(updated, name)

      for tool <- tools do
        assert %Nous.Tool{name: tool_name} = tool
        assert is_binary(tool_name) and tool_name != ""
      end

      skill = Registry.get(registry, name)
      assert skill.allowed_tools == nil or Enum.all?(skill.allowed_tools, &is_binary/1)
    end
  end

  test "each skill is reachable through its group and its tags" do
    registry = builtin_registry()

    for module <- skill_modules() do
      name = module.name()
      assert name in Enum.map(Registry.by_group(registry, module.group()), & &1.name)

      for tag <- module.tags() do
        assert name in Enum.map(Registry.by_tag(registry, tag), & &1.name)
      end
    end
  end
end
