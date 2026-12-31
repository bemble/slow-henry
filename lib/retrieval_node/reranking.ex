defmodule RetrievalNode.Reranking do
  @moduledoc """
  Behaviour + dispatcher for the swappable reranking seam.

  Resolves the configured implementation (`:reranking_impl`) at call time and
  delegates to it, so call sites (query-time top-K candidate reranking) never
  name a concrete impl. Implementations:

    * `RetrievalNode.Reranking.NxServingImpl` — the v1 default: in-process
      Bumblebee/Nx.Serving cross-encoder over
      cross-encoder/ms-marco-MiniLM-L-6-v2. Scores are raw logits.
    * `RetrievalNode.Reranking.VoyageImpl` — the Voyage AI API, selected by
      `RERANKING=voyage`. Scores are its `relevance_score`.

  Higher means more relevant, one score per passage, in input order; the scale
  depends on the implementation. This module does not sort, threshold, or
  normalize; callers do that with the scores as returned.
  """

  @doc """
  Score each passage's relevance to `query`. Returns one score per passage, in
  input order — higher means more relevant. Raises `Reranking.Failed` when
  it cannot score this request.
  """
  @callback rerank_scores(query :: String.t(), passages :: [String.t()]) :: [float()]

  @doc """
  Whether the implementation can score right now (e.g. its model is loaded).
  Optional: an impl without it is always available.
  """
  @callback available?() :: boolean()

  @optional_callbacks available?: 0

  @doc """
  The configured reranking implementation module.

  Raises a clear `ArgumentError` if the configured `:reranking_impl` module
  isn't loaded (a misconfiguration), rather than letting call sites hit a
  cryptic `UndefinedFunctionError`.
  """
  @spec impl() :: module()
  def impl do
    mod = Application.fetch_env!(:retrieval_node, :reranking_impl)

    unless Code.ensure_loaded?(mod) do
      raise ArgumentError,
            "configured :reranking_impl #{inspect(mod)} is not loaded — check that " <>
              ":reranking_impl points at a compiled module."
    end

    mod
  end

  @doc """
  True unless the configured impl says it cannot score — e.g. `NxServingImpl`
  when its serving is not started (`RERANKING` unset). Search then keeps the
  RRF ranking instead of reranking.
  """
  @spec available?() :: boolean()
  def available? do
    mod = impl()
    not function_exported?(mod, :available?, 0) or mod.available?()
  end

  @doc "Score each passage's relevance to `query`, one score per passage, in order."
  @spec rerank_scores(String.t(), [String.t()]) :: [float()]
  def rerank_scores(query, passages), do: impl().rerank_scores(query, passages)
end
