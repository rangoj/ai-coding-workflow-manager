# AI Coding Workflow Manager

A Codex Skill for managing a **team AI coding workflow shared through Git**.
Install once per project. After the team commits the workflow, everyone gets the same rules, tools and reviewed knowledge on clone or pull.

- Quick / Standard / Spec routing, project validation, and evidence reporting.
- OpenSpec integration and official Superpowers plugin discovery.
- Shared Codex project Hooks and read-only reviewer definitions.
- Team knowledge with automatic recall, repeated-failure proposals and source freshness checks.
- Safe install, update, audit, and uninstall with checksum-based ownership checks.
- Documentation comments in Chinese by default for every new or modified property and method.

## Install the manager Skill

```sh
npx skills add rangoj/ai-coding-workflow-manager --skill ai-coding-workflow-manager -a codex -g
```

The optional Skills CLI requires Node.js 22.20 or newer. This command installs the [manager Skill](https://skills.sh/rangoj/ai-coding-workflow-manager/ai-coding-workflow-manager) for the maintainer. Ask Codex to install or update the project workflow, or run the Ruby manager directly.

## Set up a project

Run these commands from the manager source directory. The target must be an existing Git repository root. Install requires Git and Ruby.

```sh
ruby scripts/workflow_manager.rb install --target /absolute/project
ruby scripts/workflow_manager.rb audit --target /absolute/project
```

Version 5.0 supports team mode only. `install --team` is equivalent to the default. The manager rejects `--local`. For an existing installation, use `update` instead of `install`.

```sh
ruby scripts/workflow_manager.rb update --target /absolute/project
ruby scripts/workflow_manager.rb audit --target /absolute/project
```

Complete the setup using [SKILL.md](SKILL.md). Configure portable validation commands in `.ai-workflow/config.yml`, check the project OpenSpec setup, run the workflow tests and review the files in Git. The manager preserves existing project instructions and reports conflicts. It does not stage, commit, push or untrack files.

| Share in the project repository | Keep on each device |
|---|---|
| `AGENTS.md`, `WORKFLOW.md`, validation scripts and tests | External tools and the Superpowers plugin |
| Project Codex configuration, Hooks and reviewer definitions | Repository trust and Hook approvals |
| `.ai-workflow/` configuration, manifest, templates, allowlists and scoped `.gitignore` | `.ai-workflow/logs/` and knowledge failure history |
| `openspec/`, `.agents/skills/openspec-*/`, `.agents/skills/.openspec-target` | User credentials and machine-specific settings |
| `.ai-workflow/knowledge/team/KB-*.md` after review | Drafts and private 4.x knowledge records |

During migration, `update` removes the manager's old marked blocks from `.git/info/exclude`. It leaves unrelated rules and the repository's root `.gitignore` alone. Inspect newly visible files for private data before committing. Keep `.ai-workflow/.gitignore` under version control to protect runtime files across clones.

Linked Git worktrees share `.git/info/exclude`. If another worktree still has unprotected drafts or logs, the manager keeps the old exclusions. Upgrade that worktree too, then rerun `update` in the first one.

## Join a configured project

If this checkout still uses 4.x, back up any customized, ignored workflow files before pulling the team's migration commit. Git can overwrite ignored files when it checks out newly tracked paths. Review any local manager exclusions with `update` after pulling.

Clone or pull the repository. Skip project installation. Check the shared scripts and commands, install Git, Ruby, supported Node.js, OpenSpec and the official Superpowers plugin, then run these commands in the project root.

```sh
./Scripts/ai-workflow doctor
./Scripts/ai-workflow knowledge check
```

Trust the repository and approve the project Hooks through `/hooks` in a new Codex task on each device. The shared configuration does not enforce CI checks or transfer Hook approvals. Reviewer acknowledgements and test summaries record supplied evidence.

## Remove the workflow

```sh
ruby scripts/workflow_manager.rb uninstall --target /absolute/project
```

Review the preview before using `--apply`. Removing an unchanged tracked file produces a worktree deletion for team review. Staged changes, customized files, existing project instructions, knowledge and the scoped ignore rules are preserved.

## 团队知识库

5.0 将已核验的经验及其证据写入 `.ai-workflow/knowledge/team/KB-*.md`。提交前检查所有字段，尤其是路径和复现信息。团队成员拉取后即可查询。批准项目 Hook 后，每次提交需求时会自动检索最多三条仍有效的相关经验。

```sh
./Scripts/ai-workflow knowledge search "蓝牙重连"
./Scripts/ai-workflow knowledge list
./Scripts/ai-workflow knowledge check
```

同一检查在相同文件范围内重复失败时，`validate` 会生成待复盘草稿。草稿、失败历史、日志和旧版私人记录继续由 Git 忽略。4.x 已核验的私人记录升级后显示为 `stale`，不会自动进入团队目录。原作者检查内容、确认可以共享并提供新的脱敏证据后，才能通过 `knowledge verify` 生成团队记录。

[查看知识库使用说明及完整示例](references/knowledge.md)

## Build the directory plugin

```sh
python3 scripts/build_plugin.py
```

The command creates a ZIP and SHA-256 file in the sibling `releases/` directory. The plugin includes this Skill under `skills/ai-coding-workflow-manager/`, an MIT license, listing metadata, and a square SVG icon. It requires local desktop execution. Hook files inside the Skill are installation templates. The plugin does not register lifecycle hooks.

Upload the `*-plugin.zip` to the [OpenAI plugin submission portal](https://platform.openai.com/plugins). A verified publishing identity and submission permissions are required. Automated scans and directory review determine eligibility for publication.

## 验证与许可

```sh
ruby scripts/workflow_manager_test.rb
ruby assets/generic/Scripts/ai_workflow_test.rb
```

工作流通过业务项目的 Git 仓库共享。管理工具源码按 [MIT License](LICENSE) 开源。
