defmodule ReqServerSentEventsIntegrationTest do
  use ExUnit.Case, async: true

  @moduletag :integration

  alias ReqServerSentEvents.Frame

  setup {Req.Test, :verify_on_exit!}

  # Req.Test passes each chunk to the `into:` handler exactly as it is sent here.
  defp stream_chunks(chunks) do
    Req.Test.expect(__MODULE__, fn conn ->
      conn =
        conn
        |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
        |> Plug.Conn.put_resp_header("cache-control", "no-cache")

      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(chunks, conn, fn chunk, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, chunk)
        conn
      end)
    end)
  end

  defp collecting_fun do
    fn {:sse_event, frame}, {req, resp} ->
      frames = resp.private[:frames] || []
      resp = put_in(resp.private[:frames], frames ++ [frame])
      {:cont, {req, resp}}
    end
  end

  # ---------------------------------------------------------------------------
  # into: fun
  # ---------------------------------------------------------------------------

  describe "into: fun through Req" do
    test "receives decoded frames from two chunks" do
      stream_chunks(["data: hello\n\n", "event: ping\ndata: world\n\n"])

      {:ok, resp} =
        Req.new(plug: {Req.Test, __MODULE__}, into: collecting_fun())
        |> ReqServerSentEvents.attach()
        |> Req.get()

      assert resp.private[:frames] == [
               %Frame{data: "hello"},
               %Frame{event: "ping", data: "world"}
             ]
    end

    test "frame split across HTTP chunks assembled correctly" do
      stream_chunks(["data: hel", "lo\n\n"])

      {:ok, resp} =
        Req.new(plug: {Req.Test, __MODULE__}, into: collecting_fun())
        |> ReqServerSentEvents.attach()
        |> Req.get()

      assert resp.private[:frames] == [%Frame{data: "hello"}]
    end

    test "CRLF line endings decoded correctly" do
      stream_chunks(["event: update\r\ndata: payload\r\n\r\n"])

      {:ok, resp} =
        Req.new(plug: {Req.Test, __MODULE__}, into: collecting_fun())
        |> ReqServerSentEvents.attach()
        |> Req.get()

      assert resp.private[:frames] == [%Frame{event: "update", data: "payload"}]
    end

    test "returning :halt stops processing remaining frames" do
      stream_chunks(["data: one\n\ndata: two\n\ndata: three\n\n"])

      halt_after_first = fn {:sse_event, frame}, {req, resp} ->
        frames = resp.private[:frames] || []
        resp = put_in(resp.private[:frames], frames ++ [frame])
        {:halt, {req, resp}}
      end

      {:ok, resp} =
        Req.new(plug: {Req.Test, __MODULE__}, into: halt_after_first)
        |> ReqServerSentEvents.attach()
        |> Req.get()

      assert resp.private[:frames] == [%Frame{data: "one"}]
    end
  end

  # ---------------------------------------------------------------------------
  # into: :self
  # ---------------------------------------------------------------------------

  describe "into: :self through Req" do
    test "frames arrive as messages and :sse_done is sent after stream closes" do
      stream_chunks(["data: hello\n\n", "data: world\n\n"])

      req =
        Req.new(plug: {Req.Test, __MODULE__}, into: :self)
        |> ReqServerSentEvents.attach()

      sse_ref = ReqServerSentEvents.ref(req)
      assert {:ok, _resp} = Req.get(req)

      assert_received {^sse_ref, {:sse_event, %Frame{data: "hello"}}}
      assert_received {^sse_ref, {:sse_event, %Frame{data: "world"}}}
      assert_received {^sse_ref, :sse_done}
    end

    test "ref/1 on the response returns the same ref as on the request" do
      stream_chunks(["data: x\n\n"])

      req =
        Req.new(plug: {Req.Test, __MODULE__}, into: :self)
        |> ReqServerSentEvents.attach()

      sse_ref = ReqServerSentEvents.ref(req)
      assert {:ok, resp} = Req.get(req)
      assert ReqServerSentEvents.ref(resp) == sse_ref
    end

    test "ref/1 on the response works for empty-body responses" do
      Req.Test.expect(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
        |> Plug.Conn.send_resp(204, "")
      end)

      req =
        Req.new(plug: {Req.Test, __MODULE__}, into: :self)
        |> ReqServerSentEvents.attach()

      sse_ref = ReqServerSentEvents.ref(req)
      assert {:ok, resp} = Req.get(req)
      assert ReqServerSentEvents.ref(resp) == sse_ref
      assert_received {^sse_ref, :sse_done}
    end
  end

  # ---------------------------------------------------------------------------
  # into: collectable
  # ---------------------------------------------------------------------------

  describe "into: collectable through Req" do
    test "frames collected into a list in order" do
      stream_chunks(["data: one\n\n", "data: two\n\n"])

      {:ok, resp} =
        Req.new(plug: {Req.Test, __MODULE__}, into: [])
        |> ReqServerSentEvents.attach()
        |> Req.get()

      assert resp.body == [%Frame{data: "one"}, %Frame{data: "two"}]
    end

    test "partial frame at end of stream discarded" do
      stream_chunks(["data: complete\n\n", "data: incomplete"])

      {:ok, resp} =
        Req.new(plug: {Req.Test, __MODULE__}, into: [])
        |> ReqServerSentEvents.attach()
        |> Req.get()

      assert resp.body == [%Frame{data: "complete"}]
    end

    test "empty stream produces empty collection" do
      stream_chunks([])

      {:ok, resp} =
        Req.new(plug: {Req.Test, __MODULE__}, into: [])
        |> ReqServerSentEvents.attach()
        |> Req.get()

      assert resp.body == []
    end
  end
end
