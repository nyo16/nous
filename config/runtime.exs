import Config

# Runtime configuration (loads at runtime, can use System.get_env)

if config_env() == :prod do
  config :nous,
    openai_api_key: System.get_env("OPENAI_API_KEY"),
    anthropic_api_key: System.get_env("ANTHROPIC_API_KEY"),
    google_ai_api_key: System.get_env("GOOGLE_AI_API_KEY"),
    groq_api_key: System.get_env("GROQ_API_KEY"),
    openrouter_api_key: System.get_env("OPENROUTER_API_KEY"),
    together_api_key: System.get_env("TOGETHER_API_KEY"),
    mistral_api_key: System.get_env("MISTRAL_API_KEY"),
    brave_api_key: System.get_env("BRAVE_API_KEY")
end
