defmodule RetrievalNode.MCP.Tools.SemanticSearch do
  @moduledoc """
  Hybrid semantic + keyword search across indexed code, Jira issues, and Drive
  docs. Returns ranked back-links — `{source_type, repo, breadcrumb, metadata,
  score}` — **not** full content; expand a git hit with `get_file`, a Drive or
  Jira hit with `get_document` (`metadata.doc_id` / `metadata.issue_key`).

  Optional `rerank: true` reranks the top RRF candidates with the server's
  reranker, a local cross-encoder or Voyage (experimental; adds latency and is
  off by default). It is ignored when the server has no reranker (`RERANKING`
  unset) or the reranker fails. When active, each result
  also carries `fused_score` — the original RRF score — alongside the rerank
  `score`, for comparing the two ranking modes.

  Optional `graph: true` fuses a third ranking leg that matches the query's
  significant terms against code-graph entities (functions/classes/modules
  extracted from ASTs) and follows their mentions back to a chunk — surfaces
  a chunk reachable only through a symbol match, not just vector/keyword
  similarity (off by default).
  """
  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response
  alias RetrievalNode.Search

  # Friendly shorthands the caller may pass for `source`, mapped to the DB enum.
  @source_map %{"git" => "git_repo", "jira" => "jira_project", "drive" => "drive_folder"}

  schema do
    field(:query, :string, required: true, description: "Natural-language or keyword query")
    field(:source, :string, description: "Filter by source kind: git | jira | drive")
    field(:repo, :string, description: "Filter by repo slug (see list_repos)")
    field(:lang, :string, description: "Filter by language, e.g. python, elixir")
    field(:author, :string, description: "GitHub login: PRs or issues this person authored")
    field(:reviewer, :string, description: "GitHub login: PRs this person reviewed")

    field(:involves, :string,
      description: "GitHub login: PRs or issues this person authored, reviewed or is assigned"
    )

    field(:pr_state, :string,
      description:
        "\"open\" or \"merged\": PRs in that state (open ones where the repo indexes them)"
    )

    field(:issue_state, :string,
      description: "\"open\" or \"closed\": GitHub issues in that state (repos indexing them)"
    )

    field(:issue_type, :string, description: "Jira issue type, e.g. Bug, Story, Task, Epic")

    field(:assignee, :string,
      description: "Jira assignee: part of their display name (projects indexing it)"
    )

    field(:reporter, :string,
      description: "Jira reporter: part of their display name (projects indexing it)"
    )

    field(:parent, :string,
      description: "Jira parent issue key (e.g. an epic): its children (projects indexing it)"
    )

    field(:rerank, :boolean,
      description:
        "Experimental: rerank top candidates with the server's reranker (adds latency; default off)"
    )

    field(:graph, :boolean,
      description:
        "Fuse code-graph symbol matches into ranking (entities extracted from ASTs; default off)"
    )
  end

  @impl true
  def execute(%{query: query} = params, frame) do
    case normalize_source(Map.get(params, :source)) do
      {:ok, source_type} ->
        opts =
          params
          |> Map.take([
            :repo,
            :lang,
            :author,
            :reviewer,
            :involves,
            :issue_type,
            :assignee,
            :reporter,
            :parent,
            :pr_state,
            :issue_state,
            :rerank,
            :graph
          ])
          |> Enum.to_list()
          |> Keyword.put(:source_type, source_type)
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)

        # mode is "text_only" when the embedding backend is down (BM25 only).
        %{mode: mode, hits: hits} = Search.search(query, opts)
        results = Enum.map(hits, &result/1)
        {:reply, Response.json(Response.tool(), %{mode: mode, results: results}), frame}

      {:error, msg} ->
        {:reply, Response.error(Response.tool(), msg), frame}
    end
  end

  # Reject an unknown `source` rather than silently returning zero results.
  defp normalize_source(nil), do: {:ok, nil}

  defp normalize_source(source) when is_map_key(@source_map, source),
    do: {:ok, @source_map[source]}

  defp normalize_source(other),
    do: {:error, "unknown source #{inspect(other)} — use git | jira | drive"}

  defp result(hit) do
    %{
      chunk_id: hit.chunk.id,
      source_type: hit.chunk.source_type,
      repo: hit.chunk.repo,
      lang: hit.chunk.lang,
      breadcrumb: hit.chunk.context_breadcrumb,
      metadata: hit.chunk.metadata,
      score: hit.score
    }
    |> maybe_put_fused_score(hit)
  end

  defp maybe_put_fused_score(result, %{fused_score: fused_score}),
    do: Map.put(result, :fused_score, fused_score)

  defp maybe_put_fused_score(result, _hit), do: result
end
