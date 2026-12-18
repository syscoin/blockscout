defmodule Explorer.SmartContract.RustVerifierInterface do
  @moduledoc """
    Adapter for contracts verification with https://github.com/blockscout/blockscout-rs/blob/main/smart-contract-verifier
  """
  use Explorer.SmartContract.RustVerifierInterfaceBehaviour

  alias Explorer.HttpClient

  @sourcify_timeout :timer.seconds(30)

  def verify_sourcify(body) do
    url = "#{base_api_url()}/verifier/sourcify/sources:verify"
    headers = maybe_put_api_key_header([{"Content-Type", "application/json"}], true)

    with {:ok, %{status_code: 200, body: response}} <-
           HttpClient.post(url, Jason.encode!(body), headers, recv_timeout: @sourcify_timeout),
         {:ok, %{"status" => "SUCCESS"} = result} <- Jason.decode(response) do
      {:ok, result}
    else
      {:ok, %{"status" => "FAILURE", "message" => message}} when is_binary(message) -> {:error, message}
      _ -> {:error, "Unexpected response from Sourcify verify method"}
    end
  end
end
