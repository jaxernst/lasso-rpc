defmodule Lasso.Test.Harness.Chain do
  @moduledoc """
  A fixture chain that makes a block every 200 ms from a test's start, with the reads and
  probes the head-cadence harness tests make against it.
  """
  import ExUnit.Assertions
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @genesis 10_000
  @block_ms 200

  def start, do: System.monotonic_time(:millisecond)

  def genesis, do: @genesis

  @doc "The chain's newest block."
  def head(started), do: @genesis + div(System.monotonic_time(:millisecond) - started, @block_ms)

  @doc """
  Scripts a fleet to report `reported.()` as its head and to serve every block up to
  `have.()`, answering null above it.
  """
  def serve(fleet, reported, have) do
    answer = fn _request -> {:answer, hex(reported.())} end
    Fleet.script(fleet, "eth_blockNumber", [], {:respond, answer})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, have.())})
  end

  @doc """
  Waits until the head decision explains its order with a measured cadence. A read of a block
  far above the chain's head is beyond every observed upstream's credit, so head suitability
  reorders the routes and explains why with the cadence it credited. Probes repeat, a second
  apart. The routes that answer them gain latency evidence, so they draw no stale-route hedge
  during the reads that follow.
  """
  def measured!(tenant, started, timeout) do
    Settle.await(
      "the head polls measure the chain's cadence",
      fn ->
        sources = cadence(tenant, started)

        if "measured" in sources do
          {:ok, :measured}
        else
          Process.sleep(1_000)
          sources
        end
      end,
      timeout
    )
  end

  @doc "The cadence sources the head decision for a probe above the chain's head reports."
  def cadence(tenant, started) do
    meta = %{rpc_url: Tenant.credentials(tenant).rpc_url <> "?include_meta=body"}
    response = Rpc.call(meta, "eth_getBlockByNumber", [hex(head(started) + 100_000), false])
    sources(response.body["lasso_meta"])
  end

  @doc """
  Reads the next block by number half a block after it appears, asserts the answer is that
  block, and returns the fleets the read reached, one entry per send.
  """
  def read_next!(tenant, fleets, started) do
    height = next_block(started)
    params = [hex(height), false]

    {response, sent} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBlockByNumber", params) end,
        fleets,
        %{method: "eth_getBlockByNumber", params: params}
      )

    assert response.status == 200
    assert get_in(response.body, ["result", "number"]) == hex(height), inspect(response.body)
    names = Enum.map(sent, & &1.fleet)
    assert names != [], "block #{height} reached no upstream"
    {height, names}
  end

  def hex(height), do: "0x" <> String.downcase(Integer.to_string(height, 16))

  defp sources(%{"cadence" => %{"source" => source}} = meta),
    do: [source | sources(Map.delete(meta, "cadence"))]

  defp sources(meta) when is_map(meta), do: Enum.flat_map(Map.values(meta), &sources/1)
  defp sources(meta) when is_list(meta), do: Enum.flat_map(meta, &sources/1)
  defp sources(_value), do: []

  defp next_block(started) do
    elapsed = System.monotonic_time(:millisecond) - started
    middle = (div(elapsed, @block_ms) + 1) * @block_ms + div(@block_ms, 2)
    Process.sleep(middle - elapsed)
    @genesis + div(middle, @block_ms)
  end

  defp block(%{"params" => [selector | _]}, have) do
    wanted = if String.starts_with?(selector, "0x"), do: number(selector), else: have

    {:answer,
     if(wanted <= have,
       do: %{
         "number" => hex(wanted),
         "hash" => hash(wanted),
         "timestamp" => Fleet.block_timestamp(),
         "transactions" => []
       }
     )}
  end

  defp number("0x" <> digits), do: String.to_integer(digits, 16)

  defp hash(height), do: "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0")
end
