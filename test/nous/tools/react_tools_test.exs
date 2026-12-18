defmodule Nous.Tools.ReActToolsTest do
  use ExUnit.Case, async: true

  alias Nous.RunContext
  alias Nous.Tools.ReActTools

  @moduletag :capture_log

  test "plans and observations retain older records, newest first" do
    ctx = RunContext.new(%{plans: [%{task: "first"}], notes: [%{content: "old"}]})
    plan = ReActTools.plan(ctx, %{"problem" => "second"})
    note = ReActTools.note(ctx, %{"content" => "new"})
    assert [%{task: "second"}, %{task: "first"}] = plan.__update_context__.plans
    assert [%{content: "new"}, %{content: "old"}] = note.__update_context__.notes
  end

  test "case-insensitive partial completion chooses the first match and reports progress" do
    ctx = RunContext.new(%{})
    assert %{todos: []} = ReActTools.list_todos(ctx)
    first = ReActTools.add_todo(ctx, %{"item" => "Read logs", "priority" => "high"})
    ctx = RunContext.new(first.__update_context__)
    second = ReActTools.add_todo(ctx, %{"task" => "Archive logs", "priority" => "low"})
    ctx = RunContext.new(second.__update_context__)
    done = ReActTools.complete_todo(ctx, %{"item" => "LOGS"})
    assert done.completed_id == first.todo_id
    ctx = RunContext.new(done.__update_context__)
    result = ReActTools.list_todos(ctx)
    assert result.stats == %{total: 2, pending: 1, completed: 1}
    assert [%{item: "Read logs", status: :completed}, %{status: :pending}] = result.todos
    assert result.message =~ "Archive logs"
    assert result.message =~ "1/2"
    assert %{stats: %{completed: 2}} = ReActTools.complete_todo(ctx, %{"id" => second.todo_id})

    answer = ReActTools.final_answer(ctx, %{"answer" => "Partially done"})
    assert %{todos_completed: 1, todos_pending: 1} = answer.metadata
  end

  test "unmatched completions leave the todo list unchanged" do
    ctx = RunContext.new(%{todos: [%{id: 1, item: "Read", status: :pending}]})

    for args <- [%{}, %{"id" => 2}, %{"item" => "Write"}] do
      assert %{success: false, __update_context__: updates} = ReActTools.complete_todo(ctx, args)
      refute Map.has_key?(updates, :todos)
    end
  end

  test "malformed observations and answers tell the model which parameter to supply" do
    assert {:error, note} = ReActTools.note(RunContext.new(%{}), %{})
    assert note =~ "`content`"
    assert {:error, final} = ReActTools.final_answer(RunContext.new(%{}), %{})
    assert final =~ "`answer`"
  end
end
