ExUnit.start()

for file <- Path.wildcard(Application.app_dir(:nous_eval, "priv/test_support/*.exs")) do
  Code.require_file(file)
end

Code.require_file("../../../test/support/profile_fixtures.ex", __DIR__)
Code.require_file("../../nous_eval/test/support/judge_stub.ex", __DIR__)
Code.require_file("../../nous_eval/test/support/eval_fixtures.ex", __DIR__)
