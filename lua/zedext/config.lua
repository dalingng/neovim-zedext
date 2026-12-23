--- zedext 配置：默认值、路径探测与合并。
local gettext = require("zedext.gettext")

local M = {}

M.defaults = {
  --- zedext CLI 路径；nil 时按插件 bin/ → target/release → PATH 顺序探测。
  bin = nil,
  --- 扩展安装根目录；nil 时用 stdpath('data')/zedext。
  data_dir = nil,
  --- 与已有配置撞车时：warn | skip | force。
  conflict = "warn",
  --- 启用后是否 vim.lsp.enable 自动起 LSP。
  lsp_autostart = true,
  --- 打字自动补全：0.12 的 'autocomplete' + vim.lsp.completion，候选窗浮在光标处。
  --- false 完全不碰选项与 autocmd；检测到 nvim-cmp / blink.cmp 时自动让位（见 completion.lua）。
  completion = true,
  --- 打开文件时按 filetype 自动启用匹配的已装扩展（每个扩展最多解析一次）。
  auto_enable = true,
  --- 选择器后端：nil 自动（telescope → fzf-lua → snacks → 内置浮窗），
  --- 也可写死 "telescope" | "fzf-lua" | "snacks" | "builtin" | "ui_select"。
  picker = nil,
  --- 原生语言（Zed 内置、没有扩展的语言）的 LSP 预设：默认 true（全部预设注册并 enable，
  --- 缺依赖 / 启动失败不拦截）；false 全关，表则按语言 / 客户端名挑，见 native.lua。
  native = true,
  --- 扩展自带的 snippet（VSCode 格式）：默认开。`<Tab>` 只在光标前的词精确等于某个
  --- prefix 时展开，补全菜单开着时不抢；false 整组关，keys.expand 可换成别的键。
  snippets = { enabled = true, keys = { expand = "<Tab>" } },
  diagnostics = { pull = {} }, --- 客户端侧主动 pull 诊断的扩展 id（默认空，见 diagnostics.lua）
  --- git 显示层（见 git.lua）：gutter 变更标记 + 给 diff / blame 的只读缓存。
  --- git=false 全关（不装 autocmd、零 sign）；gutter 只管 sign；debounce 单位毫秒，0 = 下一个事件就算。
  git = { enabled = true, gutter = true, inline_blame = true, debounce = 0 },
  --- 界面语言：auto（跟 $LANGUAGE / vim.v.lang / LC_ALL / LC_MESSAGES / LANG；zh 前缀→中文，
  --- 其余→回退 msgid 也是中文）| "zh" | "en"；运行时 :ZedExt lang 可切。见 gettext.lua。
  lang = "auto",
  --- CLI 自举（见 cli_install.lua）：启动后发现没有 zedext CLI 会问一次装法。
  --- auto_install=false 不弹窗；base_url 覆盖 install.sh 的下载基址（镜像），
  --- 等价的 ZEDEXT_BASE_URL 环境变量也认（install.sh 继承环境）。
  cli = { auto_install = true, base_url = nil },
  --- 配色：默认 "syntax"（只铺 Zed 的语法色，保住终端底色 / 字色）；false 完全不动；
  --- true 整片 Zed 主题（含背景）；也可以写主题名指定主题。
  --- 表 = { theme = <上面几种之一>, zed_data, config_dir }，见 colors.lua。
  colors = "syntax",
  --- 默认键位：setup() 时建立。false 关闭全部；单条设 false 关闭该条；
  --- 也可以只覆盖 rhs / desc。rhs 就是 vim.keymap.set 的第二个参数。
  keymaps = {
    ["<leader>zx"] = {
      rhs = function()
        require("zedext.list").pick()
      end,
      desc = "zedext: 扩展列表（安装 / 启用 / 停用）",
    },
    ["<leader>zr"] = {
      rhs = function()
        require("zedext").refresh()
      end,
      desc = "zedext: 清解析缓存",
    },
    ["<leader>zh"] = { rhs = "<cmd>checkhealth zedext<cr>", desc = "zedext: 健康检查" },
    --- LSP 通用键位（gd / gD / K / gl / <C-s> / gra / grr）：buffer-local 映射。
    --- true = 全部用默认；false = 整组关；表 = 按名字覆盖，false 表示不绑这一条、
    --- 字符串表示改键（references 还支持 "gr"）。
    lsp = { references = "grr", code_action = "gra" },
    --- git 只读查看：`hunks` 里的 `]c` / `[c` 是 buffer-local（只对仓库里的 buffer 建，
    --- 非 git buffer 完全不绑）；`<leader>zp` 展开/收起旧版本行，`<leader>zg` 打开整文件 diff。
    --- 与 `lsp` 同口径：整组 false 关、单条 false 不绑、也能改键。
    hunks = { next_hunk = "]c", prev_hunk = "[c" },
    ["<leader>zp"] = {
      rhs = function()
        require("zedext.git_view").toggle()
      end,
      desc = "zedext: 展开/收起改动块的旧版本行",
    },
    ["<leader>zg"] = {
      rhs = function()
        require("zedext.git_view").diff_view()
      end,
      desc = "zedext: 打开本文件与 HEAD 的 diff",
    },
  },
}

M.options = nil

--- 仓库根：本文件位于 <root>/lua/zedext/config.lua。
function M.plugin_root()
  local source = debug.getinfo(1, "S").source:sub(2)
  local dir = vim.fs.dirname(source)
  return vim.fs.dirname(vim.fs.dirname(dir))
end

--- 插件目录内的 binary 优先，PATH 里的 zedext 只作兜底：开发者本地 target/release
--- 不该被系统里装过的旧版本抢走。
function M.find_bin()
  local root = M.plugin_root()
  local candidates = {
    vim.fs.joinpath(root, "bin", "zedext"),
    vim.fs.joinpath(root, "target", "release", "zedext"),
    vim.fn.exepath("zedext"), -- 没找到时返回空串，executable("") == 0
  }
  for _, path in ipairs(candidates) do
    if vim.fn.executable(path) == 1 then
      return path
    end
  end
  return nil
end

--- colors 只认四种形状：false（关）、true（跟随 Zed）、字符串（"syntax" 只上语法色 /
--- 主题名）、表（表里的 theme 同上）。
local function valid_colors(value)
  if value == nil or value == false or value == true or type(value) == "string" then
    return true
  end
  if type(value) ~= "table" then
    return false
  end
  local theme = value.theme
  return theme == nil or theme == false or theme == true or type(theme) == "string"
end

--- 幂等：重复调用只合并传入项。
function M.setup(opts)
  opts = opts or {}
  local merged = vim.tbl_deep_extend("force", M.defaults, opts)
  if not valid_colors(merged.colors) then
    vim.notify(
      "zedext: "
        .. gettext.t(
          "colors 配置不认识（%s），按 false 处理",
          vim.inspect(merged.colors)
        ),
      vim.log.levels.WARN
    )
    merged.colors = false
  end
  if merged.data_dir == nil then
    merged.data_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "zedext")
  end
  if merged.bin == nil then
    merged.bin = M.find_bin()
  end
  M.options = merged
  return M.options
end

--- 未调用 setup 时也能工作（health、直接 require 的脚本）。
function M.ensure()
  if M.options == nil then
    M.setup({})
  end
  return M.options
end

return M
