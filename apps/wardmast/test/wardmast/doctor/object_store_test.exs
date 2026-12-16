defmodule Wardmast.Doctor.ObjectStoreTest do
  use ExUnit.Case, async: true

  alias Wardmast.Doctor.ObjectStore, as: Check
  alias Wardmast.ObjectStore.Config
  alias Wardmast.Test.FakeS3

  @moduletag :tmp_dir

  @key_id "AKIDEXAMPLE"
  @secret "doctor-secret"

  defp s3_config(plug, secret \\ @secret) do
    {:ok, config} =
      Config.from_env(
        %{
          "WARDMAST_OBJECT_STORE" => "s3",
          "WARDMAST_OBJECT_STORE_BUCKET" => "arb-data",
          "WARDMAST_OBJECT_STORE_ENDPOINT" => "http://minio.test:9000",
          "WARDMAST_OBJECT_STORE_REGION" => "us-east-1",
          "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID" => @key_id,
          "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY" => secret
        },
        plug: plug
      )

    config
  end

  defp fake do
    FakeS3.start(
      access_key_id: @key_id,
      secret_access_key: @secret,
      region: "us-east-1",
      bucket: "arb-data"
    )
  end

  test "the local default passes and leaves no probe object", %{tmp_dir: dir} do
    {:ok, config} = Config.from_env(%{"WARDMAST_OBJECT_STORE_PATH" => dir})

    assert %{backend: "local", status: "ok", detail: detail} = Check.report(config: config)
    assert detail =~ dir
    assert File.ls!(dir) == []
  end

  test "an unwritable local root fails", %{tmp_dir: dir} do
    blocker = Path.join(dir, "file")
    File.write!(blocker, "x")
    {:ok, config} = Config.from_env(%{"WARDMAST_OBJECT_STORE_PATH" => blocker})

    assert %{backend: "local", status: "fail", detail: detail} = Check.report(config: config)
    assert detail =~ "put"
  end

  test "a reachable, writable bucket passes with put, head and delete", _ do
    {plug, pid} = fake()

    assert %{backend: "s3", status: "ok", detail: detail, bucket: "arb-data"} =
             Check.report(config: s3_config(plug))

    assert detail =~ "arb-data"
    assert FakeS3.objects(pid) == %{}
    assert FakeS3.requests(pid) |> Enum.map(& &1.method) == ["PUT", "HEAD", "DELETE"]
  end

  test "rejected credentials fail and name the step and the S3 code, not a secret" do
    {plug, _pid} = fake()

    assert %{status: "fail", detail: detail} = Check.report(config: s3_config(plug, "wrong"))
    assert detail =~ "put failed on"
    assert detail =~ ": HTTP 403 SignatureDoesNotMatch"
    refute detail =~ "wrong"
  end

  test "a missing bucket fails" do
    {plug, pid} = fake()
    FakeS3.fail_with(pid, {404, "NoSuchBucket"})

    assert %{status: "fail", detail: detail} = Check.report(config: s3_config(plug))
    assert detail =~ ": HTTP 404 NoSuchBucket"
  end

  test "an unreachable endpoint fails" do
    plug = fn conn -> Req.Test.transport_error(conn, :econnrefused) end

    assert %{status: "fail", detail: detail} = Check.report(config: s3_config(plug))
    assert detail =~ "cannot reach the endpoint (:econnrefused)"
  end

  test "a head that disagrees with what was written fails" do
    plug = fn conn ->
      case conn.method do
        "HEAD" ->
          Plug.Conn.send_resp(Plug.Conn.put_resp_header(conn, "content-length", "1"), 200, "")

        _ ->
          Plug.Conn.send_resp(conn, 200, "")
      end
    end

    assert %{status: "fail", detail: detail} = Check.report(config: s3_config(plug))
    assert detail =~ "head failed on"
    assert detail =~ ": head reported 1 bytes for the probe"
  end

  test "a broken configuration fails with the config message" do
    env = %{"WARDMAST_OBJECT_STORE" => "s3"}

    assert %{backend: "s3", status: "fail", detail: detail} = Check.report(env: env)
    assert detail =~ "WARDMAST_OBJECT_STORE_BUCKET"
  end
end
