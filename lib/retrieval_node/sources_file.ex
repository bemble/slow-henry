defmodule RetrievalNode.SourcesFile do
  @moduledoc """
  `sources.toml` is the source of truth for the git repos, the Jira projects
  and the Google Drive scope that are indexed. It lives in the data dir (`DATA_DIR/sources.toml`,
  git-ignored: it names private repos and Drive ids; `SOURCES_FILE`
  overrides the path); `sources.example.toml` is the template.

      [[git]]
      name = "adr"                                  # display name; sets the mirror slug at creation
      url = "https://github.com/my-org/adr.git"     # clone URL (the source identity)
      # active = false                              # keep indexed chunks, stop syncing
      # exclude = ["docs/*", "!docs/adr"]           # .gitignore-style (Ingest.PathFilter)
      # pull_requests = true                        # also index merged PRs (default false)
      # open_pull_requests = true                   # and open ones, with pull_requests (default false)
      # bot_pull_requests = true                    # and open ones bots opened, with open_pull_requests (default false)
      # issues = true                               # also index issues, open and closed (default false)
      # releases = true                             # also index releases, with the PRs they contain (default false)
      # max_age = "2y"                              # drop non-code data (PRs, issues, releases) older than this: <n>d|w|m|y (Ingest.MaxAge)

      [[jira]]
      project = "CLOUD"                             # project key (the source identity)
      # active = false
      # assignee = true                             # also index the assignee (default false)
      # reporter = true                             # also index the reporter (default false)
      # parent = true                               # also index the parent / epic (default false)

      [drive]
      my_drive = true                               # Docs you own (default true)
      shared_with_me = true                         # Docs shared directly with you (default false)
      include = ["0AbC...", "1xYz..."]              # shared drive or folder ids
      # active = false

      [[drive.include_labels]]                      # label filters, all must pass
      label = "Classification"                      # Drive label title
      values = ["Public", "Internal"]               # its indexable choices
      unlabeled = true                              # docs without it pass too (default false)

  Drive docs are filtered by their labels (see `Ingest.DrivePolicy`). With
  no `include_labels`, the filter is the one above; `include_labels = []`
  filters nothing.

  A git `name` becomes the mirror directory and the `repo` slug on chunks (and
  in MCP `list_repos`) when the source is created. Renaming a source later only
  changes its display name: the original slug is pinned in
  `config["mirror_slug"]`, which the file never sets nor clears. A new entry may
  not reuse any existing git source's slug (a changed url is a new source, so it
  needs a new name).

  `apply/1` aligns the `sources` table with the file — at boot and on every
  change by `SourcesFile.Watcher`, or by hand with `mix rn.sources`:

    * an entry with no matching source is **added** and gets its first sync;
    * a known one whose name, `active` flag or options differ is
      **updated**; re-activation, or a changed scope, triggers a sync;
    * a git, Jira or Drive source in the database but no longer in the file is
      **deactivated** — never deleted, so its chunks stay searchable and
      putting it back resumes from its cursor.

  The Sources editor (`RetrievalNodeWeb.SourcesEditLive`) writes the file
  with `save/3` (`encode/1`, which does not keep comments), then lets the
  watcher apply it.

  Jira projects are synced with the credentials entered on the Settings
  page (`Jira.Credentials`).
  """

  import Ecto.Query

  alias RetrievalNode.Ingest.{DrivePolicy, MaxAge, PathFilter}

  alias RetrievalNode.Ingest.Workers.{
    DriveSync,
    IssueSync,
    JiraSync,
    PullRequestSync,
    ReleaseSync,
    RepoSync
  }

  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.{Source, SyncState}
  alias RetrievalNode.TomlWriter

  @file_name "sources.toml"
  @managed_types [:git_repo, :jira_project, :drive_folder]
  @drive_identifier "drive:me"
  # One optional leading dot (GitHub's org-profile repo is `.github`), then an
  # alphanumeric: `.`, `..`, `./x` and `../x` stay rejected. The name is also the
  # default mirror slug; GitMirror.mirror_path/1 adds Path.safe_relative/1.
  @name_format ~r/\A\.?[A-Za-z0-9][A-Za-z0-9._-]*\z/
  @url_schemes ~w(https:// http:// ssh:// git:// file://)
  @drive_id_format ~r/\A[A-Za-z0-9_-]+\z/
  @project_key_format ~r/\A[A-Z][A-Z0-9_]*\z/
  @jira_options ~w(assignee reporter parent)
  # The boolean GitHub options of a git source.
  @github_options ~w(pull_requests open_pull_requests bot_pull_requests issues releases)
  @header """
  # Sources indexed by Slow Henry (git repos, Jira projects, Google Drive),
  # written by the Sources editor (/sources/edit). Hand edits work too, but the
  # editor does not keep comments. Format and rules: RetrievalNode.SourcesFile.
  """

  @typedoc "A source as the file wants it."
  @type entry :: %{
          source_type: :git_repo | :jira_project | :drive_folder,
          identifier: String.t(),
          name: String.t(),
          active: boolean(),
          config: map()
        }
  @type change ::
          {:add, entry()}
          | {:update, Source.t(), entry()}
          | {:deactivate, Source.t()}
          | {:unchanged, Source.t()}

  @doc "The optional Jira fields a `[[jira]]` project can index."
  def jira_options, do: @jira_options

  @doc "The identifier of the (single) Drive source."
  def drive_identifier, do: @drive_identifier

  @doc "The file to read: `SOURCES_FILE` if set, else `<data dir>/sources.toml`."
  def default_path,
    do: System.get_env("SOURCES_FILE") || Path.join(RetrievalNode.data_dir(), @file_name)

  @doc "Reads and validates the file."
  @spec load(Path.t()) :: {:ok, [entry()]} | {:error, String.t()}
  def load(path) do
    with {:ok, body} <- read(path),
         {:ok, doc} <- decode(path, body) do
      parse(doc)
    else
      {:error, :enoent} ->
        {:error, "cannot read #{path}: no such file (copy sources.example.toml there)"}

      error ->
        error
    end
  end

  @doc """
  Like `load/1`, plus the SHA-256 of the bytes read, to pass back to
  `save/3`. A missing file reads as no entries with a nil hash.
  """
  @spec load_with_hash(Path.t()) :: {:ok, [entry()], String.t() | nil} | {:error, String.t()}
  def load_with_hash(path) do
    with {:ok, body} <- read(path),
         {:ok, doc} <- decode(path, body),
         {:ok, entries} <- parse(doc) do
      {:ok, entries, hash(body)}
    else
      {:error, :enoent} -> {:ok, [], nil}
      error -> error
    end
  end

  @doc "The hash `load_with_hash/1`, `save/3` and the watcher compare."
  def hash(body), do: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

  @doc """
  Writes `entries` to `path` (temp file + rename) if the file still has
  `expected_hash` (nil: still missing), i.e. nobody changed it since it was
  read. Returns the new hash, `{:error, :conflict}`, or the validation or
  write error — the file is left as it was then.
  """
  @spec save(Path.t(), [entry()], String.t() | nil) ::
          {:ok, String.t()} | {:error, :conflict | String.t()}
  def save(path, entries, expected_hash) do
    body = encode(entries)

    with {:ok, doc} <- decode(path, body),
         {:ok, _entries} <- parse(doc),
         :ok <- unchanged(path, expected_hash),
         :ok <- write_file(path, body) do
      {:ok, hash(body)}
    end
  end

  # A read-only mount, or a single-file bind mount (which can't be renamed
  # over), fails here.
  # sobelow: the operator's sources.toml path, as for read/1.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(path, body) do
    tmp = path <> ".tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, body),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, "cannot write #{path}: #{:file.format_error(reason)}"}
    end
  end

  # sobelow: the operator's sources.toml path, as for read/1.
  # sobelow_skip ["Traversal.FileModule"]
  defp unchanged(path, expected_hash) do
    current =
      case File.read(path) do
        {:ok, body} -> hash(body)
        {:error, _} -> nil
      end

    if current == expected_hash, do: :ok, else: {:error, :conflict}
  end

  @doc """
  The file for `entries`: `[[git]]` tables in order, then `[[jira]]`, then
  `[drive]`. Only
  options that differ from their default are written, except Drive's scope
  and label filters.
  """
  @spec encode([entry()]) :: String.t()
  def encode(entries) do
    by_type = Enum.group_by(entries, & &1.source_type)

    tables =
      Enum.map(by_type[:git_repo] || [], &git_table/1) ++
        Enum.map(by_type[:jira_project] || [], &jira_table/1) ++
        Enum.map(by_type[:drive_folder] || [], &drive_table/1)

    Enum.join([@header | tables], "\n")
  end

  defp git_table(e) do
    table("[[git]]", [
      {"name", e.name},
      {"url", e.identifier},
      {"active", if(e.active, do: nil, else: false)},
      {"exclude", e.config["exclude"]},
      {"pull_requests", e.config["pull_requests"]},
      {"open_pull_requests", e.config["open_pull_requests"]},
      {"bot_pull_requests", e.config["bot_pull_requests"]},
      {"issues", e.config["issues"]},
      {"releases", e.config["releases"]},
      {"max_age", e.config["max_age"]}
    ])
  end

  defp jira_table(e) do
    table(
      "[[jira]]",
      [{"project", e.identifier}, {"active", if(e.active, do: nil, else: false)}] ++
        for(o <- @jira_options, do: {o, e.config[o]})
    )
  end

  defp drive_table(e) do
    table("[drive]", [
      {"my_drive", e.config["my_drive"]},
      {"shared_with_me", e.config["shared_with_me"] == true},
      {"include", e.config["include"]},
      {"active", if(e.active, do: nil, else: false)},
      {"include_labels", if(DrivePolicy.label_filters(e.config) == [], do: [])}
    ]) <> Enum.map_join(DrivePolicy.label_filters(e.config), &label_table/1)
  end

  defp label_table(filter) do
    "\n" <>
      table("[[drive.include_labels]]", [
        {"label", filter["label"]},
        {"values", filter["values"]},
        {"unlabeled", if(filter["unlabeled"], do: true)}
      ])
  end

  defp table(header, pairs) do
    lines = for {k, v} <- pairs, not is_nil(v), do: "#{k} = #{TomlWriter.value(v)}"
    Enum.join([header | lines], "\n") <> "\n"
  end

  @doc "Validates an already-decoded TOML document."
  @spec parse(map()) :: {:ok, [entry()]} | {:error, String.t()}
  def parse(doc) do
    with :ok <- known_sections(doc),
         {:ok, raw} <- git_tables(doc),
         {:ok, git} <- collect(raw),
         :ok <- unique(git, :name),
         :ok <- unique(git, :identifier),
         {:ok, raw_jira} <- jira_tables(doc),
         {:ok, jira} <- collect_jira(raw_jira),
         :ok <- unique(jira, :identifier),
         {:ok, drive} <- drive_entry(Map.get(doc, "drive")) do
      {:ok, git ++ jira ++ List.wrap(drive)}
    end
  end

  @doc """
  What `apply/1` would do, without writing anything. Errors when an added
  git entry's name is already the mirror slug of an existing git source.
  """
  @spec plan([entry()]) :: {:ok, [change()]} | {:error, String.t()}
  def plan(entries) do
    existing = Repo.all(from s in Source, where: s.source_type in ^@managed_types)
    by_key = Map.new(existing, &{{&1.source_type, &1.identifier}, &1})
    wanted = MapSet.new(entries, &{&1.source_type, &1.identifier})

    planned = Enum.map(entries, &plan_entry(&1, by_key))

    retired =
      for s <- existing,
          s.active,
          not MapSet.member?(wanted, {s.source_type, s.identifier}),
          do: {:deactivate, s}

    with :ok <- check_slugs(planned, existing) do
      {:ok, planned ++ retired}
    end
  end

  defp plan_entry(entry, by_key) do
    case Map.fetch(by_key, {entry.source_type, entry.identifier}) do
      :error -> {:add, entry}
      {:ok, s} -> if same?(s, entry), do: {:unchanged, s}, else: {:update, s, entry}
    end
  end

  defp same?(s, e),
    do: s.name == e.name and s.active == e.active and file_config(s.config) == e.config

  # The part of a source's config the file owns: everything but the pinned slug.
  defp file_config(config), do: Map.delete(config || %{}, "mirror_slug")

  defp check_slugs(planned, existing) do
    by_slug =
      for s <- existing, s.source_type == :git_repo, into: %{}, do: {Source.mirror_slug(s), s}

    Enum.find_value(planned, :ok, fn
      {:add, %{source_type: :git_repo} = e} -> slug_conflict(e, Map.get(by_slug, e.name))
      _ -> nil
    end)
  end

  defp slug_conflict(_entry, nil), do: nil

  defp slug_conflict(e, s) do
    state = if s.active, do: "active", else: "inactive"

    {:error,
     "name #{inspect(e.name)} is already the mirror slug of #{s.identifier} " <>
       "(#{state}); a changed url is a new source, so give it a new name"}
  end

  @doc """
  The slug an update pins into `config["mirror_slug"]`, or `nil` when the name
  is unchanged, a slug is already pinned, or the source is not a git repo.
  """
  @spec pinned_slug(Source.t(), entry()) :: String.t() | nil
  def pinned_slug(%Source{source_type: :git_repo} = s, e) do
    if s.name != e.name and is_nil(Map.get(s.config || %{}, "mirror_slug")),
      do: Source.mirror_slug(s)
  end

  def pinned_slug(%Source{}, _e), do: nil

  @doc """
  Applies `plan/1` in one transaction. The sync jobs for every added or
  re-activated source (and a full pass when its scope changed) are inserted
  inside that same transaction, so a failed enqueue rolls the source writes
  back. A source that is not `Source.syncable?/1` (e.g. `policy: :deny`) is
  written but not enqueued. Requires a running Oban instance.
  """
  @spec apply([entry()]) :: {:ok, [change()]} | {:error, term()}
  def apply(entries) do
    with {:ok, changes} <- plan(entries),
         {:ok, _} <- Repo.transaction(fn -> Enum.each(changes, &write_and_enqueue!/1) end) do
      {:ok, changes}
    end
  end

  defp write_and_enqueue!(change) do
    case write(change) do
      {:ok, source} -> for job <- sync_jobs(change), do: enqueue!(source, job)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp write({:add, e}) do
    %Source{}
    |> Source.create_changeset(Map.take(e, [:source_type, :identifier, :name, :active, :config]))
    |> Repo.insert()
  end

  # The file's config replaces the stored one, except for the pinned slug,
  # which is kept (or pinned now, on a rename).
  defp write({:update, s, e}) do
    slug = Map.get(s.config || %{}, "mirror_slug") || pinned_slug(s, e)
    config = if slug, do: Map.put(e.config, "mirror_slug", slug), else: e.config

    s
    |> Source.update_changeset(%{name: e.name, active: e.active, config: config})
    |> Repo.update()
  end

  defp write({:deactivate, s}),
    do: s |> Source.update_changeset(%{active: false}) |> Repo.update()

  defp write({:unchanged, s}), do: {:ok, s}

  # The {worker, extra args} jobs a change calls for.
  defp sync_jobs({:add, %{active: false}}), do: []
  defp sync_jobs({:add, e}), do: [{worker(e), %{}} | github_jobs(%{}, e.config)]

  defp sync_jobs({:update, _s, %{active: false}}), do: []

  defp sync_jobs({:update, s, e}) do
    old = file_config(s.config)

    main =
      cond do
        # A changed scope (Drive include, git exclude, Jira options) affects content that
        # didn't change: re-read everything.
        scope(old) != scope(e.config) -> [{worker(e), %{"mode" => "full"}}]
        not s.active -> [{worker(e), %{}}]
        true -> []
      end

    main ++ github_jobs(if(s.active, do: old, else: %{}), e.config)
  end

  defp sync_jobs(_change), do: []

  # PR sync on any PR option change (or when the source comes back): it
  # reads the options itself, so the same job syncs or stages the deletions
  # of what was turned off. Open PRs (or bot ones) newly on, or a changed
  # `max_age`, clear the PR watermark first: PRs not updated since it would
  # be missed (a narrower window just purges, at that run). (Not a job arg:
  # a sync that snoozes through a backlog re-runs with the same args.)
  defp github_jobs(old, new) do
    pr_job(old, new) ++
      option_job(old, new, "issues", IssueSync, "issues_updated_since") ++
      option_job(old, new, "releases", ReleaseSync, nil)
  end

  defp pr_job(old, new) do
    {old, new} = {pr_options(old), pr_options(new)}
    newly_on? = &(new[&1] and not old[&1])
    age_changed? = old.prs and new.prs and old.max_age != new.max_age

    cond do
      newly_on?.(:open) or newly_on?.(:bots) or age_changed? ->
        [{:reset_watermark, "prs_updated_since"}, {PullRequestSync, %{}}]

      Map.delete(old, :max_age) != Map.delete(new, :max_age) ->
        [{PullRequestSync, %{}}]

      true ->
        []
    end
  end

  # The PR options in effect: each boolean needs the one before it.
  defp pr_options(config) do
    prs = config["pull_requests"] == true
    open = prs and config["open_pull_requests"] == true

    %{
      prs: prs,
      open: open,
      bots: open and config["bot_pull_requests"] == true,
      max_age: config["max_age"]
    }
  end

  # The `option`'s sync (issues, releases) when it is turned on or off (the
  # job purges), or when `max_age` changes while it's on: re-read from the
  # start, its `watermark` cleared when it has one (releases are all listed
  # each run).
  defp option_job(old, new, option, worker, watermark) do
    on? = &(&1[option] == true)

    cond do
      on?.(old) and on?.(new) and old["max_age"] != new["max_age"] ->
        if(watermark, do: [{:reset_watermark, watermark}], else: []) ++ [{worker, %{}}]

      on?.(old) != on?.(new) ->
        [{worker, %{}}]

      true ->
        []
    end
  end

  defp scope(config), do: Map.drop(config, ["max_age" | @github_options])

  defp worker(%{source_type: :drive_folder}), do: DriveSync
  defp worker(%{source_type: :jira_project}), do: JiraSync
  defp worker(_entry), do: RepoSync

  defp enqueue!(source, {:reset_watermark, key}) do
    from(s in SyncState,
      where: s.source_id == ^source.id,
      update: [set: [cursor: fragment("? - ?::text", s.cursor, ^key)]]
    )
    |> Repo.update_all([])
  end

  # A job already waiting for the source (sync workers are unique per source)
  # takes these args when they ask for more ("mode"); plain ones leave it as
  # is.
  defp enqueue!(source, {worker, args}) do
    if Source.syncable?(source) do
      opts =
        if args == %{},
          do: [],
          else: [replace: [available: [:args], scheduled: [:args], retryable: [:args]]]

      case Oban.insert(worker.new(Map.put(args, "source_id", source.id), opts)) do
        {:ok, _job} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end
  end

  # --- reading / validation ---

  # sobelow: `path` is the operator's SOURCES_FILE / sources.toml (or the
  # `mix rn.sources --file` argument), never request input.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    case File.read(path) do
      {:ok, body} ->
        {:ok, body}

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp decode(path, body) do
    case Toml.decode(body) do
      {:ok, doc} -> {:ok, doc}
      {:error, {:invalid_toml, reason}} -> {:error, "#{path}: #{reason}"}
      {:error, reason} -> {:error, "#{path}: #{inspect(reason)}"}
    end
  end

  defp known_sections(doc) do
    case Map.keys(doc) -- ~w(git jira drive) do
      [] -> :ok
      unknown -> {:error, "unknown section(s) #{Enum.join(unknown, ", ")}"}
    end
  end

  defp git_tables(doc) do
    case Map.get(doc, "git", []) do
      list when is_list(list) -> {:ok, list}
      _ -> {:error, "`git` must be an array of tables ([[git]])"}
    end
  end

  defp collect(raw) do
    raw
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, i}, {:ok, acc} ->
      case git_entry(item) do
        {:ok, e} -> {:cont, {:ok, [e | acc]}}
        {:error, msg} -> {:halt, {:error, "[[git]] ##{i}: #{msg}"}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp git_entry(%{"name" => name, "url" => url} = item)
       when is_binary(name) and is_binary(url) do
    active = Map.get(item, "active", true)
    exclude = Map.get(item, "exclude", [])
    options = for o <- @github_options, do: Map.get(item, o, false)
    max_age = Map.get(item, "max_age")
    unknown = Map.keys(item) -- ["name", "url", "active", "exclude", "max_age" | @github_options]

    cond do
      unknown != [] ->
        {:error, "unknown key(s) #{Enum.join(unknown, ", ")}"}

      not Regex.match?(@name_format, name) ->
        {:error, "invalid name #{inspect(name)}"}

      not Enum.any?(@url_schemes, &String.starts_with?(url, &1)) ->
        {:error, "invalid url #{inspect(url)}"}

      error = git_options_error([active | options], exclude, max_age) ->
        {:error, error}

      true ->
        {:ok,
         %{
           source_type: :git_repo,
           identifier: url,
           name: name,
           active: active,
           config: git_config(exclude, Enum.zip(@github_options, options), max_age)
         }}
    end
  end

  defp git_entry(_), do: {:error, "`name` and `url` are required strings"}

  defp git_options_error(booleans, exclude, max_age) do
    cond do
      not Enum.all?(booleans, &is_boolean/1) ->
        "`active`, `pull_requests`, `open_pull_requests`, `bot_pull_requests`, `issues` " <>
          "and `releases` must be true or false"

      not PathFilter.valid?(exclude) ->
        "`exclude` must be a list of path patterns"

      max_age != nil and not MaxAge.valid?(max_age) ->
        "`max_age` must be a number and a unit (d, w, m or y), e.g. \"2y\""

      true ->
        nil
    end
  end

  # Options are stored only when set, so sources configured before they
  # existed don't read as changed.
  defp git_config(exclude, options, max_age) do
    base =
      %{"exclude" => exclude, "max_age" => max_age}
      |> Map.reject(fn {_key, value} -> value in [nil, []] end)

    for {option, true} <- options, into: base, do: {option, true}
  end

  defp jira_tables(doc) do
    case Map.get(doc, "jira", []) do
      list when is_list(list) -> {:ok, list}
      _ -> {:error, "`jira` must be an array of tables ([[jira]])"}
    end
  end

  defp collect_jira(raw) do
    raw
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, i}, {:ok, acc} ->
      case jira_entry(item) do
        {:ok, e} -> {:cont, {:ok, acc ++ [e]}}
        {:error, msg} -> {:halt, {:error, "[[jira]] ##{i}: #{msg}"}}
      end
    end)
  end

  defp jira_entry(%{"project" => project} = item) when is_binary(project) do
    active = Map.get(item, "active", true)
    options = Map.take(item, @jira_options)
    unknown = Map.keys(item) -- ["project", "active" | @jira_options]

    cond do
      unknown != [] ->
        {:error, "unknown key(s) #{Enum.join(unknown, ", ")}"}

      not Regex.match?(@project_key_format, project) ->
        {:error, "invalid project key #{inspect(project)} (e.g. \"CLOUD\")"}

      not Enum.all?([active | Map.values(options)], &is_boolean/1) ->
        {:error,
         "`active`, #{Enum.map_join(@jira_options, ", ", &"`#{&1}`")} must be true or false"}

      true ->
        {:ok,
         %{
           source_type: :jira_project,
           identifier: project,
           name: "Jira: #{project}",
           active: active,
           # Stored only when on, like the git options.
           config: for({k, true} <- options, into: %{}, do: {k, true})
         }}
    end
  end

  defp jira_entry(%{}), do: {:error, "`project` (the project key) is required"}
  defp jira_entry(_), do: {:error, "must be a table"}

  defp drive_entry(nil), do: {:ok, nil}

  defp drive_entry(%{} = item) do
    flags = %{
      my_drive: Map.get(item, "my_drive", true),
      shared_with_me: Map.get(item, "shared_with_me", false),
      include: Map.get(item, "include", []),
      active: Map.get(item, "active", true),
      unknown: Map.keys(item) -- ~w(my_drive shared_with_me include active include_labels)
    }

    with nil <- drive_error(flags),
         {:ok, filters} <-
           label_filters(Map.get(item, "include_labels", DrivePolicy.default_label_filters())) do
      {:ok,
       %{
         source_type: :drive_folder,
         identifier: @drive_identifier,
         name: "Google Drive",
         active: flags.active,
         config: drive_config(flags, filters)
       }}
    else
      {:error, msg} -> {:error, "[drive]: " <> msg}
      msg -> {:error, "[drive]: " <> msg}
    end
  end

  defp drive_entry(_), do: {:error, "`drive` must be a table ([drive])"}

  # Normalized (every key set) so the default compares equal however it is
  # written.
  defp label_filters(filters) when is_list(filters) do
    filters
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, i}, {:ok, acc} ->
      case label_filter(item) do
        {:ok, f} -> {:cont, {:ok, acc ++ [f]}}
        {:error, msg} -> {:halt, {:error, "include_labels ##{i}: #{msg}"}}
      end
    end)
    |> case do
      {:ok, filters} ->
        titles = Enum.map(filters, &String.downcase(&1["label"]))

        if length(Enum.uniq(titles)) == length(titles),
          do: {:ok, filters},
          else: {:error, "duplicate label in `include_labels`"}

      error ->
        error
    end
  end

  defp label_filters(_), do: {:error, "`include_labels` must be an array of tables"}

  defp label_filter(%{} = item) do
    filter = %{
      "label" => Map.get(item, "label"),
      "values" => Map.get(item, "values", []),
      "unlabeled" => Map.get(item, "unlabeled", false)
    }

    case Map.keys(item) -- ~w(label values unlabeled) do
      [] ->
        case label_filter_error(filter) do
          nil -> {:ok, filter}
          msg -> {:error, msg}
        end

      unknown ->
        {:error, "unknown key(s) #{Enum.join(unknown, ", ")}"}
    end
  end

  defp label_filter(_), do: {:error, "must be a table"}

  defp label_filter_error(%{"label" => label, "values" => values, "unlabeled" => unlabeled}) do
    cond do
      not non_blank?(label) ->
        "`label` must be a non-empty string"

      not is_list(values) or not Enum.all?(values, &non_blank?/1) ->
        "`values` must be a list of choice names"

      not is_boolean(unlabeled) ->
        "`unlabeled` must be true or false"

      values == [] and not unlabeled ->
        "matches no doc (no `values` and `unlabeled` is false)"

      true ->
        nil
    end
  end

  defp non_blank?(value), do: is_binary(value) and String.trim(value) != ""

  # shared_with_me and include_labels are only stored when they differ from
  # their default, so sources configured before the options existed don't
  # read as changed (which would queue a full pass).
  defp drive_config(flags, filters) do
    %{"my_drive" => flags.my_drive, "include" => flags.include}
    |> then(&if(flags.shared_with_me == true, do: Map.put(&1, "shared_with_me", true), else: &1))
    |> then(
      &if(filters == DrivePolicy.default_label_filters(),
        do: &1,
        else: Map.put(&1, "include_labels", filters)
      )
    )
  end

  defp drive_error(%{unknown: [_ | _] = unknown}),
    do: "unknown key(s) #{Enum.join(unknown, ", ")}"

  defp drive_error(%{my_drive: my, shared_with_me: shared, active: active})
       when not is_boolean(my) or not is_boolean(shared) or not is_boolean(active),
       do: "`my_drive`, `shared_with_me` and `active` must be true or false"

  defp drive_error(%{include: include} = flags) do
    cond do
      not is_list(include) or not Enum.all?(include, &drive_id?/1) ->
        "`include` must be a list of Drive ids"

      length(Enum.uniq(include)) != length(include) ->
        "duplicate id in `include`"

      not flags.my_drive and not flags.shared_with_me and include == [] ->
        "nothing to index (my_drive and shared_with_me are false and no include)"

      true ->
        nil
    end
  end

  defp drive_id?(id), do: is_binary(id) and Regex.match?(@drive_id_format, id)

  defp identifier_name([%{source_type: :jira_project} | _], :identifier), do: "project"
  defp identifier_name(_entries, :identifier), do: "url"
  defp identifier_name(_entries, key), do: key

  defp unique(entries, key) do
    case entries
         |> Enum.frequencies_by(&Map.fetch!(&1, key))
         |> Enum.find(fn {_, n} -> n > 1 end) do
      nil ->
        :ok

      {value, _} ->
        {:error, "duplicate #{identifier_name(entries, key)} #{inspect(value)}"}
    end
  end
end
