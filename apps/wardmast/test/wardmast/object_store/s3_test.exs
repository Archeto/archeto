defmodule Wardmast.ObjectStore.S3Test do
  # Runs against the in-process `Wardmast.Test.FakeS3` fixture, which verifies
  # every request's SigV4 signature independently. No MinIO container.
  use ExUnit.Case, async: true

  alias Wardmast.ObjectStore
  alias Wardmast.ObjectStore.Config
  alias Wardmast.Test.FakeS3

  @key_id "AKIDEXAMPLE"
  @secret "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

  setup do
    {plug, pid} =
      FakeS3.start(
        access_key_id: @key_id,
        secret_access_key: @secret,
        region: "eu-west-2",
        bucket: "arb-data"
      )

    {:ok, plug: plug, fake: pid}
  end

  defp config(plug, extra \\ %{}) do
    env =
      Map.merge(
        %{
          "WARDMAST_OBJECT_STORE" => "s3",
          "WARDMAST_OBJECT_STORE_BUCKET" => "arb-data",
          "WARDMAST_OBJECT_STORE_ENDPOINT" => "http://minio.test:9000",
          "WARDMAST_OBJECT_STORE_REGION" => "eu-west-2",
          "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID" => @key_id,
          "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY" => @secret
        },
        extra
      )

    {:ok, config} = Config.from_env(env, plug: plug)
    [config: config]
  end

  test "put, head, get, list, delete round-trip with valid signatures", %{plug: plug, fake: fake} do
    opts = config(plug)
    assert :ok = ObjectStore.put("dir/one.txt", "hello", opts)

    assert {:ok, %{key: "dir/one.txt", size: 5, etag: etag, last_modified: %DateTime{}}} =
             ObjectStore.head("dir/one.txt", opts)

    assert etag == Base.encode16(:crypto.hash(:md5, "hello"), case: :lower)
    assert {:ok, "hello"} = ObjectStore.get("dir/one.txt", opts)
    assert {:ok, [%{key: "dir/one.txt", size: 5}]} = ObjectStore.list("dir/", opts)
    assert :ok = ObjectStore.delete("dir/one.txt", opts)
    assert FakeS3.objects(fake) == %{}

    # Path-style: the bucket is in the path, not the host.
    assert [%{host: "minio.test", path: "/arb-data/dir/one.txt"} | _] = FakeS3.requests(fake)
  end

  test "virtual-hosted addressing puts the bucket in the host", %{plug: plug, fake: fake} do
    opts = config(plug, %{"WARDMAST_OBJECT_STORE_PATH_STYLE" => "false"})
    assert :ok = ObjectStore.put("k", "v", opts)
    assert {:ok, "v"} = ObjectStore.get("k", opts)
    assert [%{host: "arb-data.minio.test", path: "/k"} | _] = FakeS3.requests(fake)
  end

  test "keys that need escaping sign and round-trip", %{plug: plug} do
    opts = config(plug)
    keys = ["a b/c+d.txt", "ünï/cödé", "x&y=z", "100%/done"]
    for k <- keys, do: assert(:ok = ObjectStore.put(k, k, opts))
    for k <- keys, do: assert({:ok, ^k} = ObjectStore.get(k, opts))
    assert {:ok, entries} = ObjectStore.list("", opts)
    assert Enum.map(entries, & &1.key) == Enum.sort(keys)
  end

  test "list follows continuation tokens and filters by prefix", %{plug: plug} do
    opts = config(plug)
    for i <- 1..5, do: :ok = ObjectStore.put("logs/#{i}", "x", opts)
    :ok = ObjectStore.put("other", "x", opts)

    assert {:ok, entries} = ObjectStore.list("logs/", opts)
    assert Enum.map(entries, & &1.key) == ~w(logs/1 logs/2 logs/3 logs/4 logs/5)
    assert {:ok, []} = ObjectStore.list("none/", opts)
  end

  test "the configured prefix scopes keys and is stripped from listings", %{
    plug: plug,
    fake: fake
  } do
    opts = config(plug, %{"WARDMAST_OBJECT_STORE_PREFIX" => "install-1"})
    :ok = ObjectStore.put("x/y", "v", opts)
    assert Map.keys(FakeS3.objects(fake)) == ["install-1/x/y"]
    assert {:ok, [%{key: "x/y"}]} = ObjectStore.list("", opts)
  end

  test "stream reads ranged chunks", %{plug: plug, fake: fake} do
    opts = config(plug)
    data = :crypto.strong_rand_bytes(2500)
    :ok = ObjectStore.put("blob", data, opts)

    assert {:ok, stream} = ObjectStore.stream("blob", Keyword.put(opts, :chunk_size, 1000))
    chunks = Enum.to_list(stream)
    assert Enum.map(chunks, &byte_size/1) == [1000, 1000, 500]
    assert IO.iodata_to_binary(chunks) == data

    ranges = for %{headers: %{"range" => r}} <- FakeS3.requests(fake), do: r
    assert ranges == ["bytes=0-999", "bytes=1000-1999", "bytes=2000-2499"]
  end

  test "streaming an empty object yields nothing", %{plug: plug} do
    opts = config(plug)
    :ok = ObjectStore.put("empty", "", opts)
    assert {:ok, stream} = ObjectStore.stream("empty", opts)
    assert Enum.to_list(stream) == []
  end

  test "put of a stream needs content_length and sends an unsigned payload", %{
    plug: plug,
    fake: fake
  } do
    opts = config(plug)
    chunks = Stream.map(1..3, fn i -> String.duplicate("#{i}", 100) end)

    assert {:error, :content_length_required} = ObjectStore.put("s", chunks, opts)
    assert :ok = ObjectStore.put("s", chunks, [content_length: 300] ++ opts)
    assert {:ok, %{size: 300}} = ObjectStore.head("s", opts)

    assert %{headers: %{"x-amz-content-sha256" => "UNSIGNED-PAYLOAD"}} =
             FakeS3.requests(fake) |> Enum.find(&(&1.method == "PUT"))
  end

  test "absent keys: get/head/stream are :not_found, delete is :ok", %{plug: plug} do
    opts = config(plug)
    assert {:error, :not_found} = ObjectStore.get("nope", opts)
    assert {:error, :not_found} = ObjectStore.head("nope", opts)
    assert {:error, :not_found} = ObjectStore.stream("nope", opts)
    assert :ok = ObjectStore.delete("nope", opts)
  end

  test "a wrong secret is an http error with the S3 code, never the body", %{plug: plug} do
    opts = config(plug, %{"WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY" => "not-the-secret"})
    assert {:error, {:http, 403, "SignatureDoesNotMatch"}} = ObjectStore.put("k", "v", opts)
    assert {:error, {:http, 403, "SignatureDoesNotMatch"}} = ObjectStore.get("k", opts)
  end

  test "service errors surface status and code", %{plug: plug, fake: fake} do
    opts = config(plug)
    FakeS3.fail_with(fake, {503, "SlowDown"})
    assert {:error, {:http, 503, "SlowDown"}} = ObjectStore.put("k", "v", opts)
    assert {:error, {:http, 503, "SlowDown"}} = ObjectStore.list("", opts)
    FakeS3.fail_with(fake, {404, "NoSuchBucket"})
    assert {:error, {:http, 404, "NoSuchBucket"}} = ObjectStore.get("k", opts)
  end

  test "an unreachable endpoint is a transport error" do
    plug = fn conn -> Req.Test.transport_error(conn, :econnrefused) end
    assert {:error, {:transport, :econnrefused}} = ObjectStore.put("k", "v", config(plug))
  end

  test "the session token is signed and sent", %{plug: plug, fake: fake} do
    opts = config(plug, %{"WARDMAST_OBJECT_STORE_SESSION_TOKEN" => "sess-tok"})
    assert :ok = ObjectStore.put("k", "v", opts)
    assert [%{headers: %{"x-amz-security-token" => "sess-tok"}} | _] = FakeS3.requests(fake)
  end

  test "file: credential references are used to sign", %{plug: plug} do
    dir = Path.join(System.tmp_dir!(), "s3-ref-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "secret"), @secret <> "\n")

    opts =
      config(plug, %{
        "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY" => "ignored-inline",
        "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY_REF" => "file:" <> Path.join(dir, "secret")
      })

    assert :ok = ObjectStore.put("k", "v", opts)
  end

  describe "over a real socket (Finch/Mint, no Req plug)" do
    test "the whole API works and the Host header signs with its port", %{plug: plug, fake: fake} do
      {:ok, bandit} =
        start_supervised(
          {Bandit,
           plug: {Wardmast.Test.FakeS3Plug, handler: plug},
           ip: :loopback,
           port: 0,
           startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

      {:ok, config} =
        Config.from_env(%{
          "WARDMAST_OBJECT_STORE" => "s3",
          "WARDMAST_OBJECT_STORE_BUCKET" => "arb-data",
          "WARDMAST_OBJECT_STORE_ENDPOINT" => "http://127.0.0.1:#{port}",
          "WARDMAST_OBJECT_STORE_REGION" => "eu-west-2",
          "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID" => @key_id,
          "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY" => @secret
        })

      opts = [config: config]
      data = :crypto.strong_rand_bytes(3000)

      assert :ok = ObjectStore.put("real/a b.bin", data, opts)
      assert {:ok, ^data} = ObjectStore.get("real/a b.bin", opts)
      assert {:ok, %{size: 3000}} = ObjectStore.head("real/a b.bin", opts)
      assert {:ok, [%{key: "real/a b.bin"}]} = ObjectStore.list("real/", opts)

      assert {:ok, stream} =
               ObjectStore.stream("real/a b.bin", Keyword.put(opts, :chunk_size, 1024))

      assert stream |> Enum.to_list() |> IO.iodata_to_binary() == data

      chunks = Stream.map(1..2, fn _ -> String.duplicate("z", 500) end)
      assert :ok = ObjectStore.put("real/streamed", chunks, [content_length: 1000] ++ opts)
      assert {:ok, %{size: 1000}} = ObjectStore.head("real/streamed", opts)

      assert :ok = ObjectStore.delete("real/a b.bin", opts)
      assert {:error, :not_found} = ObjectStore.get("real/a b.bin", opts)
      assert [%{host: "127.0.0.1"} | _] = FakeS3.requests(fake)
    end
  end
end
