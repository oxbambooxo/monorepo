# monorepo（测试 workspace）

用来验证「统一 workspace + 子仓库 worktree」方案的测试仓库。仓库里的内容都是测试示例，不含任何业务信息。

- 子仓库：[sub_repo_1](https://github.com/oxbambooxo/sub_repo_1)、[sub_repo_2](https://github.com/oxbambooxo/sub_repo_2)，清单在 `repos.txt`。
- `common/`：稳态层，跨层公共的知识库和 skills。
- `development/`：开发层，coding agent 在这里启动。
- `repos/`：子仓库的 clone 或子 worktree，不进 git。

## 使用

```bash
git clone git@github.com:oxbambooxo/monorepo.git
cd monorepo
./init.sh                      # clone repos.txt 里的仓库，生成 skills 软链和目录权限
cd development && claude       # 在开发层启动 agent
```

## 任务 worktree

```bash
# 前提：主 workspace 已经运行过 ./init.sh，repos.txt 里的仓库都已 clone
./init.sh --worktree feature/<slug> sub_repo_1     # 开任务目录 ../monorepo-<slug>
cd ../monorepo-<slug>/development && claude

./init.sh --remove-worktree feature/<slug>        # 在主 workspace 删除任务目录
```

- 任务目录是本仓库的 git worktree，检出分支 `feature/<slug>`。
- 任务目录里的 `repos/<仓库>` 是主 workspace 的 `repos/<仓库>` 的子 worktree：命令里指定的仓库检出同名分支，其余仓库停在远端默认分支（detached HEAD）。
- 删除前会检查每个 worktree 有没有未提交的改动、有没有没推送的提交；有一处不干净就整体拒绝，确认不要时加 `--force`。本地分支保留。

完整用法见 `./init.sh --help`。
