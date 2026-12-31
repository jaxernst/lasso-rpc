defmodule Lasso.Config.ShippedPublicProfileTest do
  @moduledoc "The shipped public profile loads, and every chain can serve client newHeads subscriptions."
  use ExUnit.Case, async: false

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ChainConfig

  @moduletag :tmp_dir
  @shipped "config/profiles/public.yml"

  setup ctx do
    File.cp!(@shipped, Path.join(ctx.tmp_dir, "public.yml"))
    assert {:ok, [%{slug: "public", chains: chains}]} = FileBackend.validate_all(ctx.tmp_dir)
    %{chains: chains}
  end

  test "every chain has a provider for client newHeads subscriptions", %{chains: chains} do
    for {chain, config} <- chains do
      assert Enum.any?(
               config.providers,
               &(&1.ws_url && ChainConfig.should_subscribe_new_heads?(config, &1))
             ),
             chain
    end
  end
end
