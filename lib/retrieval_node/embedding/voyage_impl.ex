defmodule RetrievalNode.Embedding.VoyageImpl do
  @moduledoc """
  Embeddings from the Voyage AI API (`RetrievalNode.Voyage`). Selected by
  `VOYAGE_API_KEY` (config/runtime.exs). Everything indexed, and every search
  query, is sent to Voyage.

  Voyage offers 256, 512, 1024 or 2048 dimensions, not the 384 of the
  `vector(384)` columns. Its models are Matryoshka-trained (the leading
  dimensions of a vector are a usable shorter vector), so this asks for 512 and
  applies the same step as the other backends: keep the leading 384,
  L2-renormalized. Voyage only documents its own sizes; 384 sits between two.

  Queries and documents get Voyage's own `input_type`. Vectors don't mix with
  another backend's or model's: switching means `mix rn.reembed`.

  A refused input (400) raises `Embedding.Rejected`. Everything else (API
  unreachable, rate limited after a few retries, key refused, out of credit)
  says nothing about the input and raises `Embedding.Unavailable`: ingestion
  pauses, search falls back to full text.
  """

  @behaviour RetrievalNode.Embedding

  alias RetrievalNode.Embedding.{OllamaImpl, Rejected, Unavailable}
  alias RetrievalNode.Voyage

  @dimensions 384
  @requested_dimensions 512

  # Voyage allows 1,000 texts and, depending on the model, from 120K tokens per
  # request. Code is about 3 bytes per token: counting 2 leaves a margin.
  @max_batch_texts 128
  @max_batch_bytes 240_000

  # Longer texts are cut (the models read at most 32K tokens, and the
  # in-process model 512): only huge generated chunks are concerned.
  @max_text_bytes 60_000

  @impl true
  def dimensions, do: @dimensions

  @impl true
  def profile, do: "voyage:#{Voyage.config(:embedding_model)}:#{@dimensions}"

  # A search is waiting, and has a fallback: fail fast.
  @impl true
  def embed(text) when is_binary(text) do
    [vector] = request([cut(text)], "query", receive_timeout: 10_000, max_retries: 1)
    vector
  end

  @impl true
  def embed_batch(texts) when is_list(texts) do
    texts
    |> Enum.map(&cut/1)
    |> batches()
    |> Enum.flat_map(&request(&1, "document", receive_timeout: 60_000))
  end

  defp cut(text), do: Voyage.truncate(text, @max_text_bytes)

  defp batches(texts) do
    Enum.chunk_while(
      texts,
      {[], 0, 0},
      fn text, {batch, count, bytes} ->
        size = byte_size(text)

        if batch != [] and (count == @max_batch_texts or bytes + size > @max_batch_bytes),
          do: {:cont, Enum.reverse(batch), {[text], 1, size}},
          else: {:cont, {[text | batch], count + 1, bytes + size}}
      end,
      fn
        {[], _, _} -> {:cont, nil}
        {batch, _, _} -> {:cont, Enum.reverse(batch), nil}
      end
    )
  end

  defp request(texts, input_type, opts) do
    json = %{
      model: Voyage.config(:embedding_model),
      input: texts,
      input_type: input_type,
      output_dimension: @requested_dimensions
    }

    case Voyage.post("/embeddings", json, opts) do
      {:ok, data} when length(data) == length(texts) ->
        data |> Enum.sort_by(& &1["index"]) |> Enum.map(&OllamaImpl.matryoshka(&1["embedding"]))

      {:ok, data} ->
        raise Unavailable,
          reason: "#{length(data)} vectors for #{length(texts)} texts",
          message: "Voyage embeddings"

      {:error, :input, detail} ->
        raise Rejected, reason: detail, message: "Voyage rejected the input"

      {:error, :service, detail} ->
        raise Unavailable, reason: detail, message: "Voyage embeddings"
    end
  end
end
