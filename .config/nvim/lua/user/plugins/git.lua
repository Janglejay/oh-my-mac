return {
  {
    -- 固定公开版本由本机包目录加载，不建立或使用 GitHub Git remote。
    name = "codediff.nvim",
    dir = vim.fn.expand("~/.local/share/nvim/lazy/codediff.nvim"),
    cmd = { "CodeDiff", "CodeDiffBase" },
    keys = {
      { "<Leader>gh", function() require("user.codediff_review").open_history(true) end,
        noremap = true, silent = true, desc = "Show File History" },
      { "<Leader>gH", function() require("user.codediff_review").open_history(false) end,
        noremap = true, silent = true, desc = "Show Project History" },
      { "<Leader>gd", function() require("user.codediff_review").open_branch_review() end,
        noremap = true, silent = true, desc = "Show Diff / Resolve Conflicts" },
      { "<Leader>gl", function() require("user.codediff_review").open_local_review() end,
        noremap = true, silent = true, desc = "Show Local Changes and Unpushed Commits" },
      { "<Leader>gc", function() require("user.codediff_review").close_review() end,
        noremap = true, silent = true, desc = "Close Diff" },
      { "<Leader>gB", function() require("user.codediff_review").pick_base() end,
        noremap = true, silent = true, desc = "Compare with Branch (without checkout)" },
    },
    config = function()
      -- CodeDiff reads these two listings line by line and does not decode
      -- Git's octal escapes for UTF-8. Keep this setting local to the reads.
      local runner = require("codediff.core.git.runner")
      local run = runner.run_async
      runner.run_async = function(args, opts, callback)
        if (args[1] == "diff" and args[2] == "--name-status")
            or (args[1] == "ls-files" and args[2] == "--others") then
          args = vim.list_extend({ "-c", "core.quotePath=false" }, args)
        end
        return run(args, opts, callback)
      end
      require("user.codediff_review").setup()
    end,
  },
}
