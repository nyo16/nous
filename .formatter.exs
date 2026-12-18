dsl_fields = [
  model: 1,
  prompt: 1,
  mcp: 1,
  instructions: 1,
  tool: 1,
  tool: 2,
  tool: 3,
  tools: 1,
  plugin: 1,
  plugins: 1,
  fallback: 1,
  model_settings: 1,
  max_iterations: 1,
  retries: 1,
  parallel_tool_calls: 1
]

[
  inputs: [
    "{mix,.formatter}.exs",
    "{config,lib,test,integration}/**/*.{ex,exs}",
    "priv/test_support/*.exs"
  ],
  locals_without_parens: dsl_fields,
  export: [locals_without_parens: dsl_fields]
]
