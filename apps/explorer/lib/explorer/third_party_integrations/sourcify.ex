defmodule Explorer.ThirdPartyIntegrations.Sourcify do
  @moduledoc """
  Adapter for contracts verification with https://sourcify.dev/
  """

  alias Explorer.Helper, as: ExplorerHelper
  alias Explorer.HttpClient
  alias Explorer.SmartContract.{Helper, RustVerifierInterface}
  alias Tesla.Multipart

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
    if RustVerifierInterface.enabled?() do
      verify_via_rust_microservice(address_hash_string, files, chosen_contract)
    else
      verify_via_sourcify_server(address_hash_string, files)
    end
  end

  def verify_via_sourcify_server(address_hash_string, files) do
    chain_id = config(__MODULE__, :chain_id)

    multipart_text_params =
      Multipart.new()
      |> Multipart.add_field("chain", chain_id)
      |> Multipart.add_field("address", address_hash_string)

    multipart_body = prepare_body_for_sourcify(files, multipart_text_params)

    http_post_request(verify_url(), multipart_body)
  end

  defp prepare_body_for_sourcify(files, multipart_text_params) when is_map(files) do
    files
    |> Enum.reduce(multipart_text_params, fn {name, content}, acc ->
      if content do
        acc
        |> Multipart.add_file_content(content, name, name: "files")
      else
        acc
      end
    end)
  end

  defp prepare_body_for_sourcify(files, multipart_text_params) do
    files
    |> Enum.reduce(multipart_text_params, fn file, acc ->
      if file do
        acc
        |> Multipart.add_file(file.path,
          name: "files",
          file_name: Path.basename(file.path)
        )
      else
        acc
      end
    end)
  end

  def verify_via_rust_microservice(address_hash_string, files, chosen_contract) do
    chain_id = config(__MODULE__, :chain_id)

    body_params =
      Map.new()
      |> Map.put("chain", chain_id)
      |> Map.put("address", address_hash_string)
      |> add_chosen_contract(chosen_contract)

    files_body = prepare_body_for_microservice(files)

    body =
      body_params
      |> Map.put("files", files_body)

    http_post_request_rust_microservice(verify_url_rust_microservice(), body)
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

  def http_post_request(url, body) do
    request = Tesla.post(url, body)

    case request do
      {:ok, %Tesla.Env{body: body}} ->
        parse_verify_http_response(body)

      _ ->
        {:error, "Unexpected response from Sourcify verify method"}
    end
  end

  def http_post_request_rust_microservice(url, body) do
    request =
      HttpClient.post(url, Jason.encode!(body), [{"Content-Type", "application/json"}], recv_timeout: @post_timeout)

    case request do
      {:ok, %{body: body, status_code: 200}} ->
        parse_verify_http_response(body)

      _ ->
        {:error, "Unexpected response from Sourcify verify method"}
    end
  end

  defp parse_verify_http_response(body) do
    body_json = ExplorerHelper.decode_json(body)

    case body_json do
      # Success status from native Sourcify server
      %{"result" => [%{"status" => "perfect"}]} ->
        {:ok, body_json}

      # Success status code from Rust microservice
      %{"status" => "SUCCESS"} ->
        {:ok, body_json}

      %{"status" => "FAILURE", "message" => message} ->
        {:error, message}

      %{"result" => [%{"status" => unknown_status}]} ->
        {:error, unknown_status}

      body ->
        {:error, body}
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

  defp verify_url do
    "#{base_server_url()}" <> "/verify"
  end

  defp verify_url_rust_microservice do
    "#{RustVerifierInterface.base_api_url()}" <> "/verifier/sourcify/sources:verify"
  end

  def no_metadata_message, do: @no_metadata_message

  def failed_verification_message, do: @failed_verification_message
end
