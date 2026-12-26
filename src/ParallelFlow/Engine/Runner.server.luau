--!strict
--!optimize 2
-- boots up the runtime engine for each actor
local actor = script:GetActor()
if not actor then return end

-- setup the engine
local ref = actor:FindFirstChild("PF_Library")
local library = if ref and ref:IsA("ObjectValue") then ref.Value else script.Parent.Parent.Parent
assert(library, "missing ParallelFlow library")
-- The cloned runner resolves the actual package through the Actor's ObjectValue.
local loadModule = require
local lib = loadModule(library:FindFirstChild("Serializer") :: ModuleScript)
local engineFolder = assert(library:FindFirstChild("Engine"))
local engine = loadModule(engineFolder:FindFirstChild("Runtime") :: ModuleScript)

engine.start(actor, lib)
