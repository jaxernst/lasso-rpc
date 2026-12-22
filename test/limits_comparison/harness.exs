defmodule Lasso.LimitsComparison.Chain do
  @moduledoc false
  # A deterministic synthetic chain: every block has two known logs per address and every
  # height has a known state value, so any answer can be checked against ground truth.

  @head 20_000_000
  @ages [950, 1_050, 3_000, 9_500, 10_500, 30_000, 300_000, 3_000_000]
  @methods ["eth_getLogs", "eth_call"]
  @selector "0x18160ddd"

  def head, do: @head
  def ages, do: @ages
  def methods, do: @methods

  def resource("eth_getLogs"), do: :logs
  def resource("eth_call"), do: :state

  def hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))

  def height("latest"), do: @head

  def height("0x" <> digits) do
    case Integer.parse(digits, 16) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def height(_tag), do: nil

  @doc "A client request's address encodes its index, so upstream calls are attributable."
  def marker(index),
    do: "0x1c" <> String.pad_leading(String.downcase(Integer.to_string(index, 16)), 38, "0")

  def marker_index("0x1c" <> digits) when byte_size(digits) == 38 do
    case Integer.parse(digits, 16) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def marker_index(_address), do: nil

  def params("eth_call", block, address),
    do: [%{"to" => address, "data" => @selector}, hex(block)]

  def params("eth_getLogs", block, address),
    do: [%{"address" => address, "fromBlock" => hex(block), "toBlock" => hex(block)}]

  def truth("eth_call", block, address), do: "0x" <> digest("state:#{block}:#{address}")
  def truth("eth_getLogs", block, address), do: Enum.map(0..1, &log(block, address, &1))

  defp log(block, address, i) do
    %{
      "address" => address,
      "blockHash" => "0x" <> digest("block:#{block}"),
      "blockNumber" => hex(block),
      "data" => "0x" <> digest("data:#{block}:#{address}:#{i}"),
      "logIndex" => hex(i),
      "removed" => false,
      "topics" => ["0x" <> digest("topic:#{block}:#{address}:#{i}")],
      "transactionHash" => "0x" <> digest("tx:#{block}:#{i}"),
      "transactionIndex" => hex(i)
    }
  end

  def digest(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)

  @doc "An empty log list where logs exist is wrong; any error or transport failure is a client error."
  def verdict(method, block, address, {:ok, _status, %{"result" => result}}) do
    if result == truth(method, block, address), do: "correct", else: "wrong"
  end

  def verdict(_method, _block, _address, _response), do: "client_error"

  @doc "The request list a seed fixes: method and age drawn uniformly from the 16 pairs."
  def requests(seed, count) do
    pairs = for method <- @methods, age <- @ages, do: {method, age}
    state = :rand.seed_s(:exsss, {seed, 7_919, 104_729})

    {list, _state} =
      Enum.map_reduce(1..count, state, fn _, state ->
        {pick, state} = :rand.uniform_s(length(pairs), state)
        {Enum.at(pairs, pick - 1), state}
      end)

    list
  end

  @doc "The nth coin of a seed's stream, uniform in [0, 1)."
  def coin(seed, stream, n) do
    <<value::unsigned-integer-size(32), _rest::binary>> =
      :crypto.hash(:sha256, "coin:#{seed}:#{stream}:#{n}")

    value / 4_294_967_296
  end
end

defmodule Lasso.LimitsComparison.Out do
  @moduledoc false
  # Append-only JSON lines, written as they happen so a run that dies late leaves its data.

  @streams [:requests, :calls, :events]

  def open(dir) do
    File.mkdir_p!(dir)

    Map.new(@streams, fn stream ->
      {stream, File.open!(Path.join(dir, "#{stream}.jsonl"), [:append, :binary])}
    end)
  end

  def write(out, stream, record),
    do: IO.binwrite(Map.fetch!(out, stream), [Jason.encode_to_iodata!(plain(record)), ?\n])

  def close(out), do: Enum.each(out, fn {_stream, io} -> File.close(io) end)

  def plain(value) when is_boolean(value) or is_nil(value) or is_number(value), do: value
  def plain(value) when is_atom(value), do: Atom.to_string(value)

  def plain(value) when is_binary(value) do
    if String.valid?(value), do: value, else: Base.encode16(value, case: :lower)
  end

  def plain(%_{} = value), do: inspect(value)
  def plain(value) when is_map(value), do: Map.new(value, fn {k, v} -> {key(k), plain(v)} end)
  def plain(value) when is_list(value), do: Enum.map(value, &plain/1)
  def plain(value) when is_tuple(value), do: value |> Tuple.to_list() |> plain()
  def plain(value), do: inspect(value)

  defp key(k) when is_binary(k), do: k
  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: inspect(k)
end

defmodule Lasso.LimitsComparison.Leak do
  @moduledoc false
  # Isolation evidence: every run has its own chain, provider ids, instances and learning
  # subjects, and nothing a run observes may name another run's provider.

  alias Lasso.LimitsComparison.Out
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.TransportRegistry

  def record(kind, detail), do: :ets.insert(:limits_comparison_leaks, {kind, detail})

  def owner(id) do
    case :ets.lookup(:limits_comparison_owner, id) do
      [{^id, chain}] -> chain
      [] -> nil
    end
  end

  @doc "A response's routing metadata may name only its own run's providers."
  def check_meta(run, index, meta) do
    text = Jason.encode!(meta)

    for [id] <- Regex.scan(~r/[a-z0-9]+-\d{9,}/, text),
        chain <- [owner(id)],
        chain != nil and chain != run.chain do
      record(:routed_to_foreign_provider, %{run_id: run.run_id, index: index, provider_id: id})
    end
  end

  def verify(out, dir) do
    runs = for {_chain, run} <- :ets.tab2list(:limits_comparison_runs), do: run
    catalog = Catalog.snapshot()
    identities = Enum.flat_map(runs, &identities(&1, catalog))

    for {field, kind} <- [instance_id: :shared_instance, subject: :shared_learning_subject],
        {value, group} <- Enum.group_by(identities, &Map.fetch!(&1, field)),
        not is_nil(value),
        length(Enum.uniq_by(group, & &1.run_id)) > 1 do
      record(kind, %{value: value, providers: Enum.map(group, & &1.provider_id)})
    end

    for identity <- identities, is_nil(identity.instance_id) or is_nil(identity.subject) do
      record(:unidentified_provider, identity)
    end

    known =
      MapSet.new(
        Enum.flat_map(identities, &[&1.provider_id, &1.instance_id])
        |> Enum.reject(&is_nil/1)
      )

    telemetry = :ets.tab2list(:limits_comparison_telemetry)

    for {{instance_id, provider_id}} <- telemetry,
        name <- [instance_id, provider_id],
        not is_nil(name),
        not MapSet.member?(known, name) do
      record(:telemetry_names_unknown_provider, %{name: name})
    end

    leaks = :ets.tab2list(:limits_comparison_leaks)

    report = %{
      type: "leak_check",
      ok: leaks == [],
      runs: length(runs),
      providers: length(identities),
      distinct_instances: identities |> Enum.map(& &1.instance_id) |> Enum.uniq() |> length(),
      distinct_subjects: identities |> Enum.map(& &1.subject) |> Enum.uniq() |> length(),
      telemetry_identities: length(telemetry),
      checks: [
        "every provider has its own instance id and learning subject, so a learned hint or breaker belongs to one run",
        "breaker and classification telemetry names only providers of the runs",
        "circuit events on a run's chain name only that run's providers",
        "every response's routing metadata names only its own run's providers",
        "a mock receives a client read only for an index its own run issued"
      ],
      violations:
        leaks
        |> Enum.take(100)
        |> Enum.map(fn {kind, detail} -> %{kind: kind, detail: detail} end),
      violation_count: length(leaks)
    }

    Out.write(out, :events, report)
    File.write!(Path.join(dir, "leak_check.json"), Jason.encode!(Out.plain(report)))
    leaks
  end

  defp identities(run, catalog) do
    plan =
      case Catalog.get_routing_plan(catalog, "public", run.chain) do
        {:ok, plan} -> plan
        _ -> %{providers: []}
      end

    for provider <- run.providers do
      entry = Enum.find(plan.providers, &(&1.id == provider.id))

      subject =
        entry && TransportRegistry.learning_subject_for("public", run.chain, :http, entry.config)

      %{
        run_id: run.run_id,
        chain: run.chain,
        provider_id: provider.id,
        instance_id: entry && entry.instance_id,
        subject: subject && subject.id
      }
    end
  end
end

defmodule Lasso.LimitsComparison.Mock do
  @moduledoc false
  # A synthetic upstream. Its kind sets how it answers old reads:
  #   deep   serves every block
  #   deep_2500k serves blocks younger than 2,500,000 and refuses older ones with the
  #          -32602 state-window wording, so it passes every probe yet stops short of the oldest reads
  #   w1k    refuses reads 1,000 blocks old or older with geth's pruned-state wording
  #   w10k   the same with a 10,000-block window
  #   e      refuses old state like w1k but answers old logs with []
  #   u_a    10,000-block window, keyless refusal (-32002)
  #   u_b    1,024-block window, recent-blocks-only refusal (-32601)
  #   r      per call, a seeded 30% chance of acting as w1k with the -32602 state-window refusal

  import Plug.Conn

  alias Lasso.LimitsComparison.{Chain, Leak, Out}

  @r_refusal_rate 0.3

  def init(opts), do: opts

  def call(conn, opts) do
    {:ok, body, conn} = read_body(conn)
    probe? = get_req_header(conn, "x-limits-probe") != []

    {status, payload} =
      case Jason.decode(body) do
        {:ok, batch} when is_list(batch) ->
          {200, Enum.map(batch, &(&1 |> answer(opts, probe?) |> elem(1)))}

        {:ok, request} when is_map(request) ->
          answer(request, opts, probe?)

        _ ->
          {400, envelope(nil, %{"error" => %{"code" => -32_700, "message" => "parse error"}})}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(payload))
  end

  defp answer(%{"method" => method} = request, opts, probe?) when is_binary(method) do
    params = if is_list(request["params"]), do: request["params"], else: []
    {status, body} = respond(method, params, opts, probe?)
    {status, envelope(request["id"], body)}
  end

  defp answer(request, _opts, _probe?) do
    id = if is_map(request), do: request["id"]
    {400, envelope(id, %{"error" => %{"code" => -32_600, "message" => "invalid request"}})}
  end

  defp envelope(id, body), do: Map.merge(body, %{"jsonrpc" => "2.0", "id" => id})

  defp respond(method, params, opts, probe?) when method in ["eth_call", "eth_getLogs"] do
    {block, address} = target(method, params)
    index = Chain.marker_index(address)
    attribution = attribution(index, probe?)
    age = if is_integer(block), do: Chain.head() - block
    coin = if opts[:kind] == :r, do: draw(opts, probe?)
    action = action(opts[:kind], method, age, coin)
    record(opts, method, attribution, index, age, outcome(action))
    reply(action, method, block, address, attribution)
  end

  defp respond("eth_getBlockByNumber", params, opts, probe?) do
    record(opts, "eth_getBlockByNumber", attribution(nil, probe?), nil, nil, "served")
    height = with [tag | _] <- params, n when is_integer(n) <- Chain.height(tag), do: n
    height = if is_integer(height), do: height, else: Chain.head()

    {200,
     %{
       "result" => %{
         "number" => Chain.hex(height),
         "hash" => "0x" <> Chain.digest("block:#{height}"),
         "parentHash" => "0x" <> Chain.digest("block:#{height - 1}"),
         "timestamp" => Chain.hex(System.system_time(:second)),
         "transactions" => []
       }
     }}
  end

  defp respond("eth_chainId", _params, opts, probe?) do
    record(opts, "eth_chainId", attribution(nil, probe?), nil, nil, "served")
    {200, %{"result" => Chain.hex(opts[:chain])}}
  end

  defp respond(method, _params, opts, probe?) do
    record(opts, method, attribution(nil, probe?), nil, nil, "served")
    {200, %{"result" => Chain.hex(Chain.head())}}
  end

  @doc "How a mock of `kind` answers a read `age` blocks old; `coin` is R's draw for this call."
  def action(_kind, _method, nil, _coin), do: :serve
  def action(:deep, _method, _age, _coin), do: :serve

  def action(:deep_2500k, _method, age, _coin) when age >= 2_500_000,
    do: {:refuse, :state_window}

  def action(:deep_2500k, _method, _age, _coin), do: :serve

  def action(:r, _method, age, coin) when coin < @r_refusal_rate and age >= 1_000,
    do: {:refuse, :state_window}

  def action(:r, _method, _age, _coin), do: :serve
  def action(:w1k, method, age, _coin) when age >= 1_000, do: {:refuse, geth(method)}
  def action(:w10k, method, age, _coin) when age >= 10_000, do: {:refuse, geth(method)}
  def action(:e, "eth_getLogs", age, _coin) when age >= 1_000, do: :empty
  def action(:e, "eth_call", age, _coin) when age >= 1_000, do: {:refuse, :missing_trie_node}
  def action(:u_a, _method, age, _coin) when age >= 10_000, do: {:refuse, :keyless_window}
  def action(:u_b, _method, age, _coin) when age >= 1_024, do: {:refuse, :recent_only}
  def action(_kind, _method, _age, _coin), do: :serve

  defp geth("eth_call"), do: :missing_trie_node
  defp geth("eth_getLogs"), do: :history_pruned

  @doc "The status and error body of each refusal shape."
  def refusal(:missing_trie_node, block),
    do: error(200, -32_000, "missing trie node #{Chain.digest("root:#{block}")} (path )")

  def refusal(:history_pruned, _block), do: error(200, -32_000, "history pruned")

  def refusal(:keyless_window, block),
    do:
      error(
        200,
        -32_002,
        "keyless requests are served for the most recent 10000 blocks only; " <>
          "block #{block} is older than that; use an API key for older blocks"
      )

  def refusal(:recent_only, _block),
    do:
      error(
        200,
        -32_601,
        "public endpoint only serves recent blocks (last 1024). " <>
          "Register at example.com for historical / archive access."
      )

  def refusal(:state_window, _block) do
    {400,
     %{
       "error" => %{
         "code" => -32_602,
         "message" => "request declined: this endpoint will not serve this request",
         "data" => "historical state read beyond the state window is not served by this endpoint"
       }
     }}
  end

  defp error(status, code, message),
    do: {status, %{"error" => %{"code" => code, "message" => message}}}

  defp reply(:serve, "eth_getLogs", _block, _address, "system"), do: {200, %{"result" => []}}

  defp reply(:serve, method, block, address, _attribution),
    do: {200, %{"result" => Chain.truth(method, block, address)}}

  defp reply(:empty, _method, _block, _address, _attribution), do: {200, %{"result" => []}}
  defp reply({:refuse, shape}, _method, block, _address, _attribution), do: refusal(shape, block)

  defp target("eth_call", [%{} = call, tag | _]), do: {Chain.height(tag), call["to"]}
  defp target("eth_call", [%{} = call]), do: {Chain.head(), call["to"]}

  defp target("eth_getLogs", [%{} = filter | _]),
    do: {Chain.height(Map.get(filter, "fromBlock", "latest")), single(filter["address"])}

  defp target(_method, _params), do: {nil, nil}

  defp single(address) when is_binary(address), do: address
  defp single([address]) when is_binary(address), do: address
  defp single(_address), do: nil

  defp attribution(_index, true), do: "probe"
  defp attribution(nil, false), do: "system"
  defp attribution(_index, false), do: "client"

  defp outcome(:serve), do: "served"
  defp outcome(:empty), do: "empty"
  defp outcome({:refuse, shape}), do: "refused:#{shape}"

  defp draw(opts, probe?) do
    stream = if probe?, do: "probe", else: "serve"
    key = {opts[:id], stream}
    n = :ets.update_counter(:limits_comparison_coins, key, 1, {key, 0})
    Chain.coin(opts[:seed], stream, n)
  end

  defp record(opts, method, attribution, index, age, outcome) do
    run_id = opts[:run]

    call = %{
      "provider" => opts[:id],
      "kind" => Atom.to_string(opts[:kind]),
      "method" => method,
      "attribution" => attribution,
      "index" => index,
      "age" => age,
      "outcome" => outcome,
      "at_ms" => System.system_time(:millisecond)
    }

    Out.write(opts[:out], :calls, Map.put(call, "run_id", run_id))

    if attribution == "client" do
      :ets.insert(:limits_comparison_calls, {{run_id, index}, call})

      issued =
        case :ets.lookup(:limits_comparison_issued, run_id) do
          [{^run_id, last}] -> index <= last
          [] -> false
        end

      unless issued,
        do:
          Leak.record(:unissued_client_read, %{run_id: run_id, provider: opts[:id], index: index})
    end
  end
end

defmodule Lasso.LimitsComparison.Client do
  @moduledoc false

  @finch Lasso.LimitsComparison.Finch

  def child_spec, do: {Finch, name: @finch, pools: %{default: [size: 200]}}

  def rpc(strategy, chain, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    path = if strategy == :priority, do: "priority/#{chain}", else: "#{chain}"
    post("http://127.0.0.1:#{port}/rpc/#{path}?include_meta=body", method, params, [])
  end

  def post(url, method, params, headers) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    request = Finch.build(:post, url, [{"content-type", "application/json"} | headers], body)

    case Finch.request(request, @finch, receive_timeout: 60_000) do
      {:ok, %Finch.Response{status: status, body: raw}} ->
        case Jason.decode(raw) do
          {:ok, %{} = decoded} -> {:ok, status, decoded}
          _ -> {:error, "status #{status} with an undecodable body"}
        end

      {:error, error} ->
        {:error, if(is_exception(error), do: Exception.message(error), else: inspect(error))}
    end
  end
end

defmodule Lasso.LimitsComparison.Watch do
  @moduledoc false
  # Records breaker and classification telemetry, circuit events per chain and learned hints,
  # and checks each against run ownership.

  alias Lasso.LimitsComparison.{Leak, Out}

  @handler "lasso-limits-comparison"
  @telemetry [
    [:lasso, :circuit_breaker, :open],
    [:lasso, :circuit_breaker, :close],
    [:lasso, :circuit_breaker, :half_open],
    [:lasso, :circuit_breaker, :failure],
    [:lasso, :circuit_breaker, :proactive_recovery],
    [:lasso, :error_classification, :classified]
  ]
  @poll_ms 60_000

  def start(out) do
    :ok = :telemetry.attach_many(@handler, @telemetry, &__MODULE__.handle_event/4, out)

    pid =
      spawn_link(fn ->
        Process.send_after(self(), :tick, @poll_ms)
        loop(out)
      end)

    Process.register(pid, __MODULE__)
    :ok
  end

  def stop, do: :telemetry.detach(@handler)

  def add(run) do
    :ets.insert(:limits_comparison_runs, {run.chain, run})
    Enum.each(run.providers, &:ets.insert(:limits_comparison_owner, {&1.id, run.chain}))
    send(__MODULE__, {:watch, run.chain})
    :ok
  end

  def poll_now do
    send(__MODULE__, {:poll, self()})

    receive do
      :polled -> :ok
    after
      600_000 -> :timeout
    end
  end

  def handle_event(event, _measurements, metadata, out) do
    record = %{
      type: "telemetry",
      event: Enum.join(event, "."),
      instance_id: metadata[:instance_id],
      provider_id: metadata[:provider_id],
      category: metadata[:category],
      to_state: metadata[:to_state],
      reason: metadata[:reason],
      error_category: metadata[:error_category],
      at_ms: System.system_time(:millisecond)
    }

    :ets.insert(:limits_comparison_telemetry, {{record.instance_id, record.provider_id}})
    Out.write(out, :events, record)
  end

  defp loop(out) do
    receive do
      {:watch, chain} ->
        Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.circuit_event("public", chain))
        loop(out)

      {:circuit_breaker_event, event} ->
        circuit_event(event, out)
        loop(out)

      :tick ->
        poll(out)
        Process.send_after(self(), :tick, @poll_ms)
        loop(out)

      {:poll, from} ->
        poll(out)
        send(from, :polled)
        loop(out)

      _other ->
        loop(out)
    end
  end

  defp circuit_event(event, out) when is_map(event) do
    chain = event[:chain_id]
    provider = event[:provider_id]

    Out.write(out, :events, %{
      type: "circuit_event",
      chain: chain,
      provider_id: provider,
      instance_id: event[:instance_id],
      from: event[:from],
      to: event[:to],
      reason: event[:reason],
      at_ms: event[:ts]
    })

    if Leak.owner(provider) != chain,
      do: Leak.record(:circuit_event_names_foreign_provider, %{chain: chain, provider: provider})
  end

  defp circuit_event(_event, _out), do: :ok

  defp poll(out) do
    at = System.system_time(:millisecond)

    for {chain, run} <- :ets.tab2list(:limits_comparison_runs),
        provider <- run.providers,
        {:ok, by_transport} <- [
          Lasso.Diagnostics.provider_knowledge("public", chain, provider.id)
        ],
        {transport, hints} <- by_transport,
        %{} = hint <- hints,
        hint[:kind] != :outcome_stats do
      Out.write(out, :events, %{
        type: "hint",
        run_id: run.run_id,
        arm: run.arm,
        provider: provider.id,
        provider_kind: provider.kind,
        transport: transport,
        hint: hint,
        at_ms: at
      })
    end

    :ok
  rescue
    error -> Out.write(out, :events, %{type: "poll_error", error: Exception.message(error)})
  end
end

defmodule Lasso.LimitsComparison.Run do
  @moduledoc false

  alias Lasso.LimitsComparison.{Chain, Client, Leak, Mock, Out, Watch}
  alias Lasso.Providers
  alias Lasso.Providers.HeadEvidence
  alias Lasso.Testing.ChainHelper

  @profile "public"
  @topologies %{
    t_many: [
      d1: :deep,
      d2: :deep_2500k,
      r: :r,
      w1k: :w1k,
      w10k: :w10k,
      e: :e,
      ua: :u_a,
      ub: :u_b
    ],
    t_few: [
      d1: :deep,
      d2: :deep_2500k,
      w1ka: :w1k,
      w1kb: :w1k,
      w10k: :w10k,
      r: :r,
      e: :e,
      ua: :u_a,
      ub: :u_b
    ]
  }
  @scored_seeds 1..5
  @today %{age: 128}
  @probe_ages [100, 1_000, 10_000, 100_000, 2_000_000]
  @probe_repeats 5

  def setup(spec, out) do
    chain = 740_000_000 + System.unique_integer([:positive, :monotonic])

    run_id =
      [spec.arm, spec.topology, spec.mode, "s#{spec.seed}"]
      |> Kernel.++(if spec.strategy == :priority, do: [], else: [spec.strategy])
      |> Kernel.++(if spec.replica == 0, do: [], else: ["x#{spec.replica}"])
      |> Kernel.++(if spec.rerun, do: ["rerun"], else: [])
      |> Enum.join("-")

    topology = Map.fetch!(@topologies, spec.topology)
    shuffle = shuffle(spec.topology)
    order = route_order(spec.seed, Keyword.keys(topology), shuffle)

    providers =
      Enum.map(topology, fn {name, kind} ->
        priority = Enum.find_index(order, &(&1 == name)) + 1
        mock(run_id, chain, spec.seed, name, kind, priority, out)
      end)
      |> Enum.map(&Map.put(&1, :declaration, declaration(spec, &1, out, run_id)))

    :ok =
      ChainHelper.put_chain(@profile, chain, %{display_name: "Limits #{run_id}", providers: []})

    Enum.each(providers, &add_provider(chain, &1))
    run = Map.merge(spec, %{run_id: run_id, chain: chain, providers: providers})

    Out.write(out, :events, %{
      type: "run",
      run_id: run_id,
      arm: spec.arm,
      topology: spec.topology,
      mode: spec.mode,
      seed: spec.seed,
      strategy: spec.strategy,
      replica: spec.replica,
      route_order: order,
      shuffle: shuffle,
      counter_case: counter_case?(order, topology),
      chain: chain,
      interval_ms: spec.interval_ms,
      request_count: length(spec.requests),
      rerun: spec.rerun,
      providers: Enum.map(providers, &describe/1)
    })

    run
  end

  @doc """
  The route order for `/rpc/priority`, identical for every arm: the `shuffle`th draw (from 0) of
  the seed's stream.
  """
  def route_order(seed, names, shuffle \\ 0) do
    state = :rand.seed_s(:exsss, {seed, 15_485_863, 32_452_843})

    {order, _state} =
      Enum.reduce(0..shuffle, {nil, state}, fn _, {_, state} ->
        {keyed, state} =
          Enum.map_reduce(names, state, fn name, state ->
            {key, state} = :rand.uniform_s(state)
            {{key, name}, state}
          end)

        {keyed |> Enum.sort() |> Enum.map(&elem(&1, 1)), state}
      end)

    order
  end

  @doc """
  Whether an order puts the 2,500,000 route ahead of every route that truly serves 3,000,000.
  R may refuse at any age, so only fully deep routes count.
  """
  def counter_case?(order, topology) do
    position = fn kind ->
      for {name, ^kind} <- topology, do: Enum.find_index(order, &(&1 == name))
    end

    case position.(:deep_2500k) do
      [short] -> Enum.all?(position.(:deep), &(short < &1))
      _ -> false
    end
  end

  @doc """
  The shuffle number a topology uses: the first, counting from 0, under which the counter-case
  takes effect in at least one scored seed. It equals the number of shuffles skipped. The choice
  looks at orders only.
  """
  def shuffle(topology_name) do
    topology = Map.fetch!(@topologies, topology_name)
    names = Keyword.keys(topology)

    Stream.iterate(0, &(&1 + 1))
    |> Enum.find(fn shuffle ->
      Enum.any?(@scored_seeds, &counter_case?(route_order(&1, names, shuffle), topology))
    end)
  end

  @doc "Each topology's shuffle number and its order and counter-case for every scored seed."
  def scored_orders do
    for {name, topology} <- @topologies, into: %{} do
      shuffle = shuffle(name)

      seeds =
        for seed <- @scored_seeds do
          order = route_order(seed, Keyword.keys(topology), shuffle)
          kinds = Enum.map(order, &Keyword.fetch!(topology, &1))
          %{seed: seed, order: order, kinds: kinds, counter_case: counter_case?(order, topology)}
        end

      {name, %{skipped: shuffle, seeds: seeds}}
    end
  end

  defp mock(run_id, chain, seed, name, kind, priority, out) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, id}
    opts = [chain: chain, id: id, kind: kind, run: run_id, seed: seed, out: out]

    {:ok, _pid} =
      Plug.Cowboy.http(Mock, opts,
        ref: ref,
        ip: {127, 0, 0, 1},
        port: 0,
        transport_options: [num_acceptors: 4]
      )

    %{
      name: name,
      kind: kind,
      id: id,
      priority: priority,
      url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
    }
  end

  # A: today's declarations. B: none. B′: today's declaration kept only on the provider that
  # answers old logs with []. C: a limit only where the probes observed an edge.
  defp declaration(%{arm: :a, topology: :t_few}, %{kind: :deep}, _out, _run_id), do: nil
  defp declaration(%{arm: :a}, _provider, _out, _run_id), do: @today
  defp declaration(%{arm: :b}, _provider, _out, _run_id), do: nil
  defp declaration(%{arm: :b_prime}, %{kind: :e}, _out, _run_id), do: @today
  defp declaration(%{arm: :b_prime}, _provider, _out, _run_id), do: nil

  defp declaration(%{arm: :c}, provider, out, run_id) do
    results =
      Map.new(Chain.methods(), fn method ->
        {Chain.resource(method),
         for age <- @probe_ages do
           {age, for(_ <- 1..@probe_repeats, do: proves?(provider, method, age))}
         end}
      end)

    limits = Map.new(results, fn {resource, by_age} -> {resource, limit(by_age)} end)

    Out.write(out, :events, %{
      type: "probe",
      run_id: run_id,
      provider: provider.id,
      kind: provider.kind,
      repeats: @probe_repeats,
      calls: length(Chain.methods()) * length(@probe_ages) * @probe_repeats,
      served: Map.new(results, fn {resource, by_age} -> {resource, Map.new(by_age, fn {age, rs} -> {age, Enum.count(rs, & &1)} end)} end),
      limits: limits
    })

    case for {resource, age} <- limits, is_integer(age), into: %{}, do: {resource, %{age: age}} do
      declared when map_size(declared) == 0 -> nil
      declared -> declared
    end
  end

  @doc """
  The limit probes support for one resource: none when any age gave mixed results or the deepest
  probe was served, else the deepest age served before the first refusal.
  """
  def limit(by_age) do
    {deepest, deepest_results} = List.last(by_age)

    cond do
      Enum.any?(by_age, fn {_age, results} -> length(Enum.uniq(results)) > 1 end) -> nil
      deepest == 2_000_000 and Enum.all?(deepest_results) -> nil
      true ->
        by_age
        |> Enum.take_while(fn {_age, results} -> Enum.all?(results) end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.max(fn -> 0 end)
    end
  end

  defp proves?(provider, method, age) do
    block = Chain.head() - age
    address = Chain.marker(0)
    params = Chain.params(method, block, address)

    case Client.post(provider.url, method, params, [{"x-limits-probe", "1"}]) do
      {:ok, 200, %{"result" => result}} ->
        result != [] and result == Chain.truth(method, block, address)

      _ ->
        false
    end
  end

  defp add_provider(chain, provider) do
    attrs = %{
      id: provider.id,
      name: Atom.to_string(provider.name),
      priority: provider.priority,
      url: provider.url
    }

    attrs =
      if provider.declaration,
        do: Map.put(attrs, :capabilities, %{limits: %{history_from: provider.declaration}}),
        else: attrs

    {:ok, _id} = Providers.add_provider(@profile, chain, attrs, validate: false)
  end

  defp describe(provider) do
    %{
      id: provider.id,
      name: provider.name,
      kind: provider.kind,
      priority: provider.priority,
      declared: declared(provider.declaration)
    }
  end

  defp declared(nil), do: %{logs: nil, state: nil}
  defp declared(%{age: age}), do: %{logs: age, state: age}
  defp declared(declaration), do: %{logs: age(declaration[:logs]), state: age(declaration[:state])}

  defp age(%{age: age}), do: age
  defp age(nil), do: nil

  def await_head(run), do: await_head(run.chain, now() + 180_000)

  defp await_head(chain, deadline) do
    head = Chain.head()

    case HeadEvidence.snapshot(@profile, chain) do
      {:ok, %{qualification: :qualified, reference_height: ^head}} ->
        :ok

      other ->
        if now() > deadline, do: raise("chain #{chain} has no qualified head: #{inspect(other)}")
        Process.sleep(500)
        await_head(chain, deadline)
    end
  end

  @doc "Serves the run's whole request list; a crash reruns it once with the same seed."
  def execute(run, t0, out) do
    workload(run, t0, out)
    run
  rescue
    error -> crashed(run, out, Exception.format(:error, error, __STACKTRACE__))
  catch
    kind, reason -> crashed(run, out, Exception.format(kind, reason, __STACKTRACE__))
  end

  defp crashed(run, out, reason) do
    Out.write(out, :events, %{
      type: "run_crash",
      run_id: run.run_id,
      reason: String.slice(reason, 0, 4_000),
      at_ms: now()
    })

    if run.rerun do
      run
    else
      spec =
        run
        |> Map.take([:arm, :topology, :mode, :seed, :strategy, :replica, :interval_ms, :requests])
        |> Map.put(:rerun, true)

      fresh = :global.trans({{__MODULE__, :setup}, self()}, fn -> setup(spec, out) end)
      Watch.add(fresh)
      await_head(fresh)
      execute(fresh, now() + 1_000, out)
    end
  end

  defp workload(run, t0, out) do
    Out.write(out, :events, %{type: "run_start", run_id: run.run_id, t0_ms: t0})

    run.requests
    |> Enum.with_index()
    |> Enum.each(fn {{method, age}, index} ->
      Process.sleep(max(t0 + index * run.interval_ms - now(), 0))
      send_request(run, method, age, index, out)
    end)

    Out.write(out, :events, %{type: "run_end", run_id: run.run_id, end_ms: now()})
  end

  defp send_request(run, method, age, index, out) do
    :ets.insert(:limits_comparison_issued, {run.run_id, index})
    block = Chain.head() - age
    address = Chain.marker(index)
    started = now()
    response = Client.rpc(run.strategy, run.chain, method, Chain.params(method, block, address))
    finished = now()

    calls =
      for {_key, call} <- :ets.take(:limits_comparison_calls, {run.run_id, index}), do: call

    meta = lasso_meta(response)
    Leak.check_meta(run, index, meta)

    Out.write(
      out,
      :requests,
      Map.merge(
        %{
          run_id: run.run_id,
          arm: run.arm,
          topology: run.topology,
          mode: run.mode,
          seed: run.seed,
          index: index,
          method: method,
          resource: Chain.resource(method),
          age: age,
          block: block,
          started_ms: started,
          latency_ms: finished - started,
          verdict: Chain.verdict(method, block, address, response),
          calls: calls,
          attempted: meta["attempted_channels"]
        },
        outcome(response)
      )
    )
  end

  defp lasso_meta({:ok, _status, %{"lasso_meta" => meta}}) when is_map(meta), do: meta
  defp lasso_meta(_response), do: %{}

  defp outcome({:ok, status, %{"result" => _}}), do: %{outcome: "result", http_status: status}

  defp outcome({:ok, status, %{"error" => error}}),
    do: %{outcome: "error", http_status: status, error: error}

  defp outcome({:ok, status, _body}), do: %{outcome: "malformed", http_status: status}
  defp outcome({:error, reason}), do: %{outcome: "transport_error", error: reason}

  defp now, do: System.system_time(:millisecond)
end

defmodule Lasso.LimitsComparison.SelfTest do
  @moduledoc false
  # Known answers for the verdict function, the mocks' windows and R's coin, and proof that
  # every refusal wording teaches archival depth.

  alias Lasso.LimitsComparison.{Chain, Mock, Out, Run}
  alias LassoCore.Classify

  def run(out) do
    results =
      for {name, actual, expected} <- verdicts() ++ windows() ++ refusals() ++ limits() ++ seeds() do
        %{
          name: name,
          ok: actual == expected,
          actual: inspect(actual),
          expected: inspect(expected)
        }
      end

    Enum.each(results, &Out.write(out, :events, Map.put(&1, :type, "selftest")))
    Enum.reject(results, & &1.ok)
  end

  defp verdicts do
    block = Chain.head() - 3_000
    address = Chain.marker(7)
    logs = Chain.truth("eth_getLogs", block, address)
    state = Chain.truth("eth_call", block, address)
    verdict = &Chain.verdict(&1, block, address, &2)

    [
      {"true logs are correct", verdict.("eth_getLogs", {:ok, 200, %{"result" => logs}}),
       "correct"},
      {"true logs survive a JSON round trip",
       verdict.("eth_getLogs", {:ok, 200, %{"result" => Jason.decode!(Jason.encode!(logs))}}),
       "correct"},
      {"[] where logs exist is wrong", verdict.("eth_getLogs", {:ok, 200, %{"result" => []}}),
       "wrong"},
      {"logs of another block are wrong",
       verdict.(
         "eth_getLogs",
         {:ok, 200, %{"result" => Chain.truth("eth_getLogs", block + 1, address)}}
       ), "wrong"},
      {"one of two logs is wrong",
       verdict.("eth_getLogs", {:ok, 200, %{"result" => Enum.take(logs, 1)}}), "wrong"},
      {"true state is correct", verdict.("eth_call", {:ok, 200, %{"result" => state}}),
       "correct"},
      {"state of another height is wrong",
       verdict.(
         "eth_call",
         {:ok, 200, %{"result" => Chain.truth("eth_call", block - 1, address)}}
       ), "wrong"},
      {"a JSON-RPC error is a client error",
       verdict.("eth_call", {:ok, 200, %{"error" => %{"code" => -32_000}}}), "client_error"},
      {"a transport failure is a client error", verdict.("eth_getLogs", {:error, "closed"}),
       "client_error"},
      {"a marker round-trips its index", Chain.marker_index(Chain.marker(499)), 499},
      {"a non-marker address has no index",
       Chain.marker_index("0x" <> String.duplicate("ab", 20)), nil}
    ]
  end

  defp windows do
    [
      {:deep, "eth_call", 3_000_000, nil, :serve},
      {:deep_2500k, "eth_getLogs", 2_000_000, nil, :serve},
      {:deep_2500k, "eth_call", 3_000_000, nil, {:refuse, :state_window}},
      {:w1k, "eth_call", 950, nil, :serve},
      {:w1k, "eth_call", 1_000, nil, {:refuse, :missing_trie_node}},
      {:w1k, "eth_getLogs", 1_050, nil, {:refuse, :history_pruned}},
      {:w10k, "eth_getLogs", 9_500, nil, :serve},
      {:w10k, "eth_call", 10_000, nil, {:refuse, :missing_trie_node}},
      {:e, "eth_getLogs", 950, nil, :serve},
      {:e, "eth_getLogs", 1_050, nil, :empty},
      {:e, "eth_call", 1_050, nil, {:refuse, :missing_trie_node}},
      {:u_a, "eth_call", 9_500, nil, :serve},
      {:u_a, "eth_getLogs", 10_500, nil, {:refuse, :keyless_window}},
      {:u_b, "eth_call", 1_000, nil, :serve},
      {:u_b, "eth_getLogs", 1_050, nil, {:refuse, :recent_only}},
      {:r, "eth_call", 3_000, 0.1, {:refuse, :state_window}},
      {:r, "eth_getLogs", 3_000, 0.5, :serve},
      {:r, "eth_call", 950, 0.1, :serve}
    ]
    |> Enum.map(fn {kind, method, age, coin, expected} ->
      {"#{kind} #{method} at age #{age}", Mock.action(kind, method, age, coin), expected}
    end)
  end

  defp refusals do
    for shape <- [
          :missing_trie_node,
          :history_pruned,
          :keyless_window,
          :recent_only,
          :state_window
        ] do
      {status, %{"error" => error}} = Mock.refusal(shape, 17_000_000)
      code = error["code"]
      message = error["message"]
      data = error["data"]
      category = Classify.categorize(code, message, data)

      kind =
        Classify.constraint_kind(%{
          code: code,
          message: message,
          data: data,
          category: category,
          http_status: if(status == 200, do: nil, else: status),
          resolution: nil
        })

      {"#{shape} refusal is a history limit with archival evidence",
       {category in [:capability_violation, :block_not_available], kind}, {true, :archival}}
    end
  end

  defp limits do
    ages = [100, 1_000, 10_000, 100_000, 2_000_000]
    probe = fn served -> Enum.zip(ages, served) end
    all = List.duplicate(true, 5)
    none = List.duplicate(false, 5)

    [
      {"a route serving the deepest probe is undeclared", Run.limit(probe.([all, all, all, all, all])),
       nil},
      {"a clear edge declares the deepest age served before it",
       Run.limit(probe.([all, all, none, none, none])), 1_000},
      {"mixed results at one age leave the route undeclared",
       Run.limit(probe.([all, all, [true, false, true, true, true], all, all])), nil},
      {"the first refusal sets the edge even if deeper ages are served",
       Run.limit(probe.([all, none, all, none, none])), 100},
      {"a route refusing every probe is declared at age 0",
       Run.limit(probe.([none, none, none, none, none])), 0},
      {"the priority order is fixed by the seed",
       Run.route_order(7, [:a, :b, :c, :d]) == Run.route_order(7, [:a, :b, :c, :d]), true},
      {"the priority order is a permutation",
       Enum.sort(Run.route_order(7, [:a, :b, :c, :d])), [:a, :b, :c, :d]}
    ] ++ counter_cases()
  end

  defp counter_cases do
    topology = [d1: :deep, d2: :deep_2500k, r: :r]

    [
      {"shuffle 0 is the seed's first order",
       Run.route_order(7, [:a, :b, :c, :d], 0) == Run.route_order(7, [:a, :b, :c, :d]), true},
      {"a later shuffle is a permutation",
       Enum.sort(Run.route_order(7, [:a, :b, :c, :d], 3)), [:a, :b, :c, :d]},
      {"the short route ahead of every deep route is the counter-case",
       Run.counter_case?([:d2, :r, :d1], topology), true},
      {"R ahead of the short route does not block the counter-case",
       Run.counter_case?([:r, :d2, :d1], topology), true},
      {"a deep route ahead of the short route is no counter-case",
       Run.counter_case?([:d1, :d2, :r], topology), false}
    ] ++
      for {topology, %{skipped: skipped, seeds: seeds}} <- Run.scored_orders() do
        {"#{topology} has a scored seed with the counter-case after #{skipped} skipped shuffles",
         Enum.any?(seeds, & &1.counter_case), true}
      end
  end

  defp seeds do
    refusals = Enum.count(1..10_000, &(Chain.coin(1, "serve", &1) < 0.3))
    pairs = for method <- Chain.methods(), age <- Chain.ages(), do: {method, age}

    [
      {"R refuses about 30% of draws", refusals in 2_800..3_200, true},
      {"a seed fixes its request list", Chain.requests(1, 500) == Chain.requests(1, 500), true},
      {"seeds give different lists", Chain.requests(1, 500) != Chain.requests(2, 500), true},
      {"500 requests cover all 16 method-age pairs",
       MapSet.new(Chain.requests(1, 500)) == MapSet.new(pairs), true}
    ]
  end
end

defmodule Lasso.LimitsComparison.Harness do
  @moduledoc false

  alias Lasso.LimitsComparison.{Chain, Leak, Out, Run, SelfTest, Watch}

  @arms [:a, :b, :b_prime, :c]
  @scored_cells [{:t_many, :burst}, {:t_many, :steady}, {:t_few, :burst}, {:t_few, :steady}]
  @side_arms [:b_prime, :c]
  @practice_seed 103
  @paces %{burst: {500, 2_400}, steady: {180, 60_000}, practice: {60, 2_400}}
  @tables [
    limits_comparison_calls: [:bag, :public, :named_table, write_concurrency: true],
    limits_comparison_issued: [:set, :public, :named_table],
    limits_comparison_coins: [:set, :public, :named_table, write_concurrency: true],
    limits_comparison_runs: [:set, :public, :named_table],
    limits_comparison_owner: [:set, :public, :named_table, read_concurrency: true],
    limits_comparison_telemetry: [:set, :public, :named_table, write_concurrency: true],
    limits_comparison_leaks: [:bag, :public, :named_table]
  ]

  @doc """
  Every arm under `/rpc/priority` is scored. With `side?`, B′ and C also run under the default
  balanced_fast strategy, unscored. Practice `replicas` repeat the practice cells to load the
  runner at least as hard as the scored run.
  """
  def specs("practice", side?, replicas),
    do: specs([@practice_seed], [{:t_many, :practice}, {:t_few, :practice}], side?, replicas)

  def specs("scored", side?, _replicas), do: specs(1..5, @scored_cells, side?, 1)

  defp specs(seeds, cells, side?, replicas) do
    strategies =
      [{:priority, @arms}] ++ if(side?, do: [{:balanced_fast, @side_arms}], else: [])

    for replica <- 0..(replicas - 1),
        seed <- seeds,
        {topology, mode} <- cells,
        {strategy, arms} <- strategies,
        arm <- arms do
      {count, interval} = Map.fetch!(@paces, mode)

      %{
        arm: arm,
        topology: topology,
        mode: mode,
        seed: seed,
        strategy: strategy,
        replica: replica,
        interval_ms: interval,
        requests: Chain.requests(seed, count),
        rerun: false
      }
    end
  end

  @doc "Runs every arm of every cell at once in this node and returns the isolation violations."
  def run(mode, side?, replicas, dir) do
    for {name, opts} <- @tables, do: :ets.new(name, opts)
    out = Out.open(dir)
    failures = SelfTest.run(out)
    if failures != [], do: raise("harness self-test failed: #{inspect(failures)}")
    :ok = Watch.start(out)
    orders = Run.scored_orders()
    Out.write(out, :events, %{type: "orders", topologies: orders})

    for {topology, %{skipped: skipped, seeds: seeds}} <- orders do
      IO.puts("priority orders, #{topology}: #{skipped} shuffles skipped")

      for %{seed: seed, order: order, counter_case: hit} <- seeds,
          do: IO.puts("  seed #{seed}: #{Enum.join(order, " > ")} counter-case: #{hit}")
    end


    runs =
      for spec <- specs(mode, side?, replicas) do
        run = :global.trans({{Run, :setup}, self()}, fn -> Run.setup(spec, out) end)
        Watch.add(run)
        run
      end

    Enum.each(runs, &Run.await_head/1)
    t0 = System.system_time(:millisecond) + 5_000
    Out.write(out, :events, %{type: "start", mode: mode, runs: length(runs), t0_ms: t0})

    runs
    |> Task.async_stream(&Run.execute(&1, t0, out),
      max_concurrency: length(runs),
      timeout: :infinity,
      ordered: false
    )
    |> Stream.run()

    Watch.poll_now()
    leaks = Leak.verify(out, dir)
    Watch.stop()
    Out.write(out, :events, %{type: "finish", at_ms: System.system_time(:millisecond)})
    Out.close(out)
    leaks
  end
end
