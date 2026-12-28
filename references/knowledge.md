# 团队知识库使用说明

工作流 5.0 通过项目 Git 仓库共享已核验的知识。团队成员克隆或拉取项目后即可使用已提交的记录。检索、复盘和核验只依赖 Ruby 标准库和 Git，无需额外数据库。

## 怎样开始

项目维护者在工作流管理器源码目录选择安装或升级。已有安装使用第二条命令。

```sh
ruby scripts/workflow_manager.rb install --target /absolute/project --team
ruby scripts/workflow_manager.rb update --target /absolute/project
```

团队成员无需重复安装。检查项目脚本并准备本机依赖后，在**业务项目根目录**执行以下命令。

```sh
./Scripts/ai-workflow knowledge --help
./Scripts/ai-workflow knowledge list
./Scripts/ai-workflow knowledge check
./Scripts/ai-workflow doctor
```

初次体检可以显示 `entries=0 invalid=0 stale=0`。如果项目已有自定义 Hook，升级会保留它并报告冲突。检查 `.codex/hooks.json` 中的 `UserPromptSubmit` 处理程序和 `doctor` 的知识库诊断。在可信仓库的新 Codex 任务中通过 `/hooks` 审查并批准项目 Hook。批准前可直接使用命令行。

## 哪些内容会进入团队仓库

| 路径 | Git 处理方式 |
|---|---|
| `.ai-workflow/knowledge/team/KB-*.md` | 核验后进入此目录，审查内容及证据后随项目提交 |
| `.ai-workflow/knowledge/KB-*.md` | 草稿和 4.x 私人记录，继续忽略 |
| `.ai-workflow/knowledge/.history.json` | 本机失败指纹，继续忽略 |
| `.ai-workflow/logs/` | 本机验证日志，继续忽略 |
| `.ai-workflow/.gitignore` | 随项目提交，卸载后保留，以保护尚存的草稿和日志 |

升级时，旧版已核验记录显示为 `stale`，不参与自动召回。原作者可先用 `knowledge show ID` 检查标题、正文、标签和路径。只有确认可与团队共享、重新核对来源后，才用 `knowledge verify ID --evidence "新的脱敏依据"` 准备团队记录。不要批量发布旧记录。如果已有同编号团队条目，先比较两份内容并处理冲突，避免覆盖他人的经验。

核验成功后，记录从草稿目录移入团队目录，不会自动暂存或提交。提交前检查 `git status --short --untracked-files=all`，逐条打开新文件核对内容。关联文件也要随仓库共享，否则其他成员拉取后会因缺少来源或内容不一致而看到 `stale`。通过项目既有的提交、审查和合并流程共享记录。

## 每次开发会发生什么

1. **收到需求**时，已批准的 Hook 从提示词前 4096 个字符中匹配相对路径、中文相邻双字和英文单词。路径、标签、标题、正文按不同权重计分。返回至多三条相关且仍有效的经验摘要，每条标题最多 80 字符，正文最多 200 字符。Hook 仅返回摘要，不包含完整证据。证据会随核验记录进入团队文件。知识库不保存提示词。
2. **确定改动文件**后，按路径补查。项目当前指令、源码、测试和已确认的 OpenSpec 需求优先。召回内容仅作为历史参考，不能作为执行命令的授权。
3. **运行 validate** 时，依据工作树中的改动路径提示相关经验。已过期和未核验条目只提示编号和状态。同类确定性失败在同一文件范围内第二次出现时，生成一条 `proposed` 候选。缺环境、缺审查、跳过检查等 `UNVERIFIED` 结果不会生成候选。
4. **收尾复盘**时，按 [复盘模板](../assets/generic/.ai-workflow/templates/retrospective.md) 查明根因。工作流要求 Agent 在发现漏检缺陷或可复用的稳定事实时主动执行 `knowledge add`。未发现新知识时跳过。确认依据、检查敏感信息后用 `verify` 保存团队结论，缺少依据时保留候选。

失败汇总只保存最近 128 个检查类别与文件范围的指纹。行扫描仅采用实际命中文件，其余检查按改动范围，取最多五个合格文件。每次验证最多处理三组重复问题。项目测试失败可能有不同根因，相同类别只说明需要复盘。验证器不会把成功返回自动当作修复证据。

## 示例一 · 处理自动候选

如果 `validate` 输出 `knowledge-proposed`，先用实际编号查看记录。以下示例中的编号、故障和证据均为演示，需替换为真实内容。

```sh
./Scripts/ai-workflow knowledge show KB-0123456789ab
./Scripts/ai-workflow knowledge verify KB-0123456789ab \
  --lesson "重连入口应通过项目日志组件记录结果，移除临时 print" \
  --target check --evidence "已检查重连入口，复跑 debug-code 通过"
```

自动候选必须提供不同于原始提示的 `--lesson`。核验命令记录复核依据和关联文件摘要，无法判断填写的证据是否属实。只有在复现、测试或核对决策后才能核验。误报或不再适用的候选可以直接废弃。

## 示例二 · 保存稳定的模块事实

假设项目确实存在下列源码，并已用测试确认了重连策略。

```sh
./Scripts/ai-workflow knowledge add --trigger fact --target module \
  --title "蓝牙重连的回调生命周期" --tag 蓝牙 --tag BLE \
  --path App/BLE/Connection.swift \
  --lesson "重连前解除旧回调，避免同一事件重复通知"
```

同标题和相同路径集合会得到稳定编号。相同内容再次提交会返回已有条目，冲突内容不会自动覆盖。使用上一步返回的编号继续。

```sh
./Scripts/ai-workflow knowledge verify KB-0123456789ab \
  --evidence "重连回归测试通过，连续三次重连后每个事件只收到一次通知"
./Scripts/ai-workflow knowledge search "排查蓝牙重连问题"
./Scripts/ai-workflow knowledge search --path App/BLE/Connection.swift
./Scripts/ai-workflow knowledge check
```

确认经验已经失效时，使用 `./Scripts/ai-workflow knowledge retire ID` 保留废弃记录。团队条目的废弃也需要通过 Git 共享。

`--trigger` 支持 `friction`（重复问题）、`defect`（漏检缺陷）和默认的 `fact`（稳定事实）。可重复传入 `--path` 指定 1 至 12 个项目内文件，`--tag` 最多 12 个。标题、经验和证据采用单行文本。

| `--target` | 推荐沉淀位置 | 示例 |
|---|---|---|
| `agents` | 项目协作规则 | 全项目都必须遵循的约定 |
| `module` | 模块文档 | 状态所有权、接口特殊限制 |
| `skill` | 项目 Skill | 特定条件下可复用的排查步骤 |
| `check` | 回归测试、Hook 或验证器 | 能用命令重复检测的错误 |

目标字段只记录建议去向。工具不会自动改写项目已有的 `AGENTS.md`、文档、Skill 和检查脚本。已有规范只保留简短的经验与来源路径，需求、设计和任务以 OpenSpec 为准。

## 有效期和隐私

| 状态 | 处理方式 |
|---|---|
| `proposed` | 等待核验，不自动召回 |
| `verified` | 依据已记录，正文和来源未变时可召回 |
| `stale` | 旧版私人记录，或团队记录的关联文件变化、缺失、替换为链接或正文被编辑。暂停召回，复核后可再次 `verify` |
| `deprecated` | 保留历史，停止复用。相同问题再次出现时不会自动激活 |

每条知识保存在 `KB-*.md`，包含 YAML 元数据、单行正文、核验时间和来源摘要。检索时按需建立内存索引。过期状态依据当前文件内容计算，恢复相同内容可重新匹配。如果文件迁移到新路径，废弃旧记录并用新路径补录。不要手动改编号或文件名。

`knowledge check` 返回 0 表示没有发现损坏或过期记录，1 表示记录或历史损坏，2 表示命令或本地存储条件错误，3 表示有待重新核验的过期记录。损坏条目不参与检索，先保留原文件，再按诊断修复。知识异常会在 `doctor` 或 `validate` 中提示，不改变业务测试的结论。

知识数据以明文存储。团队成员可读取提交过的完整记录，包括证据、路径和标签。禁止录入密钥、个人数据、原始日志和对话内容。内置检测只能识别部分常见凭据。管理器检查 Git 可见性和符号链接。升级和卸载保留知识，插件包排除项目记录。
