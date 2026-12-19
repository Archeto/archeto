defmodule Archeto.Attachments.BlobStoreTest do
  use Archeto.DataCase, async: false

  alias Archeto.AttachmentFixture, as: Fixture
  alias Archeto.Attachments
  alias Archeto.Attachments.BlobStore
  alias Archeto.ObjectStore.Config
  alias Archeto.Repo
  alias Archeto.Tasks.Issue
  alias Archeto.Tasks.Workspace
  alias Archeto.Test.FakeS3

  @moduletag :tmp_dir

  @key_id "AKIDEXAMPLE"
  @secret "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:archeto, :attachments)
    Application.put_env(:archeto, :attachments, root: Path.join(dir, "cache"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:archeto, :attachments, previous),
        else: Application.delete_env(:archeto, :attachments)
    end)

    {:ok, ws} = Ash.create(Workspace, %{name: "blob-ws", prefix: "blb"})
    {:ok, issue} = Ash.create(Issue, %{title: "t", workspace_id: ws.id, acceptance: "- ac"})
    {:ok, ws: ws, issue: issue, dir: dir}
  end

  defp use_s3(extra \\ []) do
    {plug, fake} =
      FakeS3.start(
        access_key_id: @key_id,
        secret_access_key: @secret,
        region: "eu-west-2",
        bucket: "arb-data"
      )

    {:ok, config} =
      Config.from_env(
        %{
          "WARDMAST_OBJECT_STORE" => "s3",
          "WARDMAST_OBJECT_STORE_BUCKET" => "arb-data",
          "WARDMAST_OBJECT_STORE_ENDPOINT" => "http://minio.test:9000",
          "WARDMAST_OBJECT_STORE_REGION" => "eu-west-2",
          "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID" => @key_id,
          "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY" => @secret
        },
        plug: plug
      )

    current = Application.get_env(:archeto, :attachments, [])

    Application.put_env(
      :archeto,
      :attachments,
      Keyword.merge(current, [object_store: config] ++ extra)
    )

    fake
  end

  defp key_of(att), do: "attachments/#{att.workspace_id}/#{att.sha256}.png"

  defp cached(att),
    do:
      Path.join([
        Attachments.root(),
        att.workspace_id,
        String.slice(att.sha256, 0, 2),
        "#{att.sha256}.png"
      ])

  describe "S3 backend" do
    test "attach uploads to the store under the content-addressed key", ctx do
      fake = use_s3()
      png = Fixture.png()
      {:ok, att} = Attachments.create(ctx.issue, %{data: png}, source: "worker")

      assert FakeS3.objects(fake) |> Map.keys() == [key_of(att)]
      assert File.exists?(cached(att))
    end

    test "warm read is served from the cache without touching the store", ctx do
      fake = use_s3()
      {:ok, att} = Attachments.create(ctx.issue, %{data: Fixture.png()}, source: "worker")
      before = length(FakeS3.requests(fake))

      assert {:ok, _, _} = Attachments.fetch(att)
      assert length(FakeS3.requests(fake)) == before
    end

    test "cold read fetches from the store and refills the cache", ctx do
      use_s3()
      png = Fixture.png()
      {:ok, att} = Attachments.create(ctx.issue, %{data: png}, source: "worker")
      File.rm!(cached(att))

      assert {:ok, ^png, _} = Attachments.fetch(att)
      assert File.read!(cached(att)) == png
    end

    test "a blob absent from both cache and store reads as missing", ctx do
      fake = use_s3()
      {:ok, att} = Attachments.create(ctx.issue, %{data: Fixture.png()}, source: "worker")
      File.rm!(cached(att))
      :ok = Agent.update(fake, &%{&1 | objects: %{}})

      assert {:error, :missing} = Attachments.read_blob(att)
    end

    test "retention deletes the object and the cached file", ctx do
      fake = use_s3()
      {:ok, att} = Attachments.create(ctx.issue, %{data: Fixture.png()}, source: "worker")
      closed_at = ~U[2026-01-01 00:00:00.000000Z]

      Ecto.Adapters.SQL.query!(
        Repo,
        "UPDATE issues SET state = 'closed', closed_at = ? WHERE id = ?",
        [DateTime.to_iso8601(closed_at), ctx.issue.id]
      )

      assert %{pruned: 1} =
               Attachments.prune_expired(now: DateTime.add(closed_at, 91 * 86_400))

      assert FakeS3.objects(fake) == %{}
      refute File.exists?(cached(att))
    end

    test "the cache is trimmed LRU, and only blobs the store holds are evicted", ctx do
      fake = use_s3(cache_max_bytes: 1)
      {:ok, a} = Attachments.create(ctx.issue, %{data: Fixture.png(4, 3)}, source: "worker")
      {:ok, b} = Attachments.create(ctx.issue, %{data: Fixture.png(5, 3)}, source: "worker")

      # `b` was just filled so it stays; `a` is stored remotely, so it is evicted.
      refute File.exists?(cached(a))
      assert File.exists?(cached(b))
      assert map_size(FakeS3.objects(fake)) == 2

      # A blob the store does not hold is never evicted.
      :ok = Agent.update(fake, &%{&1 | objects: %{}})
      {:ok, c} = Attachments.create(ctx.issue, %{data: Fixture.png(6, 3)}, source: "worker")
      assert File.exists?(cached(c))
      assert File.exists?(cached(b))
    end

    test "migrate/1 copies local blobs and is idempotent", ctx do
      # Attached before the store was configured: local file only.
      {:ok, att} = Attachments.create(ctx.issue, %{data: Fixture.png()}, source: "worker")
      File.write!(cached(att) <> ".1.tmp", "partial")
      fake = use_s3()

      assert {:ok, %{copied: 1, skipped: 0, failed: 0}} = BlobStore.migrate(Attachments.root())
      assert FakeS3.objects(fake) |> Map.keys() == [key_of(att)]
      assert {:ok, %{copied: 0, skipped: 1, failed: 0}} = BlobStore.migrate(Attachments.root())
      assert map_size(FakeS3.objects(fake)) == 1
    end
  end

  describe "Local backend" do
    test "paths and behaviour are unchanged and the store is not used", ctx do
      refute BlobStore.remote?()
      {:ok, att} = Attachments.create(ctx.issue, %{data: Fixture.png()}, source: "worker")

      assert File.exists?(cached(att))
      assert {:ok, _, _} = Attachments.fetch(att)
      File.rm!(cached(att))
      assert {:error, :missing} = Attachments.read_blob(att)
      assert {:error, :local_backend} = BlobStore.migrate(Attachments.root())
    end

    test "key/3 is the documented layout" do
      assert BlobStore.key("ws", "abc", "png") == "attachments/ws/abc.png"
    end
  end
end
