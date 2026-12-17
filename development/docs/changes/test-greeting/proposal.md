---
type: feature
branch: feature/test-greeting
status: approved
---

# 测试问候功能

> 测试任务：演示一个跨两个子仓库的功能怎么用任务 worktree 开发。内容都是测试示例。

## 背景与目标

- 验证 `init.sh --worktree` 开出来的任务目录能同时改多个子仓库，各仓库用同一个分支名。
- 目标：`sub_repo_1` 提供一条测试问候语，`sub_repo_2` 引用它。

## 方案

只有一个方案：问候语只在 `sub_repo_1` 定义一次，`sub_repo_2` 只写引用，不复制原文。

## 各仓库改动清单

| 仓库 | 改动 |
|---|---|
| sub_repo_1 | 新增 `src/greeting.txt` |
| sub_repo_2 | 新增 `src/greeting_ref.txt`，引用 sub_repo_1 的问候语 |
| monorepo | 本任务文档 |
