defmodule ArchetoWeb.PreviewHook do
  @moduledoc """
  `on_mount` hook that gives a LiveView app-preview state and behaviour
  (`Archeto.Preview`), so the ticket page, the worker page and the worker list
  share one implementation instead of three copies of the same handlers.

    * `on_mount {ArchetoWeb.PreviewHook, :ticket}` — for a page about one
      ticket (route param `:id` or `:task_id`). Assigns `:preview` (the
      `Archeto.Preview.overview/1` map), `:preview_busy` and `:preview_error`,
      and handles the `"preview_start"` / `"preview_stop"` events and
      preview change notifications itself. Render with
      `ArchetoWeb.PreviewPanel.preview_panel/1`.
    * `on_mount {ArchetoWeb.PreviewHook, :list}` — assigns `:previews`, every
      preview, kept live; handles `"preview_stop"` with a `task_id` value.
      Render with `ArchetoWeb.PreviewPanel.preview_list/1`.

  The state is read once the socket is connected (the first, static render
  shows nothing), and re-read asynchronously on every preview change and on
  lifecycle events for the ticket.

  Starting runs off the LiveView process (a checkout can take seconds), then
  reports back; the row's own transitions (starting → running / failed) arrive
  over `Archeto.Preview.topic/0`.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, start_async: 3]

  alias Archeto.Preview
  alias Archeto.Worker.ReviewGate

  def on_mount(:ticket, params, _session, socket) do
    task_id = params["task_id"] || params["id"]
    if connected?(socket), do: Phoenix.PubSub.subscribe(Archeto.PubSub, Preview.topic())

    socket =
      socket
      |> assign(:preview_task_id, task_id)
      |> assign(:preview_busy, false)
      |> assign(:preview_error, nil)
      |> assign(:preview, nil)
      |> attach_hook(:preview_events, :handle_event, &ticket_event/3)
      |> attach_hook(:preview_info, :handle_info, &ticket_info/2)
      |> attach_hook(:preview_async, :handle_async, &ticket_async/3)
      |> load_async(task_id)

    {:cont, socket}
  end

  def on_mount(:list, _params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Archeto.PubSub, Preview.topic())

    socket =
      socket
      |> assign(:previews, if(connected?(socket), do: load_list([]), else: []))
      |> attach_hook(:preview_list_events, :handle_event, &list_event/3)
      |> attach_hook(:preview_list_info, :handle_info, &list_info/2)

    {:cont, socket}
  end

  # Read and reload off the LiveView process: the page decides when it is ready,
  # and a preview lookup must never block mount or event handling on git/DB.
  # Trapping exits lets an in-flight DB query finish cleanly if the view closes
  # mid-read (avoiding a broken sandbox checkout in tests); matching ^view
  # ensures normal exits from Port/System.cmd inside overview/1 are ignored.
  defp load_async(socket, nil), do: socket

  defp load_async(socket, task_id) do
    if connected?(socket) do
      view = self()
      start_async(socket, :preview_load, fn -> load_overview_task(view, task_id) end)
    else
      socket
    end
  end

  defp load_overview_task(view, task_id) do
    Process.flag(:trap_exit, true)
    result = Preview.overview(task_id)

    receive do
      {:EXIT, ^view, _reason} -> exit(:shutdown)
    after
      0 -> result
    end
  end

  defp ticket_async(:preview_load, {:ok, overview}, socket),
    do: {:halt, assign(socket, :preview, overview)}

  # A failed read leaves the panel as it was (the page keeps working).
  defp ticket_async(:preview_load, {:exit, _reason}, socket), do: {:halt, socket}
  defp ticket_async(_name, _result, socket), do: {:cont, socket}

  defp load_list(fallback) do
    Preview.list()
  rescue
    _ -> fallback
  catch
    :exit, _ -> fallback
  end

  # ---- ticket page ---------------------------------------------------------

  defp ticket_event("preview_start", _params, socket) do
    task_id = socket.assigns.preview_task_id
    lv = self()

    {:ok, _} =
      Task.Supervisor.start_child(Archeto.TaskSupervisor, fn ->
        send(lv, {:preview_start_result, Preview.start(task_id)})
      end)

    {:halt, socket |> assign(:preview_busy, true) |> assign(:preview_error, nil)}
  end

  defp ticket_event("preview_stop", _params, socket) do
    task_id = socket.assigns.preview_task_id
    Task.Supervisor.start_child(Archeto.TaskSupervisor, fn -> Preview.stop(task_id) end)
    {:halt, assign(socket, :preview_busy, true)}
  end

  defp ticket_event(_event, _params, socket), do: {:cont, socket}

  defp ticket_info(:previews_changed, socket) do
    {:halt,
     socket
     |> assign(:preview_busy, false)
     |> load_async(socket.assigns.preview_task_id)}
  end

  defp ticket_info({:preview_start_result, result}, socket) do
    error =
      case result do
        {:ok, _} -> nil
        {:error, reason} -> reason |> Preview.error() |> elem(1)
      end

    {:halt,
     socket
     |> assign(:preview_busy, false)
     |> assign(:preview_error, error)
     |> load_async(socket.assigns.preview_task_id)}
  end

  defp ticket_info(
         {:task_lifecycle, _event, %{id: id}},
         %{assigns: %{preview_task_id: id}} = socket
       )
       when is_binary(id) do
    {:cont, load_async(socket, id)}
  end

  defp ticket_info(
         {:worker_lifecycle, _event, %{task_id: worker_task_id}},
         %{assigns: %{preview_task_id: id}} = socket
       )
       when is_binary(worker_task_id) and is_binary(id) do
    if ReviewGate.base_task_id(worker_task_id) == id do
      {:cont, load_async(socket, id)}
    else
      {:cont, socket}
    end
  end

  defp ticket_info(
         {:pull_request, _event, id},
         %{assigns: %{preview_task_id: id}} = socket
       )
       when is_binary(id) do
    {:cont, load_async(socket, id)}
  end

  defp ticket_info(_msg, socket), do: {:cont, socket}

  # ---- list ----------------------------------------------------------------

  defp list_event("preview_stop", %{"task_id" => task_id} = params, socket) do
    repo_opts = if repo = params["repo"], do: [repo: repo], else: []

    Task.Supervisor.start_child(Archeto.TaskSupervisor, fn ->
      Preview.stop(task_id, repo_opts)
    end)

    {:halt, socket}
  end

  defp list_event(_event, _params, socket), do: {:cont, socket}

  defp list_info(:previews_changed, socket),
    do: {:halt, assign(socket, :previews, load_list(socket.assigns.previews))}

  defp list_info(_msg, socket), do: {:cont, socket}
end
