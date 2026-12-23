defmodule Archeto.Screenshots.Delivery do
  @moduledoc """
  Where a finished capture leaves the host: the PR/MR description and the ticket's attachments
  (design `docs/design/ui-screenshot-capture.md` §8, §9.6, §10).

  `deliver/2` takes an `Archeto.Screenshots.Capture.result/0` and, in this order:

    1. **Scan gate (fails closed).** Every image of the capture must carry
       `scan: :clean` (set by `Capture` only after `Capture.Safety.scan/2` passed the shot's page
       text) and its file must still hash to the `sha256` recorded at that moment. A missing,
       unknown or failed scan result, or a file that changed since, returns
       `{:error, {:scan_not_clean, why}}` having uploaded and attached **nothing**, for the whole
       capture (a half-scanned capture is not trusted).
    2. **Image checks per image** (`Archeto.Screenshots.ImageGuard`): magic number, dimensions,
       size and a metadata-dropping re-encode. An image that fails is not published: its cell
       reads `image rejected: <why>` and the others go on.
    3. **Per-capture caps** (`limits.max_images`, 40, and `limits.max_capture_bytes`, 24 MiB):
       a capture over either is rejected whole, never truncated. The PR gets a text-only table
       saying so, the ticket gets nothing, and `{:error, {:capture_too_large, why}}` comes back.
    4. **The PR/MR description** through `Archeto.Screenshots.Poster.post/4` (only when the
       context has an adapter and a PR ref). The forge adapters refuse a public or unreadable
       repo unless `hosting.public_repo_ok` is set (`:screenshot_public_repo_blocked`); any other
       hosting failure raises `:screenshot_hosting_blocked`. Both are attention causes on the
       ticket; the table then carries the reason as text.
    5. **Ticket attachments**, one `Archeto.Attachments.create_capture/2` per image (also for a
       public repo: the ticket is the dashboard, not the world), once per head, then
       `Attachments.prune_capture_sets/2` keeps the latest 2 head sets.

  Everything published is the re-encoded bytes from step 2, never the file on disk.

  `ctx`: `:task_id`, `:config` (`Archeto.Screenshots.Config`), and optionally `:adapter`,
  `:mr_ref` (no PR yet: only the attachments are written), `:workspace` and `:repo`. The forge
  adapters read their host, project and token from the calling process, so step 4 runs in a
  process seeded from `workspace`'s effective merge config for `repo`
  (`Archeto.Worker.ReviewCi.call/4`).

  The summary's `unpublished` names every side that has no attachment and why (no image at that
  commit, withheld, rejected, or the ticket refused it), so `attached: 0` is never unexplained.

  A forge or a ticket failure is recorded (attention cause, log) and reported in the result; it
  never turns a capture into a failure, and a delivery failure never fails a merge.
  """

  require Logger

  alias Archeto.Attachments
  alias Archeto.Screenshots.Capture
  alias Archeto.Screenshots.Config
  alias Archeto.Screenshots.ImageGuard
  alias Archeto.Screenshots.Poster
  alias Archeto.Tasks.Attention
  alias Archeto.Tasks.Issue
  alias Archeto.Worker.ReviewCi

  @keep_head_sets 2
  # One description read and write plus up to `max_images` uploads.
  @post_timeout_ms 300_000

  @type ctx :: %{
          required(:task_id) => String.t(),
          required(:config) => Config.t(),
          optional(:adapter) => module() | nil,
          optional(:mr_ref) => String.t() | nil,
          optional(:workspace) => Archeto.Tasks.Workspace.t() | nil,
          optional(:repo) => String.t() | nil
        }
  @type summary :: %{
          posted: non_neg_integer() | nil,
          attached: non_neg_integer(),
          pruned: non_neg_integer(),
          rejected: [String.t()],
          unpublished: [String.t()]
        }

  @spec deliver(Capture.result(), ctx()) ::
          {:ok, summary()} | {:error, {:scan_not_clean | :capture_too_large, String.t()}}
  def deliver(%{pairs: pairs} = result, %{config: %Config{} = config} = ctx) do
    with :ok <- verify_scan(pairs) do
      prepared = prepare(pairs, config)
      images = for {_pair, _role, {:ok, checked}} <- slots(prepared), do: checked

      case check_caps(images, config) do
        :ok -> publish(result, ctx, prepared, config)
        {:error, why} -> reject_whole(result, ctx, prepared, why)
      end
    end
  end

  # ── 1. the scan gate ─────────────────────────────────────────────────────

  defp verify_scan(pairs) do
    bad =
      for pair <- pairs,
          role <- [:before, :after],
          side = Map.fetch!(pair, role),
          side.status == :ok,
          reason = scan_problem(side),
          do: "#{pair.id} #{role}: #{reason}"

    case bad do
      [] ->
        :ok

      [first | _] = all ->
        Logger.warning(
          "Screenshots.Delivery: nothing uploaded, #{length(all)} image(s) without a clean " <>
            "data-safety scan (#{first})"
        )

        {:error, {:scan_not_clean, "#{length(all)} image(s) have no clean scan result: #{first}"}}
    end
  end

  defp scan_problem(%{scan: :clean, file: file, sha256: sha}) do
    case File.read(file) do
      {:ok, data} ->
        if :crypto.hash(:sha256, data) |> Base.encode16(case: :lower) == sha,
          do: nil,
          else: "the file changed after it was scanned"

      {:error, _} ->
        "the scanned file is gone"
    end
  end

  defp scan_problem(%{scan: scan}) when not is_nil(scan), do: "scan result #{inspect(scan)}"
  defp scan_problem(_side), do: "no scan result"

  # ── 2. per-image checks ──────────────────────────────────────────────────

  # Each pair becomes %{pair:, before: slot, after: slot}, a slot being `{:ok, checked}`,
  # `{:rejected, why}` or `{:text, text}` (a side that has no image).
  defp prepare(pairs, config) do
    limits = %{max_image_bytes: Map.get(config.limits, "max_image_bytes", 2_097_152)}

    Enum.map(pairs, fn pair ->
      %{pair: pair, before: slot(pair.before, limits), after: slot(pair.after, limits)}
    end)
  end

  defp slot(%{status: :ok, file: file, name: name}, limits) do
    with {:ok, data} <- File.read(file),
         {:ok, checked} <- ImageGuard.check(data, limits) do
      {:ok, Map.put(checked, :name, name)}
    else
      {:error, {_kind, why}} -> {:rejected, why}
      {:error, posix} -> {:rejected, "unreadable: #{inspect(posix)}"}
    end
  end

  defp slot(side, _limits), do: {:text, Capture.side_text(side)}

  # `{pair, role, slot}` per side. A shot has one pair per viewport and theme, so the pair travels
  # with its slot: its id alone does not identify it.
  defp slots(prepared),
    do: Enum.flat_map(prepared, &[{&1.pair, :before, &1.before}, {&1.pair, :after, &1.after}])

  # ── 3. caps ──────────────────────────────────────────────────────────────

  defp check_caps(images, config) do
    max_images = Map.get(config.limits, "max_images", 40)
    max_bytes = Map.get(config.limits, "max_capture_bytes", 25_165_824)
    bytes = images |> Enum.map(&byte_size(&1.data)) |> Enum.sum()

    cond do
      length(images) > max_images ->
        {:error, "#{length(images)} images; the limit is #{max_images}"}

      bytes > max_bytes ->
        {:error, "#{bytes} bytes of images; the limit is #{max_bytes}"}

      true ->
        :ok
    end
  end

  defp reject_whole(result, ctx, prepared, why) do
    Logger.warning("Screenshots.Delivery #{ctx.task_id}: capture over its limits: #{why}")
    text = "capture over its limits (#{why}); no images were posted"

    pairs =
      Enum.map(prepared, fn p ->
        %{label: p.pair.label, before: cap_cell(p.before, text), after: cap_cell(p.after, text)}
      end)

    _ = post(ctx, result, pairs)
    {:error, {:capture_too_large, why}}
  end

  defp cap_cell({:ok, _checked}, text), do: {:text, text}
  defp cap_cell({:rejected, why}, _text), do: {:text, "image rejected: #{why}"}
  defp cap_cell({:text, _} = cell, _text), do: cell

  # ── 4 + 5. publish ───────────────────────────────────────────────────────

  defp publish(result, ctx, prepared, config) do
    pairs =
      Enum.map(prepared, fn p ->
        %{label: p.pair.label, before: poster_cell(p.before), after: poster_cell(p.after)}
      end)

    posted = post(ctx, result, pairs, config)
    {attached, pruned, refused} = attach(ctx.task_id, result, prepared)

    rejected =
      for {pair, role, {:rejected, why}} <- slots(prepared), do: "#{pair.id} #{role}: #{why}"

    {:ok,
     %{
       posted: posted,
       attached: attached,
       pruned: pruned,
       rejected: rejected,
       unpublished: unpublished(prepared, refused)
     }}
  end

  # `refused`: `{pair, role, why}` for each image the ticket did not take.
  defp unpublished(prepared, refused) do
    for {pair, role, slot} <- slots(prepared),
        why = why_unpublished(slot, pair, role, refused),
        do: "#{pair.id} #{pair.viewport} #{pair.theme} #{role}: #{why}"
  end

  defp why_unpublished({:text, text}, _pair, _role, _refused), do: text
  defp why_unpublished({:rejected, why}, _pair, _role, _refused), do: "image rejected: #{why}"

  defp why_unpublished({:ok, _}, pair, role, refused) do
    Enum.find_value(refused, fn
      {^pair, ^role, why} -> "could not be attached: #{why}"
      _ -> nil
    end)
  end

  defp poster_cell({:ok, checked}), do: %{name: checked.name, data: checked.data}
  defp poster_cell({:rejected, why}), do: {:text, "image rejected: #{why}"}
  defp poster_cell({:text, _} = cell), do: cell

  defp post(ctx, result, pairs, config \\ nil)

  defp post(%{adapter: adapter, mr_ref: ref} = ctx, result, pairs, config)
       when is_atom(adapter) and not is_nil(adapter) and is_binary(ref) and ref != "" do
    config = config || ctx.config

    opts =
      %{
        task_id: ctx.task_id,
        head_sha: result.head_sha,
        public_repo_ok: config.hosting["public_repo_ok"] == true
      }
      |> put_branch(config)

    post = fn -> Poster.post(adapter, ref, pairs, opts) end

    case ReviewCi.call(Map.get(ctx, :workspace), Map.get(ctx, :repo), post, @post_timeout_ms) do
      {:ok, {:ok, %{rows: rows}}} ->
        rows

      # The Poster has already recorded why.
      {:ok, {:error, _reason}} ->
        nil

      {:error, why} ->
        detail = "screenshots for #{ref}: the screenshots table could not be written: #{why}"
        Logger.warning("Screenshots.Delivery #{ctx.task_id}: #{detail}")
        Attention.raise_cause(ctx.task_id, :screenshot_hosting_blocked, detail)
        nil
    end
  end

  defp post(_ctx, _result, _pairs, _config), do: nil

  defp put_branch(opts, config) do
    case get_in(config.hosting, ["github", "branch"]) do
      branch when is_binary(branch) and branch != "" -> Map.put(opts, :assets_branch, branch)
      _ -> opts
    end
  end

  # `{attached, pruned, refused}` (see `unpublished/2`).
  defp attach(task_id, result, prepared) do
    images = for {pair, role, {:ok, checked}} <- slots(prepared), do: {pair, role, checked}

    case Ash.get(Issue, task_id) do
      {:ok, %Issue{} = issue} ->
        if already_attached?(task_id, result.head_sha),
          do: {0, 0, refuse(images, "this head's set is already on the ticket")},
          else: attach_images(issue, result, images)

      _ ->
        Logger.warning("Screenshots.Delivery #{task_id}: the ticket could not be read")
        {0, 0, refuse(images, "the ticket could not be read")}
    end
  end

  defp refuse(images, why), do: for({pair, role, _checked} <- images, do: {pair, role, why})

  defp attach_images(issue, result, images) do
    refused =
      Enum.flat_map(images, fn {pair, role, checked} ->
        case attach_one(issue, result, pair, role, checked) do
          :ok -> []
          {:error, why} -> [{pair, role, why}]
        end
      end)

    pruned = Attachments.prune_capture_sets(issue.id, keep: @keep_head_sets).pruned
    {length(images) - length(refused), pruned, refused}
  end

  defp already_attached?(task_id, head_sha) do
    task_id
    |> Attachments.list()
    |> Enum.any?(
      &(&1.source == "arbiter-capture" and &1.head_sha == head_sha and is_nil(&1.pruned_at))
    )
  end

  defp attach_one(issue, result, pair, role, checked) do
    attrs = %{
      data: checked.data,
      filename: checked.name,
      caption: pair.label,
      role: Atom.to_string(role),
      shot_id: slug(pair.id, 63, "shot"),
      viewport: slug(pair.viewport, 20, "default"),
      theme: slug(pair.theme, 20, "default"),
      capture_id: result.head_sha,
      head_sha: result.head_sha,
      base_sha: result.base_sha
    }

    case Attachments.create_capture(issue, attrs) do
      {:ok, _row} ->
        :ok

      {:error, reason} ->
        why = if is_tuple(reason), do: elem(reason, 1), else: inspect(reason)

        Logger.warning(
          "Screenshots.Delivery #{issue.id}: could not attach #{checked.name}: #{why}"
        )

        {:error, why}
    end
  end

  # The attachment table's key fields are `[a-z0-9-]` slugs.
  defp slug(value, max, fallback) do
    slug =
      value
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, max)
      |> String.trim("-")

    if slug == "", do: fallback, else: slug
  end
end
