ExUnit.start()

for file <- Path.wildcard(Application.app_dir(:nous, "priv/test_support/*.exs")) do
  Code.require_file(file)
end
