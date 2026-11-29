defmodule RecordFdb.EctoAdapter do
  @moduledoc """
  Native Ecto adapter for the record-fdb store (RFD milestone M-D).

  This is a **skeleton**: it wires up the `Ecto.Adapter`, `Ecto.Adapter.Schema`
  and `Ecto.Adapter.Queryable` behaviours with the correct callback signatures
  for Ecto `~> 3.12`, but defers the substantive work.

  There is no SQL and no PostgreSQL/CockroachDB wire. Ecto's query AST
  (`from`/`where`/`join`/`select`) is *already* a relational surface, so the
  adapter's job is to translate that AST into the store's composable typed
  relational algebra and ship it over the store's native HTTP/3 (QUIC) RPC —
  never a SQL string. All store state lives in FoundationDB; every operation is
  one strictly-serializable FDB transaction (see RFD: Record Layer pattern,
  Storage contract, Strong consistency).

  ## The real work (deferred)

  The load-bearing task is the **AST -> relational-algebra translation**:

    * `Ecto.Query.FromExpr` / joins  -> relation subspaces + index-driven scans,
    * `where` boolean expressions     -> selection / restriction predicates,
    * `select`                        -> projection,
    * `order_by` / `limit` / `offset` -> bounded cursor continuations
      (FDB's 5 s / 10 MB limit is honoured by resuming, never by a full scan),

  evaluated **demand-driven** (goal-directed, top-down from the query's bound
  constants through reverse indexes) rather than as a whole-relation fixpoint.
  That translation is intentionally not implemented here; the callbacks below
  build a plan term and hand it to `rpc_call/2`, which is the single seam to the
  native transport.
  """

  @behaviour Ecto.Adapter
  @behaviour Ecto.Adapter.Schema
  @behaviour Ecto.Adapter.Queryable

  @impl Ecto.Adapter
  defmacro __before_compile__(_env), do: quote(do: :ok)

  @impl Ecto.Adapter
  def ensure_all_started(_config, _type) do
    # Transport is pure Elixir over HTTP/3; nothing external to boot.
    {:ok, []}
  end

  @impl Ecto.Adapter
  def init(config) do
    # Threaded into every callback as `adapter_meta`: endpoint + logical-store
    # (FDB subspace) prefix.
    meta = %{
      endpoint: Keyword.get(config, :endpoint, "https://127.0.0.1:4790"),
      logical_store: Keyword.get(config, :logical_store, "default"),
      telemetry: Keyword.get(config, :telemetry, true)
    }

    child_spec =
      Supervisor.child_spec(
        {Agent, fn -> meta end},
        id: __MODULE__
      )

    {:ok, child_spec, meta}
  end

  @impl Ecto.Adapter
  def checkout(_adapter_meta, _config, function) do
    # RPC is connectionless from Ecto's view (each call is its own FDB txn), so
    # there is no pool lease to hold; just run the caller's work.
    function.()
  end

  @impl Ecto.Adapter
  def checked_out?(_adapter_meta), do: false

  @impl Ecto.Adapter
  def loaders(_primitive_type, type), do: [type]

  @impl Ecto.Adapter
  def dumpers(_primitive_type, type), do: [type]

  @impl Ecto.Adapter.Schema
  def autogenerate(:id), do: nil
  def autogenerate(:embed_id), do: Ecto.UUID.generate()
  def autogenerate(:binary_id), do: Ecto.UUID.generate()

  @impl Ecto.Adapter.Schema
  def insert(_adapter_meta, schema_meta, fields, _on_conflict, returning, _options) do
    plan = {:insert, schema_meta.source, fields, returning}
    _ = rpc_call(:mutate, plan)
    {:ok, []}
  end

  @impl Ecto.Adapter.Schema
  def insert_all(
        _adapter_meta,
        schema_meta,
        header,
        rows,
        _on_conflict,
        _returning,
        _placeholders,
        _options
      ) do
    plan = {:insert_all, schema_meta.source, header, rows}
    _ = rpc_call(:mutate, plan)
    {length(rows), nil}
  end

  @impl Ecto.Adapter.Schema
  def update(_adapter_meta, schema_meta, fields, filters, returning, _options) do
    plan = {:update, schema_meta.source, fields, filters, returning}
    _ = rpc_call(:mutate, plan)
    {:ok, []}
  end

  @impl Ecto.Adapter.Schema
  def delete(_adapter_meta, schema_meta, filters, returning, _options) do
    plan = {:delete, schema_meta.source, filters, returning}
    _ = rpc_call(:mutate, plan)
    {:ok, []}
  end

  @impl Ecto.Adapter.Queryable
  def prepare(operation, query) do
    # AST stays opaque; planning (AST -> relational algebra) happens in execute/5.
    {:nocache, {operation, query}}
  end

  @impl Ecto.Adapter.Queryable
  def execute(_adapter_meta, _query_meta, query_cache, params, _options) do
    plan = {:query, query_cache, params}
    _ = rpc_call(:query, plan)
    {0, []}
  end

  @impl Ecto.Adapter.Queryable
  def stream(_adapter_meta, _query_meta, query_cache, params, _options) do
    # A real stream pages the store's cursor continuations lazily.
    plan = {:stream, query_cache, params}
    _ = rpc_call(:query, plan)
    Stream.map([], & &1)
  end

  @doc """
  Single seam onto the store's native HTTP/3 (QUIC) RPC.

  Every schema mutation and every query funnels through here as a relational
  plan term (not SQL). The real implementation opens one QUIC stream per
  FoundationDB transaction and returns the store's typed result rows. It is a
  stub until the transport lands; calling it raises so no path silently
  pretends to have touched the store.
  """
  @spec rpc_call(atom(), term()) :: no_return()
  defp rpc_call(_kind, _plan) do
    raise RuntimeError,
          "RecordFdb.EctoAdapter.rpc_call/2 is not implemented: " <>
            "native HTTP/3 transport and AST -> relational-algebra translation are deferred (RFD M-D)"
  end
end
