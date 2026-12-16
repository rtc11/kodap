-- Intent-based entry points. Project profiles are JSON, never executable Lua.
local dap = require("dap")
local M = { application_providers = {}, test_providers = {} }
local choices, loaded, pending = {}, false, false
local generation = 0
local state_file = vim.fn.stdpath("state") .. "/kodap/debug-choices.json"

local function notify(message, level)
  vim.notify(message, level or vim.log.levels.INFO, { title = "Debug" })
end

local function parent(directory)
  local value = vim.fs.dirname(directory)
  return value ~= directory and value or nil
end

local function nearest(directory, names)
  while directory do
    for _, name in ipairs(names) do
      if vim.uv.fs_stat(directory .. "/" .. name) then return directory, name end
    end
    directory = parent(directory)
  end
end

function M.context()
  local source = vim.api.nvim_buf_get_name(0)
  local filetype = vim.bo.filetype
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local column = vim.api.nvim_win_get_cursor(0)[2]
  if vim.bo.buftype ~= "" or filetype:match("^dap") then
    local session = dap.session()
    local frame = session and session.current_frame
    local file = frame and frame.source and frame.source.path or (session and session.config.sourcePath)
    if file then
      source = file; filetype = vim.filetype.match({ filename = file }) or filetype
      line = frame and frame.line > 0 and frame.line or 1
      column = frame and frame.column and math.max(0, frame.column - 1) or 0
    end
  end
  local directory = source ~= "" and vim.fs.dirname(source) or vim.fn.getcwd()
  local profile_root = nearest(directory, { ".kodap.json" })
  local root = profile_root or nearest(directory, { "nob", "gradlew", "settings.gradle.kts", "settings.gradle", "Cargo.toml", ".git" })
  return { source = source, root = root or vim.fn.getcwd(), filetype = filetype,
    line = line, column = column, profile_root = profile_root }
end

local function cache_key(context)
  return context.root .. "\n" .. context.filetype .. "\n" .. (context.preference or "application")
end

local function load_choices()
  if loaded then return end
  loaded = true
  if vim.fn.filereadable(state_file) == 0 then return end
  local ok, value = pcall(function() return vim.json.decode(table.concat(vim.fn.readfile(state_file), "\n")) end)
  if ok and type(value) == "table" and value.version == 1 and type(value.choices) == "table" then
    choices = value.choices
  else notify("Ignoring invalid saved debug choices; project profiles are unaffected", vim.log.levels.WARN) end
end

local function remember(context, key, default)
  load_choices()
  local id = cache_key(context)
  local old = choices[id]
  local baseline = default or false
  if type(old) == "table" and old.key == key and old.default == baseline then return end
  choices[id] = { key = key, default = baseline }
  local ok, err = pcall(function()
    vim.fn.mkdir(vim.fs.dirname(state_file), "p")
    local temporary = state_file .. ".tmp." .. tostring(vim.uv.os_getpid())
    assert(vim.fn.writefile({ vim.json.encode({ version = 1, choices = choices }) }, temporary) == 0)
    assert(vim.uv.fs_rename(temporary, state_file))
  end)
  if not ok then notify("Could not save debug choice: " .. tostring(err), vim.log.levels.WARN) end
end

function M.setup(options)
  options = options or {}
  if options.state_file then state_file = options.state_file; loaded, choices = false, {} end
end

function M.register_application(filetype, provider)
  M.application_providers[filetype] = provider
end

function M.register_tests(filetype, provider)
  M.test_providers[filetype] = provider
end

local function project_profiles(context, intent)
  intent = intent or "application"
  if not context.profile_root then return nil end
  local file = context.profile_root .. "/.kodap.json"
  local value = vim.json.decode(table.concat(vim.fn.readfile(file), "\n"))
  assert(type(value) == "table" and (value.version == nil or value.version == 1), "Unsupported .kodap.json version")
  assert(type(value.profiles) == "table" and vim.islist(value.profiles) and #value.profiles > 0,
    ".kodap.json needs a non-empty profiles array")
  local profiles, names = {}, {}
  for _, profile in ipairs(value.profiles) do
    assert(type(profile.name) == "string" and profile.name ~= "" and not names[profile.name], "Profile names must be non-empty and unique")
    local kind = profile.intent or "application"
    assert(kind == "application" or kind == "test" or kind == "test_file", "Unknown profile intent")
    assert(type(profile.configuration) == "table" and not vim.islist(profile.configuration), "Profile needs a configuration object")
    local config = vim.deepcopy(profile.configuration)
    config.type, config.request, config.name = config.type or "kodap", config.request or "launch", profile.name
    config.cwd = config.cwd or context.root
    assert(type(config.type) == "string" and config.type ~= "", "Profile adapter type must be a non-empty string")
    assert(config.request == "launch" or config.request == "attach", "Profile request must be launch or attach")
    assert(type(config.cwd) == "string", "Profile cwd must be a string")
    if config.gradle then assert(type(config.gradleTask) == "string" and config.gradleTask:sub(1, 1) == ":", "Gradle profiles must pin gradleTask, e.g. :app:run or :app:test") end
    if not config.cwd:match("^/") and not config.cwd:find("${", 1, true) then
      config.cwd = vim.fs.normalize(context.root .. "/" .. config.cwd)
    end
    if kind == intent then profiles[#profiles + 1] = { key = "profile:" .. profile.name, name = profile.name, configuration = config } end
    names[profile.name] = true
  end
  assert(value.defaults == nil or type(value.defaults) == "table", "defaults must be an object")
  local default = value.defaults and value.defaults[intent]
  assert(default == nil or type(default) == "string", "Default must be a profile name")
  if #profiles == 0 then assert(not default, "Default profile is missing for " .. intent); return nil end
  return profiles, default and "profile:" .. default or nil
end

local function expand(value, context)
  if type(value) == "table" then return vim.tbl_map(function(v) return expand(v, context) end, value) end
  if type(value) ~= "string" then return value end
  local substitutions = { workspaceFolder = context.root, file = context.source,
    fileDirname = vim.fs.dirname(context.source), fileBasename = vim.fs.basename(context.source),
    lineNumber = tostring(context.line) }
  return (value:gsub("%${([%w_]+)}", function(name) return substitutions[name] end))
end

-- Shared with legacy nvim-dap launch entries, so their module chooser also
-- remembers project choices. Only names/IDs are persisted, never arguments.
function M.select(context, targets, force, callback, default)
  load_choices()
  assert(#targets > 0, "No application debug targets found")
  local previous = choices[cache_key(context)]
  local cached
  if type(previous) == "table" and previous.default == (default or false) then cached = previous.key end
  if type(previous) == "string" and not default then cached = previous end
  local saved = cached or default
  local selected
  for _, target in ipairs(targets) do if target.key == saved then selected = target end end
  if saved and not selected then
    notify("Saved/default debug target no longer exists; choose a target", vim.log.levels.WARN)
    force = true
  end
  local function finish(target)
    if target then remember(context, target.key, default) end
    callback(target)
  end
  if not force and selected then finish(selected)
  elseif not force and #targets == 1 then finish(targets[1])
  else vim.ui.select(targets, { prompt = context.preference == "test" and "Nearest-test target:" or context.preference == "test_file" and "Test-file target:" or "Application debug profile:", format_item = function(t) return t.name end }, finish) end
end

local function targets(context, intent)
  local profiles, default = project_profiles(context, intent)
  if intent ~= "application" then
    local provider = M.test_providers[context.filetype]
    assert(provider, "No target-aware test debugger for this filetype; no tests were started")
    if not profiles then return provider(context, intent == "test_file") end
    local resolved = {}
    for _, profile in ipairs(profiles) do
      local entries = provider(context, intent == "test_file", expand(profile.configuration, context))
      assert(not entries.resolve and #entries == 1, "A test profile must select one module/task; set gradleTask for Gradle")
      entries[1].key, entries[1].name = profile.key, profile.name
      entries[1].configuration.name = profile.name
      resolved[#resolved + 1] = entries[1]
    end
    return resolved, default
  end
  if profiles then return profiles, default end
  local provider = M.application_providers[context.filetype]
  if provider then return provider(context) end
  assert(context.filetype ~= "kotlin", "No Kotlin application provider loaded; load the kodap adapter. Gradle Test is not an application launcher.")
  local result = {}
  for _, config in ipairs(dap.configurations[context.filetype] or {}) do
    if config.request == "launch" and (config.debugIntent == nil or config.debugIntent == "application") then
      result[#result + 1] = { key = "dap:" .. config.type .. ":" .. config.name,
        name = config.name, configuration = vim.deepcopy(config) }
    end
  end
  assert(#result > 0, "No application launcher for this filetype; configure .kodap.json")
  return result
end

local function choose(force, launch, intent)
  intent = intent or "application"
  if pending then notify("A debug selection or launch is already in progress"); return end
  generation = generation + 1
  pending = true
  local context = M.context()
  context.preference = intent
  local token = generation
  local function ready(options, default, problem)
    if token ~= generation then return end
    if problem then pending = false; notify(tostring(problem), vim.log.levels.ERROR); return end
    if launch and dap.session() then pending = false; notify("Another debug session became active; pending launch cancelled"); return end
    local ok, err = pcall(function()
    M.select(context, options, force, function(target)
      pending = false
      if not target then return end
      if not launch then notify("Selected " .. target.name .. " for the next application launch"); return end
      local config = expand(vim.deepcopy(target.configuration), context)
      if not dap.adapters[config.type] then notify("Debug adapter is not configured: " .. tostring(config.type), vim.log.levels.ERROR); return end
      pending = true
      local token = generation
      local started, problem = pcall(dap.run, config)
      if not started then pending = false; notify(tostring(problem), vim.log.levels.ERROR); return end
      -- Adapter/session creation can be asynchronous (e.g. executable pickers).
      vim.defer_fn(function()
        if generation == token and pending and not dap.session() then pending = false end
      end, 30000)
    end, default)
    end)
    if not ok then pending = false; notify(tostring(err), vim.log.levels.ERROR) end
  end
  local ok, err = pcall(function()
    local options, default = targets(context, intent)
    if options.resolve then options.resolve(function(entries, problem) ready(entries, default, problem) end)
    else ready(options, default) end
  end)
  if not ok then pending = false; notify(tostring(err), vim.log.levels.ERROR) end
end

function M.continue_or_launch()
  local session = dap.session()
  if session then
    if session.stopped_thread_id then dap.continue()
    else notify("Debug session is already running or starting") end
    return
  end
  choose(false, true)
end

function M.choose_profile()
  choose(true, false)
end

function M.debug_test(file)
  if dap.session() then notify("Finish the active debug session first; use dc to continue it. No tests were started.", vim.log.levels.WARN); return end
  if not M.test_providers[vim.bo.filetype] then notify("No target-aware test debugger for this filetype; no tests were started", vim.log.levels.WARN); return end
  choose(false, true, file and "test_file" or "test")
end

dap.listeners.on_session["kodap.intent"] = function(_, session) if session then pending = false end end
dap.listeners.after.event_terminated["kodap.intent"] = function() pending = false end

return M
