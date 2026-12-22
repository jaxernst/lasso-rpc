defmodule Lasso.ReferenceLapseDiagnosticTest do
  @moduledoc """
  Diagnostic only, not for merge. Sends old `eth_call` reads through three
  pruned full nodes and one archive under normal head polling, and records for
  each read whether it reached the archive, how many sends it used, and the
  head reference each recognised refusal was judged by. Rows go to a JSONL
  file; nothing asserts that a read succeeds.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :reference_lapse_diagnostic
  @moduletag timeout: :infinity

  @base_head 20_000_000
  @age 10_000
  @block_ms 12_000
  @old "0x" <> String.downcase(Integer.to_string(@base_head - @age, 16))
  @call_params [%{to: "0x0000000000000000000000000000000000000001", data: "0x"}, @old]
  @pruned %{code: -32_000, message: "missing trie node 5f1e (path )"}
  @events [
    [:lasso, :diagnostic, :request_facts_captured],
    [:lasso, :diagnostic, :replay_safe_refusal]
  ]

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        "eth_chainId" ->
          reply(conn, request, %{result: hex(opts[:chain])})

        "eth_call" ->
          send(opts[:observer], {:called, opts[:name]})

          case opts[:role] do
            :archive -> reply(conn, request, %{result: "0x" <> String.duplicate("0", 64)})
            :full -> reply(conn, request, %{error: opts[:refusal]})
          end

        _head ->
          height = head(opts[:started_ms], opts[:block_ms], opts[:base])
          reply(conn, request, %{result: hex(height)})
      end
    end

    def head(started_ms, block_ms, base),
      do: base + div(System.system_time(:millisecond) - started_ms, block_ms)

    defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))

    defp reply(conn, request, payload) do
      send_resp(
        conn,
        200,
        Jason.encode!(Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]}))
      )
    end
  end

  def forward(event, measurements, %{chain_id: chain} = metadata, %{pid: pid, chain: chain}),
    do: send(pid, {:diag, event, measurements, metadata})

  def forward(_event, _measurements, _metadata, _config), do: :ok

  setup do
    chain = 750_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    handler = {__MODULE__, chain}
    :telemetry.attach_many(handler, @events, &__MODULE__.forward/4, %{pid: self(), chain: chain})

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Lapse", providers: []})
    %{chain: chain}
  end

  test "records the head reference behind each old state read", %{chain: chain} do
    reads = env_int("LASSO_DIAG_READS", 200)
    spacing_ms = env_int("LASSO_DIAG_SPACING_MS", 60_000)
    jitter_ms = env_int("LASSO_DIAG_JITTER_MS", 12_000)
    seed = env_int("LASSO_DIAG_SEED", 20_261_222)
    out = System.get_env("LASSO_DIAG_OUT", "tmp/reference_lapse/rows.jsonl")
    summary_out = System.get_env("LASSO_DIAG_SUMMARY", "tmp/reference_lapse/summary.md")
    File.mkdir_p!(Path.dirname(out))
    File.mkdir_p!(Path.dirname(summary_out))
    File.write!(out, "")

    started_ms = System.system_time(:millisecond)
    mock = [chain: chain, started_ms: started_ms, block_ms: @block_ms, base: @base_head]

    for priority <- 1..3, do: add_upstream(chain, "full-#{priority}", priority, :full, mock)
    archive = add_upstream(chain, "archive", 4, :archive, mock)
    await_reference_head(chain)

    :rand.seed(:exsss, {seed, seed, seed})

    rows =
      for index <- 1..reads do
        row = read_once(chain, index, started_ms, archive)
        File.write!(out, Jason.encode!(row) <> "\n", [:append])
        IO.puts("read #{index}/#{reads} " <> Jason.encode!(Map.take(row, progress_keys())))
        if index < reads, do: Process.sleep(spacing_ms + :rand.uniform(jitter_ms + 1) - 1)
        row
      end

    summary = summarize(rows, spacing_ms, jitter_ms)
    File.write!(summary_out, summary)
    IO.puts(summary)
  end

  defp progress_keys, do: [:sends, :reached_archive, :archival_refusals, :lapse]

  defp read_once(chain, index, started_ms, archive) do
    flush()
    sent_ms = System.system_time(:millisecond)
    response = rpc(chain, "eth_call", @call_params)
    done_ms = System.system_time(:millisecond)
    {captures, refusals, called} = collect([], [], [])
    meta = response["lasso_meta"] || %{}
    attempts = meta["attempted_channels"] || []
    archival = Enum.filter(refusals, & &1.archival)

    %{
      index: index,
      sent_ms: sent_ms,
      since_start_ms: sent_ms - started_ms,
      elapsed_ms: done_ms - sent_ms,
      outcome: if(Map.has_key?(response, "result"), do: "result", else: "error"),
      error: response["error"],
      sends: length(attempts),
      called: called,
      reached_archive: archive in called,
      archival_refusals: length(archival),
      excluded_refusals: Enum.count(archival, & &1.historical),
      lapse: lapse(archival, captures),
      captures: captures,
      refusals: refusals
    }
  end

  # The reference the first non-excluded archival refusal was judged by, or
  # the first eth_call capture's reference when every refusal was excluded.
  defp lapse(archival, captures) do
    case Enum.find(archival, &(not &1.historical)) do
      nil -> %{excluded_all: true, reference: first_reference(captures)}
      refusal -> %{excluded_all: false, reference: refusal.reference}
    end
  end

  defp first_reference([capture | _]), do: capture.reference
  defp first_reference([]), do: %{status: "no_capture"}

  defp collect(captures, refusals, called) do
    receive do
      {:diag, [:lasso, :diagnostic, :request_facts_captured], %{now_ms: now_ms},
       %{method: "eth_call"} = meta} ->
        capture = %{
          now_ms: now_ms,
          reference: reference(meta.facts.reference),
          block: inspect(meta.facts.block_facts[:block]),
          snapshot: snapshot(meta.snapshot, now_ms)
        }

        collect([capture | captures], refusals, called)

      {:diag, [:lasso, :diagnostic, :replay_safe_refusal], %{now_ms: now_ms}, meta} ->
        refusal = %{
          now_ms: now_ms,
          archival: meta.archival,
          historical: meta.historical,
          head_policy: meta.head_policy,
          dispatch_limit: meta.dispatch_limit,
          dispatch_count: meta.dispatch_count,
          reference: facts_reference(meta.request_facts)
        }

        collect(captures, [refusal | refusals], called)

      {:diag, _event, _measurements, _meta} ->
        collect(captures, refusals, called)

      {:called, name} ->
        collect(captures, refusals, [name | called])
    after
      200 -> {Enum.reverse(captures), Enum.reverse(refusals), Enum.reverse(called)}
    end
  end

  defp facts_reference(nil), do: %{status: "no_facts"}

  defp facts_reference(facts),
    do: Map.put(reference(facts.reference), :captured_at_ms, facts.captured_at_ms)

  defp reference({:qualified, head, meta}) do
    %{
      status: "qualified",
      height: head.height,
      revision: head.revision,
      snapshot_computed_at_ms: head.captured_at_ms,
      observed_at_ms: head.observed_at_ms,
      valid_through_ms: meta.valid_through_ms
    }
  end

  defp reference({:unavailable, reason}), do: %{status: "unavailable", reason: reason}

  defp snapshot(%{computed_at_ms: computed, valid_through_ms: through} = snapshot, now_ms) do
    Map.merge(snapshot, %{
      computed_minus_now_ms: computed - now_ms,
      valid_through_minus_now_ms: through - now_ms
    })
  end

  defp snapshot(other, _now_ms), do: %{status: inspect(other)}

  defp summarize(rows, spacing_ms, jitter_ms) do
    refused = Enum.filter(rows, &(&1.archival_refusals >= 3))
    stopped = Enum.filter(refused, &(&1.sends == 3 and not &1.reached_archive))
    reasons = rows |> Enum.reject(& &1.lapse.excluded_all) |> Enum.frequencies_by(&lapse_key/1)
    captured = Enum.frequencies_by(rows, &(&1.captures |> first_reference() |> reference_key()))

    """
    ## Reference lapse diagnostic (spacing #{spacing_ms} ms + jitter 0-#{jitter_ms} ms)

    - reads: #{length(rows)}
    - reached archive: #{Enum.count(rows, & &1.reached_archive)}
    - reads with three or more archival refusals: #{length(refused)}
    - of those, stopped at three sends: #{length(stopped)} (#{rate(stopped, refused)})
    - stopped read indexes: #{inspect(Enum.map(stopped, & &1.index))}

    Reference behind the first non-excluded archival refusal:
    #{lines(reasons)}

    First eth_call capture's reference, all reads:
    #{lines(captured)}
    """
  end

  defp lapse_key(row), do: reference_key(row.lapse.reference)

  defp reference_key(%{status: "unavailable", reason: reason}), do: "unavailable: #{reason}"
  defp reference_key(%{status: status}), do: status

  defp lines(frequencies) when map_size(frequencies) == 0, do: "- none"

  defp lines(frequencies),
    do: Enum.map_join(Enum.sort(frequencies), "\n", fn {key, n} -> "- #{key}: #{n}" end)

  defp rate(_part, []), do: "n/a"
  defp rate(part, whole), do: "#{Float.round(100 * length(part) / length(whole), 1)}%"

  defp flush do
    receive do
      {:diag, _event, _measurements, _meta} -> flush()
      {:called, _name} -> flush()
    after
      0 -> :ok
    end
  end

  defp env_int(name, default) do
    case System.get_env(name) do
      nil -> default
      "" -> default
      value -> String.to_integer(value)
    end
  end

  defp await_reference_head(chain) do
    Lasso.Test.Eventually.assert_eventually(
      fn ->
        match?(
          {:ok, %{qualification: :qualified, reference_height: height}}
          when is_integer(height) and height > @base_head - @age,
          Lasso.Providers.HeadEvidence.snapshot("public", chain)
        )
      end,
      timeout: 60_000
    )
  end

  defp add_upstream(chain, name, priority, role, mock) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, chain, name}
    opts = mock ++ [name: id, role: role, refusal: @pruned, observer: self()]
    {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    assert {:ok, ^id} =
             Providers.add_provider(
               chain,
               %{
                 id: id,
                 name: name,
                 priority: priority,
                 url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
               },
               validate: false
             )

    id
  end

  defp rpc(chain, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    :post
    |> Finch.build(
      "http://127.0.0.1:#{port}/rpc/priority/#{chain}?include_meta=body",
      [{"content-type", "application/json"}],
      Jason.encode!(request)
    )
    |> Finch.request(Lasso.Finch, receive_timeout: 60_000)
    |> decode()
  end

  defp decode({:ok, %{status: status, body: body}}) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> decoded
      _other -> %{"error" => %{"status" => status, "body" => body}}
    end
  end

  defp decode({:error, reason}), do: %{"error" => %{"transport" => inspect(reason)}}
end
