# frozen_string_literal: true

require_relative "test_helper"

module KnowledgeTestHelper
  include WorkflowTestHelper

  # 临时仓库复制随项目分发的忽略规则，与团队克隆保持一致。
  def initialize_knowledge_repository(root)
    assert system("git", "init", "-q", root)
    ignore = File.join(root, ".ai-workflow/.gitignore")
    FileUtils.cp(File.expand_path("../../.ai-workflow/.gitignore", __dir__), ignore)
    ignore
  end

  # 仅向临时测试仓库提交，验证知识可以通过真实的 Git 克隆复用。
  def commit_fixture(root)
    assert system("git", "-C", root, "add", ".")
    assert system("git", "-C", root, "-c", "commit.gpgSign=false", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                  "commit", "-qm", "test")
  end
end
