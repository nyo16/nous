defmodule Nous.KnowledgeBaseTest do
  use ExUnit.Case, async: true

  alias Nous.{Agent, KnowledgeBase}
  alias Nous.Agents.KnowledgeBaseAgent
  alias Nous.KnowledgeBase.{Document, Entry, Prompts}
  alias Nous.KnowledgeBase.Store.ETS
  alias Nous.Test.ScriptedDispatcher, as: Script

  @moduletag :capture_log
  @document %{title: "OTP guide", content: "A supervisor restarts workers."}

  setup do
    {:ok, store} = ETS.init([])
    config = %{store: ETS, store_state: store, kb_id: "guide"}
    %{store: store, config: config}
  end

  test "compilation feeds concepts into entries, then persists searchable entries and links", %{
    config: config,
    store: store
  } do
    Script.install(fn messages ->
      prompt = Script.user_text(messages)

      cond do
        prompt =~ "extract key concepts" ->
          assert prompt =~ @document.content
          JSON.encode!([%{title: "Supervision", summary: "Restart strategies"}])

        prompt =~ "Planned Entries" ->
          assert prompt =~ "Supervision: Restart strategies"

          JSON.encode!([
            %{title: "Supervision", content: "Restarts [[workers]]", tags: ["otp"]},
            %{title: "Workers", content: "Child processes", entry_type: "concept"}
          ])

        prompt =~ "meaningful relationships" ->
          assert prompt =~ "[[supervision]] Supervision: Restarts [[workers]]"
          assert prompt =~ "[[workers]] Workers: Child processes"
          JSON.encode!([%{from_slug: "supervision", to_slug: "workers", link_type: "concept"}])
      end
    end)

    assert {:ok, state} = KnowledgeBase.ingest([@document], kb_config: config)
    assert state.data.kb_config.store_state == store

    assert {:ok, [%{status: :compiled}]} =
             KnowledgeBase.list_documents(ETS, store, kb_id: "guide")

    assert {:ok, []} = KnowledgeBase.list_entries(ETS, store, kb_id: "other")
    assert {:ok, [source]} = KnowledgeBase.list_entries(ETS, store, tags: ["otp"])
    assert {:ok, [{^source, 1.0}]} = KnowledgeBase.search(ETS, store, "Supervision", limit: 1)
    assert {:ok, target} = KnowledgeBase.get_entry(ETS, store, "workers")
    assert {:ok, ^target} = KnowledgeBase.get_entry(ETS, store, target.id)
    assert {:error, :not_found} = KnowledgeBase.get_entry(ETS, store, "missing")
    assert {:ok, [link]} = KnowledgeBase.backlinks(ETS, store, target.id)
    assert link.from_entry_id == source.id
    assert link.link_type == :concept
    assert {:ok, [^target]} = KnowledgeBase.related_entries(ETS, store, source.id)
  end

  test "incremental compilation excludes known documents and preserves the entry identity", %{
    config: config,
    store: store
  } do
    original = Entry.new(%{kb_id: "guide", title: "OTP", content: "Old"})
    other = Entry.new(%{kb_id: "other", title: "OTP", content: "Unrelated"})
    ETS.store_entry(store, original)
    ETS.store_entry(store, other)
    ETS.store_document(store, Document.new(Map.put(@document, :kb_id, "guide")))
    docs = [@document, %{"title" => "Update", "content" => "New supervision policy"}]

    Script.install(fn messages ->
      prompt = Script.user_text(messages)
      assert prompt =~ "New supervision policy"
      refute prompt =~ @document.content
      JSON.encode!([%{title: "OTP", content: "Revised"}])
    end)

    assert {:ok, _} = KnowledgeBase.incremental_update(docs, kb_config: config)
    assert {:ok, [updated]} = KnowledgeBase.list_entries(ETS, store, kb_id: "guide")
    assert updated.id == original.id
    assert updated.content == "Revised"
    assert {:ok, [^other]} = KnowledgeBase.list_entries(ETS, store, kb_id: "other")

    Script.install([])
    assert {:ok, unchanged} = KnowledgeBase.incremental_update(docs, kb_config: config)
    assert unchanged.data.changed_documents == []
    assert {:ok, documents} = KnowledgeBase.list_documents(ETS, store, kb_id: "guide")
    assert Enum.sort(Enum.map(documents, & &1.title)) == ["OTP guide", "Update"]
  end

  test "failed compilation does not mark documents compiled or publish entries", %{
    config: config,
    store: store
  } do
    {:error, reason} = failure = Script.model_error("compiler unavailable")
    Script.install(["[]", failure])

    assert {:error, {"compile_entries", ^reason}} =
             KnowledgeBase.ingest([@document], kb_config: config)

    assert {:ok, []} = KnowledgeBase.list_documents(ETS, store)
    assert {:ok, []} = KnowledgeBase.list_entries(ETS, store)
  end

  test "the audit and output model receive only the configured namespace", %{
    config: config,
    store: store
  } do
    ETS.store_entry(store, Entry.new(%{kb_id: "guide", title: "OTP", content: "Supervisors"}))
    ETS.store_entry(store, Entry.new(%{kb_id: "other", title: "OTP", content: "Private"}))

    Script.install(fn messages ->
      prompt = Script.user_text(messages)
      refute prompt =~ "Private"

      if prompt =~ "auditor" do
        assert prompt =~ "Total entries: 1"
        assert prompt =~ "[[otp]] OTP"
        JSON.encode!([%{type: "orphan", entry_id: "otp", severity: "medium"}])
      else
        assert prompt =~ "Supervisors"
        assert prompt =~ "Marp"
        "# OTP\n---\nSupervisors"
      end
    end)

    assert {:ok, audit} = KnowledgeBase.health_check(kb_config: config)

    assert [%{type: :orphan, entry_id: "otp", severity: :medium}] =
             audit.data.health_report.issues

    assert {:ok, slides} = KnowledgeBase.generate(:slides, kb_config: config, topic: "OTP")
    assert slides.data.generate_output == "# OTP\n---\nSupervisors"
  end

  test "extraction bounds each source independently; compilation retains its full text" do
    first = Document.new(%{title: "Long", content: String.duplicate("ø", 3000) <> "tail"})
    next = Document.new(%{title: "Short", content: "Useful fact"})
    prompt = Prompts.extraction_prompt([first, next])
    refute prompt =~ "tail"
    assert prompt =~ "Document 2: Short\nUseful fact"
    assert Prompts.compilation_prompt([first], []) =~ "tail"
    assert Prompts.output_prompt("OTP", [], :report) =~ "Executive summary"
    assert Prompts.output_prompt("OTP", [], :summary) =~ "bullet list"
  end

  test "the curator reads stored sources and tracks reasoning tools in call order", %{
    config: config,
    store: store
  } do
    ETS.store_entry(store, Entry.new(%{kb_id: "guide", title: "OTP", content: "Supervisors"}))

    Script.install([
      {:tool_calls, [{"kb_read", %{"slug_or_id" => "otp"}}]},
      {:tool_calls,
       [
         {"kb_verify_entry",
          %{"entry_slug" => "otp", "verification_notes" => "Matches", "confidence" => 0.9}},
         {"kb_summarize_topic",
          %{"topic" => "OTP", "entry_slugs" => ["otp"], "summary" => "Supervisors"}}
       ]},
      "Supervisors [[otp]]"
    ])

    assert {:ok, result} = Agent.run(curator(), "Verify OTP", deps: %{kb_config: config})
    assert result.output == "Supervisors [[otp]]"

    assert Enum.map(result.deps.kb_operations, & &1.tool) ==
             ~w(kb_read kb_verify_entry kb_summarize_topic)

    assert [
             %{"content" => "Supervisors"},
             %{"status" => "verified", "confidence" => 0.9},
             %{"status" => "summarized", "entries_consulted" => ["otp"]}
           ] = Enum.map(Script.tool_results(result.all_messages), &JSON.decode!/1)
  end

  test "a missing entry is reported to the curator before a provider failure", %{config: config} do
    failure = Script.model_error("curator unavailable")

    Script.install(fn messages ->
      case Script.tool_results(messages) do
        [] ->
          assert Script.system_text(messages) =~ "Check sources"
          {:tool_calls, [{"kb_read", %{"slug_or_id" => "missing"}}]}

        [observation] ->
          assert JSON.decode!(observation)["status"] == "not_found"
          failure
      end
    end)

    assert Agent.run(curator(), "Verify missing", deps: %{kb_config: config}) == failure
  end

  defp curator do
    Agent.new("openai:scripted",
      behaviour_module: KnowledgeBaseAgent,
      plugins: [Nous.Plugins.KnowledgeBase],
      instructions: "Check sources"
    )
  end
end
