defmodule Lasso.BlockPublication.PostgresTest do
  use ExUnit.Case, async: false
  use Lasso.Test.PublicationDBCase

  alias Ecto.Adapters.SQL.Sandbox
  alias Lasso.BlockPublication.Publication

  setup do
    :ok = Sandbox.checkout(Repo)
    :ok
  end

  test "file profiles preserve acknowledged floors, boot fences and revision checks" do
    key = {"operator-profile", 1}
    assert {:ok, initial} = Postgres.ensure(key, ["a", "b"], 60_000)
    assert {:ok, joined} = Postgres.command(key, {:join, "a", "boot-a", 101})
    assert joined["minimum_height"] == 101
    assert Postgres.get(key) == joined

    assert {:error, :stale_revision} =
             Postgres.compare_and_apply(key, initial, {:join, "b", "boot-b", nil})

    assert {:ok, fenced} = Postgres.command(key, {:fence, "a", "boot-a", "Test boot stopped"})
    assert fenced["minimum_height"] == 101
    assert Map.has_key?(fenced["fenced_boots"], "boot-a")
    assert {:error, :membership_mismatch} = Postgres.ensure(key, ["a"], 60_000)
  end

  test "reenabling takes the configured roster once every dropped member is fenced" do
    key = {"replaced-members", 1}
    previous = Application.get_env(:lasso, :block_publication)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:lasso, :block_publication, previous),
        else: Application.delete_env(:lasso, :block_publication)
    end)

    Application.put_env(
      :lasso,
      :block_publication,
      Keyword.put(previous || [], :members, ["a", "c", "a"])
    )

    published = publish(key, block(101))
    assert published["phase"] == "active"
    assert {:error, :membership_mismatch} = Postgres.ensure(key, ["a", "c"], 60_000)

    assert {:ok, _} = Postgres.command(key, :disable)
    assert {:ok, _} = close(key)

    assert {:ok, %{"phase" => "disabled"}} =
             Postgres.command(key, {:fence, "a", "boot-a", "Test boot stopped"})

    assert {:ok, _} = Postgres.command(key, {:join, "a", "boot-a2", nil})
    assert {:error, :membership_mismatch} = Postgres.ensure(key, ["a", "c"], 60_000)

    assert {:error, :member_requires_fence} = Postgres.configure(key, "global", 12_000)
    assert Map.keys(Postgres.get(key)["members"]) == ["a", "b"]

    assert {:ok, _} = Postgres.command(key, {:fence, "b", "boot-b", "VM externally stopped"})
    assert {:ok, enabled} = Postgres.configure(key, "global", 12_000)
    assert enabled["phase"] == "joining"
    assert enabled["members"] == %{"a" => "boot-a2", "c" => nil}
    assert enabled["published"] == published["published"]
    assert enabled["minimum_height"] == published["minimum_height"]
    assert enabled["fenced_boots"] == %{"boot-a" => "a", "boot-b" => "b"}
    assert {:error, :boot_fenced} = Postgres.command(key, {:join, "c", "boot-b", nil})
  end

  test "disabled history is retained and does not appear in every active poll" do
    state = %{
      Publication.new(["a"], 60_000)
      | "phase" => "disabled",
        "minimum_height" => 101,
        "revision" => 1
    }

    now = DateTime.utc_now()

    rows =
      for n <- 1..1000,
          do: %{
            profile: "history-#{n}",
            chain_id: 1,
            state: state,
            revision: 1,
            inserted_at: now,
            updated_at: now
          }

    Repo.insert_all(Postgres, rows)
    assert {:ok, []} = Postgres.changes(%{})
    key = {"history-500", 1}
    assert {:ok, [{^key, ^state}]} = Postgres.changes(%{key => 0})
    assert {:ok, enabled} = Postgres.command(key, :enable)
    assert enabled["minimum_height"] == 101
    assert {:ok, [{^key, ^enabled}]} = Postgres.changes(%{})
  end

  test "capacity rejection leaves existing reservations and floors intact" do
    prefix = "capacity-#{System.unique_integer([:positive])}-"

    Sandbox.unboxed_run(Repo, fn ->
      try do
        for n <- 1..4,
            do: assert({:ok, _} = Postgres.ensure({prefix <> to_string(n), 1}, ["a"], 60_000))

        assert {:error, :publication_capacity_exhausted} =
                 Postgres.ensure({prefix <> "overflow", 1}, ["a"], 60_000)

        assert {:ok, %{active_scopes: 4}} = Postgres.capacity()
        assert Postgres.get({prefix <> "overflow", 1}) == nil
      after
        Repo.query!("DELETE FROM block_publications WHERE profile LIKE $1", [prefix <> "%"])
      end
    end)
  end

  defp publish(key, block) do
    assert {:ok, _} = Postgres.ensure(key, ["a", "b"], 60_000)
    assert {:ok, _} = Postgres.command(key, {:join, "a", "boot-a", nil})
    assert {:ok, _} = Postgres.command(key, {:join, "b", "boot-b", nil})
    assert {:ok, %{"epoch" => epoch}} = Postgres.command(key, {:propose, "a", "boot-a", block})
    evidence = %{"block_hash" => block["hash"], "anchor_hash" => nil}

    for {member, boot} <- [{"a", "boot-a"}, {"b", "boot-b"}],
        do: assert({:ok, _} = Postgres.command(key, {:ready, epoch, member, boot, evidence}))

    assert {:ok, published} = close(key)
    published
  end

  defp close(key) do
    epoch = Postgres.get(key)["epoch"]
    assert {:ok, _} = Postgres.command(key, {:closed, epoch, "a", "boot-a"})
    Postgres.command(key, {:closed, epoch, "b", "boot-b"})
  end

  defp block(n) do
    now = System.system_time(:millisecond)

    header = %{
      "number" => Lasso.JSONRPC.Quantity.encode(n),
      "hash" => "0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0"),
      "parentHash" => "0x" <> String.pad_leading(Integer.to_string(n - 1, 16), 64, "0"),
      "timestamp" => Lasso.JSONRPC.Quantity.encode(div(now, 1_000)),
      "transactions" => []
    }

    {:ok, block} = Lasso.BlockPublication.Block.decode(header, now, 60_000)
    block
  end
end
