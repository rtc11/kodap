local M = {}
local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(script)))
local init_script = root .. "/integrations/gradle/kodap.gradle"

local function absolute(path, directory)
  return vim.fs.normalize(path:sub(1, 1) == "/" and path or directory .. "/" .. path)
end

function M.find_root(source)
  local directory = vim.fs.dirname(source)
  local fallback
  while directory do
    for _, name in ipairs({ "gradlew", "settings.gradle.kts", "settings.gradle" }) do
      if vim.uv.fs_stat(directory .. "/" .. name) then return directory end
    end
    if not fallback and (vim.uv.fs_stat(directory .. "/build.gradle.kts") or vim.uv.fs_stat(directory .. "/build.gradle")) then fallback = directory end
    local parent = vim.fs.dirname(directory)
    if parent == directory then break end
    directory = parent
  end
  return fallback
end

local function configuration(context, base)
  local config = vim.deepcopy(base or {})
  config.type, config.request = "kodap", "launch"
  config.cwd = config.cwd or M.find_root(context.source)
  assert(config.cwd, "No Gradle build found for this source")
  config.cwd = absolute(config.cwd, context.root)
  config.gradle = config.gradle or (vim.fn.filereadable(config.cwd .. "/gradlew") == 1 and config.cwd .. "/gradlew" or "gradle")
  if config.gradle:find("/", 1, true) then config.gradle = absolute(config.gradle, config.cwd) end
  config.gradleInit = init_script
  config.sourcePath = context.source
  if config.gradleJavaHome then config.gradleJavaHome = absolute(config.gradleJavaHome, config.cwd) end
  return config
end

function M.targets(context, test, selectors, base)
  local config = configuration(context, base)
  config.test = test or nil
  config.testSelectors = test and vim.deepcopy(selectors) or nil
  if test then
    for _, selector in ipairs(selectors) do assert(not selector:find("*", 1, true), "Gradle wildcard test names cannot be selected precisely; no tests were started") end
  end
  local function target(path)
    assert(type(path) == "string" and path:sub(1, 1) == ":", "gradleTask must be an absolute task path, e.g. :app:run")
    local resolved = vim.deepcopy(config)
    resolved.gradleTask, resolved.name = path, resolved.name or ("Gradle " .. path)
    return { key = "gradle:" .. path, name = "Gradle " .. path, configuration = resolved }
  end
  if config.gradleTask then return { target(config.gradleTask) } end
  return { resolve = function(done)
    local output = vim.fn.tempname() .. ".json"
    local command = { config.gradle, "--console=plain", "--no-configuration-cache", "--no-parallel", "--init-script", init_script,
      "_kodapExport", "-PkodapMode=discover", "-PkodapKind=" .. (test and "test" or "application"),
      "-PkodapSource=" .. context.source, "-PkodapOutput=" .. output }
    vim.notify("Discovering Gradle JVM targets...", vim.log.levels.INFO, { title = "Debug" })
    local options = { cwd = config.cwd, text = true, timeout = 300000 }
    if config.gradleJavaHome then options.env = { JAVA_HOME = config.gradleJavaHome } end
    vim.system(command, options, function(result)
      vim.schedule(function()
        local ok, value = pcall(function()
          assert(result.code == 0, "Gradle discovery failed. Check JAVA_HOME/gradleJavaHome and wrapper compatibility.\n" .. ((result.stderr or "") .. (result.stdout or "")):sub(-5000))
          local model = vim.json.decode(table.concat(vim.fn.readfile(output), "\n"))
          assert(model.version == 1 and model.kind == (test and "test" or "application") and type(model.targets) == "table", "Invalid Gradle discovery metadata")
          local targets = {}
          for _, item in ipairs(model.targets) do targets[#targets + 1] = target(item.task) end
          assert(#targets > 0, test and "No Gradle Test task owns this file; specify gradleTask in a test profile" or "No Gradle JavaExec application task found; configure a JVM run task/profile")
          return targets
        end)
        vim.uv.fs_unlink(output)
        if ok then done(value) else done(nil, tostring(value)) end
      end)
    end)
  end }
end

return M
