local M = {}

local MAX_GRANTS = 64
local MAX_NAME_BYTES = 128
local MAX_TOOLSET_DEPTH = 8
local MAX_DESCRIPTION_BYTES = 16384
local MAX_SNIPPET_BYTES = 256
local MAX_GUIDELINES_BYTES = 512

local DEFAULT_NAME = "codemode"

local DEFAULT_DESCRIPTION = [[Execute a Lua script that drives this tool set.
Call a granted tool through the tools table with one table of named args: local result = tools.bash{ command = "..." }.
Positional calls map args in schema order and work only for tools whose granted-tools line names their args: tools.bash("ls", 60).
Tools shown as name{ ... } take the table form only. A nil drops that arg; trailing nils count as arguments and can fail the arity check; use the table form to skip middle optionals.
Returned value is always a string.
An image read by a tool (tools.read on a png or jpg) is attached to the result automatically; only the last one is kept, so read one image per script.
print(...) output and the return value are the only text that enters the chat. Nested tool results never do: filter them inside the script and keep only what you need.
Tables use Lua syntax: `command = "..."`, never JSON colons.]]

local DEFAULT_SNIPPET = ""
-- "Batch tool calls into one Lua script: parallel calls, loops, output filtered before it enters the chat"
local DEFAULT_GUIDELINES = "" -- "Codemode is active. Use it to batch calls effectively"

local PUNCT_CHARS = "{}[]:,"

local instances = {}

local function fail(message)
	error("codemode.setup: " .. message, 3)
end

local function flatten(list, out, depth)
	if type(list) == "string" then
		out[#out + 1] = list
	elseif type(list) == "table" then
		if depth >= MAX_TOOLSET_DEPTH then
			fail("toolsets nested too deep")
		end
		for _, item in ipairs(list) do
			flatten(item, out, depth + 1)
		end
	else
		fail("tools must be tool names or lists of tool names")
	end
end

local function checked_text(label, value, limit)
	if value == nil then
		return nil
	end
	if type(value) ~= "string" then
		fail(label .. " must be a string")
	end
	if #value > limit then
		fail(label .. " exceeds " .. limit .. " bytes")
	end
	return value
end

local function collect_grants(tools, own_name)
	if tools == nil then
		fail("tools is required")
	end
	local flat = {}
	flatten(tools, flat, 0)

	local grants, seen = {}, {}
	for _, grant in ipairs(flat) do
		if grant == "" then
			fail("empty tool name")
		end
		if #grant > MAX_NAME_BYTES or not utf8.len(grant) then
			fail("invalid tool name '" .. grant .. "'")
		end
		if grant == own_name then
			fail("'" .. grant .. "' cannot grant itself")
		end
		for _, other in ipairs(instances) do
			if grant == other.name then
				fail("'" .. grant .. "' is another codemode tool and cannot be granted")
			end
		end
		if not seen[grant] then
			seen[grant] = true
			grants[#grants + 1] = grant
		end
	end
	if #grants > MAX_GRANTS then
		fail("more than " .. MAX_GRANTS .. " tools")
	end
	return grants
end

local function schema_tokens(schema)
	local tokens = {}
	local position = 1
	while position <= #schema do
		local delimiter = schema:find('[%s{}%[%]:,"]', position)
		if not delimiter then
			break
		end
		local char = schema:sub(delimiter, delimiter)
		position = delimiter + 1
		if char == '"' then
			local value = {}
			while position <= #schema do
				local byte = schema:sub(position, position)
				if byte == "\\" then
					value[#value + 1] = schema:sub(position, position + 1)
					position = position + 2
				elseif byte == '"' then
					position = position + 1
					break
				else
					value[#value + 1] = byte
					position = position + 1
				end
			end
			tokens[#tokens + 1] = { string = table.concat(value) }
		elseif PUNCT_CHARS:find(char, 1, true) then
			tokens[#tokens + 1] = { punct = char }
		end
	end
	return tokens
end

local function parse_ordered_json(schema)
	local tokens = schema_tokens(schema)
	local cursor = 1

	local function peek()
		return tokens[cursor]
	end

	local function next_token()
		local token = tokens[cursor]
		cursor = cursor + 1
		return token
	end

	local function parse_value()
		local token = peek()
		if token == nil or token.punct == "," or token.punct == "}" or token.punct == "]" or token.punct == ":" then
			return nil
		end
		next_token()
		if token.string ~= nil then
			return token.string
		end
		if token.punct == "{" then
			local object, order = {}, {}
			local current = peek()
			if current ~= nil and current.punct ~= "}" then
				while true do
					local key = next_token()
					if key == nil or key.string == nil then
						return object, order
					end
					next_token()
					local value = parse_value()
					if object[key.string] == nil then
						order[#order + 1] = key.string
					end
					object[key.string] = value
					local separator = next_token()
					if separator == nil or separator.punct ~= "," then
						break
					end
				end
			end
			object.key_order = order
			return object
		end
		if token.punct == "[" then
			local items = {}
			local current = peek()
			if current ~= nil and current.punct ~= "]" then
				while true do
					items[#items + 1] = parse_value()
					local separator = next_token()
					if separator == nil or separator.punct ~= "," then
						break
					end
				end
			end
			return items
		end
		return nil
	end

	return parse_value()
end

local function tool_arg_info(schema)
	if type(schema) ~= "string" or schema == "" then
		return nil
	end
	local decoded = parse_ordered_json(schema)
	local properties = type(decoded) == "table" and decoded.properties or nil
	if type(properties) ~= "table" then
		return nil
	end
	local required = {}
	for _, name in ipairs(type(decoded.required) == "table" and decoded.required or {}) do
		required[name] = true
	end
	local args = {}
	for _, name in ipairs(properties.key_order or {}) do
		local definition = properties[name]
		args[#args + 1] = {
			name = name,
			type = type(definition) == "table" and definition.type or nil,
			required = required[name] or false,
		}
	end
	return #args > 0 and args or nil
end

local function arg_line(name, arg_info)
	local parts = {}
	for index, arg in ipairs(arg_info or {}) do
		parts[index] = arg.name .. (arg.required and "" or "?")
	end
	if #parts == 0 then
		return name .. "{ ... }"
	end
	return name .. "{ " .. table.concat(parts, ", ") .. " }"
end

local function collect_tool_info(grants)
	local args_by_name, lines = {}, {}
	if blitz.tool_info == nil then
		return args_by_name, lines
	end
	for _, info in ipairs(blitz.tool_info(grants) or {}) do
		if type(info) == "table" and info.name ~= nil and args_by_name[info.name] == nil then
			args_by_name[info.name] = tool_arg_info(info.schema)
			lines[#lines + 1] = arg_line(info.name, args_by_name[info.name])
		end
	end
	return args_by_name, lines
end

local function call_tool(ctx, name, images, args)
	local text, image = ctx:call(name, args)
	if image then
		images[#images + 1] = image
	end
	return text
end

local function tool_entry(ctx, name, images, arg_info)
	return function(...)
		local count = select("#", ...)
		local first = ...
		if count == 1 and type(first) == "table" then
			return call_tool(ctx, name, images, first)
		end
		if arg_info == nil then
			error("tools." .. name .. " has no known argument order; pass one table: tools." .. name .. "{ ... }", 2)
		end
		if count > #arg_info then
			error("tools." .. name .. " takes at most " .. #arg_info .. " arguments", 2)
		end
		local args = {}
		for index = 1, count do
			local value = select(index, ...)
			if value ~= nil then
				args[arg_info[index].name] = value
			end
		end
		return call_tool(ctx, name, images, args)
	end
end

local function script_environment(ctx, images, args_by_name)
	local script_ctx = {}
	for key, value in pairs(ctx) do
		script_ctx[key] = value
	end
	script_ctx.call = function()
		error("ctx:call is not available here; call tools via tools.<name>{ ... } or use ctx:batch", 2)
	end
	script_ctx.batch = function(first, second)
		local requests = first == script_ctx and second or first
		local texts, batch_images = ctx:batch(requests)
		for index = 1, #requests do
			if batch_images[index] then
				images[#images + 1] = batch_images[index]
			end
		end
		return texts
	end

	local entries = {}
	for _, name in ipairs(ctx.tools or {}) do
		entries[name] = tool_entry(ctx, name, images, args_by_name and args_by_name[name])
	end

	local env = setmetatable({ ctx = script_ctx }, { __index = _G })
	env.tools = entries
	return env
end

local function run_script(ctx, call, args_by_name)
	if ctx.tools == nil then
		error("this blitzdenk version does not support tool grants; update the harness")
	end

	local orange = "\27[38;5;208m"
	local bold = "\27[1m"
	local reset = "\27[0m"
	ctx:set_status(orange .. bold .. "Codemode" .. reset .. "\n" .. call.arguments.code)

	local images = {}
	local fn, err = load(call.arguments.code, "codemode", "t", script_environment(ctx, images, args_by_name))
	if not fn then
		local message = tostring(err)
		if message:find("expected near") or message:find("unexpected symbol") then
			message = message .. '\ncodemode calls tools via the tools table: tools.bash{ command = "..." }; equals, not JSON colons'
		end
		error(message)
	end

	local ok, result = pcall(fn)
	if not ok then
		error(tostring(result))
	end

	local message = result ~= nil and tostring(result) or nil
	if #images > 1 then
		local note = "[" .. #images .. " images were read, only the last is attached]"
		message = message and (message .. "\n" .. note) or note
	end
	return { msg = message, img = images[#images] }
end

---@class CodemodeOpts
---@field name? string
---@field tools (string|string[])[]
---@field description? string appended after the fixed description and the per-tool argument lines
---@field snippet? string
---@field guidelines? string

---@param opts CodemodeOpts
---@return string
function M.setup(opts)
	if type(opts) ~= "table" then
		fail("options table expected")
	end

	local name = opts.name or DEFAULT_NAME
	if type(name) ~= "string" or name == "" or #name > MAX_NAME_BYTES or not utf8.len(name) then
		fail("invalid tool name")
	end
	for _, other in ipairs(instances) do
		if other.name == name then
			fail("tool '" .. name .. "' is already set up")
		end
	end

	local grants = collect_grants(opts.tools, name)
	local extra = checked_text("description", opts.description, MAX_DESCRIPTION_BYTES)
	local args_by_name, lines = collect_tool_info(grants)
	local granted_text = table.concat(lines, "\n")
	if granted_text ~= "" then
		granted_text = "Granted tools; call as tools.<name>{ args }:\n" .. granted_text
	end
	local description = DEFAULT_DESCRIPTION
		.. (granted_text ~= "" and ("\n\n" .. granted_text) or "")
		.. (extra and ("\n\n" .. extra) or "")
	if #description > MAX_DESCRIPTION_BYTES then
		fail("description exceeds " .. MAX_DESCRIPTION_BYTES .. " bytes with the fixed text")
	end
	local snippet = checked_text("snippet", opts.snippet, MAX_SNIPPET_BYTES) or DEFAULT_SNIPPET
	local guidelines = checked_text("guidelines", opts.guidelines, MAX_GUIDELINES_BYTES) or DEFAULT_GUIDELINES

	instances[#instances + 1] = { name = name }

	return blitz.register_tool({
		name = name,
		description = description,
		args = {
			code = {
				type = "string",
				description = "Lua source; print(...) output and the return value are the result",
				required = true,
			},
		},
		snippet = snippet,
		guidelines = guidelines,
		tools = grants,
		func = function(ctx, call)
			return run_script(ctx, call, args_by_name)
		end,
	})
end

return M
