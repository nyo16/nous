# Nous product focus release plan

**Goal** — An Elixir developer can give an agent one application tool, watch it work in LiveView, and detect a change that breaks tool use. The first screen of the README should make that outcome clear.

**Audience assumption** — The primary reader maintains an existing Elixir application. Phoenix is the worked UI example. A developer using plain OTP can complete the tool and eval steps independently.

**Implementation** — Use the current public API, the existing weather example, ExUnit, and the offline eval CLI. Deliver the work in three reviewable changes. The writing-plans workflow supports executing these sequentially with the executing-plans skill.

## Product priorities for this release

| Decision | Scope |
|---|---|
| Invest | Reliable tool execution, streaming, and regression checks. Show where approvals, structured results, cancellation, supervised sessions, and traces fit as the application grows. |
| Document on demand | Providers, memory, workflows, delegation, routing, and Code Mode. Keep them discoverable through the guide index and examples. |
| Maintain and gather evidence | Deep Research, the compiled wiki, Teams, the decision graph, and bundled coding skills. Prioritize compatibility fixes. Revisit new capabilities after speaking with adopters. |
| Plan advanced evaluation independently | Keep one offline regression check in onboarding. Give optimization, simulation, calibration, and online scoring a separate guide path and prioritization discussion. |

Keep public APIs compatible. Defer package extraction to a separate decision, starting with Deep Research. Its five-phase report pipeline is a plausible application of the runtime, and existing consumers would bear the migration cost.

## 1. Make the first tool example trustworthy

- [x] In `README.md`, show the named `get_weather` tool with an explicit description and required string `city`. Use the fixed forecasts from `Nous.Eval.Examples.Basic.weather_tool/0` for a predictable tool result. Show the definition so readers can replace the body with their own application function.
- [x] Align `examples/02_with_tools.exs` and the first-tool section of `docs/getting-started.md`. Replace the example's expression evaluator with a fixed arithmetic operation accepting two numeric arguments. Explain the sequential default for multiple tools and link the parallel option from the advanced guide.
- [x] Add a focused test in `test/docs/quick_start_test.exs` that executes the actual README tool snippet with a process-scoped scripted dispatcher. Inspect the schema sent to the model and assert the tool name, required city, one Tokyo tool call, the resulting forecast, and the final output. Assert a missing city is rejected by tool validation. Reuse the existing static documentation checks for other snippets.
- [x] Run `mix test test/docs`. Acceptance requires the README snippet to fail its test if the explicit schema is removed.

## 2. Stream the same tool run into LiveView

- [x] In `docs/guides/liveview-integration.md`, make the recommended example use the weather tool from step 1. Capture the view PID before starting the task, initialize the partial text to an empty string, and use `Nous.run/3` with `stream: true` and `notify_pid:`. Handle completion, failure, and the other lifecycle messages emitted to the view. Show a form and rendered output, or link directly to a runnable example that provides both.
- [x] In the README, show the short run invocation and link to that example. In `docs/getting-started.md`, distinguish the agent loop with streamed events from `Nous.stream_text/3` for plain text and `Nous.run_stream/3` for consuming a stream without executing tools.
- [x] Exercise the published invocation from a task in `test/docs/quick_start_test.exs`. Follow the scripted two-turn pattern in `test/nous/agent_runner_streaming_with_tools_test.exs`. Assert the parent receives a tool result, a text delta, and completion with the final answer. Exercise a provider error and verify the documented UI leaves its busy state. The dispatcher in the Basic eval example is request-only, so use the streaming test seam here.
- [x] Run `mix test test/docs test/nous/agent_runner_streaming_with_tools_test.exs` and smoke-test the guide in a Phoenix app. Verify that a second submission starts with an empty partial answer and that lifecycle messages do not crash the view.

## 3. Show the regression and simplify discovery

- [x] Put an offline option beside the first tool example. Use the existing Basic task and the two commands in `docs/guides/evaluation.md`. Show what to look for in the trace and the comparison. Label the editable regression exercise as a repository-checkout exercise and point to `lib/nous/eval/examples/basic.ex`; an app consuming the Hex package can run the packaged baseline without editing its dependency.
- [x] In a disposable checkout, run the documented baseline (five cases, three samples each, seed 1). Compare the same agent, then change only the weather tool description to “Look up a city.” Repeat the comparison with the same dataset and defaults. Verify baseline and identical candidate exit 0 and the edited candidate exits 1 with broken weather cases. Restore the description and verify recovery. Run `mix test test/nous/eval/eval_examples_basic_test.exs`.
- [x] Reorder `README.md` around the outcome, install, first tool, streamed run, and offline check. Move the long feature catalog into the guide index. Update `docs/guides/README.md` and the extra-page groups in `mix.exs` together so GitHub and HexDocs teach the same order. Keep links for existing users and repair inbound links to moved README sections.
- [x] Run `mix docs --warnings-as-errors` and `mix test test/docs`. Open the generated landing page and follow the first-tool, LiveView, eval, and advanced-guide links from there.

## Release decision and adopter feedback

Invite five Elixir developers who have not used Nous to try the walkthrough. Give them a configured provider or a working local server for the live steps. Time setup separately. Ask them to show which tool ran, where the streamed answer appeared, and what the regression report says broke. Record the first point each person needs help.

**Proposed target** — Four of five complete those steps unaided within 20 minutes after setup. Treat this as a usability target for the walkthrough. Investigate repeated sticking points before expanding scope.

In parallel, ask existing adopters which public modules they rely on, what they use them for, and what a package move would cost. For Deep Research, record callers, dependency boundaries, migration effort, and whether someone will own a separate release. Use those findings to choose continued maintenance, a companion package with a migration path, or an example for new users. Keep the current package boundary when evidence is inconclusive.

### Verification record

The README tool and streaming invocations ran against a scripted model. A mounted Phoenix LiveView completed two submissions, reset its text and tool display between runs, and re-enabled the form after a provider failure. The CLI baseline and unchanged candidate exited 0. Changing only the description broke the Paris, Oslo, and Tokyo cases and exited 1. Restoring it returned exit 0.

The five-developer trial and adopter interviews are pending participant selection. Give each participant this prompt after setup: “Get the Tokyo forecast, show which tool supplied it, and make the offline comparison report a regression. Tell me what changed.” Record elapsed time, the first request for help, and whether they identified the broken cases. Ask current adopters which Nous modules they ship and what they would have to change if Deep Research moved.
