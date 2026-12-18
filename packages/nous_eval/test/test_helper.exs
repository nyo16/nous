ExUnit.start(exclude: [:llm, :llama, :decision_model])

for file <- Path.wildcard(Application.app_dir(:nous_eval, "priv/test_support/*.exs")) do
  Code.require_file(file)
end

for helper <- ~w(fake_decision_backend llm_test_helper profile_fixtures) do
  Code.require_file("../../../test/support/#{helper}.ex", __DIR__)
end
