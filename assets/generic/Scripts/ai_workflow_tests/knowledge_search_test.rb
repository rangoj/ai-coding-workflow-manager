# frozen_string_literal: true

require "json"
require "open3"
require_relative "test_helper"
require_relative "../ai_workflow/knowledge_search"

class KnowledgeSearchTest < Minitest::Test
  include WorkflowTestHelper

  # 构造不同字段命中同一关键词的条目，避免依赖知识库的存储格式。
  def record(id, title: "诊断", lesson: "查看日志", tags: [], paths: [])
    { "id" => id, "title" => title, "lesson" => lesson, "tags" => tags, "paths" => paths, "target" => "module" }
  end

  # 检查中文自然语言、标签、精确文件路径之间的优先级和默认截断。
  def test_ranking_prioritizes_paths_and_tags_and_limits_context
    records = [
      record("d", lesson: "重连前清理缓存"), record("a", title: "重连状态"),
      record("b", tags: ["重连"]), record("c", paths: ["App/Radio.swift"]),
      record("z", paths: ["Other/Radio.swift"])
    ]
    hits = AIWorkflow::KnowledgeSearch.rank(records, query: "请修复重连问题", paths: ["App/Radio.swift"])
    assert_equal %w[c b a], hits.map { |item| item["id"] }
    assert_equal ["d"], AIWorkflow::KnowledgeSearch.rank(records, query: "清理缓存", paths: []).map { |item| item["id"] }
  end

  # 检查英文单词边界，避免 TableView 被视为 BLE 命中。
  def test_ranking_ignores_irrelevant_words_and_matches_paths_in_prompts
    radio = record("radio", tags: ["BLE"])
    table = record("table", paths: ["UI/TableView.swift"])
    records = [radio, table]
    assert_equal [radio], AIWorkflow::KnowledgeSearch.rank(records, query: "优化ble重连", paths: [])
    assert_equal [table], AIWorkflow::KnowledgeSearch.rank(records, query: "调整 UI/TableView.swift", paths: [])
    assert_empty AIWorkflow::KnowledgeSearch.rank(records, query: "update UI/TableView.swift.bak", paths: [])
    assert_empty AIWorkflow::KnowledgeSearch.rank([record("other", paths: ["x"])], query: "fix docs", paths: [])
    assert_empty AIWorkflow::KnowledgeSearch.rank(records, query: "update Other.swift", paths: [])
    assert_empty AIWorkflow::KnowledgeSearch.rank(records, query: "", paths: [])
  end

  # 使用已安装的真实 CLI 与 Hook 协议，验证候选、过期条目和证据不会进入提示。
  def test_prompt_hook_injects_only_relevant_verified_knowledge
    with_root do |root|
      install_fixture(root)
      path = "Radio.swift"
      File.write(File.join(root, path), "version 1")
      output = run_cli(root, "add", "--title", "蓝牙连接", "--lesson", "重连前先核对设备状态",
                       "--tag", "蓝牙", "--path", path, "--target", "module")
      id = output[/KB-[a-f0-9]{12}/]
      refute_nil id
      prompt = JSON.generate("prompt" => "修复蓝牙问题 private-user-message")
      assert_empty run_hook(root, prompt)
      run_cli(root, "verify", id, "--evidence", "private-test-evidence")
      result = run_hook(root, prompt).fetch("hookSpecificOutput")
      assert_equal "UserPromptSubmit", result.fetch("hookEventName")
      context = result.fetch("additionalContext")
      assert_includes context, id
      assert_includes context, "重连前先核对设备状态"
      refute_includes context, "private-test-evidence"
      refute_includes context, "private-user-message"
      assert_empty run_hook(root, JSON.generate("prompt" => "调整支付按钮"))
      File.write(File.join(root, path), "version 2")
      assert_empty run_hook(root, prompt)
    end
  end

  # Hook 输入异常和不完整安装不得阻断用户提交任务。
  def test_prompt_hook_fails_open_without_leaking_errors
    with_root do |root|
      install_fixture(root)
      assert_empty run_hook(root, "{bad input")
      FileUtils.rm_f(File.join(root, "Scripts/ai_workflow/knowledge.rb"))
      assert_empty run_hook(root, JSON.generate("prompt" => "search"))
    end
  end

  private

  # 只复制模板程序，知识数据始终在测试专用仓库内创建。
  def install_fixture(root)
    assert system("git", "init", "-q", root)
    File.open(File.join(root, ".git/info/exclude"), "a") { |io| io.puts "\n/.ai-workflow/" }
    template = File.expand_path("../..", __dir__)
    %w[Scripts/ai-workflow .codex/hooks/knowledge_context.rb].concat(
      Dir.chdir(template) { Dir.glob("Scripts/ai_workflow/*.rb") }
    ).each do |relative|
      target = File.join(root, relative)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(File.join(template, relative), target)
    end
    hooks = JSON.parse(File.read(File.join(template, ".codex/hooks.json"))).fetch("hooks")
    assert_includes hooks.dig("UserPromptSubmit", 0, "hooks", 0, "command").to_s, "/.codex/hooks/knowledge_context.rb"
  end

  # 从子目录调用系统 Ruby，不运行项目可修改的任意配置命令。
  def run_hook(root, input)
    hook = File.join(root, ".codex/hooks/knowledge_context.rb")
    output, errors, status = Open3.capture3("/usr/bin/ruby", "--disable-gems", hook,
                                           stdin_data: input, chdir: File.join(root, "Scripts"))
    assert status.success?, errors
    refute_match(/private-test-evidence|private-user-message|bad input/, errors)
    JSON.parse(output)
  end

  # 通过公开接口建立条目，避免手写内部格式绕过校验。
  def run_cli(root, *args)
    out, errors, status = Open3.capture3("/usr/bin/ruby", "Scripts/ai-workflow", "knowledge", *args, chdir: root)
    assert status.success?, errors
    out
  end
end
