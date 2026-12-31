defmodule RetrievalNode.VoyageTest do
  @moduledoc "The Voyage embedding and reranking backends, over a stubbed API."
  # async: false — sets global app env.
  use ExUnit.Case, async: false

  alias RetrievalNode.Embedding.{Rejected, Unavailable, VoyageImpl}
  alias RetrievalNode.Reranking
  alias RetrievalNode.Reranking.Failed
  alias RetrievalNode.Voyage

  setup do
    Application.put_env(:retrieval_node, Voyage, api_key: "test-key")

    Application.put_env(:retrieval_node, :voyage_req_options,
      plug: {Req.Test, __MODULE__},
      retry: false
    )

    on_exit(fn ->
      Application.delete_env(:retrieval_node, Voyage)
      Application.delete_env(:retrieval_node, :voyage_req_options)
    end)
  end

  defp stub(answer) do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)
      body = Jason.decode!(body)
      send(parent, {:request, conn, body})
      Req.Test.json(conn, %{"data" => answer.(body)})
    end)
  end

  defp stub_status(status, body \\ %{}) do
    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  # Each vector's direction encodes its text's first byte, so order is checkable.
  defp stub_embeddings do
    stub(fn %{"input" => inputs} ->
      inputs
      |> Enum.with_index()
      |> Enum.map(fn {<<first, _::binary>>, i} ->
        %{"index" => i, "embedding" => [first, 100 | List.duplicate(0, 510)]}
      end)
      # The client must sort by index.
      |> Enum.reverse()
    end)
  end

  describe "embeddings" do
    test "documents: authenticated request, vectors in input order, 384 dims, unit norm" do
      stub_embeddings()
      vectors = VoyageImpl.embed_batch(["a", "b", "c"])

      assert_received {:request, conn, body}
      assert conn.host == "api.voyageai.com"
      assert conn.request_path == "/v1/embeddings"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-key"]

      assert body == %{
               "model" => "voyage-code-4",
               "input" => ["a", "b", "c"],
               "input_type" => "document",
               "output_dimension" => 512
             }

      assert Enum.all?(vectors, &(length(&1) == 384))
      assert Enum.all?(vectors, fn v -> abs(Enum.sum_by(v, &(&1 * &1)) - 1.0) < 1.0e-9 end)
      assert [a, b, c] = Enum.map(vectors, &hd/1)
      assert a < b and b < c
    end

    test "queries use the query input type" do
      stub_embeddings()
      assert length(VoyageImpl.embed("where")) == 384
      assert_received {:request, _conn, %{"input" => ["where"], "input_type" => "query"}}
    end

    test "large batches are split by count and by size, in order; huge texts are cut" do
      stub_embeddings()
      assert length(VoyageImpl.embed_batch(List.duplicate("a", 130))) == 130
      assert_received {:request, _, %{"input" => first}}
      assert_received {:request, _, %{"input" => second}}
      assert {length(first), length(second)} == {128, 2}

      texts = for c <- ~w(a b c d e), do: String.duplicate(c, 70_000)
      assert length(VoyageImpl.embed_batch(texts)) == 5
      assert_received {:request, _, %{"input" => first}}
      assert_received {:request, _, %{"input" => ["e" <> _]}}
      assert Enum.map(first, &byte_size/1) == List.duplicate(60_000, 4)
    end

    test "nothing to embed: no request" do
      assert VoyageImpl.embed_batch([]) == []
    end

    test "the profile names the model" do
      assert VoyageImpl.profile() == "voyage:voyage-code-4:384"
    end

    test "a refused input is Rejected, with the API's explanation" do
      stub_status(400, %{"detail" => "too many tokens"})
      assert_raise Rejected, ~r/too many tokens/, fn -> VoyageImpl.embed_batch(["a"]) end
    end

    test "outages, rate limits and a refused key are Unavailable, without the key" do
      for status <- [401, 403, 429, 500, 503] do
        stub_status(status)
        error = assert_raise Unavailable, fn -> VoyageImpl.embed_batch(["a"]) end
        assert error.message =~ "HTTP #{status}"
        refute error.message =~ "test-key"
      end

      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
      assert_raise Unavailable, ~r/timeout/, fn -> VoyageImpl.embed("q") end
    end

    test "missing vectors are Unavailable" do
      stub(fn _ -> [] end)
      assert_raise Unavailable, ~r/0 vectors for 1 texts/, fn -> VoyageImpl.embed("q") end
    end
  end

  describe "reranking" do
    test "returns the scores in passage order" do
      stub(fn _ ->
        [%{"index" => 1, "relevance_score" => 0.9}, %{"index" => 0, "relevance_score" => 0.2}]
      end)

      long = String.duplicate("é", 5_000)
      assert Reranking.VoyageImpl.rerank_scores("q", ["a", long]) == [0.2, 0.9]

      assert_received {:request, conn, body}
      assert conn.request_path == "/v1/rerank"
      assert %{"model" => "rerank-3", "query" => "q", "documents" => ["a", cut]} = body
      assert cut == String.duplicate("é", 4_000)
    end

    test "no passages: no request" do
      assert Reranking.VoyageImpl.rerank_scores("q", []) == []
    end

    test "an API failure or a missing score raises Failed" do
      stub_status(429)

      assert_raise Failed, ~r/HTTP 429/, fn ->
        Reranking.VoyageImpl.rerank_scores("q", ["a"])
      end

      stub(fn _ -> [] end)

      assert_raise Failed, ~r/no score/, fn ->
        Reranking.VoyageImpl.rerank_scores("q", ["a"])
      end
    end

    test "available only with an API key" do
      assert Reranking.VoyageImpl.available?()
      Application.put_env(:retrieval_node, Voyage, [])
      refute Reranking.VoyageImpl.available?()
    end
  end
end
