defmodule Archeto.Worker.AcceptanceChecks do
  @moduledoc """
  Run a ticket's command-verified acceptance items at the head under review
  (bd-mag0uy, `docs/design/story-planning-support.md` §4.2).

  Items come from `Issue.acceptance_checks` (`source: "ticket"`) and from the
  JSON file at `acceptance_checks_path` as committed at that head
  (`source: "repo"`). Every command runs through
  `Archeto.Worker.OfflineCommand`: no network, no credentials, a read-only
  tree.

  ## Which commands are executed

  A ticket item always. A file item only when its `verify` is the same at the
  merge-base (`git merge-base origin/<target> <head>`), or the workspace sets
  `review.trust_branch_verify_commands`; otherwise it is `not_run` and the
  reviewer judges it.

  ## Statuses

  `pass`, `fail`, `unavailable` (the command could not be run at all), `not_run`.
  A command that times out is run once more; a second timeout is a `fail`. "The
  command ran and failed" and "the command could not be run" are never confused:
  only the first is the branch's doing. Waiting for a free node is neither, and
  answers `{:hold, info}`.

  ## `inputs`

  A passing command is evidence, not proof: the branch can edit the test it runs.
  Each command result records whether a file or directory named on the command
  line differs from the merge-base (`changed`, with `changed_paths`),
  does not (`unchanged`), or the command names none (`untraceable`).
  """

  alias Archeto.Nodes.Refusal
  alias Archeto.Redaction
  alias Archeto.Tasks.{AcceptanceItems, Issue, Workspace}
  alias Archeto.Worker.{OfflineCommand, PrepushCheck, PrivateClone}

  @excerpt_bytes 2_048
  @max_file_bytes 1_048_576

  @enforce_keys [:plan]
  defstruct [
    :plan,
    :head_sha,
    :merge_base,
    # Result maps, in the shape `record/1` stores (string keys).
    items: [],
    # Items with neither a command nor `human`: the reviewer's to judge.
    prose: [],
    # Ids of file items changed or removed on the branch (append-only off).
    amended: [],
    # `{source, id} => verify` of the commands to run, and those worth a retry.
    commands: %{},
    retriable: MapSet.new(),
    spent_ms: 0
  ]

  @type t :: %__MODULE__{}

  @type plan :: %{
          items: [map()],
          path: String.t() | nil,
          append_only: boolean(),
          trust_branch_commands: boolean(),
          default_timeout_s: pos_integer(),
          budget_s: pos_integer(),
          short_circuit: boolean()
        }

  @typedoc """
  `:checkout` (the review checkout; nil when there is none), `:head_sha`,
  `:target_branch`, `:placement` (as `OfflineCommand`), `:workspace`, `:repo`,
  `:task_id` and `:runner` (`OfflineCommand.run/2` by default).
  """
  @type ctx :: map()

  @doc "What `task_id` asks to have checked, or `:none` for a ticket without checks."
  @spec plan(String.t(), Workspace.t() | nil) :: {:ok, plan()} | :none
  def plan(task_id, workspace) do
    case Ash.get(Issue, task_id) do
      {:ok, issue} -> plan_for(issue, workspace)
      {:error, _} -> :none
    end
  end

  defp plan_for(issue, workspace) do
    if Issue.acceptance_checks?(issue) do
      config = Workspace.acceptance_check_config(workspace)

      {:ok,
       %{
         items: issue.acceptance_checks || [],
         path: issue.acceptance_checks_path,
         append_only: issue.acceptance_append_only or config.append_only,
         trust_branch_commands: config.trust_branch_commands,
         default_timeout_s: config.verify_timeout_s,
         budget_s: config.verify_budget_s,
         short_circuit: config.short_circuit
       }}
    else
      :none
    end
  end

  @doc "Evaluate every item of `plan` at the head in `ctx`."
  @spec run(plan(), ctx()) :: {:ok, t()} | {:hold, map()}
  def run(plan, ctx), do: execute(discover(plan, ctx), ctx, :all)

  @doc "Run again what was `unavailable` and may work a second time."
  @spec retry(t(), ctx()) :: {:ok, t()} | {:hold, map()}
  # Nothing could be discovered at all: start over.
  def retry(%__MODULE__{merge_base: nil} = outcome, ctx), do: run(outcome.plan, ctx)
  def retry(%__MODULE__{} = outcome, ctx), do: execute(outcome, ctx, outcome.retriable)

  @spec verdict(t()) :: :failed | :unavailable | :clear
  def verdict(%__MODULE__{items: items}) do
    cond do
      Enum.any?(items, &(&1["status"] == "fail")) -> :failed
      Enum.any?(items, &(&1["status"] == "unavailable")) -> :unavailable
      true -> :clear
    end
  end

  @spec retriable?(t()) :: boolean()
  def retriable?(%__MODULE__{retriable: retriable}), do: MapSet.size(retriable) > 0

  @doc "What `review_gate_rounds.check_results` stores."
  @spec record(t()) :: map()
  def record(%__MODULE__{} = outcome) do
    %{
      "head_sha" => outcome.head_sha,
      "merge_base" => outcome.merge_base,
      "items" => outcome.items
    }
  end

  @doc """
  Note on each command result what the earlier rounds saw of it. `rounds` are the
  ticket's earlier `ReviewGate.Round` rows (or maps with `:round`,
  `:fix_round_attempt` and `:check_results`), oldest first. Only live results
  count: an item that never failed here says so.
  """
  @spec with_history(t(), [map()]) :: t()
  def with_history(%__MODULE__{} = outcome, rounds) do
    failures =
      for row <- rounds,
          item <- get_in(row.check_results || %{}, ["items"]) || [],
          item["status"] == "fail",
          reduce: %{} do
        acc -> Map.put_new(acc, key(item), round_label(row))
      end

    items =
      Enum.map(outcome.items, fn
        %{"status" => status} = item when status in ["pass", "fail"] ->
          Map.put(item, "history", history(status, failures[key(item)]))

        item ->
          item
      end)

    %{outcome | items: items}
  end

  defp history("pass", nil), do: "pass (never observed failing)"
  defp history("pass", round), do: "failed in #{round}, passes now"
  defp history("fail", nil), do: "fails; not observed failing before"
  defp history("fail", round), do: "failing since #{round}"

  defp round_label(%{round: round} = row) do
    case Map.get(row, :fix_round_attempt, 0) do
      n when n in [0, nil] -> "round #{round}"
      n -> "round #{round} of fix round #{n}"
    end
  end

  defp key(%{"source" => source, "id" => id}), do: {source, id}

  # ---- discovery -------------------------------------------------------------

  defp discover(plan, ctx) do
    base = %__MODULE__{plan: plan, head_sha: ctx.head_sha}

    case merge_base(ctx) do
      {:ok, merge_base} -> discover_at(%{base | merge_base: merge_base}, ctx)
      {:error, why} -> undiscoverable(base, why)
    end
  end

  # Without a merge-base neither trust nor `inputs` can be told, so nothing runs.
  defp undiscoverable(%{plan: plan} = outcome, why) do
    keys =
      for(item <- plan.items, item["verify"], do: {"ticket", item}) ++
        if(plan.path,
          do: [{"repo", %{"id" => "checks-file", "text" => "`#{plan.path}`", "verify" => nil}}],
          else: []
        )

    items =
      Enum.map(keys, fn {source, item} ->
        item
        |> result(source, "verify")
        |> Map.merge(%{"status" => "unavailable", "reason" => why})
      end)

    %{outcome | items: items, retriable: MapSet.new(items, &key/1)}
  end

  defp discover_at(%{plan: plan} = outcome, ctx) do
    tree = tree(ctx, outcome)
    ticket = Enum.map(plan.items, &{"ticket", &1})
    {repo, failures, amended} = file_items(plan, outcome, ctx)
    base_verify = base_verify(plan, outcome, ctx)

    outcome = %{outcome | items: failures, amended: amended}

    Enum.reduce(ticket ++ repo, outcome, fn {source, item}, acc ->
      add_item(acc, source, item, base_verify, tree)
    end)
  end

  defp add_item(outcome, source, %{"human" => true} = item, _base, _tree) do
    result =
      item
      |> result(source, "human")
      |> Map.merge(%{"status" => "not_run", "reason" => "needs a person"})

    %{outcome | items: outcome.items ++ [result]}
  end

  defp add_item(outcome, source, %{"verify" => nil} = item, _base, _tree),
    do: %{outcome | prose: outcome.prose ++ [Map.put(item, "source", source)]}

  defp add_item(outcome, source, %{"verify" => verify} = item, base_verify, tree) do
    result =
      item
      |> result(source, "verify")
      |> Map.merge(%{"command" => verify["command"], "cwd" => verify["cwd"]})
      |> Map.merge(inputs(verify, tree))

    trusted? =
      source == "ticket" or outcome.plan.trust_branch_commands or
        verify in Map.get(base_verify, item["id"], [])

    if trusted? do
      %{
        outcome
        | items: outcome.items ++ [result],
          commands: Map.put(outcome.commands, {source, item["id"]}, verify)
      }
    else
      result =
        Map.merge(result, %{
          "status" => "not_run",
          "reason" => "the command is new or changed on this branch"
        })

      %{outcome | items: outcome.items ++ [result]}
    end
  end

  defp result(item, source, kind) do
    %{
      "id" => item["id"],
      "source" => source,
      "kind" => kind,
      "text" => item["text"],
      "status" => "pending",
      "exit_code" => nil,
      "duration_ms" => nil,
      "attempts" => 0,
      "inputs" => nil,
      "changed_paths" => [],
      "output_excerpt" => ""
    }
  end

  # ---- the checks file ---------------------------------------------------------

  # `{[{"repo", item}], failure results, amended ids}`.
  defp file_items(%{path: nil}, _outcome, _ctx), do: {[], [], []}

  defp file_items(%{path: path} = plan, outcome, ctx) do
    head = read_items(ctx, outcome.head_sha, path)
    base = read_items(ctx, outcome.merge_base, path)
    changes = changes(base, head)

    items =
      case head do
        {:ok, items, _} -> items |> Enum.uniq_by(& &1["id"]) |> Enum.map(&{"repo", &1})
        _ -> []
      end

    append_only = if plan.append_only, do: append_only_failure(path, changes), else: []

    amended =
      if plan.append_only,
        do: [],
        else: Enum.sort(changes.removed ++ changes.changed)

    {items, file_failure(path, head, plan.append_only) ++ append_only, amended}
  end

  defp read_items(ctx, sha, path) do
    case read_blob(ctx, sha, path) do
      {:ok, content} ->
        case AcceptanceItems.parse_file(content) do
          {:ok, items, duplicates} -> {:ok, items, duplicates}
          {:error, why} -> {:error, why}
        end

      :missing ->
        :missing

      {:error, why} ->
        {:error, why}
    end
  end

  defp file_failure(path, :missing, _append_only),
    do: [failure("checks-file", "verify", path, "`#{path}` is not in the commit under review")]

  defp file_failure(path, {:error, why}, _append_only),
    do: [failure("checks-file", "verify", path, "`#{path}` cannot be read: #{why}")]

  # Under append-only the duplicates are that rule's failure.
  defp file_failure(path, {:ok, _, [_ | _] = ids}, false),
    do: [
      failure(
        "checks-file",
        "verify",
        path,
        "`#{path}` has duplicated ids: #{Enum.join(ids, ", ")}"
      )
    ]

  defp file_failure(_path, _head, _append_only), do: []

  # What the head did to the items of the merge-base, matched by id.
  defp changes(base, head) do
    empty = %{deleted: false, removed: [], changed: [], duplicated: []}

    case {base, head} do
      {{:ok, base_items, _}, :missing} when base_items != [] ->
        %{empty | deleted: true}

      {base, {:ok, items, duplicated}} ->
        before = by_id(base)
        now = by_id({:ok, items, duplicated})

        removed = Enum.reject(Map.keys(before), &Map.has_key?(now, &1))

        changed =
          for {id, item} <- before,
              Map.has_key?(now, id),
              compared(now[id]) != compared(item),
              do: id

        %{
          empty
          | removed: Enum.sort(removed),
            changed: Enum.sort(changed),
            duplicated: duplicated
        }

      _ ->
        empty
    end
  end

  defp by_id({:ok, items, _}), do: items |> Enum.reverse() |> Map.new(&{&1["id"], &1})
  defp by_id(_), do: %{}

  defp compared(item), do: Map.take(item, ["text", "verify", "human"])

  defp append_only_failure(path, changes) do
    said =
      [
        if(changes.deleted, do: "the file was deleted"),
        named("removed", changes.removed),
        named("changed", changes.changed),
        named("duplicated", changes.duplicated)
      ]
      |> Enum.reject(&is_nil/1)

    case said do
      [] ->
        []

      _ ->
        why =
          "`#{path}` is append-only and, compared with the merge-base: " <>
            Enum.join(said, "; ") <> ". Items may be added, not changed or removed."

        [failure("append-only", "append_only", path, why)]
    end
  end

  defp named(_verb, []), do: nil
  defp named(verb, ids), do: "#{verb}: #{Enum.join(ids, ", ")}"

  defp failure(id, kind, path, why) do
    text =
      if kind == "append_only",
        do: "items of `#{path}` are only added",
        else: "the checks file `#{path}` is readable"

    %{"id" => id, "text" => text}
    |> result("repo", kind)
    |> Map.merge(%{"status" => "fail", "output_excerpt" => excerpt(why)})
  end

  # id => the `verify` blocks the merge-base has under it.
  defp base_verify(%{path: nil}, _outcome, _ctx), do: %{}

  defp base_verify(%{path: path}, outcome, ctx) do
    case read_items(ctx, outcome.merge_base, path) do
      {:ok, items, _} -> Enum.group_by(items, & &1["id"], & &1["verify"])
      _ -> %{}
    end
  end

  # ---- execution ---------------------------------------------------------------

  defp execute(%__MODULE__{} = outcome, ctx, which) do
    outcome.items
    |> Enum.filter(&wanted?(&1, outcome, which))
    |> Enum.map(&key/1)
    |> Enum.reduce_while({:ok, outcome}, fn key, {:ok, acc} ->
      case run_item(acc, key, ctx) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:hold, _} = hold -> {:halt, hold}
      end
    end)
  end

  defp wanted?(item, outcome, :all),
    do: item["status"] == "pending" and Map.has_key?(outcome.commands, key(item))

  defp wanted?(item, _outcome, retriable), do: MapSet.member?(retriable, key(item))

  defp run_item(outcome, key, ctx) do
    item = Enum.find(outcome.items, &(key(&1) == key))
    attempt(outcome, item, Map.fetch!(outcome.commands, key), ctx, 0)
  end

  defp attempt(outcome, item, verify, ctx, timeouts) do
    remaining_s = div(outcome.plan.budget_s * 1_000 - outcome.spent_ms, 1_000)

    limit_s =
      min(verify["timeout_s"] || outcome.plan.default_timeout_s, AcceptanceItems.max_timeout_s())

    if remaining_s < 1 do
      {:ok, settle(outcome, item, budget_exhausted(outcome), false)}
    else
      timeout_s = min(limit_s, remaining_s)
      answer = call(ctx, verify, timeout_s)
      {item, duration_ms} = observe(item, answer)
      outcome = %{outcome | spent_ms: outcome.spent_ms + duration_ms}

      case classify(answer, verify, ctx) do
        :hold ->
          {:hold, %{message: "no node has room for the acceptance checks yet"}}

        # Cut short by the round's budget, not by the item's own limit.
        :timeout when timeout_s < limit_s ->
          {:ok, settle(outcome, item, budget_exhausted(outcome), false)}

        :timeout when timeouts == 0 ->
          attempt(outcome, item, verify, ctx, 1)

        verdict ->
          {status, why} = outcome_of(verdict, limit_s)
          {:ok, settle(outcome, item, {status, why}, status == "unavailable")}
      end
    end
  end

  defp outcome_of(:pass, _limit_s), do: {"pass", nil}
  defp outcome_of(:timeout, limit_s), do: {"fail", "timed out twice (#{limit_s}s)"}
  defp outcome_of({:fail, why}, _limit_s), do: {"fail", why}
  defp outcome_of({:unavailable, why}, _limit_s), do: {"unavailable", why}

  defp budget_exhausted(outcome),
    do:
      {"unavailable",
       "the round's time budget for acceptance checks (#{outcome.plan.budget_s}s) was used up"}

  defp settle(outcome, item, {status, why}, retriable?) do
    key = key(item)
    item = item |> Map.put("status", status) |> put_reason(why)

    retriable =
      if retriable?,
        do: MapSet.put(outcome.retriable, key),
        else: MapSet.delete(outcome.retriable, key)

    items = Enum.map(outcome.items, fn i -> if key(i) == key, do: item, else: i end)
    %{outcome | items: items, retriable: retriable}
  end

  defp put_reason(item, nil), do: Map.delete(item, "reason")
  defp put_reason(item, why), do: Map.put(item, "reason", why)

  defp call(ctx, verify, timeout_s) do
    request = %{
      checkout: ctx.checkout,
      command: verify["command"],
      cwd: verify["cwd"],
      timeout_s: timeout_s,
      placement: ctx.placement,
      workspace: ctx.workspace,
      repo: ctx.repo,
      task_id: ctx.task_id
    }

    runner = Map.get(ctx, :runner) || (&OfflineCommand.run/2)
    runner.(request, Map.get(ctx, :runner_opts, []))
  rescue
    e -> {:unavailable, {:runner_crashed, Exception.message(e)}}
  catch
    kind, reason -> {:unavailable, {:runner_crashed, {kind, reason}}}
  end

  defp observe(item, {:ok, result}) do
    {Map.merge(item, %{
       "attempts" => item["attempts"] + 1,
       "exit_code" => result.exit_status,
       "duration_ms" => result.duration_ms,
       "output_excerpt" => excerpt(result.output)
     }), result.duration_ms}
  end

  defp observe(item, _unavailable),
    do: {%{item | "attempts" => item["attempts"] + 1}, 0}

  defp classify({:ok, %{timed_out?: true}}, _verify, _ctx), do: :timeout

  defp classify({:ok, result}, %{"expect" => expect} = verify, ctx) do
    cond do
      matches?(result, expect) ->
        :pass

      result.exit_status in [126, 127] ->
        not_found(result.exit_status, verify, ctx.checkout)

      signature = PrepushCheck.infra_signature(result.output, ctx.checkout) ->
        {:unavailable, signature}

      result.exit_status == expect["exit"] ->
        {:fail, "the output does not contain #{inspect(expect["contains"])}"}

      true ->
        {:fail, "exit #{result.exit_status}, expected #{expect["exit"]}"}
    end
  end

  defp classify({:unavailable, :no_node_capacity}, _verify, _ctx), do: :hold
  defp classify({:unavailable, {:no_node_capacity, _}}, _verify, _ctx), do: :hold

  defp classify({:unavailable, {:node_refused, reason}}, _verify, _ctx) do
    case Refusal.from_start_error(reason) do
      {:ok, refusal} ->
        if Refusal.capacity?(refusal), do: :hold, else: {:unavailable, describe(reason)}

      :error ->
        {:unavailable, describe(reason)}
    end
  end

  # The directory the item names is not in this head: the branch's doing.
  defp classify({:unavailable, {:bad_cwd, cwd}}, _verify, _ctx),
    do: {:fail, "`cwd` #{inspect(cwd)} is not a directory of the checkout"}

  defp classify({:unavailable, reason}, _verify, _ctx), do: {:unavailable, describe(reason)}

  defp describe(:no_sandbox), do: "no usable sandbox on this host"

  defp describe(:needs_test_services),
    do: "the repo declares test services, which the host jail cannot provide"

  defp describe(:no_checkout), do: "there is no review checkout to run in"
  defp describe(reason), do: inspect(reason, limit: 10, printable_limit: 300)

  defp matches?(result, %{"exit" => exit, "contains" => contains}),
    do:
      result.exit_status == exit and
        (is_nil(contains) or String.contains?(result.output, contains))

  # Exit 126/127: the branch's own script, or a tool the sandbox does not have.
  defp not_found(exit_status, verify, checkout) do
    if broken_script?(verify, checkout),
      do: {:fail, "a script of the checkout is missing or not executable"},
      else: {:unavailable, "a tool is missing (exit #{exit_status})"}
  end

  # `./script.sh` (or `sh script.sh`) naming a file the head does not have, or
  # cannot execute: exit 126/127 is then about the branch, not the sandbox.
  defp broken_script?(%{"command" => command, "cwd" => cwd}, checkout) do
    words =
      command |> String.split() |> Enum.drop_while(&Regex.match?(~r/^[A-Za-z_]\w*=/, &1))

    {script, needs_exec?} =
      case words do
        [shell, path | _] when shell in ~w(sh bash dash zsh) -> {path, false}
        [first | _] -> {first, true}
        [] -> {nil, false}
      end

    with true <- is_binary(script) and String.contains?(script, "/"),
         :relative <- Path.type(script) do
      case File.stat(Path.join([checkout, cwd, script])) do
        {:ok, %{type: :regular, mode: mode}} -> needs_exec? and Bitwise.band(mode, 0o111) == 0
        _ -> true
      end
    else
      _ -> false
    end
  end

  # ---- inputs ------------------------------------------------------------------

  # The files and directories the command line names, against what changed.
  defp inputs(verify, tree) do
    case named_paths(verify["command"], verify["cwd"], tree) do
      [] ->
        %{"inputs" => "untraceable", "changed_paths" => []}

      named ->
        case Enum.filter(tree.changed, fn file -> Enum.any?(named, &covers?(&1, file)) end) do
          [] -> %{"inputs" => "unchanged", "changed_paths" => []}
          changed -> %{"inputs" => "changed", "changed_paths" => changed}
        end
    end
  end

  defp covers?({:file, path}, file), do: file == path
  defp covers?({:dir, ""}, _file), do: true
  defp covers?({:dir, path}, file), do: String.starts_with?(file, path <> "/")
  defp covers?({:glob, regex}, file), do: Regex.match?(regex, file)

  defp named_paths(command, cwd, tree) do
    command
    |> String.split(~r/&&|\|\||[;|&\n()]/)
    |> Enum.map_reduce(cwd, fn segment, cwd ->
      words =
        segment |> String.split(~r/[\s<>]+/, trim: true) |> Enum.map(&String.trim(&1, "\""))

      words = Enum.map(words, &String.trim(&1, "'"))

      case words do
        ["cd", dir | _] -> {[], resolve(cwd, dir) || cwd}
        _ -> {segment_paths(words, cwd, tree), cwd}
      end
    end)
    |> elem(0)
    |> Enum.concat()
    |> Enum.uniq()
  end

  defp segment_paths(words, cwd, tree) do
    # A word that is no path (a bare flag, one outside the tree) names nothing.
    found =
      for word <- words,
          value = word_value(word),
          value != nil,
          path = resolve(cwd, value),
          path != nil,
          named = lookup(path, tree),
          do: {value, named}

    # `mix test test/a_test.exs` names the file, not the whole `test/` directory
    # its subcommand happens to share a name with.
    specific? = Enum.any?(found, fn {value, _} -> String.contains?(value, ["/", "."]) end)

    for {value, {kind, _} = named} <- found,
        not (specific? and kind == :dir and not String.contains?(value, ["/", "."])),
        do: named
  end

  defp word_value("-" <> _ = flag) do
    case String.split(flag, "=", parts: 2) do
      [_, value] -> word_value(value)
      _ -> nil
    end
  end

  # A trailing `:42` (or `:42:7`) names a line of the file. Nothing left is no
  # path (it would resolve to the `cwd` and name the whole directory).
  defp word_value(word) do
    case String.replace(word, ~r/(:\d+)+$/, "") do
      "" -> nil
      value -> value
    end
  end

  # `path` relative to the root of the tree ("" is the root), or nil outside it.
  defp resolve(_cwd, "/" <> _), do: nil

  defp resolve(cwd, path) do
    (Path.split(cwd) ++ Path.split(path))
    |> Enum.reduce_while([], fn
      ".", acc -> {:cont, acc}
      "..", [] -> {:halt, nil}
      "..", [_ | rest] -> {:cont, rest}
      segment, acc -> {:cont, [segment | acc]}
    end)
    |> case do
      nil -> nil
      [] -> ""
      segments -> segments |> Enum.reverse() |> Path.join()
    end
  end

  defp lookup(path, tree) do
    cond do
      MapSet.member?(tree.files, path) -> {:file, path}
      MapSet.member?(tree.dirs, path) -> {:dir, path}
      String.contains?(path, ["*", "?"]) -> glob(path, tree)
      true -> nil
    end
  end

  defp glob(pattern, tree) do
    source =
      pattern
      |> Regex.escape()
      |> String.replace("\\*\\*", ".*")
      |> String.replace("\\*", "[^/]*")
      |> String.replace("\\?", "[^/]")

    regex = Regex.compile!("\\A" <> source <> "\\z")
    if Enum.any?(tree.files, &Regex.match?(regex, &1)), do: {:glob, regex}
  end

  # ---- git ---------------------------------------------------------------------

  defp merge_base(%{checkout: checkout, head_sha: head} = ctx)
       when is_binary(checkout) and is_binary(head) do
    target = ctx.target_branch

    ["origin/" <> target, target]
    |> Enum.find_value(fn ref ->
      case git(checkout, ["merge-base", ref, head]) do
        {:ok, out} -> {:ok, String.trim(out)}
        :error -> nil
      end
    end)
    |> case do
      nil -> {:error, "no merge-base with `#{target}` in the review checkout"}
      found -> found
    end
  end

  defp merge_base(_), do: {:error, describe(:no_checkout)}

  # Every file of the head and of the merge-base, their directories, and the
  # files that differ between the two.
  defp tree(ctx, outcome) do
    files =
      [outcome.head_sha, outcome.merge_base]
      |> Enum.flat_map(&paths(ctx.checkout, ["ls-tree", "-r", "-z", "--name-only", &1]))
      |> MapSet.new()

    dirs =
      files
      |> Enum.flat_map(&parents/1)
      |> MapSet.new()
      |> MapSet.put("")

    changed =
      paths(ctx.checkout, [
        "diff",
        "--name-only",
        "-z",
        "--no-renames",
        "--no-ext-diff",
        outcome.merge_base,
        outcome.head_sha
      ])

    %{files: files, dirs: dirs, changed: changed}
  end

  defp parents(path) do
    segments = Path.split(path)

    for n <- 1..(length(segments) - 1)//1, do: segments |> Enum.take(n) |> Path.join()
  end

  defp paths(checkout, args) do
    case git(checkout, args) do
      {:ok, out} -> String.split(out, "\0", trim: true)
      :error -> []
    end
  end

  defp read_blob(ctx, sha, path) do
    spec = sha <> ":" <> path

    case git(ctx.checkout, ["cat-file", "-s", spec]) do
      {:ok, size} ->
        if String.to_integer(String.trim(size)) > @max_file_bytes,
          do: {:error, "larger than #{@max_file_bytes} bytes"},
          else: blob(ctx.checkout, spec)

      :error ->
        :missing
    end
  end

  defp blob(checkout, spec) do
    case git(checkout, ["cat-file", "blob", spec], stderr_to_stdout: false) do
      {:ok, content} -> {:ok, content}
      :error -> {:error, "not a file"}
    end
  end

  defp git(checkout, args, opts \\ [stderr_to_stdout: true]) do
    case PrivateClone.cmd(checkout, args, opts) do
      {out, 0} -> {:ok, out}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # ---- output ------------------------------------------------------------------

  # The last 2 KiB, redacted before the cut so no token is split past its pattern.
  defp excerpt(output) do
    output = output |> String.replace_invalid() |> Redaction.redact_patterns()

    case byte_size(output) do
      size when size <= @excerpt_bytes ->
        output

      size ->
        output
        |> binary_part(size - @excerpt_bytes, @excerpt_bytes)
        |> String.replace_invalid("")
    end
  end
end
