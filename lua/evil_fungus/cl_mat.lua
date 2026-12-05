EvilFungus = EvilFungus or {}

local old = EvilFungus.Client
if old then
	for _, chunk in pairs(old.chunks) do
		if chunk.mesh then chunk.mesh:Destroy() end
		if chunk.lod1 then chunk.lod1:Destroy() end
		if chunk.denseMesh then chunk.denseMesh:Destroy() end
		if chunk.denseLod1 then chunk.denseLod1:Destroy() end
		if chunk.webMesh then chunk.webMesh:Destroy() end
		chunk.mesh, chunk.lod1, chunk.denseMesh, chunk.denseLod1, chunk.webMesh, chunk.webSheets, chunk.count = nil, nil, nil, nil, nil, nil, 0
	end
	for _, cell in pairs(old.cells or {}) do
		if cell.far then cell.far:Destroy() end
		if cell.farDense then cell.farDense:Destroy() end
		if cell.farWeb then cell.farWeb:Destroy() end
		cell.far, cell.farDense, cell.farWeb = nil, nil, nil
	end
	for _, cell in pairs(old.bodyCells or {}) do
		if cell.bodyMesh then cell.bodyMesh:Destroy() end
		if cell.bodyDenseMesh then cell.bodyDenseMesh:Destroy() end
		cell.bodyMesh, cell.bodyDenseMesh = nil, nil
	end
end

local M = { nodes = {}, edges = {}, chunks = {}, cells = {}, due = {}, body = {}, bodyCells = {}, count = 0 }
EvilFungus.Client = M

local CHUNK = 64
local SETTLED_CHUNK = 256
local SETTLED_DELAY = 1.5
-- Chunks are filed into bigger cells, so a view can rule out whole stretches of fungus at once.
local CELL = 512
-- How far a strand can stick out past the chunk it's filed under.
local REACH = 32
local LEVELS = 15
local BODY_MAX_MASS = 8
local GROWN = 0.4
local THICKENED = 2
local CHECK = 2
local RESYNC = 6
local SHORT = 0.5

M.LEVELS = LEVELS

local function CellAt(x, y, z)
	local ix, iy, iz = math.floor(x / CELL), math.floor(y / CELL), math.floor(z / CELL)
	local key = (ix + 512) * 1048576 + (iy + 512) * 1024 + (iz + 512)
	local cell = M.cells[key]
	if not cell then
		-- A chunk is filed by its middle, so the cell's own edges are overshot by half the biggest chunk, plus REACH.
		cell = { key = key, chunks = {}, dirty = true, farStale = true,
			cx = (ix + 0.5) * CELL, cy = (iy + 0.5) * CELL, cz = (iz + 0.5) * CELL, R = CELL * 0.866 + SETTLED_CHUNK * 0.866 + REACH }
		M.cells[key] = cell
	end
	return cell
end

local function ChunkAt(pos, size)
	size = size or CHUNK
	local ix, iy, iz = math.floor(pos.x / size), math.floor(pos.y / size), math.floor(pos.z / size)
	local key = ((ix + 512) * 1048576 + (iy + 512) * 1024 + (iz + 512)) * 2 + (size == CHUNK and 0 or 1)
	local chunk = M.chunks[key]
	if not chunk then
		local cx, cy, cz = (ix + 0.5) * size, (iy + 0.5) * size, (iz + 0.5) * size
		chunk = { key = key, edges = {}, patches = {}, count = 0, settled = size ~= CHUNK or nil,
			cx = cx, cy = cy, cz = cz, R = size * 0.866 + REACH, cell = CellAt(cx, cy, cz) }
		chunk.cell.chunks[chunk] = true
		chunk.cell.dirty = true
		M.chunks[key] = chunk
	end
	return chunk
end

local function ChunkFor(e)
	return ChunkAt((e.a.pos + e.b.pos) * 0.5, (e.a.felt or e.b.felt) and SETTLED_CHUNK or CHUNK)
end

function M.Stale(chunk, delay)
	if chunk.settled then delay = math.max(delay, SETTLED_DELAY) end
	chunk.due = math.min(chunk.due or math.huge, RealTime() + delay)
	M.due[chunk] = true
end

-- A chunk with nothing left in it is forgotten, and its cell too once it's empty.
function M.DropChunk(chunk)
	M.chunks[chunk.key] = nil
	M.due[chunk] = nil
	if chunk.mesh then chunk.mesh:Destroy() end
	if chunk.lod1 then chunk.lod1:Destroy() end
	if chunk.denseMesh then chunk.denseMesh:Destroy() end
	if chunk.denseLod1 then chunk.denseLod1:Destroy() end
	if chunk.webMesh then chunk.webMesh:Destroy() end
	chunk.mesh, chunk.lod1, chunk.denseMesh, chunk.denseLod1, chunk.webMesh, chunk.webSheets = nil, nil, nil, nil, nil, nil
	local cell = chunk.cell
	cell.chunks[chunk] = nil
	cell.dirty, cell.farStale, cell.webStale = true, true, true
	if next(cell.chunks) == nil then
		if cell.far then cell.far:Destroy() end
		if cell.farDense then cell.farDense:Destroy() end
		if cell.farWeb then cell.farWeb:Destroy() end
		M.cells[cell.key] = nil
	end
end

local function Unlink(node, e)
	for i, oe in ipairs(node.edges) do
		if oe == e then
			table.remove(node.edges, i)
			return
		end
	end
end

local function RemoveEdge(e)
	M.edges[e.eid] = nil
	Unlink(e.a, e)
	Unlink(e.b, e)
	local chunk = e.chunk
	if chunk and chunk.edges[e] then
		chunk.edges[e] = nil
		chunk.count = chunk.count - 1
		M.Stale(chunk, GROWN)
	end
end

net.Receive("EvilFungusMat", function()
	for _ = 1, net.ReadUInt(8) do
		local nid = net.ReadUInt(24)
		local pos, normal, folded = net.ReadVector(), net.ReadNormal(), net.ReadUInt(6)
		local dense = net.ReadUInt(1) == 1
		local felt = folded > 0
		if not M.nodes[nid] then
			local node = { nid = nid, pos = pos, x = pos.x, y = pos.y, z = pos.z, normal = normal, edges = {}, target = 0, shown = 0, felt = felt or nil, folded = folded, dense = dense or nil }
			M.nodes[nid] = node
			M.count = M.count + 1
			if felt then
				local chunk = ChunkAt(pos, SETTLED_CHUNK)
				node.chunk = chunk
				chunk.patches[node] = true
				chunk.count = chunk.count + 1
				M.Stale(chunk, GROWN)
			end
		end
	end
	for _ = 1, net.ReadUInt(8) do
		local eid, an, bn, level = net.ReadUInt(24), net.ReadUInt(24), net.ReadUInt(24), net.ReadUInt(4)
		local a, b = M.nodes[an], M.nodes[bn]
		if a and b and not M.edges[eid] then
			local e = { eid = eid, a = a, b = b, level = level }
			M.edges[eid] = e
			a.edges[#a.edges + 1] = e
			b.edges[#b.edges + 1] = e
			local chunk = ChunkFor(e)
			e.chunk = chunk
			chunk.edges[e] = true
			chunk.count = chunk.count + 1
			M.Stale(chunk, GROWN)
		end
	end
end)

net.Receive("EvilFungusDrop", function()
	for _ = 1, net.ReadUInt(12) do
		local node = M.nodes[net.ReadUInt(24)]
		if node then
			for i = #node.edges, 1, -1 do RemoveEdge(node.edges[i]) end
			local chunk = node.chunk
			if chunk and chunk.patches[node] then
				chunk.patches[node] = nil
				chunk.count = chunk.count - 1
				M.Stale(chunk, GROWN)
			end
			M.nodes[node.nid] = nil
			M.count = M.count - 1
			M.body[node] = nil
		end
	end
end)

net.Receive("EvilFungusLevels", function()
	for _ = 1, net.ReadUInt(12) do
		local e, level = M.edges[net.ReadUInt(24)], net.ReadUInt(4)
		if e and e.level ~= level then
			e.level = level
			M.Stale(e.chunk, THICKENED)
		end
	end
end)

net.Receive("EvilFungusBody", function()
	local seen = {}
	for _ = 1, net.ReadUInt(12) do
		local node, m = M.nodes[net.ReadUInt(24)], net.ReadUInt(8) / 255 * BODY_MAX_MASS
		if node then
			node.target = m
			seen[node] = true
			M.body[node] = true
		end
	end
	for node in pairs(M.body) do
		if not seen[node] then node.target = 0 end
	end
end)

-- A strand torn out hardens its neighbours, so the server names whichever strands turned dense. Their
-- chunks are built again in the brown-red, and the body cells that hold them too.
net.Receive("EvilFungusDense", function()
	for _ = 1, net.ReadUInt(12) do
		local node = M.nodes[net.ReadUInt(24)]
		if node and not node.dense then
			node.dense = true
			for _, e in ipairs(node.edges) do
				if e.chunk then M.Stale(e.chunk, GROWN) end
				if e.bodyCell then e.bodyCell.bodyBuilt = nil end
			end
		end
	end
end)

local asked, short = false, nil

local function Ready()
	asked = true
	net.Start("EvilFungusReady")
	net.SendToServer()
end

if IsValid(LocalPlayer()) then
	Ready()
else
	hook.Add("InitPostEntity", "EvilFungusReady", Ready)
end

timer.Create("EvilFungusSync", CHECK, 0, function()
	if not IsValid(LocalPlayer()) then return end
	if not asked then
		Ready()
		return
	end
	if M.count >= GetGlobal2Int(EvilFungus.NODES_VAR, 0) * SHORT then
		short = nil
		return
	end
	local now = RealTime()
	short = short or now
	if now - short >= RESYNC then
		short = now
		Ready()
	end
end)
