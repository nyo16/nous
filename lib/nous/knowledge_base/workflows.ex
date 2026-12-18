defmodule Nous.KnowledgeBase.Workflows do
  @moduledoc """
  Pre-built workflow DAG pipelines for knowledge base operations.

  Provides ready-made workflows for:
  - **Ingest pipeline** — raw documents → compiled wiki entries
  - **Incremental update** — detect changes and recompile affected entries
  - **Health check** — audit the knowledge base for issues
  - **Output generation** — produce reports, summaries, or slides
  """

  alias Nous.Workflow
  alias Nous.KnowledgeBase.{Document, Entry, Link, HealthReport, Prompts}

  # ---------------------------------------------------------------------------
  # Ingest Pipeline
  # ---------------------------------------------------------------------------

  @doc """
  Builds an ingest pipeline workflow.

  Nodes: ingest_docs → extract_concepts → compile_entries → embed_entries → generate_links → persist

  ## Required input data

      %{
        documents: [%{title: "...", content: "...", doc_type: :markdown}],
        kb_config: %{store: ..., store_state: ..., kb_id: ...}
      }

  ## Options

    * `:compiler_model` - Model string for LLM steps (default: "openai:gpt-4o-mini")
    * `:embedding` - Embedding provider module
    * `:embedding_opts` - Embedding options
  """
  @spec build_ingest_pipeline(keyword()) :: Nous.Workflow.Graph.t()
  def build_ingest_pipeline(opts \\ []) do
    Workflow.new("kb_ingest", name: "Knowledge Base Ingest Pipeline")
    |> Workflow.add_node(:ingest_docs, :transform, %{
      transform_fn: &ingest_raw_documents/1
    })
    |> Workflow.add_node(:extract_concepts, :agent_step, %{
      result_key: :extract_concepts,
      agent: compiler_agent(opts),
      prompt: fn state ->
        Prompts.extraction_prompt(state.data.documents_parsed)
      end
    })
    |> Workflow.add_node(:compile_entries, :agent_step, %{
      result_key: :compile_entries,
      agent: compiler_agent(opts),
      prompt: fn state ->
        concepts = parse_json_output(state.data.extract_concepts)
        Prompts.compilation_prompt(state.data.documents_parsed, concepts)
      end
    })
    |> Workflow.add_node(:embed_entries, :transform, %{
      transform_fn: embed_entries_fn(opts)
    })
    |> Workflow.add_node(:generate_links, :agent_step, %{
      result_key: :generate_links,
      agent: compiler_agent(opts),
      prompt: fn state -> Prompts.linking_prompt(state.data.compiled_entries) end
    })
    |> Workflow.add_node(:persist, :transform, %{
      transform_fn: &persist_to_store/1
    })
    |> Workflow.chain([
      :ingest_docs,
      :extract_concepts,
      :compile_entries,
      :embed_entries,
      :generate_links,
      :persist
    ])
  end

  # ---------------------------------------------------------------------------
  # Incremental Update Pipeline
  # ---------------------------------------------------------------------------

  @doc """
  Builds an incremental update pipeline.

  Detects changed documents and recompiles only affected entries.

  ## Required input data

      %{
        documents: [%{title: "...", content: "..."}],
        kb_config: %{store: ..., store_state: ..., kb_id: ...}
      }
  """
  @spec build_incremental_pipeline(keyword()) :: Nous.Workflow.Graph.t()
  def build_incremental_pipeline(opts \\ []) do
    Workflow.new("kb_incremental", name: "KB Incremental Update")
    |> Workflow.add_node(:detect_changes, :transform, %{
      transform_fn: &detect_changed_documents/1
    })
    |> Workflow.add_node(:has_changes, :branch)
    |> Workflow.add_node(:recompile, :agent_step, %{
      result_key: :compile_entries,
      agent: compiler_agent(opts),
      prompt: fn state -> Prompts.compilation_prompt(state.data.changed_documents, []) end
    })
    |> Workflow.add_node(:embed_entries, :transform, %{
      transform_fn: embed_entries_fn(opts)
    })
    |> Workflow.add_node(:persist_changes, :transform, %{
      transform_fn: &persist_to_store/1
    })
    |> Workflow.connect(:detect_changes, :has_changes)
    |> Workflow.connect(:has_changes, :recompile, condition: &(&1.data.changed_documents != []))
    |> Workflow.connect(:has_changes, :persist_changes, default: true)
    |> Workflow.chain([:recompile, :embed_entries, :persist_changes])
  end

  # ---------------------------------------------------------------------------
  # Health Check Pipeline
  # ---------------------------------------------------------------------------

  @doc """
  Builds a health check pipeline.

  ## Required input data

      %{kb_config: %{store: ..., store_state: ..., kb_id: ...}}
  """
  @spec build_health_check_pipeline(keyword()) :: Nous.Workflow.Graph.t()
  def build_health_check_pipeline(opts \\ []) do
    Workflow.new("kb_health_check", name: "KB Health Check")
    |> Workflow.add_node(:gather_stats, :transform, %{
      transform_fn: &gather_kb_statistics/1
    })
    |> Workflow.add_node(:audit_entries, :agent_step, %{
      result_key: :audit_entries,
      agent: compiler_agent(opts),
      prompt: fn state ->
        Prompts.audit_prompt(state.data.stats, state.data.entry_summaries)
      end
    })
    |> Workflow.add_node(:build_report, :transform, %{
      transform_fn: &build_health_report/1
    })
    |> Workflow.chain([:gather_stats, :audit_entries, :build_report])
  end

  # ---------------------------------------------------------------------------
  # Output Generation Pipeline
  # ---------------------------------------------------------------------------

  @doc """
  Builds an output generation pipeline.

  ## Required input data

      %{
        topic: "...",
        output_type: :report | :summary | :slides,
        kb_config: %{store: ..., store_state: ..., kb_id: ...}
      }
  """
  @spec build_output_pipeline(keyword()) :: Nous.Workflow.Graph.t()
  def build_output_pipeline(opts \\ []) do
    Workflow.new("kb_output", name: "KB Output Generation")
    |> Workflow.add_node(:select_entries, :transform, %{
      transform_fn: &select_relevant_entries/1
    })
    |> Workflow.add_node(:generate_output, :agent_step, %{
      result_key: :generate_output,
      agent: compiler_agent(opts),
      prompt: fn state ->
        Prompts.output_prompt(
          state.data.topic,
          state.data.selected_entries,
          state.data.output_type
        )
      end
    })
    |> Workflow.chain([:select_entries, :generate_output])
  end

  # ---------------------------------------------------------------------------
  # Transform functions
  # ---------------------------------------------------------------------------

  defp ingest_raw_documents(data) do
    documents = Enum.map(data.documents, &parse_document(&1, data.kb_config[:kb_id]))
    Map.put(data, :documents_parsed, documents)
  end

  defp parse_document(raw, kb_id, checksum \\ nil) do
    Document.new(%{
      title: raw[:title] || raw["title"],
      content: raw[:content] || raw["content"],
      doc_type: raw[:doc_type] || raw["doc_type"] || :markdown,
      source_url: raw[:source_url] || raw["source_url"],
      kb_id: kb_id,
      checksum: checksum
    })
  end

  defp detect_changed_documents(data) do
    config = data.kb_config
    store_mod = config[:store]
    store_state = config[:store_state]

    {:ok, existing_docs} = store_mod.list_documents(store_state, kb_id: config[:kb_id])
    existing_checksums = MapSet.new(existing_docs, & &1.checksum)

    changed =
      for raw <- data.documents,
          checksum = Document.compute_checksum(raw[:content] || raw["content"]),
          not MapSet.member?(existing_checksums, checksum) do
        parse_document(raw, config[:kb_id], checksum)
      end

    Map.put(data, :changed_documents, changed)
  end

  defp gather_kb_statistics(data) do
    config = data.kb_config
    store_mod = config[:store]
    store_state = config[:store_state]
    kb_id = config[:kb_id]
    opts = if kb_id, do: [kb_id: kb_id], else: []

    {:ok, entries} = store_mod.list_entries(store_state, opts)
    {:ok, docs} = store_mod.list_documents(store_state, opts)

    # Outgoing links per entry, counting only links with both ends in this
    # knowledge base (a shared store holds other kb_ids; #97).
    link_counts =
      store_mod
      |> Nous.KnowledgeBase.LinkScope.endpoints(store_state, entries)
      |> Enum.frequencies_by(fn {from, _to} -> from end)

    stats = %{
      total_entries: length(entries),
      total_links: link_counts |> Map.values() |> Enum.sum(),
      total_documents: length(docs)
    }

    entry_summaries =
      Enum.map(entries, fn entry ->
        %{
          slug: entry.slug,
          title: entry.title,
          entry_type: entry.entry_type,
          confidence: entry.confidence,
          link_count: Map.get(link_counts, entry.id, 0)
        }
      end)

    Map.merge(data, %{stats: stats, entry_summaries: entry_summaries})
  end

  defp build_health_report(data) do
    issues = parse_json_output(data.audit_entries)
    stats = data.stats

    report =
      HealthReport.new(%{
        kb_id: data.kb_config[:kb_id],
        total_entries: stats.total_entries,
        total_links: stats.total_links,
        total_documents: stats.total_documents,
        issues:
          Enum.map(issues, fn issue ->
            %{
              type: issue_type(issue["type"]),
              entry_id: issue["entry_id"],
              description: issue["description"] || "",
              severity: issue_severity(issue["severity"]),
              suggested_action: issue["suggested_action"] || ""
            }
          end)
      })

    Map.put(data, :health_report, report)
  end

  # `issue["type"]` / `issue["severity"]` come from LLM-authored JSON. A
  # literal allow-list (the vocabulary the audit prompt declares, mirrored by
  # `Nous.KnowledgeBase.HealthReport`'s types) is the only safe decoding: the
  # previous `String.to_existing_atom/1` raised on an unknown word and, worse,
  # accepted ANY atom the VM happened to have — `"self"`, `"nil"`, a module
  # name — as an issue type. Unknown values fall back to the conservative
  # default rather than being rescued into a foreign atom.
  defp issue_type("stale"), do: :stale
  defp issue_type("inconsistent"), do: :inconsistent
  defp issue_type("orphan"), do: :orphan
  defp issue_type("gap"), do: :gap
  defp issue_type("low_confidence"), do: :low_confidence
  defp issue_type("duplicate"), do: :duplicate
  defp issue_type(_other), do: :gap

  defp issue_severity("low"), do: :low
  defp issue_severity("medium"), do: :medium
  defp issue_severity("high"), do: :high
  defp issue_severity(_other), do: :low

  defp select_relevant_entries(data) do
    config = data.kb_config
    store_mod = config[:store]
    store_state = config[:store_state]
    topic = data.topic
    limit = data[:limit] || 10

    {:ok, results} =
      store_mod.search_entries(store_state, topic, limit: limit, kb_id: config[:kb_id])

    entries = Enum.map(results, fn {entry, _score} -> entry end)
    Map.put(data, :selected_entries, entries)
  end

  defp embed_entries_fn(opts) do
    embedding = opts[:embedding]
    embedding_opts = opts[:embedding_opts] || []

    fn data ->
      entries = parse_entries_from_output(data.compile_entries)

      if embedding do
        texts = Enum.map(entries, & &1.content)

        embedded =
          case Nous.Memory.Embedding.embed_batch(embedding, texts, embedding_opts) do
            {:ok, vectors} when length(vectors) == length(entries) ->
              Enum.zip_with(entries, vectors, fn entry, emb -> %{entry | embedding: emb} end)

            _error_or_mismatch ->
              # `{:error, _}` — or a buggy provider returning the wrong number
              # of vectors, which zip_with would otherwise silently drop
              # entries over. Fail-open per entry, matching the previous
              # per-entry loop: a failed embed leaves that entry unembedded
              # but keeps the rest.
              Enum.map(entries, fn entry ->
                case Nous.Memory.Embedding.embed(embedding, entry.content, embedding_opts) do
                  {:ok, emb} -> %{entry | embedding: emb}
                  {:error, _} -> entry
                end
              end)
          end

        Map.put(data, :compiled_entries, embedded)
      else
        Map.put(data, :compiled_entries, entries)
      end
    end
  end

  defp persist_to_store(data) do
    config = data.kb_config
    store_mod = config[:store]
    store_state = config[:store_state]
    kb_id = config[:kb_id]

    {entries, store_state} =
      Enum.map_reduce(data[:compiled_entries] || [], store_state, fn entry, acc ->
        entry = reuse_identity(store_mod, acc, %{entry | kb_id: kb_id})
        {:ok, next} = store_mod.store_entry(acc, entry)
        {entry, next}
      end)

    # Persist links
    links_output = data[:generate_links]
    links = parse_links_from_output(links_output, entries, kb_id)

    store_state =
      Enum.reduce(links, store_state, fn link, acc ->
        {:ok, next} = store_mod.store_link(acc, link)
        next
      end)

    # Persist documents
    docs = data[:changed_documents] || data.documents_parsed

    store_state =
      Enum.reduce(docs, store_state, fn doc, acc ->
        compiled_doc = %{doc | status: :compiled}

        {:ok, next} = store_mod.store_document(acc, compiled_doc)
        next
      end)

    updated_config = Map.put(config, :store_state, store_state)
    Map.merge(data, %{kb_config: updated_config, compiled_entries: entries})
  end

  # Recompiling a slug must not orphan links pointing at its existing entry.
  defp reuse_identity(store, state, %{slug: slug, kb_id: kb_id} = entry) do
    existing =
      if function_exported?(store, :fetch_entry_by_slug, 3),
        do: store.fetch_entry_by_slug(state, slug, kb_id: kb_id),
        else: store.fetch_entry_by_slug(state, slug)

    case existing do
      {:ok, %{kb_id: ^kb_id} = old} -> %{entry | id: old.id, created_at: old.created_at}
      _ -> entry
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp compiler_agent(opts) do
    model = opts[:compiler_model] || "openai:gpt-4o-mini"

    Nous.Agent.new(model,
      instructions: "You are a knowledge base curator. Output valid JSON only."
    )
  end

  defp parse_json_output(text) when is_binary(text) do
    cleaned =
      text
      |> String.trim()
      |> String.replace(~r/^```(?:json)?\s*/m, "")
      |> String.replace(~r/\s*```$/m, "")
      |> String.trim()

    case JSON.decode(cleaned) do
      {:ok, parsed} when is_list(parsed) -> parsed
      _ -> []
    end
  end

  defp parse_json_output(_), do: []

  defp parse_entries_from_output(text) when is_binary(text) do
    parse_json_output(text)
    |> Enum.map(fn raw ->
      Entry.new(%{
        title: raw["title"] || "Untitled",
        slug: raw["slug"],
        content: raw["content"] || "",
        summary: raw["summary"],
        concepts: raw["concepts"] || [],
        tags: raw["tags"] || [],
        entry_type: parse_entry_type(raw["entry_type"]),
        confidence: raw["confidence"] || 0.5
      })
    end)
  end

  defp parse_entries_from_output(_), do: []

  defp parse_links_from_output(text, entries, kb_id) when is_binary(text) do
    slug_to_id = Map.new(entries, fn e -> {e.slug, e.id} end)

    parse_json_output(text)
    |> Enum.map(fn raw ->
      from_id = slug_to_id[raw["from_slug"]]
      to_id = slug_to_id[raw["to_slug"]]

      if from_id && to_id do
        Link.new(%{
          from_entry_id: from_id,
          to_entry_id: to_id,
          link_type: parse_link_type(raw["link_type"]),
          label: raw["label"],
          kb_id: kb_id
        })
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp parse_links_from_output(_, _, _), do: []

  defp parse_entry_type("article"), do: :article
  defp parse_entry_type("concept"), do: :concept
  defp parse_entry_type("summary"), do: :summary
  defp parse_entry_type("index"), do: :index
  defp parse_entry_type("glossary"), do: :glossary
  defp parse_entry_type(_), do: :article

  defp parse_link_type("backlink"), do: :backlink
  defp parse_link_type("cross_reference"), do: :cross_reference
  defp parse_link_type("concept"), do: :concept
  defp parse_link_type("see_also"), do: :see_also
  defp parse_link_type("parent_child"), do: :parent_child
  defp parse_link_type(_), do: :cross_reference
end
