local glance = {}

local function encode(value)
  return (value:gsub("[^A-Za-z0-9%-._~]", function(char)
    return string.format("%%%02X", string.byte(char))
  end))
end

local function existing_file(path)
  if not path or path == "" then return nil end
  local file = io.open(path, "rb")
  if file then
    file:close()
    return path
  end
  return nil
end

local function installed_binary(home, path, fallback)
  if home then
    local installed = existing_file(home .. path)
    if installed then return installed end
  end
  return fallback
end

local function focused_pane(ctx)
  if ctx.block_id and ctx.block_id ~= "" then
    return ctx.block_id, ctx.session_id
  end
  local session_id = ctx.session_id
  if not session_id or session_id == "" then
    local result, err = rex.call("session.list")
    if not result then error("Rex Glance could not list sessions: " .. tostring(err)) end
    if not result.sessions or #result.sessions ~= 1 then
      error("Rex Glance needs a focused terminal pane. Pass -s SESSION or -b BLOCK to rex do.")
    end
    session_id = result.sessions[1].session_id
  end

  local result, err = rex.call("target.resolve", {
    kinds = { "block" },
    queries = { "" },
    scope = { session = session_id },
  })
  if not result then error("Rex Glance could not resolve the focused pane: " .. tostring(err)) end
  local match = result.results and result.results[1]
  if match and match.status == "resolved" and match.target and match.target.block_id then
    return match.target.block_id, session_id
  end
  error("Rex Glance needs a focused terminal pane. Pass -b BLOCK to rex do.")
end

local function inspect(ctx, mode, opts)
  local block_id, session_id = focused_pane(ctx)
  local context_server = ctx.server
  if context_server == "" or context_server == "local" or context_server == "localhost" then
    context_server = nil
  end
  local server = context_server or opts.server
  local home = os.getenv("HOME")
  local glance_bin = opts.glance_bin or (home and existing_file(home .. "/.local/bin/glance"))

  -- Fast path: when Rex runs this action on the local Mac (even for a remote session),
  -- invoke the local glance CLI directly over hud.sock for sub-50ms warm summon.
  if glance_bin then
    local cli_argv = { glance_bin, "open", "--block", block_id, "--mode", mode }
    if server then
      cli_argv[#cli_argv + 1] = "--server"
      cli_argv[#cli_argv + 1] = server
    end
    if session_id then
      cli_argv[#cli_argv + 1] = "--session"
      cli_argv[#cli_argv + 1] = session_id
    end
    -- Let the app query the pane's working directory rather than inheriting Rex's own PWD.
    local cli_result = rex.exec(cli_argv, { env = { PWD = false }, timeout = 3 })
    if cli_result and cli_result.ok then return true end
  end

  -- Fallback path: standalone remote Rex server without local glance CLI -> route via `rex open`.
  local query = "block=" .. encode(block_id) .. "&mode=" .. encode(mode)
  if server then query = query .. "&server=" .. encode(server) end
  if session_id then query = query .. "&session=" .. encode(session_id) end

  local rex_bin = opts.rex_bin or installed_binary(
    home,
    "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
    "rex"
  )

  local function run_rex_open(include_client)
    local argv = { rex_bin }
    if context_server then
      argv[#argv + 1] = "-S"
      argv[#argv + 1] = context_server
    end
    if include_client and ctx.client_id then
      argv[#argv + 1] = "-C"
      argv[#argv + 1] = ctx.client_id
    end
    argv[#argv + 1] = "open"
    argv[#argv + 1] = "glance://open?" .. query
    return rex.exec(argv, { env = { REX_BLOCK = block_id, REX_CLIENT = false }, timeout = 5 })
  end

  -- CLI/API actions can carry the invoking CLI connection's ID. Route those by
  -- block ownership so rex open asks a client that can actually open the URL.
  local include_client = not context_server and ctx.client_id
    and (ctx.origin == "key" or ctx.origin == "palette")
  local result, err = run_rex_open(include_client)
  if (not result or not result.ok) and include_client and not (result and result.timed_out) then
    result, err = run_rex_open(false)
  end
  if not result or not result.ok then
    local detail = result and result.stderr or err
    if result and result.timed_out then detail = "rex open timed out" end
    error("Rex Glance could not open the HUD" .. (detail and detail ~= "" and (": " .. detail) or "."))
  end
  return true
end

function glance.setup(opts)
  opts = opts or {}
  rex.action{
    name = "glance_open",
    title = "Rex Glance: Inspect Focused Pane",
    args = { mode = "string?" },
    run = function(ctx, args)
      return inspect(ctx, args and args.mode or "auto", opts)
    end,
  }
  if opts.key ~= false then
    rex.bind(opts.key or "cmd+g", "glance_open", { mode = "auto" })
  end
  if opts.diff_key ~= false then
    rex.bind(opts.diff_key or "shift+cmd+g", "glance_open", { mode = "diff" })
  end
  rex.action{
    name = "glance_inbox",
    title = "Rex Glance: Open Review Inbox",
    run = function()
      local bin = opts.glance_bin or installed_binary(os.getenv("HOME"), "/.local/bin/glance", "glance")
      local result, err = rex.exec({ bin, "inbox", "next" }, { timeout = 5 })
      if not result or not result.ok then
        local detail = result and result.stderr or err
        error("Rex Glance could not open the review inbox" .. (detail and detail ~= "" and (": " .. detail) or "."))
      end
      return true
    end,
  }
  if opts.inbox_key ~= false then
    rex.bind(opts.inbox_key or "ctrl+cmd+g", "glance_inbox")
  end
end

return glance
