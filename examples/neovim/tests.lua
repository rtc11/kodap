-- Source discovery only: never guess a whole-suite selector when a method
-- cannot be identified. The Kotlin Tree-sitter parser is required.
local M = {}
local annotations = {
  ["kotlin.test.Test"] = true, ["org.junit.Test"] = true,
  ["org.junit.jupiter.api.Test"] = true, ["org.junit.jupiter.api.RepeatedTest"] = true,
  ["org.junit.jupiter.api.TestFactory"] = true,
  ["org.junit.jupiter.params.ParameterizedTest"] = true,
}
local function first(node, kind)
  for child in node:iter_children() do if child:type() == kind then return child end end
end
local function walk(node, visit)
  visit(node)
  for child in node:iter_children() do walk(child, visit) end
end
local function identifier(node, kind, text)
  local child = first(node, kind)
  assert(child, "Unsupported Kotlin declaration")
  return (vim.treesitter.get_node_text(child, text):gsub("^`", ""):gsub("`$", ""))
end
local function owner(node, text, package_name)
  local names = {}
  local parent = node:parent()
  while parent do
    if parent:type() == "object_declaration" or parent:type() == "function_declaration" then return nil end
    if parent:type() == "class_declaration" then table.insert(names, 1, identifier(parent, "type_identifier", text)) end
    parent = parent:parent()
  end
  if #names == 0 then return nil end
  local prefix = package_name ~= "" and package_name .. "." or ""
  return prefix .. table.concat(names, "$"), prefix .. names[1]
end

function M.select(text, line, column, file, all_nested)
  local ok, parser = pcall(vim.treesitter.get_string_parser, text, "kotlin")
  assert(ok, "Install the Kotlin Tree-sitter parser before debugging tests")
  local root = parser:parse()[1]:root()
  assert(not root:has_error(), "Cannot discover tests: Kotlin syntax tree has errors")
  local package_name, imports, wildcards = "", {}, {}
  for child in root:iter_children() do
    if child:type() == "package_header" then
      local name = first(child, "identifier")
      package_name = vim.treesitter.get_node_text(name, text):gsub("`", "")
    elseif child:type() == "import_list" then
      for header in child:iter_children() do
        if header:type() == "import_header" then
          local value = vim.treesitter.get_node_text(header, text)
          local path, alias = value:match("^import%s+([%w_%.]+)%s+as%s+([%w_]+)")
          path = path or value:match("^import%s+([%w_%.%*]+)")
          if path then
            if path:sub(-2) == ".*" then wildcards[#wildcards + 1] = path:sub(1, -3)
            else imports[alias or path:match("([%w_]+)$")] = path end
          end
        end
      end
    end
  end
  local methods, roots = {}, {}
  walk(root, function(node)
    if node:type() ~= "function_declaration" then return end
    local modifiers = first(node, "modifiers")
    if not modifiers then return end
    local test, renamed, suspend = false, false, false
    walk(modifiers, function(part)
      if part:type() == "suspend" or (part:type() == "function_modifier" and vim.treesitter.get_node_text(part, text) == "suspend") then suspend = true end
      if part:type() ~= "annotation" then return end
      local name = vim.treesitter.get_node_text(part, text):match("^@([%w_%.]+)")
      if not name then return end
      local resolved = imports[name] or name
      if annotations[resolved] then test = true end
      if not name:find(".", 1, true) and not imports[name] then
        for _, prefix in ipairs(wildcards) do if annotations[prefix .. "." .. name] then test = true end end
      end
      if resolved == "kotlin.jvm.JvmName" or name == "JvmName" then renamed = true end
    end)
    if not test then return end
    local class, outer = owner(node, text, package_name)
    if not class then return end
    local parameters = first(node, "function_value_parameters")
    local has_parameters, receiver = false, false
    if parameters then
      for parameter in parameters:iter_children() do if parameter:type() == "parameter" then has_parameters = true end end
    end
    for child in node:iter_children() do
      if child:type() == "function_value_parameters" then break end
      if child:type() == "user_type" or child:type() == "receiver_type" or child:type() == "nullable_type" then receiver = true end
    end
    local name = identifier(node, "simple_identifier", text)
    methods[#methods + 1] = { node = node, class = class, name = name,
      unsupported = has_parameters or receiver or suspend or renamed or name:find("[()#]") ~= nil }
    roots[all_nested and class or outer] = true
  end)
  if file then
    local selectors, names = {}, vim.tbl_keys(roots)
    table.sort(names)
    assert(#names > 0, "No supported JUnit/kotlin.test test classes found in this file")
    for _, name in ipairs(names) do vim.list_extend(selectors, { "--select-class", name }) end
    return selectors
  end
  local row = line - 1
  for _, method in ipairs(methods) do
    local sr, sc, er, ec = method.node:range()
    if (row > sr or (row == sr and column >= sc)) and (row < er or (row == er and column < ec)) then
      assert(not method.unsupported, "Nearest-test debugging currently needs a zero-argument, non-suspend test method without @JvmName; use dT for the test file")
      return { "--select-method", method.class .. "#" .. method.name }
    end
  end
  error("Place the cursor inside an annotated JUnit/kotlin.test test method; no tests were started")
end

return M
