defmodule AshPromotion.KindBitstreamTest do
  use ExUnit.Case, async: false

  alias AshPromotion.Device
  alias AshPromotion.Kind
  alias AshPromotion.Kind.Bitstream

  setup do
    Device.close()
    {:ok, _} = Device.open()
    dir = Path.join(System.tmp_dir!(), "ap-bitstream-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "ShiftLeft_test.rbf")
    File.write!(path, "not really a bitstream, but the hash is the contract")
    on_exit(fn -> File.rm_rf(dir) end)
    %{path: path}
  end

  defp candidate(path, opts \\ []) do
    hash =
      case Keyword.get(opts, :content_hash) do
        nil ->
          case File.read(path) do
            {:ok, binary} -> :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
            _other -> String.duplicate("0", 64)
          end

        given ->
          given
      end

    %{
      artifact: %{
        "type" => "bitstream",
        "key" => "mister_table_engine",
        "version" => 1,
        "content_hash" => hash,
        "locator" => Keyword.get(opts, :locator, %{"path" => path})
      },
      decoder_opts: Keyword.get(opts, :decoder_opts, %{})
    }
  end

  test "for/1 resolves the bitstream decoder" do
    assert {:ok, Bitstream} = Kind.for(:bitstream)
  end

  test "prepare reads the bitstream and checks its hash", %{path: path} do
    assert {:ok, prepared} = Bitstream.prepare(candidate(path), %{})
    assert prepared.path == path
    assert prepared.loader == "attended"
    assert prepared.generation == Device.status().generation
    assert Bitstream.prepared_digest(prepared, %{}) == prepared.hash
  end

  test "a wrong hash and a missing locator are refused", %{path: path} do
    assert {:error, {:prepared_hash_mismatch, "deadbeef", _actual}} =
             Bitstream.prepare(candidate(path, content_hash: "deadbeef"), %{})

    assert {:error, {:artifact_missing_locator, "path"}} =
             Bitstream.prepare(candidate(path, locator: %{}), %{})
  end

  test "a read that cannot happen is refused" do
    assert {:error, {:bitstream_unreadable, _}} =
             Bitstream.prepare(candidate("/nonexistent/ShiftLeft.rbf"), %{})
  end

  test "attended activation times out when the generation never changes", %{path: path} do
    {:ok, prepared} = Bitstream.prepare(candidate(path), %{})
    generation = Device.status().generation

    assert {:error, {:attended_timeout, ^generation}} =
             Bitstream.activate(prepared, %{decoder_opts: %{"deadline_ms" => 50}})
  end

  test "evaluate without a table image is unknown (I9)", %{path: path} do
    {:ok, prepared} = Bitstream.prepare(candidate(path), %{})

    packet = %AshPromotion.Packet{
      request_id: "bt-1",
      slot_key: "test",
      epoch: 0,
      candidate_id: "candidate-1",
      artifact_digest: "digest",
      needs: [],
      payload: %{}
    }

    assert :unknown = Bitstream.evaluate(prepared, packet, %{})
  end
end
