defmodule Explorer.ThirdPartyIntegrations.SourcifyV2Test do
  use ExUnit.Case, async: false

  alias Explorer.SmartContract.RustVerifierInterfaceBehaviour
  alias Explorer.ThirdPartyIntegrations.Sourcify
  alias Plug.Conn

  @address "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  @path "/v2/contract/10200/#{@address}"
  @upload_path "/api/v2/verifier/sourcify/sources:verify"
  @target "contracts/Storage.sol"
  @reply %{
    "chainId" => "10200",
    "address" => "0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
    "match" => "exact_match",
    "runtimeMatch" => "exact_match",
    "creationMatch" => "exact_match"
  }
  @metadata %{
    "compiler" => %{"version" => "0.7.6+commit.7338295f"},
    "output" => %{"abi" => []},
    "settings" => %{
      "compilationTarget" => %{@target => "Storage"},
      "optimizer" => %{"enabled" => false, "runs" => 200},
      "evmVersion" => "istanbul"
    }
  }

  setup do
    bypass = Bypass.open()
    previous = Application.fetch_env!(:explorer, Sourcify)
    verifier = Application.fetch_env!(:explorer, RustVerifierInterfaceBehaviour)
    adapter = Application.fetch_env!(:tesla, :adapter)

    on_exit(fn ->
      Application.put_env(:explorer, Sourcify, previous)
      Application.put_env(:explorer, RustVerifierInterfaceBehaviour, verifier)
      Application.put_env(:tesla, :adapter, adapter)
    end)

    url = "http://127.0.0.1:#{bypass.port}"
    Application.put_env(:explorer, Sourcify, chain_id: "10200", server_url: url)
    Application.put_env(:explorer, RustVerifierInterfaceBehaviour, enabled: true, service_url: url)
    Application.put_env(:tesla, :adapter, Tesla.Adapter.Mint)
    {:ok, bypass: bypass}
  end

  test "disabled verifier keeps v2 lookups available and declines uploads", %{bypass: bypass} do
    config = Application.fetch_env!(:explorer, RustVerifierInterfaceBehaviour)
    Application.put_env(:explorer, RustVerifierInterfaceBehaviour, Keyword.put(config, :enabled, false))

    Bypass.expect_once(bypass, "GET", @path, fn conn ->
      Conn.resp(conn, 200, Jason.encode!(@reply))
    end)

    assert {:ok, @reply} = Sourcify.check_by_address(@address)

    assert {:error, "New Sourcify submissions require the Rust smart contract verifier"} =
             Sourcify.verify(@address, %{@target => "contract Storage {}"}, nil)
  end

  test "submits files and the selected contract to the Rust verifier", %{bypass: bypass} do
    files = %{@target => "contract Storage {}", "metadata.json" => Jason.encode!(@metadata)}

    Bypass.expect_once(bypass, "POST", @upload_path, fn conn ->
      assert Conn.get_req_header(conn, "x-api-key") == []
      {:ok, body, conn} = Conn.read_body(conn)

      assert Jason.decode!(body) == %{
               "chain" => "10200",
               "address" => @address,
               "files" => files,
               "chosenContract" => 2
             }

      Conn.resp(conn, 200, Jason.encode!(%{"status" => "SUCCESS"}))
    end)

    assert {:ok, %{"status" => "SUCCESS"}} = Sourcify.verify(@address, files, "2")
  end

  test "uses the configured API key only for the Rust verifier", %{bypass: bypass} do
    config = Application.fetch_env!(:explorer, RustVerifierInterfaceBehaviour)
    Application.put_env(:explorer, RustVerifierInterfaceBehaviour, Keyword.put(config, :api_key, "test-key"))

    Bypass.expect_once(bypass, "POST", @upload_path, fn conn ->
      assert Conn.get_req_header(conn, "x-api-key") == ["test-key"]
      Conn.resp(conn, 200, Jason.encode!(%{"status" => "SUCCESS"}))
    end)

    Bypass.expect_once(bypass, "GET", @path, fn conn ->
      assert Conn.get_req_header(conn, "x-api-key") == []
      Conn.resp(conn, 200, Jason.encode!(@reply))
    end)

    assert {:ok, _} = Sourcify.verify(@address, %{@target => "contract Storage {}"}, nil)
    assert {:ok, @reply} = Sourcify.check_by_address(@address)
  end

  test "does not retry an unavailable verifier through Sourcify", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", @upload_path, fn conn ->
      Conn.resp(conn, 503, "Unavailable")
    end)

    assert {:error, _} = Sourcify.verify(@address, %{@target => "contract Storage {}"}, nil)
  end

  test "a legacy response cannot confirm a Rust submission", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", @upload_path, fn conn ->
      Conn.resp(conn, 200, Jason.encode!(%{"result" => [%{"status" => "perfect"}]}))
    end)

    assert {:error, _} = Sourcify.verify(@address, %{@target => "contract Storage {}"}, nil)
  end

  test "returns the verifier failure without retrying the upload", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", @upload_path, fn conn ->
      Conn.resp(conn, 200, Jason.encode!(%{"status" => "FAILURE", "message" => "No match"}))
    end)

    assert {:error, "No match"} = Sourcify.verify(@address, %{@target => "contract Storage {}"}, nil)
  end

  test "reads an exact match from the requested chain and address", %{bypass: bypass} do
    Bypass.expect_once(bypass, "GET", @path, fn conn ->
      assert conn.query_string == ""
      Conn.resp(conn, 200, Jason.encode!(@reply))
    end)

    assert {:ok, @reply} = Sourcify.check_by_address(@address)
  end

  test "uses the exact compilation target even if two paths share a filename", %{bypass: bypass} do
    sources = %{@target => %{"content" => "primary"}, "lib/Storage.sol" => %{"content" => "additional"}}

    Bypass.expect_once(bypass, "GET", @path, fn conn ->
      assert Conn.fetch_query_params(conn).query_params == %{"fields" => "metadata,sources"}
      Conn.resp(conn, 200, Jason.encode!(Map.merge(@reply, %{"metadata" => @metadata, "sources" => sources})))
    end)

    assert {:ok, result} = Sourcify.get_metadata(@address)

    assert %{
             "params_to_publish" => %{
               "contract_source_code" => "primary",
               "compiler_version" => "v0.7.6+commit.7338295f"
             },
             "compilation_target_file_path" => @target,
             "secondary_sources" => [%{"file_name" => "lib/Storage.sol", "contract_source_code" => "additional"}]
           } = Sourcify.parse_params_from_sourcify(@address, result)
  end

  test "preserves the partial route and rechecks status before publishing metadata", %{bypass: bypass} do
    Bypass.expect(bypass, "GET", @path, fn conn ->
      Conn.resp(conn, 200, Jason.encode!(%{@reply | "runtimeMatch" => "match", "match" => "match"}))
    end)

    assert {:error, "partial"} = Sourcify.check_by_address(@address)
    assert {:ok, "partial", _} = Sourcify.check_by_address_any(@address)
    assert {:error, %{"error" => _}} = Sourcify.get_metadata(@address)
  end

  test "declines unknown, cross-chain, cross-address and creation-only replies", %{bypass: bypass} do
    for change <- [
          %{"chainId" => "57"},
          %{"address" => "0x" <> String.duplicate("b", 40)},
          %{"match" => "unknown"},
          %{"creationMatch" => "unrecognized"},
          %{"runtimeMatch" => nil}
        ] do
      Bypass.expect_once(bypass, "GET", @path, fn conn ->
        Conn.resp(conn, 200, Jason.encode!(Map.merge(@reply, change)))
      end)

      assert {:error, _} = Sourcify.check_by_address(@address)
    end
  end

  test "missing target and malformed sources cannot produce publication data" do
    for sources <- [
          %{},
          %{@target => %{}},
          %{@target => %{"content" => ""}},
          %{@target => %{"content" => "primary"}, "other" => nil}
        ] do
      assert {:error, :metadata} =
               Sourcify.parse_params_from_sourcify(@address, %{"metadata" => @metadata, "sources" => sources})
    end
  end

  test "an empty compiler version is incomplete metadata" do
    altered = put_in(@metadata, ["compiler", "version"], "")
    result = %{"metadata" => altered, "sources" => %{@target => %{"content" => "primary"}}}
    assert {:error, :metadata} = Sourcify.parse_params_from_sourcify(@address, result)
  end

  test "an unavailable lookup cannot supply metadata", %{bypass: bypass} do
    Bypass.expect(bypass, "GET", @path, fn conn ->
      Conn.resp(conn, 404, Jason.encode!(%{"error" => "not found"}))
    end)

    assert {:error, _} = Sourcify.check_by_address(@address)
    assert {:error, _} = Sourcify.check_by_address_any(@address)
    assert {:error, %{"error" => _}} = Sourcify.get_metadata(@address)
  end

  test "declines a malformed success response", %{bypass: bypass} do
    Bypass.expect_once(bypass, "GET", @path, fn conn -> Conn.resp(conn, 200, "invalid") end)
    assert {:error, _} = Sourcify.check_by_address(@address)
  end
end
