local assert = require("luassert")
local Steering = require("neoagent.agent.steering")

describe("neoagent Agent steering ownership", function()
  it("offers, acknowledges, claims, and restores records by identity", function()
    local queue = Steering.new()
    local first = queue:enqueue(1, "first", 10)
    local second = assert(queue:enqueue(2, "second", 20))
    assert.are.same({
      id = 1,
      message = { role = "user", content = "first", timestamp = 10 },
    }, first)
    assert.are.same({ "first", "second" }, queue:texts())

    local offered, reject = queue:offer()
    assert(reject)
    assert.are.same(first, offered)
    local pending_claim, pending_err = queue:claim(second.id)
    assert.is_nil(pending_claim)
    assert.matches("acknowledgement is pending", assert(pending_err).message)
    assert.are.same(first, reject(false))
    assert.are.same({ "first", "second" }, queue:texts())

    offered, reject = queue:offer()
    assert(reject)
    assert.are.same(first, offered)
    assert.are.same(first, reject(true))
    assert.is_false(reject(true))
    assert.are.same({ "second" }, queue:texts())

    local claim = assert(queue:claim(second.id))
    assert.are.same(second, claim.record)
    assert.are.same({}, queue:texts())
    assert.is_true(claim:rollback())
    assert.is_false(claim:rollback())
    assert.are.same({ "second" }, queue:texts())

    claim = assert(queue:claim(second.id))
    assert.is_true(claim:commit())
    assert.is_false(claim:commit())
    assert.is_false(claim:rollback())
    assert.are.same({}, queue:texts())
  end)

  it("dequeues copied records and rejects unavailable claims", function()
    local queue = Steering.new()
    queue:enqueue(3, "queued", 30)
    local records = queue:dequeue_all()
    assert(records[1]).message.content = "changed"
    assert.are.same({}, queue:texts())
    local claim, err = queue:claim(3)
    assert.is_nil(claim)
    assert.matches("unavailable", assert(err).message)
  end)

  it("retains the last valid edit when a claimed prompt is restored", function()
    local queue = Steering.new()
    assert(queue:enqueue(1, "original", 10))
    assert(queue:enqueue(2, "next", 20))
    local claim = assert(queue:claim(1, "edited"))
    assert.are.equal("edited", claim.record.message.content)
    assert(claim:rollback())
    local invalid, err = queue:claim(1, "bad\255")
    assert.is_nil(invalid)
    assert.matches("invalid steering message", assert(err).message)
    assert.are.same({ "edited", "next" }, queue:texts())
  end)

  it("moves only the retried prompt to the tail and preserves its identity", function()
    local queue = Steering.new()
    assert(queue:enqueue(1, "held", 10))
    assert(queue:enqueue(2, "original", 20))
    assert(queue:enqueue(3, "new", 30))
    local retry = assert(queue:enqueue(4, "edited", 40, 2))
    assert.are.equal(2, retry.id)
    assert.are.same({ "held", "new", "edited" }, queue:texts())
    local first, settle = queue:offer(2)
    assert.are.equal(3, assert(first).id)
    assert(settle)(true)
    assert.are.equal(2, queue:next_id(2))
    local offered, commit = queue:offer(2)
    assert.are.equal("edited", assert(offered).message.content)
    local replaced, err = queue:enqueue(5, "late edit", 50, 2)
    assert.is_nil(replaced)
    assert.matches("acknowledgement is pending", assert(err).message)
    assert(commit)(true)
    assert.is_nil(queue:next_id(2))
    assert.are.same({ "held" }, queue:texts())
    local missing, missing_err = queue:enqueue(6, "late retry", 60, 2)
    assert.is_nil(missing)
    assert.matches("unavailable", assert(missing_err).message)
  end)

  it("rejects invalid messages without changing the queue", function()
    local queue = Steering.new()
    assert(queue:enqueue(1, "valid", 10))
    for _, values in ipairs({
      { 2, "   ", 20 },
      { 2, "bad\255", 20 },
      { 2, "text", 1.5 },
      { 2, "text", nil },
      { 0, "text", 20 },
      { 1, "duplicate", 20 },
    }) do
      local record, err = queue:enqueue(values[1] --[[@as integer]], values[2] --[[@as string]],
        values[3] --[[@as integer]])
      assert.is_nil(record)
      assert.are.equal("steering", assert(err).kind)
      assert.are.same({ "valid" }, queue:texts())
    end
  end)
end)
