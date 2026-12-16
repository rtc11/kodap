local dap = require("dap")
local script = debug.getinfo(1, "S").source:sub(2)
local adapter_root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(script))))
local gradle = dofile(vim.fs.dirname(script) .. "/gradle.lua")
local intents = package.loaded["kodap.intent"]
if not intents then
  intents = dofile(vim.fs.dirname(script) .. "/intent.lua")
  package.loaded["kodap.intent"] = intents
end

local function inside(file, directory)
  return file:sub(1, #directory + 1) == directory .. "/"
end

local function properties(filename)
  local values = {}
  for _, line in ipairs(vim.fn.readfile(filename)) do
    line = line:gsub("#.*$", "")
    local key, value = line:match("^%s*([^#=%s]+)%s*=%s*(.-)%s*$")
    if key then
      if values[key] and (key == "sources" or key == "testSources") then values[key] = values[key] .. "," .. value
      else values[key] = value end
    end
  end
  return values
end

local ignored = { [".git"] = true, [".nob"] = true, [".gradle"] = true, [".out"] = true, out = true, build = true, node_modules = true }

local function discover(source, test)
  local root = vim.fs.dirname(source)
  while root do
    if vim.fn.filereadable(root .. "/nob") == 1 then break end
    local parent = vim.fs.dirname(root)
    if parent == root then root = nil; break end
    root = parent
  end
  if not root then error("No nob launcher found above " .. source) end
  local modules = {}
  local function scan(directory)
    for name, kind in vim.fs.dir(directory) do
      local filename = directory .. "/" .. name
      if kind == "directory" and not ignored[name] then
        scan(filename)
      elseif kind == "file" and name:match("%.nob$") then
        local props = properties(filename)
        local owner = inside(source, directory)
        local sources = test and props.testSources or (not test and props.sources)
        if sources and sources ~= "" then
          owner = false
          for path in sources:gmatch("[^,]+") do
            path = vim.trim(path)
            local absolute = vim.fs.normalize(path:sub(1, 1) == "/" and path or directory .. "/" .. path)
            if source == absolute or inside(source, absolute) then owner = true end
          end
        end
        modules[#modules + 1] = { name = name:sub(1, -5), directory = directory, props = props, owner = owner }
      end
    end
  end
  scan(root)
  table.sort(modules, function(a, b) return a.name < b.name end)
  local candidates, depth = {}, -1
  for _, module in ipairs(modules) do
    if module.owner then
      if #module.directory > depth then candidates, depth = {}, #module.directory end
      if #module.directory == depth then candidates[#candidates + 1] = module end
    end
  end
  if #candidates == 0 then candidates = modules end
  if #candidates == 0 then error("No *.nob module configuration found under " .. root) end
  return root, candidates, modules
end

local function module_targets(root, modules, source, base)
  local targets = {}
  for _, module in ipairs(modules) do
    local config = vim.deepcopy(base or {})
    config.type, config.request = "kodap", "launch"
    config.name = config.name or ("kodap: nob " .. module.name)
    config.cwd, config.nob, config.module = root, root .. "/nob", module.name
    config.sourcePath = source
    targets[#targets + 1] = { key = "nob:" .. module.name, name = "nob: " .. module.name, configuration = config }
  end
  return targets
end

local function build_kind(source)
  local directory = vim.fs.dirname(source)
  local nob_root
  while directory do
    if vim.fn.filereadable(directory .. "/nob") == 1 then nob_root = directory; break end
    local parent = vim.fs.dirname(directory)
    if parent == directory then break end
    directory = parent
  end
  local gradle_root = gradle.find_root(source)
  assert(not (nob_root and gradle_root == nob_root), "Both nob and Gradle found; select a build tool in .kodap.json")
  if gradle_root and (not nob_root or #gradle_root > #nob_root) then return "gradle" end
  return nob_root and "nob" or (gradle_root and "gradle" or nil)
end

intents.register_application("kotlin", function(context)
  if build_kind(context.source) == "gradle" then return gradle.targets(context, false) end
  local ok, root, modules = pcall(discover, context.source)
  assert(ok, "No supported nob/Gradle application build found")
  return module_targets(root, modules, context.source)
end)

local test_discovery = dofile(vim.fs.dirname(script) .. "/tests.lua")
intents.register_tests("kotlin", function(context, file, base)
  assert(context.source:match("%.kt$"), "Test debugging needs a Kotlin source file")
  local buffer = vim.fn.bufnr(context.source)
  assert(buffer < 0 or not vim.bo[buffer].modified, "Save the test file before debugging; nob compiles files on disk")
  local text = table.concat(vim.fn.readfile(context.source), "\n") .. "\n"
  local use_gradle = base and base.gradle or (not (base and base.nob) and build_kind(context.source) == "gradle")
  local selectors = test_discovery.select(text, context.line, context.column or 0, file, use_gradle)
  if base then
    assert(base.type == "kodap" and base.request == "launch", "Test profiles currently require a kodap launch")
    assert(base.testSelectors == nil, "Test selectors come from the current source, not a profile")
    assert(not base.args or #base.args == 0, "Test profiles cannot inject JUnit discovery arguments")
  end
  if use_gradle then return gradle.targets(context, true, selectors, base) end
  local root, modules, all
  if base and base.nob then
    assert(type(base.module) == "string" and base.module ~= "", "Test profile needs a nob module")
    root, modules = base.cwd or context.root, { { name = base.module } }
  else
    local ok
    ok, root, modules, all = pcall(discover, context.source, true)
    assert(ok, "No supported nob/Gradle test build found; no tests were started")
    if base and base.module then
      local selected
      for _, module in ipairs(all) do if module.name == base.module then selected = module end end
      assert(selected, "Configured test module no longer exists: " .. base.module)
      modules = { selected }
    end
  end
  local targets = module_targets(root, modules, context.source, base)
  for _, target in ipairs(targets) do
    target.configuration.nob = base and base.nob or target.configuration.nob
    target.configuration.test = true
    target.configuration.testSelectors = vim.deepcopy(selectors)
    target.configuration.name = (file and "Test file: " or "Test: ") .. target.name
  end
  return targets
end)

dap.adapters.kodap = {
  type = "executable",
  command = adapter_root .. "/out/kodap",
  args = { "--dap" },
  enrich_config = function(config, on_config)
    if config.request ~= "launch" or config.jar or config.nob then on_config(config); return end
    local source = config.sourcePath or vim.api.nvim_buf_get_name(0)
    local buffer = vim.fn.bufnr(source)
    if buffer >= 0 and vim.bo[buffer].modified then
      vim.notify("Save the Kotlin source before debugging; nob compiles files on disk", vim.log.levels.WARN)
      return
    end
    if config.gradle or build_kind(source) == "gradle" then
      local context = { source = source, root = config.cwd or gradle.find_root(source), filetype = "kotlin", preference = config.test and "gradle_test" or "gradle_application" }
      local options = gradle.targets(context, config.test or false, config.testSelectors, config)
      if config.gradleTask then on_config(options[1].configuration); return end
      local function selected(entries, problem)
        if problem then vim.notify(problem, vim.log.levels.ERROR); return end
        intents.select(context, entries, false, function(target) if target then on_config(target.configuration) end end)
      end
      if options.resolve then options.resolve(selected) else selected(options) end
      return
    end
    local ok, root, modules, all_modules = pcall(discover, source)
    if not ok then vim.notify(root, vim.log.levels.ERROR); return end
    if config.module then
      for _, module in ipairs(all_modules) do
        if module.name == config.module then on_config(module_targets(root, { module }, source, config)[1].configuration); return end
      end
      vim.notify("Configured nob module no longer exists: " .. config.module, vim.log.levels.ERROR)
      return
    end
    intents.select({ root = root, source = source, filetype = "kotlin", preference = "nob_module" }, module_targets(root, modules, source, config), false,
      function(target) if target then on_config(target.configuration) end end)
  end,
}

dap.configurations.kotlin = dap.configurations.kotlin or {}
-- Reloading this file must not add another launch entry or replace Gradle/KLS.
for i = #dap.configurations.kotlin, 1, -1 do
  if dap.configurations.kotlin[i].type == "kodap" then table.remove(dap.configurations.kotlin, i) end
end
table.insert(dap.configurations.kotlin, 1, { type = "kodap", request = "launch", name = "kodap: JVM project" })

vim.fn.sign_define("DapBreakpoint", { text = "●", texthl = "DiagnosticError" })
vim.fn.sign_define("DapBreakpointRejected", { text = "○", texthl = "DiagnosticWarn" })
vim.fn.sign_define("DapStopped", { text = "▶", texthl = "DiagnosticOk", linehl = "Visual" })

local function open_ui(session)
  if session.config.type ~= "kodap" then return end
  local ok, ui = pcall(require, "dapui")
  if ok then ui.open() else dap.repl.open() end
end
dap.listeners.after.event_initialized.kodap_ui = open_ui
dap.listeners.after.event_stopped.kodap_ui = open_ui

return { discover = discover, intents = intents, tests = test_discovery, gradle = gradle }
