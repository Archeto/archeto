defmodule Archeto.Agents.WorkerLoginDirsTest do
  # async: false — XDG_CACHE_HOME and the per-provider root seams are global.
  use ExUnit.Case, async: false

  alias Archeto.Agents.{Claude, Codex, Gemini, Grok, Qwen}

  @moduletag :tmp_dir

  # {module, function, the app-env seam that overrides it, the dir's leaf name}
  @providers [
    {Claude.ConfigDir, :path, :worker_config_dir, "worker-claude"},
    {Codex.ConfigDir, :home_root, :worker_codex_home_root, "worker-codex"},
    {Gemini.ConfigDir, :home_root, :worker_agy_home_root, "worker-agy"},
    {Grok.ConfigDir, :home_root, :worker_grok_home_root, "worker-grok"},
    {Qwen.ConfigDir, :home_root, :worker_qwen_home_root, "worker-qwen"}
  ]

  setup %{tmp_dir: cache} do
    prev_xdg = System.get_env("XDG_CACHE_HOME")
    prev = for {_, _, key, _} <- @providers, do: {key, Application.fetch_env(:archeto, key)}

    System.put_env("XDG_CACHE_HOME", cache)
    for {_, _, key, _} <- @providers, do: Application.delete_env(:archeto, key)

    on_exit(fn ->
      if prev_xdg,
        do: System.put_env("XDG_CACHE_HOME", prev_xdg),
        else: System.delete_env("XDG_CACHE_HOME")

      for {key, value} <- prev do
        case value do
          {:ok, v} -> Application.put_env(:archeto, key, v)
          :error -> Application.delete_env(:archeto, key)
        end
      end
    end)

    :ok
  end

  defp resolve({mod, fun, _key, _leaf}), do: apply(mod, fun, [])

  test "a fresh host keeps provider logins under <cache>/archeto (R5)", %{tmp_dir: cache} do
    for {_, _, _, leaf} = p <- @providers do
      assert resolve(p) == Path.join([cache, "archeto", leaf])
    end
  end

  test "a host the R5 move has not reached keeps each login dir where it is (#1804-style)",
       %{tmp_dir: cache} do
    for {_, _, _, leaf} = p <- @providers do
      File.mkdir_p!(Path.join([cache, "arbiter", leaf]))
      assert resolve(p) == Path.join([cache, "arbiter", leaf])
    end
  end

  test "after scripts/migrate-to-archeto.sh the moved dir is used, not the link it left",
       %{tmp_dir: cache} do
    File.mkdir_p!(Path.join(cache, "arbiter"))

    for {_, _, _, leaf} = p <- @providers do
      File.mkdir_p!(Path.join([cache, "archeto", leaf]))
      :ok = File.ln_s(Path.join("../archeto", leaf), Path.join([cache, "arbiter", leaf]))
      assert resolve(p) == Path.join([cache, "archeto", leaf])
    end
  end

  test "an operator override still wins", %{tmp_dir: cache} do
    for {_, _, key, _} = p <- @providers do
      dir = Path.join(cache, "override-#{key}")
      Application.put_env(:archeto, key, dir)
      assert resolve(p) == dir
    end
  end
end
