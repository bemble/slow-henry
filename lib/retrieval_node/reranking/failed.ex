defmodule RetrievalNode.Reranking.Failed do
  @moduledoc """
  Raised by a reranking implementation that could not score this request (API
  unreachable, rate limited, unusable answer…). `Search` logs it and keeps the
  RRF ranking: a reranker failure never fails a search.
  """
  defexception [:message]
end
