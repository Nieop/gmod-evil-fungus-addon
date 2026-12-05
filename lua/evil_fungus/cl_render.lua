-- Lighting is baked into vertex colours; the cubemap on top, masked by the texture's alpha, is the grease.
local function Skin(name, texture, sheen)
	return CreateMaterial(name, "UnlitGeneric", {
		["$basetexture"] = texture,
		["$vertexcolor"] = 1,
		["$nocull"] = 1,
		["$envmap"] = "env_cubemap",
		["$basealphaenvmapmask"] = 1,
		["$envmaptint"] = sheen,
		["$envmapcontrast"] = 1,
		["$envmapsaturation"] = 0.4,
	})
end

local MAT = Skin("evil_fungus_fiber", "evil_fungus/fiber", "[.3 .28 .24]")
local FLESH = Skin("evil_fungus_flesh", "evil_fungus/flesh", "[.75 .7 .72]")
-- The hardened skin reuses HL2's cave rock wall instead of shipping a dense texture of its own.
local DENSE = Skin("evil_fungus_dense", "nature/rockwall_cave02a_dx8", "[.22 .19 .16]")
-- The rock wall is grey stone, so its vertex colours are pulled down into the mat's dark brown-red.
local DENSE_TINT = { 0.62, 0.34, 0.26 }

local LEVELS = 15
local SEGMENTS = 2
-- Plain mat strands are three-sided: a flat face down on the surface and a ridge along the top.
local ROOT_SIDES = 3
local R_THIN, R_THICK = 0.5, 3.2
local TAPER = 0.7
local LIFT = 0.45
local BEND = 0.35
local WIGGLE = 0.12
local MAX_RANGE = 16000
-- Cameras and mirrors can't be assumed to share the player's zoom, so they get this flat range and full detail.
local LEGACY_RANGE = 6000
-- Past the distance where strands under TIER_MIN are thinner than a pixel, a chunk draws only its thicker ones.
-- Past the same for FAR_LEVEL, a whole cell draws one merged mesh of just its veins.
local TIER_MIN = 4
local FAR_LEVEL = 9
local LOD_SLACK = 0.12
local LAZY_MS = 1
local BUILD_MS = 1.5
local MAX_CHUNK_EDGES = 1500
local MAX_CHUNK_QUADS = 8000
local SHAPES_PER_BUILD = 24
local BODY_MS = 1.5
local BODY_NODES = 500
local BODY_CELL = 48
local BODY_PICK = 0.1
local STRAIGHT = 0.3
-- A strand of body this many pixels wide or more gets the band's sides and bends, and is rebuilt that often to pulse.
local BODY_LOD = { { 7, 6, 2, 0.1 }, { 3, 4, 1, 0.25 }, { 0, 3, 1, 0.5 } }
-- A body strand's width when working out a cell's band, and how far its strands can reach from the cell's middle.
local BODY_NOM = 6
local BODY_CELL_R = 72
-- Seconds a cell that fell out of the nearest keeps its mesh, so cells on the edge aren't rebuilt every other pick.
local BODY_KEEP = 1
local BODY_R = 2.2
local BODY_SHOW = 6
local BODY_GONE = 0.01
local PULSE, PULSE_RATE, PULSE_SPREAD = 0.15, 2.5, 0.9
local SHADE_LOW = 0.55
local TEX_STRETCH = 1.4
local WEB_HALF = 40
local WEB_FULL = 10
local WEB_GRID = 2
local WEB_REACH = 16
local WEB_FACING = 0.5
local WEB_LIFT = 0.5
local WEB_VARIANTS = 4
local WEB_INSET = 0.004
-- A chunk stops drawing its own sheets, and the cell draws one merged mesh of them instead, once a sheet is
-- narrower on screen than this many pixels. Purely a draw-call saving: the merged mesh holds the same quads.
local WEB_MIN_PX = 12
local VEIN_SHOWN = 4
local VIEW_SLACK = 16
local STALE_FRAMES = 2

local WEB = CreateMaterial("evil_fungus_web", "UnlitGeneric", {
	["$basetexture"] = "evil_fungus/web",
	["$vertexcolor"] = 1,
	["$alphatest"] = 1,
	["$alphatestreference"] = 0.5,
	["$nocull"] = 1,
})

local COST_SMOOTH = 0.05
local cv_cost = CreateClientConVar("evil_fungus_cost", "0", false, false, "Show how many milliseconds a frame the fungus takes to draw")
local cv_pixels = CreateClientConVar("evil_fungus_min_pixels", "0.5", true, false, "Strands thinner than this many pixels on screen aren't drawn")
local cv_cull = CreateClientConVar("evil_fungus_cull", "1", false, false, "Debug: 0 draws everything in range, whatever the view or size, to see what culling saves")
local cv_check = CreateClientConVar("evil_fungus_view_check", "0", false, false, "Debug: shows where a test point should land on screen next to where it does, to check the zoom maths")

EvilFungus.Cost = EvilFungus.Cost or {}

-- Milliseconds this part took, smoothed over the last few dozen frames.
function EvilFungus.Measure(name, since)
	local t = SysTime()
	local cost = EvilFungus.Cost
	cost[name] = Lerp(COST_SMOOTH, cost[name] or 0, (t - since) * 1000)
	return t
end

local ROOT, VEIN, BODY_THIN, BODY_THICK = {}, {}, {}, {}
local PALETTE = {
	{ ROOT, 175, 165, 150 }, { VEIN, 200, 175, 140 }, { BODY_THIN, 200, 185, 180 }, { BODY_THICK, 140, 95, 105 },
}
local tinted

local function Tint()
	local r, g, b = EvilFungus.Settings:Color("color")
	local v = r * 65536 + g * 256 + b
	if v == tinted then return false end
	tinted = v
	for _, p in ipairs(PALETTE) do
		p[1][1], p[1][2], p[1][3] = p[2] * r / 255, p[3] * g / 255, p[4] * b / 255
	end
	return true
end
Tint()

timer.Create("EvilFungusTint", 1, 0, function()
	if not Tint() or not EvilFungus.Client then return end
	for _, node in pairs(EvilFungus.Client.nodes or {}) do node.sheet = nil end
	for _, chunk in pairs(EvilFungus.Client.chunks or {}) do EvilFungus.Client.Stale(chunk, 0) end
	for _, rag in ipairs(ents.FindByClass("prop_ragdoll*")) do
		if rag.EvilFungusMesh then
			rag.EvilFungusMesh:Destroy()
			rag.EvilFungusMesh = nil
		end
	end
end)

local function Hash(i)
	local x = math.sin(i * 12.9898) * 43758.5453
	return x - math.floor(x)
end

local function Light(node)
	local l = node.light
	if l then return l end
	local c = render.ComputeLighting(node.pos + node.normal * 3, node.normal)
	l = math.min(1.5, 0.1 + math.sqrt((c.x + c.y + c.z) / 3) * 1.25)
	node.light = l
	return l
end

-- Meshes built before a reload may be in another vertex format, so everything is rebuilt.
for _, chunk in pairs(EvilFungus.Client and EvilFungus.Client.chunks or {}) do
	if chunk.mesh then chunk.mesh:Destroy() end
	if chunk.lod1 then chunk.lod1:Destroy() end
	if chunk.denseMesh then chunk.denseMesh:Destroy() end
	if chunk.denseLod1 then chunk.denseLod1:Destroy() end
	if chunk.webMesh then chunk.webMesh:Destroy() end
	if chunk.bodyMesh then chunk.bodyMesh:Destroy() end
	if chunk.bodyDenseMesh then chunk.bodyDenseMesh:Destroy() end
	chunk.mesh, chunk.lod1, chunk.denseMesh, chunk.denseLod1, chunk.webMesh, chunk.webSheets, chunk.bodyMesh, chunk.bodyDenseMesh, chunk.bodyBuilt = nil, nil, nil, nil, nil, nil, nil, nil, nil
	EvilFungus.Client.Stale(chunk, 0)
end
for _, cell in pairs(EvilFungus.Client and EvilFungus.Client.cells or {}) do
	if cell.far then cell.far:Destroy() end
	if cell.farDense then cell.farDense:Destroy() end
	if cell.farWeb then cell.farWeb:Destroy() end
	cell.far, cell.farDense, cell.farWeb, cell.farStale, cell.webStale = nil, nil, nil, true, true
end
for _, cell in pairs(EvilFungus.Client and EvilFungus.Client.bodyCells or {}) do
	if cell.bodyMesh then cell.bodyMesh:Destroy() end
	if cell.bodyDenseMesh then cell.bodyDenseMesh:Destroy() end
	cell.bodyMesh, cell.bodyDenseMesh, cell.bodyBuilt = nil, nil, nil
end
for _, rag in ipairs(ents.FindByClass("prop_ragdoll*")) do
	if rag.EvilFungusMesh then
		rag.EvilFungusMesh:Destroy()
		rag.EvilFungusMesh = nil
	end
end

-- Corners round a strand, starting half a side round from straight up unless ridged, which puts a corner
-- straight up instead (and, for three sides, a flat face straight down).
local trig = {}
local function Trig(sides, ridged)
	local key = ridged and -sides or sides
	local t = trig[key]
	if not t then
		t = { c = {}, s = {} }
		local phase = ridged and 0 or 0.5
		for k = 0, sides - 1 do
			local a = (k + phase) / sides * math.pi * 2
			t.c[k], t.s[k] = math.cos(a), math.sin(a)
		end
		trig[key] = t
	end
	return t
end

-- Every ring vertex goes into two to four quads, so its position, normal and colour are worked out once, as the ring is laid.
local rp, rn, rr, rg, rb, rv = { {}, {} }, { {}, {} }, { {}, {} }, { {}, {} }, { {}, {} }, {}
local Position, Normal, TexCoord, Colour, Advance = mesh.Position, mesh.Normal, mesh.TexCoord, mesh.Color, mesh.AdvanceVertex

local function Vert(ring, k, u)
	Position(rp[ring][k])
	Normal(rn[ring][k])
	TexCoord(0, u, rv[ring])
	Colour(rr[ring][k], rg[ring][k], rb[ring][k], 255)
	Advance()
end

-- The texture wraps once around a strand and repeats along it once per circumference, so wrinkles keep their shape on thick and thin.
local function Quads(prev, ring, sides)
	for k = 0, sides - 1 do
		local u, u2 = k / sides, (k + 1) / sides
		local k2 = (k + 1) % sides
		Vert(prev, k, u)
		Vert(prev, k2, u2)
		Vert(ring, k2, u2)
		Vert(ring, k, u)
	end
end

local function Ring(ring, px, py, pz, vx, vy, vz, wx, wy, wz, r, light, tr, sides, cr, cg, cb)
	local P, N, R, G, B = rp[ring], rn[ring], rr[ring], rg[ring], rb[ring]
	for k = 0, sides - 1 do
		local c, s = tr.c[k], tr.s[k]
		local ox, oy, oz = vx * c + wx * s, vy * c + wy * s, vz * c + wz * s
		local p = P[k]
		if not p then
			p = Vector()
			P[k], N[k] = p, Vector()
		end
		p:SetUnpacked(px + ox * r, py + oy * r, pz + oz * r)
		N[k]:SetUnpacked(ox, oy, oz)
		local shade = light * (SHADE_LOW + (1 - SHADE_LOW) * math.max(0, c))
		R[k], G[k], B[k] = math.min(255, cr * shade), math.min(255, cg * shade), math.min(255, cb * shade)
	end
end

-- One strand as a short tube bowed around corners and wavering a little, radius ra at its old end and rb at its new one.
local function Tube(e, ra, rb, sides, cr, cg, cb, segments, ridged)
	segments = segments or SEGMENTS
	local a, b = e.a, e.b
	local na, nb = a.normal, b.normal
	local la, lb = Light(a), Light(b)
	local ax, ay, az = a.pos.x + na.x * ra * LIFT, a.pos.y + na.y * ra * LIFT, a.pos.z + na.z * ra * LIFT
	local bx, by, bz = b.pos.x + nb.x * rb * LIFT, b.pos.y + nb.y * rb * LIFT, b.pos.z + nb.z * rb * LIFT

	local ux, uy, uz = na.x + nb.x, na.y + nb.y, na.z + nb.z
	local ul = math.sqrt(ux * ux + uy * uy + uz * uz)
	if ul < 1e-3 then ux, uy, uz, ul = na.x, na.y, na.z, 1 end
	ux, uy, uz = ux / ul, uy / ul, uz / ul

	local dx, dy, dz = bx - ax, by - ay, bz - az
	local len = math.sqrt(dx * dx + dy * dy + dz * dz)
	local sx, sy, sz = dy * uz - dz * uy, dz * ux - dx * uz, dx * uy - dy * ux
	local sl = math.sqrt(sx * sx + sy * sy + sz * sz)
	if sl > 1e-6 then sx, sy, sz = sx / sl, sy / sl, sz / sl end

	local bend = (1 - na:Dot(nb)) * len * BEND
	local wig = (Hash(e.eid) - 0.5) * 2 * WIGGLE * len
	local cx = (ax + bx) * 0.5 + ux * bend + sx * wig
	local cy = (ay + by) * 0.5 + uy * bend + sy * wig
	local cz = (az + bz) * 0.5 + uz * bend + sz * wig

	local tr = Trig(sides, ridged)
	local vScale = 1 / (math.pi * (ra + rb) * TEX_STRETCH)
	local v, lx, ly, lz = Hash(e.eid + 3), ax, ay, az
	for seg = 0, segments do
		local t = seg / segments
		local o = 1 - t
		local px = ax * o * o + cx * 2 * t * o + bx * t * t
		local py = ay * o * o + cy * 2 * t * o + by * t * t
		local pz = az * o * o + cz * 2 * t * o + bz * t * t
		local tx = (cx - ax) * 2 * o + (bx - cx) * 2 * t
		local ty = (cy - ay) * 2 * o + (by - cy) * 2 * t
		local tz = (cz - az) * 2 * o + (bz - cz) * 2 * t
		local tl = math.sqrt(tx * tx + ty * ty + tz * tz)
		if tl < 1e-6 then tx, ty, tz, tl = 1, 0, 0, 1 end
		tx, ty, tz = tx / tl, ty / tl, tz / tl

		local vx, vy, vz = na.x * o + nb.x * t, na.y * o + nb.y * t, na.z * o + nb.z * t
		local d = vx * tx + vy * ty + vz * tz
		vx, vy, vz = vx - tx * d, vy - ty * d, vz - tz * d
		local vl = math.sqrt(vx * vx + vy * vy + vz * vz)
		if vl < 1e-6 then
			if math.abs(tz) < 0.9 then vx, vy, vz = 0, 0, 1 else vx, vy, vz = 1, 0, 0 end
			d = vx * tx + vy * ty + vz * tz
			vx, vy, vz = vx - tx * d, vy - ty * d, vz - tz * d
			vl = math.sqrt(vx * vx + vy * vy + vz * vz)
		end
		vx, vy, vz = vx / vl, vy / vl, vz / vl
		local wx, wy, wz = ty * vz - tz * vy, tz * vx - tx * vz, tx * vy - ty * vx

		local ring = seg % 2 + 1
		v = v + math.sqrt((px - lx) ^ 2 + (py - ly) ^ 2 + (pz - lz) ^ 2) * vScale
		lx, ly, lz = px, py, pz
		rv[ring] = v
		Ring(ring, px, py, pz, vx, vy, vz, wx, wy, wz, ra * o + rb * t, la * o + lb * t, tr, sides, cr, cg, cb)
		if seg > 0 then Quads(3 - ring, ring, sides) end
	end
end

-- A tube through any list of points, for shapes that aren't mat strands.
local function Polyline(pts, radii, up, sides, cr, cg, cb, light)
	local tr = Trig(sides)
	local n = #pts
	local rsum = 0
	for i = 1, n do rsum = rsum + radii[i] end
	local vScale = 1 / (2 * math.pi * math.max(0.25, rsum / n) * TEX_STRETCH)
	local v = 0
	for i = 1, n do
		local p, q = pts[math.max(1, i - 1)], pts[math.min(n, i + 1)]
		local tx, ty, tz = q.x - p.x, q.y - p.y, q.z - p.z
		local tl = math.sqrt(tx * tx + ty * ty + tz * tz)
		if tl < 1e-6 then tx, ty, tz, tl = 1, 0, 0, 1 end
		tx, ty, tz = tx / tl, ty / tl, tz / tl

		local vx, vy, vz = up.x, up.y, up.z
		local d = vx * tx + vy * ty + vz * tz
		vx, vy, vz = vx - tx * d, vy - ty * d, vz - tz * d
		local vl = math.sqrt(vx * vx + vy * vy + vz * vz)
		if vl < 1e-6 then
			if math.abs(tz) < 0.9 then vx, vy, vz = 0, 0, 1 else vx, vy, vz = 1, 0, 0 end
			d = vx * tx + vy * ty + vz * tz
			vx, vy, vz = vx - tx * d, vy - ty * d, vz - tz * d
			vl = math.sqrt(vx * vx + vy * vy + vz * vz)
		end
		vx, vy, vz = vx / vl, vy / vl, vz / vl
		local wx, wy, wz = ty * vz - tz * vy, tz * vx - tx * vz, tx * vy - ty * vx

		local pt = pts[i]
		local ring = i % 2 + 1
		if i > 1 then v = v + pt:Distance(pts[i - 1]) * vScale end
		rv[ring] = v
		Ring(ring, pt.x, pt.y, pt.z, vx, vy, vz, wx, wy, wz, radii[i], light, tr, sides, cr, cg, cb)
		if i > 1 then Quads(3 - ring, ring, sides) end
	end
end

EvilFungus.Strands = {
	Polyline = Polyline, Light = Light, MAT = MAT, FLESH = FLESH, DENSE = DENSE,
	ROOT = ROOT, VEIN = VEIN, BODY_THIN = BODY_THIN, BODY_THICK = BODY_THICK,
	DENSE_TINT = DENSE_TINT,
}

local function LevelRadius(level)
	return Lerp(level / LEVELS, R_THIN, R_THICK)
end

local function Radius(e)
	return LevelRadius(e.level)
end

-- A strand as a thin tube, tinted for the stone skin when it wears one. segments is for the flat LOD tubes.
local function Veiny(e, tint, segments)
	local k = e.level / LEVELS
	local jitter = 0.9 + 0.2 * Hash(e.eid + 7)
	local r = Radius(e)
	local tr, tg, tb = 1, 1, 1
	if tint then tr, tg, tb = tint[1], tint[2], tint[3] end
	Tube(e, r, r * TAPER, ROOT_SIDES,
		Lerp(k, ROOT[1], VEIN[1]) * jitter * tr,
		Lerp(k, ROOT[2], VEIN[2]) * jitter * tg,
		Lerp(k, ROOT[3], VEIN[3]) * jitter * tb, segments, true)
end

-- What the camera sees, kept as plain numbers. Vector calls per chunk per frame add up, and a loop of nothing
-- but arithmetic stays fast.
-- Everything is judged in pixels, not units, so zooming in just stretches every limit out with it.
local Cam = {}
local ex, ey, ez = 0, 0, 0
local fx, fy, fz, rx, ry, rz, ux, uy, uz = 1, 0, 0, 0, 1, 0, 0, 0, 1
local tanH, tanV, secH, secV = 1, 0.75, 1.414, 1.25
-- pxPerUnit is how many pixels a unit is across at a depth of one unit. kpx is how deep a unit of width goes before it's thinner than the pixel limit.
local pxPerUnit, kpx = 720, 1440
-- False for views that aren't the player's own, which get a flat range and no culling.
local framed = false
-- The depth past which a strand of each level is thinner than the pixel limit.
local zVis = {}

-- The engine's fov is across a 4:3 screen, so the vertical half-angle comes from that and the real aspect widens it.
local function Aim(ox, oy, oz, ang, fov)
	local c = Cam
	c.ex, c.ey, c.ez = ox, oy, oz
	c.fx, c.fy, c.fz = ang:Forward():Unpack()
	c.rx, c.ry, c.rz = ang:Right():Unpack()
	c.ux, c.uy, c.uz = ang:Up():Unpack()
	local tv = math.tan(math.rad(fov) * 0.5) * 0.75
	c.tanV, c.tanH = tv, tv * ScrW() / ScrH()
	c.secV, c.secH = math.sqrt(1 + tv * tv), math.sqrt(1 + c.tanH * c.tanH)
	c.pxPerUnit = ScrH() * 0.5 / tv
	c.ok = true
end

local function Use()
	local c = Cam
	if not c.ok then
		ex, ey, ez = EyePos():Unpack()
		framed = false
		return
	end
	ex, ey, ez = c.ex, c.ey, c.ez
	fx, fy, fz, rx, ry, rz, ux, uy, uz = c.fx, c.fy, c.fz, c.rx, c.ry, c.rz, c.ux, c.uy, c.uz
	tanH, tanV, secH, secV, pxPerUnit = c.tanH, c.tanV, c.secH, c.secV, c.pxPerUnit
	kpx = pxPerUnit / math.max(0.05, cv_pixels:GetFloat())
	for level = 0, LEVELS do zVis[level] = math.min(MAX_RANGE, 2 * LevelRadius(level) * kpx) end
	framed = cv_cull:GetBool()
end

local function Legacy()
	ex, ey, ez = EyePos():Unpack()
	framed = false
end

-- How deep a sphere is along the view if any of it is on screen, nil if none is.
-- Without a known view it's 0 for anything inside the flat range.
local function Depth(cx, cy, cz, radius)
	local dx, dy, dz = cx - ex, cy - ey, cz - ez
	if not framed then
		local reach = LEGACY_RANGE + radius
		if dx * dx + dy * dy + dz * dz < reach * reach then return 0 end
		return nil
	end
	local z = fx * dx + fy * dy + fz * dz
	if z < -radius then return nil end
	local x = rx * dx + ry * dy + rz * dz
	if math.abs(x) - z * tanH > radius * secH then return nil end
	local y = ux * dx + uy * dy + uz * dz
	if math.abs(y) - z * tanV > radius * secV then return nil end
	return z
end

-- Strands too thin to see from here wait to be rebuilt until you're closer or zoomed in. Settled mat has webs, which show from much further.
local function Worth(chunk)
	if not framed or chunk.count <= 0 then return true end
	local dx, dy, dz = chunk.cx - ex, chunk.cy - ey, chunk.cz - ez
	local reach = next(chunk.patches) and MAX_RANGE or (chunk.dia or 2 * R_THICK) * kpx
	return math.sqrt(dx * dx + dy * dy + dz * dz) - chunk.R <= reach
end

local function Web(node)
	local web = node.sheet
	if web then return web end
	local n = node.normal
	local ang = n:Angle()
	local spin = Hash(node.nid * 7) * math.pi * 2
	local c, s = math.cos(spin), math.sin(spin)
	local r0, u0 = ang:Right(), ang:Up()
	local right, up = r0 * c + u0 * s, u0 * c - r0 * s
	local half = Lerp(math.min(1, (node.folded or WEB_FULL) / WEB_FULL), WEB_HALF * 0.5, WEB_HALF)
	local variant = node.nid % WEB_VARIANTS
	local ou, ov = (variant % 2) * 0.5, math.floor(variant / 2) * 0.5
	local pts, quads = {}, 0
	for i = 0, WEB_GRID do
		pts[i] = {}
		for j = 0, WEB_GRID do
			local su, sv = i / WEB_GRID, j / WEB_GRID
			local start = node.pos + n * WEB_REACH + (right * (su * 2 - 1) + up * (sv * 2 - 1)) * half
			local tr = util.TraceLine({ start = start, endpos = start - n * WEB_REACH * 2.5, mask = MASK_SOLID_BRUSHONLY })
			if tr.Hit and not tr.StartSolid and not tr.HitSky and tr.HitNormal:Dot(n) > WEB_FACING then
				local lit = render.ComputeLighting(tr.HitPos + tr.HitNormal * 3, tr.HitNormal)
				local l = math.min(1.5, 0.1 + math.sqrt((lit.x + lit.y + lit.z) / 3) * 1.25)
				pts[i][j] = {
					pos = tr.HitPos + tr.HitNormal * WEB_LIFT, normal = tr.HitNormal,
					u = ou + WEB_INSET + su * (0.5 - WEB_INSET * 2), v = ov + WEB_INSET + sv * (0.5 - WEB_INSET * 2),
					r = math.min(255, ROOT[1] * l), g = math.min(255, ROOT[2] * l), b = math.min(255, ROOT[3] * l),
				}
			end
		end
	end
	for i = 0, WEB_GRID - 1 do
		for j = 0, WEB_GRID - 1 do
			if pts[i][j] and pts[i + 1][j] and pts[i + 1][j + 1] and pts[i][j + 1] then quads = quads + 1 end
		end
	end
	web = { pts = pts, quads = quads }
	node.sheet = web
	return web
end

local function WebVert(p)
	Position(p.pos)
	Normal(p.normal)
	TexCoord(0, p.u, p.v)
	Colour(p.r, p.g, p.b, 255)
	Advance()
end

local function Lay(web)
	local pts = web.pts
	for i = 0, WEB_GRID - 1 do
		for j = 0, WEB_GRID - 1 do
			local a, b, c, d = pts[i][j], pts[i + 1][j], pts[i + 1][j + 1], pts[i][j + 1]
			if a and b and c and d then
				WebVert(a)
				WebVert(b)
				WebVert(c)
				WebVert(d)
			end
		end
	end
end

-- One mesh for one skin: the strands are split by which skin they wear and each list is built the same
-- way. A draw call that fails partway still leaves the mesh, so the rest of the chunk keeps showing.
local function BuildMesh(quads, material, label, build)
	if quads <= 0 then return nil end
	local im = Mesh(material)
	mesh.Begin(im, MATERIAL_QUADS, quads)
	local ok, err = pcall(build)
	mesh.End()
	if not ok then ErrorNoHalt("Evil Fungus couldn't build " .. label .. ": ", err, "\n") end
	return im
end

-- The strands to draw from a thickness up. The thin ones inside settled mat stay hidden.
-- dense picks only the strands wearing the stone skin, or only the ones that aren't when false.
local function Collect(edges, minLevel, perEdge, list, quads, dense)
	for e in pairs(edges) do
		if #list >= MAX_CHUNK_EDGES or quads + perEdge > MAX_CHUNK_QUADS then break end
		local isDense = (e.a.dense or e.b.dense) and true or false
		if (dense == nil or isDense == dense)
			and e.level >= minLevel and (not (e.a.felt or e.b.felt) or e.level >= VEIN_SHOWN) then
			list[#list + 1] = e
			quads = quads + perEdge
		end
	end
	return quads
end

local function Build(chunk)
	if chunk.mesh then
		chunk.mesh:Destroy()
		chunk.mesh = nil
	end
	if chunk.lod1 then
		chunk.lod1:Destroy()
		chunk.lod1 = nil
	end
	if chunk.denseMesh then
		chunk.denseMesh:Destroy()
		chunk.denseMesh = nil
	end
	if chunk.denseLod1 then
		chunk.denseLod1:Destroy()
		chunk.denseLod1 = nil
	end
	if chunk.webMesh then
		chunk.webMesh:Destroy()
		chunk.webMesh = nil
	end
	if chunk.count <= 0 then
		EvilFungus.Client.DropChunk(chunk)
		return
	end

	local webs, flat, shaped = {}, 0, 0
	for node in pairs(chunk.patches) do
		local web = node.sheet
		if not web and shaped < SHAPES_PER_BUILD then
			shaped = shaped + 1
			web = Web(node)
		elseif not web then
			chunk.due = RealTime()
		end
		if web and web.quads > 0 and flat + web.quads <= MAX_CHUNK_QUADS then
			webs[#webs + 1] = web
			flat = flat + web.quads
		end
	end
	chunk.webMesh = BuildMesh(flat, WEB, "a settled chunk", function()
		for _, web in ipairs(webs) do Lay(web) end
	end)
	-- The sheets the mesh was built from, so a cell can merge them into its own without re-tracing any of them.
	chunk.webSheets = webs

	local cell = chunk.cell
	if cell then
		cell.dirty, cell.farStale, cell.webStale = true, true, true
	end
	chunk.lodStale = true

	local list, dense, quads, denseQuads, tube = {}, {}, 0, 0, SEGMENTS * ROOT_SIDES
	for e in pairs(chunk.edges) do
		if #list + #dense >= MAX_CHUNK_EDGES or quads + denseQuads + tube > MAX_CHUNK_QUADS then break end
		if not (e.a.felt or e.b.felt) or e.level >= VEIN_SHOWN then
			if e.a.dense or e.b.dense then
				dense[#dense + 1] = e
				denseQuads = denseQuads + tube
			else
				list[#list + 1] = e
				quads = quads + tube
			end
		end
	end

	local dia = 0
	for _, e in ipairs(list) do dia = math.max(dia, 2 * Radius(e)) end
	for _, e in ipairs(dense) do dia = math.max(dia, 2 * Radius(e)) end
	chunk.dia = dia

	chunk.mesh = BuildMesh(quads, MAT, "a mat chunk", function()
		for _, e in ipairs(list) do Veiny(e) end
	end)

	chunk.denseMesh = BuildMesh(denseQuads, DENSE, "a dense chunk", function()
		for _, e in ipairs(dense) do Veiny(e, DENSE_TINT) end
	end)
end

-- A chunk's thinner strands are only dropped from its far mesh, and a cell's far mesh is only made, once something
-- wants to draw them, and only so long a frame. Until then, whatever's already built is drawn.
local lazyStop = 0

local function LazyTier(chunk)
	if SysTime() >= lazyStop then return end
	local list, dense = {}, {}
	local quads = Collect(chunk.edges, TIER_MIN, ROOT_SIDES, list, 0, false)
	local denseQuads = Collect(chunk.edges, TIER_MIN, ROOT_SIDES, dense, 0, true)
	if chunk.lod1 then chunk.lod1:Destroy() end
	if chunk.denseLod1 then chunk.denseLod1:Destroy() end
	chunk.lod1 = BuildMesh(quads, MAT, "a thin mat chunk", function()
		for _, e in ipairs(list) do Veiny(e, nil, 1) end
	end) or false
	chunk.denseLod1 = BuildMesh(denseQuads, DENSE, "a thin dense chunk", function()
		for _, e in ipairs(dense) do Veiny(e, DENSE_TINT, 1) end
	end) or false
	chunk.lodStale = false
end

local function CellList(cell)
	if cell.dirty then
		local list, webs = {}, {}
		for chunk in pairs(cell.chunks) do
			list[#list + 1] = chunk
			if chunk.webMesh then webs[#webs + 1] = chunk end
		end
		cell.list, cell.webs, cell.dirty = list, webs, false
	end
	return cell.list
end

local function LazyFar(cell)
	if SysTime() >= lazyStop then return end
	local list, dense = {}, {}
	local quads, denseQuads = 0, 0
	for _, chunk in ipairs(CellList(cell)) do
		quads = Collect(chunk.edges, FAR_LEVEL, ROOT_SIDES, list, quads, false)
		denseQuads = Collect(chunk.edges, FAR_LEVEL, ROOT_SIDES, dense, denseQuads, true)
	end
	if cell.far then cell.far:Destroy() end
	if cell.farDense then cell.farDense:Destroy() end
	cell.far = BuildMesh(quads, MAT, "a far mat cell", function()
		for _, e in ipairs(list) do Veiny(e, nil, 1) end
	end) or false
	cell.farDense = BuildMesh(denseQuads, DENSE, "a far dense cell", function()
		for _, e in ipairs(dense) do Veiny(e, DENSE_TINT, 1) end
	end) or false
	cell.farStale = false
end

-- One merged mesh of every web sheet in a cell, drawn instead of a mesh per settled chunk once the sheets are
-- too small on screen to tell apart. Same quads as the chunk meshes, so nothing looks different.
local function LazyWeb(cell)
	if SysTime() >= lazyStop then return end
	local list, quads = {}, 0
	for _, chunk in ipairs(CellList(cell)) do
		local sheets = chunk.webSheets
		if sheets then
			for _, web in ipairs(sheets) do
				if quads + web.quads > MAX_CHUNK_QUADS then break end
				list[#list + 1] = web
				quads = quads + web.quads
			end
		end
	end
	if cell.farWeb then cell.farWeb:Destroy() end
	cell.farWeb = BuildMesh(quads, WEB, "a far settled cell", function()
		for _, web in ipairs(list) do Lay(web) end
	end) or false
	cell.webStale = false
end

-- Only so long a frame goes on rebuilding the mat. Whatever's left waits for the next one.
local function Rebuild()
	local M = EvilFungus.Client
	local now, stop = RealTime(), SysTime() + BUILD_MS / 1000
	for chunk in pairs(M.due) do
		if not chunk.due then
			M.due[chunk] = nil
		elseif now >= chunk.due and Worth(chunk) then
			chunk.due = nil
			Build(chunk)
			if not chunk.due then M.due[chunk] = nil end
			if SysTime() >= stop then return end
		end
	end
end

local pass = {}
local candidates = {}
local cells, cellCount = {}, 0

local function BodyEdge(e, ra, rb, sides, segments, tint)
	local k = math.Clamp((e.a.shown + e.b.shown) / 8, 0, 1)
	local tr, tg, tb = 1, 1, 1
	if tint then tr, tg, tb = tint[1], tint[2], tint[3] end
	Tube(e, ra, rb, sides,
		Lerp(k, BODY_THIN[1], BODY_THICK[1]) * tr, Lerp(k, BODY_THIN[2], BODY_THICK[2]) * tg,
		Lerp(k, BODY_THIN[3], BODY_THICK[3]) * tb, segments)
end

-- How far a strand bows away from straight at its middle.
local function Bow(e)
	local bow = e.bow
	if bow then return bow end
	local a, b = e.a, e.b
	local len = a.pos:Distance(b.pos)
	bow = 0.5 * ((1 - a.normal:Dot(b.normal)) * len * BEND + math.abs(Hash(e.eid) - 0.5) * 2 * WIGGLE * len)
	e.bow = bow
	return bow
end

local function Pick(node, M)
	local b1, b2, b3, s1, s2, s3 = nil, nil, nil, -1, -1, -1
	for _, e in ipairs(node.edges) do
		local other = e.a == node and e.b or e.a
		local score = (M.body[other] and other.shown or 0) + e.level * 0.05
		if score > s1 then
			b3, s3, b2, s2, b1, s1 = b2, s2, b1, s1, e, score
		elseif score > s2 then
			b3, s3, b2, s2 = b2, s2, e, score
		elseif score > s3 then
			b3, s3 = e, score
		end
	end
	return b1, b2, b3
end

-- The body's strands are kept in small cells of their own, so no one rebuild is ever very big.
local function CellFor(e, M)
	local cell = e.bodyCell
	if cell then return cell end
	local a, b = e.a.pos, e.b.pos
	local ix = math.floor((a.x + b.x) * 0.5 / BODY_CELL)
	local iy = math.floor((a.y + b.y) * 0.5 / BODY_CELL)
	local iz = math.floor((a.z + b.z) * 0.5 / BODY_CELL)
	local key = (ix + 512) * 1048576 + (iy + 512) * 1024 + (iz + 512)
	cell = M.bodyCells[key]
	if not cell then
		cell = { list = {}, n = 0, cx = (ix + 0.5) * BODY_CELL, cy = (iy + 0.5) * BODY_CELL, cz = (iz + 0.5) * BODY_CELL }
		M.bodyCells[key] = cell
	end
	e.bodyCell = cell
	return cell
end

local function Queue(e, M)
	if not e or e.pass == pass then return 0 end
	e.pass = pass
	local cell = CellFor(e, M)
	if cell.pass ~= pass then
		cell.pass = pass
		cell.n = 0
	end
	cell.n = cell.n + 1
	cell.list[cell.n] = e
	return 1
end

local function Lod(dist)
	for _, band in ipairs(BODY_LOD) do
		if band[1] <= 0 or dist < 2 * BODY_NOM * pxPerUnit / band[1] then return band end
	end
	return BODY_LOD[#BODY_LOD]
end

local function ForgetBody(cell)
	if cell.bodyMesh then
		cell.bodyMesh:Destroy()
		cell.bodyMesh = nil
	end
	if cell.bodyDenseMesh then
		cell.bodyDenseMesh:Destroy()
		cell.bodyDenseMesh = nil
	end
	cell.bodyBuilt = nil
end

local bodyRa, bodyRb, bodySegments = {}, {}, {}

local function BakeBody(cell)
	ForgetBody(cell)
	cell.bodyBuilt = RealTime()
	local list, n = cell.list, cell.n
	for i = #list, n + 1, -1 do list[i] = nil end
	if n == 0 then return end

	-- A strand whose bow would be lost inside its own thickness is drawn straight.
	local sides, most = cell.lod[2], cell.lod[3]
	local t = RealTime() * PULSE_RATE * EvilFungus.Setting("pulse_speed")
	local quads, denseQuads = 0, 0
	for i = 1, n do
		local e = list[i]
		local a, b = e.a, e.b
		local base = Radius(e)
		local ra = base + BODY_R * math.sqrt(a.shown) * (1 + PULSE * math.sin(t + a.nid * PULSE_SPREAD))
		local rb = base + BODY_R * math.sqrt(b.shown) * (1 + PULSE * math.sin(t + b.nid * PULSE_SPREAD))
		local segments = most > 1 and Bow(e) < STRAIGHT * math.min(ra, rb) and 1 or most
		bodyRa[i], bodyRb[i], bodySegments[i] = ra, rb, segments
		if a.dense or b.dense then
			denseQuads = denseQuads + sides * segments
		else
			quads = quads + sides * segments
		end
	end

	cell.bodyMesh = BuildMesh(quads, FLESH, "its body", function()
		for i = 1, n do
			local e = list[i]
			if not (e.a.dense or e.b.dense) then BodyEdge(e, bodyRa[i], bodyRb[i], sides, bodySegments[i]) end
		end
	end)

	cell.bodyDenseMesh = BuildMesh(denseQuads, DENSE, "its dense body", function()
		for i = 1, n do
			local e = list[i]
			if e.a.dense or e.b.dense then
				BodyEdge(e, bodyRa[i], bodyRb[i], sides, bodySegments[i], DENSE_TINT)
			end
		end
	end)
end

-- Which strands are body worth drawing, and where. What the server says about the body only changes a few times a second.
-- This doesn't look at where the camera is facing, so a quick turn finds the body already waiting.
local function Select(M)
	local range = framed and math.min(MAX_RANGE, 2 * BODY_NOM * kpx) or LEGACY_RANGE
	local r2, n = range * range, 0
	for node in pairs(M.body) do
		if node.shown > BODY_GONE then
			local dx, dy, dz = node.x - ex, node.y - ey, node.z - ez
			local d2 = dx * dx + dy * dy + dz * dz
			if d2 < r2 then
				n = n + 1
				candidates[n] = node
				node.d2 = d2
			end
		end
	end
	for i = #candidates, n + 1, -1 do candidates[i] = nil end
	if n > BODY_NODES then
		table.sort(candidates, function(a, b) return a.d2 < b.d2 end)
		for i = n, BODY_NODES + 1, -1 do candidates[i] = nil end
		n = BODY_NODES
	end

	pass = {}
	local queued = 0
	for i = 1, n do
		local e1, e2, e3 = Pick(candidates[i], M)
		queued = queued + Queue(e1, M) + Queue(e2, M) + Queue(e3, M)
	end
	M.bodyDrawn = queued

	local now, count = RealTime(), 0
	for _, cell in pairs(M.bodyCells) do
		if cell.pass == pass then
			count = count + 1
			cells[count] = cell
			cell.seen = now
			local dx, dy, dz = cell.cx - ex, cell.cy - ey, cell.cz - ez
			cell.lod = Lod(math.sqrt(dx * dx + dy * dy + dz * dz))
		elseif cell.bodyMesh and now - (cell.seen or 0) > BODY_KEEP then
			ForgetBody(cell)
		end
	end
	for i = cellCount, count + 1, -1 do cells[i] = nil end
	cellCount = count
	table.sort(cells, function(a, b) return (a.bodyBuilt or -1) < (b.bodyBuilt or -1) end)
end

local tally = { frame = -1, lod0 = 0, lod1 = 0, far = 0, webs = 0, webFar = 0, body = 0, cells = 0, dense = 0, lodDense = 0, farDense = 0, bodyDense = 0 }

-- Draws one mesh if there is one, and counts it under key for the cost readout.
local function Blit(im, key)
	if not im then return end
	tally[key] = tally[key] + 1
	im:Draw()
end

local nextPick, baked = 0, -1

-- The body is the only part that moves. Each cell is rebuilt to pulse every so often, nearer ones more often,
-- stalest first and only for so long a frame.
local function DrawBody(main)
	local M = EvilFungus.Client
	local frame = FrameNumber()
	if main and baked ~= frame then
		baked = frame
		local now = RealTime()
		if now >= nextPick then
			nextPick = now + BODY_PICK
			Select(M)
		end

		local stop = SysTime() + BODY_MS / 1000
		for i = 1, cellCount do
			local cell = cells[i]
			if now - (cell.bodyBuilt or -math.huge) >= cell.lod[4] then
				BakeBody(cell)
				if SysTime() >= stop then break end
			end
		end
	end

	render.SetMaterial(FLESH)
	for i = 1, cellCount do
		local cell = cells[i]
		if Depth(cell.cx, cell.cy, cell.cz, BODY_CELL_R) then Blit(cell.bodyMesh, "body") end
	end
	render.SetMaterial(DENSE)
	for i = 1, cellCount do
		local cell = cells[i]
		if Depth(cell.cx, cell.cy, cell.cz, BODY_CELL_R) then Blit(cell.bodyDenseMesh, "bodyDense") end
	end
end

-- Which of a chunk's two meshes to draw. It has to go a little past the line to switch, so a slow zoom doesn't flicker.
local function Tier(chunk, z, line)
	local want = z > line and 1 or 0
	local was = chunk.tier or 0
	if want ~= was then
		local past = want > was and z / (1 + LOD_SLACK) or z * (1 + LOD_SLACK)
		if (past > line) ~= (want == 1) then want = was end
	end
	chunk.tier = want
	return want
end

local function DrawCell(cell, z, dense)
	local list = CellList(cell)
	if not framed then
		for i = 1, #list do
			local chunk = list[i]
			local im
			if dense then im = chunk.denseMesh else im = chunk.mesh end
			if Depth(chunk.cx, chunk.cy, chunk.cz, chunk.R) then
				if dense then Blit(im, "dense") else Blit(im, "lod0") end
			end
		end
		return
	end

	local near = z - cell.R
	if near > zVis[LEVELS] then return end
	if near > zVis[FAR_LEVEL - 1] then
		-- BuildMesh returns false for an empty cell, so this is nil, not falsy, or the call repeats every frame.
		if cell.farStale or cell.far == nil or cell.farDense == nil then LazyFar(cell) end
		local far
		if dense then far = cell.farDense else far = cell.far end
		if dense then Blit(far, "farDense") else Blit(far, "far") end
		return
	end

	local line = zVis[TIER_MIN - 1]
	for i = 1, #list do
		local chunk = list[i]
		local full, thin
		if dense then full, thin = chunk.denseMesh, chunk.denseLod1 else full, thin = chunk.mesh, chunk.lod1 end
		if full or thin then
			local cz = Depth(chunk.cx, chunk.cy, chunk.cz, chunk.R)
			if cz and cz - chunk.R <= chunk.dia * kpx then
				if Tier(chunk, cz, line) == 1 then
					if chunk.lod1 == nil or chunk.denseLod1 == nil or chunk.lodStale then LazyTier(chunk) end
					if dense then Blit(chunk.denseLod1, "lodDense") else Blit(chunk.lod1, "lod1") end
				else
					if dense then Blit(chunk.denseMesh, "dense") else Blit(chunk.mesh, "lod0") end
				end
			end
		end
	end
end

local shownAt = -1

local function Show()
	local frame = FrameNumber()
	if shownAt == frame then return end
	shownAt = frame
	local M = EvilFungus.Client
	local k = math.min(1, FrameTime() * BODY_SHOW)
	for node in pairs(M.body) do
		node.shown = node.shown + (node.target - node.shown) * k
		if node.target <= 0 and node.shown < BODY_GONE then
			node.shown = 0
			M.body[node] = nil
		end
	end
end

hook.Add("Think", "EvilFungusRender", Show)

local view = EvilFungus.View or { frame = -1 }
EvilFungus.View = view

hook.Add("RenderScene", "EvilFungusView", function(origin, angles, fov)
	view.origin, view.angles, view.fov, view.frame = origin, angles, fov, FrameNumber()
end)

function EvilFungus.MainView(depth, _, sky3d)
	if depth or sky3d then return false end
	if view.frame ~= FrameNumber() or not view.origin then return true end
	return not render.GetRenderTarget() or EyePos():DistToSqr(view.origin) < VIEW_SLACK * VIEW_SLACK
end

local IDENTITY = Matrix()

local function Clean()
	render.SetStencilEnable(false)
	render.SetScissorRect(0, 0, 0, 0, false)
	render.OverrideDepthEnable(false, false)
	render.OverrideColorWriteEnable(false, false)
	render.OverrideAlphaWriteEnable(false, false)
	render.OverrideBlend(false)
	render.MaterialOverride()
	render.CullMode(MATERIAL_CULLMODE_CCW)
	render.DepthRange(0, 1)
	render.SetBlend(1)
	render.SetColorModulation(1, 1, 1)
end

function EvilFungus.DrawPass(name, draw)
	local drawn
	local function Run(depth, sky, sky3d)
		if depth or sky3d then return end
		local main = EvilFungus.MainView(depth, sky, sky3d)
		drawn = FrameNumber()
		Clean()
		local clip = not render.GetRenderTarget() and render.EnableClipping(false)
		cam.PushModelMatrix(IDENTITY)
		local ok, err = pcall(draw, main)
		cam.PopModelMatrix()
		if clip then render.EnableClipping(true) end
		if not ok then ErrorNoHalt("Evil Fungus couldn't draw: ", err, "\n") end
	end
	local function Late(depth, sky, sky3d)
		if drawn ~= FrameNumber() then Run(depth, sky, sky3d) end
	end
	local function Reset(depth, _, sky3d)
		if not depth and not sky3d then drawn = nil end
	end
	hook.Add("PreDrawOpaqueRenderables", name, Reset)
	hook.Add("PostDrawOpaqueRenderables", name, Run)
	hook.Add("PreDrawTranslucentRenderables", name, Late)
	hook.Add("PostDrawTranslucentRenderables", name, function(depth, sky, sky3d)
		Late(depth, sky, sky3d)
		Reset(depth, sky, sky3d)
	end)
end

local rebuilt = -1
local vis, visZ, visCount = {}, {}, 0

EvilFungus.DrawPass("EvilFungusRender", function(main)
	local M = EvilFungus.Client
	if not M.cells then return end
	local t = SysTime()
	local frame = FrameNumber()
	local first = false
	local fresh = view.frame == frame and view.origin
	if main and rebuilt ~= frame and (fresh or not render.GetRenderTarget() or frame - rebuilt > STALE_FRAMES) then
		rebuilt, first = frame, true
		if fresh then
			Aim(fresh.x, fresh.y, fresh.z, view.angles, view.fov or 75)
		else
			local setup = render.GetViewSetup()
			local o = setup.origin
			Aim(o.x, o.y, o.z, setup.angles, setup.fov_unscaled or setup.fov)
		end
	end
	if main then Use() else Legacy() end
	lazyStop = SysTime() + LAZY_MS / 1000
	if first then
		Show()
		Rebuild()
		t = EvilFungus.Measure("rebuild", t)
	end
	if tally.frame ~= frame then
		tally.frame, tally.lod0, tally.lod1, tally.far, tally.webs, tally.webFar, tally.body, tally.cells, tally.dense, tally.lodDense, tally.farDense, tally.bodyDense = frame, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
	end
	render.SetMaterial(MAT)
	visCount = 0
	for _, cell in pairs(M.cells) do
		local z = Depth(cell.cx, cell.cy, cell.cz, cell.R)
		if z then
			visCount = visCount + 1
			vis[visCount] = cell
			visZ[visCount] = z
			DrawCell(cell, z, false)
		end
	end
	for i = #vis, visCount + 1, -1 do
		vis[i], visZ[i] = nil, nil
	end
	tally.cells = visCount

	render.SetMaterial(DENSE)
	for i = 1, visCount do
		DrawCell(vis[i], visZ[i], true)
	end
	render.SetMaterial(WEB)
	-- A sheet per chunk close up, one merged mesh per cell once a sheet is only a few pixels across, so a wide
	-- settled field costs one draw call a cell instead of one a chunk. Same quads either way.
	local nearWeb = framed and math.min(MAX_RANGE, 2 * WEB_HALF * pxPerUnit / WEB_MIN_PX) or 0
	for i = 1, visCount do
		local cell, z = vis[i], visZ[i]
		if not framed or z - cell.R <= nearWeb then
			local webs = cell.webs
			for j = 1, #webs do
				local chunk = webs[j]
				local im = chunk.webMesh
				if im then
					local cz = Depth(chunk.cx, chunk.cy, chunk.cz, chunk.R)
					if cz and (not framed or cz - chunk.R <= nearWeb) then Blit(im, "webs") end
				end
			end
		elseif z - cell.R <= MAX_RANGE then
			if cell.webStale or cell.farWeb == nil then LazyWeb(cell) end
			Blit(cell.farWeb, "webFar")
		end
	end
	t = EvilFungus.Measure("chunks", t)
	DrawBody(main)
	EvilFungus.Measure("body", t)
end)

hook.Add("HUDPaint", "EvilFungusCost", function()
	if not cv_cost:GetBool() then return end
	local M, c = EvilFungus.Client, EvilFungus.Cost
	local chunks, strands, patches, cellCountAll = 0, 0, 0, 0
	for _, chunk in pairs(M.chunks) do
		chunks = chunks + 1
		strands = strands + chunk.count
		for _ in pairs(chunk.patches or {}) do patches = patches + 1 end
	end
	for _ in pairs(M.cells or {}) do cellCountAll = cellCountAll + 1 end
	strands = strands - patches
	local lines = {
		("rebuilding mat  %.2f ms"):format(c.rebuild or 0),
		("drawing mat     %.2f ms  (%d chunks, %d strands, %d settled)"):format(c.chunks or 0, chunks, strands, patches),
		("drawing body    %.2f ms  (%d strands)"):format(c.body or 0, M.bodyDrawn or 0),
		("meshes drawn    %d full, %d thin, %d far, %d web, %d web far, %d body, %d dense (any tier)"):format(tally.lod0, tally.lod1, tally.far, tally.webs, tally.webFar, tally.body, tally.dense + tally.lodDense + tally.farDense + tally.bodyDense),
		("cells in view   %d of %d%s"):format(tally.cells, cellCountAll, framed and "" or "  (no view culling)"),
		("sleepers        %.2f ms"):format(c.sleepers or 0),
		("synced          %d of %d nodes"):format(M.count or 0, GetGlobal2Int(EvilFungus.NODES_VAR, 0)),
	}
	for i, line in ipairs(lines) do
		draw.SimpleText(line, "BudgetLabel", 24, 120 + i * 14, color_white)
	end
end)

-- A point ahead, to the side and up, should land on the green square. If the red one is somewhere else the zoom maths is off.
hook.Add("HUDPaint", "EvilFungusViewCheck", function()
	if not cv_check:GetBool() or not Cam.ok then return end
	local c = Cam
	local ahead, side, rise = 1000, 400, 250
	local p = Vector(
		c.ex + c.fx * ahead + c.rx * side + c.ux * rise,
		c.ey + c.fy * ahead + c.ry * side + c.uy * rise,
		c.ez + c.fz * ahead + c.rz * side + c.uz * rise)
	local actual = p:ToScreen()
	local sx = ScrW() * 0.5 * (1 + side / ahead / c.tanH)
	local sy = ScrH() * 0.5 * (1 - rise / ahead / c.tanV)
	surface.SetDrawColor(0, 255, 0)
	surface.DrawRect(sx - 4, sy - 4, 8, 8)
	surface.SetDrawColor(255, 0, 0)
	surface.DrawRect(actual.x - 2, actual.y - 2, 4, 4)
	draw.SimpleText(("expected %.0f, %.0f   actual %.0f, %.0f"):format(sx, sy, actual.x, actual.y), "BudgetLabel", 24, 240, color_white)
end)
