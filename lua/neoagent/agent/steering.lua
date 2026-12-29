local semantic_message = require("neoagent.semantic_message")
local util = require("neoagent.util")

local M = {}
---@class Neoagent.SteeringMessage: Neoagent.UserMessage
---@field content string

---@class Neoagent.SteeringRecord
---@field id integer
---@field message Neoagent.SteeringMessage
---@field requeued_at? integer Submission sequence of an explicit retry.

---@class Neoagent.SteeringClaim
---@field record Neoagent.SteeringRecord
---@field commit fun(self: Neoagent.SteeringClaim): boolean
---@field rollback fun(self: Neoagent.SteeringClaim): boolean

---@class Neoagent.Steering
---@field _records Neoagent.SteeringRecord[]
---@field _offered? Neoagent.SteeringRecord
local Steering = {}
Steering.__index = Steering

---@overload fun(record: Neoagent.SteeringRecord): Neoagent.SteeringRecord
---@param record? Neoagent.SteeringRecord
---@return Neoagent.SteeringRecord?
local function copy_record(record)
  return record and util.copy(record) or nil
end

---@param self Neoagent.Steering
---@param id integer
---@return integer?, Neoagent.SteeringRecord?
---@return_overload integer, Neoagent.SteeringRecord
---@return_overload nil, nil
local function index_of(self, id)
  for index, record in ipairs(self._records) do
    if record.id == id then
      return index, record
    end
  end
end

---@return Neoagent.Steering
function Steering.new()
  return setmetatable({
    _records = {},
    _offered = nil,
  }, Steering)
end

---@param text string
---@param timestamp integer?
---@return Neoagent.SteeringMessage?, Neoagent.Error?
local function steering_message(text, timestamp)
  if type(text) ~= "string" or util.trim(text) == "" then
    return nil, util.error("steering", "steering text must contain content")
  end
  if
    type(timestamp) ~= "number"
    or timestamp < 0
    or timestamp % 1 ~= 0
    or timestamp ~= timestamp
    or timestamp == math.huge
  then
    return nil, util.error("steering", "steering timestamp must be a non-negative integer")
  end
  local message, message_err = semantic_message.normalize({
    role = "user",
    content = text,
    timestamp = timestamp,
  })
  if not message then
    return nil, util.error("steering", "invalid steering message", message_err)
  end
  ---@cast message Neoagent.SteeringMessage
  return message
end

---@param id integer
---@param text string
---@param timestamp integer
---@param restored_id? integer
---@return Neoagent.SteeringRecord?, Neoagent.Error?
function Steering:enqueue(id, text, timestamp, restored_id)
  if type(id) ~= "number" or id < 1 or id % 1 ~= 0 then
    return nil, util.error("steering", "steering id must be a positive integer")
  end
  if index_of(self, id) then
    return nil, util.error("steering", "steering ids must be unique")
  end
  local message, err = steering_message(text, timestamp)
  if not message then
    return nil, err
  end
  if restored_id then
    local index, previous = index_of(self, restored_id)
    if not previous then
      return nil, util.error("steering", "Steering submission is unavailable")
    end
    if previous == self._offered then
      return nil, util.error("agent", "Steering acknowledgement is pending")
    end
    table.remove(self._records, index)
  end
  -- An explicit retry keeps its identity but takes a new place in the queue.
  local record = { id = restored_id or id, message = message, requeued_at = restored_id and id }
  self._records[#self._records + 1] = record
  return copy_record(record)
end

---@param self Neoagent.Steering
---@param after integer
---@return Neoagent.SteeringRecord?
local function next_record(self, after)
  for _, record in ipairs(self._records) do
    if (record.requeued_at or record.id) > after then
      return record
    end
  end
end

---@param after integer
---@return integer?
function Steering:next_id(after)
  local record = next_record(self, after)
  return record and record.id
end

---@return string[]
function Steering:texts()
  return vim.tbl_map(function(record)
    return record.message.content
  end, self._records)
end

---@param after? integer
---@return Neoagent.SteeringRecord?, (fun(committed: boolean): Neoagent.SteeringRecord|false)?
function Steering:offer(after)
  assert(self._offered == nil, "a steering record is already awaiting acknowledgement")
  local record = next_record(self, after or 0)
  if not record then
    return nil
  end
  self._offered = record
  local active = true
  ---@param committed boolean
  ---@return Neoagent.SteeringRecord|false
  local function acknowledge(committed)
    if not active then
      return false
    end
    active = false
    if self._offered == record then
      self._offered = nil
    end
    if committed then
      local index, current = index_of(self, record.id)
      if current == record then
        table.remove(self._records, index)
      end
    end
    return copy_record(record)
  end
  return copy_record(record), acknowledge
end

---@param id integer
---@param text? string
---@return Neoagent.SteeringClaim?, Neoagent.Error?
function Steering:claim(id, text)
  assert(type(id) == "number" and id >= 1 and id % 1 == 0, "steering id must be a positive integer")
  if self._offered then
    return nil, util.error("steering", "Cannot claim steering while acknowledgement is pending")
  end
  local index, record = index_of(self, id)
  if not record then
    return nil, util.error("steering", "Steering submission is unavailable")
  end
  if text ~= nil and text ~= record.message.content then
    local message, err = steering_message(text, record.message.timestamp)
    if not message then
      return nil, util.error("agent", assert(err).message, err)
    end
    record.message = message
  end
  table.remove(self._records, index)
  local active = true
  local owner = self
  local claim = { record = copy_record(record) }
  function claim:commit()
    if not active then
      return false
    end
    active = false
    return true
  end
  function claim:rollback()
    if not active then
      return false
    end
    active = false
    table.insert(owner._records, math.min(index, #owner._records + 1), record)
    return true
  end
  return claim
end

---@return Neoagent.SteeringRecord[]
function Steering:dequeue_all()
  assert(self._offered == nil, "cannot dequeue steering while acknowledgement is pending")
  local records = util.copy(self._records)
  self._records = {}
  return records
end

---@return boolean
function Steering:clear()
  assert(self._offered == nil, "cannot clear steering while acknowledgement is pending")
  local changed = #self._records > 0
  self._records = {}
  return changed
end

M.new = Steering.new
M.Steering = Steering

return M
