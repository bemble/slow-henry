defmodule RetrievalNode.Embedding.Reembed do
  @moduledoc """
  Recomputes the embedding of every stored chunk with the configured
  embedding implementation — needed after switching backend, model or task
  prefixes, since vectors from different setups don't mix in one index.

  By default only chunks whose `embedding_profile` differs from the current
  `Embedding.profile/0` are redone, so an interrupted run simply resumes;
  `all: true` redoes everything. Chunks are not re-chunked: the embedded text
  is rebuilt from the stored `context_breadcrumb` and `content`, exactly as
  `Ingest.FileIngest` builds it — except for top-level code chunks, whose
  "defines: …" header and import stripping (`Chunking.EmbedText`) need the
  file's AST: they are embedded without them until the file is next ingested.
  `metadata["embed_hash"]` is rewritten to the text actually embedded, so that
  ingest sees the difference and re-embeds them instead of reusing the vector.
  """

  import Ecto.Query

  alias RetrievalNode.Chunking.EmbedText
  alias RetrievalNode.Embedding
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Chunk, Source}

  @default_batch 256

  @doc """
  Options: `:source` (a source name), `:all` (also chunks already on the
  current profile), `:batch` (chunks per round trip), `:after` (start after
  this chunk id), `:progress` (fn receiving
  `%{done:, total:, last_id:}` after each batch). Returns `{:ok, count}`.
  """
  def run(opts \\ []) do
    batch = Keyword.get(opts, :batch, @default_batch)
    progress = Keyword.get(opts, :progress, fn _ -> :ok end)
    profile = Embedding.profile()
    base = opts[:source] |> scope() |> stale(profile, opts[:all])
    total = Repo.aggregate(after_id(base, opts[:after]), :count)

    count = loop(base, opts[:after], batch, total, 0, {progress, profile})
    {:ok, count}
  end

  defp loop(base, last_id, batch, total, done, {progress, profile} = ctx) do
    rows =
      base
      |> after_id(last_id)
      |> order_by([c], c.id)
      |> limit(^batch)
      |> select([c], {c.id, c.context_breadcrumb, c.content, c.content_hash})
      |> Repo.all()

    case rows do
      [] ->
        done

      rows ->
        texts =
          Enum.map(rows, fn {_, crumb, content, _} -> EmbedText.legacy_text(crumb, content) end)

        vectors = Embedding.embed_batch(texts)

        if length(vectors) != length(rows),
          do: raise("embed_batch returned #{length(vectors)} vectors for #{length(rows)} chunks")

        write!(rows, texts, vectors, profile)

        {last, _, _, _} = List.last(rows)
        done = done + length(rows)
        progress.(%{done: done, total: total, last_id: last})
        loop(base, last, batch, total, done, ctx)
    end
  end

  # Only if the chunk's text is still the one embedded: the server may have
  # rewritten it meanwhile (with the current profile already), and its vector
  # must not be replaced by the old text's.
  defp write!(rows, texts, vectors, profile) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      Enum.zip_with([rows, texts, vectors], fn [{id, _, _, hash}, text, vector] ->
        embed_hash = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

        from(c in Chunk,
          where: c.id == ^id and c.content_hash == ^hash,
          update: [
            set: [
              embedding: ^Pgvector.new(vector),
              embedding_profile: ^profile,
              metadata:
                fragment(
                  "coalesce(?, '{}'::jsonb) || jsonb_build_object('embed_hash', ?::text)",
                  c.metadata,
                  ^embed_hash
                ),
              updated_at: ^now
            ]
          ]
        )
        |> Repo.update_all([])
      end)
    end)
  end

  defp scope(nil), do: from(c in Chunk)

  defp scope(name) do
    case Repo.get_by(Source, name: name) do
      nil -> raise ArgumentError, "no source named #{inspect(name)}"
      source -> from(c in Chunk, where: c.source_id == ^source.id)
    end
  end

  defp stale(query, _profile, true), do: query

  defp stale(query, profile, _all),
    do: where(query, [c], is_nil(c.embedding_profile) or c.embedding_profile != ^profile)

  defp after_id(query, nil), do: query
  defp after_id(query, id), do: where(query, [c], c.id > ^id)
end
