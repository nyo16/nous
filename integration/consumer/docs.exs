[root] = System.argv()

for mod <- [
      Nous.Tool.Testing,
      Nous.Memory.Store.Conformance,
      Nous.Eval.Store.Conformance,
      Nous.Eval.Examples.Basic
    ] do
  false = Code.ensure_loaded?(mod)
end

File.cd!(root)
ExUnit.start()

for file <- Path.wildcard(Application.app_dir(:nous, "priv/test_support/*.exs")) do
  Code.require_file(file)
end

Code.require_file("test/support/doc_snippets.ex")
Code.require_file("test/docs/api_reference_test.exs")
