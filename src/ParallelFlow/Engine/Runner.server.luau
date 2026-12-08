-- boots up the runtime engine for each actor
local actor = script:GetActor()
if not actor then return end

-- setup the engine
local ref = actor:FindFirstChild("PF_Library")
local library = if ref then ref.Value else script.Parent.Parent.Parent
local lib = require(library.Serializer)
local engine = require(library.Engine.Runtime)

engine.start(actor, lib)
