defmodule RetrievalNodeWeb.SearchOutageTest do
  # async: false — swaps the global :embedding_impl.
  use RetrievalNodeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias RetrievalNode.Embedding.SwitchableImpl

  setup do
    prev = Application.get_env(:retrieval_node, :embedding_impl)
    Application.put_env(:retrieval_node, :embedding_impl, SwitchableImpl)
    Application.put_env(:retrieval_node, :embedding_outage, true)

    on_exit(fn ->
      Application.put_env(:retrieval_node, :embedding_impl, prev)
      Application.delete_env(:retrieval_node, :embedding_outage)
    end)
  end

  test "an embedding outage falls back to full-text ranking with a notice, then recovers", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/search?q=anything")

    assert has_element?(view, "#text-only")
    assert has_element?(view, "#search-form")

    pid = view.pid
    Application.put_env(:retrieval_node, :embedding_outage, false)

    render_patch(view, ~p"/search?q=other")
    refute has_element?(view, "#text-only")
    assert view.pid == pid
    assert Process.alive?(pid)
  end
end
