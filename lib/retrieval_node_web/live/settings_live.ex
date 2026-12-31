defmodule RetrievalNodeWeb.SettingsLive do
  @moduledoc """
  The app's version, and one tab (`?tab=`) per external service Slow Henry
  talks to: the GitHub App, the Jira API token, Google Drive authorization,
  then "AI": how to add its MCP endpoint to a client, and the embedding
  backend (the Ollama server when `OLLAMA_ENDPOINT` is set). Each tab shows
  whether its service is ready.

  Jira credentials (site, email, API token) are checked against Jira's
  `/myself` before being stored (`RetrievalNode.Jira.Credentials`), through
  the scoped-token gateway when the site refuses the token
  (`Ingest.Jira.connect/1`); the token is never displayed again.

  The MCP URL shown is built from the URL the page was opened with, so it is
  the address this browser reaches the server at (a LAN host, not
  `localhost`, when the server runs elsewhere).

  Ollama's status is probed asynchronously on each visit (version, model
  pulled, a one-text embedding round trip); "Check again" re-probes.

  "Connect" sends the browser to Google's consent screen; Google redirects
  back to `/google/callback` on this same server (a Desktop OAuth client
  accepts any loopback redirect). The code is exchanged there and the refresh
  token stored in `<data dir>/secrets.toml` (`RetrievalNode.Secrets`); it is
  never displayed. "Disconnect" forgets it. `GOOGLE_REFRESH_TOKEN`, when set,
  overrides the stored one.

  When the browser can't reach the redirect (the server runs on another
  machine, so `localhost` is the wrong host), the page that fails to load
  still carries the code in its URL: paste it in the form below instead.

  `state` is a `Phoenix.Token`, so the callback needs no session and works
  whichever host name the page was opened with.
  """
  use RetrievalNodeWeb, :live_view

  alias RetrievalNode.Embedding
  alias RetrievalNode.Embedding.{OllamaImpl, VoyageImpl}
  alias RetrievalNode.GitHub.OAuth, as: GitHubOAuth
  alias RetrievalNode.Google.OAuth
  alias RetrievalNode.Ingest.{Drive, Jira}
  alias RetrievalNode.Jira.Credentials, as: JiraCredentials
  alias RetrievalNode.Repo
  alias RetrievalNode.Retrieval.Source
  alias RetrievalNode.SourcesFile

  @tabs ~w(github jira google ai)

  @state_salt "google-oauth-state"
  @state_max_age 15 * 60

  @impl true
  def mount(_params, _session, socket) do
    ollama? = Embedding.impl() == OllamaImpl

    socket =
      assign(socket,
        page_title: "Settings",
        result: nil,
        paste_form: to_form(%{"url" => ""}),
        ollama?: ollama?,
        voyage?: Embedding.impl() == VoyageImpl,
        ollama: nil,
        profile: Embedding.profile(),
        profiles: RetrievalNode.Inventory.embedding_profiles(),
        github: github_state(),
        device: nil,
        github_error: nil,
        jira: jira_state(),
        jira_form: jira_form(),
        jira_error: nil
      )

    socket = if ollama? and connected?(socket), do: probe_ollama(socket), else: socket

    socket =
      if connected?(socket),
        do: socket |> fetch_github_login() |> fetch_jira_user(),
        else: socket

    {:ok, socket}
  end

  defp jira_state, do: %{source: JiraCredentials.source(), user: nil, checking: false}

  # Prefilled with the stored site and email; never the token.
  defp jira_form do
    {base_url, email} =
      case JiraCredentials.get() do
        {:ok, creds} -> {creds.base_url, creds.email}
        _ -> {"", ""}
      end

    to_form(%{"base_url" => base_url, "email" => email, "api_token" => ""}, as: :jira)
  end

  defp fetch_jira_user(socket) do
    case JiraCredentials.get() do
      {:ok, creds} -> start_async(socket, :jira_user, fn -> Jira.myself(creds) end)
      _ -> socket
    end
  end

  defp github_state,
    do: %{configured: GitHubOAuth.configured?(), source: GitHubOAuth.token_source(), login: nil}

  defp fetch_github_login(socket) do
    if socket.assigns.github.source,
      do: start_async(socket, :github_login, &GitHubOAuth.login/0),
      else: socket
  end

  defp probe_ollama(socket) do
    socket |> assign(ollama: :checking) |> start_async(:ollama, &OllamaImpl.status/0)
  end

  @impl true
  def handle_async(:ollama, {:ok, status}, socket), do: {:noreply, assign(socket, ollama: status)}

  def handle_async(:github_login, {:ok, {:ok, login}}, socket),
    do: {:noreply, update(socket, :github, &Map.put(&1, :login, login))}

  def handle_async(:github_login, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, github_error: "Token rejected: #{inspect(reason)}")}

  def handle_async(:github_login, {:exit, _reason}, socket), do: {:noreply, socket}

  def handle_async(:jira_user, {:ok, {:ok, name}}, socket),
    do: {:noreply, update(socket, :jira, &Map.put(&1, :user, name))}

  def handle_async(:jira_user, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, jira_error: describe_jira(reason))}

  def handle_async(:jira_user, {:exit, _reason}, socket), do: {:noreply, socket}

  # The credentials typed in passed the check: store them.
  def handle_async(:jira_save, {:ok, {:ok, name, creds}}, socket) do
    :ok = JiraCredentials.store(creds)

    {:noreply,
     assign(socket,
       jira: %{jira_state() | user: name},
       jira_form: jira_form(),
       jira_error: nil
     )}
  end

  def handle_async(:jira_save, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, jira: jira_state(), jira_error: describe_jira(reason))}

  def handle_async(:jira_save, {:exit, reason}, socket),
    do: {:noreply, assign(socket, jira: jira_state(), jira_error: describe_jira(reason))}

  def handle_async(:ollama, {:exit, reason}, socket),
    do:
      {:noreply,
       assign(socket,
         ollama: %{reachable: false, error: inspect(reason), endpoint: nil, model: nil}
       )}

  @impl true
  def handle_info(:poll_github, %{assigns: %{device: nil}} = socket), do: {:noreply, socket}

  def handle_info(:poll_github, socket) do
    device = socket.assigns.device

    case GitHubOAuth.poll_device_flow(device.device_code) do
      :ok ->
        socket = assign(socket, device: nil, github: github_state())
        {:noreply, fetch_github_login(socket)}

      :pending ->
        Process.send_after(self(), :poll_github, device.interval * 1000)
        {:noreply, socket}

      {:slow_down, interval} ->
        Process.send_after(self(), :poll_github, interval * 1000)
        {:noreply, assign(socket, device: %{device | interval: interval})}

      {:error, reason} ->
        message =
          case reason do
            "expired_token" -> "The code expired: connect again."
            "access_denied" -> "Access was denied on GitHub."
            other -> "GitHub authorization failed: #{inspect(other)}"
          end

        {:noreply, assign(socket, device: nil, github_error: message)}
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    socket =
      assign(socket,
        tab: tab(socket.assigns.live_action, params["tab"]),
        mcp_url: mcp_url(uri),
        configured: OAuth.configured?(),
        authorized: OAuth.authorized?(),
        token_source: OAuth.token_source()
      )

    case socket.assigns.live_action do
      :callback ->
        # The exchange must happen once: on the connected mount only, never on
        # the static render (a code can be redeemed a single time).
        if connected?(socket) do
          {:noreply, socket |> complete(params) |> push_patch(to: ~p"/settings?tab=google")}
        else
          {:noreply, assign(socket, auth_url: nil)}
        end

      :index ->
        {:noreply, assign(socket, auth_url: auth_url(socket))}
    end
  end

  @impl true
  def handle_event("check_ollama", _params, socket), do: {:noreply, probe_ollama(socket)}

  # GitHub device flow: show the code, then poll GitHub at its interval.
  def handle_event("connect_github", _params, socket) do
    case GitHubOAuth.start_device_flow() do
      {:ok, device} ->
        Process.send_after(self(), :poll_github, device.interval * 1000)
        {:noreply, assign(socket, device: device, github_error: nil)}

      {:error, reason} ->
        {:noreply, assign(socket, github_error: "GitHub refused to start: #{inspect(reason)}")}
    end
  end

  def handle_event("disconnect_github", _params, socket) do
    :ok = GitHubOAuth.forget()
    {:noreply, assign(socket, github: github_state(), device: nil)}
  end

  def handle_event("save_jira", %{"jira" => params}, socket) do
    email = String.trim(params["email"] || "")
    token = String.trim(params["api_token"] || "")
    form = to_form(Map.put(params, "api_token", ""), as: :jira)

    case JiraCredentials.normalize_base_url(params["base_url"] || "") do
      _ when email == "" or token == "" ->
        {:noreply,
         assign(socket, jira_form: form, jira_error: "The email and the API token are required.")}

      :error ->
        {:noreply, assign(socket, jira_form: form, jira_error: "The site URL is not valid.")}

      {:ok, base_url} ->
        creds = %{base_url: base_url, email: email, api_token: token}

        {:noreply,
         socket
         |> assign(jira_form: form, jira_error: nil)
         |> update(:jira, &Map.put(&1, :checking, true))
         |> start_async(:jira_save, fn -> Jira.connect(creds) end)}
    end
  end

  def handle_event("disconnect_jira", _params, socket) do
    :ok = JiraCredentials.forget()
    {:noreply, assign(socket, jira: jira_state(), jira_form: jira_form(), jira_error: nil)}
  end

  def handle_event("disconnect_google", _params, socket) do
    :ok = OAuth.forget_refresh_token()

    {:noreply,
     assign(socket,
       authorized: OAuth.authorized?(),
       token_source: OAuth.token_source(),
       result: nil
     )}
  end

  def handle_event("paste", %{"url" => url}, socket) do
    params =
      case URI.parse(String.trim(url)) do
        %URI{query: query} when is_binary(query) -> URI.decode_query(query)
        _ -> %{}
      end

    {:noreply, socket |> complete(params) |> assign(paste_form: to_form(%{"url" => ""}))}
  end

  # Google comes back to /google/callback: show its tab.
  defp tab(:callback, _tab), do: "google"
  defp tab(_action, tab) when tab in @tabs, do: tab
  defp tab(_action, _tab), do: "github"

  defp auth_url(socket) do
    if socket.assigns.configured do
      state =
        Phoenix.Token.sign(RetrievalNodeWeb.Endpoint, @state_salt, :crypto.strong_rand_bytes(8))

      OAuth.authorize_url(state, redirect_uri())
    end
  end

  # Loopback, as Desktop clients require, on the port this server listens on,
  # whatever PHX_HOST says: a remote browser pastes the URL that fails to load.
  defp redirect_uri do
    port = RetrievalNodeWeb.Endpoint.config(:http)[:port]
    "http://localhost:#{port}/google/callback"
  end

  defp complete(socket, params) do
    case exchange(params) do
      {:ok, refresh} ->
        :ok = OAuth.store_refresh_token(refresh)

        assign(socket,
          authorized: true,
          token_source: OAuth.token_source(),
          result: %{stored: true, labels: Drive.label_filters(drive_config())}
        )

      {:error, reason} ->
        assign(socket, result: %{error: describe(reason)})
    end
  end

  # The label settings to check come from the Drive source, if there is one.
  defp drive_config do
    case Repo.get_by(Source,
           source_type: :drive_folder,
           identifier: SourcesFile.drive_identifier()
         ) do
      %Source{config: %{} = config} -> config
      _ -> %{}
    end
  end

  defp exchange(%{"error" => error}), do: {:error, {:denied, error}}

  defp exchange(%{"code" => code, "state" => state}) do
    with {:ok, _nonce} <-
           Phoenix.Token.verify(RetrievalNodeWeb.Endpoint, @state_salt, state,
             max_age: @state_max_age
           ) do
      OAuth.exchange_code(code, redirect_uri())
    end
  end

  defp exchange(_params), do: {:error, :no_code}

  defp describe({:denied, error}), do: "Google returned \"#{error}\" (access not granted)."
  defp describe(:expired), do: "This authorization link expired: start again."
  defp describe(:invalid), do: "The state doesn't match a link from this server: start again."
  defp describe(:no_code), do: "No authorization code in that URL."

  defp describe({:google_oauth, _status, error}),
    do: "Google refused the code (#{error}): start again."

  defp describe(other), do: "Authorization failed: #{inspect(other)}"

  defp describe_jira({:unauthorized, status, message}) do
    why = Enum.join(Enum.reject(["HTTP #{status}", message], &is_nil/1), ": ")

    "Jira refused these credentials (#{why}): " <>
      "check the email (your Atlassian account's) and the API token, and for a token " <>
      "with scopes, that it has read:jira-work and read:jira-user."
  end

  defp describe_jira(:not_jira), do: "That site didn't answer like Jira Cloud."
  defp describe_jira({:jira_http, status}), do: "Jira answered HTTP #{status}."

  defp describe_jira(%{__exception__: true} = e),
    do: "Jira is unreachable: #{Exception.message(e)}"

  defp describe_jira(other), do: "Jira check failed: #{inspect(other)}"

  defp mcp_url(uri) do
    %URI{URI.parse(uri) | path: "/mcp", query: nil, fragment: nil} |> URI.to_string()
  end

  defp version, do: to_string(Application.spec(:retrieval_node, :vsn))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} active={:settings}>
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h1 class="text-2xl font-semibold">Settings</h1>
        <a
          id="app-version"
          href={"https://github.com/bemble/slow-henry/releases/tag/v#{version()}"}
          target="_blank"
          class="link link-hover text-sm opacity-70"
        >
          Slow Henry v{version()}
        </a>
      </div>

      <div role="tablist" id="settings-tabs" class="tabs tabs-border overflow-x-auto flex-nowrap">
        <.tab_link
          :for={{tab, label, icon, ready} <- tab_items(assigns)}
          tab={tab}
          active={@tab}
          label={label}
          icon={icon}
          ready={ready}
        />
      </div>

      <.github_section
        :if={@tab == "github"}
        github={@github}
        device={@device}
        error={@github_error}
      />

      <.jira_section :if={@tab == "jira"} jira={@jira} form={@jira_form} error={@jira_error} />

      <section :if={@tab == "google"} id="google" role="tabpanel" class="space-y-3">
        <p class="text-sm opacity-70">
          Read-only access to your Drive and its labels, for the Drive source in sources.toml.
        </p>

        <div :if={!@configured} role="alert" class="alert alert-warning">
          <.icon name="hero-exclamation-triangle" class="size-5" />
          <span>
            Set <code>GOOGLE_CLIENT_ID</code> and <code>GOOGLE_CLIENT_SECRET</code>
            (a "Desktop app" OAuth client) in the server's environment, then restart it.
          </span>
        </div>

        <div :if={@configured} class="flex flex-wrap items-center gap-3">
          <span class={["badge", if(@authorized, do: "badge-success", else: "badge-ghost")]}>
            {if @authorized, do: "authorized", else: "not authorized"}
          </span>
          <a :if={@auth_url} id="connect-google" href={@auth_url} class="btn btn-primary btn-sm">
            <.icon name="hero-link" class="size-4" />
            {if @authorized, do: "Reconnect Google Drive", else: "Connect Google Drive"}
          </a>
          <span :if={!@auth_url} class="loading loading-spinner loading-sm"></span>
          <button
            :if={@token_source == :secrets}
            id="disconnect-google"
            phx-click="disconnect_google"
            data-confirm="Forget the stored Google token? Drive sync stops until you reconnect."
            class="btn btn-ghost btn-sm"
          >
            Disconnect
          </button>
        </div>
        <p :if={@token_source} id="token-source" class="text-xs opacity-70">
          <span :if={@token_source == :secrets}>
            Token stored in <code>{RetrievalNode.Secrets.path()}</code>.
          </span>
          <span :if={@token_source == :env}>
            Token from <code>GOOGLE_REFRESH_TOKEN</code> (environment), which overrides
            <code>{RetrievalNode.Secrets.path()}</code>.
          </span>
        </p>

        <div :if={@result && @result[:error]} id="auth-error" role="alert" class="alert alert-error">
          <.icon name="hero-x-circle" class="size-5" />
          <span>{@result.error}</span>
        </div>

        <div :if={@result && @result[:stored]} id="auth-result" class="space-y-3">
          <div role="alert" class="alert alert-success">
            <.icon name="hero-check-circle" class="size-5" />
            <span>Authorized. The token is stored and used from now on, across restarts.</span>
          </div>

          <.label_check labels={@result.labels} />
        </div>

        <details :if={@configured} class="rounded-box border border-base-300 p-4">
          <summary class="cursor-pointer text-sm font-medium">
            The browser didn't come back here?
          </summary>
          <p class="my-2 text-sm opacity-70">
            When this server runs on another machine, Google's redirect to <code>localhost</code>
            fails to load. Copy that page's URL from the address bar and paste it here.
          </p>
          <.form for={@paste_form} id="paste-redirect" phx-submit="paste" class="flex gap-2">
            <div class="flex-1">
              <.input
                field={@paste_form[:url]}
                placeholder="http://localhost:4000/google/callback?state=…&code=…"
                autocomplete="off"
              />
            </div>
            <div><.button>Finish</.button></div>
          </.form>
        </details>
      </section>

      <div :if={@tab == "ai"} id="ai" role="tabpanel" class="space-y-6">
        <.mcp_section url={@mcp_url} />

        <section id="ollama" class="space-y-2">
          <h2 class="text-lg font-semibold">Embeddings</h2>
          <p :if={@voyage?} id="voyage" class="text-sm opacity-70">
            Computed by the Voyage AI API. Unset <code>VOYAGE_API_KEY</code> to stop using it.
          </p>
          <p :if={!@ollama? and !@voyage?} class="text-sm opacity-70">
            Computed in-process on the CPU. Set <code>OLLAMA_ENDPOINT</code>
            to use an Ollama server instead (see the README).
          </p>
          <.ollama_status :if={@ollama?} status={@ollama} />
          <.index_profiles profile={@profile} profiles={@profiles} />
        </section>
      </div>
    </Layouts.app>
    """
  end

  # {tab, label, icon, ready?}: ready is nil when there is nothing to connect.
  defp tab_items(assigns) do
    [
      {"github", "GitHub", "hero-code-bracket", assigns.github.source != nil},
      {"jira", "Jira", "hero-ticket", assigns.jira.source != nil},
      {"google", "Google Drive", "hero-folder", assigns.authorized},
      {"ai", "AI", "hero-sparkles", ai_ready(assigns)}
    ]
  end

  # In-process embeddings need nothing; Ollama is ready once probed fine.
  defp ai_ready(%{ollama?: false}), do: nil
  defp ai_ready(%{ollama: %{reachable: true} = status}), do: ok?(status)
  defp ai_ready(%{ollama: %{reachable: false}}), do: false
  defp ai_ready(_assigns), do: nil

  attr :tab, :string, required: true
  attr :active, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :ready, :any, default: nil

  defp tab_link(assigns) do
    ~H"""
    <.link
      id={"tab-#{@tab}"}
      role="tab"
      aria-selected={to_string(@tab == @active)}
      patch={~p"/settings?tab=#{@tab}"}
      class={["tab gap-2 whitespace-nowrap", @tab == @active && "tab-active"]}
    >
      <.icon name={@icon} class="size-4" />
      {@label}
      <span
        :if={@ready != nil}
        class={["status", if(@ready, do: "status-success", else: "status-neutral")]}
        title={if @ready, do: "Connected", else: "Not connected"}
      >
      </span>
    </.link>
    """
  end

  attr :url, :string, required: true

  defp mcp_section(assigns) do
    ~H"""
    <section id="mcp" class="space-y-2">
      <h2 class="text-lg font-semibold">MCP server</h2>
      <p class="text-sm opacity-70">
        The tools <code>semantic_search</code>, <code>grep</code>, <code>get_file</code>,
        <code>get_document</code> and <code>list_repos</code>, over Streamable HTTP. No authentication: keep the
        server on your LAN.
      </p>
      <p class="text-sm">
        URL: <code id="mcp-url" class="select-all">{@url}</code>
      </p>
      <div class="grid gap-3 text-sm lg:grid-cols-2">
        <div>
          <div class="mb-1 font-medium">Claude Code</div>
          <pre class="select-all overflow-x-auto rounded-box bg-base-200 p-3 text-xs">claude mcp add --transport http slow-henry {@url}</pre>
        </div>
        <div>
          <div class="mb-1 font-medium">
            Project <code>.mcp.json</code> (Claude Code), or Cursor's <code>mcp.json</code>
          </div>
          <pre class="select-all overflow-x-auto rounded-box bg-base-200 p-3 text-xs">{mcp_json("mcpServers", @url)}</pre>
        </div>
        <div>
          <div class="mb-1 font-medium">VS Code (<code>.vscode/mcp.json</code>)</div>
          <pre class="select-all overflow-x-auto rounded-box bg-base-200 p-3 text-xs">{mcp_json("servers", @url)}</pre>
        </div>
        <div>
          <div class="mb-1 font-medium">Other clients</div>
          <p class="opacity-70">
            Add a remote server with the <em>Streamable HTTP</em> transport and the URL above.
            Clients that only launch local (stdio) servers can go through
            <code>npx mcp-remote {@url} --allow-http</code>.
          </p>
        </div>
      </div>
    </section>
    """
  end

  defp mcp_json(key, url) do
    Jason.encode!(%{key => %{"slow-henry" => %{"type" => "http", "url" => url}}}, pretty: true)
  end

  attr :github, :map, required: true
  attr :device, :any, required: true
  attr :error, :any, required: true

  defp github_section(assigns) do
    ~H"""
    <section id="github" role="tabpanel" class="space-y-3">
      <p class="text-sm opacity-70">
        A GitHub App's read-only token, for merged pull requests and private repo clones.
      </p>

      <div :if={!@github.configured} role="alert" class="alert alert-warning text-sm">
        <.icon name="hero-exclamation-triangle" class="size-5" />
        <span>
          Set <code>GITHUB_CLIENT_ID</code> and <code>GITHUB_CLIENT_SECRET</code>
          (a GitHub App with Device Flow enabled) in the server's environment, then restart it.
        </span>
      </div>

      <div :if={@github.configured} class="flex flex-wrap items-center gap-3 text-sm">
        <span class={["badge", if(@github.source, do: "badge-success", else: "badge-ghost")]}>
          {if @github.source, do: "connected", else: "not connected"}
        </span>
        <span :if={@github.login}>as <strong>@{@github.login}</strong></span>
        <span :if={@github.source == :env} class="opacity-70">
          (token from <code>GITHUB_TOKEN</code>, which overrides the stored one)
        </span>
        <button
          :if={!@device}
          id="connect-github"
          phx-click="connect_github"
          class="btn btn-primary btn-sm"
        >
          <.icon name="hero-link" class="size-4" />
          {if @github.source, do: "Reconnect GitHub", else: "Connect GitHub"}
        </button>
        <button
          :if={@github.source == :secrets}
          id="disconnect-github"
          phx-click="disconnect_github"
          data-confirm="Forget the stored GitHub token? PR sync stops until you reconnect."
          class="btn btn-ghost btn-sm"
        >
          Disconnect
        </button>
      </div>

      <div :if={@device} id="github-device" class="rounded-box border border-base-300 p-4 text-sm">
        <p>
          Open <a href={@device.verification_uri} target="_blank" class="link">{@device.verification_uri}</a>
          and enter this code:
        </p>
        <p class="my-2 font-mono text-2xl tracking-widest">{@device.user_code}</p>
        <p class="flex items-center gap-2 opacity-70">
          <span class="loading loading-spinner loading-xs"></span> Waiting for GitHub…
        </p>
      </div>

      <div :if={@error} id="github-error" role="alert" class="alert alert-error text-sm">
        <.icon name="hero-x-circle" class="size-5" />
        <span>{@error}</span>
      </div>
    </section>
    """
  end

  attr :jira, :map, required: true
  attr :form, :any, required: true
  attr :error, :any, required: true

  defp jira_section(assigns) do
    ~H"""
    <section id="jira" role="tabpanel" class="space-y-3">
      <p class="text-sm opacity-70">
        An Atlassian API token, for the <code>[[jira]]</code>
        projects in sources.toml. Create one at
        <a
          href="https://id.atlassian.com/manage-profile/security/api-tokens"
          target="_blank"
          class="link"
        >id.atlassian.com → Security → API tokens</a>; it reads what your account can read.
      </p>

      <div class="flex flex-wrap items-center gap-3 text-sm">
        <span class={["badge", if(@jira.source, do: "badge-success", else: "badge-ghost")]}>
          {if @jira.source, do: "connected", else: "not connected"}
        </span>
        <span :if={@jira.user}>as <strong>{@jira.user}</strong></span>
        <span :if={@jira.source == :env} class="opacity-70">
          (from <code>JIRA_BASE_URL</code>, <code>JIRA_EMAIL</code> and <code>JIRA_API_TOKEN</code>,
          which override the stored ones)
        </span>
        <button
          :if={@jira.source == :secrets}
          id="disconnect-jira"
          phx-click="disconnect_jira"
          data-confirm="Forget the stored Jira token? Jira sync stops until you connect again."
          class="btn btn-ghost btn-sm"
        >
          Disconnect
        </button>
      </div>

      <.form
        :if={@jira.source != :env}
        for={@form}
        id="jira-form"
        phx-submit="save_jira"
        class="grid gap-x-3 sm:grid-cols-3"
      >
        <.input
          field={@form[:base_url]}
          label="Site"
          placeholder="https://my-site.atlassian.net"
          autocomplete="off"
        />
        <.input field={@form[:email]} type="email" label="Email" autocomplete="off" />
        <.input
          field={@form[:api_token]}
          type="password"
          label="API token"
          placeholder={if @jira.source, do: "(stored; paste a new one to replace it)"}
          autocomplete="off"
        />
        <div class="sm:col-span-3">
          <.button disabled={@jira.checking}>
            <span :if={@jira.checking} class="loading loading-spinner loading-xs"></span>
            {if @jira.source, do: "Check and replace", else: "Check and save"}
          </.button>
        </div>
      </.form>

      <div :if={@error} id="jira-error" role="alert" class="alert alert-error text-sm">
        <.icon name="hero-x-circle" class="size-5" />
        <span>{@error}</span>
      </div>
    </section>
    """
  end

  attr :profile, :string, required: true
  attr :profiles, :list, required: true

  # How much of the index was embedded with the current setup.
  defp index_profiles(assigns) do
    total = Enum.sum_by(assigns.profiles, &elem(&1, 1))

    current =
      Enum.find_value(assigns.profiles, 0, fn {p, n} -> if p == assigns.profile, do: n end)

    others = Enum.reject(assigns.profiles, fn {p, _} -> p == assigns.profile end)
    assigns = assign(assigns, total: total, current: current, others: others)

    ~H"""
    <div id="index-profiles" class="text-sm">
      <p>
        Index: <strong>{@current}</strong> of {@total} chunks embedded with the current setup
        <code class="text-xs">{@profile}</code>.
      </p>
      <div :if={@others != []} role="alert" class="alert alert-warning mt-2 text-sm">
        <.icon name="hero-exclamation-triangle" class="size-5" />
        <div>
          <p>
            {@total - @current} chunks come from another setup, and vectors from different
            setups don't mix well: run <code>mix rn.reembed</code> (server stopped).
          </p>
          <ul class="mt-1 list-inside list-disc">
            <li :for={{p, n} <- @others}>
              <code class="text-xs">{p || "unrecorded (before profiles)"}</code>: {n}
            </li>
          </ul>
        </div>
      </div>
    </div>
    """
  end

  attr :status, :any, required: true

  defp ollama_status(%{status: s} = assigns) when s in [nil, :checking] do
    ~H"""
    <p id="ollama-status" class="flex items-center gap-2 text-sm">
      <span class="loading loading-spinner loading-xs"></span> Checking Ollama…
    </p>
    """
  end

  defp ollama_status(%{status: %{reachable: true}} = assigns) do
    ~H"""
    <div id="ollama-status" class="flex flex-wrap items-center gap-2 text-sm">
      <span class={["badge", if(ok?(@status), do: "badge-success", else: "badge-warning")]}>
        {if ok?(@status), do: "connected", else: "degraded"}
      </span>
      <span>Ollama {@status.version} at <code>{@status.endpoint}</code></span>
      <span :if={@status.model_pulled}>
        · model <code>{@status.model}</code>
        <span :if={match?({:ok, _}, @status.probe)}>· answered in {@status.probe_ms} ms</span>
      </span>
      <span :if={!@status.model_pulled} class="text-warning">
        · model <code>{@status.model}</code> is not pulled: <code>ollama pull {@status.model}</code>
      </span>
      <span :if={match?({:error, _}, @status.probe) and @status.model_pulled} class="text-error">
        · embedding failed: {elem(@status.probe, 1)}
      </span>
      <button phx-click="check_ollama" class="btn btn-ghost btn-xs">
        <.icon name="hero-arrow-path" class="size-4" /> Check again
      </button>
    </div>
    """
  end

  defp ollama_status(assigns) do
    ~H"""
    <div id="ollama-status" class="flex flex-wrap items-center gap-2 text-sm">
      <span class="badge badge-error">unreachable</span>
      <span>Ollama at <code>{@status.endpoint}</code>: {@status.error}</span>
      <button phx-click="check_ollama" class="btn btn-ghost btn-xs">
        <.icon name="hero-arrow-path" class="size-4" /> Check again
      </button>
    </div>
    """
  end

  defp ok?(status), do: status.model_pulled and match?({:ok, _}, status.probe)

  attr :labels, :any, required: true

  defp label_check(%{labels: {:ok, []}} = assigns) do
    ~H"""
    <p id="label-check" class="text-sm">
      <.icon name="hero-tag" class="size-4" /> No label filter: every Drive doc in scope is indexed.
    </p>
    """
  end

  defp label_check(%{labels: {:ok, filters}} = assigns) do
    assigns = assign(assigns, :filters, filters)

    ~H"""
    <ul id="label-check" class="text-sm space-y-1">
      <li :for={f <- @filters}>
        <.icon name="hero-tag" class="size-4" />
        {f.title}: {Enum.join(f.names ++ if(f.unlabeled, do: ["no label"], else: []), " / ")}
      </li>
    </ul>
    """
  end

  defp label_check(assigns) do
    ~H"""
    <div id="label-check" role="alert" class="alert alert-warning text-sm">
      <.icon name="hero-exclamation-triangle" class="size-5" />
      <span>
        The Drive label filters could not be checked ({inspect(@labels)}). Drive sync indexes
        nothing until they can: check that the Drive Labels API is enabled and that the labels and
        choices in sources.toml exist.
      </span>
    </div>
    """
  end
end
