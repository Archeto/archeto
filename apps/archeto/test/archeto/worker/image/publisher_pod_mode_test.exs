defmodule Archeto.Worker.Image.PublisherPodModeTest do
  @moduledoc """
  bd-yprynn: `Image.Publisher` in pod mode. The server image has no podman, skopeo or
  buildah, so the publisher must not reach for one: it names the release's controller
  and worker base images by digest (`Image.PodImages`) and answers a typed
  `{:pod_mode_no_builder, _}` for anything that needs a build, never `podman exited 127`.
  """

  use ExUnit.Case, async: true

  alias Archeto.Worker.Image.Pins
  alias Archeto.Worker.Image.PodImages
  alias Archeto.Worker.Image.Publisher

  @controller_digest "sha256:" <> String.duplicate("a", 64)
  @worker_digest "sha256:" <> String.duplicate("b", 64)

  @moduletag :tmp_dir

  # What the server image really has for podman and skopeo: nothing. Any call is a test failure.
  defp missing_binary(test_pid) do
    fn cmd, args, _opts ->
      send(test_pid, {:ran, cmd, args})
      {"#{cmd}: not found", 127}
    end
  end

  defp registry(missing \\ []) do
    fn conn ->
      case {conn.method, conn.request_path} do
        {"HEAD", "/v2/archeto/archeto-controller/manifests/0.6.72"} ->
          answer(conn, :controller in missing, @controller_digest)

        {"HEAD", "/v2/archeto/archeto-worker-base/manifests/0.6.72"} ->
          answer(conn, :worker in missing, @worker_digest)

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end
  end

  defp answer(conn, true, _digest), do: Plug.Conn.send_resp(conn, 404, "")

  defp answer(conn, false, digest) do
    conn
    |> Plug.Conn.put_resp_header("docker-content-digest", digest)
    |> Plug.Conn.send_resp(200, "")
  end

  setup %{tmp_dir: tmp} do
    server = start_supervised!({Publisher, name: nil, boot: false})

    opts = [
      server: server,
      pod_mode: true,
      config: %{registry: "registry.test/arbiter", insecure?: false},
      runner: missing_binary(self()),
      scratch: Path.join(tmp, "scratch"),
      version: "0.6.72",
      controller_repository: "registry.test/archeto/archeto-controller",
      worker_repository: "registry.test/archeto/archeto-worker-base",
      req_options: [plug: registry()]
    ]

    plan = %{
      tag: "localhost/arbiter-dev/generated-x:abc123def456",
      name: "generated-x",
      hash: "abc123def456",
      containerfile: "FROM scratch",
      build_args: [],
      source: :generated,
      base: %{tag: "localhost/arbiter-dev/base:bbbbbbbbbbbb", hash: "bbbbbbbbbbbb"}
    }

    ctx = %{plan: plan, repo: "vstim", repo_path: "/repo", base: "main", seed_paths: nil}
    {:ok, opts: opts, ctx: ctx, server: server}
  end

  describe "publish_controller/1" do
    test "names the release controller image by digest and never runs a container tool",
         %{opts: opts} do
      assert {:ok, result} = Publisher.publish_controller(opts)
      assert result.ref == "registry.test/archeto/archeto-controller@" <> @controller_digest
      assert result.tag == "0.6.72"
      refute_received {:ran, _, _}
    end

    test "an unpublished release image is a typed error, not an exit code", %{opts: opts} do
      opts = Keyword.put(opts, :req_options, plug: registry([:controller]))

      assert {:error, {:image_not_published, "registry.test/archeto/archeto-controller:0.6.72"}} =
               Publisher.publish_controller(opts)

      refute_received {:ran, _, _}
    end
  end

  describe "publish_worker_base/1" do
    test "names the release worker base image by digest", %{opts: opts, server: server} do
      assert {:ok, result} = Publisher.publish_worker_base(opts)
      assert result.ref == "registry.test/archeto/archeto-worker-base@" <> @worker_digest
      assert [%{kind: :worker_base}] = Publisher.published(server: server)
      refute_received {:ran, _, _}
    end

    test "is :disabled outside pod mode: a primary with a builder builds its own",
         %{opts: opts} do
      assert Publisher.publish_worker_base(Keyword.put(opts, :pod_mode, false)) == :disabled
    end
  end

  describe "ensure_ready/2" do
    test "a run image needs a builder: typed error, no podman call (the missing-binary case)",
         %{opts: opts, ctx: ctx} do
      assert {:error, {:pod_mode_no_builder, detail}} = Publisher.ensure_ready(ctx, opts)
      assert detail.needs == :worker_image
      refute detail.repo_custom?
      refute_received {:ran, _, _}
    end

    test "a repo's own Containerfile or prebuilt image is refused, and says so",
         %{opts: opts, ctx: ctx} do
      for source <- [:repo, :prebuilt] do
        ctx = put_in(ctx.plan.source, source)

        assert {:error, {:pod_mode_no_builder, %{repo_custom?: true} = detail}} =
                 Publisher.ensure_ready(ctx, opts)

        assert PodImages.describe_error({:pod_mode_no_builder, detail}) =~ "own image"
      end

      refute_received {:ran, _, _}
    end

    test "no registry configured is still :disabled", %{opts: opts, ctx: ctx} do
      assert Publisher.ensure_ready(ctx, Keyword.put(opts, :config, %{registry: nil})) ==
               :disabled
    end
  end

  describe "base image pins (Pins.resolve_remote/2)" do
    test "pod mode answers typed, not `podman exited 127`", %{opts: opts} do
      assert {:error, {:pod_mode_no_builder, %{needs: :base_pin}}} =
               Pins.resolve_remote("docker.io/library/debian:trixie-slim", opts)

      refute_received {:ran, _, _}
    end
  end

  describe "the boot task" do
    test "publishes the controller and the worker base without a container tool", %{opts: opts} do
      server =
        start_supervised!(
          {Publisher,
           name: nil, boot: true, boot_delay_ms: 0, boot_opts: Keyword.delete(opts, :server)},
          id: :boot
        )

      opts = Keyword.put(opts, :server, server)
      assert {:ok, _} = Publisher.publish_controller(opts)
      assert {:ok, _} = Publisher.publish_worker_base(opts)

      kinds = server |> then(&Publisher.published(server: &1)) |> Enum.map(& &1.kind)
      assert :controller in kinds and :worker_base in kinds
      refute_received {:ran, _, _}
    end

    test "a sibling image that publishes does not clear another image's failure", %{opts: opts} do
      opts =
        Keyword.put(opts, :req_options, plug: registry([:controller]))

      server =
        start_supervised!(
          {Publisher,
           name: nil, boot: true, boot_delay_ms: 0, boot_opts: Keyword.delete(opts, :server)},
          id: :boot_partial
        )

      opts = Keyword.put(opts, :server, server)
      assert {:error, {:image_not_published, _}} = Publisher.publish_controller(opts)
      assert {:ok, _} = Publisher.publish_worker_base(opts)

      kinds = server |> then(&Publisher.published(server: &1)) |> Enum.map(& &1.kind)
      assert kinds == [:worker_base]
      assert %{controller: error} = Publisher.errors(server: server)
      assert error =~ "image_not_published"
      assert Publisher.last_error(server: server) =~ "controller"
    end
  end
end
