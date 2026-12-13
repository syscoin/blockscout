defmodule BlockScoutWeb.API.V2.ZkSysFrameTest do
  use ExUnit.Case, async: false

  alias BlockScoutWeb.API.V2.TransactionView
  alias Explorer.Chain.{Transaction, Wei}

  test "no unique recipient does not turn a zkSYS Frame into a creation" do
    previous = Application.get_env(:block_scout_web, :chain_id)
    on_exit(fn -> Application.put_env(:block_scout_web, :chain_id, previous) end)
    Application.put_env(:block_scout_web, :chain_id, "5757")

    tx = %Transaction{type: 6, to_address: nil, value: Wei.from(Decimal.new(1), :wei)}
    assert TransactionView.transaction_types(tx) == [:coin_transfer]
    refute BlockScoutWeb.TransactionView.contract_creation?(tx)
    assert :contract_creation in TransactionView.transaction_types(%{tx | type: nil})

    Application.put_env(:block_scout_web, :chain_id, "57057")
    assert :contract_creation in TransactionView.transaction_types(tx)
  end
end
