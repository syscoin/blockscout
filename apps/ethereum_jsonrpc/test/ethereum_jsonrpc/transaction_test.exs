defmodule EthereumJSONRPC.TransactionTest do
  use ExUnit.Case, async: true

  doctest EthereumJSONRPC.Transaction

  alias EthereumJSONRPC.Transaction

  describe "to_elixir/1" do
    test "skips unsupported keys" do
      map = %{"key" => "value", "key1" => "value1"}

      assert %{ignore: :ignore} = Transaction.to_elixir(map)
    end
  end

  # zkOS 854bebf, eels-pali-5757-value-blocks.json, first signed send.
  # Keep the RPC fields needed for indexing, omitting the proof witness.
  @recipient "0xaaaa000000000000000000000000000000000070"
  @frame %{
    "blockHash" => nil,
    "blockNumber" => nil,
    "transactionIndex" => nil,
    "type" => "0x6",
    "chainId" => "0x167d",
    "frameProfile" => "eip8141",
    "from" => "0x13387e050081aa0061e88a0593026c34eb1ee619",
    "to" => nil,
    "hash" => "0xb9e34201221e4634814a27b3fddd2a9c1b8cfecd26ca0ed4aa6581c057af2aac",
    "input" => "0x",
    "value" => "0x3039",
    "gas" => "0x1313fb",
    "maxFeePerGas" => "0xba385006c2",
    "maxPriorityFeePerGas" => "0x1388",
    "nonce" => "0x0",
    "frames" => [
      %{"mode" => "0x3", "target" => "0x0000000000000000000000000000000000000102"},
      %{"mode" => "0x0", "target" => "0x4e59b44847b379578588920ca78fbf26c0b4956c"},
      %{"mode" => "0x1", "target" => nil},
      %{"mode" => "0x2", "target" => nil},
      %{"mode" => "0x2", "target" => @recipient}
    ]
  }

  defp indexed(tx), do: tx |> Transaction.to_elixir() |> Transaction.elixir_to_params()

  test "indexes the sole external sender target without inventing a creation or replacing input" do
    assert %{to_address_hash: @recipient, type: 6, value: 12_345, input: "0x"} = indexed(@frame)
    token = "0x0000000000000000000000000000000000020001"
    call = %{"mode" => "0x2", "target" => token, "data" => "0xa9059cbb"}
    rotate = %{"mode" => "0x2", "target" => @frame["from"]}
    assert %{to_address_hash: ^token, value: 0} = indexed(%{@frame | "frames" => [rotate, call], "value" => "0x0"})
    assert indexed(%{@frame | "frames" => [call | @frame["frames"]]}).to_address_hash == nil
    assert indexed(%{@frame | "frames" => [rotate]}).to_address_hash == nil
    assert indexed(%{@frame | "frames" => [call, call]}).to_address_hash == token
    assert indexed(%{@frame | "frames" => [%{call | "target" => "0x01"}]}).to_address_hash == nil
  end

  test "keeps ordinary creation and explicit or non-zkSYS destinations" do
    for override <- [%{"chainId" => "0x1"}, %{"type" => "0x2"}, %{"frameProfile" => nil}] do
      assert indexed(Map.merge(@frame, override)).to_address_hash == nil
    end

    assert indexed(%{@frame | "to" => @frame["from"]}).to_address_hash == @frame["from"]
  end
end
