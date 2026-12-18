defmodule Explorer.ThirdPartyIntegrations.Sourcify do
  @moduledoc """
  Looks up contracts using Sourcify v2. New submissions require the Rust
  smart contract verifier. Lookups remain available when it is disabled.
  """

  alias Explorer.HttpClient
  alias Explorer.SmartContract.{Helper, RustVerifierInterface}

  @post_timeout :timer.seconds(30)
  @no_metadata_message "Sourcify did not return metadata"
  @failed_verification_message "Unsuccessful Sourcify verification"

  def check_by_address(address) do
    case lookup(address, []) do
      {:ok, "full", result} -> {:ok, result}
      {:ok, "partial", _} -> {:error, "partial"}
      error -> error
    end
  end

  def check_by_address_any(address), do: lookup(address, fields: "metadata,sources")

  def get_metadata(address) do
    case check_by_address_any(address) do
      {:ok, "full", result} -> {:ok, result}
      _ -> {:error, %{"error" => @no_metadata_message}}
    end
  end

  defp lookup(address, params) do
    chain = to_string(config(__MODULE__, :chain_id))

    with true <- is_binary(address) and Regex.match?(~r/\A0x[0-9a-fA-F]{40}\z/, address),
         true <- Regex.match?(~r/\A[0-9]+\z/, chain),
         url = "#{base_server_url()}/v2/contract/#{chain}/#{address}",
         {:ok, %{status_code: 200, body: body}} <- HttpClient.get(url, [], params: params),
         {:ok, %{"chainId" => ^chain, "address" => returned} = contract} when is_binary(returned) <- Jason.decode(body),
         true <- String.downcase(returned) == String.downcase(address) do
      match_status(contract)
    else
      _ -> {:error, "Contract is not verified"}
    end
  end

  # Only exact deployed bytecode can take the existing full-verification path.
  defp match_status(%{"match" => "exact_match", "runtimeMatch" => "exact_match", "creationMatch" => creation} = result)
       when creation in ["exact_match", nil],
       do: {:ok, "full", result}

  defp match_status(%{"match" => status, "runtimeMatch" => runtime, "creationMatch" => creation} = result)
       when status in ["match", "exact_match"] and runtime in ["match", "exact_match"] and
              creation in ["match", "exact_match", nil],
       do: {:ok, "partial", result}

  defp match_status(_), do: {:error, "Contract is not verified"}

  def verify(address_hash_string, files, chosen_contract) do
    if RustVerifierInterface.enabled?() && RustVerifierInterface.base_url() do
      body =
        %{
          "chain" => config(__MODULE__, :chain_id),
          "address" => address_hash_string,
          "files" => prepare_body_for_microservice(files)
        }
        |> add_chosen_contract(chosen_contract)

      submit(body)
    else
      {:error, "New Sourcify submissions require the Rust smart contract verifier"}
    end
  end

  defp add_chosen_contract(params, index) when is_binary(index) do
    case Integer.parse(index) do
      {integer, ""} ->
        Map.put(params, "chosenContract", integer)

      _ ->
        params
    end
  end

  defp add_chosen_contract(params, index) when is_number(index) do
    Map.put(params, "chosenContract", index)
  end

  defp add_chosen_contract(params, _index), do: params

  defp prepare_body_for_microservice(files) when is_map(files) do
    files
    |> Enum.reduce(Map.new(), fn {name, content}, acc ->
      if content do
        file_content = get_file_content(name, content)

        acc
        |> Map.put(name, file_content)
      else
        acc
      end
    end)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp prepare_body_for_microservice(files) do
    files
    |> Enum.reduce(Map.new(), fn file, acc ->
      if file do
        {:ok, file_content} = File.read(file.path)

        file_content = get_file_content(file.filename, file_content)

        acc
        |> Map.put(file.filename, file_content)
      else
        acc
      end
    end)
  end

  defp get_file_content(name, content) do
    if Helper.json_file?(name) do
      content
      |> Jason.decode!()
      |> Jason.encode!()
    else
      content
    end
  end

  defp submit(body) do
    url = "#{RustVerifierInterface.base_api_url()}/verifier/sourcify/sources:verify"
    headers = [{"Content-Type", "application/json"}]

    with {:ok, %{status_code: 200, body: response}} <-
           HttpClient.post(url, Jason.encode!(body), headers, recv_timeout: @post_timeout),
         {:ok, %{"status" => "SUCCESS"} = result} <- Jason.decode(response) do
      {:ok, result}
    else
      {:ok, %{"status" => "FAILURE", "message" => message}} when is_binary(message) -> {:error, message}
      _ -> {:error, "Unexpected response from Sourcify verify method"}
    end
  end

  defguardp present_string(value) when is_binary(value) and byte_size(value) > 0

  def parse_params_from_sourcify(address, %{"metadata" => metadata, "sources" => sources}) when is_map(sources) do
    with %{
           "compiler" => %{"version" => version},
           "output" => %{"abi" => abi},
           "settings" => %{"compilationTarget" => target, "optimizer" => optimizer} = settings
         }
         when present_string(version) and is_list(abi) and is_map(target) and is_map(optimizer) <- metadata,
         [{path, name}] when present_string(path) and present_string(name) <- Map.to_list(target),
         %{^path => %{"content" => code}} when present_string(code) <- sources,
         true <- Enum.all?(sources, &valid_source?/1) do
      runs = optimizer["runs"]

      params = %{
        "name" => name,
        "compiler_version" => "v" <> version,
        "contract_source_code" => code,
        "evm_version" => settings["evmVersion"],
        "optimization" => optimizer["enabled"],
        "optimization_runs" =>
          if(Application.get_env(:explorer, :chain_type) == :zksync, do: to_string(runs), else: runs),
        "external_libraries" => settings["libraries"],
        "verified_via_sourcify" => true,
        "compiler_settings" => settings
      }

      secondary =
        for {file, %{"content" => content}} <- sources, file != path do
          %{"address_hash" => address, "file_name" => file, "contract_source_code" => content}
        end

      %{
        "params_to_publish" => params,
        "abi" => abi,
        "secondary_sources" => secondary,
        "compilation_target_file_path" => path,
        "compilation_target_file_name" => Path.basename(path)
      }
    else
      _ -> {:error, :metadata}
    end
  end

  def parse_params_from_sourcify(_, _), do: {:error, :metadata}

  defp valid_source?({path, %{"content" => content}}) when present_string(path) and is_binary(content), do: true
  defp valid_source?(_), do: false

  defp config(module, key) do
    :explorer
    |> Application.get_env(module)
    |> Keyword.get(key)
  end

  defp base_server_url do
    config(__MODULE__, :server_url)
  end

  def no_metadata_message, do: @no_metadata_message

  def failed_verification_message, do: @failed_verification_message
end
