defmodule BlockScoutWeb.API.V2.ZkSysFrameTest do
  use ExUnit.Case, async: false

  alias BlockScoutWeb.API.RPC.AddressView
  alias BlockScoutWeb.API.V2.TransactionView
  alias Explorer.Chain.{Transaction, Wei}

  setup do
    previous = Application.get_env(:block_scout_web, :chain_id)
    on_exit(fn -> Application.put_env(:block_scout_web, :chain_id, previous) end)
    Application.put_env(:block_scout_web, :chain_id, "5757")
  end

  test "the account APIs preserve the Frame type when the recipient is ambiguous" do
    wei = Wei.from(Decimal.new(1), :wei)

    tx =
      %Transaction{type: 6, value: wei, status: :ok}
      |> Map.from_struct()
      |> Map.merge(%{block_timestamp: DateTime.utc_now(), confirmations: 1})

    for view <- ["txlist.json", "pendingtxlist.json"] do
      assert %{"result" => [%{"type" => "6", "to" => "", "contractAddress" => "", "gasPrice" => ""}]} =
               AddressView.render(view, %{transactions: [tx]})

      %{"result" => [ordinary]} = AddressView.render(view, %{transactions: [%{tx | type: 2}]})
      refute Map.has_key?(ordinary, "type")
    end
  end

  test "no unique recipient does not turn a zkSYS Frame into a creation" do
    tx = %Transaction{type: 6, to_address: nil, value: Wei.from(Decimal.new(1), :wei)}
    assert TransactionView.transaction_types(tx) == [:coin_transfer]
    refute BlockScoutWeb.TransactionView.contract_creation?(tx)
    assert :contract_creation in TransactionView.transaction_types(%{tx | type: nil})

    Application.put_env(:block_scout_web, :chain_id, "57057")
    assert :contract_creation in TransactionView.transaction_types(tx)
  end
end
