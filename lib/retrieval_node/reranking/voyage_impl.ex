defmodule RetrievalNode.Reranking.VoyageImpl do
  @moduledoc """
  Reranking with the Voyage AI API (`RetrievalNode.Voyage`). Selected by
  `RERANKING=voyage` (config/runtime.exs).

  One billed request scores every candidate passage against the query; scores
  are Voyage's `relevance_score`. Any failure raises `Reranking.Failed`, without
  retrying: a search is waiting, and has the RRF ranking to fall back on.
  """

  @behaviour RetrievalNode.Reranking

  alias RetrievalNode.Reranking.Failed
  alias RetrievalNode.Voyage

  # Caps the cost of a search, and keeps 100 passages under Voyage's limit
  # (query tokens x passages + passage tokens <= 600K).
  @max_passage_bytes 8_000
  @max_query_bytes 4_000

  @impl true
  def available?, do: Voyage.configured?()

  @impl true
  def rerank_scores(_query, []), do: []

  def rerank_scores(query, passages) when is_binary(query) and is_list(passages) do
    json = %{
      model: Voyage.config(:rerank_model),
      query: Voyage.truncate(query, @max_query_bytes),
      documents: Enum.map(passages, &Voyage.truncate(&1, @max_passage_bytes))
    }

    with {:ok, data} <- Voyage.post("/rerank", json, receive_timeout: 10_000, retry: false),
         scores = Map.new(data, &{&1["index"], &1["relevance_score"]}),
         indexes = Enum.to_list(0..(length(passages) - 1)),
         true <- Enum.all?(indexes, &is_number(scores[&1])) do
      Enum.map(indexes, &scores[&1])
    else
      false -> failed("a passage has no score")
      {:error, _kind, detail} -> failed(detail)
    end
  end

  @spec failed(String.t()) :: no_return()
  defp failed(detail), do: raise(Failed, message: "Voyage reranking failed: #{detail}")
end
