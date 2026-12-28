defmodule Archeto.Mergers.GitlabHostImagesTest do
  use ExUnit.Case, async: false

  alias Archeto.Mergers.Gitlab
  alias Archeto.Mergers.Gitlab.Config

  @ref "!42"
  @env_var "GTE_GITLAB_HOST_IMAGES_TOKEN"
  @project "/api/v4/projects/12345"

  @images [
    %{name: "edit__before.png", data: "PNG-BEFORE"},
    %{name: "edit__after.png", data: "PNG-AFTER"}
  ]

  setup do
    System.put_env(@env_var, "test-gitlab-token")

    Config.put_active(%{
      "host" => "gitlab.com",
      "project_id" => 12_345,
      "credentials_ref" => "env:#{@env_var}",
      "default_target_branch" => "main"
    })

    Archeto.Mergers.Gitlab.Budget.reset()
    Application.put_env(:archeto, :gitlab_visibility_retry_ms, 0)
    Application.put_env(:archeto, :gitlab_budget_sleep, fn _ -> :ok end)

    on_exit(fn ->
      Config.clear()
      System.delete_env(@env_var)
      Application.delete_env(:archeto, :gitlab_visibility_retry_ms)
      Application.delete_env(:archeto, :gitlab_budget_sleep)
      Archeto.Mergers.Gitlab.Budget.reset()
    end)

    :ok
  end

  defp stub(fun), do: Req.Test.stub(Archeto.Mergers.Gitlab.HTTP, fun)
  defp json(conn, status, body), do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

  defp blocked_why do
    assert {:error, {:public_repo_blocked, why}} = Gitlab.host_images(@ref, @images, %{})
    why
  end

  defp visibility_stub(visibility, upload) do
    test = self()

    stub(fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", @project} ->
          json(conn, 200, %{"visibility" => visibility})

        {"POST", @project <> "/uploads"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:upload, Plug.Conn.get_req_header(conn, "private-token"), conn, body})
          upload.(conn, body)
      end
    end)
  end

  test "uploads each image through the project uploads API and returns its URL" do
    visibility_stub("private", fn conn, body ->
      name = if body =~ "PNG-BEFORE", do: "before", else: "after"

      json(conn, 201, %{
        "alt" => name,
        "url" => "/uploads/s3cret/#{name}.png",
        "full_path" => "/grp/proj/uploads/s3cret/#{name}.png",
        "markdown" => "![#{name}](/uploads/s3cret/#{name}.png)"
      })
    end)

    assert {:ok, results} = Gitlab.host_images(@ref, @images, %{})

    assert results == %{
             "edit__before.png" => {:ok, "/uploads/s3cret/before.png"},
             "edit__after.png" => {:ok, "/uploads/s3cret/after.png"}
           }

    assert_received {:upload, ["test-gitlab-token"], conn, body}
    assert [content_type] = Plug.Conn.get_req_header(conn, "content-type")
    assert content_type =~ "multipart/form-data"
    assert body =~ ~s(filename="edit__before.png")
    assert body =~ "image/png"
  end

  test "a failed upload is reported per image with a reason, not skipped" do
    visibility_stub("private", fn conn, body ->
      if body =~ "PNG-BEFORE" do
        json(conn, 413, %{"message" => "File is too big"})
      else
        json(conn, 201, %{"url" => "/uploads/x/after.png"})
      end
    end)

    assert {:ok, results} = Gitlab.host_images(@ref, @images, %{})
    assert {:error, reason} = results["edit__before.png"]
    assert inspect(reason) =~ "too big"
    assert results["edit__after.png"] == {:ok, "/uploads/x/after.png"}
  end

  test "a public project is blocked unless public_repo_ok is set" do
    visibility_stub("public", fn conn, _ -> json(conn, 201, %{"url" => "/uploads/x/a.png"}) end)

    assert blocked_why() == ~s(the project's visibility is "public")
    refute_received {:upload, _, _, _}

    assert {:ok, %{"edit__after.png" => {:ok, _}}} =
             Gitlab.host_images(@ref, @images, %{public_repo_ok: true})
  end

  test "a project-qualified ref reads that project, URL-encoded, with no trailing slash" do
    stub(fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/api/v4/projects/grp%2Fproj"} -> json(conn, 200, %{"visibility" => "private"})
        {"POST", "/api/v4/projects/grp%2Fproj/uploads"} -> json(conn, 201, %{"url" => "/u/a"})
      end
    end)

    assert {:ok, _} = Gitlab.host_images("grp/proj!42", @images, %{})
  end

  test "a non-200 response fails closed and names the status" do
    stub(fn conn -> json(conn, 403, %{"message" => "403 Forbidden"}) end)
    assert blocked_why() == "reading the project returned HTTP 403: 403 Forbidden"
  end

  test "a body with no visibility fails closed and names the missing field" do
    stub(fn conn -> json(conn, 200, %{"id" => 12_345}) end)
    assert blocked_why() == "the project response (HTTP 200) has no `visibility` field"
  end

  test "a non-object body fails closed" do
    stub(fn conn -> Plug.Conn.send_resp(conn, 200, "<html>sign in</html>") end)
    assert blocked_why() == "the project response (HTTP 200) was not a JSON object"
  end

  test "an undecodable body fails closed and names the decode error" do
    stub(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, "{not json")
    end)

    assert blocked_why() == "the project response could not be decoded as JSON"
  end

  test "a transport error fails closed and names it" do
    stub(fn conn -> Req.Test.transport_error(conn, :timeout) end)
    assert blocked_why() == "reading the project failed: timeout"
  end

  for failure <- [502, 429, :timeout] do
    test "#{failure} on the visibility read is retried once" do
      {:ok, reads} = Agent.start_link(fn -> 0 end)

      stub(fn conn ->
        case conn.method do
          "GET" ->
            case {Agent.get_and_update(reads, &{&1, &1 + 1}), unquote(failure)} do
              {0, :timeout} -> Req.Test.transport_error(conn, :timeout)
              {0, status} -> json(conn, status, %{"message" => "nope"})
              _ -> json(conn, 200, %{"visibility" => "private"})
            end

          "POST" ->
            json(conn, 201, %{"url" => "/u/a"})
        end
      end)

      assert {:ok, _} = Gitlab.host_images(@ref, @images, %{})
      assert Agent.get(reads, & &1) == 2
    end
  end

  for {status, expected_reads} <- [{404, 1}, {503, 2}] do
    test "a lasting #{status} fails closed after #{expected_reads} read(s)" do
      {:ok, reads} = Agent.start_link(fn -> 0 end)

      stub(fn conn ->
        Agent.update(reads, &(&1 + 1))
        json(conn, unquote(status), %{"message" => "nope"})
      end)

      assert blocked_why() == "reading the project returned HTTP #{unquote(status)}: nope"
      assert Agent.get(reads, & &1) == unquote(expected_reads)
    end
  end

  test "an internal project is treated like private" do
    visibility_stub("internal", fn conn, _ -> json(conn, 201, %{"url" => "/uploads/x/a.png"}) end)
    assert {:ok, _} = Gitlab.host_images(@ref, @images, %{})
  end

  test "get_description/1 reads just the MR description" do
    stub(fn conn ->
      assert conn.request_path == @project <> "/merge_requests/42"
      json(conn, 200, %{"description" => "the body"})
    end)

    assert {:ok, "the body"} = Gitlab.get_description(@ref)
  end

  test "get_description/1 is nil for an empty description and an error when unreadable" do
    stub(fn conn -> json(conn, 200, %{"description" => nil}) end)
    assert {:ok, nil} = Gitlab.get_description(@ref)

    stub(fn conn -> json(conn, 404, %{"message" => "404 Not found"}) end)
    assert {:error, _} = Gitlab.get_description(@ref)
  end
end
