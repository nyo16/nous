defmodule Nous.KnowledgeBase.Store.ETSConformanceTest do
  use Nous.KnowledgeBase.Store.Conformance, store: Nous.KnowledgeBase.Store.ETS
end

defmodule Nous.KnowledgeBase.Store.ETSTest do
  use ExUnit.Case, async: true

  alias Nous.KnowledgeBase.{Entry, Link}
  alias Nous.KnowledgeBase.Store.ETS

  setup do
    {:ok, state} = ETS.init([])
    %{state: state}
  end

  # ---------------------------------------------------------------------------
  # Init
  # ---------------------------------------------------------------------------

  describe "init/1" do
    test "creates tables for documents, entries, links and slugs" do
      {:ok, state} = ETS.init([])
      assert is_reference(state.documents)
      assert is_reference(state.entries)
      assert is_reference(state.links)
      assert is_reference(state.slugs)

      # A KB session is read-dominated, so every table opts into
      # read_concurrency (and none into write_concurrency).
      for table <- [state.documents, state.entries, state.links, state.slugs] do
        assert :ets.info(table, :read_concurrency) == true
        assert :ets.info(table, :write_concurrency) == false
      end
    end
  end

  describe "search_entries/3" do
    test "weighted ties and uncached entries retain their full contents", %{state: state} do
      for i <- 1..45 do
        entry =
          Entry.new(%{
            id: "article-#{i}",
            kb_id: "wiki",
            title: if(rem(i, 2) == 0, do: "ELIXIR", else: "Eli"),
            content: if(rem(i, 3) == 0, do: "elixir", else: "Elixir and OTP"),
            metadata: %{index: i}
          })

        {:ok, _} = ETS.store_entry(state, %{entry | title_down: nil, content_down: nil})
      end

      {:ok, entries} = ETS.list_entries(state, kb_id: "wiki")

      expected =
        entries
        |> Enum.map(fn entry ->
          title = String.jaro_distance("elixir", String.downcase(entry.title))
          content = String.jaro_distance("elixir", String.downcase(entry.content))
          {entry, min(1.0, max(1.2 * title, content))}
        end)
        |> Enum.sort_by(&elem(&1, 1), :desc)
        |> Enum.take(12)

      assert {:ok, ^expected} = ETS.search_entries(state, "ELIXIR", kb_id: "wiki", limit: 12)
      assert {:ok, []} = ETS.search_entries(state, "ELIXIR", min_score: 1.0)
    end
  end

  # The link queries push their predicate into an ETS match spec instead of
  # copying the whole links table out. These pin the behaviour that pushdown
  # has to preserve: only matching rows, unaffected by unrelated traffic.
  describe "link queries with unrelated links in the table" do
    setup %{state: state} do
      for i <- 1..200 do
        ETS.store_link(state, Link.new(%{from_entry_id: "noise-#{i}", to_entry_id: "noise-x"}))
      end

      ETS.store_link(state, Link.new(%{from_entry_id: "hub", to_entry_id: "spoke-1"}))
      ETS.store_link(state, Link.new(%{from_entry_id: "hub", to_entry_id: "spoke-2"}))
      ETS.store_link(state, Link.new(%{from_entry_id: "spoke-3", to_entry_id: "hub"}))

      %{state: state}
    end

    test "outlinks returns only the source's own links", %{state: state} do
      {:ok, links} = ETS.outlinks(state, "hub")

      assert length(links) == 2
      assert Enum.map(links, & &1.to_entry_id) |> Enum.sort() == ["spoke-1", "spoke-2"]
      assert Enum.all?(links, &(&1.from_entry_id == "hub"))
    end

    test "backlinks returns only the target's own links", %{state: state} do
      {:ok, links} = ETS.backlinks(state, "hub")

      assert length(links) == 1
      assert hd(links).from_entry_id == "spoke-3"
    end

    test "outlinks and backlinks are empty for an unknown id", %{state: state} do
      assert {:ok, []} = ETS.outlinks(state, "nobody")
      assert {:ok, []} = ETS.backlinks(state, "nobody")
    end
  end

  describe "related_entries/3 with dangling links" do
    setup %{state: state} do
      ETS.store_entry(state, Entry.new(%{title: "Source", content: "s", id: "source"}))

      # Six neighbours, only three of which were ever stored as entries.
      live = ["t2", "t4", "t6"]

      for i <- 1..6 do
        id = "t#{i}"
        if id in live, do: ETS.store_entry(state, Entry.new(%{title: id, content: id, id: id}))
        ETS.store_link(state, Link.new(%{from_entry_id: "source", to_entry_id: id}))
      end

      %{state: state, live: live}
    end

    test "fills the limit from live entries, skipping dangling ids", ctx do
      {:ok, related} = ETS.related_entries(ctx.state, "source", limit: 2)

      # Taking the limit before fetching would return fewer than 2 whenever a
      # dangling id landed in the first two slots.
      assert length(related) == 2
      assert Enum.all?(related, &(&1.id in ctx.live))
    end

    test "returns every live neighbour when the limit exceeds them", ctx do
      {:ok, related} = ETS.related_entries(ctx.state, "source", limit: 10)

      assert Enum.map(related, & &1.id) |> Enum.sort() == ctx.live
    end
  end

  describe "related_entries/3 edge cases" do
    test "counts a self-link once and returns the entry itself", %{state: state} do
      ETS.store_entry(state, Entry.new(%{title: "Loop", content: "l", id: "loop"}))
      ETS.store_link(state, Link.new(%{from_entry_id: "loop", to_entry_id: "loop"}))

      {:ok, related} = ETS.related_entries(state, "loop", [])
      assert Enum.map(related, & &1.id) == ["loop"]
    end

    test "deduplicates entries linked in both directions", %{state: state} do
      ETS.store_entry(state, Entry.new(%{title: "A", content: "a", id: "a"}))
      ETS.store_entry(state, Entry.new(%{title: "B", content: "b", id: "b"}))
      ETS.store_link(state, Link.new(%{from_entry_id: "a", to_entry_id: "b"}))
      ETS.store_link(state, Link.new(%{from_entry_id: "b", to_entry_id: "a"}))

      {:ok, related} = ETS.related_entries(state, "a", [])
      assert Enum.map(related, & &1.id) == ["b"]
    end
  end
end
