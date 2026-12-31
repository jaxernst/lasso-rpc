defmodule Lasso.RPC.Providers.CapabilitiesTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.Providers.Capabilities

  describe "default_capabilities/0" do
    test "blocks only local_only by default" do
      caps = Capabilities.default_capabilities()
      assert caps.unsupported_categories == [:local_only]
      assert caps.unsupported_methods == []
      assert caps.error_rules == []
      assert caps.limits == %{}
    end
  end

  describe "supports_method?/2" do
    test "nil capabilities uses permissive defaults" do
      assert Capabilities.supports_method?("eth_blockNumber", nil) == :ok
      assert Capabilities.supports_method?("eth_call", nil) == :ok
    end

    test "blocks local_only methods by default" do
      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("eth_accounts", nil)
    end

    test "blocks methods in unsupported_categories" do
      caps = %{unsupported_categories: [:debug, :trace, :local_only]}

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("debug_traceTransaction", caps)

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("trace_block", caps)

      assert Capabilities.supports_method?("eth_blockNumber", caps) == :ok
    end

    test "blocks methods in unsupported_methods list" do
      caps = %{
        unsupported_methods: ["eth_getLogs", "eth_newFilter"],
        unsupported_categories: [:local_only]
      }

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("eth_getLogs", caps)

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("eth_newFilter", caps)

      assert Capabilities.supports_method?("eth_call", caps) == :ok
    end

    test "a name ending in * covers every method with that start" do
      caps = %{unsupported_methods: ["debug_*", "eth_getBlockReceipts"]}

      for method <- ["debug_traceCall", "debug_", "eth_getBlockReceipts"],
          do: assert({:error, :method_unsupported} = Capabilities.supports_method?(method, caps))

      for method <- ["debug", "xdebug_traceCall", "eth_getBlockReceiptsV2"],
          do: assert(Capabilities.supports_method?(method, caps) == :ok)
    end

    test "supported_methods allows only what it names, and the other lists still refuse" do
      caps = %{
        supported_methods: ["eth_*", "trace_block"],
        unsupported_methods: ["eth_sign*"],
        unsupported_categories: [:trace]
      }

      assert Capabilities.supports_method?("eth_call", caps) == :ok

      for method <- ["net_version", "Eth_call", "eth_signTypedData_v4", "trace_block"],
          do: assert({:error, :method_unsupported} = Capabilities.supports_method?(method, caps))
    end

    test "allows unknown methods through (fail-open)" do
      caps = %{unsupported_categories: [:local_only], unsupported_methods: []}
      assert Capabilities.supports_method?("some_custom_method", caps) == :ok
    end

    test "rejects debug/trace methods for providers that block them" do
      caps = %{
        unsupported_categories: [:debug, :trace, :filters, :txpool, :mempool, :local_only]
      }

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("debug_traceCall", caps)

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("trace_transaction", caps)

      assert Capabilities.supports_method?("eth_blockNumber", caps) == :ok
      assert Capabilities.supports_method?("eth_getBalance", caps) == :ok
      assert Capabilities.supports_method?("eth_call", caps) == :ok
      assert Capabilities.supports_method?("net_version", caps) == :ok
    end
  end

  describe "validate_params/4 - block range" do
    test "nil capabilities always passes" do
      assert :ok = Capabilities.validate_params("eth_getLogs", [%{}], nil, %{})
    end

    test "validates block range for eth_getLogs" do
      caps = %{limits: %{max_block_range: 1000}}
      ctx = %{chain: "ethereum"}

      params = [%{"fromBlock" => "0x1", "toBlock" => "0x3E9"}]
      assert :ok = Capabilities.validate_params("eth_getLogs", params, caps, ctx)

      params = [%{"fromBlock" => "0x1", "toBlock" => "0x3EB"}]

      assert {:error, {:max_block_range, 1000}} =
               Capabilities.validate_params("eth_getLogs", params, caps, ctx)
    end

    test "uses custom block range from capabilities" do
      caps = %{limits: %{max_block_range: 500}}
      ctx = %{chain: "ethereum"}

      params = [%{"fromBlock" => "0x1", "toBlock" => "0x1F5"}]
      assert :ok = Capabilities.validate_params("eth_getLogs", params, caps, ctx)

      params = [%{"fromBlock" => "0x1", "toBlock" => "0x1F6"}]

      assert {:error, {:max_block_range, 500}} =
               Capabilities.validate_params("eth_getLogs", params, caps, ctx)
    end

    test "skips validation for non-getLogs methods" do
      caps = %{limits: %{max_block_range: 10}}
      ctx = %{chain: "ethereum"}

      assert :ok =
               Capabilities.validate_params("eth_call", [%{}, "latest"], caps, ctx)
    end

    test "no limits means no validation" do
      caps = %{limits: %{}}
      ctx = %{chain: "ethereum"}

      params = [%{"fromBlock" => "0x1", "toBlock" => "0xFFFFFF"}]
      assert :ok = Capabilities.validate_params("eth_getLogs", params, caps, ctx)
    end
  end

  describe "classify_error/3" do
    test "malformed and oversized runtime rules never override the bounded rule budget" do
      assert :default = Capabilities.classify_error(30, "quota", %{error_rules: :invalid})

      rules =
        List.duplicate(%{code: 31, category: :rate_limit}, 32) ++
          [%{code: 30, category: :rate_limit}]

      assert :default = Capabilities.classify_error(30, "quota", %{error_rules: rules})

      assert :default =
               Capabilities.classify_error(30, "quota", %{
                 error_rules: [
                   %{
                     message_contains: List.duplicate("missing", 8) ++ ["quota"],
                     category: :rate_limit
                   }
                 ]
               })
    end

    test "nil capabilities returns :default" do
      assert :default = Capabilities.classify_error(-32000, "some error", nil)
    end

    test "no error_rules returns :default" do
      caps = %{error_rules: []}
      assert :default = Capabilities.classify_error(-32000, "some error", caps)
    end

    test "matches by code" do
      caps = %{error_rules: [%{code: 35, category: :capability_violation}]}

      assert {:ok, :capability_violation} = Capabilities.classify_error(35, nil, caps)
      assert :default = Capabilities.classify_error(36, nil, caps)
    end

    test "matches by message_contains (string)" do
      caps = %{
        error_rules: [
          %{message_contains: "timeout on the free tier", category: :rate_limit}
        ]
      }

      assert {:ok, :rate_limit} =
               Capabilities.classify_error(30, "Timeout on the Free Tier", caps)

      assert :default = Capabilities.classify_error(30, "other error", caps)
    end

    test "matches by message_contains (array)" do
      caps = %{
        error_rules: [
          %{message_contains: ["compute units", "credits quota"], category: :rate_limit}
        ]
      }

      assert {:ok, :rate_limit} =
               Capabilities.classify_error(-32000, "Compute Units exceeded", caps)

      assert {:ok, :rate_limit} =
               Capabilities.classify_error(-32000, "Credits quota reached", caps)
    end

    test "matches code + message together" do
      caps = %{
        error_rules: [
          %{code: 30, message_contains: "timeout on the free tier", category: :rate_limit},
          %{code: 30, category: :rate_limit}
        ]
      }

      assert {:ok, :rate_limit} =
               Capabilities.classify_error(30, "timeout on the free tier", caps)

      assert {:ok, :rate_limit} = Capabilities.classify_error(30, nil, caps)
      assert {:ok, :rate_limit} = Capabilities.classify_error(30, "other error", caps)
    end

    test "first match wins" do
      caps = %{
        error_rules: [
          %{code: 30, message_contains: "timeout", category: :rate_limit},
          %{code: 30, category: :capability_violation}
        ]
      }

      assert {:ok, :rate_limit} = Capabilities.classify_error(30, "timeout", caps)
      assert {:ok, :capability_violation} = Capabilities.classify_error(30, "other", caps)
    end

    test "nil message doesn't match message_contains rule" do
      caps = %{
        error_rules: [
          %{message_contains: "timeout", category: :rate_limit},
          %{code: 30, category: :capability_violation}
        ]
      }

      assert {:ok, :capability_violation} = Capabilities.classify_error(30, nil, caps)
    end
  end

  describe "validate!/2" do
    test "accepts supported timeout and block-unavailable error categories" do
      for category <- [:timeout, :block_not_available] do
        assert :ok =
                 Capabilities.validate!("test_provider", %{
                   error_rules: [%{code: -32_000, category: category}]
                 })
      end
    end

    test "reports non-map capabilities as a configuration error" do
      assert_raise RuntimeError, ~r/capabilities must be a map or null/, fn ->
        Capabilities.validate!("test_provider", "invalid")
      end
    end

    test "rejects unbounded or malformed declarative error rules at configuration time" do
      valid_rule = %{code: 30, category: :rate_limit}

      invalid = [
        {%{error_rules: :invalid}, ~r/error_rules must be a list/},
        {%{error_rules: List.duplicate(valid_rule, 33)}, ~r/exceeds the maximum of 32/},
        {%{error_rules: [:invalid]}, ~r/error_rules\[0\] must be a map/},
        {%{error_rules: [%{code: "30", category: :rate_limit}]}, ~r/code must be an integer/},
        {%{error_rules: [%{message_contains: " ", category: :rate_limit}]},
         ~r/patterns must not be empty/},
        {%{error_rules: [%{message_contains: String.duplicate("a", 257), category: :rate_limit}]},
         ~r/at most 256 bytes/},
        {%{error_rules: [%{message_contains: List.duplicate("a", 9), category: :rate_limit}]},
         ~r/exceeds 8 patterns/}
      ]

      for {caps, message} <- invalid do
        assert_raise RuntimeError, message, fn ->
          Capabilities.validate!("test_provider", caps)
        end
      end
    end

    test "nil capabilities passes" do
      assert :ok = Capabilities.validate!("test_provider", nil)
    end

    test "valid capabilities passes" do
      caps = %{
        unsupported_categories: [:debug, :trace],
        error_rules: [
          %{code: 35, category: :capability_violation},
          %{message_contains: "timeout", category: :rate_limit}
        ],
        limits: %{max_block_range: 1000}
      }

      assert :ok = Capabilities.validate!("test_provider", caps)
    end

    test "raises on a method name with * anywhere but the end, or with no text before it" do
      for field <- [:supported_methods, :unsupported_methods],
          name <- ["debug_*_x", "*", "*_call", "eth_**", ""] do
        assert_raise RuntimeError, ~r/#{field} entry .* must be a method name/, fn ->
          Capabilities.validate!("test_provider", %{field => [name]})
        end
      end
    end

    test "raises on an allow list that names nothing" do
      assert_raise RuntimeError, ~r/supported_methods must name at least one method/, fn ->
        Capabilities.validate!("test_provider", %{supported_methods: []})
      end

      assert :ok = Capabilities.validate!("test_provider", %{unsupported_methods: []})
    end

    test "raises on invalid unsupported_category" do
      caps = %{unsupported_categories: [:nonexistent_category]}

      assert_raise RuntimeError, ~r/not a valid method category/, fn ->
        Capabilities.validate!("test_provider", caps)
      end
    end

    test "raises on error rule without code or message_contains" do
      caps = %{error_rules: [%{category: :rate_limit}]}

      assert_raise RuntimeError, ~r/must have at least one/, fn ->
        Capabilities.validate!("test_provider", caps)
      end
    end

    test "raises on error rule without category" do
      caps = %{error_rules: [%{code: 30}]}

      assert_raise RuntimeError, ~r/must have exactly one :category/, fn ->
        Capabilities.validate!("test_provider", caps)
      end
    end

    test "raises on invalid error rule category" do
      caps = %{error_rules: [%{code: 30, category: :bogus_category}]}

      assert_raise RuntimeError, ~r/not a valid category/, fn ->
        Capabilities.validate!("test_provider", caps)
      end
    end

    test "raises on negative block range limit" do
      caps = %{limits: %{max_block_range: -1}}

      assert_raise RuntimeError, ~r/must be a non-negative integer/, fn ->
        Capabilities.validate!("test_provider", caps)
      end
    end

    test "accepts null limits" do
      caps = %{limits: %{max_block_range: nil}}
      assert :ok = Capabilities.validate!("test_provider", caps)
    end

    test "raises on non-string message_contains" do
      caps = %{error_rules: [%{message_contains: 42, category: :rate_limit}]}

      assert_raise RuntimeError, ~r/must be a string or list of strings/, fn ->
        Capabilities.validate!("test_provider", caps)
      end
    end

    test "raises on message_contains list with non-strings" do
      caps = %{error_rules: [%{message_contains: ["valid", 42], category: :rate_limit}]}

      assert_raise RuntimeError, ~r/list must contain only strings/, fn ->
        Capabilities.validate!("test_provider", caps)
      end
    end

    test "accepts message_contains as list of strings" do
      caps = %{
        error_rules: [
          %{message_contains: ["timeout", "pruned"], category: :rate_limit}
        ]
      }

      assert :ok = Capabilities.validate!("test_provider", caps)
    end

    test "rejects a negative declared depth" do
      caps = %{limits: %{history_from: %{state: %{age: -1}}}}

      assert_raise RuntimeError, ~r/test_provider.*history_from.*state/, fn ->
        Capabilities.validate!("test_provider", caps)
      end
    end

    test "accepts per-resource depths" do
      caps = %{
        limits: %{
          history_from: %{state: %{age: 1000}, logs: :genesis}
        }
      }

      assert :ok = Capabilities.validate!("test_provider", caps)
    end
  end

  describe "supports_method?/2 - PublicNode-like capabilities" do
    test "blocks filter methods when :filters in unsupported_categories" do
      caps = %{unsupported_categories: [:debug, :trace, :txpool, :eip4844, :filters, :local_only]}

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("eth_getLogs", caps)

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("eth_newFilter", caps)

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("eth_getFilterChanges", caps)

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("eth_getFilterLogs", caps)

      assert {:error, :method_unsupported} =
               Capabilities.supports_method?("eth_uninstallFilter", caps)

      assert :ok = Capabilities.supports_method?("eth_call", caps)
      assert :ok = Capabilities.supports_method?("eth_getBalance", caps)
      assert :ok = Capabilities.supports_method?("eth_blockNumber", caps)
    end
  end
end
