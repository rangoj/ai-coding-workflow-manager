# frozen_string_literal: true

require_relative "knowledge_test_helper"
require_relative "../ai_workflow/runner"

class KnowledgeTest < Minitest::Test
  include KnowledgeTestHelper

  # 使用独立仓库，避免把测试知识写入真实项目。
  def with_project
    with_root do |root|
      @root = root
      @exclude = initialize_knowledge_repository(root)
      @base = File.join(root, ".ai-workflow/knowledge")
      @source = File.join(root, "App.swift")
      @team = File.join(@base, "team")
      File.write(@source, "let version = 1")
      yield
    end
  end

  # 经由用户实际使用的入口验证输出、退出状态和磁盘副作用。
  def run_kb(*args, code: 0)
    io = StringIO.new
    status = AIWorkflow::Runner.new(root: @root, output: io, error: io).run(["knowledge"] + args)
    assert_equal code, status, io.string
    io.string
  end

  # 创建带有来源路径的业务事实，提取 CLI 分配的稳定编号。
  def propose(lesson = "返回直播间时保留原播放状态", code: 0)
    text = run_kb("add", "--title", "分享返回", "--path", "App.swift", "--tag", "直播",
                  "--target", "module", "--lesson", lesson, code: code)
    id = text[/KB-[a-f0-9]{12}/]
    refute_nil id if code.zero?
    id
  end

  # 候选不能出现在检索中，验证后才可复用，废弃后不再被同一提案激活。
  def test_lifecycle_and_idempotent_capture
    with_project do
      id = propose
      assert_equal id, propose
      assert_includes run_kb("list"), "proposed"
      refute_includes run_kb("search", "直播"), id
      run_kb("verify", id, "--evidence", "  ", code: 2)
      run_kb("verify", id, "--evidence", "iPhone 复现并回归通过")
      assert_includes run_kb("search", "直播"), "保留原播放状态"
      assert_includes run_kb("show", id), "iPhone 复现并回归通过"
      assert_includes run_kb("search", "--path", "App.swift"), id
      propose("改成返回时停止播放", code: 2)
      assert_includes run_kb("show", id), "保留原播放状态"
      run_kb("retire", id)
      assert_equal id, propose
      assert_includes run_kb("list"), "deprecated"
      refute_includes run_kb("search", "直播"), id
    end
  end

  # 真实提交与克隆仅传播已复核结论，已跟踪的经验仍可复核、废弃。
  def test_team_knowledge_survives_clone_without_private_data
    with_project do
      id = propose
      draft = File.join(@base, "#{id}.md")
      shared = File.join(@team, "#{id}.md")
      assert File.file?(draft)
      assert system("git", "-C", @root, "check-ignore", "-q", draft)
      run_kb("verify", id, "--evidence", "v1")
      assert File.file?(shared)
      refute File.exist?(draft)
      run_kb("add", "--title", "草稿", "--lesson", "草稿未核验", "--target", "agents", "--path", "App.swift")
      File.write(File.join(@base, ".history.json"), "{}")
      commit_fixture(@root)
      Dir.mktmpdir do |clone|
        assert system("git", "clone", "-q", @root, clone)
        @root = clone
        assert_equal ["team"], Dir.children(File.join(clone, ".ai-workflow/knowledge"))
        assert_includes run_kb("search", "直播"), id
        run_kb("verify", id, "--evidence", "v2")
        assert_includes run_kb("show", id), "v2"
        run_kb("retire", id)
        refute_includes run_kb("search", "直播"), id
        assert_includes File.read(File.join(clone, ".ai-workflow/knowledge/team/#{id}.md")), "deprecated"
      end
    end
  end

  # 4.x 已核验的个人结论在新工作流中仍须显式复核，旧证据不得随复核一起传播。
  def test_legacy_verification_cannot_be_automatically_shared
    with_project do
      id = propose
      run_kb("verify", id, "--evidence", "old private evidence")
      draft = File.join(@base, "#{id}.md")
      shared = File.join(@team, "#{id}.md")
      File.rename(shared, draft)
      assert_includes run_kb("check", code: 3), "stale"
      refute_includes run_kb("search", "直播"), id
      run_kb("verify", id, "--evidence", "", code: 2)
      refute File.exist?(shared)
      run_kb("verify", id, "--evidence", "new evidence")
      refute_includes File.read(shared), "old private evidence"
      assert_includes run_kb("search", "直播"), id
    end
  end

  # 拉取同编号知识不能覆盖未核验的本地文件，冲突排除前两份都不可自动使用。
  def test_duplicate_team_and_draft_id_is_quarantined
    with_project do
      id = propose
      draft = File.join(@base, "#{id}.md")
      pending = File.read(draft)
      run_kb("verify", id, "--evidence", "original")
      File.write(draft, pending)
      assert_includes run_kb("check", code: 1), "Conflicting team and draft knowledge: #{id}"
      refute_includes run_kb("search", "直播"), "保留原播放状态"
      run_kb("verify", id, "--evidence", "changed", code: 2)
      run_kb("retire", id, code: 2)
      assert_equal pending, File.read(draft)
      assert_includes File.read(File.join(@team, "#{id}.md")), "original"
    end
  end

  # Git 忽略整个工作流或团队目录被定向到外部时，不得写入团队知识。
  def test_rejects_hidden_or_symlinked_team_directory
    with_project do
      id = propose
      rules = File.read(@exclude)
      File.write(@exclude, "/knowledge/\n")
      run_kb("verify", id, "--evidence", "blocked", code: 2)
      File.write(@exclude, rules)
      Dir.mktmpdir do |outside|
        File.symlink(outside, @team)
        run_kb("verify", id, "--evidence", "blocked", code: 2)
        assert_empty Dir.children(outside)
        assert File.file?(File.join(@base, "#{id}.md"))
      end
    end
  end

  # 文件和知识正文的实际内容决定新鲜度，改动、删除或链接替换后不能静默复用。
  def test_staleness_and_reverification
    with_project do
      id = propose
      run_kb("verify", id, "--evidence", "test v1")
      File.write(@source, "let version = 2")
      refute_includes run_kb("search", "直播"), id
      assert_includes run_kb("check", code: 3), "stale"
      run_kb("verify", id, "--evidence", "test v2")
      assert_includes run_kb("search", "直播"), id
      note = File.join(@team, "#{id}.md")
      File.write(note, File.read(note).sub("原播放状态", "新播放状态"))
      refute_includes run_kb("search", "直播"), id
      run_kb("verify", id, "--evidence", "test v3")
      File.delete(@source)
      assert_includes run_kb("list"), "stale"
      File.symlink(@exclude, @source)
      run_kb("verify", id, "--evidence", "test v4", code: 2)
      refute_includes run_kb("search", "直播"), id
    end
  end

  # 外部文件、未知状态和损坏条目均不得作为已验证知识读出。
  def test_invalid_files_do_not_suppress_other_results
    with_project do
      id = propose
      run_kb("verify", id, "--evidence", "test")
      File.write(File.join(@base, "KB-111111111111.md"), "invalid")
      File.symlink(@source, File.join(@base, "KB-222222222222.md"))
      assert_includes run_kb("search", "直播"), id
      result = run_kb("check", code: 1)
      assert_includes result, "KB-111111111111"
      assert_includes result, "KB-222222222222"
      run_kb("verify", "../../other", "--evidence", "test", code: 2)
    end
  end

  # 不能录入疑似密钥，禁止把已跟踪或未隔离的草稿用作审核来源。
  def test_private_storage_and_sensitive_inputs
    with_project do
      token = "AKIA" + "ABCDEFGHIJKLMNOP"
      propose(token, code: 2)
      run_kb("add", "--title", "t", "--lesson", "l", "--target", "agents", "--path", "../outside", code: 2)
      rules = File.read(@exclude)
      File.write(@exclude, "")
      propose("private", code: 2)
      refute File.exist?(@base)
      File.write(@exclude, rules)
      id = propose
      path = File.join(@base, "#{id}.md")
      out = run_kb("verify", id, "--evidence", token, code: 2)
      refute_includes out, token
      refute_includes File.read(path), token
      assert system("git", "-C", @root, "add", "-f", path)
      run_kb("verify", id, "--evidence", "staged", code: 2)
      refute_includes File.read(path), "staged"
    end
  end

  # 无论是知识体检还是 doctor，损坏的复盘历史都不能被忽略。
  def test_corrupted_history_is_diagnosed
    with_project do
      FileUtils.mkdir_p(@base)
      File.write(File.join(@base, ".history.json"), '{"invalid":"private"}')
      refute_includes run_kb("check", code: 1), "private"
      reporter = AIWorkflow::Reporter.new(output: StringIO.new)
      AIWorkflow::Doctor.new(AIWorkflow::Configuration.new(@root), reporter,
                             finder: ->(_) { nil }, skill_finder: ->(_) { nil }).run
      assert reporter.results.any? { |item| item.name == "knowledge" && item.status == "WARN" }
    end
  end

  # 仅观察到重复失败，不能依靠一段证据文本把现象直接变成规则。
  def test_automatic_proposals_need_a_reviewed_lesson
    with_project do
      note = AIWorkflow::Knowledge.new(@root).add(
        title: "重复失败", lesson: "尚待复盘", paths: ["App.swift"], target: "check",
        trigger: "friction", automatic: true
      )
      id = note.fetch("id")
      run_kb("verify", id, "--evidence", "review", code: 2)
      run_kb("verify", id, "--lesson", "尚待复盘", "--evidence", "review", code: 2)
      run_kb("verify", id, "--lesson", "重连时先清除旧回调", "--evidence", "review", "--target", "skill")
      assert_includes run_kb("search", "重连"), "skill"
    end
  end

  # 不得跟随知识目录符号链接写入其他位置。
  def test_rejects_redirected_storage
    with_project do
      Dir.mktmpdir do |outside|
        File.symlink(outside, @base)
        propose("private", code: 2)
        assert_empty Dir.children(outside)
      end
    end
  end

  # 即使凭据来自 JSON，字段名带引号也要拦截并避免日志回显。
  def test_json_secrets_do_not_enter_knowledge
    with_project do
      ['{"token":"EXAMPLE_VALUE"}', '"API_KEY": "EXAMPLE_VALUE"', "password = EXAMPLE_VALUE"].each do |value|
        propose(value, code: 2)
      end
      refute File.exist?(@base)
    end
  end

  # 二进制 YAML 标量无法安全参加中文检索，必须隔离损坏条目。
  def test_binary_metadata_does_not_break_other_notes
    with_project do
      id = propose
      run_kb("verify", id, "--evidence", "test")
      note = File.join(@team, "#{id}.md")
      File.write(note, File.read(note).sub("直播", "!!binary /w=="))
      assert_includes run_kb("check", code: 1), id
      refute_includes run_kb("search", "直播"), "返回直播间"
    end
  end

  # 在关联文件修改后的验证报告提示复核，避免过时结论再次被引用。
  def test_validate_flags_pending_and_stale_knowledge
    with_project do
      id = propose
      ["proposed", "stale"].each do |state|
        if state == "stale"
          run_kb("verify", id, "--evidence", "test")
          File.write(@source, "let version = 3")
        end
        output = StringIO.new
        status = AIWorkflow::Runner.new(root: @root, output: output).run(
          %w[validate --route standard --harness-evidence checked --reviewed-by reviewer]
        )
        assert_equal 0, status
        assert_match(/knowledge-review.*#{id}.*#{state}/, output.string)
        refute_includes output.string, "保留原播放状态"
      end
    end
  end

  # 自定义 Hook 即使 JSON 结构不完整也应报告诊断。
  def test_invalid_hook_structure_is_diagnosed
    with_project do
      FileUtils.mkdir_p(File.join(@root, ".codex"))
      File.write(File.join(@root, ".codex/hooks.json"), '{"hooks":{"UserPromptSubmit":[null]}}')
      reporter = AIWorkflow::Reporter.new(output: StringIO.new)
      AIWorkflow::Doctor.new(AIWorkflow::Configuration.new(@root), reporter,
                             finder: ->(_) { nil }, skill_finder: ->(_) { nil }).run
      assert reporter.results.any? { |item| item.name == "knowledge-hook" && item.status == "WARN" }
    end
  end
end
