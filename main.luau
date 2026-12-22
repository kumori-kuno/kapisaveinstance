--!native
--!optimize 2
--[[
	kUSI (kAPI Universal Save Instance) — kAPI's take on UniversalSynSaveInstance.
]]

--------------------------------------------------------------- globals → locals
-- every global is looked up ONCE, by any of its common names, type-checked,
-- with a fallback when it's missing
local genv = (typeof(getgenv) == "function" and getgenv()) or getfenv(0)
local function exists(names, kind, fallback)
	if type(names) == "string" then names = { names } end
	for _, name in names do
		local value = genv[name]
		if value == nil then value = getfenv(0)[name] end
		-- dotted names: "crypt.base64encode"
		if value == nil and name:find(".", 1, true) then
			local lib, member = name:match("^([^.]+)%.(.+)$")
			local t = genv[lib] or getfenv(0)[lib]
			if type(t) == "table" then value = t[member] end
		end
		if value ~= nil and (kind == nil or type(value) == kind) then return value end
	end
	return fallback
end

local identifyexecutor  = exists({ "identifyexecutor", "getexecutorname", "whatexecutor" }, "function", function() return "Unknown", "" end)
local IS_KAPI = (function()
	local ok, name = pcall(identifyexecutor)
	return ok and type(name) == "string" and name:lower():find("kapi", 1, true) ~= nil
end)()
local gethiddenproperty = exists({ "gethiddenproperty", "get_hidden_property" }, "function")
local isscriptable      = exists("isscriptable", "function")
local decompile         = exists({ "decompile", "Decompile" }, "function")
local getscriptbytecode = exists({ "getscriptbytecode", "dumpstring", "getscriptbytecodes" }, "function")
local getnilinstances   = exists({ "getnilinstances", "get_nil_instances" }, "function", function() return {} end)
local base64encode      = exists({ "crypt.base64encode", "base64encode", "base64.encode", "crypt.base64.encode" }, "function")
local writefile         = exists("writefile", "function")
local gethui            = exists({ "gethui", "get_hidden_gui" }, "function")
local protectgui        = exists({ "protectgui", "protect_gui", "syn.protect_gui" }, "function")
local setclipboard      = exists({ "setclipboard", "toclipboard", "set_clipboard" }, "function")
-- downloads: executor request → game:HttpGet → HttpService:GetAsync (plain server scripts
-- with HTTP requests enabled), first one that works
local requestFn = exists({ "request", "http_request", "http.request", "syn.request" }, "function")
local function httpget(url)
	local errors = {}
	if requestFn then
		local ok, r = pcall(requestFn, { Url = url, Method = "GET" })
		if ok and type(r) == "table" and type(r.Body) == "string" and (r.StatusCode == nil or r.StatusCode < 400) then return r.Body end
		table.insert(errors, "request: " .. tostring(ok and (type(r) == "table" and r.StatusCode) or r))
	end
	local ok1, body1 = pcall(function() return game:HttpGet(url, true) end)
	if ok1 and type(body1) == "string" then return body1 end
	table.insert(errors, "HttpGet: " .. tostring(body1))
	local ok2, body2 = pcall(function() return game:GetService("HttpService"):GetAsync(url) end)
	if ok2 and type(body2) == "string" then return body2 end
	table.insert(errors, "GetAsync: " .. tostring(body2))
	error("[kUSI] couldn't download " .. url .. " (" .. table.concat(errors, " / ") .. ")", 0)
end

-- POST with whatever can send it: executor request → HttpService:RequestAsync (server scripts)
local function httppost(url, body, headers)
	if requestFn then
		local ok, r = pcall(requestFn, { Url = url, Method = "POST", Headers = headers, Body = body })
		if ok and type(r) == "table" and type(r.Body) == "string" then return r.StatusCode == nil or r.StatusCode < 400, r.Body end
	end
	local ok, r = pcall(function()
		return game:GetService("HttpService"):RequestAsync({ Url = url, Method = "POST", Headers = headers, Body = body })
	end)
	if ok and type(r) == "table" then return r.Success, r.Body end
	return false, tostring(r)
end

-- no writefile: the file goes to a file host instead, and saveinstance returns the download link.
-- Tried in order, first one that answers wins (some keep files for good, some for a few hours/days).
local UPLOAD_HOSTS = {
	{ name = "catbox", url = "https://catbox.moe/user/api.php", field = "fileToUpload", extra = { reqtype = "fileupload" }, kind = "plain", keeps = "permanent" },
	{ name = "pomf2.lain.la", url = "https://pomf2.lain.la/upload.php", field = "files[]", kind = "pomf", keeps = "permanent" },
	{ name = "u.pone.rs", url = "https://u.pone.rs/upload.php", field = "files[]", kind = "pomf", keeps = "permanent" },
	{ name = "litterbox", url = "https://litterbox.catbox.moe/resources/internals/api.php", field = "fileToUpload", extra = { reqtype = "fileupload", time = "72h" }, kind = "plain", keeps = "72 hours" },
	{ name = "uguu.se", url = "https://uguu.se/upload", field = "files[]", kind = "pomf", keeps = "3 hours" },
}
local function uploadFile(filename, data)
	local HttpService = game:GetService("HttpService")
	local errors = {}
	for _, host in UPLOAD_HOSTS do
		local boundary = "kUSI" .. HttpService:GenerateGUID(false):gsub("-", "")
		-- small header and footer strings with the file in between: the body is built with ONE
		-- copy of the file (before, "header .. data .. footer" + table.concat made two, per host)
		local parts = {}
		for k, v in host.extra or {} do
			table.insert(parts, "--" .. boundary .. '\r\nContent-Disposition: form-data; name="' .. k .. '"\r\n\r\n' .. v .. "\r\n")
		end
		table.insert(parts, "--" .. boundary .. '\r\nContent-Disposition: form-data; name="' .. host.field .. '"; filename="'
			.. (filename:gsub('[%c"\\]', "_")) .. '"\r\nContent-Type: application/octet-stream\r\n\r\n')
		table.insert(parts, data)
		table.insert(parts, "\r\n--" .. boundary .. "--\r\n")
		local payload = table.concat(parts)
		parts = nil
		local ok, body = httppost(host.url, payload, { ["Content-Type"] = "multipart/form-data; boundary=" .. boundary })
		payload = nil
		task.wait() -- lets the last attempt's copy get collected before the next host
		local link
		if ok and type(body) == "string" then
			if host.kind == "plain" then
				link = body:match("^%s*(https://%S+)%s*$")
			else
				local okJ, json = pcall(HttpService.JSONDecode, HttpService, body)
				local f = okJ and type(json) == "table" and json.success and type(json.files) == "table" and json.files[1]
				link = type(f) == "table" and type(f.url) == "string" and f.url:match("^https://%S+$") or nil
			end
		end
		if link then return link, host end
		table.insert(errors, host.name .. ": " .. tostring(body):sub(1, 80))
	end
	return nil, table.concat(errors, " / ")
end

-- no base64encode: pure-Luau fallback
if not base64encode then
	-- pure-Luau fallback
	local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	base64encode = function(data)
		return ((data:gsub(".", function(x)
			local r, b = "", x:byte()
			for i = 8, 1, -1 do r ..= (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and "1" or "0") end
			return r
		end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
			if #x < 6 then return "" end
			local c = 0
			for i = 1, 6 do c += (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end
			return chars:sub(c + 1, c + 1)
		end) .. ({ "", "==", "=" })[#data % 3 + 1])
	end
end
local function base64(s) if s == "" then return "" end return base64encode(s) end

-- own buffer-based base64 for big binary blobs (terrain): doesn't depend on how an
-- executor's base64encode copes with megabytes of raw bytes
local B64CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64BYTES = {}
for i = 1, 64 do B64BYTES[i - 1] = B64CHARS:byte(i) end
local function base64big(s)
	local n = #s
	if n == 0 then return "" end
	local src = buffer.fromstring(s)
	local out = buffer.create(((n + 2) // 3) * 4)
	local o = 0
	for i = 0, n - 1, 3 do
		local b1 = buffer.readu8(src, i)
		local b2 = i + 1 < n and buffer.readu8(src, i + 1) or 0
		local b3 = i + 2 < n and buffer.readu8(src, i + 2) or 0
		local v = b1 * 65536 + b2 * 256 + b3
		buffer.writeu8(out, o, B64BYTES[v // 262144])
		buffer.writeu8(out, o + 1, B64BYTES[(v // 4096) % 64])
		buffer.writeu8(out, o + 2, i + 1 < n and B64BYTES[(v // 64) % 64] or 61)
		buffer.writeu8(out, o + 3, i + 2 < n and B64BYTES[v % 64] or 61)
		o += 4
	end
	return buffer.tostring(out)
end

local HttpService = game:GetService("HttpService")
local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")

local DEFAULTS = {
	mode = "optimized", noscripts = false, Decompile = true, DecompileIgnore = {},
	IgnoreList = {}, IgnoreProperties = {}, IgnoreNotArchivable = true, NilInstances = false,
	RemovePlayerCharacters = true, SavePlayers = false, IsolateLocalPlayer = false,
	ExtraInstances = {}, FilePath = nil, SaveBytecode = false, ShowStatus = true,
	Callback = nil, ReadMe = true, YieldEvery = 400, Debug = false,
	-- terrain: the real SmoothGrid when the executor can read it, otherwise a rebuild module
	SaveTerrain = true, TerrainBackup = "auto", -- "auto" | "always" | "never"
	TerrainMinY = -2048, TerrainMaxY = 2048, -- height range the backup looks in (X/Z is found automatically)
	-- Binary = true: a binary .rbxm / .rbxl instead of XML (left out: a FilePath ending in .rbxm / .rbxl turns it on)
	-- Compress: LZ4 chunks in binary files (false stores them as-is, Studio loads both)
	Binary = nil, Compress = true,
	-- unions whose mesh can't be read get their shape scanned with raycasts:
	-- "ask" shows a prompt first, true scans without asking, false saves them as plain boxes.
	-- Left out: "ask", or false when ShowStatus = false (no kUSI windows at all)
	SaveUnions = nil, UnionTimeLimit = 5, -- seconds of work per union
}

--------------------------------------------------------------- API dump (cached between calls)
local classes
local propCache = {}
local allCache = {}
-- an executor can hand kUSI its own API dump for offline use (kAPI does: __kusi_localdump)
local localDumpFn = exists("__kusi_localdump", "function")
-- every hidden property on an instance, set ones included (for ones the dump list doesn't have)
local gethiddenproperties = exists({ "gethiddenproperties", "get_hidden_properties" }, "function")
local classesLocal
local function loadDump()
	-- getgenv().KUSI_LOCALDUMP = true: use the executor's own dump even when online (testing)
	local wantLocal = localDumpFn ~= nil and genv.KUSI_LOCALDUMP == true
	if classes and classesLocal == wantLocal then return end
	classes, classesLocal = nil, wantLocal
	table.clear(propCache)
	table.clear(allCache)
	local okH, dump = pcall(function()
		if wantLocal then error("KUSI_LOCALDUMP is on", 0) end
		return HttpService:JSONDecode(httpget("https://raw.githubusercontent.com/MaximumADHD/Roblox-Client-Tracker/roblox/Full-API-Dump.json"))
	end)
	if not okH then
		if not localDumpFn then error(dump, 0) end
		warn("[kUSI] couldn't download the API dump, using the executor's built-in one")
		dump = localDumpFn()
	end
	classes = {}
	for _, c in dump.Classes do classes[c.Name] = c end
end

local function tagged(list, t)
	for _, x in list or {} do if x == t then return true end end
	return false
end

-- properties that load back, with their serialized name (xml names win over script names)
local SKIP = { Parent = true, Archivable = true, UniqueId = true, HistoryId = true, ScriptGuid = true, Capabilities = true, DefinesCapabilities = true, SourceAssetId = true }
local function propsOf(className)
	local cached = propCache[className]
	if cached then return cached end
	local list, seen, class = {}, {}, classes[className] or classes.Instance
	while class do
		for _, m in class.Members do
			if m.MemberType == "Property" and not seen[m.Name] then
				seen[m.Name] = true
				local ser = m.Serialization or {}
				if ser.CanLoad and ser.CanSave and not SKIP[m.Name] then
					table.insert(list, {
						name = m.Name, vt = m.ValueType.Name, cat = m.ValueType.Category,
						hidden = tagged(m.Tags, "NotScriptable"),
					})
				end
			end
		end
		class = classes[class.Superclass]
	end
	-- old ContentId props that now have a Content twin (Image → ImageContent, SoundId → AudioContent):
	-- Studio wants only one of each pair, so the newer Content one is kept
	local contentNames = {}
	for _, p in list do if p.vt == "Content" then contentNames[p.name] = true end end
	local SPECIAL = {
		SoundId = "AudioContent", SkyboxBk = "SkyboxBackContent", SkyboxDn = "SkyboxDownContent",
		SkyboxFt = "SkyboxFrontContent", SkyboxLf = "SkyboxLeftContent", SkyboxRt = "SkyboxRightContent",
		SkyboxUp = "SkyboxUpContent", MoonTextureId = "MoonTextureContent", SunTextureId = "SunTextureContent",
	}
	local function twinOf(n)
		for _, c in { SPECIAL[n], n .. "Content", (n:gsub("I[dD]$", "Content")), (n:gsub("TextureI[dD]$", "TextureContent")) } do
			if c and contentNames[c] then return c end
		end
		return nil
	end
	local final = {}
	for _, p in list do
		-- any legacy property with a Content twin is dropped, whatever its type
		-- (CharacterMesh.MeshId is an int64 asset id, not a ContentId, but it still conflicts)
		if not (p.vt ~= "Content" and twinOf(p.name)) then table.insert(final, p) end
	end
	list = final
	propCache[className] = list
	return list
end
local function allMembersOf(className)
	local cached = allCache[className]
	if cached then return cached end
	local out, class = {}, classes[className]
	while class do
		for _, m in class.Members do
			if m.MemberType == "Property" and out[m.Name] == nil then
				local ser = m.Serialization or {}
				if ser.CanLoad and ser.CanSave then
					out[m.Name] = { name = m.Name, vt = m.ValueType.Name, cat = m.ValueType.Category }
				end
			end
		end
		class = classes[class.Superclass]
	end
	allCache[className] = out
	return out
end
local function isCreatable(className)
	local c = classes[className]
	-- a class the dump doesn't know (newer than the dump): saved, with the properties it can read
	if c == nil then return true end
	return not tagged(c.Tags, "NotCreatable")
end
local function isService(className)
	local c = classes[className]
	return c ~= nil and tagged(c.Tags, "Service")
end


---------------------------------------------------------------- text cleaning
-- valid UTF-8 only, no control characters except tab/newline/CR (XML 1.0 rejects them)
local function clean(s)
	s = tostring(s)
	if utf8.len(s) == nil then
		local out = {}
		local i, n = 1, #s
		while i <= n do
			local ok, cp = pcall(utf8.codepoint, s, i)
			if ok then
				local ch = utf8.char(cp)
				table.insert(out, ch)
				i += #ch
			else
				i += 1
			end
		end
		s = table.concat(out)
	end
	return (s:gsub("[%z\1-\8\11\12\14-\31\127]", ""))
end
local function esc(s)
	return (clean(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end
local CLOSE = "]" .. "]>"
local function cdata(s)
	return "<![CDATA[" .. clean(s):gsub(CLOSE, "]" .. "]" .. CLOSE .. "<![CDATA[>") .. CLOSE
end
local function num(x)
	if x ~= x then return "NAN" elseif x == math.huge then return "INF" elseif x == -math.huge then return "-INF" end
	if x % 1 == 0 and math.abs(x) < 2^53 then return string.format("%d", x) end
	return string.format("%.9g", x)
end
local function int(x) return string.format("%d", math.floor(x + 0.5)) end
local function T(tag, name, inner) return ('<%s name="%s">%s</%s>'):format(tag, esc(name), inner, tag) end

---------------------------------------------------------------- binary blobs
local function packStr(s) return string.pack("<I4", #s) .. s end
local function attrValue(v)
	local t = typeof(v)
	if t == "string" then return "\2" .. packStr(v)
	elseif t == "boolean" then return "\3" .. string.char(v and 1 or 0)
	elseif t == "number" then return "\6" .. string.pack("<d", v)
	elseif t == "UDim" then return "\9" .. string.pack("<fi4", v.Scale, v.Offset)
	elseif t == "UDim2" then return "\10" .. string.pack("<fi4fi4", v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset)
	elseif t == "BrickColor" then return "\14" .. string.pack("<I4", v.Number)
	elseif t == "Color3" then return "\15" .. string.pack("<fff", v.R, v.G, v.B)
	elseif t == "Vector2" then return "\16" .. string.pack("<ff", v.X, v.Y)
	elseif t == "Vector3" then return "\17" .. string.pack("<fff", v.X, v.Y, v.Z)
	elseif t == "CFrame" then
		local c = { v:GetComponents() }
		return "\20" .. string.pack("<fff", c[1], c[2], c[3]) .. "\0" .. string.pack("<fffffffff", c[4], c[5], c[6], c[7], c[8], c[9], c[10], c[11], c[12])
	elseif t == "EnumItem" then return "\21" .. packStr(tostring(v.EnumType)) .. string.pack("<I4", v.Value)
	elseif t == "NumberSequence" then
		local out = { string.pack("<I4", #v.Keypoints) }
		for _, k in v.Keypoints do table.insert(out, string.pack("<fff", k.Envelope, k.Time, k.Value)) end
		return "\23" .. table.concat(out)
	elseif t == "ColorSequence" then
		local out = { string.pack("<I4", #v.Keypoints) }
		for _, k in v.Keypoints do table.insert(out, string.pack("<fffff", 0, k.Time, k.Value.R, k.Value.G, k.Value.B)) end
		return "\25" .. table.concat(out)
	elseif t == "NumberRange" then return "\27" .. string.pack("<ff", v.Min, v.Max)
	elseif t == "Rect" then return "\28" .. string.pack("<ffff", v.Min.X, v.Min.Y, v.Max.X, v.Max.Y)
	elseif t == "Font" then return "\33" .. string.pack("<I2B", v.Weight.Value, v.Style.Value) .. packStr(v.Family) .. packStr("")
	end
	return nil
end

---------------------------------------------------------------- hidden binary properties
-- Properties Roblox only stores as binary blobs. They can't be read directly, so each one is
-- rebuilt from the methods that expose the same data (formats as in USSI's NotScriptable fixes).
local function attrsBlob(map)
	-- same layout as AttributesSerialize: count, then (name, type id, value) sorted by name
	local keys = {}
	for k in map do table.insert(keys, k) end
	table.sort(keys)
	local parts, count = {}, 0
	for _, k in keys do
		local enc = attrValue(map[k])
		if enc then
			count += 1
			table.insert(parts, packStr(k) .. enc)
		end
	end
	return string.pack("<I4", count) .. table.concat(parts)
end
local function attenuationBlob(curve)
	-- version byte 0, then (distance/angle f32, volume f32) pairs, sorted
	if type(curve) ~= "table" or next(curve) == nil then return "\0" end
	local keys = {}
	for k in curve do table.insert(keys, k) end
	table.sort(keys)
	local parts = { "\0" }
	for _, k in keys do table.insert(parts, string.pack("<ff", k, curve[k])) end
	return table.concat(parts)
end
local function udim2Bytes(u) return string.pack("<fi4fi4", u.X.Scale, u.X.Offset, u.Y.Scale, u.Y.Offset) end

local HIDDEN_BINARY = {
	AudioEmitter = {
		AngleAttenuation = function(o) return attenuationBlob(o:GetAngleAttenuation()) end,
		DistanceAttenuation = function(o) return attenuationBlob(o:GetDistanceAttenuation()) end,
	},
	AudioListener = {
		AngleAttenuation = function(o) return attenuationBlob(o:GetAngleAttenuation()) end,
		DistanceAttenuation = function(o) return attenuationBlob(o:GetDistanceAttenuation()) end,
	},
	StyleRule = {
		PropertiesSerialize = function(o)
			local props = o:GetProperties()
			if next(props) == nil then return "\0\0\0\0" end
			return attrsBlob(props)
		end,
	},
	StyleQuery = {
		ConditionsSerialize = function(o)
			local conds = o:GetConditions()
			if next(conds) == nil then return "\0\0\0\0" end
			return attrsBlob(conds)
		end,
	},
	MarkerCurve = {
		ValuesAndTimes = function(o)
			local markers = o:GetMarkers()
			if #markers == 0 then return "\2\0\0\0\0\0\0\0\1\0\0\0\0\0\0\0" end
			local values = { string.pack("<I4I4", 2, #markers) }
			for _, m in markers do table.insert(values, m.Value .. "\0") end
			local times = { string.pack("<I4I4", 1, #markers) }
			for _, m in markers do table.insert(times, string.pack("<I4", math.round(m.Time * 2400))) end
			return table.concat(values) .. table.concat(times)
		end,
	},
	Path2D = {
		PropertiesSerialize = function(o)
			local points = o:GetControlPoints()
			if #points == 0 then return "\0\0\0\0" end
			local parts = { string.pack("<I4", #points) }
			for _, pt in points do
				table.insert(parts, "\35" .. udim2Bytes(pt.Position) .. udim2Bytes(pt.LeftTangent) .. udim2Bytes(pt.RightTangent))
			end
			return table.concat(parts)
		end,
	},
	AnimationNodeDefinition = {
		InputPinData = function(o)
			local pins = o:GetInputPins()
			local parts = { string.pack("<I4I4", 1, #pins) }
			for _, pin in pins do table.insert(parts, packStr(pin)) end
			return table.concat(parts)
		end,
	},
	PlayerEmulatorService = {
		SerializedEmulatedPolicyInfo = function(o)
			local info = o:GetEmulatedPolicyInfo()
			if next(info) == nil then return "" end
			return attrsBlob(info)
		end,
	},
}
-- the blob for obj.prop, walking up the class chain (nil = not one of these)
local function hiddenBinary(obj, className, prop)
	local class = classes[className]
	while class do
		local fixes = HIDDEN_BINARY[class.Name]
		if fixes and fixes[prop] then
			local ok, blob = pcall(fixes[prop], obj)
			if ok and type(blob) == "string" then return blob end
			return nil
		end
		class = classes[class.Superclass]
	end
	return nil
end

---------------------------------------------------------------- serialized name → public twin
-- Hidden (NotScriptable) names the file format uses, and where the same value is readable
-- without an executor. Anything not listed falls back to "strip _xml / capitalize" guessing.
local SERIAL_TWIN = {
	size = "Size",
	Color3uint8 = "Color",
	shape = "Shape",
	formFactorRaw = "FormFactor",
	MaterialVariantSerialized = "MaterialVariant",
	WorldPivotData = "WorldPivot",
	xmlRead_MaxDistance_3 = "RollOffMaxDistance",
	size_xml = "Size",
	heat_xml = "Heat",
	opacity_xml = "Opacity",
	riseVelocity_xml = "RiseVelocity",
	Health_XML = "Health",
	ScaleFactor = function(o) return o:GetScale() end,
	LevelOfDetail = "LevelOfDetail",
}

local function attributesBlob(obj)
	local ok, attrs = pcall(obj.GetAttributes, obj)
	if not ok or next(attrs) == nil then return nil end
	local keys = {}
	for k in attrs do table.insert(keys, k) end
	table.sort(keys)
	local parts, count = {}, 0
	for _, k in keys do
		local enc = attrValue(attrs[k])
		if enc then
			count += 1
			table.insert(parts, packStr(k) .. enc)
		end
	end
	if count == 0 then return nil end
	return string.pack("<I4", count) .. table.concat(parts)
end


---------------------------------------------------------------- binary .rbxm writer
-- The same layout Studio writes: header, META, SSTR, one INST per class, one PROP per
-- class + property, PRNT, END. Chunks are LZ4 block compressed when that makes them
-- smaller (Compress = false stores every chunk as-is, which Studio also loads).
-- Values come in already normalized (plain numbers / tables, see encodeBin in the saver),
-- so nothing here touches Roblox datatypes.
local RBXM = {}
do
	------------------------------------------------ byte writer (little-endian, growable)
	local Writer = {}
	Writer.__index = Writer
	local function newWriter(size)
		return setmetatable({ b = buffer.create(size or 64), n = 0 }, Writer)
	end
	function Writer:need(k)
		local len = buffer.len(self.b)
		if self.n + k > len then
			local nb = buffer.create(math.max(len * 2, self.n + k))
			buffer.copy(nb, 0, self.b, 0, self.n)
			self.b = nb
		end
	end
	function Writer:u8(v) self:need(1) buffer.writeu8(self.b, self.n, v) self.n += 1 end
	function Writer:u16(v) self:need(2) buffer.writeu16(self.b, self.n, v) self.n += 2 end
	function Writer:i16(v) self:need(2) buffer.writei16(self.b, self.n, v) self.n += 2 end
	function Writer:u32(v) self:need(4) buffer.writeu32(self.b, self.n, v) self.n += 4 end
	function Writer:f32(v) self:need(4) buffer.writef32(self.b, self.n, v) self.n += 4 end
	function Writer:f64(v) self:need(8) buffer.writef64(self.b, self.n, v) self.n += 8 end
	function Writer:raw(s) self:need(#s) buffer.writestring(self.b, self.n, s) self.n += #s end
	function Writer:str(s) self:u32(#s) self:raw(s) end
	function Writer:tostring() return buffer.readstring(self.b, 0, self.n) end

	------------------------------------------------ number transforms
	local scratch = buffer.create(4)
	-- Roblox float format: IEEE bits rotated left by one (sign bit last)
	local function rotF32(x)
		buffer.writef32(scratch, 0, x)
		return bit32.lrotate(buffer.readu32(scratch, 0), 1)
	end
	local function toInt32(n)
		if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then return 0 end
		n = math.floor(n) % 4294967296
		if n >= 2147483648 then n -= 4294967296 end
		return n
	end
	local function zigzag32(n)
		n = toInt32(n)
		if n >= 0 then return n * 2 end
		return -n * 2 - 1
	end
	-- byte j of word i goes to j * count + i, each word big-endian
	function Writer:interleave32(words)
		local c = #words
		self:need(c * 4)
		local b, base = self.b, self.n
		for i = 1, c do
			local w, at = words[i], base + i - 1
			buffer.writeu8(b, at, bit32.rshift(w, 24))
			buffer.writeu8(b, at + c, bit32.band(bit32.rshift(w, 16), 255))
			buffer.writeu8(b, at + 2 * c, bit32.band(bit32.rshift(w, 8), 255))
			buffer.writeu8(b, at + 3 * c, bit32.band(w, 255))
		end
		self.n += c * 4
	end
	function Writer:ints(list) -- zig-zag int32
		local words = table.create(#list)
		for i, v in list do words[i] = zigzag32(v) end
		self:interleave32(words)
	end
	function Writer:uints(list)
		local words = table.create(#list)
		for i, v in list do words[i] = toInt32(v) % 4294967296 end
		self:interleave32(words)
	end
	function Writer:floats(list)
		local words = table.create(#list)
		for i, v in list do words[i] = rotF32(v) end
		self:interleave32(words)
	end
	function Writer:refs(list) -- delta encoded, then zig-zag
		local words, last = table.create(#list), 0
		for i, r in list do words[i] = zigzag32(r - last) last = r end
		self:interleave32(words)
	end
	function Writer:int64s(list)
		local c = #list
		self:need(c * 8)
		local b, base = self.b, self.n
		for i = 1, c do
			local n = list[i]
			if type(n) ~= "number" or n ~= n then n = 0 end
			n = math.clamp(math.floor(n), -2 ^ 52, 2 ^ 52)
			local z = n >= 0 and n * 2 or -n * 2 - 1
			local hi, lo = z // 4294967296, z % 4294967296
			local at = base + i - 1
			buffer.writeu8(b, at, bit32.rshift(hi, 24))
			buffer.writeu8(b, at + c, bit32.band(bit32.rshift(hi, 16), 255))
			buffer.writeu8(b, at + 2 * c, bit32.band(bit32.rshift(hi, 8), 255))
			buffer.writeu8(b, at + 3 * c, bit32.band(hi, 255))
			buffer.writeu8(b, at + 4 * c, bit32.rshift(lo, 24))
			buffer.writeu8(b, at + 5 * c, bit32.band(bit32.rshift(lo, 16), 255))
			buffer.writeu8(b, at + 6 * c, bit32.band(bit32.rshift(lo, 8), 255))
			buffer.writeu8(b, at + 7 * c, bit32.band(lo, 255))
		end
		self.n += c * 8
	end

	------------------------------------------------ MD5 (SSTR keys)
	local MD5_K, MD5_S = {}, {
		7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
		5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
		4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
		6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
	}
	for i = 0, 63 do MD5_K[i] = math.floor(math.abs(math.sin(i + 1)) * 4294967296) end
	local function md5(msg)
		local len = #msg
		local padded = msg .. "\128" .. string.rep("\0", (55 - len) % 64) .. string.pack("<I4I4", (len * 8) % 4294967296, (len * 8) // 4294967296)
		local b = buffer.fromstring(padded)
		local a0, b0, c0, d0 = 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476
		local band, bor, bxor, bnot, lrot = bit32.band, bit32.bor, bit32.bxor, bit32.bnot, bit32.lrotate
		local M = table.create(16)
		for chunk = 0, #padded - 1, 64 do
			for j = 0, 15 do M[j] = buffer.readu32(b, chunk + j * 4) end
			local A, B, C, D = a0, b0, c0, d0
			for i = 0, 63 do
				local F, g
				if i < 16 then F, g = bor(band(B, C), band(bnot(B), D)), i
				elseif i < 32 then F, g = bor(band(D, B), band(bnot(D), C)), (5 * i + 1) % 16
				elseif i < 48 then F, g = bxor(B, C, D), (3 * i + 5) % 16
				else F, g = bxor(C, bor(B, bnot(D))), (7 * i) % 16 end
				F = (F + A + MD5_K[i] + M[g]) % 4294967296
				A, D, C = D, C, B
				B = (B + lrot(F, MD5_S[i + 1])) % 4294967296
			end
			a0, b0, c0, d0 = (a0 + A) % 4294967296, (b0 + B) % 4294967296, (c0 + C) % 4294967296, (d0 + D) % 4294967296
		end
		return string.pack("<I4I4I4I4", a0, b0, c0, d0)
	end
	RBXM.md5 = md5

	------------------------------------------------ LZ4 block compressor (greedy, hash of 4 bytes)
	local HT = buffer.create(65536 * 4) -- position + 1 of the last time each hash was seen (shared, cleared per chunk)
	local function lz4(src)
		local n = #src
		if n < 16 then return nil end
		local inb = buffer.fromstring(src)
		local out = buffer.create(n + n // 255 + 16)
		local o = 0
		-- small chunks get a small table: clearing 256 KB for every 40-byte PROP chunk would cost more than compressing
		local hbits = math.clamp(math.ceil(math.log(n, 2)), 8, 16)
		local ht, hshift = HT, 32 - hbits
		buffer.fill(ht, 0, 0, (2 ^ hbits) * 4)
		local anchor, i = 0, 0
		local mflimit, matchEnd = n - 12, n - 5 -- the last 5 bytes are always literals
		local readu32, readu8 = buffer.readu32, buffer.readu8
		local function lengthBytes(len)
			while len >= 255 do buffer.writeu8(out, o, 255) o += 1 len -= 255 end
			buffer.writeu8(out, o, len) o += 1
		end
		while i < mflimit do
			local seq = readu32(inb, i)
			local h = bit32.rshift((seq * 2654435761) % 4294967296, hshift)
			local ref = readu32(ht, h * 4) - 1
			buffer.writeu32(ht, h * 4, i + 1)
			if ref >= 0 and i - ref <= 65535 and readu32(inb, ref) == seq then
				local mlen = 4
				while i + mlen + 4 <= matchEnd and readu32(inb, ref + mlen) == readu32(inb, i + mlen) do mlen += 4 end
				while i + mlen < matchEnd and readu8(inb, ref + mlen) == readu8(inb, i + mlen) do mlen += 1 end
				local lit, ml = i - anchor, mlen - 4
				buffer.writeu8(out, o, math.min(lit, 15) * 16 + math.min(ml, 15))
				o += 1
				if lit >= 15 then lengthBytes(lit - 15) end
				if lit > 0 then buffer.copy(out, o, inb, anchor, lit) o += lit end
				buffer.writeu16(out, o, i - ref)
				o += 2
				if ml >= 15 then lengthBytes(ml - 15) end
				i += mlen
				anchor = i
			else
				-- skip faster through data that doesn't compress
				i += 1 + bit32.rshift(i - anchor, 6)
			end
		end
		local lit = n - anchor
		if o + lit + lit // 255 + 2 >= n then return nil end -- not worth it
		buffer.writeu8(out, o, math.min(lit, 15) * 16)
		o += 1
		if lit >= 15 then lengthBytes(lit - 15) end
		buffer.copy(out, o, inb, anchor, lit)
		o += lit
		return buffer.readstring(out, 0, o)
	end
	RBXM.lz4 = lz4

	------------------------------------------------ column encoders (type id → writer)
	-- the 24 axis-aligned rotations Studio stores as one byte (row-major R00..R22)
	local CFRAME_IDS = {
		[0x02] = { 1, 0, 0, 0, 1, 0, 0, 0, 1 }, [0x03] = { 1, 0, 0, 0, 0, -1, 0, 1, 0 },
		[0x05] = { 1, 0, 0, 0, -1, 0, 0, 0, -1 }, [0x06] = { 1, 0, 0, 0, 0, 1, 0, -1, 0 },
		[0x07] = { 0, 1, 0, 1, 0, 0, 0, 0, -1 }, [0x09] = { 0, 0, 1, 1, 0, 0, 0, 1, 0 },
		[0x0A] = { 0, -1, 0, 1, 0, 0, 0, 0, 1 }, [0x0C] = { 0, 0, -1, 1, 0, 0, 0, -1, 0 },
		[0x0D] = { 0, 1, 0, 0, 0, 1, 1, 0, 0 }, [0x0E] = { 0, 0, -1, 0, 1, 0, 1, 0, 0 },
		[0x10] = { 0, -1, 0, 0, 0, -1, 1, 0, 0 }, [0x11] = { 0, 0, 1, 0, -1, 0, 1, 0, 0 },
		[0x14] = { -1, 0, 0, 0, 1, 0, 0, 0, -1 }, [0x15] = { -1, 0, 0, 0, 0, 1, 0, 1, 0 },
		[0x17] = { -1, 0, 0, 0, -1, 0, 0, 0, 1 }, [0x18] = { -1, 0, 0, 0, 0, -1, 0, -1, 0 },
		[0x19] = { 0, 1, 0, -1, 0, 0, 0, 0, 1 }, [0x1B] = { 0, 0, -1, -1, 0, 0, 0, 1, 0 },
		[0x1C] = { 0, -1, 0, -1, 0, 0, 0, 0, -1 }, [0x1E] = { 0, 0, 1, -1, 0, 0, 0, -1, 0 },
		[0x1F] = { 0, 1, 0, 0, 0, -1, -1, 0, 0 }, [0x20] = { 0, 0, 1, 0, 1, 0, -1, 0, 0 },
		[0x22] = { 0, -1, 0, 0, 0, 1, -1, 0, 0 }, [0x23] = { 0, 0, -1, 0, -1, 0, -1, 0, 0 },
	}
	local ROTATION_ID = {}
	for id, m in CFRAME_IDS do ROTATION_ID[table.concat(m, ",")] = id end
	local function rotationId(c)
		local key = table.create(9)
		for k = 4, 12 do
			local x = c[k]
			if math.abs(x) < 1e-6 then key[k - 3] = 0
			elseif math.abs(x - 1) < 1e-6 then key[k - 3] = 1
			elseif math.abs(x + 1) < 1e-6 then key[k - 3] = -1
			else return nil end
		end
		return ROTATION_ID[table.concat(key, ",")]
	end
	local function column(values, k)
		local out = table.create(#values)
		for i, v in values do out[i] = v[k] end
		return out
	end
	local function writeCFrames(w, values) -- each value: the 12 GetComponents numbers
		for _, c in values do
			local id = rotationId(c)
			if id then w:u8(id)
			else
				w:u8(0)
				for k = 4, 12 do w:f32(c[k]) end
			end
		end
		w:floats(column(values, 1))
		w:floats(column(values, 2))
		w:floats(column(values, 3))
	end
	local IDENTITY = { 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 }

	local ENCODERS = {
		[0x01] = function(w, v) for _, s in v do w:str(s) end end, -- string / ProtectedString / BinaryString / ContentId
		[0x02] = function(w, v) for _, b in v do w:u8(b and 1 or 0) end end,
		[0x03] = function(w, v) w:ints(v) end,
		[0x04] = function(w, v) w:floats(v) end,
		[0x05] = function(w, v) for _, x in v do w:f64(x) end end,
		[0x06] = function(w, v) w:floats(column(v, 1)) w:ints(column(v, 2)) end, -- UDim {scale, offset}
		[0x07] = function(w, v) -- UDim2 {xs, xo, ys, yo}
			w:floats(column(v, 1)) w:floats(column(v, 3)) w:ints(column(v, 2)) w:ints(column(v, 4))
		end,
		[0x08] = function(w, v) for _, r in v do for k = 1, 6 do w:f32(r[k]) end end end, -- Ray
		[0x09] = function(w, v) for _, x in v do w:u8(x) end end, -- Faces bits
		[0x0A] = function(w, v) for _, x in v do w:u8(x) end end, -- Axes bits
		[0x0B] = function(w, v) w:uints(v) end, -- BrickColor number
		[0x0C] = function(w, v) w:floats(column(v, 1)) w:floats(column(v, 2)) w:floats(column(v, 3)) end, -- Color3
		[0x0D] = function(w, v) w:floats(column(v, 1)) w:floats(column(v, 2)) end, -- Vector2
		[0x0E] = function(w, v) w:floats(column(v, 1)) w:floats(column(v, 2)) w:floats(column(v, 3)) end, -- Vector3
		[0x10] = writeCFrames,
		[0x12] = function(w, v) w:uints(v) end, -- Enum value
		[0x13] = function(w, v) w:refs(v) end,
		[0x14] = function(w, v) for _, x in v do w:i16(x[1]) w:i16(x[2]) w:i16(x[3]) end end, -- Vector3int16
		[0x15] = function(w, v) -- NumberSequence {{time, value, envelope}}
			for _, seq in v do
				w:u32(#seq)
				for _, k in seq do w:f32(k[1]) w:f32(k[2]) w:f32(k[3]) end
			end
		end,
		[0x16] = function(w, v) -- ColorSequence {{time, r, g, b}}
			for _, seq in v do
				w:u32(#seq)
				for _, k in seq do w:f32(k[1]) w:f32(k[2]) w:f32(k[3]) w:f32(k[4]) w:f32(0) end
			end
		end,
		[0x17] = function(w, v) for _, r in v do w:f32(r[1]) w:f32(r[2]) end end, -- NumberRange
		[0x18] = function(w, v) for k = 1, 4 do w:floats(column(v, k)) end end, -- Rect {minX, minY, maxX, maxY}
		[0x19] = function(w, v) -- PhysicalProperties: false = default, else {d, f, e, fw, ew, absorption?}
			for _, p in v do
				if not p then w:u8(0)
				else
					w:u8(p[6] and 3 or 1)
					for k = 1, p[6] and 6 or 5 do w:f32(p[k]) end
				end
			end
		end,
		[0x1A] = function(w, v) -- Color3uint8: all R, then all G, then all B
			for k = 1, 3 do for _, c in v do w:u8(c[k]) end end
		end,
		[0x1B] = function(w, v) w:int64s(v) end,
		[0x1C] = function(w, v, ctx) -- SharedString: index into SSTR
			local idx = table.create(#v)
			for i, s in v do
				local at = ctx.sstrIndex[s]
				if not at then
					table.insert(ctx.sstr, s)
					at = #ctx.sstr - 1
					ctx.sstrIndex[s] = at
				end
				idx[i] = at
			end
			w:uints(idx)
		end,
		[0x1E] = function(w, v) -- OptionalCoordinateFrame: false = empty
			local frames, flags = table.create(#v), table.create(#v)
			for i, c in v do frames[i] = c or IDENTITY flags[i] = c and true or false end
			w:u8(0x10)
			writeCFrames(w, frames)
			w:u8(0x02)
			for _, f in flags do w:u8(f and 1 or 0) end
		end,
		[0x20] = function(w, v) -- Font {family, weight, style}
			for _, f in v do w:str(f[1]) w:u16(f[2]) w:u8(f[3]) w:str("") end
		end,
		[0x22] = function(w, v) -- Content {kind, uri | referent}: 0 none, 1 uri, 2 object
			local kinds, uris, objs = table.create(#v), {}, {}
			for i, c in v do
				kinds[i] = c[1]
				if c[1] == 1 then table.insert(uris, c[2]) elseif c[1] == 2 then table.insert(objs, c[2]) end
			end
			w:ints(kinds)
			w:u32(#uris)
			for _, s in uris do w:str(s) end
			w:u32(#objs)
			w:refs(objs)
			w:u32(0) -- external objects
		end,
	}
	RBXM.supported = ENCODERS

	-- value used when an instance has no value for a column its class has
	local ZERO = {
		[0x01] = "", [0x02] = false, [0x03] = 0, [0x04] = 0, [0x05] = 0, [0x06] = { 0, 0 }, [0x07] = { 0, 0, 0, 0 },
		[0x08] = { 0, 0, 0, 0, 0, 0 }, [0x09] = 0, [0x0A] = 0, [0x0B] = 194, [0x0C] = { 0, 0, 0 }, [0x0D] = { 0, 0 },
		[0x0E] = { 0, 0, 0 }, [0x10] = IDENTITY, [0x12] = 0, [0x13] = -1, [0x14] = { 0, 0, 0 },
		[0x15] = { { 0, 0, 0 }, { 1, 0, 0 } }, [0x16] = { { 0, 0, 0, 0 }, { 1, 0, 0, 0 } }, [0x17] = { 0, 0 },
		[0x18] = { 0, 0, 0, 0 }, [0x19] = false, [0x1A] = { 0, 0, 0 }, [0x1B] = 0, [0x1C] = "", [0x1E] = false,
		[0x20] = { "rbxasset://fonts/families/SourceSansPro.json", 400, 0 }, [0x22] = { 0 },
	}

	------------------------------------------------ file
	local function chunk(name, data, compress)
		if compress and name ~= "END\0" then
			local packed = lz4(data)
			if packed and #packed < #data then
				return name .. string.pack("<I4I4I4", #packed, #data, 0) .. packed
			end
		end
		return name .. string.pack("<I4I4I4", 0, #data, 0) .. data
	end

	-- nodes: { class, ref (0-based, unique), parent (ref or -1), service, props = { [name] = { id, value, p } } }
	-- opts: compress, default(className, propName, typeId, p) → value?, yield(), meta = { [k] = v }
	-- returns the file bytes, plus a report { classes, instances, columns, dropped }
	function RBXM.build(nodes, opts)
		opts = opts or {}
		local yield = opts.yield or function() end
		local byClass, classNames = {}, {}
		local defined = {}
		local dropped = 0
		for _, node in nodes do
			defined[node.ref] = true
			local cls = byClass[node.class]
			if not cls then
				cls = { name = node.class, nodes = {}, columns = {}, service = false }
				byClass[node.class] = cls
				table.insert(classNames, node.class)
			end
			table.insert(cls.nodes, node)
			if node.service then cls.service = true end
			for name, e in node.props do
				local col = cls.columns[name]
				if not col then
					if ENCODERS[e.id] then cls.columns[name] = { id = e.id, p = e.p } end
				elseif col.id ~= e.id then
					dropped += 1 -- same property, another type: the first type seen wins
				end
			end
		end
		table.sort(classNames)

		local ctx = { sstr = {}, sstrIndex = {} }
		local inst, props = {}, {}
		local columnCount, work = 0, 0
		for classId, className in classNames do
			classId -= 1
			local cls = byClass[className]
			local count = #cls.nodes
			local w = newWriter(32 + count * 5)
			w:u32(classId)
			w:str(className)
			w:u8(cls.service and 1 or 0)
			w:u32(count)
			w:refs(column(cls.nodes, "ref"))
			if cls.service then for _, node in cls.nodes do w:u8(node.service and 1 or 0) end end
			table.insert(inst, chunk("INST", w:tostring(), opts.compress))

			local names = {}
			for name in cls.columns do table.insert(names, name) end
			table.sort(names)
			for _, name in names do
				local col = cls.columns[name]
				local values = table.create(count)
				local fallback -- looked up once per column, only if some instance needs it
				for i, node in cls.nodes do
					local e = node.props[name]
					local v
					if e and e.id == col.id then v = e.value
					else
						if fallback == nil then
							fallback = opts.default and opts.default(className, name, col.id, col.p)
							if fallback == nil then fallback = ZERO[col.id] end
						end
						v = fallback
					end
					if col.id == 0x13 and not defined[v] then v = -1 end
					if col.id == 0x22 and v[1] == 2 and not defined[v[2]] then v = ZERO[0x22] end
					values[i] = v
				end
				local pw = newWriter(64 + count * 4)
				pw:u32(classId)
				pw:str(name)
				pw:u8(col.id)
				ENCODERS[col.id](pw, values, ctx)
				table.insert(props, chunk("PROP", pw:tostring(), opts.compress))
				columnCount += 1
				work += count
				if work > 20000 then work = 0 yield() end
			end
		end

		-- parents (pre-order: a parent is always listed before its children)
		local pw = newWriter(16 + #nodes * 8)
		pw:u8(0)
		pw:u32(#nodes)
		pw:refs(column(nodes, "ref"))
		local parents = table.create(#nodes)
		for i, node in nodes do parents[i] = defined[node.parent] and node.parent or -1 end
		pw:refs(parents)

		local meta = newWriter(64)
		local metaKeys = {}
		for k in opts.meta or { ExplicitAutoJoints = "true" } do table.insert(metaKeys, k) end
		table.sort(metaKeys)
		meta:u32(#metaKeys)
		for _, k in metaKeys do meta:str(k) meta:str(tostring((opts.meta or { ExplicitAutoJoints = "true" })[k])) end

		local parts = {
			"<roblox!\137\255\13\10\26\10" .. string.pack("<I2i4i4", 0, #classNames, #nodes) .. string.rep("\0", 8),
			chunk("META", meta:tostring(), opts.compress),
		}
		if #ctx.sstr > 0 then
			local sw = newWriter(64)
			sw:u32(0)
			sw:u32(#ctx.sstr)
			for _, s in ctx.sstr do sw:raw(md5(s)) sw:str(s) end
			table.insert(parts, chunk("SSTR", sw:tostring(), opts.compress))
		end
		for _, c in inst do table.insert(parts, c) end
		for _, c in props do table.insert(parts, c) end
		table.insert(parts, chunk("PRNT", pw:tostring(), opts.compress))
		table.insert(parts, chunk("END\0", "</roblox>", false))
		return table.concat(parts), { classes = #classNames, instances = #nodes, columns = columnCount, dropped = dropped, shared = #ctx.sstr }
	end
end


--------------------------------------------------------------- where kUSI's own windows go
-- gethui, else CoreGui, else PlayerGui. A LocalScript gets nil for CoreGui instead of an error,
-- so it's checked that the window really landed somewhere.
local function showOnScreen(gui)
	if protectgui then pcall(protectgui, gui) end
	local parent = gethui and select(2, pcall(gethui))
	if typeof(parent) ~= "Instance" and type(parent) ~= "userdata" then
		local ok, core = pcall(game.GetService, game, "CoreGui")
		parent = ok and core or nil
	end
	if parent == nil or not pcall(function() gui.Parent = parent end) or gui.Parent == nil then
		local lp = Players.LocalPlayer
		gui.Parent = lp and lp:FindFirstChildOfClass("PlayerGui")
	end
end

--------------------------------------------------------------- status label
local function makeStatus(enabled)
	if not enabled then return function() end, function() end end
	local gui = Instance.new("ScreenGui")
	gui.Name = "kUSI"
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 1e6
	local label = Instance.new("TextLabel")
	label.Size = UDim2.new(1, 0, 0, 26)
	label.BackgroundColor3 = Color3.new(0, 0, 0)
	label.BackgroundTransparency = 0.35
	label.TextColor3 = Color3.new(1, 1, 1)
	label.Font = Enum.Font.Code
	label.TextSize = 16
	label.Text = "kUSI: starting"
	label.Parent = gui
	showOnScreen(gui)
	return function(text) label.Text = "kUSI: " .. text end, function() task.delay(2, gui.Destroy, gui) end
end

--------------------------------------------------------------- union scanner
-- A game can't read a union's triangles, but it can shoot rays at them (the full story is in
-- UnionScanner.lua). An IntersectAsync copy has precise collision, every ray hit gives the plane
-- of a face, planes cut by each other give exact corners. Holes in the result get more rays.
-- Not recoverable: per-part colors and closed-off hollow insides.
local UnionScan = {}
do
	local FULL, EMPTY = 1, 0

	---------------------------------------------------------------- polygons

	-- Cuts a convex polygon. Returns the piece in front of the plane and the one behind it.
	local function split(polygon, normal, distance, epsilon)
		local count = #polygon
		local sides = table.create(count)
		local anyFront, anyBack = false, false
		for i, point in polygon do
			local side = normal:Dot(point) - distance
			if side > epsilon then
				anyFront = true
			elseif side < -epsilon then
				anyBack = true
			else
				side = 0
			end
			sides[i] = side
		end
		if not anyBack then
			return polygon, nil
		elseif not anyFront then
			return nil, polygon
		end
		local front, back = {}, {}
		for i, point in polygon do
			local nextIndex = i % count + 1
			local side, nextSide = sides[i], sides[nextIndex]
			if side >= 0 then
				table.insert(front, point)
			end
			if side <= 0 then
				table.insert(back, point)
			end
			if side * nextSide < 0 then
				-- always from the same end, so both neighbours get the same point
				local a, b, sideA, sideB = point, polygon[nextIndex], side, nextSide
				if sideA < 0 then
					a, b, sideA, sideB = b, a, sideB, sideA
				end
				local crossing = a:Lerp(b, sideA / (sideA - sideB))
				table.insert(front, crossing)
				table.insert(back, crossing)
			end
		end
		return front, back
	end

	local function areaOf(polygon)
		local sum = Vector3.zero
		for i = 2, #polygon - 1 do
			sum += (polygon[i] - polygon[1]):Cross(polygon[i + 1] - polygon[1])
		end
		return sum.Magnitude / 2
	end

	local function centerOf(polygon)
		local sum = Vector3.zero
		for _, point in polygon do
			sum += point
		end
		return sum / #polygon
	end

	local function boxOf(polygon)
		local low, high = polygon[1], polygon[1]
		for _, point in polygon do
			low, high = low:Min(point), high:Max(point)
		end
		return low, high
	end

	local function overlaps(lowA, highA, lowB, highB)
		return lowA.X <= highB.X and highA.X >= lowB.X
			and lowA.Y <= highB.Y and highA.Y >= lowB.Y
			and lowA.Z <= highB.Z and highA.Z >= lowB.Z
	end

	---------------------------------------------------------------- the scan

	-- A copy whose collision is the exact shape.
	local function preciseCopy(union, game)
		local GeometryService = game:GetService("GeometryService")
		local copy
		if union.CollisionFidelity == Enum.CollisionFidelity.PreciseConvexDecomposition then
			copy = union:Clone()
			copy:ClearAllChildren()
		else
			local block = Instance.new("Part")
			block.Size = Vector3.one * math.min(union.Size.Magnitude * 1.5 + 1, 2048)
			block.CFrame = union.CFrame
			local ok, result = pcall(GeometryService.IntersectAsync, GeometryService, union, { block }, {
				CollisionFidelity = Enum.CollisionFidelity.PreciseConvexDecomposition,
				SplitApart = false,
			})
			if not ok or not result[1] then
				error(`kUSI: couldn't make a precise copy of {union:GetFullName()}: {if ok then "empty result" else result}`, 0)
			end
			copy = result[1]
		end
		copy.Anchored = true
		copy.CanQuery = true
		copy.CanCollide = true
		copy.Transparency = 1
		return copy
	end

	-- Where a ray meets the shape. In and out are in box sizes, so a stretched copy gives the same numbers.
	local function markOf(world, size, origin, direction)
		local hit = world:Raycast(origin * size, direction * size)
		return hit and hit.Position / size or false
	end

	-- The precise copy in its own physics world, centered on zero, where floats are the most exact.
	-- A union's shape isn't always centered on its CFrame: box is where it really is.
	local function worldOf(union, game)
		local box = CFrame.new(union.CFrame:PointToObjectSpace(union.ExtentsCFrame.Position))
		local copy = preciseCopy(union, game)
		local world = Instance.new("WorldModel")
		world.Name = "kUSI_UnionScan"
		world.Archivable = false
		copy.CFrame = (union.CFrame * box):ToObjectSpace(copy.CFrame)
		copy.Parent = world
		world.Parent = game:GetService("Workspace")
		return world, box
	end

	-- Is this union the shape that was already scanned?
	local function sameShape(union, known, game)
		local world = worldOf(union, game)
		local size, wrong = union.Size, 0
		for _, mark in known.Marks do
			local position = markOf(world, size, mark[1], mark[2])
			if (position == false) ~= (mark[3] == false) or position and (position - mark[3]).Magnitude > 0.002 then
				wrong += 1
			end
		end
		world:Destroy()
		return wrong <= 3 -- rays that only graze an edge can go either way
	end

	local function scan(union, settings, game)
		local resolution = settings.Resolution or 24
		local maxRounds = settings.Rounds or 5
		local maxPlanes = settings.MaxPlanes or 1500
		local budget = settings.Budget or 0.008
		local timeLimit = settings.TimeLimit or 10

		local started = os.clock()
		local size = union.Size
		local world, box = worldOf(union, game)

		local rays, workTime, sliceStart = 0, 0, os.clock()
		local function breathe()
			local now = os.clock()
			if now - sliceStart > budget then
				workTime += now - sliceStart
				sliceStart = now
				if workTime > timeLimit then
					error("kUSI: took too long", 0)
				end
				task.wait()
				sliceStart = os.clock()
			end
		end

		local longest = math.max(size.X, size.Y, size.Z)
		local spacing = longest / resolution
		local epsilon = math.max(longest * 2e-5, 1e-4) -- two points closer than this are the same
		local step = math.min(math.max(longest * 2e-4, 1e-3), math.min(size.X, size.Y, size.Z) / 20)
		local half = size / 2
		local random = Random.new(1)


		local function cast(origin, direction)
			rays += 1
			return world:Raycast(origin, direction)
		end

		-- Rays only tell the truth when they start in the open. The exact collision is made of
		-- pieces with gaps between them, so from inside the union a ray sees faces that aren't
		-- there. Every ray here starts at an "eye": a point another ray already flew through.

		-- Looks from the eye at a spot on a plane. true: there's a face. false: the ray reached
		-- the spot and there was nothing. nil: something was in the way.
		local function look(eye, point, normal)
			local path = point - eye
			local along = path:Dot(normal)
			if along > -epsilon then
				return nil -- behind the plane, or too flat to say
			end
			local hit = cast(eye, path * (1 + math.min(step / -along, 1)))
			if not hit then
				return false
			end
			local off = (hit.Position - point).Magnitude
			if off < epsilon * 5 then
				-- right at an edge the direction can be off, that says nothing
				return if (hit.Normal - normal).Magnitude < 1e-3 then true else nil
			end
			return if hit.Distance > path.Magnitude then false else nil
		end

		-- A ray that lands right on an edge can report a direction that's no face at all. A real
		-- face is still there a bit further, and in two directions: an edge is only one.
		local function isReal(eye, point, normal)
			local side = normal:Cross(if math.abs(normal.X) < 0.7 then Vector3.xAxis else Vector3.yAxis).Unit
			local up = normal:Cross(side)
			local first
			for i = 0, 11 do
				local angle = i * math.pi / 6 + 0.1
				local offset = side * math.cos(angle) + up * math.sin(angle)
				if (not first or math.abs(first:Dot(offset)) < 0.7) and look(eye, point + offset * step * 4, normal) then
					if first then
						return true
					end
					first = offset
				end
			end
			return false
		end

		local planes = {} -- { normal, distance, low, high, hits = { { point, eye } } }
		local lookup = {} -- normal, rounded -> planes

		-- Remembers the plane of a hit and returns it, or nil if there's no real face.
		local function addHit(point, normal, eye)
			local distance = normal:Dot(point)
			local x, y, z = normal.X * 50, normal.Y * 50, normal.Z * 50
			local found
			for _, kx in { math.floor(x), math.ceil(x) } do
				for _, ky in { math.floor(y), math.ceil(y) } do
					for _, kz in { math.floor(z), math.ceil(z) } do
						local bucket = lookup[Vector3.new(kx, ky, kz)]
						if bucket and not found then
							for _, plane in bucket do
								if math.abs(plane.distance - distance) < epsilon * 8 and plane.normal:Dot(normal) > 0.99999 then
									found = plane
									break
								end
							end
						end
					end
				end
			end
			if found then
				found.low, found.high = found.low:Min(point), found.high:Max(point)
				table.insert(found.hits, { point = point, eye = eye })
				return found
			end
			-- close to an edge the direction can be a few degrees off, but the point is still good
			for _, plane in planes do
				if math.abs(plane.normal:Dot(point) - plane.distance) < epsilon * 4 and plane.normal:Dot(normal) > 0.998 then
					return plane
				end
			end
			if not isReal(eye, point, normal) then
				return nil
			end
			local plane = { normal = normal, distance = distance, low = point, high = point, hits = { { point = point, eye = eye } } }
			table.insert(planes, plane)
			if #planes > maxPlanes then
				error(`kUSI: more than {maxPlanes} faces`, 0)
			end
			local seen = {}
			for _, kx in { math.floor(x), math.ceil(x) } do
				for _, ky in { math.floor(y), math.ceil(y) } do
					for _, kz in { math.floor(z), math.ceil(z) } do
						local key = Vector3.new(kx, ky, kz)
						if not seen[key] then
							seen[key] = true
							lookup[key] = lookup[key] or {}
							table.insert(lookup[key], plane)
						end
					end
				end
			end
			return plane
		end

		-- Shoots, then bounces off what it hit, to find the faces only other faces can see.
		local function probe(origin, direction, bounces)
			for bounce = 0, bounces do
				local hit = cast(origin, direction)
				if not hit then
					break
				end
				local point, normal = hit.Position, hit.Normal
				local back = (origin - point).Unit
				addHit(point, normal, point + back * math.min(hit.Distance * 0.5, spacing))
				if bounce < bounces then
					origin = point + back * math.min(step, hit.Distance * 0.5)
					direction = (normal + random:NextUnitVector() * 0.99).Unit * longest * 2
				end
			end
		end

		local function shootGrid()
			for axis = 1, 3 do
				local along = Vector3.FromAxis(Enum.Axis:GetEnumItems()[axis])
				local u = Vector3.FromAxis(Enum.Axis:GetEnumItems()[axis % 3 + 1])
				local v = Vector3.FromAxis(Enum.Axis:GetEnumItems()[(axis + 1) % 3 + 1])
				local sizeU, sizeV, reach = size:Dot(u), size:Dot(v), size:Dot(along) / 2 + 1
				local countU = math.max(math.ceil(sizeU / spacing), 6)
				local countV = math.max(math.ceil(sizeV / spacing), 6)
				for i = 1, countU do
					for j = 1, countV do
						-- a bit off the grid, so thin faces that line up with it aren't always missed
						local point = u * ((i - 0.5 + random:NextNumber(-0.4, 0.4)) / countU - 0.5) * sizeU
							+ v * ((j - 0.5 + random:NextNumber(-0.4, 0.4)) / countV - 0.5) * sizeV
						probe(point + along * reach, along * -2 * reach, 3)
						probe(point - along * reach, along * 2 * reach, 3)
						breathe()
					end
				end
			end
			-- and at an angle, or a straight hole would never be hit
			for _ = 1, resolution * resolution * 2 do
				local target = Vector3.new(random:NextNumber(-0.5, 0.5), random:NextNumber(-0.5, 0.5), random:NextNumber(-0.5, 0.5)) * size
				local direction = random:NextUnitVector() * longest * 2
				probe(target - direction, direction * 2, 3)
				breathe()
			end
		end

		-- Feels out how big a face is, for faces only a few rays landed on. Knowing that keeps the
		-- number of planes that have to be cut with each other low.
		local function measure(plane)
			local first = plane.hits[1]
			local normal, eye, point = plane.normal, first.eye, first.point
			local side = normal:Cross(if math.abs(normal.X) < 0.7 then Vector3.xAxis else Vector3.yAxis).Unit
			local up = normal:Cross(side)
			for i = 0, 11 do
				local angle = i * math.pi / 6
				local direction = side * math.cos(angle) + up * math.sin(angle)
				local inside, outside = 0, nil
				for _ = 1, 9 do
					local distance = if outside then (inside + outside) / 2 else math.max(inside * 2, step * 8)
					local spot = point + direction * distance
					if look(eye, spot, normal) then
						inside = distance
						plane.low, plane.high = plane.low:Min(spot), plane.high:Max(spot)
						table.insert(plane.hits, { point = spot, eye = eye })
					else
						if outside and outside - inside < inside * 0.15 then
							break
						end
						outside = distance
					end
				end
			end
		end

		-- Which parts of a plane are really a face. `pieces` gets the polygons.
		local function facesOf(plane, pieces)
			local normal = plane.normal
			local low = plane.from:Max(-half - Vector3.one * epsilon)
			local high = plane.to:Min(half + Vector3.one * epsilon)

			local side = normal:Cross(if math.abs(normal.X) < 0.7 then Vector3.xAxis else Vector3.yAxis).Unit
			local up = normal:Cross(side)
			local middle = (low + high) / 2
			middle -= normal * (normal:Dot(middle) - plane.distance)
			local extent = (high - low).Magnitude + 1
			local polygon = {
				middle - side * extent - up * extent,
				middle + side * extent - up * extent,
				middle + side * extent + up * extent,
				middle - side * extent + up * extent,
			}
			for _, axis in { Vector3.xAxis, Vector3.yAxis, Vector3.zAxis } do
				if math.abs(normal:Dot(axis)) < 0.9999 then
					local _, kept = split(polygon, axis, axis:Dot(high), epsilon)
					polygon = kept
					if polygon then
						_, kept = split(polygon, -axis, -axis:Dot(low), epsilon)
						polygon = kept
					end
					if not polygon then
						return
					end
				end
			end

			-- the planes that can cut this one, and one that's the same plane facing the other way
			local cutters, twin = {}, nil
			for _, other in planes do
				if other ~= plane and math.abs(other.normal:Dot(normal)) < 0.99999
					and overlaps(low, high, other.from, other.to) then
					table.insert(cutters, other)
				elseif other.normal:Dot(normal) < -0.99999 and math.abs(other.distance + plane.distance) < epsilon * 8 then
					twin = other
				end
			end

			-- same surroundings as last time, same answer
			local version = plane.version + (if twin then twin.version else 0)
			for _, cutter in cutters do
				version += cutter.version
			end
			if plane.faces and plane.seenVersion == version and plane.seenCutters == #cutters then
				table.move(plane.faces, 1, #plane.faces, #pieces + 1, pieces)
				return
			end
			local allPieces = pieces
			pieces = {}

			-- Is this piece of the plane a face? `near` are hits on the plane close to it.
			local function check(piece, near)
				if areaOf(piece) < epsilon * epsilon then
					return EMPTY
				end
				local center = centerOf(piece)
				local stride = math.max(#near // 4, 1)
				for i = 1, math.min(#near, stride * 4), stride do
					local seen = look(near[i].eye, center, normal)
					if seen ~= nil then
						return if seen then FULL else EMPTY
					end
				end
				-- none of those see it, so try from outside the box
				for i = 1, 8 do
					local direction = if i == 1 then normal else (normal + random:NextUnitVector() * 0.95).Unit
					local seen = look(center + direction * longest * 2, center, normal)
					if seen ~= nil then
						return if seen then FULL else EMPTY
					end
				end
				return EMPTY
			end

			local function visit(piece, index, hits, near)
				local pieceLow, pieceHigh = boxOf(piece)
				for i = index, #cutters do
					local cutter = cutters[i]
					if overlaps(pieceLow, pieceHigh, cutter.from, cutter.to) then
						local front, back = split(piece, cutter.normal, cutter.distance, epsilon)
						if front and back then
							local frontHits, backHits = {}, {}
							for _, hit in hits do
								local side = cutter.normal:Dot(hit.point) - cutter.distance
								if side > epsilon * 4 then
									table.insert(frontHits, hit)
								elseif side < -epsilon * 4 then
									table.insert(backHits, hit)
								end
							end
							local first = visit(front, i + 1, frontHits, if #frontHits > 0 then frontHits else near)
							local second = visit(back, i + 1, backHits, if #backHits > 0 then backHits else near)
							if first == second and first ~= nil then
								return first -- the cut didn't matter, keep it in one piece
							end
							if first == FULL then
								table.insert(pieces, { points = front, plane = plane })
							elseif second == FULL then
								table.insert(pieces, { points = back, plane = plane })
							end
							return nil -- mixed: whatever was a face is in the list already
						end
					end
				end
				breathe()
				if (#hits == 0 or twin) and check(piece, near) == EMPTY then
					return EMPTY
				end
				-- The collision can have paper-thin leftovers sticking out. Those are the only
				-- faces that can be seen from both sides.
				if twin then
					local center = centerOf(piece)
					for _ = 1, 6 do
						if look(twin.hits[random:NextInteger(1, #twin.hits)].eye, center, -normal) then
							return EMPTY
						end
					end
				end
				return FULL
			end
			if visit(polygon, 1, plane.hits, plane.hits) == FULL then
				table.insert(pieces, { points = polygon, plane = plane })
			end
			plane.faces, plane.seenVersion, plane.seenCutters = pieces, version, #cutters
			table.move(pieces, 1, #pieces, #allPieces + 1, allPieces)
		end

		-- Joins the polygons into one mesh and looks for edges without a neighbour.
		-- Corners closer together than `weld` become one.
		-- `patch` closes what's still open with flat pieces.
		local function assemble(pieces, weld, patch)
			local vertices, cells = {}, {}
			local cell = weld * 4
			local function indexOf(point)
				point = point:Max(-half):Min(half)
				local scaled = point / cell
				local bx, by, bz = math.floor(scaled.X), math.floor(scaled.Y), math.floor(scaled.Z)
				local margin = weld / cell
				local fx, fy, fz = scaled.X - bx, scaled.Y - by, scaled.Z - bz
				for x = if fx < margin then -1 else 0, if fx > 1 - margin then 1 else 0 do
					for y = if fy < margin then -1 else 0, if fy > 1 - margin then 1 else 0 do
						for z = if fz < margin then -1 else 0, if fz > 1 - margin then 1 else 0 do
							for _, index in cells[Vector3.new(bx + x, by + y, bz + z)] or {} do
								if (vertices[index] - point).Magnitude < weld then
									return index
								end
							end
						end
					end
				end
				table.insert(vertices, point)
				local key = Vector3.new(bx, by, bz)
				cells[key] = cells[key] or {}
				table.insert(cells[key], #vertices)
				return #vertices
			end

			local loops = {}
			for _, piece in pieces do
				local loop = {}
				for _, point in piece.points do
					local index = indexOf(point)
					if index ~= loop[#loop] and index ~= loop[1] then
						table.insert(loop, index)
					end
				end
				-- slivers thinner than the weld fold flat, so they go
				local area, longestEdge = Vector3.zero, 0
				for i, index in loop do
					local a, b = vertices[loop[1]], vertices[index]
					local c = vertices[loop[i % #loop + 1]]
					area += (b - a):Cross(c - a)
					longestEdge = math.max(longestEdge, (b - a).Magnitude)
				end
				if #loop >= 3 and area.Magnitude > weld * longestEdge * 2 then
					table.insert(loops, { loop = loop, plane = piece.plane })
				end
				breathe()
			end

			-- Cutting leaves more pieces than needed. Join neighbours where that stays convex.
			local owner = {} -- directed edge -> its loop
			for _, entry in loops do
				for i, a in entry.loop do
					owner[a * 1048576 + entry.loop[i % #entry.loop + 1]] = entry
				end
			end
			local function bends(a, b, c, normal)
				local first, second = vertices[b] - vertices[a], vertices[c] - vertices[b]
				return first:Cross(second):Dot(normal) / math.max(first.Magnitude, second.Magnitude)
			end
			local function isConvex(a, b, c, normal)
				local first, second = (vertices[b] - vertices[a]).Unit, (vertices[c] - vertices[b]).Unit
				return first:Cross(second):Dot(normal) > -0.02 and bends(a, b, c, normal) > -weld / 4
			end
			local function join(entry)
				local loop, normal = entry.loop, entry.plane.normal
				local count = #loop
				for i, a in loop do
					local b = loop[i % count + 1]
					local other = owner[b * 1048576 + a]
					if other and other ~= entry and other.plane == entry.plane then
						local otherLoop = other.loop
						local at = table.find(otherLoop, a) -- other goes b -> a -> ...
						local joined = {}
						for j = 0, count - 1 do
							table.insert(joined, loop[(i + j) % count + 1]) -- b ... a
						end
						for j = 1, #otherLoop - 2 do
							table.insert(joined, otherLoop[(at + j - 1) % #otherLoop + 1])
						end
						local size = #joined
						local fitsB = isConvex(joined[size], b, joined[2], normal)
						local fitsA = isConvex(joined[count - 1], a, joined[count % size + 1], normal)
						-- the same point twice means it went around a hole, that can't be one piece
						local simple, seen = true, {}
						for _, index in joined do
							simple = simple and not seen[index]
							seen[index] = true
						end
						if simple and fitsA and fitsB then
							for j, from in otherLoop do
								owner[from * 1048576 + otherLoop[j % #otherLoop + 1]] = entry
							end
							owner[a * 1048576 + b], owner[b * 1048576 + a] = nil, nil
							other.loop = nil
							entry.loop = joined
							return true
						end
					end
				end
				return false
			end
			for _, entry in loops do
				while entry.loop and join(entry) do
				end
				breathe()
			end
			local joinedLoops = {}
			for _, entry in loops do
				if entry.loop then
					table.insert(joinedLoops, entry)
				end
			end
			loops = joinedLoops
			-- points in the middle of a straight edge that no other face needs
			local needed = {}
			for _, entry in loops do
				local loop = entry.loop
				for i, b in loop do
					local a, c = loop[(i - 2) % #loop + 1], loop[i % #loop + 1]
					if bends(a, b, c, entry.plane.normal) > weld / 4 then
						needed[b] = true
					end
				end
			end
			for _, entry in loops do
				local kept = {}
				for _, index in entry.loop do
					if needed[index] then
						table.insert(kept, index)
					end
				end
				-- walking to a point and straight back leaves nothing in between
				local i = 1
				while #kept > 2 and i <= #kept do
					local before, after = kept[(i - 2) % #kept + 1], kept[i % #kept + 1]
					if before == after or kept[i] == after then
						table.remove(kept, i)
						i = math.max(i - 2, 1)
					else
						i += 1
					end
				end
				entry.loop = kept
			end

			-- Corners of one polygon can lie in the middle of its neighbour's edge. Give the
			-- neighbour that corner too, or there'd be hairline cracks.
			local order = {}
			for index in needed do
				table.insert(order, index)
			end
			table.sort(order, function(a, b)
				return vertices[a].X < vertices[b].X
			end)
			local function firstAfter(x)
				local low, high = 1, #order + 1
				while low < high do
					local middle = (low + high) // 2
					if vertices[order[middle]].X < x then
						low = middle + 1
					else
						high = middle
					end
				end
				return low
			end
			local between = {}
			local function pointsBetween(a, b)
				local key = if a < b then a * 1048576 + b else b * 1048576 + a
				local found = between[key]
				if not found then
					found = {}
					local from, to = vertices[math.min(a, b)], vertices[math.max(a, b)]
					local span = to - from
					local length = span.Magnitude
					local unit = span / length
					local low, high = from:Min(to) - Vector3.one * weld, from:Max(to) + Vector3.one * weld
					for i = firstAfter(low.X), #order do
						local index = order[i]
						local point = vertices[index]
						if point.X > high.X then
							break
						end
						if index ~= a and index ~= b and point.Y >= low.Y and point.Y <= high.Y and point.Z >= low.Z and point.Z <= high.Z then
							local along = (point - from):Dot(unit)
							if along > 0 and along < length and (from + unit * along - point).Magnitude < weld then
								table.insert(found, { index = index, along = along })
							end
						end
					end
					table.sort(found, function(x, y)
						return x.along < y.along
					end)
					between[key] = found
					breathe()
				end
				return found, a > b
			end

			local triangles, normals, edges, owners = {}, {}, {}, {}
			local function addTriangle(a, b, c, normal)
				table.insert(triangles, { a, b, c })
				table.insert(normals, normal)
			end
			for _, entry in loops do
				local loop, normal = {}, entry.plane.normal
				if #entry.loop < 3 then
					continue
				end
				for i, a in entry.loop do
					local b = entry.loop[i % #entry.loop + 1]
					table.insert(loop, a)
					local points, reversed = pointsBetween(a, b)
					for j = 1, #points do
						table.insert(loop, points[if reversed then #points + 1 - j else j].index)
					end
				end
				for i, a in loop do
					local b = loop[i % #loop + 1]
					edges[a * 1048576 + b] = (edges[a * 1048576 + b] or 0) + 1
					owners[a * 1048576 + b] = entry.plane
				end
				-- a fan from a corner, if that leaves no flat triangles, else from the middle
				local best
				for start = 1, #loop do
					local smallest = math.huge
					for i = 1, #loop - 2 do
						local a = vertices[loop[start]]
						local b = vertices[loop[(start + i - 1) % #loop + 1]]
						local c = vertices[loop[(start + i) % #loop + 1]]
						local cross = (b - a):Cross(c - a)
						local height = cross:Dot(normal) / math.max((b - a).Magnitude, (c - a).Magnitude, (c - b).Magnitude)
						smallest = math.min(smallest, height)
					end
					if smallest > weld / 2 then
						best = start
						break
					end
				end
				if best then
					for i = 1, #loop - 2 do
						addTriangle(loop[best], loop[(best + i - 1) % #loop + 1], loop[(best + i) % #loop + 1], normal)
					end
				elseif #loop == 3 then
					addTriangle(loop[1], loop[2], loop[3], normal)
				else
					local corners = {}
					for i, index in loop do
						corners[i] = vertices[index]
					end
					table.insert(vertices, centerOf(corners))
					for i, a in loop do
						addTriangle(#vertices, a, loop[i % #loop + 1], normal)
					end
				end
				breathe()
			end

			if patch then
				-- the edges without a neighbour always add up to rings, so walk those and fill them
				local missing, starts = {}, {}
				local count = {}
				for _, triangle in triangles do
					for corner = 1, 3 do
						local a, b = triangle[corner], triangle[corner % 3 + 1]
						count[a * 1048576 + b] = (count[a * 1048576 + b] or 0) + 1
					end
				end
				for key, amount in count do
					local a, b = key // 1048576, key % 1048576
					for _ = 1, amount - (count[b * 1048576 + a] or 0) do
						missing[b] = missing[b] or {}
						table.insert(missing[b], a)
						table.insert(starts, b)
					end
				end
				for _, start in starts do
					local path, at = { start }, { [start] = 1 }
					while true do
						local onward = missing[path[#path]]
						local index = onward and table.remove(onward)
						if not index then
							break
						end
						local from = at[index]
						if not from then
							table.insert(path, index)
							at[index] = #path
							continue
						end
						-- back at a point it already passed: that's a ring
						local corners = {}
						for i = from, #path do
							table.insert(corners, vertices[path[i]])
						end
						if #corners >= 3 then
							table.insert(vertices, centerOf(corners))
							local normal = Vector3.zero
							for i, corner in corners do
								normal += (corner - corners[1]):Cross(corners[i % #corners + 1] - corners[1])
							end
							normal = if normal.Magnitude > 0 then normal.Unit else Vector3.yAxis
							if #corners == 3 then
								addTriangle(path[from], path[from + 1], path[from + 2], normal)
							else
								for i = from, #path do
									addTriangle(#vertices, path[i], path[if i == #path then from else i + 1], normal)
								end
							end
						end
						for i = #path, from + 1, -1 do
							at[path[i]] = nil
							path[i] = nil
						end
					end
				end
			end

			-- Studio only takes meshes where every edge has exactly two triangles. Where two
			-- parts of the shape touch in an edge there are four, so split its points: pair each
			-- triangle with the one across the solid, and only paired triangles share points.
			local parent = table.create(#triangles * 3)
			for i = 1, #triangles * 3 do
				parent[i] = i
			end
			local function find(i)
				while parent[i] ~= i do
					parent[i] = parent[parent[i]]
					i = parent[i]
				end
				return i
			end
			local halves = {}
			for i, triangle in triangles do
				for corner = 1, 3 do
					local a, b = triangle[corner], triangle[corner % 3 + 1]
					local key = if a < b then a * 1048576 + b else b * 1048576 + a
					halves[key] = halves[key] or {}
					table.insert(halves[key], {
						forward = a < b, normal = normals[i],
						low = i * 3 - 3 + (if a < b then corner else corner % 3 + 1),
						high = i * 3 - 3 + (if a < b then corner % 3 + 1 else corner),
					})
				end
			end
			for key, list in halves do
				if #list > 2 then
					local along = (vertices[key % 1048576] - vertices[key // 1048576]).Unit
					local side = list[1].normal
					local up = along:Cross(side)
					for _, half in list do
						local into = half.normal:Cross(if half.forward then along else -along)
						half.angle = math.atan2(into:Dot(up), into:Dot(side))
					end
					table.sort(list, function(a, b)
						if math.abs(a.angle - b.angle) > 1e-4 then
							return a.angle > b.angle
						end
						return a.forward and not b.forward
					end)
				end
				-- like brackets: every triangle goes with the first free one after it
				local waiting = {}
				for i = 1, #list * 2 do
					local half = list[(i - 1) % #list + 1]
					if half.paired then
						continue
					elseif half.forward then
						if i <= #list then
							table.insert(waiting, half)
						end
					elseif #waiting > 0 then
						local other = table.remove(waiting)
						half.paired, other.paired = true, true
						parent[find(half.low)] = find(other.low)
						parent[find(half.high)] = find(other.high)
					end
				end
				breathe()
			end
			local renamed, used = {}, {}
			for i, triangle in triangles do
				for corner, index in triangle do
					local root = find(i * 3 - 3 + corner)
					if not renamed[root] then
						table.insert(used, vertices[index])
						renamed[root] = #used
					end
					triangle[corner] = renamed[root]
				end
			end

			-- Some edges can still be shared by four, when a shape touches itself. Those get an
			-- extra point in the middle, one for each pair.
			for _ = 1, 8 do
				local users, touched, again = {}, {}, false
				for i, triangle in triangles do
					for corner = 1, 3 do
						local key = triangle[corner] * 1048576 + triangle[corner % 3 + 1]
						users[key] = users[key] or {}
						table.insert(users[key], { i, corner })
					end
				end
				local function halve(use, middle)
					local triangle = triangles[use[1]]
					local a, b, c = triangle[use[2]], triangle[use[2] % 3 + 1], triangle[(use[2] + 1) % 3 + 1]
					triangles[use[1]] = { a, middle, c }
					addTriangle(middle, b, c, normals[use[1]])
					touched[use[1]] = true
				end
				for key, list in users do
					local a, b = key // 1048576, key % 1048576
					local others = users[b * 1048576 + a]
					if a < b and #list > 1 and others and #others == #list then
						for i = 2, #list do
							again = true
							if not touched[list[i][1]] and not touched[others[i][1]] and list[i][1] ~= others[i][1] then
								table.insert(used, (used[a] + used[b]) / 2)
								halve(list[i], #used)
								halve(others[i], #used)
							end
						end
					end
				end
				if not again then
					break
				end
			end

			-- Studio also turns down triangles that are thin as a hair. Close up the ones with a
			-- tiny side, and for the others swap the long side with the neighbour's diagonal.
			for _ = 1, 12 do
				local moved, changed, flips = {}, false, {}
				local users = {}
				for i, triangle in triangles do
					for corner = 1, 3 do
						users[triangle[corner] * 1048576 + triangle[corner % 3 + 1]] = { i, corner }
					end
				end
				for i, triangle in triangles do
					local sides, shortest, longest = {}, 1, 1
					for corner = 1, 3 do
						sides[corner] = (used[triangle[corner % 3 + 1]] - used[triangle[corner]]).Magnitude
						shortest = if sides[corner] < sides[shortest] then corner else shortest
						longest = if sides[corner] > sides[longest] then corner else longest
					end
					local area = (used[triangle[2]] - used[triangle[1]]):Cross(used[triangle[3]] - used[triangle[1]]).Magnitude
					if area > sides[longest] * step then
						continue
					end
					if sides[shortest] < step * 3 then
						local a, b = triangle[shortest], triangle[shortest % 3 + 1]
						if not moved[a] and not moved[b] then
							moved[a], moved[b] = b, b
							changed = true
						end
					elseif not flips[i] then
						local a, b, c = triangle[longest], triangle[longest % 3 + 1], triangle[(longest + 1) % 3 + 1]
						local use = users[b * 1048576 + a]
						if use and not flips[use[1]] and use[1] ~= i then
							local other = triangles[use[1]]
							local d = other[(use[2] + 1) % 3 + 1]
							-- not when that edge is there already
							if d ~= c and not users[c * 1048576 + d] and not users[d * 1048576 + c] then
								triangles[i], triangles[use[1]] = { a, d, c }, { d, b, c }
								normals[i] = normals[use[1]]
								flips[i], flips[use[1]] = true, true
								changed = true
							end
						end
					end
				end
				if not changed then
					break
				end
				local kept, keptNormals = {}, {}
				for i, triangle in triangles do
					local a, b, c = moved[triangle[1]] or triangle[1], moved[triangle[2]] or triangle[2], moved[triangle[3]] or triangle[3]
					if a ~= b and b ~= c and c ~= a then
						table.insert(kept, { a, b, c })
						table.insert(keptNormals, normals[i])
					end
				end
				triangles, normals = kept, keptNormals
			end

			local open = {}
			for key, count in edges do
				local a, b = key // 1048576, key % 1048576
				if (edges[b * 1048576 + a] or 0) ~= count then
					table.insert(open, { vertices[a], vertices[b], owners[key] })
				end
			end
			return used, triangles, normals, open
		end

		local round, best, bestPieces, bestWeld = 0, nil, nil, nil
		local function run()
			shootGrid()
			while true do
				local pieces = {}
				for _, plane in planes do
					-- how far past its hits a face may go: less when it was hit a lot, and more
					-- when the last round left a hole next to it
					if not plane.measured then
						plane.measured = if #plane.hits < 60 then "felt" else "hit"
						if plane.measured == "felt" then
							measure(plane)
							breathe()
						end
					end
					local low, high = plane.low, plane.high
					if not plane.from or plane.grow or (low:Max(plane.from) - low).Magnitude + (high:Min(plane.to) - high).Magnitude > 0 then
						local gap = (high - low).Magnitude * (if plane.measured == "felt" then 0.3 else 3 / math.sqrt(#plane.hits))
						local reach = Vector3.one * math.clamp(gap, step * 4, spacing * 2.5) * 1.3 ^ (plane.growth or 0)
						plane.from, plane.to = low - reach, high + reach
						plane.version = (plane.version or 0) + 1
						plane.grow = false
					end
				end
				for _, plane in planes do
					facesOf(plane, pieces)
				end
				local vertices, triangles, normals, open = assemble(pieces, epsilon * 12)
				local usedWeld = epsilon * 12
				-- hairline cracks: round faces come out of the collision a hair off
				for _, weld in { 24, 48 } do
					if #open > 0 then
						local looser = { assemble(pieces, epsilon * weld) }
						if #looser[4] < #open then
							vertices, triangles, normals, open = table.unpack(looser)
							usedWeld = epsilon * weld
						end
					end
				end
				if not best or #open <= best.OpenEdges or not best.Closed and #open == 0 then
					best = {
						Vertices = vertices, Triangles = triangles, Normals = normals,
						Closed = #open == 0 and #triangles > 0, OpenEdges = #open,
					}
					bestPieces, bestWeld = pieces, usedWeld
				end
				-- No holes can also mean the rays missed a whole hole in the union. So look at the
				-- result all over, there should be a face everywhere.
				if #open == 0 then
					for _, piece in pieces do
						local points, hits = piece.points, piece.plane.hits
						for i = 2, #points - 1 do
							local a, b, c = points[1], points[i], points[i + 1]
							for _ = 1, math.ceil((b - a):Cross(c - a).Magnitude / (spacing * spacing)) do
								local x, y = random:NextNumber(0.05, 0.95), random:NextNumber(0.05, 0.95)
								if x + y > 1 then
									x, y = 1 - x, 1 - y
								end
								local spot = a + (b - a) * x + (c - a) * y
								local seen = look(hits[random:NextInteger(1, #hits)].eye, spot, piece.plane.normal)
								if seen == nil then
									seen = look(spot + piece.plane.normal * longest * 2, spot, piece.plane.normal)
								end
								-- once more next to it, a ray can slip through between two blocks
								if seen == false and look(hits[random:NextInteger(1, #hits)].eye, spot:Lerp((a + b + c) / 3, 0.02), piece.plane.normal) == false then
									table.insert(open, { spot, spot, piece.plane })
								end
							end
							breathe()
						end
					end
					best.Closed = #open == 0 and #triangles > 0
					best.OpenEdges = #open
				end
				if #open == 0 or round >= maxRounds then
					break
				end
				round += 1
				-- a face is missing next to every open edge
				local shots = math.clamp(6000 // #open, 6, 60)
				for _, edge in open do
					local from, to, hits = edge[1], edge[2], edge[3].hits
					if not edge[3].grow then
						edge[3].grow, edge[3].growth = true, (edge[3].growth or 0) + 1
					end
					-- the eyes closest to the hole, out of a handful
					local eyes, middle = {}, (from + to) / 2
					for _ = 1, 24 do
						table.insert(eyes, hits[random:NextInteger(1, #hits)].eye)
					end
					table.sort(eyes, function(a, b)
						return (a - middle).Magnitude < (b - middle).Magnitude
					end)
					for shot = 1, shots do
						local eye = eyes[shot % 8 + 1]
						local target = from:Lerp(to, random:NextNumber()) + random:NextUnitVector() * spacing * random:NextNumber() ^ 3
						probe(eye, (target - eye) * 4, 1)
					end
					breathe()
				end
			end
		end

		sliceStart = os.clock()
		local ok, result = xpcall(run, function(problem)
			return if type(problem) == "string" and problem:find("^kUSI:") then problem else debug.traceback(tostring(problem))
		end)
		workTime += os.clock() - sliceStart
		local marks = {}
		for i = 1, 150 do
			local target = Vector3.new(random:NextNumber(-0.5, 0.5), random:NextNumber(-0.5, 0.5), random:NextNumber(-0.5, 0.5))
			local away = random:NextUnitVector() * 2
			marks[i] = { target - away, away * 2, markOf(world, size, target - away, away * 2) }
		end
		world:Destroy()
		if not best then
			error(result, 0)
		end
		result = best
		if not best.Closed then
			timeLimit = math.huge
			sliceStart = os.clock()
			best.Vertices, best.Triangles, best.Normals = assemble(bestPieces, bestWeld, true)
			workTime += os.clock() - sliceStart
		end
		for i, vertex in result.Vertices do
			result.Vertices[i] = vertex + box.Position
		end
		result.Marks, result.Size, result.Offset = marks, size, box.Position
		result.Finished = ok
		result.Rounds = round
		result.Planes = #planes
		result.Rays = rays
		result.WorkTime = workTime
		result.TotalTime = os.clock() - started
		return result
	end

	---------------------------------------------------------------- what to do with it

	-- Shows the scan in game. Put it on a part with AssetService:CreateMeshPartAsync(Content.fromObject(mesh)).
	-- Numbers as steps from the one before: one byte for -64..63, else three.
	local function packIndices(indices)
		local out = table.create(#indices)
		local previous = 0
		for i, index in indices do
			local delta = index - previous
			previous = index
			if delta >= -64 and delta < 64 then
				out[i] = string.char(delta % 128)
			else
				delta %= 8388608
				out[i] = string.char(128 + delta // 65536, delta // 256 % 256, delta % 256)
			end
		end
		return string.pack("<I8", #indices) .. table.concat(out)
	end

	-- The bytes a file keeps in SolidMeshHolder, the finished mesh of a union.
	local function toSolidMesh(scan, color)
		local positions, normals = table.create(#scan.Vertices), {}
		for i, vertex in scan.Vertices do
			positions[i] = string.pack("<fff", vertex.X, vertex.Y, vertex.Z)
		end
		-- Faces that meet at a shallow angle are pieces of a curve (balls, cylinders): their corners
		-- share a blended normal, so they look round and not faceted.
		local around = {}
		for i, triangle in scan.Triangles do
			for _, index in triangle do
				around[index] = around[index] or {}
				if not table.find(around[index], scan.Normals[i]) then
					table.insert(around[index], scan.Normals[i])
				end
			end
		end
		local corners, cornerNormals, cornerColors = {}, {}, {}
		local normalIndices = {}
		for i, triangle in scan.Triangles do
			local flat = scan.Normals[i]
			for _, index in triangle do
				local normal = Vector3.zero
				for _, other in around[index] do
					if other:Dot(flat) > 0.93 then -- about 20 degrees
						normal += other
					end
				end
				normal = normal.Unit
				local key = normal // 1e-4
				if not normalIndices[key] then
					table.insert(normals, string.pack("<fff", normal.X, normal.Y, normal.Z))
					normalIndices[key] = #normals - 1
				end
				table.insert(corners, index - 1)
				table.insert(cornerNormals, normalIndices[key])
				table.insert(cornerColors, 0)
			end
		end
		local paint = color or Color3.new(1, 1, 1)
		local body = "SolidMesh" .. string.pack("<I4", 0)
			.. string.pack("<I8", #positions) .. table.concat(positions)
			.. string.pack("<I8", #normals) .. table.concat(normals)
			.. string.pack("<I8", 0) -- UVs, unions have none
			.. string.pack("<I8", 1) .. string.pack("<fff", paint.R, paint.G, paint.B)
			.. packIndices(corners) .. packIndices(cornerNormals) .. packIndices({}) .. packIndices(cornerColors)
		return "\3\1" .. string.pack("<I8I4", #body, #body) .. body
	end

	UnionScan.scan, UnionScan.sameShape = scan, sameShape

	-- SolidMeshHolder bytes for one union. A file wants the mesh at its original size (InitialSize).
	function UnionScan.meshFor(union, result)
		local size, natural = union.Size, union.MeshSize
		if natural.Magnitude == 0 then natural = size end
		local offset = union.CFrame:PointToObjectSpace(union.ExtentsCFrame.Position)
		local shift = offset - (result.Offset * size / result.Size)
		local vertices, normals = {}, {}
		for i, vertex in result.Vertices do
			vertices[i] = (vertex * size / result.Size + shift) * natural / size
		end
		for i, normal in result.Normals do
			local scaled = normal * result.Size / natural
			normals[i] = scaled.Unit
		end
		return toSolidMesh({ Vertices = vertices, Triangles = result.Triangles, Normals = normals }, union.Color),
			offset.Magnitude > 1e-4
	end
end

--------------------------------------------------------------- "save unions?" prompt
local UNION_FIX = 'for _, u in workspace:GetDescendants() do if u:IsA("PartOperation") and u.CollisionFidelity == Enum.CollisionFidelity.Box then u.CollisionFidelity = Enum.CollisionFidelity.Default end end'
local ASK_SECONDS = 60 -- no answer by then counts as a no, so a save never hangs
-- true / false for the button that was clicked, false when time runs out, nil when there's no screen to ask on
local function askUnions()
	local answer
	local guis, buttons = {}, {}
	local function build()
		local gui = Instance.new("ScreenGui")
		gui.Name = "kUSI_Unions"
		gui.IgnoreGuiInset = true
		gui.ResetOnSpawn = false
		gui.DisplayOrder = 1e6 + 2
		local frame = Instance.new("Frame")
		frame.AnchorPoint = Vector2.new(0.5, 0.5)
		frame.Position = UDim2.fromScale(0.5, 0.5)
		frame.Size = UDim2.fromOffset(400, 122)
		frame.BackgroundColor3 = Color3.fromRGB(28, 28, 32)
		frame.Parent = gui
		Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 8)
		local head = Instance.new("TextLabel")
		head.BackgroundTransparency = 1
		head.Position = UDim2.fromOffset(16, 12)
		head.Size = UDim2.new(1, -32, 0, 48)
		head.Font = Enum.Font.GothamBold
		head.TextSize = 15
		head.TextColor3 = Color3.new(1, 1, 1)
		head.TextWrapped = true
		head.Text = "Attempt to save unions? this could take longer."
		head.Parent = frame
		local function button(name, text, position, color, value)
			local b = Instance.new("TextButton")
			b.Name = name
			b.Position = position
			b.Size = UDim2.new(0.5, -20, 0, 34)
			b.BackgroundColor3 = color
			b.Font = Enum.Font.GothamBold
			b.TextSize = 14
			b.TextColor3 = Color3.new(1, 1, 1)
			b.Text = text
			b.Parent = frame
			Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
			b.MouseButton1Click:Connect(function() if answer == nil then answer = value end end)
			return b
		end
		button("Yes", "Yes", UDim2.new(0, 14, 0, 74), Color3.fromRGB(40, 140, 80), true)
		table.insert(buttons, button("No", "No", UDim2.new(0.5, 6, 0, 74), Color3.fromRGB(70, 70, 80), false))
		table.insert(guis, gui)
		return gui
	end
	local RunService = game:GetService("RunService")
	-- same screens as the copy box: our own on a client / in edit mode, every player's on a server
	if RunService:IsClient() or not RunService:IsRunning() then
		showOnScreen(build())
	else
		for _, plr in Players:GetPlayers() do
			local pg = plr:FindFirstChildOfClass("PlayerGui")
			if pg then build().Parent = pg end
		end
	end
	local ends = os.clock() + ASK_SECONDS
	while answer == nil do
		local left = math.ceil(ends - os.clock())
		local open = false
		for _, gui in guis do open = open or gui.Parent ~= nil end
		if not open or left <= 0 then break end
		for _, b in buttons do b.Text = ("No (%d)"):format(left) end
		task.wait(0.1)
	end
	local timedOut = os.clock() >= ends
	for _, gui in guis do gui:Destroy() end
	if answer == nil and timedOut then return false end
	return answer
end

--------------------------------------------------------------- copy box
-- a small window with the link (or the file text) in a TextBox: click it, Ctrl+A, Ctrl+C
local MAX_BOX = 190000 -- TextBoxes choke past ~200k characters
local function showCopyBox(title, text)
	local function build()
		local gui = Instance.new("ScreenGui")
		gui.Name = "kUSI_Copy"
		gui.IgnoreGuiInset = true
		gui.ResetOnSpawn = false
		gui.DisplayOrder = 1e6 + 1
		local frame = Instance.new("Frame")
		frame.AnchorPoint = Vector2.new(0.5, 0.5)
		frame.Position = UDim2.fromScale(0.5, 0.5)
		frame.Size = UDim2.fromOffset(520, 130)
		frame.BackgroundColor3 = Color3.fromRGB(28, 28, 32)
		frame.Parent = gui
		Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 8)
		local head = Instance.new("TextLabel")
		head.BackgroundTransparency = 1
		head.Position = UDim2.fromOffset(12, 6)
		head.Size = UDim2.new(1, -50, 0, 26)
		head.Font = Enum.Font.GothamBold
		head.TextSize = 15
		head.TextColor3 = Color3.new(1, 1, 1)
		head.TextXAlignment = Enum.TextXAlignment.Left
		head.Text = "kUSI: " .. title
		head.Parent = frame
		local close = Instance.new("TextButton")
		close.Size = UDim2.fromOffset(26, 26)
		close.Position = UDim2.new(1, -34, 0, 6)
		close.BackgroundColor3 = Color3.fromRGB(200, 40, 40)
		close.Font = Enum.Font.GothamBold
		close.TextSize = 14
		close.TextColor3 = Color3.new(1, 1, 1)
		close.Text = "X"
		close.Parent = frame
		Instance.new("UICorner", close).CornerRadius = UDim.new(0, 6)
		close.MouseButton1Click:Connect(function() gui:Destroy() end)
		local box = Instance.new("TextBox")
		box.Position = UDim2.fromOffset(12, 40)
		box.Size = UDim2.new(1, -24, 0, 44)
		box.BackgroundColor3 = Color3.fromRGB(45, 45, 52)
		box.Font = Enum.Font.Code
		box.TextSize = 15
		box.TextColor3 = Color3.new(1, 1, 1)
		box.ClearTextOnFocus = false
		box.TextEditable = true
		box.TextWrapped = false
		box.ClipsDescendants = true
		box.TextXAlignment = Enum.TextXAlignment.Left
		box.Text = #text > MAX_BOX and text:sub(1, MAX_BOX) or text
		box.Parent = frame
		Instance.new("UICorner", box).CornerRadius = UDim.new(0, 6)
		-- clicking selects everything, ready for Ctrl+C
		box.Focused:Connect(function()
			box.CursorPosition = #box.Text + 1
			box.SelectionStart = 1
		end)
		-- edits don't stick: the box always holds the real value
		local real = box.Text
		box.FocusLost:Connect(function() box.Text = real end)
		local hint = Instance.new("TextLabel")
		hint.BackgroundTransparency = 1
		hint.Position = UDim2.fromOffset(12, 92)
		hint.Size = UDim2.new(1, -24, 0, 28)
		hint.Font = Enum.Font.Gotham
		hint.TextSize = 13
		hint.TextColor3 = Color3.fromRGB(170, 170, 180)
		hint.TextXAlignment = Enum.TextXAlignment.Left
		hint.TextWrapped = true
		hint.Text = #text > MAX_BOX and "too big for a box: only the start is here, the full text was returned by saveinstance"
			or "click the box, then Ctrl+C"
		hint.Parent = frame
		return gui
	end
	local RunService = game:GetService("RunService")
	-- client / edit mode: our own screen. Server in a play test: every player's screen
	if RunService:IsClient() or not RunService:IsRunning() then
		showOnScreen(build())
	else
		for _, plr in Players:GetPlayers() do
			local pg = plr:FindFirstChildOfClass("PlayerGui")
			if pg then build().Parent = pg end
		end
	end
end

--------------------------------------------------------------- the saver
local PLACE_SERVICES = { "Workspace", "Lighting", "ReplicatedFirst", "ReplicatedStorage", "StarterGui", "StarterPack",
	"StarterPlayer", "SoundService", "Teams", "Chat", "TextChatService", "MaterialService", "LocalizationService" }

--------------------------------------------------------------- options, every executor's way
-- Accepts USSI's names, Madium/kAPI's SaveInstanceOptions names, and the common aliases
-- executors use, in any letter case. Inverted ones are flipped (SavePlayerCharacters → not RemovePlayerCharacters).
local OPTION_ALIASES = {
	-- name (lowercased) = { kUSI option, invert? }
	mode = { "mode" }, savemode = { "mode" },
	noscripts = { "noscripts" }, ignorescripts = { "noscripts" },
	decompile = { "Decompile" }, decompilescripts = { "Decompile" }, decomp = { "Decompile" },
	decompileignore = { "DecompileIgnore" },
	ignorelist = { "IgnoreList" }, ignoreinstances = { "IgnoreList" },
	ignoreproperties = { "IgnoreProperties" },
	ignorenotarchivable = { "IgnoreNotArchivable" }, ignorearchivable = { "IgnoreNotArchivable", true },
	nilinstances = { "NilInstances" }, savenilinstances = { "NilInstances" }, nilinstancesfix = { "NilInstances" },
	removeplayercharacters = { "RemovePlayerCharacters" }, saveplayercharacters = { "RemovePlayerCharacters", true },
	saveplayers = { "SavePlayers" }, isolateplayers = { "SavePlayers" },
	isolatelocalplayer = { "IsolateLocalPlayer" }, isolatelocalplayercharacter = { "IsolateLocalPlayer" },
	extrainstances = { "ExtraInstances" },
	object = { "Object" }, instance = { "Object" },
	filepath = { "FilePath" }, filename = { "FilePath" }, file = { "FilePath" },
	savebytecode = { "SaveBytecode" },
	showstatus = { "ShowStatus" },
	callback = { "Callback" },
	readme = { "ReadMe" },
	debug = { "Debug" }, __debug_mode = { "Debug" },
	yieldevery = { "YieldEvery" },
	savenoncreatable = { "SaveNonCreatable" },
	copytoclipboard = { "CopyToClipboard" },
	saveterrain = { "SaveTerrain" }, terrainbackup = { "TerrainBackup" },
	terrainminy = { "TerrainMinY" }, terrainmaxy = { "TerrainMaxY" },
	binary = { "Binary" }, rbxm = { "Binary" }, binaryformat = { "Binary" }, savebinary = { "Binary" }, xml = { "Binary", true },
	saveunions = { "SaveUnions" }, scanunions = { "SaveUnions" }, uniontimelimit = { "UnionTimeLimit" },
	compress = { "Compress" }, compression = { "Compress" }, lz4 = { "Compress" }, disablecompression = { "Compress", true },
	-- accepted so scripts written for other savers don't break; nothing to do here
	decompileroptions = { false }, antiidle = { false },
	safemode = { false }, shutdownwhendone = { false }, timeout = { false }, decompiletimeout = { false },
	avoidfilenamecollision = { false }, alternativewritefile = { false }, ignoredefaultproperties = { false },
	ignorespecialproperties = { false }, ignoresharedstrings = { false }, sharedstringoverwrite = { false },
	treatunionsasparts = { false }, isolatestarterplayer = { false },
}
local function normalizeOptions(options)
	local OPTIONS = table.clone(DEFAULTS)
	OPTIONS.SaveNonCreatable, OPTIONS.CopyToClipboard = false, false
	for key, value in options or {} do
		local alias = type(key) == "string" and OPTION_ALIASES[key:lower()]
		if alias then
			if alias[1] then
				if alias[2] and type(value) == "boolean" then value = not value end
				OPTIONS[alias[1]] = value
			end
		elseif type(key) == "string" then
			OPTIONS[key] = value -- unknown: kept as-is
		end
	end
	if OPTIONS.noscripts then OPTIONS.Decompile = false end
	if type(OPTIONS.mode) == "string" then OPTIONS.mode = OPTIONS.mode:lower() end
	return OPTIONS
end

local function saveinstance(target, options, extra)
	local START = os.clock()
	-- older style (Dex++, Synapse scripts): saveinstance(obj, "file name", options)
	if type(options) == "string" then
		local merged = {}
		if type(extra) == "table" then for k, v in extra do merged[k] = v end end
		merged.FilePath = options
		options = merged
	end
	-- USSI table style: saveinstance({ Object = x, ... })
	if type(target) == "table" and options == nil then
		local obj
		for k, v in target do
			if type(k) == "string" and (k:lower() == "object" or k:lower() == "instance") then obj = v end
		end
		options, target = target, obj or game
	end
	local OPTIONS = normalizeOptions(options)
	-- game / workspace / Players come from the target itself, so everything kUSI touches is
	-- the same kind of object (an executor's wrapped instances never mix with raw ones)
	local game = game
	pcall(function()
		if target:IsA("DataModel") then game = target
		else game = target:FindFirstAncestorWhichIsA("DataModel") or game end
	end)
	local workspace = game:GetService("Workspace")
	local Players = game:GetService("Players")
	if typeof(target) ~= "Instance" and type(target) ~= "userdata" then error("[kUSI] expected an Instance to save", 2) end

	local status, done = makeStatus(OPTIONS.ShowStatus)
	status("downloading the API dump")
	loadDump()

	local isPlace = target == game
	local ignore, ignoreClass = {}, {}
	for _, v in OPTIONS.IgnoreList do if type(v) == "string" then ignoreClass[v] = true else ignore[v] = true end end
	local ignoreProp = {}
	for k, v in OPTIONS.IgnoreProperties do if type(k) == "string" then ignoreProp[k] = true elseif type(v) == "string" then ignoreProp[v] = true end end
	local decompileIgnore = {}
	for _, v in OPTIONS.DecompileIgnore do decompileIgnore[v] = true end
	local scriptsOnly = OPTIONS.mode == "scripts"
	-- binary file? Binary = true / false wins; left out, a FilePath ending in .rbxm / .rbxl asks for one
	local BINARY = OPTIONS.Binary
	if type(BINARY) == "string" then
		local b = BINARY:lower()
		BINARY = b == "true" or b == "binary" or b == "rbxm" or b == "rbxl"
	end
	if BINARY == nil then
		BINARY = type(OPTIONS.FilePath) == "string" and OPTIONS.FilePath:lower():match("%.rbx[ml]$") ~= nil
	end
	BINARY = BINARY and true or false

	------------------------------------------------ reading
	local function read(obj, p)
		-- normal properties: read straight from the instance first. Some executors' gethiddenproperty
		-- hands back a wrong/default value for scriptable props (CFrame → identity), which stacked
		-- every part at the origin. gethiddenproperty is only the first pick for hidden props.
		-- (kAPI's gethiddenproperty is accurate and also holds values set through the executor,
		-- so on kAPI it stays the first pick for everything)
		if not p.hidden and not IS_KAPI then
			local ok, v = pcall(function() return obj[p.name] end)
			if ok and v ~= nil then return true, v end
		end
		if gethiddenproperty then
			local ok, v = pcall(gethiddenproperty, obj, p.name)
			if ok and v ~= nil then return true, v end
		end
		if IS_KAPI and not p.hidden then
			local ok, v = pcall(function() return obj[p.name] end)
			if ok and v ~= nil then return true, v end
		end
		if p.hidden and isscriptable then
			local ok, s = pcall(isscriptable, obj, p.name)
			if ok and s then
				local okV, v = pcall(function() return obj[p.name] end)
				if okV then return true, v end
			end
		end
		-- InitialSize (the mesh's own size) is also readable as MeshSize
		if p.name == "InitialSize" then
			local ok, v = pcall(function() return obj.MeshSize end)
			if ok and typeof(v) == "Vector3" then return true, v end
		end
		-- no executor: hidden serialized names read back through their public twin
		-- (size → Size, Color3uint8 → Color, ...). This is what kept every part grey and default-sized.
		if p.hidden then
			local twin = SERIAL_TWIN[p.name]
			if type(twin) == "function" then
				local ok, v = pcall(twin, obj)
				if ok and v ~= nil then return true, v end
			else
				local guesses = { twin }
				local stripped = p.name:gsub("_[xX][mM][lL]$", ""):gsub("_%d+$", "")
				table.insert(guesses, stripped:sub(1, 1):upper() .. stripped:sub(2))
				for _, g in guesses do
					if g and g ~= p.name then
						local ok, v = pcall(function() return obj[g] end)
						if ok and v ~= nil then return true, v end
					end
				end
			end
		end
		return false
	end
	local decompiled = 0
	local decompileFails = {}
	local function scriptSource(obj)
		local src
		if OPTIONS.noscripts then
			src = "-- kUSI: noscripts is on"
		elseif decompileIgnore[obj] or decompileIgnore[obj.ClassName] then
			src = "-- kUSI: in DecompileIgnore"
		end
		-- the real source when this side can read it (command bar / plugin level): no decompiling needed
		if not src and not OPTIONS.noscripts and not (decompileIgnore[obj] or decompileIgnore[obj.ClassName]) then
			local okS, real = pcall(function() return obj.Source end)
			if okS and type(real) == "string" and real ~= "" then src = real decompiled += 1 end
		end
		if src then
		elseif OPTIONS.Decompile then
			local fn = decompile or exists({ "decompile", "Decompile" }, "function")
			if not fn then
				decompileFails["decompile is missing"] = (decompileFails["decompile is missing"] or 0) + 1
			else
				local ok, out = pcall(fn, obj)
				if ok and type(out) == "string" and out ~= "" then
					src = out
					decompiled += 1
				else
					local why = ok and (type(out) == "string" and "returned an empty string" or ("returned " .. typeof(out))) or tostring(out):sub(1, 120)
					decompileFails[why] = (decompileFails[why] or 0) + 1
				end
			end
		end
		src = src or "-- kUSI: couldn't decompile this script"
		if OPTIONS.SaveBytecode and getscriptbytecode then
			local ok, bc = pcall(getscriptbytecode, obj)
			if ok and type(bc) == "string" and bc ~= "" then src ..= "\n\n--[[ bytecode (base64)\n" .. base64(bc) .. "\n]]" end
		end
		return src
	end

	------------------------------------------------ pass 1: referents
	local refs, count = {}, 0
	local refIndex = {} -- binary referents: 0, 1, 2, ... in the order instances were found
	local playerChars = {}
	if OPTIONS.RemovePlayerCharacters then
		for _, plr in Players:GetPlayers() do if plr.Character then playerChars[plr.Character] = true end end
	end
	local skipReasons = {}
	local function skipped(reason, className)
		local key = reason .. " (" .. tostring(className) .. ")"
		skipReasons[key] = (skipReasons[key] or 0) + 1
		return false
	end
	local function include(obj, isRoot)
		if ignore[obj] then return skipped("IgnoreList", "?") end
		if playerChars[obj] then return skipped("player character", "Model") end
		local okC, className = pcall(function() return obj.ClassName end)
		if not okC then return skipped("ClassName unreadable", "?") end
		if ignoreClass[className] then return skipped("IgnoreList", className) end
		if obj:IsA("Players") and not OPTIONS.SavePlayers then return skipped("Players not saved", className) end
		if obj:IsA("Terrain") then
			if OPTIONS.SaveTerrain == true then return true end
			return skipped("SaveTerrain off", className)
		end
		if not isRoot then
			if obj:IsA("Camera") and obj == workspace.CurrentCamera then return true end
			if not OPTIONS.SaveNonCreatable and not isCreatable(className) and not obj:IsA("LuaSourceContainer") then
				return skipped(classes[className] and "not creatable" or "not in the API dump", className)
			end
		end
		if OPTIONS.IgnoreNotArchivable then
			local okA, arch = pcall(function() return obj.Archivable end)
			if okA and arch == false then return skipped("Archivable = false", className) end
		end
		return true
	end
	local function collect(obj, isRoot)
		if refs[obj] or not include(obj, isRoot) then return end
		refs[obj] = "RBX" .. HttpService:GenerateGUID(false):gsub("-", "")
		refIndex[obj] = count
		count += 1
		if count % 1000 == 0 then status(("found %d instances"):format(count)) task.wait() end
		for _, child in obj:GetChildren() do collect(child, false) end
	end

	-- game → its children (by mode); anything else → that instance
	local roots = {}
	if isPlace then
		if OPTIONS.mode == "full" then
			for _, child in game:GetChildren() do table.insert(roots, child) end
		else
			for _, s in PLACE_SERVICES do
				local ok, svc = pcall(game.FindService, game, s)
				if ok and svc then table.insert(roots, svc) end
			end
			-- server-only services: saved whenever this side can actually see into them
			-- (server / command bar / no executor). On a client they're empty, so they're skipped.
			for _, s in { "ServerStorage", "ServerScriptService" } do
				local ok, svc = pcall(game.FindService, game, s)
				if ok and svc then
					local okC, kids = pcall(svc.GetChildren, svc)
					if okC and #kids > 0 then table.insert(roots, svc) end
				end
			end
		end
	else
		table.insert(roots, target)
	end
	for _, v in OPTIONS.ExtraInstances do table.insert(roots, v) end
	for _, r in roots do collect(r, true) end

	local extraFolders = {}
	-- IsolateLocalPlayer: PlayerGui / Backpack / PlayerScripts in their own folder
	if isPlace and OPTIONS.IsolateLocalPlayer and Players.LocalPlayer then
		local list = {}
		for _, name in { "PlayerGui", "Backpack", "PlayerScripts" } do
			local f = Players.LocalPlayer:FindFirstChild(name)
			if f then for _, child in f:GetChildren() do collect(child, false) if refs[child] then table.insert(list, child) end end end
		end
		table.insert(extraFolders, { name = "LocalPlayer", items = list })
	end
	if isPlace and OPTIONS.NilInstances then
		local list = {}
		local ok, nils = pcall(getnilinstances)
		for _, obj in ok and nils or {} do
			if not refs[obj] then collect(obj, false) if refs[obj] then table.insert(list, obj) end end
		end
		table.insert(extraFolders, { name = "Nil Instances", items = list })
	end

	------------------------------------------------ unions nobody can read
	local unionShapes = {} -- union → { mesh = SolidMeshHolder bytes, offCentered = bool }
	local unionNote
	do
		local wanted = OPTIONS.SaveUnions
		if type(wanted) == "string" then
			wanted = wanted:lower()
			if wanted == "true" then wanted = true elseif wanted == "false" then wanted = false end
		end
		if wanted == nil then wanted = OPTIONS.ShowStatus and "ask" or false end
		local SHAPE = {
			{ name = "SolidMeshHolder", vt = "NetAssetRef", hidden = true }, { name = "AssetId", vt = "ContentId", hidden = true },
			{ name = "MeshData2", vt = "SharedString", hidden = true }, { name = "MeshData", vt = "BinaryString", hidden = true },
		}
		local unions = {}
		if not scriptsOnly then
			for obj in refs do
				if obj:IsA("PartOperation") then
					local readable = false
					for _, p in SHAPE do
						local ok, v = read(obj, p)
						if ok and type(v) == "string" and v ~= "" then readable = true break end
					end
					if not readable then table.insert(unions, obj) end
				end
			end
			table.sort(unions, function(a, b) return refIndex[a] < refIndex[b] end)
		end
		if #unions > 0 and wanted == "ask" then
			status("waiting for an answer about unions")
			local asked = os.clock()
			local okA, answer = pcall(askUnions)
			if not okA then warn("[kUSI] couldn't ask about unions: " .. tostring(answer)) end
			wanted = okA and answer
			START += os.clock() - asked
			if wanted == nil or not okA then
				unionNote = ("%d unions saved as boxes: there was nobody to ask. SaveUnions = true scans them without asking"):format(#unions)
			end
		end
		if #unions > 0 and wanted then
			-- an executor can bring its own scan(union, settings, game), for when kUSI itself runs in a slow Luau VM
			local scan = exists("__kusi_scanunion", "function", UnionScan.scan)
			local known = {} -- the same union placed many times is only scanned once
			local scans, saved, gaps, why = 0, 0, 0, {}
			for i, union in unions do
				status(("scanning union %d / %d"):format(i, #unions))
				local ok, problem = pcall(function()
					local size, center = union.Size, union.CenterOfMass
					local mesh = union.MeshSize
					local key = ("%.3f %.3f %.3f %d %.3f %.3f %.3f"):format(mesh.X, mesh.Y, mesh.Z, union.TriangleCount,
						math.abs(center.X / size.X), math.abs(center.Y / size.Y), math.abs(center.Z / size.Z))
					known[key] = known[key] or {}
					local result
					for _, other in known[key] do
						if UnionScan.sameShape(union, other, game) then result = other break end
					end
					if not result then
						result = scan(union, { TimeLimit = OPTIONS.UnionTimeLimit }, game)
						scans += 1
						if result.Marks then table.insert(known[key], result) end
					end
					local bytes, offCentered = UnionScan.meshFor(union, result)
					unionShapes[union] = { mesh = bytes, offCentered = offCentered }
					if not result.Closed then gaps += 1 end
				end)
				if ok then saved += 1 else why[tostring(problem)] = (why[tostring(problem)] or 0) + 1 end
				task.wait()
			end
			unionNote = ("unions: %d of %d rebuilt from %d scans%s"):format(saved, #unions, scans,
				gaps > 0 and (", %d with small gaps filled in (those can still open as boxes)"):format(gaps) or "")
			-- their collision is a box until Studio works it out again, only the command bar can do that
			if saved > 0 then
				unionNote ..= "\n[kUSI] scanned unions collide as boxes at first. In Studio, select them and set CollisionFidelity to Default, or paste this in the command bar: "
					.. UNION_FIX
			end
			for problem, n in why do warn(("[kUSI] union scan failed ×%d: %s"):format(n, problem)) end
		elseif #unions > 0 and not unionNote then
			unionNote = ("%d unions saved as boxes (SaveUnions = true scans their shape)"):format(#unions)
		end
	end

	------------------------------------------------ pass 2: write
	local skipped = {}
	local leftOut = {}
	local currentObj
	local quiet = false -- reading a class's defaults for the binary writer: nothing counts as left out
	local function skip(vt)
		if quiet then return nil end
		skipped[vt] = (skipped[vt] or 0) + 1
		return nil
	end
	local xmlShared, xmlSharedAt = {}, {} -- shared strings of the XML file, listed at its end
	local encode
	do
		local OPTIONS_ENCODE = nil
		
		encode = function(p, v)
			local name, vt = p.name, p.vt
			if p.cat == "Enum" then
				if typeof(v) ~= "EnumItem" then return skip(vt) end
				return T("token", name, int(v.Value))
			elseif p.cat == "Class" then
				local r = typeof(v) == "Instance" and refs[v] or nil
				return T("Ref", name, r or "null")
			end
			local t = typeof(v)
			if vt == "bool" then return T("bool", name, v and "true" or "false") end
			if vt == "int" or vt == "int64" then
				if type(v) ~= "number" then return skip(vt) end
				return T(vt, name, int(v))
			end
			if vt == "float" or vt == "double" then
				if type(v) ~= "number" then return skip(vt) end
				return T(vt, name, num(v))
			end
			if vt == "string" then
				if type(v) ~= "string" then return skip(vt) end
				return T("string", name, esc(v))
			end
			if vt == "ProtectedString" then return T("ProtectedString", name, cdata(v)) end
			if vt == "BinaryString" then
				if type(v) ~= "string" then return skip(vt) end
				return T("BinaryString", name, base64(v))
			end
			if vt == "SharedString" or vt == "NetAssetRef" then
				if type(v) ~= "string" then return skip(vt) end
				local key = xmlSharedAt[v]
				if not key then
					key = base64(RBXM.md5(v))
					xmlSharedAt[v] = key
					table.insert(xmlShared, v)
				end
				return T(vt, name, key)
			end
			if vt == "ContentId" then
				if type(v) ~= "string" then return skip(vt) end
				return T("Content", name, v == "" and "<null></null>" or "<url>" .. esc(v) .. "</url>")
			end
			if vt == "Content" then
				if t == "string" then return T("Content", name, v == "" and "<null></null>" or "<uri>" .. esc(v) .. "</uri>") end
				if t ~= "Content" then return skip(vt) end
				local okU, uri = pcall(function() return v.Uri end)
				if okU and type(uri) == "string" and uri ~= "" then return T("Content", name, "<uri>" .. esc(uri) .. "</uri>") end
				local okO, o = pcall(function() return v.Object end)
				if okO and typeof(o) == "Instance" and refs[o] then return T("Content", name, "<Ref>" .. refs[o] .. "</Ref>") end
				return T("Content", name, "<null></null>")
			end
			if vt == "Vector3" and t == "Vector3" then return T("Vector3", name, ("<X>%s</X><Y>%s</Y><Z>%s</Z>"):format(num(v.X), num(v.Y), num(v.Z))) end
			if vt == "Vector2" and t == "Vector2" then return T("Vector2", name, ("<X>%s</X><Y>%s</Y>"):format(num(v.X), num(v.Y))) end
			if vt == "Vector3int16" and t == "Vector3int16" then return T("Vector3int16", name, ("<X>%d</X><Y>%d</Y><Z>%d</Z>"):format(v.X, v.Y, v.Z)) end
			if vt == "Vector2int16" and t == "Vector2int16" then return T("Vector2int16", name, ("<X>%d</X><Y>%d</Y>"):format(v.X, v.Y)) end
			if (vt == "CFrame" or vt == "OptionalCoordinateFrame") then
				if t ~= "CFrame" then return skip(vt) end
				local c = { v:GetComponents() }
				for i, x in c do c[i] = num(x) end
				local body = ("<X>%s</X><Y>%s</Y><Z>%s</Z><R00>%s</R00><R01>%s</R01><R02>%s</R02><R10>%s</R10><R11>%s</R11><R12>%s</R12><R20>%s</R20><R21>%s</R21><R22>%s</R22>"):format(table.unpack(c))
				if vt == "OptionalCoordinateFrame" then return T("OptionalCoordinateFrame", name, "<CFrame>" .. body .. "</CFrame>") end
				return T("CoordinateFrame", name, body)
			end
			if vt == "Color3uint8" and t == "Color3" then
				local r, gg, b = math.clamp(math.floor(v.R * 255 + 0.5), 0, 255), math.clamp(math.floor(v.G * 255 + 0.5), 0, 255), math.clamp(math.floor(v.B * 255 + 0.5), 0, 255)
				return T("Color3uint8", name, string.format("%d", 0xFF000000 + r * 0x10000 + gg * 0x100 + b))
			end
			if vt == "Color3" and t == "Color3" then return T("Color3", name, ("<R>%s</R><G>%s</G><B>%s</B>"):format(num(v.R), num(v.G), num(v.B))) end
			if vt == "BrickColor" and t == "BrickColor" then return T("int", name, int(v.Number)) end
			if vt == "UDim" and t == "UDim" then return T("UDim", name, ("<S>%s</S><O>%d</O>"):format(num(v.Scale), v.Offset)) end
			if vt == "UDim2" and t == "UDim2" then return T("UDim2", name, ("<XS>%s</XS><XO>%d</XO><YS>%s</YS><YO>%d</YO>"):format(num(v.X.Scale), v.X.Offset, num(v.Y.Scale), v.Y.Offset)) end
			if vt == "NumberRange" and t == "NumberRange" then return T("NumberRange", name, num(v.Min) .. " " .. num(v.Max) .. " ") end
			if vt == "NumberSequence" and t == "NumberSequence" then
				local out = {}
				for _, k in v.Keypoints do table.insert(out, num(k.Time) .. " " .. num(k.Value) .. " " .. num(k.Envelope) .. " ") end
				return T("NumberSequence", name, table.concat(out))
			end
			if vt == "ColorSequence" and t == "ColorSequence" then
				local out = {}
				for _, k in v.Keypoints do table.insert(out, ("%s %s %s %s 0 "):format(num(k.Time), num(k.Value.R), num(k.Value.G), num(k.Value.B))) end
				return T("ColorSequence", name, table.concat(out))
			end
			if vt == "Rect" and t == "Rect" then
				return T("Rect2D", name, ("<min><X>%s</X><Y>%s</Y></min><max><X>%s</X><Y>%s</Y></max>"):format(num(v.Min.X), num(v.Min.Y), num(v.Max.X), num(v.Max.Y)))
			end
			if vt == "Faces" and t == "Faces" then
				local bits = 0
				for i, f in { "Right", "Top", "Back", "Left", "Bottom", "Front" } do if v[f] then bits += 2 ^ (i - 1) end end
				return T("Faces", name, "<faces>" .. bits .. "</faces>")
			end
			if vt == "Axes" and t == "Axes" then return T("Axes", name, "<axes>" .. ((v.X and 1 or 0) + (v.Y and 2 or 0) + (v.Z and 4 or 0)) .. "</axes>") end
			if vt == "PhysicalProperties" then
				if t ~= "PhysicalProperties" then return skip(vt) end
				local okA, aa = pcall(function() return v.AcousticAbsorption end)
				return T("PhysicalProperties", name, ("<CustomPhysics>true</CustomPhysics><Density>%s</Density><Friction>%s</Friction><Elasticity>%s</Elasticity><FrictionWeight>%s</FrictionWeight><ElasticityWeight>%s</ElasticityWeight>%s")
					:format(num(v.Density), num(v.Friction), num(v.Elasticity), num(v.FrictionWeight), num(v.ElasticityWeight),
						okA and type(aa) == "number" and ("<AcousticAbsorption>" .. num(aa) .. "</AcousticAbsorption>") or ""))
			end
			if vt == "Font" and t == "Font" then
				return T("Font", name, ("<Family><url>%s</url></Family><Weight>%d</Weight><Style>%s</Style>"):format(esc(v.Family), v.Weight.Value, v.Style.Name))
			end
			return skip(vt)
		end
		
	end

	-- binary twin of encode: (type id, plain value) for RBXM.build, nil when the value can't be stored
	local function encodeBin(p, v)
		local vt = p.vt
		if p.cat == "Enum" then
			if typeof(v) ~= "EnumItem" then return skip(vt) end
			return 0x12, v.Value
		elseif p.cat == "Class" then
			return 0x13, typeof(v) == "Instance" and refIndex[v] or -1
		end
		local t = typeof(v)
		if vt == "bool" then return 0x02, v and true or false end
		if vt == "int" or vt == "int64" then
			if type(v) ~= "number" then return skip(vt) end
			return vt == "int" and 0x03 or 0x1B, math.floor(v + 0.5)
		end
		if vt == "float" or vt == "double" then
			if type(v) ~= "number" then return skip(vt) end
			return vt == "float" and 0x04 or 0x05, v
		end
		if vt == "string" or vt == "ProtectedString" or vt == "BinaryString" or vt == "ContentId" then
			-- raw bytes: binary files need no text cleaning
			if type(v) ~= "string" then return skip(vt) end
			return 0x01, v
		end
		-- NetAssetRef (a union's mesh, SolidMeshHolder) is stored the same way
		if vt == "SharedString" or vt == "NetAssetRef" then
			if type(v) ~= "string" then return skip(vt) end
			return 0x1C, v
		end
		if vt == "Content" then
			if t == "string" then return 0x22, v == "" and { 0 } or { 1, v } end
			if t ~= "Content" then return skip(vt) end
			local okU, uri = pcall(function() return v.Uri end)
			if okU and type(uri) == "string" and uri ~= "" then return 0x22, { 1, uri } end
			-- Content.fromObject (EditableImage etc.) only lives in memory: saved as empty
			return 0x22, { 0 }
		end
		if vt == "Vector3" and t == "Vector3" then return 0x0E, { v.X, v.Y, v.Z } end
		if vt == "Vector2" and t == "Vector2" then return 0x0D, { v.X, v.Y } end
		if vt == "Vector3int16" and t == "Vector3int16" then return 0x14, { v.X, v.Y, v.Z } end
		if vt == "CFrame" or vt == "OptionalCoordinateFrame" then
			if vt == "OptionalCoordinateFrame" and v == nil then return 0x1E, false end
			if t ~= "CFrame" then return skip(vt) end
			return vt == "CFrame" and 0x10 or 0x1E, { v:GetComponents() }
		end
		if vt == "Color3uint8" and t == "Color3" then
			return 0x1A, { math.clamp(math.floor(v.R * 255 + 0.5), 0, 255), math.clamp(math.floor(v.G * 255 + 0.5), 0, 255), math.clamp(math.floor(v.B * 255 + 0.5), 0, 255) }
		end
		if vt == "Color3" and t == "Color3" then return 0x0C, { v.R, v.G, v.B } end
		if vt == "BrickColor" and t == "BrickColor" then return 0x0B, v.Number end
		if vt == "UDim" and t == "UDim" then return 0x06, { v.Scale, v.Offset } end
		if vt == "UDim2" and t == "UDim2" then return 0x07, { v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset } end
		if vt == "NumberRange" and t == "NumberRange" then return 0x17, { v.Min, v.Max } end
		if vt == "NumberSequence" and t == "NumberSequence" then
			local rows = {}
			for _, k in v.Keypoints do table.insert(rows, { k.Time, k.Value, k.Envelope }) end
			return 0x15, rows
		end
		if vt == "ColorSequence" and t == "ColorSequence" then
			local rows = {}
			for _, k in v.Keypoints do table.insert(rows, { k.Time, k.Value.R, k.Value.G, k.Value.B }) end
			return 0x16, rows
		end
		if vt == "Rect" and t == "Rect" then return 0x18, { v.Min.X, v.Min.Y, v.Max.X, v.Max.Y } end
		if vt == "Faces" and t == "Faces" then
			local bits = 0
			for i, f in { "Right", "Top", "Back", "Left", "Bottom", "Front" } do if v[f] then bits += 2 ^ (i - 1) end end
			return 0x09, bits
		end
		if vt == "Axes" and t == "Axes" then return 0x0A, (v.X and 1 or 0) + (v.Y and 2 or 0) + (v.Z and 4 or 0) end
		if vt == "Ray" and t == "Ray" then
			return 0x08, { v.Origin.X, v.Origin.Y, v.Origin.Z, v.Direction.X, v.Direction.Y, v.Direction.Z }
		end
		if vt == "PhysicalProperties" then
			if v == nil then return 0x19, false end
			if t ~= "PhysicalProperties" then return skip(vt) end
			local okA, aa = pcall(function() return v.AcousticAbsorption end)
			return 0x19, { v.Density, v.Friction, v.Elasticity, v.FrictionWeight, v.ElasticityWeight, okA and type(aa) == "number" and aa or nil }
		end
		if vt == "Font" and t == "Font" then return 0x20, { v.Family, v.Weight.Value, v.Style.Value } end
		return skip(vt)
	end
	-- binary columns need a value for every instance of a class: when one instance has no value,
	-- the class's real default is read from a fresh instance (else RBXM's zero value is used)
	local probes = {}
	local function binDefault(className, _, typeId, p)
		if not p then return nil end
		local probe = probes[className]
		if probe == nil then
			local ok, inst = pcall(Instance.new, className)
			probe = ok and inst or false
			probes[className] = probe
		end
		if not probe then return nil end
		quiet = true
		local value
		local okR, has, v = pcall(read, probe, p)
		if okR and has then
			local okE, id, enc = pcall(encodeBin, p, v)
			if okE and id == typeId then value = enc end
		end
		quiet = false
		return value
	end

	local out = BINARY and {} or { '<roblox xmlns:xmime="http://www.w3.org/2005/05/xmlmime" version="4">', "<External>null</External><External>nil</External>" }
	local written, props = 0, 0

	------------------------------------------------ terrain
	-- MaterialColors: 6 zero bytes, then RGB for each terrain material in this order
	local TERRAIN_MATERIALS = { "Grass", "Slate", "Concrete", "Brick", "Sand", "WoodPlanks", "Rock", "Glacier", "Snow",
		"Sandstone", "Mud", "Basalt", "Ground", "CrackedLava", "Asphalt", "Cobblestone", "Ice", "LeafyGrass", "Salt",
		"Limestone", "Pavement" }
	local function materialColorsBlob(terrain)
		-- only from the real colors: if any can't be read, MaterialColors is left out
		local parts = { string.rep("\0", 6) }
		for _, name in TERRAIN_MATERIALS do
			local ok, c = pcall(terrain.GetMaterialColor, terrain, Enum.Material[name])
			if not ok or typeof(c) ~= "Color3" then return nil end
			table.insert(parts, string.char(math.clamp(math.floor(c.R * 255 + 0.5), 0, 255), math.clamp(math.floor(c.G * 255 + 0.5), 0, 255), math.clamp(math.floor(c.B * 255 + 0.5), 0, 255)))
		end
		return table.concat(parts)
	end
	local terrainGridIsReal = false
	local extraChildren = {} -- service class → kUSI's own items written inside it
	local function readTerrainBlob(terrain, name)
		if not gethiddenproperty then return nil end
		local ok, v = pcall(gethiddenproperty, terrain, name)
		if ok and type(v) == "string" and #v > 0 then return v end
		return nil
	end

	-- backup: read the voxels in 64-stud chunks, keep the non-empty ones, run-length encoded
	-- backup: find every loaded bit of terrain, then read it in 64-stud chunks
	local function captureVoxels(terrain)
		local CHUNK, RES = 64, 4
		local TOP, BOTTOM = OPTIONS.TerrainMaxY, OPTIONS.TerrainMinY
		local LIMIT = 16384 -- terrain can't go past this on X/Z
		local frameStart = os.clock()
		local function breathe(text)
			if os.clock() - frameStart > 0.008 then
				status(text)
				task.wait()
				frameStart = os.clock()
			end
		end

		-- rays that only count terrain (parts in the way are stepped through)
		local params = RaycastParams.new()
		params.IgnoreWater = false
		local function terrainHit(origin, dir)
			for _ = 1, 24 do
				local hit = workspace:Raycast(origin, dir, params)
				if not hit then return nil end
				local okT, isTerrain = pcall(function() return hit.Instance:IsA("Terrain") end)
				if okT and isTerrain then return hit end
				local travelled = (hit.Position - origin).Magnitude + 0.05
				origin = hit.Position + dir.Unit * 0.05
				dir = dir.Unit * (dir.Magnitude - travelled)
				if dir.Magnitude <= 0.1 then return nil end
			end
			return nil
		end

		-- probe one 64-stud column: its terrain top and bottom (nil = no terrain)
		local probed, columns = {}, {}
		local function probe(cx, cz)
			local key = cx .. "," .. cz
			if probed[key] ~= nil then return probed[key] end
			local top, bottom
			for ox = 8, CHUNK, 16 do
				for oz = 8, CHUNK, 16 do
					local down = terrainHit(Vector3.new(cx + ox, TOP, cz + oz), Vector3.new(0, BOTTOM - TOP, 0))
					if down then
						if not top or down.Position.Y > top then top = down.Position.Y end
						local up = terrainHit(Vector3.new(cx + ox, BOTTOM, cz + oz), Vector3.new(0, TOP - BOTTOM, 0))
						local b = up and up.Position.Y or BOTTOM
						if not bottom or b < bottom then bottom = b end
					end
				end
			end
			local found = top ~= nil
			probed[key] = found
			if found then table.insert(columns, { cx = cx, cz = cz, top = top, bottom = bottom }) end
			breathe(("finding terrain (%d columns)"):format(#columns))
			return found
		end

		-- seeds: a sparse grid over the whole world (catches far-away islands), plus the area
		-- around the origin and the camera
		local queue = {}
		local function seed(cx, cz)
			cx, cz = cx - cx % CHUNK, cz - cz % CHUNK
			if probe(cx, cz) then table.insert(queue, { cx, cz }) end
		end
		for x = -LIMIT, LIMIT - 1, 512 do
			for z = -LIMIT, LIMIT - 1, 512 do
				-- one ray per sparse cell, then probe the column it lands in
				local hit = terrainHit(Vector3.new(x + 256, TOP, z + 256), Vector3.new(0, BOTTOM - TOP, 0))
				if hit then seed(math.floor(hit.Position.X), math.floor(hit.Position.Z)) end
				breathe("finding terrain")
			end
		end
		local centers = { Vector3.zero }
		local cam = workspace.CurrentCamera
		if cam then table.insert(centers, cam.CFrame.Position) end
		for _, c in centers do
			for dx = -512, 511, CHUNK do
				for dz = -512, 511, CHUNK do seed(math.floor(c.X) + dx, math.floor(c.Z) + dz) end
			end
		end
		-- flood outward: every column with terrain probes its 8 neighbours, until the edges are empty
		while #queue > 0 do
			local cell = table.remove(queue)
			for dx = -CHUNK, CHUNK, CHUNK do
				for dz = -CHUNK, CHUNK, CHUNK do
					local nx, nz = cell[1] + dx, cell[2] + dz
					if math.abs(nx) < LIMIT and math.abs(nz) < LIMIT and probed[nx .. "," .. nz] == nil then
						if probe(nx, nz) then table.insert(queue, { nx, nz }) end
					end
				end
			end
		end

		-- read the voxels, run-length encoded straight into a buffer
		local out = buffer.create(1024)
		local cursor = 4
		local function ensure(n)
			local need = cursor + n
			local size = buffer.len(out)
			if need <= size then return end
			while size < need do size *= 2 end
			local bigger = buffer.create(size)
			buffer.copy(bigger, 0, out, 0, cursor)
			out = bigger
		end
		local chunkCount, cells, fails, lastErr = 0, 0, 0, nil
		local total, done = 0, 0
		for _, col in columns do total += math.floor((col.top - col.bottom) / CHUNK) + 2 end

		for _, col in columns do
			local y0 = math.floor(col.bottom / CHUNK) * CHUNK - CHUNK
			local y1 = math.floor(col.top / CHUNK) * CHUNK + CHUNK
			for cy = y0, y1 - 1, CHUNK do
				done += 1
				breathe(("saving terrain %d%%"):format(math.floor(math.min(done / total, 1) * 100)))
				local region = Region3.new(Vector3.new(col.cx, cy, col.cz), Vector3.new(col.cx + CHUNK, cy + CHUNK, col.cz + CHUNK)):ExpandToGrid(RES)
				local ok, mats, occs = pcall(function() return terrain:ReadVoxels(region, RES) end)
				if not ok then
					fails += 1
					lastErr = mats
					continue
				end
				local size = mats.Size
				-- header now, body length patched in after
				ensure(19)
				local headerAt = cursor
				buffer.writei32(out, cursor, col.cx)
				buffer.writei32(out, cursor + 4, cy)
				buffer.writei32(out, cursor + 8, col.cz)
				buffer.writeu8(out, cursor + 12, size.X)
				buffer.writeu8(out, cursor + 13, size.Y)
				buffer.writeu8(out, cursor + 14, size.Z)
				cursor += 19
				local bodyStart = cursor
				local any = false
				local lastM, lastO, run = -1, -1, 0
				local function flush()
					if run == 0 then return end
					ensure(5)
					buffer.writeu16(out, cursor, lastM)
					buffer.writeu8(out, cursor + 2, lastO)
					buffer.writeu16(out, cursor + 3, run)
					cursor += 5
				end
				for x = 1, size.X do
					local mx, ox = mats[x], occs[x]
					for y = 1, size.Y do
						local my, oy = mx[y], ox[y]
						for z = 1, size.Z do
							local m = my[z]
							local o = math.floor(oy[z] * 255 + 0.5)
							if m == Enum.Material.Air then o = 0 end
							local mv = 0
							if o > 0 then
								any = true
								cells += 1
								mv = m.Value
							end
							if mv == lastM and o == lastO and run < 65535 then
								run += 1
							else
								flush()
								lastM, lastO, run = mv, o, 1
							end
						end
					end
				end
				flush()
				if any then
					buffer.writeu32(out, headerAt + 15, cursor - bodyStart)
					chunkCount += 1
				else
					cursor = headerAt -- all air: drop the chunk
				end
			end
		end
		buffer.writeu32(out, 0, chunkCount)
		if fails > 0 then warn(("[kUSI] ReadVoxels failed on %d chunks: %s"):format(fails, tostring(lastErr))) end
		return buffer.readstring(out, 0, cursor), chunkCount, cells
	end
	local REBUILD_SOURCE = [==[
-- kUSI terrain backup. Rebuild it from the command bar:
--     require(game.ReplicatedStorage.kUSI_Terrain)()
local DATA = [=[__KUSI_DATA__]=]

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function decode(s)
	local map = {}
	for i = 1, 64 do map[B64:byte(i)] = i - 1 end
	local out, bits, n = buffer.create(#s * 3 // 4 + 3), 0, 0
	local len, acc = 0, 0
	for i = 1, #s do
		local v = map[s:byte(i)]
		if v then
			acc = acc * 64 + v
			bits += 6
			if bits >= 8 then
				bits -= 8
				local byte = acc // (2 ^ bits)
				acc -= byte * (2 ^ bits)
				buffer.writeu8(out, len, byte)
				len += 1
			end
		end
	end
	return buffer.readstring(out, 0, len)
end

return function()
	local data = decode(DATA)
	local terrain = workspace.Terrain
	local materials = {}
	for _, m in Enum.Material:GetEnumItems() do materials[m.Value] = m end
	local count, pos = string.unpack("<I4", data, 1)
	for c = 1, count do
		local cx, cy, cz, sx, sy, sz, bodyLen
		cx, cy, cz, sx, sy, sz, bodyLen, pos = string.unpack("<iiiBBBI4", data, pos)
		local stop = pos + bodyLen
		local mats, occs = {}, {}
		for x = 1, sx do
			mats[x], occs[x] = {}, {}
			for y = 1, sy do mats[x][y], occs[x][y] = {}, {} end
		end
		local x, y, z = 1, 1, 1
		while pos < stop do
			local mv, o, run
			mv, o, run, pos = string.unpack("<I2BI2", data, pos)
			local m = o > 0 and materials[mv] or Enum.Material.Air
			for _ = 1, run do
				mats[x][y][z], occs[x][y][z] = m, o / 255
				z += 1
				if z > sz then z = 1 y += 1 if y > sy then y = 1 x += 1 end end
			end
		end
		local region = Region3.new(Vector3.new(cx, cy, cz), Vector3.new(cx + sx * 4, cy + sy * 4, cz + sz * 4)):ExpandToGrid(4)
		terrain:WriteVoxels(region, 4, mats, occs)
		if c % 32 == 0 then task.wait() end
	end
	print(("[kUSI] terrain rebuilt: %d chunks"):format(count))
end
]==]

	-- every value one instance saves, in order, as { p, v, track }: the XML and binary writers share it
	local BLOB = {}
	local function blobProp(name)
		BLOB[name] = BLOB[name] or { name = name, vt = "BinaryString", cat = "Primitive" }
		return BLOB[name]
	end
	local function gather(obj)
		local list = {}
		local isScript = obj:IsA("LuaSourceContainer")
		local isTerrain = obj:IsA("Terrain")
		local shape = unionShapes[obj]
		if isTerrain then
			-- the real voxel data when the executor can read it (like other executors' savers)
			local grid = readTerrainBlob(obj, "SmoothGrid")
			if grid then
				terrainGridIsReal = true
				table.insert(list, { p = blobProp("SmoothGrid"), v = grid })
				local physics = readTerrainBlob(obj, "PhysicsGrid")
				if physics then table.insert(list, { p = blobProp("PhysicsGrid"), v = physics }) end
			end
			local colors = readTerrainBlob(obj, "MaterialColors") or materialColorsBlob(obj)
			if colors then table.insert(list, { p = blobProp("MaterialColors"), v = colors }) end
		end
		local writtenNames = {}
		for _, p in propsOf(obj.ClassName) do
			if ignoreProp[p.name] then continue end
			writtenNames[p.name] = true
			if isTerrain and (p.name == "SmoothGrid" or p.name == "PhysicsGrid" or p.name == "MaterialColors") then continue end
			if scriptsOnly and not isScript and p.name ~= "Name" then continue end
			local ok, v
			if p.name == "Source" and isScript then ok, v = true, scriptSource(obj)
			elseif shape and p.name == "SolidMeshHolder" then ok, v = true, shape.mesh
			elseif shape and p.name == "OffCentered" then ok, v = true, shape.offCentered
			elseif p.vt == "BinaryString" then
				-- binary-only data: rebuilt from its methods when we know how, else read as usual
				local blob = hiddenBinary(obj, obj.ClassName, p.name)
				if blob then ok, v = true, blob else ok, v = read(obj, p) end
			else ok, v = read(obj, p) end
			if ok then table.insert(list, { p = p, v = v, track = true }) end
		end
		-- hidden properties the executor knows that this class's dump list doesn't have
		if gethiddenproperties then
			local okH, extra = pcall(gethiddenproperties, obj)
			if okH and type(extra) == "table" then
				local all = allMembersOf(obj.ClassName)
				for name, value in extra do
					local m = all[name]
					if m and not writtenNames[name] and not ignoreProp[name] then
						table.insert(list, { p = m, v = value })
					end
				end
			end
		end
		local tags = CollectionService:GetTags(obj)
		if #tags > 0 then table.insert(list, { p = blobProp("Tags"), v = table.concat(tags, "\0") }) end
		local okAt, attrs = pcall(attributesBlob, obj)
		if okAt and attrs then table.insert(list, { p = blobProp("AttributesSerialize"), v = attrs }) end
		return list
	end
	local function noteLeftOut(obj, e, okE)
		if not okE then skip(e.p.vt .. "!") end
		local key = obj.ClassName .. "." .. e.p.name
		local entry = leftOut[key]
		if not entry then entry = { n = 0, want = e.p.vt, got = typeof(e.v) } leftOut[key] = entry end
		entry.n += 1
	end
	local function progress()
		written += 1
		if written % OPTIONS.YieldEvery == 0 then
			status(("saving %d / %d"):format(written, count))
			task.wait()
		end
	end

	-- binary: every instance becomes a node; RBXM.build turns them into chunks at the end
	local nodes = {}
	local nextRef = count -- kUSI's own items (folders, README, terrain module) come after the real ones
	local function newNode(className, parentRef, ref, service)
		local node = { class = className, ref = ref, parent = parentRef, props = {}, service = service }
		table.insert(nodes, node)
		return node
	end
	local function putBin(node, p, v)
		local okE, id, val = pcall(encodeBin, p, v)
		if okE and id then
			if not node.props[p.name] then props += 1 end
			node.props[p.name] = { id = id, value = val, p = p }
			return true
		end
		return false, okE
	end

	-- kUSI's own items (folders, README, terrain module, a stand-in service):
	-- { className, props = { { name, valueType, value } }, children = { instances }, items = { more of these }, service }
	local writeSpec
	local function write(obj, parentRef)
		local ref = refs[obj]
		if not ref then return end
		progress()
		if BINARY then
			local node = newNode(obj.ClassName, parentRef or -1, refIndex[obj], isPlace and parentRef == nil and isService(obj.ClassName))
			for _, e in gather(obj) do
				local ok, okE = putBin(node, e.p, e.v)
				if not ok and e.track then noteLeftOut(obj, e, okE) end
			end
			for _, child in obj:GetChildren() do write(child, node.ref) end
			if obj.Parent == game then
				for _, extra in extraChildren[obj.ClassName] or {} do writeSpec(extra, node.ref) end
				extraChildren[obj.ClassName] = nil
			end
			return
		end
		table.insert(out, ('<Item class="%s" referent="%s"><Properties>'):format(obj.ClassName, ref))
		for _, e in gather(obj) do
			local okE, enc = pcall(encode, e.p, e.v)
			if okE and enc then table.insert(out, enc) props += 1
			elseif e.track then noteLeftOut(obj, e, okE) end
		end
		table.insert(out, "</Properties>")
		for _, child in obj:GetChildren() do write(child) end
		-- keyed by class: a service can come back as a different reference than the one we looked up
		if obj.Parent == game then
			for _, extra in extraChildren[obj.ClassName] or {} do writeSpec(extra) end
			extraChildren[obj.ClassName] = nil
		end
		table.insert(out, "</Item>")
	end
	writeSpec = function(spec, parentRef)
		if BINARY then
			local ref = nextRef
			nextRef += 1
			local node = newNode(spec.className, parentRef or -1, ref, spec.service == true and isPlace and parentRef == nil)
			for _, pr in spec.props or {} do putBin(node, { name = pr[1], vt = pr[2], cat = "Primitive" }, pr[3]) end
			for _, obj in spec.children or {} do write(obj, ref) end
			for _, item in spec.items or {} do writeSpec(item, ref) end
			return
		end
		table.insert(out, ('<Item class="%s" referent="RBX%s"><Properties>'):format(spec.className, HttpService:GenerateGUID(false):gsub("-", "")))
		for _, pr in spec.props or {} do
			local okE, enc = pcall(encode, { name = pr[1], vt = pr[2], cat = "Primitive" }, pr[3])
			if okE and enc then table.insert(out, enc) end
		end
		table.insert(out, "</Properties>")
		for _, obj in spec.children or {} do write(obj) end
		for _, item in spec.items or {} do writeSpec(item) end
		table.insert(out, "</Item>")
	end
	-- terrain backup module (when the real grid couldn't be read, or always if asked)
	local terrainNote = nil
	if isPlace and OPTIONS.SaveTerrain and OPTIONS.TerrainBackup ~= "never"
		and (OPTIONS.TerrainBackup == "always" or not readTerrainBlob(workspace.Terrain, "SmoothGrid")) then
		local okT, blob, chunkCount, cells = pcall(captureVoxels, workspace.Terrain)
		if okT and chunkCount > 0 then
			-- plain splice (no :format, the rebuild code has % signs of its own)
			local at = REBUILD_SOURCE:find("__KUSI_DATA__", 1, true)
			local encoded = base64big(blob)
			local source = REBUILD_SOURCE:sub(1, at - 1) .. encoded .. REBUILD_SOURCE:sub(at + #"__KUSI_DATA__")
			extraChildren.ReplicatedStorage = extraChildren.ReplicatedStorage or {}
			table.insert(extraChildren.ReplicatedStorage, { className = "ModuleScript", props = {
				{ "Name", "string", "kUSI_Terrain" }, { "Source", "ProtectedString", source },
			} })
			terrainNote = ("terrain backup: %d chunks, %d filled voxels → run require(game.ReplicatedStorage.kUSI_Terrain)() in Studio"):format(chunkCount, cells)
		elseif not okT then
			warn("[kUSI] terrain backup failed: " .. tostring(blob))
		else
			warn(("[kUSI] terrain backup found no loaded terrain (Y %d to %d)"):format(OPTIONS.TerrainMinY, OPTIONS.TerrainMaxY))
		end
	elseif isPlace and OPTIONS.SaveTerrain and OPTIONS.TerrainBackup == "auto" then
		print("[kUSI] terrain: the real SmoothGrid was readable, no backup needed")
	end

	for _, r in roots do write(r) end
	for className, extras in extraChildren do
		-- its service wasn't saved: give it one so the module still lands there
		writeSpec({ className = className, items = extras, service = true })
	end
	for _, f in extraFolders do writeSpec({ className = "Folder", props = { { "Name", "string", f.name } }, children = f.items }) end

	if OPTIONS.ReadMe and isPlace then
		local exec = select(1, pcall(identifyexecutor)) and identifyexecutor() or "Unknown"
		writeSpec({ className = "Script", props = {
			{ "Name", "string", "README" }, { "Disabled", "bool", true },
			{ "Source", "ProtectedString", ("--[[\n\tSaved with kUSI on %s\n\tPlace %d, %d instances\n\tScripts are decompiled: they may not match the originals.\n]]"):format(tostring(exec), game.PlaceId, count) },
		} })
	end

	local data
	if BINARY then
		------------------------------------------------ binary file
		status(("building the binary file (%d instances)"):format(#nodes))
		local report
		data, report = RBXM.build(nodes, {
			compress = OPTIONS.Compress ~= false,
			default = binDefault,
			yield = function() task.wait() end,
		})
		for _, probe in probes do if probe then pcall(probe.Destroy, probe) end end
		table.clear(probes)
		table.clear(nodes)
		nodes = nil
		assert(data:sub(1, 8) == "<roblox!" and data:sub(-9) == "</roblox>", "[kUSI] the binary file came out broken")
		if OPTIONS.Debug then
			print(("[kUSI] binary: %d classes, %d instances, %d property columns, %d shared strings%s"):format(
				report.classes, report.instances, report.columns, report.shared,
				report.dropped > 0 and (", " .. report.dropped .. " values dropped (another type than the rest of their column)") or ""))
		end
	else
		if #xmlShared > 0 then
			table.insert(out, "<SharedStrings>")
			for _, s in xmlShared do
				table.insert(out, '<SharedString md5="' .. xmlSharedAt[s] .. '">' .. base64(s) .. "</SharedString>")
			end
			table.insert(out, "</SharedStrings>")
		end
		table.insert(out, "</roblox>")
		data = table.concat(out)
		table.clear(out) -- the pieces aren't needed anymore, let them go before the checks/upload
		out = nil

		------------------------------------------------ structure check
		-- counted with find (no copies): gsub built two more full-size strings and ran Studio out of memory
		-- CDATA (script sources) is skipped: real sources can contain "<Item " / "</Item>" as text,
		-- which made a fine file look broken
		local opens, closes = 0, 0
		do
			local at, len = 1, #data
			local nOpen = string.find(data, "<Item ", 1, true)
			local nClose = string.find(data, "</Item>", 1, true)
			local nData = string.find(data, "<![CDATA[", 1, true)
			while at <= len do
				local best = math.min(nOpen or math.huge, nClose or math.huge, nData or math.huge)
				if best == math.huge then break end
				if best == nData then
					local _, e = string.find(data, CLOSE, nData + 9, true)
					at = (e or len) + 1
				elseif best == nOpen then
					opens += 1
					at = nOpen + 6
				else
					closes += 1
					at = nClose + 7
				end
				-- refresh only the markers we've passed
				if nOpen and nOpen < at then nOpen = string.find(data, "<Item ", at, true) end
				if nClose and nClose < at then nClose = string.find(data, "</Item>", at, true) end
				if nData and nData < at then nData = string.find(data, "<![CDATA[", at, true) end
			end
		end
		assert(opens == closes, ("[kUSI] broken structure: %d <Item> vs %d </Item>"):format(opens, closes))
		assert(utf8.len(data) ~= nil, "[kUSI] the file has invalid UTF-8")
	end

	------------------------------------------------ output
	-- .rbxmx / .rbxlx for XML, .rbxm / .rbxl for binary (a FilePath with the other format's extension is fixed up)
	local ext = (isPlace and ".rbxl" or ".rbxm") .. (BINARY and "" or "x")
	local path = OPTIONS.FilePath or (isPlace and ("place_" .. game.PlaceId) or (target.Name:gsub("[^%w%-_ ]", "_")))
	local base, kind = path:match("^(.*)%.[Rr][Bb][Xx]([MmLl])[Xx]?$")
	if base then path = base .. ".rbx" .. kind:lower() .. (BINARY and "" or "x") else path ..= ext end
	local savedTo = path
	local link, linkHost
	if type(OPTIONS.Callback) == "function" then
		OPTIONS.Callback(data)
		savedTo = "callback"
	elseif writefile then
		writefile(path, data)
		if OPTIONS.CopyToClipboard and setclipboard and not BINARY then pcall(setclipboard, data) end
	elseif BINARY then
		-- nowhere to write a binary file: saveinstance hands the bytes back
		savedTo = nil
	else
		-- nowhere to write: upload it and hand back a download link
		status("uploading")
		local hostOrErr
		link, hostOrErr = uploadFile(path, data)
		if link then
			linkHost = hostOrErr
			savedTo = link
			if setclipboard then pcall(setclipboard, link) end
		else
			-- every host refused: give the text back (and copy it if we can) like before
			warn("[kUSI] couldn't upload the file (" .. tostring(hostOrErr) .. ")")
			savedTo = nil
			if setclipboard then pcall(setclipboard, data) end
		end
	end
	status(("done: %d instances, %d scripts decompiled"):format(written, decompiled))
	done()

	local list = {}
	for k, c in skipped do table.insert(list, ("%s ×%d"):format(k, c)) end
	table.sort(list)
	print(("[kUSI] %s: %d instances, %d properties, %d scripts decompiled (%.1f KB, %s) in %.2f s")
		:format(savedTo or (BINARY and "returned as bytes" or "returned as text"), written, props, decompiled, #data / 1024,
			BINARY and ("binary" .. (OPTIONS.Compress ~= false and ", LZ4" or "")) or "XML", os.clock() - START))
	if link then
		print(("[kUSI] no writefile here: uploaded to %s (kept %s)%s → %s")
			:format(linkHost.name, linkHost.keeps, setclipboard and ", link copied" or "", link))
	end
	if not savedTo then
		if BINARY then
			print(("[kUSI] no writefile here: saveinstance returned the binary file as a string (%d bytes). Save those bytes as %s to open it in Studio.")
				:format(#data, path))
		else
			print(("[kUSI] no writefile here: saveinstance returned the file text%s. Paste it into a file named %s and open it in Studio.")
				:format(setclipboard and " and copied it to the clipboard" or "", path))
		end
	end
	-- always shown: without an executor this box is the only way to copy the result (text only: bytes can't be pasted)
	if link then pcall(showCopyBox, ("uploaded to %s (kept %s)"):format(linkHost.name, linkHost.keeps), link)
	elseif not savedTo and not BINARY then pcall(showCopyBox, "file text (paste into " .. path .. ")", data) end
	if terrainNote then print("[kUSI] " .. terrainNote) end
	if unionNote then print("[kUSI] " .. unionNote) end
	if terrainGridIsReal then print("[kUSI] terrain saved from the real SmoothGrid") end
	if #list > 0 then print("[kUSI] values left out (Studio uses defaults): " .. table.concat(list, ", ")) end
	for why, n in decompileFails do warn(("[kUSI] decompile failed ×%d: %s"):format(n, why)) end
	if OPTIONS.Debug then
		local rows = {}
		for why, n in skipReasons do table.insert(rows, ("   %s ×%d"):format(why, n)) end
		table.sort(rows)
		print("[kUSI] skipped instances (and everything inside them):\n" .. (#rows > 0 and table.concat(rows, "\n") or "   none"))
	end
	if OPTIONS.Debug then
		local rows = {}
		for key, e in leftOut do table.insert(rows, ("   %s ×%d (wants %s, got %s)"):format(key, e.n, e.want, e.got)) end
		table.sort(rows)
		print("[kUSI] left-out properties:\n" .. table.concat(rows, "\n"))
	end
	-- written: the path (like before). Uploaded: the download link. Neither: the file itself (text, or bytes for binary)
	if link then return link end
	if savedTo == nil then return data end
	return path
end

genv.saveinstance_kusi = saveinstance
return saveinstance
