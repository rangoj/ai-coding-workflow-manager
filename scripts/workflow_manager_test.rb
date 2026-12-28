# frozen_string_literal: true

require "fileutils"
require "minitest/autorun"
require "open3"
require "stringio"
require "tmpdir"
require "yaml"

require_relative "workflow_manager"

class WorkflowManagerTest < Minitest::Test
  def setup
    @skill_root = File.expand_path("..", __dir__)
  end

  def with_repository(agents: true)
    Dir.mktmpdir("workflow-manager-test") do |root|
      system("git", "init", "-q", root)
      File.write(File.join(root, "AGENTS.md"), "# Project rules\n") if agents
      yield root
    end
  end

  # 生命周期测试真实运行内嵌工作流套件一次，其余测试聚焦安装器和真实 Git 行为。
  class LifecycleCLI < AIWorkflowManager::CLI
    private

    # 避免每次准备安装夹具时重复启动整个嵌套测试集。
    def run_workflow_tests(_root)
      true
    end
  end

  # 构造隔离输出的管理器，可选择运行真实工作流测试。
  def cli(full: false, source: @skill_root)
    output = StringIO.new
    error = StringIO.new
    manager = full ? AIWorkflowManager::CLI : LifecycleCLI
    [manager.new(skill_root: source, output: output, error: error), output, error]
  end

  # 在临时仓库检查实际 Git 输出，命令失败不能被误认为输出为空。
  def git(root, *args)
    out, err, status = Open3.capture3("git", "-C", root, *args)
    assert status.success?, err
    out
  end

  # 团队成员在测试夹具中主动提交，生产安装器没有此职责。
  def commit_project(root)
    git(root, "add", ".")
    git(root, "-c", "commit.gpgSign=false", "-c", "user.name=Workflow Test",
        "-c", "user.email=workflow@example.invalid", "commit", "-qm", "baseline")
  end

  # 通过已安装的命令行操作知识，避免直接构造无效的共享条目。
  def knowledge(root, *args)
    output, error, status = Open3.capture3("./Scripts/ai-workflow", "knowledge", *args, chdir: root)
    assert status.success?, error
    output
  end

  # 旧参数不能静默把原先期望私有的数据改成共享。
  def test_install_rejects_local_mode
    with_repository do |root|
      manager, = cli
      assert_equal 2, manager.run(["install", "--target", root, "--local"])
      refute File.exist?(File.join(root, AIWorkflowManager::MANIFEST))
      refute File.exist?(File.join(root, "WORKFLOW.md"))
    end
  end

  # 保留旧知识和运行时数据，升级或卸载均不得暴露给团队。
  def test_legacy_knowledge_stays_ignored_across_upgrades_and_uninstall
    with_repository do |root|
      notes = File.join(root, ".ai-workflow/knowledge")
      FileUtils.mkdir_p(notes)
      File.write(File.join(notes, "note.md"), "original")
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      File.write(File.join(notes, "note.md"), "edited")
      File.write(File.join(notes, ".state.json"), "{}")
      assert_equal 0, manager.run(["update", "--target", root]), error.string
      assert_equal 0, manager.run(["audit", "--target", root]), error.string
      refute_includes File.read(File.join(root, AIWorkflowManager::MANIFEST)), ".ai-workflow/knowledge/"
      assert_equal 0, manager.run(["uninstall", "--target", root, "--apply"]), error.string
      assert_equal "edited", File.read(File.join(notes, "note.md"))
      assert_equal "{}", File.read(File.join(notes, ".state.json"))
      assert system("git", "-C", root, "check-ignore", "-q", ".ai-workflow/knowledge/note.md")
    end
  end

  # 预检也查 Git 索引，工作树里已消失的跟踪知识不能被覆盖。
  def test_install_rejects_tracked_private_knowledge_before_writing
    with_repository do |root|
      relative = ".ai-workflow/knowledge/KB-123456789abc.md"
      path = File.join(root, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "shared")
      assert system("git", "-C", root, "add", "-f", relative)
      File.delete(path)
      manager, _output, error = cli
      assert_equal 2, manager.run(["install", "--target", root])
      assert_includes error.string, relative
      refute File.exist?(File.join(root, "WORKFLOW.md"))
      assert_equal "shared", Open3.capture3("git", "-C", root, "show", ":#{relative}").first
    end
  end

  # 更新及审计都应拒绝被强制加入索引的运行时知识。
  def test_update_and_audit_reject_tracked_private_knowledge
    with_repository do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      relative = ".ai-workflow/knowledge/.history.json"
      path = File.join(root, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "{}")
      assert system("git", "-C", root, "add", "-f", relative)
      assert_equal 1, manager.run(["audit", "--target", root])
      assert_includes error.string, relative
      File.delete(File.join(root, "WORKFLOW.md"))
      assert_equal 2, manager.run(["update", "--target", root])
      refute File.exist?(File.join(root, "WORKFLOW.md"))
      assert_equal "{}", File.read(path)
    end
  end

  # 知识目录或下级条目均不得链接到其他项目。
  def test_knowledge_tree_symlinks_are_rejected_before_changes
    with_repository do |root|
      manager, _output, error = cli
      notes = File.join(root, ".ai-workflow/knowledge")
      FileUtils.mkdir_p(File.dirname(notes))
      File.symlink(root, notes)
      assert_equal 2, manager.run(["install", "--target", root])
      assert_includes error.string, ".ai-workflow/knowledge"
      refute File.exist?(File.join(root, "WORKFLOW.md"))
      File.unlink(notes)
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      FileUtils.mkdir_p(File.join(notes, "nested"))
      File.symlink(root, File.join(notes, "nested/redirect"))
      assert_equal 1, manager.run(["audit", "--target", root])
      assert_includes error.string, ".ai-workflow/knowledge/nested/redirect"
      File.delete(File.join(root, "WORKFLOW.md"))
      assert_equal 2, manager.run(["update", "--target", root])
      refute File.exist?(File.join(root, "WORKFLOW.md"))
    end
  end

  # 共享忽略规则被修改时，审计必须检测尚未创建的历史文件是否会泄漏。
  def test_audit_rejects_unignored_future_knowledge
    with_repository do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      ignore = File.join(root, ".ai-workflow/.gitignore")
      File.open(ignore, "a") { |io| io.puts "\n!/knowledge/.history.json" }
      assert_equal 1, manager.run(["audit", "--target", root])
      assert_includes error.string, ".ai-workflow/knowledge/.history.json"
    end
  end

  # 本地模板被误用为运行目录时，私有知识不得进入其他项目或插件压缩包。
  def test_knowledge_in_template_is_never_distributed
    Dir.mktmpdir("workflow-template") do |source|
      %w[assets scripts agents references packaging LICENSE README.md SKILL.md].each do |relative|
        path = File.join(@skill_root, relative)
        FileUtils.cp_r(path, source) if File.exist?(path)
      end
      relative = ".ai-workflow/knowledge/secret.md"
      note = File.join(source, "assets/generic", relative)
      FileUtils.mkdir_p(File.dirname(note))
      File.write(note, "local-only")
      with_repository do |root|
        manager, = cli(source: source)
        assert_equal 0, manager.run(["install", "--target", root])
        refute File.exist?(File.join(root, relative))
        refute_includes File.read(File.join(root, AIWorkflowManager::MANIFEST)), relative
      end
      if File.file?(File.join(source, "scripts/build_plugin.py")) && system("python3", "--version", out: File::NULL)
        out, err, status = Open3.capture3("python3", "scripts/build_plugin.py", "--output", "release", chdir: source)
        assert status.success?, err
        archive = JSON.parse(out).fetch("archive")
        names, err, status = Open3.capture3("python3", "-m", "zipfile", "-l", archive)
        assert status.success?, err
        refute_includes names, relative
      end
    end
  end

  # 团队安装、审计、验证和卸载保持一致的文件所有权边界。
  def test_install_audit_and_uninstall_lifecycle
    with_repository do |root|
      manager, _output, error = cli(full: true)
      assert_equal 0, manager.run(["install", "--target", root, "--team"]), error.string
      assert File.executable?(File.join(root, "Scripts/ai-workflow"))
      manifest = YAML.safe_load(File.read(File.join(root, AIWorkflowManager::MANIFEST)))
      assert_equal "team", manifest.fetch("mode")
      assert_equal File.basename(root), manifest.fetch("project_name")
      assert_equal "# Project rules\n", File.read(File.join(root, "AGENTS.md"))
      config = YAML.safe_load(File.read(File.join(root, ".ai-workflow/config.yml")), permitted_classes: [], aliases: false)
      assert_equal File.basename(root), config.dig("project", "name")
      assert_equal ["AGENTS.md"], config.dig("doctor", "required_paths")
      assert_includes git(root, "ls-files", "--others", "--exclude-standard").lines(chomp: true), "WORKFLOW.md"

      # 使用系统工具路径，稳定复现尚未安装用户级 OpenSpec CLI 的首次安装。
      doctor_out, _doctor_err, doctor_status = Dir.mktmpdir("workflow-tools") do |bin|
        File.symlink(RbConfig.ruby, File.join(bin, "ruby"))
        %w[git uname].each { |name| File.symlink(Open3.capture3("which", name).first.strip, File.join(bin, name)) }
        Open3.capture3({ "PATH" => bin }, File.join(root, "Scripts/ai-workflow"), "doctor", chdir: root)
      end
      assert_equal 4, doctor_status.exitstatus, doctor_out
      assert_includes doctor_out, "Required command missing: openspec"
      assert_includes doctor_out, "No project validation command configured"
      assert_includes doctor_out, "openspec"
      assert_includes doctor_out, "superpowers"

      assert_empty git(root, "ls-files")
      commit_project(root)
      quick_out, _quick_err, quick_status = Open3.capture3(File.join(root, "Scripts/ai-workflow"), "validate", "--route", "quick", chdir: root)
      assert_equal 0, quick_status.exitstatus, quick_out

      File.write(File.join(root, "source.rb"), "value = 1\n")
      standard_out, _standard_err, standard_status = Open3.capture3(
        File.join(root, "Scripts/ai-workflow"), "validate", "--route", "standard",
        "--harness-evidence", "focused check passed", "--reviewed-by", "reviewer", chdir: root
      )
      assert_equal 3, standard_status.exitstatus
      assert_includes standard_out, "No standard validation commands configured"
      FileUtils.rm_f(File.join(root, "source.rb"))

      auditor, = cli
      assert_equal 0, auditor.run(["audit", "--target", root])

      dry_runner, = cli
      assert_equal 0, dry_runner.run(["uninstall", "--target", root])
      assert File.exist?(File.join(root, "WORKFLOW.md"))

      remover, = cli
      assert_equal 0, remover.run(["uninstall", "--target", root, "--apply"])
      refute File.exist?(File.join(root, "WORKFLOW.md"))
      assert File.exist?(File.join(root, "AGENTS.md"))
    end
  end

  # 团队提交后，另一目录名的新克隆可以直接审计、运行及更新，无须重新初始化工作流。
  def test_team_workflow_follows_project_clone_without_per_checkout_changes
    with_repository(agents: false) do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      File.write(File.join(root, "app.rb"), "# team source\n")
      added = knowledge(root, "add", "--title", "重试策略", "--lesson", "重试次数由应用管理",
                        "--target", "module", "--path", "app.rb")
      id = added[/KB-[a-f0-9]{12}/]
      refute_nil id
      knowledge(root, "verify", id, "--evidence", "回归通过")
      team_note = ".ai-workflow/knowledge/team/#{id}.md"
      private_files = %w[.ai-workflow/logs/test.log .ai-workflow/knowledge/.history.json .ai-workflow/knowledge/KB-123456789abc.md]
      integrations = %w[openspec/config.yaml openspec/changes/feature/proposal.md .agents/skills/openspec-propose/SKILL.md]
      (private_files + integrations).each do |relative|
        path = File.join(root, relative)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "sample\n")
      end
      assert_empty git(root, "ls-files")
      git(root, "add", ".")
      staged = git(root, "ls-files").lines(chomp: true)
      paths = %w[AGENTS.md WORKFLOW.md Scripts/ai-workflow .codex/hooks.json .codex/config.toml
                 .ai-workflow/.gitignore .ai-workflow/config.yml .ai-workflow/install-manifest.yml]
      assert_empty (paths + integrations + [team_note]) - staged
      assert_empty private_files & staged
      assert_equal 0, manager.run(["audit", "--target", root]), error.string
      commit_project(root)
      Dir.mktmpdir("workflow-clone") do |parent|
        clone = File.join(parent, "different project name")
        git(root, "clone", "-q", root, clone)
        paths.each { |path| assert File.file?(File.join(clone, path)), path }
        private_files.each { |path| refute File.exist?(File.join(clone, path)), path }
        assert File.executable?(File.join(clone, "Scripts/ai-workflow"))
        assert_includes knowledge(clone, "search", "重试"), "重试次数由应用管理"
        assert_equal 0, manager.run(["audit", "--target", clone]), error.string
        assert_equal 0, manager.run(["update", "--target", clone]), error.string
        assert_empty git(clone, "status", "--porcelain")
        assert system("./Scripts/ai-workflow", "validate", "--route", "quick", chdir: clone, out: File::NULL)
        before = git(clone, "ls-files", "--stage")
        assert_equal 0, manager.run(["uninstall", "--target", clone, "--apply"]), error.string
        assert_equal before, git(clone, "ls-files", "--stage")
        refute File.exist?(File.join(clone, "WORKFLOW.md"))
        assert_includes git(clone, "diff", "--name-only").lines(chomp: true), "WORKFLOW.md"
        (integrations + [team_note]).each { |path| assert File.file?(File.join(clone, path)), path }
        commit_project(clone)
        assert_equal 0, manager.run(["install", "--target", clone]), error.string
        assert_includes knowledge(clone, "search", "重试"), "重试次数由应用管理"
      end
    end
  end

  # 缺失的入口由安装器生成并纳入团队共享，卸载时可安全删除。
  def test_install_creates_and_manages_agents_when_missing
    with_repository(agents: false) do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      agents = File.join(root, "AGENTS.md")
      assert File.file?(agents)
      assert_includes File.read(agents), File.basename(root)
      assert_includes git(root, "ls-files", "--others", "--exclude-standard").lines(chomp: true), "AGENTS.md"

      remover, = cli
      assert_equal 0, remover.run(["uninstall", "--target", root, "--apply"])
      refute File.exist?(agents)
    end
  end

  # 安装输出继续包含完整的工程约束，不因模式迁移丢失。
  def test_install_distributes_complete_engineering_guardrails
    with_repository do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string

      workflow = File.read(File.join(root, "WORKFLOW.md")).gsub(/\s+/, " ")
      expected_guardrails = [
        "State assumptions, unresolved questions, and material trade-offs",
        "Write only the minimum code required by the current acceptance criteria",
        "Change only what the task requires",
        "Define observable success criteria before implementation",
        "Trust internal code contracts, type-system guarantees, and documented framework invariants",
        "Validate at actual system boundaries",
        "Do not add error handling, fallback behavior, optionality, nil checks, or validation for states proven impossible",
        "Never swallow errors",
        "Do not create a helper, utility, type, protocol, or abstraction for a single use",
        "Fail fast when an internal invariant is violated"
      ]

      expected_guardrails.each do |guardrail|
        assert_includes workflow, guardrail
      end
    end
  end

  # 安装输出和审查角色统一要求属性及方法备注，默认使用中文。
  def test_install_distributes_chinese_comment_contract
    with_repository(agents: false) do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string

      normalize = ->(path) { File.read(File.join(root, path)).gsub(/\s+/, " ") }
      agents = normalize.call("AGENTS.md")
      workflow = normalize.call("WORKFLOW.md")
      task_contract = normalize.call(".ai-workflow/templates/task.md")
      verification_report = normalize.call(".ai-workflow/templates/verification-report.md")
      reviewer = normalize.call(".codex/agents/reviewer.toml")
      test_reviewer = normalize.call(".codex/agents/test-reviewer.toml")

      [agents, workflow, reviewer, test_reviewer].each do |contract|
        assert_includes contract, "every method"
        assert_includes contract, "Chinese by default"
        refute_includes contract, "not a requirement to comment every method"
        refute_includes contract, "do not require comments"
      end
      assert_includes workflow, "simple methods, getters and setters, initializers, and lifecycle methods"
      assert_includes workflow, "Do not retroactively comment untouched historical properties or methods"
      assert_includes workflow, "Missing, incorrect, misleading, or stale comments are correctness findings"
      assert_includes task_contract, "Property/method comment coverage"
      assert_includes verification_report, "Property/method comment review"
      assert_includes reviewer, "Do not request comments that merely translate code"
      assert_includes test_reviewer, "including simple methods and test methods"

    end
  end

  # 既有忽略项无需移除，安装也不改变共享 .gitignore。
  def test_install_preserves_existing_ignore_rules
    with_repository do |root|
      exclude = File.join(root, ".git/info/exclude")
      before = File.read(exclude) + "\n/private-notes/\n"
      File.write(exclude, before)
      File.write(File.join(root, ".gitignore"), "build/\n")
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      assert_equal before, File.read(exclude)
      assert_equal "build/\n", File.read(File.join(root, ".gitignore"))
      FileUtils.mkdir_p(File.join(root, ".codex"))
      File.write(File.join(root, ".codex/unrelated.toml"), "value = true\n")
      refute system("git", "-C", root, "check-ignore", "-q", ".codex/unrelated.toml")
      refute system("git", "-C", root, "check-ignore", "-q", "AGENTS.md")
    end
  end

  # 项目已有入口不归本工具所有，其原有忽略状态保持不变。
  def test_install_preserves_existing_ignored_agents
    with_repository do |root|
      exclude = File.join(root, ".git/info/exclude")
      File.write(exclude, File.read(exclude) + "\n/AGENTS.md\n")
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      assert_equal "# Project rules\n", File.read(File.join(root, "AGENTS.md"))
    end
  end

  # 已有团队入口不修改内容，也不取消 Git 跟踪。
  def test_install_preserves_tracked_agents
    with_repository do |root|
      system("git", "-C", root, "add", "AGENTS.md")
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      assert_equal "# Project rules\n", File.read(File.join(root, "AGENTS.md"))
      assert_includes git(root, "ls-files", "--", "AGENTS.md"), "AGENTS.md"
    end
  end

  # 旧集成配置补齐必要键并保留项目选择。
  def test_update_migrates_legacy_configuration
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      config_path = File.join(root, ".ai-workflow/config.yml")
      config = YAML.safe_load(File.read(config_path), permitted_classes: [], aliases: false)
      config["integrations"].delete("superpowers")
      config["integrations"]["openspec"]["required_skills"] = %w[openspec-propose openspec-verify-change]
      config["doctor"]["required_commands"] -= %w[node openspec]
      config["doctor"]["required_paths"].delete("AGENTS.md")
      File.write(config_path, YAML.dump(config))

      updater, _output, error = cli
      assert_equal 0, updater.run(["update", "--target", root]), error.string
      migrated = YAML.safe_load(File.read(config_path), permitted_classes: [], aliases: false)
      assert migrated["integrations"].key?("openspec")
      assert migrated["integrations"].key?("superpowers")
      refute_includes migrated.dig("doctor", "required_commands"), "openspec"
      assert_includes migrated.dig("doctor", "required_paths"), "AGENTS.md"
      refute_includes migrated.dig("integrations", "openspec", "required_skills"), "openspec-verify-change"
      assert_includes migrated.dig("integrations", "openspec", "required_skills"), "openspec-apply-change"
    end
  end

  # OpenSpec 文档和项目技能均应随团队仓库共享。
  def test_audit_covers_openspec_external_files
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      FileUtils.mkdir_p(File.join(root, "openspec"))
      File.write(File.join(root, "openspec/config.yaml"), "schema: spec-driven\n")
      skill = File.join(root, ".agents/skills/openspec-propose/SKILL.md")
      FileUtils.mkdir_p(File.dirname(skill))
      File.write(skill, "---\nname: openspec-propose\ndescription: test\n---\n")
      marker = File.join(root, ".agents/skills/.openspec-target")
      File.write(marker, "codex\n")

      auditor, _output, error = cli
      assert_equal 0, auditor.run(["audit", "--target", root]), error.string
      %w[openspec/config.yaml .agents/skills/openspec-propose/SKILL.md .agents/skills/.openspec-target].each do |path|
        assert_includes git(root, "ls-files", "--others", "--exclude-standard").lines(chomp: true), path
      end
    end
  end

  # 目标内容冲突时，安装不创建其他工作流文件。
  def test_install_is_atomic_when_a_conflict_exists
    with_repository do |root|
      File.write(File.join(root, "WORKFLOW.md"), "user content\n")
      manager, _output, error = cli
      assert_equal 2, manager.run(["install", "--target", root])
      assert_includes error.string, "WORKFLOW.md"
      refute File.exist?(File.join(root, ".ai-workflow/config.yml"))
      assert_equal "user content\n", File.read(File.join(root, "WORKFLOW.md"))
    end
  end

  # 管理目录的符号链接不能使写入逃离目标仓库。
  def test_install_rejects_symlinked_managed_directory_before_writing
    with_repository do |root|
      outside = Dir.mktmpdir("workflow-manager-outside")
      FileUtils.rm_rf(File.join(root, ".codex"))
      File.symlink(outside, File.join(root, ".codex"))
      manager, _output, error = cli

      assert_equal 2, manager.run(["install", "--target", root])
      assert_includes error.string, "symlink"
      refute File.exist?(File.join(root, ".ai-workflow/config.yml"))
      assert_empty Dir.children(outside)
    ensure
      FileUtils.rm_rf(outside) if outside
    end
  end

  # 悬空入口符号链接同样需要在写入前拒绝。
  def test_install_rejects_dangling_agents_symlink_before_writing
    with_repository(agents: false) do |root|
      outside = File.join(File.dirname(root), "outside-agents-#{File.basename(root)}.md")
      File.symlink(outside, File.join(root, "AGENTS.md"))
      manager, _output, error = cli

      assert_equal 2, manager.run(["install", "--target", root])
      assert_includes error.string, "AGENTS.md"
      refute File.exist?(outside)
      refute File.exist?(File.join(root, ".ai-workflow/config.yml"))
    ensure
      FileUtils.rm_f(outside) if outside
    end
  end

  # 更新预检管理路径，避免改写链接目标。
  def test_update_rejects_symlinked_managed_path_before_writing
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      hook = File.join(root, ".codex/hooks.json")
      outside = File.join(File.dirname(root), "outside-hook-#{File.basename(root)}.json")
      FileUtils.rm_f(hook)
      File.symlink(outside, hook)

      updater, _output, error = cli
      assert_equal 2, updater.run(["update", "--target", root])
      assert_includes error.string, "symlink"
      refute File.exist?(outside)
    ensure
      FileUtils.rm_f(outside) if outside
    end
  end

  # 配置损坏时不能先恢复或修改其他文件。
  def test_update_rejects_invalid_config_before_restoring_managed_files
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      missing = File.join(root, ".codex/hooks/stop_reminder.rb")
      FileUtils.rm_f(missing)
      File.write(File.join(root, ".ai-workflow/config.yml"), "- invalid\n- root\n")

      updater, _output, error = cli
      assert_equal 2, updater.run(["update", "--target", root])
      assert_includes error.string, "root must be a mapping"
      refute File.exist?(missing)
    end
  end

  # 被跟踪但缺失的入口由用户恢复，安装不擅自重建。
  def test_install_rejects_tracked_but_missing_agents_before_writing
    with_repository do |root|
      system("git", "-C", root, "add", "AGENTS.md")
      FileUtils.rm_f(File.join(root, "AGENTS.md"))
      manager, _output, error = cli

      assert_equal 2, manager.run(["install", "--target", root])
      assert_includes error.string, "AGENTS.md"
      refute File.exist?(File.join(root, ".ai-workflow/config.yml"))
    end
  end

  # 已跟踪且内容恰好相同的文件也没有交给安装器管理。
  def test_install_does_not_claim_an_existing_tracked_file
    with_repository do |root|
      source = File.join(@skill_root, "assets/generic/WORKFLOW.md")
      FileUtils.cp(source, File.join(root, "WORKFLOW.md"))
      commit_project(root)
      manager, = cli
      assert_equal 2, manager.run(["install", "--target", root])
      assert_empty git(root, "status", "--porcelain")
      refute File.exist?(File.join(root, AIWorkflowManager::MANIFEST))
    end
  end

  # 预先跟踪的自定义工作流未授权覆盖，安装应在写入前停止。
  def test_install_rejects_conflicting_tracked_workflow_before_writing
    with_repository do |root|
      File.write(File.join(root, "WORKFLOW.md"), "Team instructions")
      system("git", "-C", root, "add", "WORKFLOW.md")
      before = Open3.capture3("git", "-C", root, "diff", "--cached").first
      manager, _output, error = cli
      assert_equal 2, manager.run(["install", "--target", root])
      assert_equal "Team instructions", File.read(File.join(root, "WORKFLOW.md"))
      assert_includes error.string, "conflict WORKFLOW.md"
      refute File.exist?(File.join(root, ".ai-workflow/config.yml"))
      assert_equal before, Open3.capture3("git", "-C", root, "diff", "--cached").first
    end
  end

  # 自定义工作流内容不能被更新或卸载覆盖。
  def test_update_preserves_locally_modified_managed_file
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      commit_project(root)
      File.write(File.join(root, "WORKFLOW.md"), "local customization\n")

      updater, = cli
      refute_equal 0, updater.run(["update", "--target", root])
      assert_equal "local customization\n", File.read(File.join(root, "WORKFLOW.md"))

      remover, = cli
      assert_equal 0, remover.run(["uninstall", "--target", root, "--apply"])
      assert File.exist?(File.join(root, "WORKFLOW.md"))
    end
  end

  # 生成入口追加的项目上下文在更新和卸载时保留。
  def test_adapted_managed_agents_is_valid_and_preserved_on_uninstall
    with_repository(agents: false) do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      agents = File.join(root, "AGENTS.md")
      File.write(agents, File.read(agents) + "\n## Project Context\n\nVerified project fact.\n")

      updater, _output, error = cli
      assert_equal 0, updater.run(["update", "--target", root]), error.string
      auditor, = cli
      assert_equal 0, auditor.run(["audit", "--target", root])

      remover, = cli
      assert_equal 0, remover.run(["uninstall", "--target", root, "--apply"])
      assert File.exist?(agents)
    end
  end

  # 历史入口模板的合法项目上下文仍可识别。
  def test_update_accepts_adapted_agents_from_previous_template
    with_repository(agents: false) do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      agents = File.join(root, "AGENTS.md")
      previous_template = File.read(agents).sub(/\n## Code Comments\n.*?(?=\n## Specification And Method)/m, "")
      adapted = previous_template + "\n## Project Context\n\nVerified project fact.\n"
      File.write(agents, adapted)

      updater, _output, error = cli
      assert_equal 0, updater.run(["update", "--target", root]), error.string
      assert_equal adapted, File.read(agents)
      auditor, = cli
      assert_equal 0, auditor.run(["audit", "--target", root])
    end
  end

  # 空入口不满足工作流契约，不能声明更新成功。
  def test_invalid_managed_agents_adaptation_fails_update_and_audit
    with_repository(agents: false) do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      File.write(File.join(root, "AGENTS.md"), "")

      updater, = cli
      refute_equal 0, updater.run(["update", "--target", root])
      assert_empty File.read(File.join(root, "AGENTS.md"))
      auditor, = cli
      assert_equal 1, auditor.run(["audit", "--target", root])
    end
  end

  # 只堆砌关键字的入口不视为完整协作契约。
  def test_marker_only_agents_adaptation_fails_update_and_audit
    with_repository(agents: false) do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      File.write(
        File.join(root, "AGENTS.md"),
        "WORKFLOW.md Route Validation Harness OpenSpec Superpowers ./Scripts/ai-workflow validate\n"
      )

      updater, = cli
      refute_equal 0, updater.run(["update", "--target", root])
      auditor, = cli
      assert_equal 1, auditor.run(["audit", "--target", root])
    end
  end

  # 已转交 Git 管理的入口缺失时报告失败，不自动恢复。
  def test_update_fails_when_git_owned_agents_is_missing
    with_repository(agents: false) do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      system("git", "-C", root, "add", "-f", "AGENTS.md")
      FileUtils.rm_f(File.join(root, "AGENTS.md"))

      updater, = cli
      refute_equal 0, updater.run(["update", "--target", root])
      refute File.exist?(File.join(root, "AGENTS.md"))
    end
  end

  # 入口已进入索引后，卸载不能删除或撤销暂存内容。
  def test_uninstall_preserves_agents_after_git_takes_ownership
    with_repository(agents: false) do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      agents = File.join(root, "AGENTS.md")
      system("git", "-C", root, "add", "-f", "AGENTS.md")

      remover, = cli
      assert_equal 0, remover.run(["uninstall", "--target", root, "--apply"])
      assert File.exist?(agents)
      assert_includes git(root, "diff", "--cached", "--name-only", "--", "AGENTS.md"), "AGENTS.md"
    end
  end

  # 团队尚未提交的文件被忽略时，安装器不能声称可以共享。
  def test_audit_rejects_ignored_workflow_file
    with_repository do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      exclude = File.join(root, ".git/info/exclude")
      File.open(exclude, "a") { |io| io.puts "\n/WORKFLOW.md" }
      assert_equal 1, manager.run(["audit", "--target", root])
      assert_includes error.string, "WORKFLOW.md"
    end
  end

  # 即使项目尚未初始化 OpenSpec，也应提前发现忽略规则冲突。
  def test_audit_rejects_ignored_future_openspec_paths
    with_repository do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      File.write(File.join(root, ".gitignore"), "/openspec/changes/\n")
      assert_equal 1, manager.run(["audit", "--target", root])
      assert_includes error.string, "openspec/changes/"
    end
  end

  # 审计拒绝重定向到仓库外的 OpenSpec 根目录。
  def test_audit_rejects_symlinked_openspec_root
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      outside = Dir.mktmpdir("workflow-openspec-outside")
      File.write(File.join(outside, "config.yaml"), "schema: spec-driven\n")
      File.symlink(outside, File.join(root, "openspec"))

      auditor, _output, error = cli
      assert_equal 1, auditor.run(["audit", "--target", root])
      assert_includes error.string, "openspec"
    ensure
      FileUtils.rm_rf(outside) if outside
    end
  end


  # .agents 本身也可能是外部目录的链接。
  def test_audit_rejects_symlinked_agents_parent
    with_repository do |root|
      manager, _output, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      Dir.mktmpdir("workflow-external-skills") do |outside|
        File.symlink(outside, File.join(root, ".agents"))
        assert_equal 1, manager.run(["audit", "--target", root])
        assert_includes error.string, ".agents"
      end
    end
  end

  # 嵌套变更和技能目录中的符号链接同样需要报告。
  def test_audit_rejects_nested_openspec_and_skill_symlinks
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      outside = Dir.mktmpdir("workflow-openspec-nested")
      change = File.join(outside, "change")
      skill = File.join(outside, "skill")
      FileUtils.mkdir_p(change)
      FileUtils.mkdir_p(skill)
      File.write(File.join(change, "proposal.md"), "# Proposal\n")
      File.write(File.join(skill, "SKILL.md"), "---\nname: openspec-propose\ndescription: test\n---\n\n# Skill\n")
      FileUtils.mkdir_p(File.join(root, "openspec/changes"))
      FileUtils.mkdir_p(File.join(root, ".agents/skills"))
      File.symlink(change, File.join(root, "openspec/changes/add-feature"))
      File.symlink(skill, File.join(root, ".agents/skills/openspec-propose"))

      auditor, _output, error = cli
      assert_equal 1, auditor.run(["audit", "--target", root])
      assert_includes error.string, "openspec/changes/add-feature"
      assert_includes error.string, ".agents/skills/openspec-propose"
    ensure
      FileUtils.rm_rf(outside) if outside
    end
  end

  # 更新只移除旧个人排除块，保留其前后的用户规则。
  def test_update_removes_legacy_personal_exclusion_block
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      exclude = File.join(root, ".git/info/exclude")
      File.write(
        exclude,
        File.read(exclude) + "\n#{AIWorkflowManager::LEGACY_EXCLUDE_BEGIN}\n/WORKFLOW.md\n#{AIWorkflowManager::LEGACY_EXCLUDE_END}\n"
      )

      auditor, _output, error = cli
      assert_equal 1, auditor.run(["audit", "--target", root])

      updater, _output, error = cli
      assert_equal 0, updater.run(["update", "--target", root]), error.string
      refute_includes File.read(exclude), AIWorkflowManager::LEGACY_EXCLUDE_BEGIN
      refute_includes File.read(exclude), AIWorkflowManager::LOCAL_EXCLUDE_BEGIN
      final_auditor, = cli
      assert_equal 0, final_auditor.run(["audit", "--target", root])
    end
  end

  # 用户关闭的集成不因配置迁移被重新启用。
  def test_update_preserves_disabled_openspec_without_requiring_commands
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      config_path = File.join(root, ".ai-workflow/config.yml")
      config = YAML.safe_load(File.read(config_path), permitted_classes: [], aliases: false)
      config["integrations"]["openspec"]["required"] = false
      config["doctor"]["required_commands"] |= %w[node openspec]
      File.write(config_path, YAML.dump(config))

      updater, _output, error = cli
      assert_equal 0, updater.run(["update", "--target", root]), error.string
      migrated = YAML.safe_load(File.read(config_path), permitted_classes: [], aliases: false)
      assert_equal false, migrated.dig("integrations", "openspec", "required")
      refute_includes migrated.dig("doctor", "required_commands"), "node"
      refute_includes migrated.dig("doctor", "required_commands"), "openspec"
    end
  end

  # 卸载不能沿管理目录符号链接删除外部内容。
  def test_uninstall_rejects_symlinked_managed_ancestor_before_deleting
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      outside = Dir.mktmpdir("workflow-manager-uninstall")
      external_codex = File.join(outside, "managed-codex")
      FileUtils.mv(File.join(root, ".codex"), external_codex)
      File.symlink(external_codex, File.join(root, ".codex"))

      remover, _output, error = cli
      assert_equal 2, remover.run(["uninstall", "--target", root, "--apply"])
      assert_includes error.string, "symlink"
      assert File.exist?(File.join(external_codex, "hooks.json"))
      assert File.exist?(File.join(root, "WORKFLOW.md"))
    ensure
      FileUtils.rm_rf(outside) if outside
    end
  end

  # 排除文件不安全时，卸载在删除前停止。
  def test_uninstall_rejects_symlinked_git_exclude_before_deleting
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      exclude = File.join(root, ".git/info/exclude")
      outside = File.join(File.dirname(root), "outside-exclude-#{File.basename(root)}")
      File.write(outside, "external\n")
      FileUtils.rm_f(exclude)
      File.symlink(outside, exclude)

      remover, _output, error = cli
      assert_equal 2, remover.run(["uninstall", "--target", root, "--apply"])
      assert_includes error.string, "symlink"
      assert File.exist?(File.join(root, "WORKFLOW.md"))
      assert File.exist?(File.join(root, AIWorkflowManager::MANIFEST))
      assert_equal "external\n", File.read(outside)
    ensure
      FileUtils.rm_f(outside) if outside
    end
  end

  # 安装清单不能借未知路径扩大删除范围。
  def test_uninstall_rejects_unknown_manifest_path_before_deleting
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      git_config = File.join(root, ".git/config")
      manifest_path = File.join(root, AIWorkflowManager::MANIFEST)
      manifest = YAML.safe_load(File.read(manifest_path), permitted_classes: [], aliases: false)
      manifest.fetch("files")[".git/config"] = Digest::SHA256.file(git_config).hexdigest
      File.write(manifest_path, YAML.dump(manifest))

      remover, _output, error = cli
      assert_equal 2, remover.run(["uninstall", "--target", root, "--apply"])
      assert_includes error.string, "unsafe managed path"
      assert File.file?(git_config)
      assert File.file?(File.join(root, "WORKFLOW.md"))
    end
  end

  # 审计拒绝路径穿越形式的伪造清单。
  def test_audit_rejects_manifest_path_traversal
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      manifest_path = File.join(root, AIWorkflowManager::MANIFEST)
      manifest = YAML.safe_load(File.read(manifest_path), permitted_classes: [], aliases: false)
      manifest.fetch("files")["../outside"] = "0" * 64
      File.write(manifest_path, YAML.dump(manifest))

      auditor, _output, error = cli
      assert_equal 2, auditor.run(["audit", "--target", root])
      assert_includes error.string, "unsafe managed path"
    end
  end

  # 审计拒绝清单声称拥有的业务文件。
  def test_audit_rejects_unowned_manifest_path
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      manifest_path = File.join(root, AIWorkflowManager::MANIFEST)
      manifest = YAML.safe_load(File.read(manifest_path), permitted_classes: [], aliases: false)
      manifest.fetch("files")["README.md"] = "0" * 64
      File.write(manifest_path, YAML.dump(manifest))

      auditor, _output, error = cli
      assert_equal 2, auditor.run(["audit", "--target", root])
      assert_includes error.string, "unknown managed path README.md"
    end
  end

  # 非法校验值不能触发文件恢复或更新。
  def test_update_rejects_invalid_manifest_checksum_before_writing
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      workflow = File.join(root, "WORKFLOW.md")
      manifest_path = File.join(root, AIWorkflowManager::MANIFEST)
      manifest = YAML.safe_load(File.read(manifest_path), permitted_classes: [], aliases: false)
      manifest.fetch("files")["WORKFLOW.md"] = "not-a-sha256"
      File.write(manifest_path, YAML.dump(manifest))
      FileUtils.rm_f(workflow)

      updater, _output, error = cli
      assert_equal 2, updater.run(["update", "--target", root])
      assert_includes error.string, "invalid checksum for WORKFLOW.md"
      refute File.exist?(workflow)
    end
  end

  # 外部 OpenSpec 文件不由工作流管理器卸载。
  def test_uninstall_preserves_external_openspec_files
    with_repository do |root|
      installer, = cli
      assert_equal 0, installer.run(["install", "--target", root])
      config = File.join(root, "openspec/config.yaml")
      FileUtils.mkdir_p(File.dirname(config))
      File.write(config, "schema: spec-driven\n")

      remover, = cli
      assert_equal 0, remover.run(["uninstall", "--target", root, "--apply"])
      assert File.exist?(config)
      assert_includes git(root, "ls-files", "--others", "--exclude-standard").lines(chomp: true), "openspec/config.yaml"
    end
  end

  # 模拟 4.1 缺少团队清单元数据、嵌套忽略规则且仍使用 info/exclude 的安装。
  def test_update_migrates_local_install_without_exposing_data
    with_repository do |root|
      manager, _out, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      exclude = File.join(root, ".git/info/exclude")
      old_block = <<~BLOCK
        # BEGIN ai-coding-workflow-manager (local)
        /WORKFLOW.md
        /.ai-workflow/
        /openspec/
        /.agents/skills/openspec-*/
        # END ai-coding-workflow-manager (local)
      BLOCK
      File.write(exclude, "/notes/\n#{old_block}/scratch/\n")
      manifest_path = File.join(root, AIWorkflowManager::MANIFEST)
      manifest = YAML.safe_load(File.read(manifest_path))
      manifest.delete("mode")
      manifest.delete("project_name")
      manifest["manager_version"] = "4.1.0"
      manifest.fetch("files").delete(".ai-workflow/.gitignore")
      File.delete(File.join(root, ".ai-workflow/.gitignore"))
      File.write(manifest_path, YAML.dump(manifest))
      private_paths = %w[.ai-workflow/knowledge/KB-abcdef123456.md .ai-workflow/knowledge/.history.json .ai-workflow/logs/project-1.log]
      private_paths.each do |file|
        path = File.join(root, file)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "retained")
      end

      assert_equal 0, manager.run(["update", "--target", root]), error.string
      assert_equal "/notes/\n/scratch/\n", File.read(exclude)
      current = YAML.safe_load(File.read(manifest_path))
      assert_equal "team", current.fetch("mode")
      assert_equal File.basename(root), current.fetch("project_name")
      assert_empty git(root, "ls-files")
      visible = git(root, "ls-files", "--others", "--exclude-standard").lines(chomp: true)
      assert_empty private_paths & visible
      private_paths.each { |file| assert_equal "retained", File.read(File.join(root, file)) }
      assert_includes visible, "WORKFLOW.md"
      assert_includes visible, ".ai-workflow/.gitignore"
      commit_project(root)
      assert_equal 0, manager.run(["update", "--target", root]), error.string
      assert_empty git(root, "status", "--porcelain")
      assert_equal "/notes/\n/scratch/\n", File.read(exclude)
    end
  end

  # 已提交的旧模板可依据清单校验值升级，更新只修改工作树。
  def test_update_replaces_unchanged_tracked_template_without_staging
    with_repository do |root|
      manager, _out, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      workflow = File.join(root, "WORKFLOW.md")
      current = File.read(workflow)
      File.write(workflow, "old template\n")
      manifest_path = File.join(root, AIWorkflowManager::MANIFEST)
      manifest = YAML.safe_load(File.read(manifest_path))
      manifest.fetch("files")["WORKFLOW.md"] = Digest::SHA256.file(workflow).hexdigest
      File.write(manifest_path, YAML.dump(manifest))
      commit_project(root)
      before = git(root, "ls-files", "--stage")
      assert_equal 0, manager.run(["update", "--target", root]), error.string
      assert_equal current, File.read(workflow)
      assert_equal before, git(root, "ls-files", "--stage")
      assert_equal 0, manager.run(["audit", "--target", root]), error.string
      assert_includes git(root, "diff", "--name-only").lines(chomp: true), "WORKFLOW.md"
    end
  end

  # 已提交后修改的内容和仅在索引中变动的文件都不应被卸载带走。
  def test_uninstall_preserves_modified_tracked_files_and_staged_changes
    with_repository do |root|
      manager, _out, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      commit_project(root)
      staged = File.join(root, "WORKFLOW.md")
      original = File.read(staged)
      File.write(staged, "staged edit")
      git(root, "add", "WORKFLOW.md")
      File.write(staged, original)
      config = File.join(root, AIWorkflowManager::CONFIG)
      File.open(config, "a") { |file| file.puts "# team edit" }
      before = git(root, "ls-files", "--stage")
      assert_equal 0, manager.run(["uninstall", "--target", root, "--apply"]), error.string
      assert_equal before, git(root, "ls-files", "--stage")
      assert_equal original, File.read(staged)
      assert_includes File.read(config), "# team edit"
    end
  end

  # 完全卸载恢复用户排除内容，预览模式不能改写排除文件。
  def test_uninstall_cleans_only_own_ignore_block
    with_repository do |root|
      exclude = File.join(root, ".git/info/exclude")
      original = File.read(exclude) + "\n/private-notes/\n"
      File.write(exclude, original)
      manager, = cli
      assert_equal 0, manager.run(["install", "--target", root])
      installed = File.read(exclude)
      assert_equal 0, manager.run(["uninstall", "--target", root])
      assert_equal installed, File.read(exclude)
      assert_equal 0, manager.run(["uninstall", "--target", root, "--apply"])
      assert_equal original, File.read(exclude)
    end
  end

  # 自定义文件卸载后继续可见，不能抹去团队维护的更改。
  def test_uninstall_keeps_modified_files_visible
    with_repository do |root|
      manager, = cli
      assert_equal 0, manager.run(["install", "--target", root])
      File.write(File.join(root, "WORKFLOW.md"), "personal configuration\n")
      assert_equal 0, manager.run(["uninstall", "--target", root, "--apply"])
      assert_equal "personal configuration\n", File.read(File.join(root, "WORKFLOW.md"))
      assert_includes git(root, "ls-files", "--others", "--exclude-standard").lines(chomp: true), "WORKFLOW.md"
      refute_includes File.read(File.join(root, ".git/info/exclude")), AIWorkflowManager::LOCAL_EXCLUDE_BEGIN
    end
  end

  # 排除文件路径被重定向时，必须在安装任何文件之前拒绝执行。
  def test_install_rejects_symlinked_exclude_before_writing
    with_repository do |root|
      Dir.mktmpdir("exclude-outside") do |outside|
        target = File.join(outside, "exclude")
        File.write(target, "user rules\n")
        path = File.join(root, ".git/info/exclude")
        FileUtils.rm_f(path)
        File.symlink(target, path)
        manager, _out, error = cli
        assert_equal 2, manager.run(["install", "--target", root])
        assert_includes error.string, "symlink"
        refute File.exist?(File.join(root, "WORKFLOW.md"))
        assert_equal "user rules\n", File.read(target)
      end
    end
  end

  # linked worktree 的 .git 是文件，应使用 Git 返回的实际元数据路径。
  def test_install_in_linked_worktree
    with_repository do |root|
      system("git", "-C", root, "add", "AGENTS.md")
      commit_project(root)
      Dir.mktmpdir("workflow-worktree") do |parent|
        tree = File.join(parent, "checkout")
        assert system("git", "-C", root, "worktree", "add", "-q", "-b", "team-workflow", tree)
        manager, _out, error = cli
        assert_equal 0, manager.run(["install", "--target", tree]), error.string
        assert File.file?(File.join(tree, ".git"))
        assert_includes git(tree, "ls-files", "--others", "--exclude-standard").lines(chomp: true), "WORKFLOW.md"
        assert_empty git(root, "status", "--porcelain")
      end
    end
  end

  # 迁移一个工作树时不能解除另一个工作树里旧版知识的保护。
  def test_legacy_exclusions_protect_other_worktrees_until_migrated
    with_repository do |root|
      commit_project(root)
      Dir.mktmpdir("workflow-worktree") do |parent|
        tree = File.join(parent, "checkout")
        git(root, "worktree", "add", "-q", "-b", "migrate", tree)
        exclude = File.join(root, ".git/info/exclude")
        original = "#{AIWorkflowManager::LOCAL_EXCLUDE_BEGIN}\n/.ai-workflow/\n#{AIWorkflowManager::LOCAL_EXCLUDE_END}\n"
        File.write(exclude, original)
        private_note = ".ai-workflow/knowledge/KB-000000000000.md"
        FileUtils.mkdir_p(File.dirname(File.join(tree, private_note)))
        File.write(File.join(tree, private_note), "private")
        manager, _output, error = cli
        refute_equal 0, manager.run(["install", "--target", root])
        assert_includes error.string, "worktree"
        assert_equal original, File.read(exclude)
        assert_empty git(tree, "status", "--porcelain")
        assert_equal 0, manager.run(["install", "--target", tree]), error.string
        assert_equal 0, manager.run(["update", "--target", root]), error.string
        assert_empty File.read(exclude)
        assert system("git", "-C", tree, "check-ignore", "-q", private_note)
      end
    end
  end

  # 校验日志不在安装清单内，但卸载后仍属于本机私有数据。
  def test_uninstall_keeps_logs_ignored
    with_repository do |root|
      manager, = cli
      assert_equal 0, manager.run(["install", "--target", root])
      logs = File.join(root, ".ai-workflow/logs")
      FileUtils.mkdir_p(logs)
      File.write(File.join(logs, "project.log"), "local validation output\n")
      assert_equal 0, manager.run(["uninstall", "--target", root, "--apply"])
      assert File.file?(File.join(logs, "project.log"))
      assert system("git", "-C", root, "check-ignore", "-q", ".ai-workflow/logs/project.log")
    end
  end

  # 标记损坏时不能尝试修复并吞掉用户维护的忽略规则。
  def test_install_rejects_incomplete_ignore_block_before_writing
    with_repository do |root|
      exclude = File.join(root, ".git/info/exclude")
      original = File.read(exclude) + AIWorkflowManager::LOCAL_EXCLUDE_BEGIN + "\n/user-file\n"
      File.write(exclude, original)
      manager, _out, error = cli
      assert_equal 2, manager.run(["install", "--target", root])
      assert_includes error.string, "exclude"
      refute File.exist?(File.join(root, "WORKFLOW.md"))
      assert_equal original, File.read(exclude)
    end
  end

  # 两个历史版本的排除块嵌套时，不能可靠判断用户规则的边界。
  def test_install_rejects_nested_exclusion_blocks
    with_repository do |root|
      exclude = File.join(root, ".git/info/exclude")
      original = [AIWorkflowManager::LOCAL_EXCLUDE_BEGIN, AIWorkflowManager::LEGACY_EXCLUDE_BEGIN,
                  AIWorkflowManager::LEGACY_EXCLUDE_END, "/user-file", AIWorkflowManager::LOCAL_EXCLUDE_END].join("\n")
      File.write(exclude, original)
      manager, = cli
      assert_equal 2, manager.run(["install", "--target", root])
      assert_equal original, File.read(exclude)
      refute File.exist?(File.join(root, "WORKFLOW.md"))
    end
  end

  # 旧版个人入口迁移为共享入口时，保留项目追加的上下文。
  def test_update_preserves_adapted_local_agents
    with_repository(agents: false) do |root|
      manager, _out, error = cli
      assert_equal 0, manager.run(["install", "--target", root]), error.string
      path = File.join(root, "AGENTS.md")
      current = File.read(path)
      local_intro = <<~INTRO
        The workflow manager created this repository instruction entry because the
        project did not already provide `AGENTS.md`. This generated entry and the other
        installed workflow definitions are personal files excluded through
        `.git/info/exclude`. Do not add them to project commits; other team members
        install their own workflow. Preserve an existing project-owned `AGENTS.md`.
      INTRO
      context = "\n## Project Context\n\nProject facts.\n"
      legacy = current.sub(/(?<=\n\n).*?(?=\n\n## Required Context)/m, local_intro.chomp)
      refute_equal current, legacy
      File.write(path, legacy + context)
      manifest_path = File.join(root, AIWorkflowManager::MANIFEST)
      manifest = YAML.safe_load(File.read(manifest_path))
      manifest.fetch("files")["AGENTS.md"] = Digest::SHA256.hexdigest(legacy)
      File.write(manifest_path, YAML.dump(manifest))
      assert_equal 0, manager.run(["update", "--target", root]), error.string
      assert_equal current + context, File.read(path)
      assert_includes git(root, "ls-files", "--others", "--exclude-standard").lines(chomp: true), "AGENTS.md"
      assert_equal 0, manager.run(["audit", "--target", root]), error.string
    end
  end
end
