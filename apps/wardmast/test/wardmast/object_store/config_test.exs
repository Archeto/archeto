defmodule Wardmast.ObjectStore.ConfigTest do
  use ExUnit.Case, async: true

  alias Wardmast.ObjectStore.Config

  @moduletag :tmp_dir

  defp s3_env(extra \\ %{}) do
    Map.merge(
      %{
        "WARDMAST_OBJECT_STORE" => "s3",
        "WARDMAST_OBJECT_STORE_BUCKET" => "arb-data",
        "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID" => "AKIDEXAMPLE",
        "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY" => "secret-inline"
      },
      extra
    )
  end

  describe "backend selection" do
    test "defaults to the local backend rooted under the data home" do
      assert {:ok, %Config{backend: :local, prefix: "", local_root: root}} = Config.from_env(%{})
      assert Path.basename(root) == "objects"
    end

    test "WARDMAST_OBJECT_STORE_PATH overrides the local root and the prefix is normalised" do
      env = %{
        "WARDMAST_OBJECT_STORE" => "local",
        "WARDMAST_OBJECT_STORE_PATH" => "/srv/objs",
        "WARDMAST_OBJECT_STORE_PREFIX" => "/team/a//"
      }

      assert {:ok, %Config{backend: :local, local_root: "/srv/objs", prefix: "team/a"}} =
               Config.from_env(env)
    end

    test "a prefix with . or .. segments is rejected" do
      for prefix <- ["../outside", "a/./b", "a/.."] do
        assert {:error, {:invalid_config, msg}} =
                 Config.from_env(%{"WARDMAST_OBJECT_STORE_PREFIX" => prefix})

        assert msg =~ "WARDMAST_OBJECT_STORE_PREFIX"
      end
    end

    test "an unknown backend is an error naming the variable" do
      assert {:error, {:invalid_config, msg}} =
               Config.from_env(%{"WARDMAST_OBJECT_STORE" => "gcs"})

      assert msg =~ "WARDMAST_OBJECT_STORE"
      assert msg =~ "gcs"
    end
  end

  describe "s3 settings" do
    test "inline credentials, explicit region and endpoint" do
      env =
        s3_env(%{
          "WARDMAST_OBJECT_STORE_ENDPOINT" => "https://minio.internal:9000/",
          "WARDMAST_OBJECT_STORE_REGION" => "eu-west-2",
          "WARDMAST_OBJECT_STORE_SESSION_TOKEN" => "tok"
        })

      assert {:ok, %Config{backend: :s3, s3: s3}} = Config.from_env(env)
      assert s3.bucket == "arb-data"
      assert s3.region == "eu-west-2"
      assert s3.endpoint == "https://minio.internal:9000"
      assert s3.access_key_id == "AKIDEXAMPLE"
      assert s3.secret_access_key == "secret-inline"
      assert s3.session_token == "tok"
    end

    test "a missing bucket is an error" do
      env = Map.delete(s3_env(), "WARDMAST_OBJECT_STORE_BUCKET")
      assert {:error, {:invalid_config, msg}} = Config.from_env(env)
      assert msg =~ "WARDMAST_OBJECT_STORE_BUCKET"
    end

    test "path-style defaults to virtual-hosted for AWS and path-style for a custom endpoint" do
      assert {:ok,
              %Config{s3: %{path_style: false, endpoint: "https://s3.us-east-1.amazonaws.com"}}} =
               Config.from_env(s3_env())

      env = s3_env(%{"WARDMAST_OBJECT_STORE_ENDPOINT" => "http://minio:9000"})
      assert {:ok, %Config{s3: %{path_style: true}}} = Config.from_env(env)
    end

    test "the path-style flag can be forced either way" do
      on = s3_env(%{"WARDMAST_OBJECT_STORE_PATH_STYLE" => "true"})
      assert {:ok, %Config{s3: %{path_style: true}}} = Config.from_env(on)

      off =
        s3_env(%{
          "WARDMAST_OBJECT_STORE_ENDPOINT" => "https://abc.r2.cloudflarestorage.com",
          "WARDMAST_OBJECT_STORE_PATH_STYLE" => "0"
        })

      assert {:ok, %Config{s3: %{path_style: false}}} = Config.from_env(off)
    end

    test "a garbage path-style value is an error", _ do
      env = s3_env(%{"WARDMAST_OBJECT_STORE_PATH_STYLE" => "maybe"})
      assert {:error, {:invalid_config, msg}} = Config.from_env(env)
      assert msg =~ "WARDMAST_OBJECT_STORE_PATH_STYLE"
    end

    test "an unparseable endpoint is an error" do
      env = s3_env(%{"WARDMAST_OBJECT_STORE_ENDPOINT" => "minio:9000"})
      assert {:error, {:invalid_config, msg}} = Config.from_env(env)
      assert msg =~ "WARDMAST_OBJECT_STORE_ENDPOINT"
    end

    test "AWS_REGION is the region fallback, then us-east-1" do
      assert {:ok, %Config{s3: %{region: "ap-south-1"}}} =
               Config.from_env(s3_env(%{"AWS_REGION" => "ap-south-1"}))

      assert {:ok, %Config{s3: %{region: "us-east-1"}}} = Config.from_env(s3_env())
    end

    test "credentials may be left to the ambient AWS chain" do
      env =
        s3_env()
        |> Map.drop([
          "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID",
          "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY"
        ])

      assert {:ok, %Config{s3: %{access_key_id: nil, secret_access_key: nil}}} =
               Config.from_env(env)
    end

    test "only one half of a credential pair is an error" do
      env = Map.delete(s3_env(), "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY")
      assert {:error, {:invalid_config, msg}} = Config.from_env(env)
      assert msg =~ "SECRET_ACCESS_KEY"
    end
  end

  describe "*_REF credentials" do
    test "file: references resolve and win over inline values", %{tmp_dir: dir} do
      id = Path.join(dir, "id")
      secret = Path.join(dir, "secret")
      File.write!(id, "AKIDFROMFILE\n")
      File.write!(secret, "secret-from-file\n")

      env =
        s3_env(%{
          "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID_REF" => "file:" <> id,
          "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY_REF" => "file:" <> secret
        })

      assert {:ok, %Config{s3: s3}} = Config.from_env(env)
      assert s3.access_key_id == "AKIDFROMFILE"
      assert s3.secret_access_key == "secret-from-file"
    end

    test "a broken reference is an error that never carries a value", %{tmp_dir: dir} do
      env =
        s3_env(%{
          "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY_REF" => "file:" <> Path.join(dir, "missing")
        })

      assert {:error, {:invalid_config, msg}} = Config.from_env(env)
      assert msg =~ "WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY_REF"
      refute msg =~ "secret-inline"
    end

    test "a reference that is not a reference is an error" do
      env = s3_env(%{"WARDMAST_OBJECT_STORE_ACCESS_KEY_ID_REF" => "just-a-string"})
      assert {:error, {:invalid_config, msg}} = Config.from_env(env)
      assert msg =~ "WARDMAST_OBJECT_STORE_ACCESS_KEY_ID_REF"
    end
  end

  test "inspect never prints the secret key" do
    {:ok, config} = Config.from_env(s3_env())
    refute inspect(config) =~ "secret-inline"
  end

  describe "current/0" do
    test "is the local default when nothing is configured" do
      assert {:ok, %Config{backend: :local}} = Config.current(env: %{})
    end

    test "carries req options from the application seam" do
      assert {:ok, %Config{s3: %{req_options: [retry: false]}}} =
               Config.current(env: s3_env(), req_options: [retry: false])
    end
  end
end
