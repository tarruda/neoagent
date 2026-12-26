local install_agent = require("tests.helpers.install_agent")
local assert = require("luassert")
local neoagent = require("neoagent")

return function()
  ---@type string
  local original_cwd
  ---@type string[]
  local paths = {}

  before_each(function()
    original_cwd = vim.fn.getcwd()
    require("neoagent.config")._reset()
  end)

  after_each(function()
    local window = neoagent.applet()
    for _, agent in ipairs(window:agents()) do agent:destroy() end
    window:destroy()
    vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
    for _, path in ipairs(paths) do vim.fn.delete(path, "rf") end
    for key in pairs(paths) do paths[key] = nil end
  end)

  ---@return Neoagent.View
  local function current_view()
    local view = neoagent.applet():view()
    assert(view)
    return view
  end

  ---@return Neoagent.Session
  local function current_session()
    local session = neoagent.get_session()
    assert(session)
    return session
  end

  local function snapshot()
    return assert(neoagent.default()):snapshot()
  end

  local function is_idle()
    return snapshot().context.state == "idle"
  end

  ---@param keys string
  local function feed(keys)
    vim.api.nvim_feedkeys(
      vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  end

  ---@param window integer
  local function window_title(window)
    local value = vim.api.nvim_win_get_config(window).title or ""
    if type(value) == "string" then return value end
    return table.concat(vim.tbl_map(function(chunk)
      return type(chunk) == "table" and chunk[1] or chunk
    end, value))
  end

  ---@class Neoagent.TestControlledInteraction: Neoagent.AgentInteractionOptions
  ---@field complete? fun(result: Neoagent.ChatResult)

  ---@class Neoagent.TestAgentUIConfig: Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>
  ---@field _interaction? fun(options: Neoagent.AgentInteractionOptions): Neoagent.ChatRun
  ---@field _compaction_run? fun(options: Neoagent.CompactionRunOptions): Neoagent.Run<Neoagent.CompactionResult, Neoagent.CompactionEvent>
  ---@field _compaction_component? Neoagent.CompactionComponent

  ---@param model Neoagent.Model
  ---@param extra? Neoagent.TestAgentUIConfig
  ---@return Neoagent.TestAgentUIConfig
  local function model_options(model, extra)
    local api = extra and extra._compaction_component and extra._compaction_component.require_native
      and "openai-codex-responses" or "fake-api"
    ---@type Neoagent.TestAgentUIConfig
    local options = {
      workspace_trust = false,
      default_registry = false,
      sandbox = { enabled = false },
      persistence = { enabled = false },
      default_model = { provider = "fake", model = "test" },
      providers = { fake = { api = api, base_url = "https://example.test/fake", models = { test = {} } } },
      _apis = { [api] = function(resolved)
        model.api = model.api or resolved.api
        model.provider = model.provider or resolved.provider_id
        model.id = model.id or resolved.model_id
        model.input = model.input or resolved.model.input or { "text" }
        return model
      end },
      tools = {},
      system_prompt = "Test instructions",
      compaction = { strategy = "summary" },
      agent_instructions = false,
      skills = false,
      ui = { position = "center" },
    }
    local selected = vim.tbl_extend("force", options, extra or {})
    if type(selected.compaction) == "table" and selected.compaction.strategy == nil then
      selected.compaction = vim.tbl_extend("force", { strategy = "summary" }, selected.compaction)
    end
    return selected
  end

  ---@param notifications {message: string}[]
  ---@param pattern string
  local function has_notification(notifications, pattern)
    for _, notification in ipairs(notifications) do
      if notification.message:match(pattern) then return true end
    end
    return false
  end

  ---@param options Neoagent.TestAgentUIConfig
  ---@param id string
  ---@return Neoagent.ProviderOptions
  local function configured_provider(options, id)
    local definition = assert(options.providers)[id]
    assert(type(definition) == "table")
    return definition
  end

  ---@param provider_id string
  ---@param definition Neoagent.ProviderOptions
  ---@param service? Neoagent.ProviderService
  ---@return Neoagent.ProviderRuntime
  local function provider_runtime(provider_id, definition, service)
    definition = vim.deepcopy(definition)
    definition.catalog = definition.catalog or {}
    definition.models = definition.models or {}
    local catalog = require("neoagent.model_catalog").new({
      provider_id = provider_id,
      provider = definition,
      definition = definition.catalog,
      models = definition.models,
    })
    return {
      id = provider_id,
      definition = definition --[[@as Neoagent.ProviderDefinition]],
      credentials = require("neoagent.provider_credentials").new({ provider_id = provider_id, provider = definition }),
      auth_services = {},
      catalog = catalog,
      service = service or {
        id = provider_id,
        name = provider_id,
        state = function() return false end,
        operations = {},
      },
    }
  end

  ---@param options Neoagent.TestAgentUIConfig
  ---@param runtime? Neoagent.AgentRuntimeOptions
  ---@return Neoagent.AgentRuntimeOptions
  local function take_runtime(options, runtime)
    runtime = vim.tbl_extend("force", {}, runtime or {})
    runtime.interaction = options._interaction or runtime.interaction
    runtime.compaction_run = options._compaction_run
      or runtime.compaction_run
    runtime.compaction_component = options._compaction_component or runtime.compaction_component
    options._interaction = nil
    options._compaction_run = nil
    options._compaction_component = nil
    return runtime
  end

  ---@param options Neoagent.TestAgentUIConfig
  ---@return Neoagent.ProfileRuntimeOptions
  local function profile_runtime(options)
    local runtime = take_runtime(options)
    return { interaction = runtime.interaction, compaction_run = runtime.compaction_run }
  end

  ---@param options Neoagent.AgentInteractionOptions
  ---@param id string
  local function accept_entry(options, id)
    assert(options.on_accept)({
      type = "message", id = id, created_at = 1767225600000,
      message = { role = "user", content = options.prompt, timestamp = 1 },
    })
  end

  ---@param model Neoagent.Model
  ---@param extra? Neoagent.TestAgentUIConfig
  local function setup_model(model, extra)
    local options = model_options(model, extra)
    local agent = neoagent.new(options, take_runtime(options))
    install_agent(agent)
    return agent
  end

  ---@param model Neoagent.Model
  ---@param store Neoagent.SessionStore
  ---@param extra? Neoagent.TestAgentUIConfig
  local function setup_session(model, store, extra)
    local options = model_options(model, extra)
    options.default_model = nil
    local session = assert(require("neoagent.session").new({ store = store }))
    local runtime = take_runtime(options, {
      session = session,
      workspace = store:metadata().cwd,
      restore_session_selection = true,
    })
    local agent = neoagent.new(options, runtime)
    install_agent(agent)
    return agent
  end

  ---@param directory string
  ---@param extra? Partial<Neoagent.StoreOptions>
  local function profile_store(directory, extra)
    ---@type Neoagent.StoreOptions
    local options = vim.tbl_extend("force", {
      directory = directory,
      cwd = vim.fn.getcwd(),
      metadata = { neoagent = { profileId = "pi" } },
      index_attributes = { profileId = "pi" },
    }, extra or {})
    return require("neoagent.storage").new(options)
  end

  ---@param model Neoagent.Model
  ---@param extra? Neoagent.TestAgentUIConfig
  local function setup_bundled_model(model, extra)
    local options = model_options(model, extra)
    local runtime = take_runtime(options)
    return neoagent._setup(options, {
      interaction = runtime.interaction, compaction_run = runtime.compaction_run,
    })
  end

  ---@param options Neoagent.AgentInteractionOptions
  ---@return string
  local function request_prompt(options)
    return require("tests.helpers.subprocess").success(function()
      local request = require("neoagent.api.request_preparation").project(
        options.prepare_request, {}, options.system_prompt, options.tools or {}, options.session:files())
      local prompt = request.system_prompt
      assert(prompt)
      return prompt
    end)
  end

  ---@generic T, E
  ---@param options {on_event?: fun(event: E), on_done?: fun(result: T), complete?: fun(result: T)}
  ---@param on_cancel? fun()
  ---@return Neoagent.Run<T, E>
  local function controlled_run(options, on_cancel)
    ---@type Neoagent.AwaitCallbacks<T>?
    local pending
    local run = require("neoagent.async").run(function()
      return require("neoagent.async").await(function(done)
        pending = done
        return function()
          if on_cancel then on_cancel() end
        end
      end)
    end, {
      on_event = options.on_event,
      on_done = options.on_done,
      error_kind = "interaction",
    })
    options.complete = function(result) assert(pending).resolve(result) end
    return run
  end

  ---@generic T, E
  ---@param options {on_event?: fun(event: E), on_done?: fun(result: T)}
  ---@param result T
  ---@return Neoagent.Run<T, E>
  local function completed_run(options, result)
    return require("neoagent.async").run(function()
      return require("neoagent.util").copy(result)
    end, {
      on_event = options.on_event,
      on_done = options.on_done,
      error_kind = "interaction",
    })
  end

  ---@param assistant Neoagent.ModelSuccess
  ---@param err Neoagent.Error
  ---@return Neoagent.ModelFailure
  local function model_failure(assistant, err)
    return { ok = false, message = assistant.message, text = assistant.text, error = err }
  end

  return {
    current_view = current_view,
    current_session = current_session,
    snapshot = snapshot,
    is_idle = is_idle,
    feed = feed,
    window_title = window_title,
    model_options = model_options,
    has_notification = has_notification,
    configured_provider = configured_provider,
    provider_runtime = provider_runtime,
    profile_runtime = profile_runtime,
    accept_entry = accept_entry,
    setup_model = setup_model,
    setup_session = setup_session,
    profile_store = profile_store,
    setup_bundled_model = setup_bundled_model,
    request_prompt = request_prompt,
    controlled_run = controlled_run,
    completed_run = completed_run,
    model_failure = model_failure,
    paths = paths,
  }
end
