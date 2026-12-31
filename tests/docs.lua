-- README and help say what is there: nvim --headless -u NONE -c "luafile tests/docs.lua"
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/tests/lib/?.lua;" .. package.path
vim.opt.rtp:prepend(root)
local check, finish = require("child").report()

local function read(name)
  return table.concat(vim.fn.readfile(root .. "/" .. name), "\n")
end
local readme, help = read("README.md"), read("doc/uraynus.txt")

--- Words in `wanted` that aren't in `found`.
local function missing(wanted, found)
  local out = vim.tbl_filter(function(word)
    return not found[word]
  end, vim.tbl_keys(wanted))
  table.sort(out)
  return table.concat(out, " ")
end
local function set(list)
  local out = {}
  for _, word in ipairs(list) do
    out[word] = true
  end
  return out
end

-- options, with their defaults
local defaults = {}
for name, value in read("lua/uraynus/config.lua"):match("M%.defaults = {(.-)\n}"):gmatch("\n  ([%w_]+) = ([^\n]*),") do
  defaults[name .. " = " .. value] = true
end
for name, text in pairs({ README = readme:match("\n  opts = {(.-)\n  },"), help = help:match("setup%({(.-)\n    }%)") }) do
  local shown = {}
  for option, value in text:gmatch("\n +([%w_]+) = ([^\n]-),%f[^,]") do
    shown[option .. " = " .. value] = true
  end
  check(missing(defaults, shown) == "", name .. " lacks options: " .. missing(defaults, shown))
  check(missing(shown, defaults) == "", name .. " has options that aren't there: " .. missing(shown, defaults))
end

-- commands
local commands, shown = {}, {}
for name in pairs(require("uraynus").subcommands()) do
  commands[name] = true
end
for name in help:gmatch("\n:Uraynus ([%w-]+)") do
  shown[name] = true
end
check(missing(commands, shown) == "", "help lacks commands: " .. missing(commands, shown))
check(missing(shown, commands) == "", "help has commands that aren't there: " .. missing(shown, commands))
for name in (readme .. help .. read("docs/PROTOCOL.md")):gmatch(":Uraynus ([%w-]+)") do
  check(commands[name] or name == "or", "`:Uraynus " .. name .. "` exists")
end

-- keys
local keys = {}
for _, command in ipairs(require("uraynus.actions").commands) do
  if command.key then
    keys[command.key] = true
  end
end
local in_help = set({ "<S-CR>", "<C-CR>" })
for key in help:gmatch("<leader>j(%w)") do
  in_help[key] = true
end
for key in help:match("2%. KEYS.-3%. COMMANDS"):gmatch("[%[%]][jJ]") do
  in_help[key] = true
end
check(missing(keys, in_help) == "", "help lacks keys: " .. missing(keys, in_help))
check(missing(in_help, vim.tbl_extend("force", { N = true }, keys)) == "", "help has keys that aren't there")

-- the engine's requests
local methods, described = {}, {}
for _, file in ipairs({ "src/handlers.rs", "src/main.rs" }) do
  for line in read(file):gmatch("[^\n]+") do
    if line:find("=> ") and line:find('^        "') or line:find('^            "[%w" |]+$') or line:find("method.as_str%(%), ") then
      for name in line:gsub("=>.*", ""):gmatch('"([%w_]+)"') do
        methods[name] = true
      end
    end
  end
end
local requests = read("docs/PROTOCOL.md"):match("## Requests.-\n### ")
for line in requests:gmatch("\n| (`[^|]+) |") do
  for name in line:gmatch("`([%w_]+)`") do
    described[name] = true
  end
end
check(missing(methods, described) == "", "PROTOCOL.md lacks requests: " .. missing(methods, described))
check(missing(described, methods) == "", "PROTOCOL.md has requests that aren't there: " .. missing(described, methods))

-- decisions are numbered without gaps
local n = 0
for number in ("\n" .. read("docs/DECISIONS.md")):gmatch("\n(%d+)%. ") do
  n = n + 1
  check(tonumber(number) == n, "decision " .. number)
end

local copy = vim.fn.tempname()
vim.fn.mkdir(copy)
vim.uv.fs_copyfile(root .. "/doc/uraynus.txt", copy .. "/uraynus.txt")
local ok, err = pcall(vim.cmd.helptags, copy)
check(ok, "helptags " .. tostring(err))

finish()
