#!/usr/bin/env elixir

# Nous AI - Tools Example
# Give your AI agent functions to call

IO.puts("=== Nous AI - Tools Demo ===\n")

forecasts = %{"paris" => "sunny, 24°C", "oslo" => "light rain, 9°C", "tokyo" => "cloudy, 18°C"}

get_weather = fn _ctx, %{"city" => city} ->
  forecast = Map.get(forecasts, String.downcase(city), "no forecast available")
  "#{city}: #{forecast}"
end

weather_tool =
  Nous.Tool.from_function(get_weather,
    name: "get_weather",
    description: "Get the current weather for a city.",
    parameters: %{
      "type" => "object",
      "properties" => %{"city" => %{"type" => "string", "description" => "The city name"}},
      "required" => ["city"]
    }
  )

add = fn _ctx, %{"left" => left, "right" => right} -> left + right end

add_tool =
  Nous.Tool.from_function(add,
    name: "add",
    description: "Add two numbers",
    parameters: %{
      "type" => "object",
      "properties" => %{"left" => %{"type" => "number"}, "right" => %{"type" => "number"}},
      "required" => ["left", "right"]
    }
  )

# Create agent with tools
agent =
  Nous.new("lmstudio:qwen3",
    instructions: "You are a helpful assistant with access to weather and math tools.",
    tools: [weather_tool, add_tool]
  )

# Example 1: Weather query
IO.puts("--- Example 1: Weather ---")
{:ok, result} = Nous.run(agent, "What's the weather in Tokyo?")
IO.puts(result.output)
IO.puts("")

# Example 2: Math query
IO.puts("--- Example 2: Calculator ---")
{:ok, result} = Nous.run(agent, "Use add to calculate 15 + 23.")
IO.puts(result.output)
IO.puts("")

# Example 3: Multi-tool query
IO.puts("--- Example 3: Combined ---")

{:ok, result} =
  Nous.run(
    agent,
    "Check Tokyo's forecast, then use add to tell me the temperature if it rises 2°C."
  )

IO.puts(result.output)

# Tool with context access (deps)
# See advanced/context_updates.exs for more details
IO.puts("\n--- Example 4: Tool with Context ---")

get_user_balance = fn ctx, _args ->
  user = ctx.deps[:user]
  %{user: user.name, balance: user.balance}
end

# No arguments, but the schema is still explicit: an empty `properties` map is
# a statement ("this tool takes nothing"), an absent one is an accident.
balance_tool =
  Nous.Tool.from_function(get_user_balance,
    name: "get_user_balance",
    description: "Get the signed-in user's account balance",
    parameters: %{"type" => "object", "properties" => %{}, "required" => []}
  )

agent2 =
  Nous.new("lmstudio:qwen3",
    instructions: "You are a banking assistant.",
    tools: [balance_tool]
  )

deps = %{user: %{name: "Alice", balance: 1250.50}}

{:ok, result} = Nous.run(agent2, "What's my balance?", deps: deps)
IO.puts(result.output)

IO.puts("\nNext: mix run examples/03_streaming.exs")
