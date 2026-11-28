# Blitzdenk - Default Plugin Core

A collection of useful defaults for the [Blitzdenk harness](https://github.com/Lommix/blitzdenk).

## Includes

- codemode
- sub agents
- todos

## Codemode

```lua
local core = require("blitz-core")

local codemode_fs = core.codemode.setup({
	name = "codemode_fs",
	tools = {
		blitz.toolsets.BASH_BACKGROUND,
		blitz.tools.READ,
		blitz.tools.EDIT,
		blitz.tools.WRITE,
	},
})

blitz.set_agent_tools(blitz.AGENT_GENERAL, { codemode_fs })
```

`setup` returns the tool name. Add it to an agent tool set. Call it once per permission level; do not share one instance between agents with different permissions.

- The grant list is sealed. A script can only call the tools in `tools`, even when the agent does not hold them, and the model only sees the codemode tool.
- Scripts call granted tools through the `tools` table with one table of named args: `tools.bash{ command = "rg TODO" }`, or positionally in schema order: `tools.read("a.zig", nil, 20)`; a nil drops that arg, and a table call is the way to skip middle optionals. Lua keyword names need bracket syntax: `tools["and"]{ ... }`.
- The description gets one line per granted tool with its argument order, e.g. `bash{ command, timeout?, run_in_background? }`; `blitz.tool_info` supplies the schemas at setup time. Tools without a known schema (MCP tools are not loaded while the config runs) appear as `name{ ... }` and only take a table call.
- `ctx:batch({ { name = "read", args = { file_path = "a.zig" } }, ... })` runs up to 8 calls in parallel and returns one text per request, in order. `ctx:call` is blocked inside scripts.
- `print(...)` output and the return value are the only text that enters the chat.
- Options: `name` (default `codemode`), `tools` (required, toolsets flatten, at most 64), `description` (appended after the fixed description and the auto-generated per-tool argument lines), `snippet`, `guidelines`.
- A codemode tool cannot be granted to another codemode tool.
- Needs a harness with `ToolDef.tools` (sealed grants) and `blitz.tool_info`.
