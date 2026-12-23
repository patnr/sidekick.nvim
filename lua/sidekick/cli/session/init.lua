local Config = require("sidekick.config")
local Util = require("sidekick.util")

local M = {}

M.backends = {} ---@type table<string,sidekick.cli.Session>
M.did_setup = false
M._attached = {} ---@type table<string,sidekick.cli.Session>
M._owned = {} ---@type table<string,boolean> keys of sessions attached in this nvim instance

---@class sidekick.cli.session.State
---@field id string unique id of the running tool (typically pid of tool)
---@field iid? string
---@field cwd string
---@field tool sidekick.cli.Tool|string
---@field pids? integer[] list of pids associated with this session
---@field backend? string
---@field started? boolean
---@field external? boolean external sessions won't be opened in a terminal
---@field parent? sidekick.cli.Session
---@field mux_session? string
---@field mux_backend? string
---@field name? string
---@field status? "busy"|"idle"|"waiting" set by the tool's hooks (tmux `@sidekick_status` pane option)

---@alias sidekick.cli.session.Opts sidekick.cli.session.State|{cwd?:string,id?:string}

---@class sidekick.cli.Session: sidekick.cli.session.State
---@field sid string unique id based on tool and cwd
---@field tool sidekick.cli.Tool
---@field backend string
---@field dump? fun(self:sidekick.cli.Session):string?
local B = {}
B.__index = B
B.priority = 0

--- Send text to the session
---@param text string
function B:send(text)
  error("Backend:send() not implemented")
end

--- Initialize the session backend (optional hook)
function B:init() end

--- Submit the current input to the session
function B:submit()
  error("Backend:submit() not implemented")
end

--- Attach to an existing session
--- If the backend returns a Cmd, a new terminal session will be spawned
---@return sidekick.cli.terminal.Cmd?
function B:attach() end

--- Detach from an existing session
function B:detach() end

--- Start a new session
--- If the backend returns a Cmd, a new terminal session will be spawned
---@return sidekick.cli.terminal.Cmd?
function B:start()
  error("Backend:start() not implemented")
end

--- Check if the session is still running
--- @return boolean
function B:is_running()
  error("Backend:is_running() not implemented")
end

function B:is_attached()
  return M._attached[self.id] ~= nil
end

--- List all active sessions for this backend
---@return sidekick.cli.session.State[]
function B.sessions()
  error("Backend:sessions() not implemented")
end

---@param state sidekick.cli.session.Opts
function M.new(state)
  local tool = state.tool
  tool = type(tool) == "string" and Config.get_tool(tool) or tool --[[@as sidekick.cli.Tool]]
  local backend = state.backend or (Config.cli.mux.enabled and Config.cli.mux.backend or "terminal")
  local super = assert(M.backends[backend], "unknown backend: " .. backend)
  local meta = getmetatable(state)
  local self = setmetatable(state, super) --[[@as sidekick.cli.Session]]
  self.tool = tool
  self.cwd = M.cwd(state)
  -- self.cmd = state.cmd or { cmd = tool.cmd, env = tool.env }
  self.backend = backend
  self.sid = M.sid({ tool = tool.name, cwd = self.cwd })
  -- NOTE: `iid` only exists at creation time. A session rediscovered later
  -- via a backend's own `sessions()` (e.g. tmux.lua returns a pid-derived
  -- `id` with no `iid` at all) is a different Lua object with a different
  -- `id`. The durable identity that survives rediscovery is the tmux
  -- session *name* (`mux_session`), not this field -- see tmux.lua's
  -- `M:init()` prefix check.
  self.iid = state.iid
  self.id = self.id or (self.iid and (self.sid .. "-" .. self.iid) or self.sid)
  if meta ~= super and self.init then
    self:init()
  end
  return self
end

---@param opts? {cwd?:string}
function M.cwd(opts)
  return vim.fs.normalize(vim.fn.fnamemodify(opts and opts.cwd or vim.fn.getcwd(0), ":p"))
end

---@param opts {tool:string, cwd?:string}
function M.sid(opts)
  local tool = assert(opts and opts.tool, "missing tool")
  local cwd = M.cwd(opts)
  return ("%s %s"):format(tool, vim.fn.sha256(cwd):sub(1, 16 - #tool))
end

--- Identity of the underlying tool process, which survives detaching and
--- rediscovery (unlike `id`, which differs between the tmux session we start,
--- the terminal wrapping it, and the pane-derived id tmux.lua rediscovers).
---@param session sidekick.cli.Session
function M.key(session)
  if session.mux_session and not session.external then
    return (session.mux_backend or session.backend) .. ":" .. session.mux_session
  end
  return session.id
end

--- Whether the session has been attached in this nvim instance (and so is
--- fair game for implicit attaches, e.g. by `toggle()`).
---@param session sidekick.cli.Session
function M.is_owned(session)
  return M._owned[M.key(session)] == true
end

--- Update the name (pane title) and status of sessions from their live tmux panes.
--- Needed since the terminal wrapping an attached session knows neither, and
--- `attached()` (unlike `sessions()`) does not query tmux.
---@param sessions sidekick.cli.Session[]
function M.refresh(sessions)
  if #sessions == 0 or not M.backends.tmux then
    return
  end
  local panes = {} ---@type table<string, sidekick.tmux.Pane>
  for _, pane in ipairs(require("sidekick.cli.session.tmux").panes()) do
    panes["tmux:" .. pane.session_name] = pane
    panes[pane.skid] = pane
  end
  for _, session in ipairs(sessions) do
    local pane = panes[M.key(session)]
    if pane then
      session.name = pane.title ~= "" and pane.title or session.name -- don't blank it if momentarily empty
      session.status = pane.status ~= "" and pane.status or nil
    end
  end
end

---@param name string
---@param backend sidekick.cli.Session
function M.register(name, backend)
  setmetatable(backend, B)
  backend.backend = name
  M.backends[name] = backend
end

function M.setup()
  if M.did_setup then
    return
  end
  M.did_setup = true
  Config.tools() -- load tools, since they may register session backends
  local session_backends = { tmux = "sidekick.cli.session.tmux", zellij = "sidekick.cli.session.zellij" }
  for name, mod in pairs(session_backends) do
    if vim.fn.executable(name) == 1 then
      M.register(name, require(mod))
    end
  end
  M.register("terminal", require("sidekick.cli.terminal"))
end

function M.sessions()
  M.setup()
  local ret = {} ---@type sidekick.cli.Session[]
  local ids = {} ---@type table<string,boolean>
  for name, backend in pairs(M.backends) do
    for _, s in pairs(backend:sessions()) do
      s.backend = name
      s.started = true
      local session = M.new(s)
      if ids[session.id] then
        Util.warn("Duplicate session id, skipping: " .. session.id)
      else
        ret[#ret + 1] = session
        ids[session.id] = true
        if M._attached[session.id] then
          M._attached[session.id] = session -- update to latest session instance
        end
      end
    end
  end
  for id in pairs(M._attached) do
    if not ids[id] then -- session is no longer running
      M.detach(M._attached[id])
    end
  end
  return ret
end

---@param session sidekick.cli.Session
function M.detach(session)
  if M._attached[session.id] then
    M._attached[session.id] = nil
    session:detach()
    vim.schedule(function()
      Util.emit("SidekickCliDetach", { id = session.id })
    end)
  end
  return session
end

---@param session sidekick.cli.Session
function M.attach(session)
  if M._attached[session.id] then
    return session
  end
  ---@type sidekick.cli.terminal.Cmd?
  local cmd
  if session.started then
    cmd = session:attach()
  else
    cmd = session:start()
  end
  M._owned[M.key(session)] = true -- after start(), which may assign the id (external tmux)
  if cmd then
    session = M.new({
      tool = session.tool:clone({ cmd = cmd.cmd, env = cmd.env }),
      cwd = session.cwd,
      id = "terminal: " .. session.id,
      backend = "terminal",
      mux_backend = session.backend,
      mux_session = session.mux_session,
      parent = session,
    })
    session:start()
  end
  M._attached[session.id] = session
  Util.emit("SidekickCliAttach", { id = session.id })
  return session
end

function M.attached()
  local ret = {} ---@type table<string,sidekick.cli.Session>
  for id, s in pairs(M._attached) do
    if s:is_running() then
      ret[id] = s
    else
      M.detach(s)
    end
  end
  return ret
end

return M
