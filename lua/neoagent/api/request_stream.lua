local util = require("neoagent.util")
local async = require("neoagent.async")
local image_encoding = require("neoagent.api.images")
local files = require("neoagent.files")
local semantic = require("neoagent.semantic_message")
local M = {}

---@class Neoagent.ImageRequest
---@field stream fun(transport: Neoagent.HttpClient, plan: Neoagent.RequestPlan, dependencies: Neoagent.RequestDependencies, options: Neoagent.RequestStreamOptions): Neoagent.Run<Neoagent.HttpResult, nil>

---@alias Neoagent.RequestDependencies Neoagent.StreamOptions|Neoagent.NativeCompactionOptions

---@class Neoagent.RequestStreamOptions
---@field on_event fun(value: Neoagent.JsonValue)
---@field on_done_marker? fun()
---@field on_encode? fun(url: string, headers: table<string, unknown>?, model: Neoagent.JsonValue?)
---@field max_body_bytes? integer

---@param images? Neoagent.ImageRequest
---@return Neoagent.ImageRequest?
function M.validate(images)
  assert(
    images == nil or type(images) == "table" and type(images.stream) == "function",
    "image request dependency requires stream"
  )
  return images
end

---@async
---@param plan Neoagent.RequestPlan
---@param images Neoagent.ImageEncoder
---@param options Neoagent.RequestStreamOptions
---@param headers? table<string, unknown>
---@return string
function M.encode(plan, images, options, headers)
  local payload = plan.encode(images)
  if options.on_encode then
    options.on_encode(plan.request.url, headers, payload.model)
  end
  return util.json_encode(payload)
end

-- Keep the wire facts local to one attempt. Only the adapter can establish
-- that HTTP, protocol decoding and semantic validation all succeeded.
---@param model Neoagent.Model
---@param opts Neoagent.StreamOptions
function M.inference(model, opts)
  local publish = opts._preparation and opts._preparation.on_inference
  ---@type Neoagent.InferenceRoute?
  local route
  local function capture(url, headers, id)
    route = {
      provider = model.provider,
      api = model.api,
      model = type(id) == "string" and id or nil,
      url = url,
      headers = headers and util.shallow_copy(headers),
    }
  end
  ---@param value unknown
  ---@return Neoagent.ModelResult
  local function finish(value)
    local message, err = semantic.normalize_model_response(value)
    if not message then
      return { ok = false, error = err }
    end
    if publish and route then
      publish(message, route)
    end
    return { ok = true, message = message, text = util.text_content(message.content) }
  end
  return { on_encode = publish and capture or nil, finish = finish }
end

---@param transport Neoagent.HttpClient
---@param plan Neoagent.RequestPlan
---@param dependencies Neoagent.RequestDependencies
---@param options Neoagent.RequestStreamOptions
---@param images? Neoagent.ImageRequest
---@return Neoagent.Run<Neoagent.HttpResult, nil>
function M.send(transport, plan, dependencies, options, images)
  return async.run(function()
    require("neoagent.api.request_preparation").validate_execution(dependencies, plan)
    local published, err = files.check_messages(dependencies.files, plan.messages)
    if not published then
      error(err, 0)
    end
    if images then
      return images.stream(transport, plan, dependencies, options):await()
    end
    local request = plan.request
    local body = M.encode(plan, image_encoding.inline(plan.api, dependencies.files), options, request.headers)
    if options.max_body_bytes and #body > options.max_body_bytes then
      error(util.error("files", "Request exceeds the provider HTTP body limit"), 0)
    end
    return transport
      .stream({
        request = { url = request.url, headers = request.headers, body = body, timeout_ms = request.timeout_ms },
        on_event = options.on_event,
        on_done_marker = options.on_done_marker,
      })
      :await()
  end)
end

return M
