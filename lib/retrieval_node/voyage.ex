defmodule RetrievalNode.Voyage do
  @moduledoc """
  HTTP client for the Voyage AI API, shared by `Embedding.VoyageImpl` and
  `Reranking.VoyageImpl`. Configured from the environment (config/runtime.exs):

      config :retrieval_node, RetrievalNode.Voyage,
        api_key: "…",                             # VOYAGE_API_KEY
        endpoint: "https://api.voyageai.com/v1",  # VOYAGE_ENDPOINT
        embedding_model: "voyage-code-4",         # VOYAGE_EMBEDDING_MODEL
        rerank_model: "rerank-3"                  # VOYAGE_RERANK_MODEL

  Calls are billed by the token.
  """

  @defaults [
    api_key: nil,
    endpoint: "https://api.voyageai.com/v1",
    embedding_model: "voyage-code-4",
    rerank_model: "rerank-3"
  ]

  @doc "Whether an API key is configured."
  @spec configured?() :: boolean()
  def configured?, do: config(:api_key) not in [nil, ""]

  @doc "A configuration value, or its default."
  @spec config(atom()) :: term()
  def config(key) do
    Application.get_env(:retrieval_node, __MODULE__, [])
    |> Keyword.get(key, Keyword.fetch!(@defaults, key))
  end

  @doc """
  POSTs `json` to `path` and returns the answer's `data` list. `opts` are `Req` options (timeout, retries: 429 and
  5xx are retried, after `Retry-After` when given). Failures are
  `{:error, :input, detail}` when the API refuses this very request (400), else
  `{:error, :service, detail}`: unreachable, rate limited, key refused…
  """
  @spec post(String.t(), map(), keyword()) ::
          {:ok, [map()]} | {:error, :input | :service, String.t()}
  def post(path, json, opts) do
    opts =
      [
        url: String.trim_trailing(config(:endpoint), "/") <> path,
        auth: {:bearer, config(:api_key) || ""},
        json: json,
        retry: :transient,
        finch: [name: RetrievalNode.Finch]
      ]
      |> Keyword.merge(opts)
      |> Keyword.merge(Application.get_env(:retrieval_node, :voyage_req_options, []))

    case Req.post(opts) do
      {:ok, %{status: 200, body: %{"data" => data}}} when is_list(data) -> {:ok, data}
      {:ok, %{status: 200}} -> {:error, :service, "unexpected answer"}
      {:ok, %{status: 400, body: body}} -> {:error, :input, "HTTP 400 #{detail(body)}"}
      {:ok, %{status: status, body: body}} -> {:error, :service, "HTTP #{status} #{detail(body)}"}
      {:error, reason} -> {:error, :service, Exception.message(reason)}
    end
  end

  @doc "Cuts `text` to `max_bytes`, without splitting a UTF-8 character."
  @spec truncate(String.t(), pos_integer()) :: String.t()
  def truncate(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  def truncate(text, max_bytes),
    do: text |> binary_part(0, max_bytes) |> String.replace_invalid("")

  defp detail(%{"detail" => detail}) when is_binary(detail), do: detail
  defp detail(body), do: inspect(body, limit: 5, printable_limit: 200)
end
