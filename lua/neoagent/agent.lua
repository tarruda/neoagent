---@class Neoagent.AgentState: Neoagent.SessionLifecycleState
---@field request_selection Neoagent.RequestSelection
---@field next_submission_id integer
---@field run_id integer
---@field destroyed boolean
---@field destroy_runtimes? fun()
---@field workspace Neoagent.Workspace
---@field session_id table
---@field toolset Neoagent.AgentToolset
---@field process_sessions Neoagent.ProcessSessions
---@field applet? Neoagent.AgentApplet
---@field dialogs Neoagent.Dialogs
---@field workspace_settings? Neoagent.WorkspaceSettings
---@field workspace_model_pending boolean
---@field context_usage_cache? Neoagent.AgentContextCache
---@field provider_runtimes Neoagent.ProviderRuntimes
---@field provider_binding? {id: string, unsubscribes: (fun())[]}
---@field presentation_runs table<table, Neoagent.PresentationRun>
---@field publication_revision integer
---@field listeners table<integer, fun(publication: Neoagent.AgentPublication)>
---@field next_listener_id integer
---@field activity_listeners table<integer, fun(activity: Neoagent.AgentActivitySnapshot)>
---@field next_activity_listener_id integer
---@field attention table<'dialog'|'presentation', Neoagent.AgentAttention>
---@field last_activity? Neoagent.AgentActivitySnapshot
---@field pending_warning? string
---@field release_exit? fun()

---@class Neoagent.ActivityOutcome
---@field ok boolean
---@field error? Neoagent.Error

---@class Neoagent.AgentCompletion: Neoagent.ActivityOutcome
---@field status 'succeeded'|'cancelled'|'failed'
---@field message_count integer
---@field stop_reason? string
---@field usage? Neoagent.Usage

---@class Neoagent.AgentContext
---@field name? string|false
---@field model? string
---@field thinking? string|false
---@field workspace? string
---@field position? Neoagent.UiPosition
---@field state? string
---@field context_usage? Neoagent.ContextDisplay|false
---@field provider_status? string|false
---@field inference_stats? {prompt_tokens_per_second?: number, generation_tokens_per_second?: number}|false
---@field steering? string[]

---@class Neoagent.CompactionStartEvent
---@field type 'compaction_start'
---@field reason string

---@class Neoagent.CompactionEndEvent
---@field type 'compaction_end'
---@field reason string
---@field result Neoagent.CompactionResult

---@alias Neoagent.AgentEvent Neoagent.AgentLoopEvent|Neoagent.CompactionEvent|Neoagent.CompactionStartEvent|Neoagent.CompactionEndEvent

local config = require("neoagent.config")
local agent_loop = require("neoagent.agent_loop")
local async = require("neoagent.async")
local context_metrics = require("neoagent.agent.context")
local provider_service = require("neoagent.provider_service")
local RequestSelection = require("neoagent.request_selection")
local session_lifecycle = require("neoagent.agent.session_lifecycle")
local thinking = require("neoagent.thinking")
local util = require("neoagent.util")
local workspace_preferences = require("neoagent.workspace_preferences")

---@class Neoagent.AgentContextCache
---@field session Neoagent.Session
---@field leaf? string
---@field model? Neoagent.Model
---@field context_window? number
---@field live_usage? Neoagent.LiveContextUsage
---@field value Neoagent.ContextDisplay|false

---@class Neoagent.AgentAttention
---@field kind 'dialog'|'input'|'select'|'notice'
---@field label string

---@class Neoagent.AgentActivitySnapshot
---@field state 'idle'|'working'|'waiting'
---@field detail? string
---@field attention Neoagent.AgentAttention|false

---@class Neoagent.AgentSummary
---@field id string
---@field profile_id? string
---@field session_id string
---@field label string
---@field workspace? string
---@field model string
---@field activity Neoagent.AgentActivitySnapshot

---@class Neoagent.AgentMessagesPublication
---@field type 'messages'
---@field messages Neoagent.TranscriptMessage[]
---@field history Neoagent.TranscriptHistory
---@field reset? boolean Rebuild and replay current pending events after navigation.
---@field events? Neoagent.AgentEvent[]
---@field pending_message_ends? integer Discard transcript events through this many queued message_end publications.
---@field result? Neoagent.AgentCompletion

---@class Neoagent.AgentContextPublication
---@field type 'context'
---@field context Neoagent.AgentContext

---@alias Neoagent.AgentUpdate Neoagent.AgentRunPublication|Neoagent.AgentMessagesPublication|Neoagent.AgentContextPublication
---@class Neoagent.PublishedAgentEvent: Neoagent.AgentEventPublication
---@field revision integer

---@class Neoagent.PublishedAgentFinish: Neoagent.AgentFinishPublication
---@field revision integer

---@class Neoagent.PublishedAgentMessages: Neoagent.AgentMessagesPublication
---@field revision integer

---@class Neoagent.PublishedAgentContext: Neoagent.AgentContextPublication
---@field revision integer

---@class Neoagent.PublishedAgentSubmission: Neoagent.AgentSubmissionAccepted
---@field revision integer

---@alias Neoagent.AgentPublication Neoagent.PublishedAgentEvent|Neoagent.PublishedAgentFinish|Neoagent.PublishedAgentMessages|Neoagent.PublishedAgentContext|Neoagent.PublishedAgentSubmission

---@class Neoagent.AgentSnapshot
---@field revision integer
---@field messages Neoagent.TranscriptMessage[]
---@field history Neoagent.TranscriptHistory
---@field context Neoagent.AgentContext
---@field events Neoagent.AgentEvent[]
---@field pending_message_ends? integer Discard transcript events through this many queued message_end publications.
---@field result? Neoagent.AgentCompletion

---@class Neoagent.AgentRuntime
---@field initial_warning? string
---@field process_sessions? Neoagent.ProcessSessionsOptions
---@field workspace_trust? Neoagent.WorkspaceTrust
---@field destroy_runtimes? fun()
---@field _owns_dialogs? boolean
---@field _owns_presenter? boolean
---@field applet? Neoagent.AgentApplet
---@field id? string
---@field profile_id? string
---@field automatic_profile? boolean
---@field label? string
---@field initial_selection? Neoagent.InitialSelection
---@field workspace_warnings? string[]
---@field interaction? fun(options: Neoagent.AgentInteractionOptions): Neoagent.ChatRun
---@field compaction_run? fun(options: Neoagent.CompactionRunOptions): Neoagent.Run<Neoagent.CompactionResult, Neoagent.CompactionEvent>
---@field supported_apis? string[]
---@field prepare_prompt? fun(context: Neoagent.ProfilePromptContext): Neoagent.PreparedProfilePrompt
---@field workspace? string
---@field restore_session_selection? boolean
---@field commit_workspace_preference? boolean

---@class Neoagent.AgentRuntimeOptions: Neoagent.AgentRuntime
---@field session? Neoagent.Session
---@field auth? Neoagent.AuthManager
---@field runtimes? Neoagent.ProviderRuntimes
---@field presenter? Neoagent.Presenter
---@field dialogs? Neoagent.Dialogs
---@field host_effects? Applet.HostEffectsModule
---@field presentation? fun(overrides?: Neoagent.UIConfigInput): Neoagent.UIPresentation
---@field compaction_component? Neoagent.CompactionComponent
---@field profiles? Neoagent.Profile[]
---@field transport? Neoagent.ByteBackend

-- Internal construction receives completed dependencies. Optional caller inputs
-- are resolved by composition before ownership transfers to the Agent.
---@class Neoagent.AgentDependencies: Neoagent.AgentRuntime
---@field bind_tool_context? Neoagent.BindAgentToolContext
---@field session Neoagent.Session
---@field auth Neoagent.AuthManager
---@field runtimes Neoagent.ProviderRuntimes
---@field presenter Neoagent.Presenter
---@field dialogs Neoagent.Dialogs
---@field host_effects Applet.HostEffectsModule
---@field presentation fun(overrides?: Neoagent.UIConfigInput): Neoagent.UIPresentation
---@field compaction_component Neoagent.CompactionComponent
---@field toolset Neoagent.AgentToolset<Neoagent.AgentToolEnvironment>

local M = {}
local next_id = 0
local ui_positions = {
  auto = true,
  left = true,
  right = true,
  top = true,
  bottom = true,
  center = true,
}

---@param value Neoagent.AgentToolset
---@return Neoagent.AgentToolset
local function copy_toolset(value)
  assert(type(value) == "table" and not util.is_list(value), "toolset must be an object")
  assert(type(value.tools) == "table" and util.is_list(value.tools), "toolset.tools must be a list")
  assert(value.execute_tool == nil or type(value.execute_tool) == "function", "toolset.execute_tool must be a function")
  agent_loop.validate_toolset(value.tools, value.execute_tool)
  assert(value.system_prompt == nil or type(value.system_prompt) == "string", "toolset.system_prompt must be a string")
  assert(
    value.execution_policy == nil or type(value.execution_policy) == "function",
    "toolset.execution_policy must be a function"
  )
  assert(
    value.process_placement == nil or type(value.process_placement) == "function",
    "toolset.process_placement must be a function"
  )
  assert(
    value.sandbox == nil
      or type(value.sandbox) == "table"
        and type(value.sandbox.status) == "function"
        and (value.sandbox.set_enabled == nil or type(value.sandbox.set_enabled) == "function"),
    "toolset.sandbox must provide execution controls"
  )
  return {
    tools = util.copy(value.tools),
    execute_tool = value.execute_tool,
    system_prompt = value.system_prompt,
    execution_policy = value.execution_policy,
    process_placement = value.process_placement,
    sandbox = value.sandbox,
  }
end

---@param options Neoagent.Config<Neoagent.AgentToolEnvironment>
---@param runtime Neoagent.AgentDependencies
---@return Neoagent.Agent
function M.from_config(options, runtime)
  assert(type(options) == "table", "agent configuration is required")
  assert(type(runtime) == "table", "agent runtime must be an object")
  local toolset = copy_toolset(runtime.toolset)
  if runtime.workspace_trust ~= nil then
    assert(
      type(runtime.workspace_trust) == "table"
        and type(runtime.workspace_trust.is_trusted) == "function"
        and type(runtime.workspace_trust.check) == "function",
      "agent workspace trust policy is invalid"
    )
  end
  assert(
    type(runtime.runtimes) == "table" and (next(runtime.runtimes) == nil or not util.is_list(runtime.runtimes)),
    "agent provider runtimes must be a keyed table"
  )
  if runtime.destroy_runtimes ~= nil then
    assert(type(runtime.destroy_runtimes) == "function", "agent provider runtime cleanup must be a function")
  end
  assert(
    type(runtime.presenter) == "table"
      and type(runtime.presenter.select) == "function"
      and type(runtime.presenter.input) == "function"
      and type(runtime.presenter.confirm) == "function"
      and type(runtime.presenter.notify) == "function"
      and type(runtime.presenter.open_uri) == "function",
    "agent Presenter is invalid"
  )
  assert(
    type(runtime.dialogs) == "table"
      and type(runtime.dialogs.snapshot) == "function"
      and type(runtime.dialogs.choose) == "function"
      and type(runtime.dialogs.cancel) == "function"
      and type(runtime.dialogs.cancel_pending) == "function",
    "agent Dialog source is invalid"
  )
  if runtime.applet ~= nil then
    assert(type(runtime.applet) == "table" and type(runtime.applet.destroy) == "function", "agent Applet is invalid")
  end
  assert(
    type(runtime.auth) == "table"
      and type(runtime.auth.resolve) == "function"
      and type(runtime.auth.login) == "function"
      and type(runtime.auth.logout) == "function",
    "agent authentication manager is invalid"
  )
  for _, field in ipairs({ "id", "profile_id", "label" }) do
    assert(
      runtime[field] == nil or type(runtime[field]) == "string" and runtime[field] ~= "",
      "agent " .. field .. " must be a non-empty string"
    )
  end
  if runtime.initial_selection ~= nil then
    local selected = runtime.initial_selection
    assert(
      type(selected) == "table"
        and type(selected.model) == "table"
        and type(selected.model.provider) == "string"
        and selected.model.provider ~= ""
        and type(selected.model.model) == "string"
        and selected.model.model ~= ""
        and (selected.thinking_level == nil or thinking.is_level(selected.thinking_level)),
      "agent initial_selection must contain a model and optional thinking level"
    )
  end
  assert(
    type(runtime.host_effects) == "table"
      and type(runtime.host_effects.refresh_file) == "function"
      and type(runtime.host_effects.on_exit) == "function",
    "agent host effects are invalid"
  )
  assert(type(runtime.presentation) == "function", "agent presentation must be a function")
  for _, field in ipairs({ "interaction", "compaction_run" }) do
    assert(runtime[field] == nil or type(runtime[field]) == "function", "agent " .. field .. " must be a function")
  end
  local component = runtime.compaction_component
  assert(
    type(component) == "table"
      and type(component.evaluate) == "function"
      and type(component.prepare) == "function"
      and (component.fit == nil or type(component.fit) == "function")
      and type(component.run) == "function",
    "agent compaction component is invalid"
  )
  assert(type(runtime.session) == "table", "agent Session is invalid")
  for _, method in ipairs({
    "id",
    "identity",
    "append",
    "append_compaction",
    "preview_compaction",
    "messages",
    "_message_update",
    "_message_count",
    "context_messages",
    "checkpoint_identity",
    "entries",
    "entry",
    "leaf_id",
    "path",
    "transcript_entries",
    "state",
    "move_to",
    "snapshot",
    "metadata",
  }) do
    assert(type(runtime.session[method]) == "function", "agent Session must implement " .. method)
  end
  assert(
    runtime.workspace == nil or type(runtime.workspace) == "string" and runtime.workspace ~= "",
    "agent workspace must be a non-empty string"
  )
  assert(
    runtime.restore_session_selection == nil or type(runtime.restore_session_selection) == "boolean",
    "agent restore_session_selection must be boolean"
  )
  assert(
    runtime.commit_workspace_preference == nil or type(runtime.commit_workspace_preference) == "boolean",
    "agent commit_workspace_preference must be boolean"
  )
  local owns_presenter = runtime._owns_presenter == true
  local owns_dialogs = runtime._owns_dialogs == true
  local workspace_trust = runtime.workspace_trust
  local presenter = runtime.presenter
  local host_effects = runtime.host_effects
  options = config.copy(options)
  local settings_name = runtime.profile_id or options.name or "default"
  local session_metadata = runtime.session:metadata()
  assert(
    session_metadata == nil
      or type(session_metadata) == "table" and (next(session_metadata) == nil or not util.is_list(session_metadata)),
    "agent Session metadata is invalid"
  )
  local session_workspace = session_metadata and session_metadata.cwd or nil
  assert(
    session_workspace == nil or type(session_workspace) == "string" and session_workspace ~= "",
    "agent Session workspace is invalid"
  )
  local fs = require("neoagent.fs")
  if session_workspace then
    session_workspace = fs.canonical(session_workspace)
  end
  local workspace_root = fs.canonical(runtime.workspace or session_workspace or vim.fn.getcwd())
  assert(
    not session_workspace or session_workspace == workspace_root,
    "agent Workspace must match the Session Workspace"
  )
  local initial_session = runtime.session
  next_id = next_id + 1
  local agent_id = runtime.id or "agent-" .. next_id
  local profile_id = runtime.profile_id
  local supported_apis = runtime.supported_apis
  local agent_label = runtime.label or options.name or agent_id
  ---@class Neoagent.Agent
  ---@field _neoagent_agent true
  local agent = { _neoagent_agent = true }
  local runtimes = runtime.runtimes
  local auth_manager = runtime.auth
  local request_selection = RequestSelection.new({
    config = options,
    auth = auth_manager,
    runtimes = runtimes,
    initial_selection = runtime.initial_selection,
    supported_apis = supported_apis,
    checkpoint_identity = function()
      return initial_session:checkpoint_identity()
    end,
    request_context = function()
      return {
        workspace = workspace_root,
        agent_id = agent_id,
        session_id = initial_session:id(),
      }
    end,
  })

  ---@param message string
  ---@param level integer?
  local function report(message, level)
    return presenter:notify({
      message = message,
      level = level or vim.log.levels.INFO,
    })
  end

  ---@param message string
  ---@param level integer?
  local function notify(message, level)
    return report("neoagent: " .. message, level)
  end

  local dialogs = runtime.dialogs
  local workspace = require("neoagent.workspace").new({ root = workspace_root, cwd = workspace_root })
  ---@type Neoagent.AgentState
  local state
  ---@param spec Neoagent.SubprocessSpec
  ---@param maximum integer
  ---@param on_cleanup fun(error: Neoagent.Error)
  ---@param on_released? fun()
  ---@return Neoagent.ProcessController
  local function process_factory(spec, maximum, on_cleanup, on_released)
    local placement = state.toolset.process_placement
    local factory = require("neoagent.sandbox.placement").host_process
    if placement then
      factory = placement({
        files = initial_session:files(),
        workspace = workspace,
        agent = options.name,
        session_id = initial_session:identity(),
      }, util.copy(spec))
    end
    return factory(spec, maximum, on_cleanup, on_released)
  end
  state = {
    applet = runtime.applet,
    dialogs = dialogs,
    session = initial_session,
    session_id = initial_session:identity(),
    request_selection = request_selection,
    workspace = workspace,
    workspace_settings = nil,
    workspace_model_pending = runtime.commit_workspace_preference == true,
    session_selection_pending = runtime.commit_workspace_preference == true,
    activity = nil,
    live_usage = nil,
    context_usage_cache = nil,
    provider_status = nil,
    inference_stats = nil,
    provider_runtimes = runtimes,
    provider_binding = nil,
    presentation_runs = {},
    destroy_runtimes = runtime.destroy_runtimes,
    pending_events = {},
    publication_revision = 0,
    steering = require("neoagent.agent.steering").new(),
    next_submission_id = 0,
    last_result = nil,
    listeners = {},
    next_listener_id = 0,
    activity_listeners = {},
    next_activity_listener_id = 0,
    attention = {},
    last_activity = nil,
    run_id = 0,
    destroyed = false,
    process_sessions = require("neoagent.process_sessions").new(runtime.process_sessions, function(err)
      notify("Retained process cleanup failed: " .. util.safe_message(err.message), vim.log.levels.ERROR)
    end, process_factory),
    pending_warning = runtime.initial_warning,
    toolset = toolset,
  }
  ---@return string
  local function trust_cwd()
    return state.workspace.root
  end

  ---@param cwd string?
  ---@return true
  local function require_workspace_trust(cwd)
    if not workspace_trust then
      return true
    end
    local trusted, err = workspace_trust:check(cwd or trust_cwd())
    if not trusted then
      error(err, 0)
    end
    return true
  end

  ---@param run Neoagent.PresentationRun
  ---@param callback fun(result: Neoagent.PresentationResult)
  ---@return Neoagent.PresentationRun
  local function track_presentation(run, callback)
    local token = {}
    local tracked = async.run(function()
      return run:await()
    end, {
      error_kind = "presentation",
      on_done = function(result)
        state.presentation_runs[token] = nil
        callback(result)
      end,
    })
    state.presentation_runs[token] = tracked
    return tracked
  end

  ---@param kind "select"
  ---@param request Neoagent.SelectRequest
  ---@param callback fun(value: string)
  ---@return Neoagent.PresentationRun
  local function present_value(kind, request, callback)
    local run = presenter[kind](presenter, request)
    local function completed(result)
      if state.destroyed then
        return
      end
      if result.ok then
        callback(result.value)
      elseif result.error.kind ~= "cancelled" then
        notify(result.error.message, vim.log.levels.ERROR)
      end
    end
    if run:is_done() then
      completed(run:result())
      return run
    end
    return track_presentation(run, completed)
  end

  ---@param choices string[]
  ---@param callback fun(value: string)
  ---@return Neoagent.PresentationRun
  local function present_model_choices(choices, callback)
    local models = require("neoagent.models")
    local function items(values)
      return vim.tbl_map(function(value)
        return { id = value, label = value, value = value }
      end, values)
    end
    local run, update = presenter:select({
      prompt = "Select model:",
      items = items(choices),
    })
    local unsubscribe
    local function completed(result)
      if unsubscribe then
        unsubscribe()
        unsubscribe = nil
      end
      if state.destroyed then
        return
      end
      if result.ok then
        callback(result.value)
      elseif result.error.kind ~= "cancelled" then
        notify(result.error.message, vim.log.levels.ERROR)
      end
    end
    if run:is_done() then
      completed(run:result())
      return run
    end
    local tracked = track_presentation(run, completed)
    if type(update) == "function" then
      unsubscribe = models.subscribe_available(options, auth_manager, state.provider_runtimes, function(updated, err)
        if err then
          notify(err.message, vim.log.levels.ERROR)
          return
        end
        local ok, changed, update_err = pcall(update, items(updated))
        if not ok then
          notify("model selector update failed: " .. tostring(changed), vim.log.levels.ERROR)
        elseif changed == nil and update_err then
          notify(
            "model selector update failed: " .. util.normalize_error(update_err, "presentation").message,
            vim.log.levels.ERROR
          )
        end
      end, supported_apis)
    end
    return tracked
  end

  ---@return Neoagent.Config<Neoagent.AgentToolEnvironment>
  local function configured()
    return options
  end

  ---@type fun(provider_id?: string)
  local bind_provider
  ---@type fun(event: Neoagent.AgentEvent)
  local provider_event

  ---@return Neoagent.ProviderService?
  local function model_service()
    local selected = state.request_selection:model_selection()
    local runtime = selected and state.provider_runtimes[selected.provider] or nil
    return runtime and runtime.service or nil
  end

  ---@param unsubscribe fun()
  local function release_subscription(unsubscribe)
    local ok, err = pcall(unsubscribe)
    if not ok then
      pcall(notify, "provider unsubscribe failed: " .. tostring(err), vim.log.levels.ERROR)
    end
  end

  local function unbind_provider()
    local binding = state.provider_binding
    state.provider_binding = nil
    for _, unsubscribe in ipairs(binding and binding.unsubscribes or {}) do
      release_subscription(unsubscribe)
    end
  end

  ---@return "idle"|"compacting"|"stopping"|"running"
  local function activity_state()
    local activity = state.activity
    if not activity or activity.phase == "finalizing" then
      return "idle"
    end
    if activity.phase == "compacting" then
      return "compacting"
    end
    if activity.phase == "stopping" then
      return "stopping"
    end
    return "running"
  end

  ---@return Neoagent.AgentActivitySnapshot
  local function activity_snapshot()
    local attention = state.attention.dialog or state.attention.presentation
    if attention then
      return {
        state = "waiting",
        detail = attention.label,
        attention = util.copy(attention),
      }
    end
    local status = activity_state()
    local working = status ~= "idle"
    if working then
      return {
        state = "working",
        detail = state.provider_status or status,
        attention = false,
      }
    end
    return { state = "idle", attention = false }
  end

  ---@return boolean
  local function publish_activity()
    local value = activity_snapshot()
    if state.last_activity and vim.deep_equal(state.last_activity, value) then
      return false
    end
    state.last_activity = util.copy(value)
    for _, listener in pairs(state.activity_listeners) do
      local ok, err = pcall(listener, util.copy(value))
      if not ok then
        notify("agent activity listener failed: " .. tostring(err), vim.log.levels.ERROR)
      end
    end
    return true
  end

  ---@param update Neoagent.AgentUpdate
  local function publish(update)
    state.publication_revision = state.publication_revision + 1
    local publication = util.copy(update) --[[@as Neoagent.AgentPublication]]
    publication.revision = state.publication_revision
    local activity = state.activity
    if activity then
      local event = publication.type == "event" and publication.event or nil
      if event and event.type == "message_end" then
        activity.transcript_count = activity.transcript_count + 1
      elseif publication.type == "messages" and publication.history.latest and not publication.pending_message_ends then
        activity.transcript_count = state.session:_message_count()
      end
    end
    for _, listener in pairs(state.listeners) do
      local copied = util.copy(publication)
      local ok, err = pcall(listener, copied)
      if not ok then
        notify("agent listener failed: " .. tostring(err), vim.log.levels.ERROR)
      end
    end
    publish_activity()
  end

  ---@return string
  local function model_label()
    return state.request_selection:label()
  end

  ---@return Neoagent.WorkspacePreferenceDefaults
  local function preference_defaults()
    local options = configured()
    return {
      default_model = options.default_model,
      default_thinking_level = options.default_thinking_level,
      ui_position = options.ui.position,
    }
  end

  ---@return Neoagent.WorkspacePreferences
  local function preferences()
    return state.request_selection:preferences()
  end

  ---@param settings Neoagent.JsonObject
  ---@return Neoagent.WorkspacePreferences
  local function scoped_workspace_settings(settings)
    local accepted =
      workspace_preferences.scope(settings, preference_defaults(), settings_name, runtime.automatic_profile)
    return accepted
  end

  ---@param patch Neoagent.WorkspacePreferencesInput
  ---@return Neoagent.JsonObject
  local function workspace_patch(patch)
    return workspace_preferences.patch(settings_name, patch, runtime.automatic_profile)
  end

  ---@param patch Neoagent.WorkspacePreferencesInput
  ---@return true?, Neoagent.Error?
  local function save_workspace_settings(patch)
    if not state.workspace_settings then
      return true
    end
    local saved, err = state.workspace_settings:update(workspace_patch(patch))
    if not saved then
      return nil, err
    end
    state.request_selection:set_workspace_preferences(scoped_workspace_settings(saved))
    return true
  end

  local function initialize_workspace_settings()
    local options = configured().persistence
    if not options.enabled or not options.workspace_settings then
      return
    end
    state.workspace_settings = require("neoagent.workspace_settings").new({
      directory = options.directory,
      root = state.workspace.root,
    })
    for _, warning in ipairs(runtime.workspace_warnings or {}) do
      notify(warning, vim.log.levels.WARN)
    end
  end

  ---@return Neoagent.Session
  local function ensure_session()
    return state.session
  end

  ---@param session Neoagent.Session
  ---@return Neoagent.TranscriptMessage[], Neoagent.TranscriptHistory
  local function transcript_messages(session)
    return session_lifecycle.transcript_messages(session, state.transcript_segment_id)
  end

  ---@type table<Neoagent.Tool<Neoagent.AgentToolEnvironment>, Neoagent.MessageCursor>
  local tool_cursors = {}
  local synchronized_tools
  local function sync_tools()
    if synchronized_tools ~= state.toolset.tools then
      synchronized_tools = state.toolset.tools
      tool_cursors = {}
    end
    local hook_context = { session_id = state.session_id, files = state.session:files() }
    for _, tool in ipairs(state.toolset.tools) do
      if type(tool.on_messages) == "function" then
        local update = state.session:_message_update(tool_cursors[tool])
        if update then
          local ok, err = pcall(function()
            if update.reset or not tool.on_message then
              tool.on_messages(update.reset and update.messages or state.session:messages(), hook_context)
            else
              for _, message in ipairs(update.messages) do
                tool.on_message(message, hook_context)
              end
            end
          end)
          if ok then
            tool_cursors[tool] = update.cursor
          else
            tool_cursors[tool] = nil
            notify(
              "tool " .. tostring(tool.name) .. " failed to read the session: " .. tostring(err),
              vim.log.levels.ERROR
            )
          end
        end
      end
    end
  end

  ---@param messages Neoagent.TranscriptMessage[]
  ---@param history Neoagent.TranscriptHistory
  ---@return Neoagent.AgentEvent[], integer?
  local function transcript_replay(messages, history)
    if not history.latest then
      return {}
    end
    local activity = state.activity
    local last = messages[#messages]
    -- Commits precede queued event delivery. A projection that includes an
    -- unobserved message replaces its deltas and all events through its end.
    if activity and last and (last.role == "user" or last.role == "assistant" or last.role == "toolResult") then
      local pending = math.floor(state.session:_message_count() - activity.transcript_count)
      if pending > 0 then
        return {}, pending
      end
    end
    return util.copy(state.pending_events)
  end

  ---@param messages Neoagent.TranscriptMessage[]
  ---@param history Neoagent.TranscriptHistory
  ---@param reset? boolean
  local function publish_transcript(messages, history, reset)
    local events, pending_message_ends
    if reset and history.latest then
      events, pending_message_ends = transcript_replay(messages, history)
    end
    publish({
      type = "messages",
      messages = messages,
      history = history,
      reset = reset,
      events = events,
      pending_message_ends = pending_message_ends,
      result = reset and history.latest and util.copy(state.last_result) or nil,
    })
  end

  ---@param reset? boolean
  local function publish_messages(reset)
    local messages, history = transcript_messages(state.session)
    sync_tools()
    publish_transcript(messages, history, reset)
  end

  ---@return boolean
  local function follow_latest()
    if state.transcript_segment_id then
      local messages, history = session_lifecycle.transcript_messages(state.session)
      state.transcript_segment_id = nil
      sync_tools()
      publish_transcript(messages, history, true)
      return true
    end
    return false
  end

  ---@return true?, Neoagent.Error?
  local function commit_model_preference()
    state.session_selection_pending = false
    if not state.workspace_model_pending then
      return true
    end
    local selected = state.request_selection:model_selection()
    assert(selected, "accepted Agent submission has no Model selection")
    local level = state.request_selection:thinking_level()
    -- Acceptance commits to this Agent's destination and Profile scope. An
    -- inherited value is not evidence that the destination already contains it.
    local patch = { default_model = selected }
    patch.default_thinking_level = level == nil and vim.NIL or level
    local saved, err = save_workspace_settings(patch)
    if not saved then
      return nil, err
    end
    state.workspace_model_pending = false
    return true
  end

  ---@return Neoagent.ModelSelection?
  local function first_available_model()
    local selected, err =
      require("neoagent.models").first_available(options, auth_manager, state.provider_runtimes, supported_apis)
    if err then
      error(err, 0)
    end
    return selected
  end

  ---@param selected Neoagent.ModelSelection
  ---@return boolean
  local function configured_catalog_pending(selected)
    local configured_default = preference_defaults().default_model
    if not RequestSelection.same_model(selected, configured_default) then
      return false
    end
    local runtime = state.provider_runtimes[selected.provider]
    return runtime ~= nil
      and type(runtime.definition.catalog.discover) == "function"
      and runtime.catalog:snapshot().models[selected.model] == nil
  end

  ---@return Neoagent.Error?
  local function selection_restore_error()
    if state.session_restore then
      return util.error("session", "The Session Model is still being restored")
    end
  end

  local function require_restored_selection()
    local err = selection_restore_error()
    if err then
      error(err, 0)
    end
  end

  ---@param selected? Neoagent.ModelSelection
  ---@return Neoagent.Model
  local function ensure_model(selected)
    assert(not state.destroyed, "Agent is destroyed")
    require_restored_selection()
    require_workspace_trust()
    local current = state.request_selection:model()
    if current then
      return current
    end
    selected = selected or state.request_selection:candidate() or first_available_model()
    if not selected then
      error(util.error("model", "No models are configured"), 0)
    end
    local model, err = state.request_selection:resolve(selected)
    if not model then
      error(err, 0)
    end
    bind_provider(selected.provider)
    assert(not state.destroyed, "Agent is destroyed")
    return (assert(state.request_selection:model(), "Model selection changed while preparing"))
  end

  ---@param value string
  ---@param toolset Neoagent.AgentToolset
  ---@return Neoagent.PreparedProfilePrompt
  local function request_environment(value, toolset)
    local tools = toolset.tools
    require_workspace_trust()
    local options = configured()
    local workspace = assert(state.workspace)
    local instructions_result = { files = {}, diagnostics = {} }
    if options.agent_instructions then
      instructions_result = require("neoagent.agent_instructions").discover({
        cwd = workspace.root,
        global_files = options.agent_instructions.global_files,
        project_filenames = options.agent_instructions.project_filenames,
      })
    end
    local has_read = false
    for _, tool in ipairs(tools) do
      if type(tool.capabilities) == "table" and tool.capabilities.read_files == true then
        has_read = true
        break
      end
    end
    local skills_result = options.skills
        and has_read
        and require("neoagent.skills").discover({
          cwd = workspace.root,
          global_dirs = options.skills.global_dirs,
          project_dirs = options.skills.project_dirs,
        })
      or { skills = {}, diagnostics = {} }
    for _, diagnostic in ipairs(vim.list_extend(instructions_result.diagnostics, skills_result.diagnostics)) do
      notify(diagnostic.message .. ": " .. diagnostic.path, vim.log.levels.WARN)
    end
    local context = {
      session = state.session,
      model = state.request_selection:model(),
      workspace = workspace,
      prompt = value,
      tools = tools,
      agent_instructions = instructions_result.files,
      skills = skills_result.skills,
    }
    local prompt = options.system_prompt
    if type(prompt) == "function" then
      prompt = prompt(context)
    end
    if runtime.prepare_prompt then
      local model = context.model
      local definitions = {}
      for _, tool in ipairs(tools) do
        tool = require("neoagent.api.tool_schema").for_model(tool, model)
        definitions[#definitions + 1] = {
          name = tool.name,
          description = tool.description,
          input_schema = util.copy(tool.input_schema),
          text_input = util.copy(tool.text_input),
          capabilities = util.copy(tool.capabilities),
          prompt_snippet = tool.prompt_snippet,
          prompt_guidelines = util.copy(tool.prompt_guidelines),
        }
      end
      local prepared = runtime.prepare_prompt(util.copy({
        workspace = { cwd = workspace.cwd, root = workspace.root },
        model = model and {
          api = model.api,
          provider = model.provider,
          id = model.id,
          input = util.copy(model.input),
          supports_image_detail_original = model.supports_image_detail_original,
          context_window = model.context_window,
          thinking_levels = state.request_selection:levels(),
          native_compaction = type(model.compact) == "function",
        } or nil,
        tools = definitions,
        prompt = value,
        base_prompt = prompt,
        agent_instructions = instructions_result.files,
        skills = skills_result.skills,
        execution_guidance = toolset.system_prompt,
        execution_policy = toolset.execution_policy
            and toolset.execution_policy({ cwd = workspace.cwd, root = workspace.root })
          or { mode = toolset.execute_tool and "external" or "host", parent_tools = {} },
      }))
      assert(
        type(prepared) == "table"
          and type(prepared.system_prompt) == "string"
          and util.is_valid_utf8(prepared.system_prompt),
        "Profile returned an invalid prompt"
      )
      assert(
        prepared.prepare_request == nil or type(prepared.prepare_request) == "function",
        "Profile returned an invalid request preparer"
      )
      return prepared
    end
    return { system_prompt = prompt or "" }
  end

  ---@param path string
  local function refresh_buffer(path)
    -- Result metadata carries literal filesystem paths, already prepared by
    -- the Tool. Only model arguments undergo environment expansion.
    local absolute = fs.is_absolute(path) and path or state.workspace.cwd .. "/" .. path
    absolute = vim.fs.normalize(absolute, { expand_env = false })
    local ok, result = pcall(host_effects.refresh_file, absolute)
    if not ok then
      notify("failed to refresh changed file: " .. tostring(result), vim.log.levels.ERROR)
      return
    end
    for _, name in ipairs(result.modified or {}) do
      notify("did not reload modified buffer " .. name, vim.log.levels.WARN)
    end
    for _, err in ipairs(result.failures or {}) do
      notify("failed to reload changed buffer: " .. tostring(err), vim.log.levels.ERROR)
    end
  end

  ---@return Neoagent.ContextDisplay|false
  local function context_usage()
    local session = state.session
    local model = state.request_selection:model()
    local leaf = session:leaf_id()
    local cache = state.context_usage_cache
    if
      cache
      and cache.session == session
      and cache.leaf == leaf
      and cache.model == model
      and cache.context_window == (model and model.context_window or nil)
      and cache.live_usage == state.live_usage
    then
      return util.copy(cache.value)
    end
    local value = context_metrics.display(session, model, state.live_usage)
    state.context_usage_cache = {
      session = session,
      leaf = leaf,
      model = model,
      context_window = model and model.context_window or nil,
      live_usage = state.live_usage,
      value = util.copy(value),
    }
    return value
  end

  ---@return Neoagent.AgentContext
  local function context()
    return {
      name = options.name or false,
      model = model_label(),
      thinking = state.request_selection:thinking_level() or false,
      workspace = state.workspace.root,
      position = preferences().ui_position,
      state = activity_state(),
      context_usage = context_usage(),
      provider_status = state.provider_status or false,
      inference_stats = state.inference_stats or false,
      steering = state.steering:texts(),
    }
  end

  local function update_context()
    if not state.destroyed then
      publish({ type = "context", context = context() })
    end
  end

  ---@param provider_id? string
  bind_provider = function(provider_id)
    local previous = state.provider_binding
    if state.destroyed or (previous and previous.id or nil) == provider_id then
      return
    end
    unbind_provider()
    if state.destroyed or state.provider_binding or not provider_id then
      return
    end
    local runtime = assert(state.provider_runtimes[provider_id], "selected Model has no Provider runtime")
    local service = runtime.service
    local catalog = runtime.catalog
    local binding = { id = provider_id, unsubscribes = {} }
    state.provider_binding = binding
    ---@param unsubscribe fun()
    local function keep(unsubscribe)
      if state.provider_binding == binding then
        binding.unsubscribes[#binding.unsubscribes + 1] = unsubscribe
      else
        release_subscription(unsubscribe)
      end
    end
    local function changed()
      util.schedule(function()
        if state.provider_binding ~= binding or state.session_restore then
          return
        end
        local selected = state.request_selection:model_selection()
        if
          selected and selected.provider == provider_id
          and not state.request_selection:model()
          and catalog:snapshot().models[selected.model] ~= nil
        then
          local resolved, resolve_err = pcall(ensure_model)
          if not resolved and not state.destroyed and state.provider_binding == binding then
            local failure = util.normalize_error(resolve_err, "model")
            if rawget(failure, "pending") ~= true then
              pcall(
                notify,
                ("could not resolve %s/%s: %s"):format(selected.provider, selected.model, failure.message),
                vim.log.levels.ERROR
              )
            end
          end
        end
        update_context()
      end)
    end
    keep(catalog:subscribe(changed))
    if state.provider_binding == binding and type(service.subscribe) == "function" then
      local ok, unsubscribe = pcall(service.subscribe, service, changed)
      if not ok then
        pcall(notify, "provider subscription failed: " .. tostring(unsubscribe), vim.log.levels.ERROR)
      elseif type(unsubscribe) == "function" then
        keep(unsubscribe)
      end
    end
    if not state.session_restore then
      update_context()
    end
  end

  ---@param event Neoagent.AgentEvent
  provider_event = function(event)
    local service = model_service()
    if service and type(service.on_event) == "function" then
      pcall(service.on_event, service, util.copy(event))
    end
  end

  local sessions = session_lifecycle.new({
    state = state,
    restore_on_open = runtime.restore_session_selection == true,
    notify = notify,
    publish_messages = publish_messages,
    update_context = update_context,
    restore_selection = function(stored, current)
      local _, err = state.request_selection:restore(stored, current)
      if current() and (not err or err.kind ~= "cancelled") then
        local selected = state.request_selection:model_selection()
        bind_provider(selected and selected.provider or nil)
      end
      return err
    end,
  })

  local runs = require("neoagent.agent.run_lifecycle").new({
    state = state,
    config = options,
    notify = notify,
    publish = publish,
    publish_messages = publish_messages,
    update_context = update_context,
    sync_tools = sync_tools,
    follow_latest = follow_latest,
    require_workspace_trust = require_workspace_trust,
    ensure_session = ensure_session,
    ensure_model = ensure_model,
    commit_model_preference = commit_model_preference,
    copy_toolset = copy_toolset,
    request_environment = request_environment,
    refresh_buffer = refresh_buffer,
    provider_event = provider_event,
    interaction = runtime.interaction,
    compaction_run = runtime.compaction_run,
    compaction_component = runtime.compaction_component,
    bind_tool_context = runtime.bind_tool_context,
    acquire_provider = function()
      local service = assert(model_service(), "selected Model has no Provider Service")
      local lease, err = provider_service.acquire_use(service)
      if not lease then
        error(err, 0)
      end
      return function()
        return lease:release()
      end
    end,
  })

  ---@return true?, Neoagent.Error?
  function agent:prepare()
    local ok, err = pcall(function()
      require_restored_selection()
      if state.pending_warning then
        local warning = state.pending_warning
        state.pending_warning = nil
        report(warning, vim.log.levels.WARN)
      end
      if workspace_trust then
        require_workspace_trust(state.workspace.root)
      end
      local selected = state.request_selection:candidate() or first_available_model()
      if selected then
        if configured_catalog_pending(selected) then
          state.request_selection:stage(selected)
          bind_provider(selected.provider)
        else
          local prepared, prepare_err = pcall(ensure_model, selected)
          if not prepared then
            local failure = util.normalize_error(prepare_err, "model")
            if (failure.kind ~= "auth" and failure.kind ~= "model") or rawget(failure, "pending") ~= true then
              error(failure, 0)
            end
          end
        end
      end
      update_context()
    end)
    if not ok then
      local failure = util.normalize_error(err, "agent")
      if not state.destroyed and rawget(failure, "pending") ~= true then
        notify(failure.message, vim.log.levels.ERROR)
      end
      return nil, failure
    end
    return true
  end

  ---@param text string
  ---@return Neoagent.AgentRun|true|nil, Neoagent.Error?, integer?, ("turn"|"steering")?
  function agent:send(text)
    return runs.send(text)
  end

  ---@param text string
  ---@return true?, Neoagent.Error?, integer?, "steering"?
  function agent:steer(text)
    return runs.steer(text)
  end

  ---@return string[], integer[]
  function agent:dequeue_steering()
    return runs.dequeue_steering()
  end

  ---@param id integer
  ---@return Neoagent.AgentRun?, Neoagent.Error?, integer?, "turn"?
  function agent:resubmit_steering(id)
    return runs.resubmit_steering(id)
  end

  ---@param instructions string?
  ---@return Neoagent.AgentRun?, Neoagent.Error?
  function agent:compact(instructions)
    return runs.compact(instructions)
  end

  ---@return boolean
  function agent:stop()
    return runs.stop()
  end

  ---@param entry_id string
  ---@return true?, Neoagent.Error?
  function agent:branch(entry_id)
    return sessions.branch(entry_id)
  end

  ---@param direction 'first'|'previous'|'next'|'latest'
  ---@return boolean?, Neoagent.Error?
  function agent:navigate_transcript(direction)
    assert(
      direction == "first" or direction == "previous" or direction == "next" or direction == "latest",
      "invalid transcript direction"
    )
    if state.destroyed then
      return nil, util.error("agent", "Agent is destroyed")
    end
    local segment_id = state.transcript_segment_id
    local projection_direction
    if direction == "latest" then
      if not segment_id then
        return false
      end
      segment_id = nil
    else
      projection_direction = direction
    end
    local ok, messages, history =
      pcall(session_lifecycle.transcript_messages, state.session, segment_id, projection_direction)
    if not ok then
      return nil, util.normalize_error(messages, "session")
    end
    if
      direction ~= "latest"
      and (history.id == state.transcript_segment_id or (not state.transcript_segment_id and history.latest))
    then
      return false
    end
    state.transcript_segment_id = not history.latest and history.id or nil
    publish_transcript(messages, history, true)
    return true
  end
  ---@param on_selected? fun(id: string)
  ---@return true?
  function agent:select_branch(on_selected)
    local entries = state.session:entries()
    local current = state.session:leaf_id()
    local choices = {}
    for _, entry in ipairs(entries) do
      if entry.type == "message" or entry.type == "compaction" then
        choices[#choices + 1] = {
          id = entry.id,
          label = session_lifecycle.entry_label(entry, current),
        }
      end
    end
    if #choices == 0 then
      notify("the active session has no entries")
      return nil
    end
    present_value("select", {
      prompt = "Branch",
      items = choices,
    }, function(entry_id)
      local moved = agent:branch(entry_id)
      if moved and on_selected then
        on_selected(entry_id)
      end
    end)
    return true
  end

  ---@param on_selected? fun(model: Neoagent.Model)
  ---@return true?, Neoagent.Error?
  function agent:select_model(on_selected)
    local trusted, trust_err = pcall(require_workspace_trust)
    if not trusted then
      local failure = util.normalize_error(trust_err, "workspace_trust")
      notify(failure.message, vim.log.levels.ERROR)
      return nil, failure
    end
    if state.activity then
      notify("cannot change model while the agent is running", vim.log.levels.WARN)
      return nil
    end
    local choices, err =
      require("neoagent.models").available(options, auth_manager, state.provider_runtimes, supported_apis)
    if not choices then
      assert(err)
      notify(err.message .. (err.detail and ": " .. err.detail or ""), vim.log.levels.ERROR)
      return nil
    end
    if #choices == 0 then
      notify("no models configured")
      return nil
    end
    present_model_choices(choices, function(choice)
      local provider_id, model_id = choice:match("^([^/]+)/(.+)$")
      if provider_id then
        local model = agent:set_model(provider_id, assert(model_id))
        if model and on_selected then
          on_selected(model)
        end
      end
    end)
    return true
  end

  ---@param provider_id string
  ---@param model_id string
  ---@return Neoagent.Model?, Neoagent.Error?
  function agent:set_model(provider_id, model_id)
    if state.activity then
      notify("cannot change model while the agent is running", vim.log.levels.WARN)
      return nil
    end
    local trusted, trust_err = pcall(require_workspace_trust)
    if not trusted then
      local failure = util.normalize_error(trust_err, "workspace_trust")
      notify(failure.message, vim.log.levels.ERROR)
      return nil, failure
    end
    local model, model_err = state.request_selection:select(provider_id, model_id, configured().default_thinking_level)
    if not model then
      assert(model_err)
      notify(model_err.message, vim.log.levels.ERROR)
      return nil, model_err
    end
    state.live_usage, state.provider_status, state.inference_stats = nil, nil, nil
    bind_provider(provider_id)
    update_context()
    return model
  end

  ---@return Neoagent.ThinkingLevel[]?, Neoagent.Error?
  function agent:available_thinking_levels()
    local ok, model = pcall(ensure_model)
    if not ok then
      return nil, util.normalize_error(model, "model")
    end
    return state.request_selection:levels()
  end

  ---@return Neoagent.ThinkingLevel?
  function agent:get_thinking_level()
    return state.request_selection:thinking_level()
  end

  ---@param level unknown
  ---@return Neoagent.ThinkingLevel?, Neoagent.Error?
  function agent:set_thinking_level(level)
    if state.activity then
      notify("cannot change thinking level while the agent is running", vim.log.levels.WARN)
      return nil
    end
    local restore_err = selection_restore_error()
    if restore_err then
      notify(restore_err.message, vim.log.levels.WARN)
      return nil, restore_err
    end
    local selected, err = state.request_selection:set_thinking_level(level)
    if not selected then
      assert(err)
      notify(err.message, err.message:match("not supported") and vim.log.levels.WARN or vim.log.levels.ERROR)
      return nil, err
    end
    update_context()
    return selected
  end

  ---@return Neoagent.ThinkingLevel?, Neoagent.Error?
  function agent:cycle_thinking_level()
    if state.activity then
      notify("cannot change thinking level while the agent is running", vim.log.levels.WARN)
      return nil
    end
    local ok, model = pcall(ensure_model)
    if not ok then
      local failure = util.normalize_error(model, "model")
      notify(failure.message, vim.log.levels.ERROR)
      return nil, failure
    end
    local level, err = state.request_selection:cycle_thinking_level()
    if not level then
      assert(err)
      notify(err.message, vim.log.levels.WARN)
      return nil, err
    end
    update_context()
    notify("thinking level: " .. level)
    return level
  end

  ---@param position Neoagent.UiPosition
  ---@return Neoagent.UiPosition?, Neoagent.Error?
  function agent:set_ui_position(position)
    if not ui_positions[position] then
      return nil, util.error("ui", "invalid window position")
    end
    local saved, err = save_workspace_settings({ ui_position = position })
    if not saved then
      return nil, err
    end
    local overrides = state.request_selection:workspace_preferences()
    overrides.ui_position = position
    state.request_selection:set_workspace_preferences(overrides)
    update_context()
    return position
  end

  ---@return string
  function agent:id()
    return agent_id
  end
  ---@return string?
  function agent:profile_id()
    return profile_id
  end
  ---@return string
  function agent:label()
    return agent_label
  end
  ---@return Neoagent.AgentApplet?
  function agent:applet()
    return state.applet
  end

  ---@param applet Neoagent.AgentApplet
  ---@return Neoagent.AgentApplet
  function agent:attach_applet(applet)
    assert(not state.destroyed, "Agent is destroyed")
    assert(type(applet) == "table" and type(applet.destroy) == "function", "agent Applet is invalid")
    assert(state.applet == nil or state.applet == applet, "Agent already owns an Applet")
    state.applet = applet
    return applet
  end

  ---@param applet Neoagent.AgentApplet
  ---@return Neoagent.AgentApplet
  function agent:detach_applet(applet)
    assert(not state.destroyed, "Agent is destroyed")
    assert(state.applet == applet, "Agent Applet is not owned by the caller")
    state.applet = nil
    return applet
  end

  ---@param source "dialog"|"presentation"
  ---@param value Neoagent.AgentAttention|false|nil
  ---@return Neoagent.AgentActivitySnapshot
  function agent:set_attention(source, value)
    assert(source == "dialog" or source == "presentation", "attention source must be dialog or presentation")
    if value == nil or value == false then
      state.attention[source] = nil
    else
      assert(
        type(value) == "table"
          and (value.kind == "dialog" or value.kind == "input" or value.kind == "select" or value.kind == "notice")
          and type(value.label) == "string"
          and value.label ~= "",
        "Agent attention is invalid"
      )
      state.attention[source] = {
        kind = value.kind,
        label = value.label:sub(1, 160),
      }
    end
    publish_activity()
    return activity_snapshot()
  end

  ---@return Neoagent.AgentActivitySnapshot
  function agent:activity()
    return util.copy(activity_snapshot())
  end

  ---@return Neoagent.AgentSummary
  function agent:summary()
    return {
      id = agent_id,
      profile_id = profile_id,
      session_id = state.session:id(),
      label = agent_label,
      workspace = state.workspace.root,
      model = model_label(),
      activity = activity_snapshot(),
    }
  end

  ---@param listener fun(activity: Neoagent.AgentActivitySnapshot)
  ---@return fun()
  function agent:subscribe_activity(listener)
    assert(type(listener) == "function", "agent activity listener must be a function")
    state.next_activity_listener_id = state.next_activity_listener_id + 1
    local id = state.next_activity_listener_id
    state.activity_listeners[id] = listener
    local ok, err = pcall(listener, agent:activity())
    if not ok then
      state.activity_listeners[id] = nil
      error(err, 0)
    end
    return function()
      state.activity_listeners[id] = nil
    end
  end

  ---@param listener fun(publication: Neoagent.AgentPublication)
  ---@return fun()
  function agent:subscribe(listener)
    assert(type(listener) == "function", "agent listener must be a function")
    state.next_listener_id = state.next_listener_id + 1
    local id = state.next_listener_id
    state.listeners[id] = listener
    return function()
      state.listeners[id] = nil
    end
  end

  ---@return Neoagent.AgentSnapshot
  function agent:snapshot()
    local messages, history = transcript_messages(state.session)
    sync_tools()
    local events, pending_message_ends = transcript_replay(messages, history)
    return {
      revision = state.publication_revision,
      messages = messages,
      history = history,
      context = context(),
      events = events,
      pending_message_ends = pending_message_ends,
      result = history.latest and util.copy(state.last_result) or nil,
    }
  end

  ---@return Neoagent.Session
  function agent:get_session()
    return state.session
  end
  ---@return Neoagent.Model?
  function agent:get_model()
    return state.request_selection:model()
  end
  ---@return Neoagent.ModelSelection?
  function agent:get_model_selection()
    return state.request_selection:model_selection()
  end
  ---@return Neoagent.Workspace
  function agent:get_workspace()
    return state.workspace
  end
  ---@return Neoagent.ProcessSessions
  function agent:get_process_sessions()
    assert(not state.destroyed, "Agent is destroyed")
    return state.process_sessions
  end
  ---@return Neoagent.Dialogs
  function agent:dialogs()
    return state.dialogs
  end

  ---@return Neoagent.AgentToolset
  function agent:get_toolset()
    return copy_toolset(state.toolset)
  end

  ---@param name string
  ---@return Neoagent.RenderTool?
  function agent:_render_tool(name)
    for _, tool in ipairs(state.toolset.tools) do
      if tool.name == name then
        return { name = tool.name, render = tool.render }
      end
    end
  end

  ---@param value Neoagent.AgentToolset
  ---@return Neoagent.AgentToolset?, Neoagent.Error?
  function agent:set_toolset(value)
    if state.activity then
      local err = util.error("agent", "Cannot change tools while the agent is running")
      notify(err.message, vim.log.levels.WARN)
      return nil, err
    end
    local selected = copy_toolset(value)
    local previous = copy_toolset(state.toolset)
    state.toolset = selected
    if workspace_trust then
      workspace_trust:set_sandbox_status(
        selected.sandbox and selected.sandbox:status() or { enabled = false, active = false }
      )
    end
    -- Accepted Tool changes invalidate presentation in every transcript segment.
    publish_messages(true)
    return previous
  end

  ---@return Neoagent.Config<Neoagent.AgentToolEnvironment>
  function agent:config()
    return config.copy(options)
  end

  ---@param overrides? Neoagent.UIConfigInput
  ---@return Neoagent.UIPresentation
  function agent:presentation(overrides)
    return runtime.presentation(overrides)
  end

  ---@return Neoagent.WorkspaceTrust?
  function agent:workspace_trust()
    return workspace_trust
  end
  ---@return Neoagent.Presenter
  function agent:presenter()
    return presenter
  end
  ---@return boolean
  function agent:is_running()
    return state.activity ~= nil
  end
  ---@return boolean
  function agent:is_destroyed()
    return state.destroyed
  end

  function agent:destroy()
    if state.destroyed then
      return
    end
    state.destroyed = true
    state.process_sessions:close("Agent destroyed")
    local activity = state.activity
    if activity and activity.run then
      activity.run:cancel()
    end
    for _, run in pairs(state.presentation_runs) do
      run:cancel()
    end
    unbind_provider()
    if not activity then
      local destroy_runtimes = state.destroy_runtimes
      state.destroy_runtimes = nil
      if destroy_runtimes then
        pcall(destroy_runtimes)
      end
    end
    state.presentation_runs = {}
    local applet = state.applet
    state.applet = nil
    if applet then
      pcall(applet.destroy, applet)
    end
    if owns_dialogs then
      pcall(state.dialogs.cancel_pending, state.dialogs, "Agent was destroyed", { presenter_unavailable = true })
    end
    if owns_presenter then
      pcall(presenter.destroy, presenter)
    end
    state.listeners = {}
    state.activity_listeners = {}
    state.attention = {}
    if state.release_exit then
      state.release_exit()
    end
  end

  local initialized, failure = pcall(function()
    initialize_workspace_settings()
    assert(sessions.initialize())
    if workspace_trust then
      workspace_trust:set_sandbox_status(
        toolset.sandbox and toolset.sandbox:status() or { enabled = false, active = false }
      )
    end
    publish_messages()
    state.release_exit = host_effects.on_exit(function()
      agent:destroy()
    end)
  end)
  if not initialized then
    -- Composition still owns the supplied dependencies until this returns.
    state.process_sessions:close("Agent construction failed")
    unbind_provider()
    error(failure, 0)
  end

  return agent
end

return M
