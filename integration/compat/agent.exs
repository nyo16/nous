defmodule Compat.Agent do
  alias Nous.{Agent, Message, Profile}

  @instructions "Return only the word ready."

  def base, do: Agent.new("openai:gpt-4o-mini", instructions: "Give a short answer.")

  def seal do
    {:ok, draft} =
      Profile.from_map(%{
        "nous_profile" => 1,
        "name" => "offline",
        "components" => %{"instructions" => @instructions}
      })

    {:ok, profile} = Profile.seal(draft, base())
    profile
  end

  def applied do
    profile = Profile.load!(Path.join(__DIR__, "profile-0.22.json"))
    ^profile = seal()
    :ok = Profile.validate(profile, base())
    agent = Profile.apply!(profile, base())
    id = profile.id
    ^id = Profile.applied_id(agent)
    agent
  end

  # Check the instructions reaching the provider, not just the configured agent.
  def request(_model, messages, _settings) do
    true = Enum.any?(messages, &(&1.role == :system and &1.content == @instructions))
    usage = %Nous.Usage{requests: 1, input_tokens: 8, output_tokens: 1, total_tokens: 9}
    {:ok, Message.assistant("ready", metadata: %{finish_reason: "stop", usage: usage})}
  end

  def count_tokens(_messages), do: 8
end
