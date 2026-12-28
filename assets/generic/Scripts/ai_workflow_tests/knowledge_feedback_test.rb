# frozen_string_literal: true

require_relative "test_helper"
require_relative "../ai_workflow/runner"

class KnowledgeFeedbackTest < Minitest::Test
  include WorkflowTestHelper

  # 将知识数据与被检查的源码隔离，验证完整的 Git 变更路径发现过程。
  def with_repository
    with_root do |root|
      assert system("git", "init", "-q", root)
      File.open(File.join(root, ".git/info/exclude"), "a") { |file| file.puts "\n/.ai-workflow/" }
      yield root, File.join(root, ".ai-workflow/knowledge")
    end
  end

  # 调用实际命令并检查退出码，避免知识异常改变原有验证结果。
  def run_workflow(root, code, *args)
    output = StringIO.new
    runner = AIWorkflow::Runner.new(root: root, output: output, error: output)
    assert_equal code, runner.run(args), output.string
    output.string
  end

  # 验证单次同一检查的多个命中只计一次，重复时只生成一个未核验记录。
  def test_recurring_failure_produces_one_review_candidate_without_raw_content
    with_repository do |root, knowledge|
      File.write(File.join(root, "UI.rb"), "puts 'private-log'\nputs 'sensitive-input'\n")
      File.write(File.join(root, "other.rb"), "x = 1\n")
      args = %w[validate --route standard --harness-evidence private-evidence]
      run_workflow(root, 1, *args)
      assert_empty Dir.glob(File.join(knowledge, "*.md"))
      result = run_workflow(root, 1, *args)
      id = result[/KB-[a-f0-9]{12}/]
      refute_nil id, result
      run_workflow(root, 1, *args)
      notes = Dir.glob(File.join(knowledge, "*.md"))
      assert_equal 1, notes.size
      record = File.read(notes.first)
      assert_includes record, "proposed"
      assert_includes record, "debug-code"
      assert_includes record, "UI.rb"
      refute_includes record, "other.rb"
      history = File.read(File.join(knowledge, ".history.json"))
      refute_match(/private-log|sensitive-input|private-evidence/, record + history)
      refute_includes history, "UI.rb"
      verify = ["knowledge", "verify", id, "--evidence", "人工复现"]
      run_workflow(root, 2, *verify)
      run_workflow(root, 0, *verify, "--lesson", "应改用项目日志组件")
      run_workflow(root, 1, *args)
      assert_includes run_workflow(root, 0, "knowledge", "show", id), "应改用项目日志组件"
    end
  end

  # 不同文件或不同检查各自计数，不能把首次失败当成重复问题。
  def test_failure_history_is_scoped_to_the_check_and_files
    with_repository do |root, knowledge|
      args = %w[validate --route standard]
      first = File.join(root, "One.rb")
      second = File.join(root, "Two.rb")
      File.write(first, "puts 'test'\n")
      run_workflow(root, 1, *args)
      File.rename(first, second)
      run_workflow(root, 1, *args)
      File.write(second, "<<<<<<< HEAD\n")
      run_workflow(root, 1, *args)
      assert_empty Dir.glob(File.join(knowledge, "*.md"))
    end
  end

  # 仅缺审查声明不属于确定性失败，不能据此推断缺陷或写入复盘。
  def test_unverified_results_do_not_create_automatic_candidates
    with_repository do |root, knowledge|
      File.write(File.join(root, "Feature.rb"), "x = 1\n")
      2.times { run_workflow(root, 3, *%w[validate --route standard --skip-commands]) }
      assert_empty Dir.glob(File.join(knowledge, "*.md"))
      refute File.exist?(File.join(knowledge, ".history.json"))
    end
  end

  # 核验的经验按真实改动路径触发，过期后不再提示，证据永不回显。
  def test_validate_suggests_only_current_knowledge_by_changed_path
    with_repository do |root, _knowledge|
      source = File.join(root, "README.md")
      File.write(source, "# Changes\n")
      add = run_workflow(root, 0, "knowledge", "add", "--title", "文档同步", "--lesson",
                         "核对英文说明", "--path", "README.md", "--target", "module")
      id = add[/KB-[a-f0-9]{12}/]
      refute_nil id
      run_workflow(root, 0, "knowledge", "verify", id, "--evidence", "private-evidence")
      output = run_workflow(root, 0, *%w[validate --route quick])
      assert_includes output, id
      assert_includes output, "文档同步"
      refute_includes output, "private-evidence"
      File.write(source, "# Updates\n")
      refute_includes run_workflow(root, 0, *%w[validate --route quick]), "文档同步"
    end
  end

  # 损坏的历史记录不应覆盖业务检查失败，也不能写进诊断信息。
  def test_unavailable_knowledge_warns_without_changing_validation_status
    with_repository do |root, knowledge|
      File.write(File.join(root, "UI.rb"), "puts 'test'\n")
      FileUtils.mkdir_p(knowledge)
      path = File.join(knowledge, ".history.json")
      ["private-invalid-history", '{"history":"private-invalid-history"}'].each do |invalid|
        File.write(path, invalid)
        result = run_workflow(root, 1, *%w[validate --route standard])
        assert_match(/\[WARN\]\s+knowledge/, result)
        assert_includes result, "debug-code"
        refute_includes result, "private-invalid-history"
        assert_equal invalid, File.read(path)
      end
    end
  end
end
