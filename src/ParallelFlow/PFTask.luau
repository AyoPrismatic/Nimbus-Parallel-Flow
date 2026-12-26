--!strict
--!optimize 2
local Task = {}
Task.__index = Task

-- represents a running parallel task / future

type Callback = (any, boolean) -> ()
type State = {
	id: any,
	cancelled: boolean,
	completed: boolean,
	ok: boolean,
	result: any,
	errors: {{index: number, message: string}}?,
	_onComplete: {Callback}?,
	_waiters: {thread}?,
}
export type Future = typeof(setmetatable({} :: State, Task))

function Task.new(id: any?): Future
	local self = setmetatable({
		id = id,
		cancelled = false,
		completed = false,
		ok = false,
		result = nil,
		_onComplete = nil,
		_waiters = nil, -- threads parked in :Await()/:Wait()
	} :: State, Task)
	return self
end

local function wake(self: Future)
	if self._waiters then
		local ws = self._waiters
		self._waiters = nil
		for _, th in ws do
			task.spawn(th)
		end
	end
end

function Task.Cancel(self: Future)
	if self.completed then return end
	self.cancelled = true
	self._onComplete = nil -- a cancelled task never settles, so its callbacks can't run
	wake(self) -- unblock anyone waiting
end

function Task.IsCancelled(self: Future)
	return self.cancelled
end

function Task.IsCompleted(self: Future)
	return self.completed
end

-- Yields until the task settles and RETURNS the result (nil if cancelled/failed).
function Task.Await(self: Future)
	if not self.completed and not self.cancelled then
		local waiters = self._waiters or {}
		self._waiters = waiters
		table.insert(waiters, coroutine.running())
		coroutine.yield()
	end
	return self.result
end

-- Backward-compatible: yields until settled, no return value.
function Task.Wait(self: Future)
	self:Await()
end

function Task._finish(self: Future, res: any, ok: boolean)
	if self.completed or self.cancelled then return end
	self.completed = true
	self.result = res
	self.ok = ok
	local callbacks = self._onComplete
	if callbacks then
		self._onComplete = nil
		for _, fn in callbacks do task.spawn(fn, res, ok) end
	end
	wake(self)
end

function Task.OnComplete(self: Future, fn: Callback)
	-- if already settled, fire immediately
	if self.completed and not self.cancelled then
		task.spawn(fn, self.result, self.ok)
	elseif not self.cancelled then -- a cancelled task never settles, so its callbacks would never run
		local callbacks = self._onComplete
		if callbacks then table.insert(callbacks, fn) else self._onComplete = {fn} end
	end
	return self
end

return Task
