defmodule PhoenixKitProjects.QueryCounter do
  @moduledoc """
  Counts the SQL statements the test repo runs inside a function, through
  the repo's telemetry event — the number every N+1 hides. Ecto preloads
  are statements too, so "one read" is rarely one statement; assert what
  matters: that the count does NOT grow with the size of the input.

      {result, n} = QueryCounter.count(fn -> Projects.gates(project) end)
  """

  @event [:phoenix_kit_projects, :test, :repo, :query]

  @spec count((-> result)) :: {result, non_neg_integer()} when result: term()
  def count(fun) when is_function(fun, 0) do
    handler = "query-counter-#{System.unique_integer([:positive])}"
    parent = self()

    :ok =
      :telemetry.attach(
        handler,
        @event,
        fn _event, _measurements, _meta, _config -> send(parent, {:query_counted, handler}) end,
        nil
      )

    try do
      result = fun.()
      {result, drain(handler, 0)}
    after
      :telemetry.detach(handler)
    end
  end

  @doc """
  The SQL text of every statement the test repo runs inside `fun`, in order:
  for asserting WHAT was read (a table was not touched), not how often.
  """
  @spec statements((-> any())) :: [String.t()]
  def statements(fun) when is_function(fun, 0) do
    handler = "query-statements-#{System.unique_integer([:positive])}"
    parent = self()

    :ok =
      :telemetry.attach(
        handler,
        @event,
        fn _event, _measurements, meta, _config ->
          send(parent, {:statement, handler, meta.query})
        end,
        nil
      )

    try do
      fun.()
      drain_statements(handler, [])
    after
      :telemetry.detach(handler)
    end
  end

  @doc """
  Runs `act` once, right after the first statement inside `fun` whose SQL has
  `part`: something another person does between a read and the write that
  follows it.
  """
  @spec between(String.t(), (-> any()), (-> result)) :: result when result: term()
  def between(part, act, fun) when is_function(act, 0) and is_function(fun, 0) do
    handler = "query-between-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        @event,
        fn _event, _measurements, meta, _config ->
          if meta.query =~ part do
            :telemetry.detach(handler)
            act.()
          end
        end,
        nil
      )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end
  end

  defp drain_statements(handler, acc) do
    receive do
      {:statement, ^handler, query} -> drain_statements(handler, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp drain(handler, n) do
    receive do
      {:query_counted, ^handler} -> drain(handler, n + 1)
    after
      0 -> n
    end
  end
end
