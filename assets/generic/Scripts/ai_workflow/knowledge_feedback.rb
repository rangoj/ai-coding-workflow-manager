# frozen_string_literal: true

require "digest"
require_relative "knowledge"

module AIWorkflow
  # 只从确定性验证结果收集重复问题，不解析命令、日志或测试证据。
  class KnowledgeFeedback
    # 可用于组织复盘的检查名，避免将配置或外部输出当成标题。
    CHECKS = %w[
      route conflict-markers debug-code secret-scan generated-files generated-verify
      openspec-change openspec-validation project-validation
    ].freeze
    # 单条复盘绑定少量受影响文件，避免全仓改动产生超大知识条目。
    PATH_LIMIT = 5
    # 只保留最近出现的失败指纹，不在历史文件中保留明文路径。
    HISTORY_LIMIT = 128

    # 绑定当前仓库和报告对象，知识不参与路由或验收判定。
    def initialize(root, reporter)
      @root = root
      @reporter = reporter
    end

    # 仅在实际 Git 仓库中检索，知识读写异常不能覆盖原检查结论。
    def run(paths, hit_paths)
      return if paths.empty? || !File.exist?(File.join(@root, ".git"))

      knowledge = Knowledge.new(@root)
      knowledge.references(paths).each do |record|
        if record.fetch("status") == "verified"
          @reporter.add("WARN", "knowledge-reference", "#{record.fetch('id')} #{record.fetch('title')}")
        else
          @reporter.add("WARN", "knowledge-review", "#{record.fetch('id')} #{record.fetch('status')} · review before use")
        end
      end
      unless knowledge.issues.empty?
        @reporter.add("WARN", "knowledge", "Some records are invalid. Run ./Scripts/ai-workflow knowledge check")
      end
      failures = @reporter.results.select { |item| item.status == "FAIL" }.map(&:name).uniq & CHECKS
      scopes = failures.each_with_object({}) do |name, groups|
        scope = eligible_paths(hit_paths.fetch(name, paths))
        groups[name] = scope unless scope.empty?
      end
      return if scopes.empty?

      recurring(knowledge, scopes).first(3).each do |name, scope|
        note = knowledge.add(
          title: "重复检查失败 · #{name}", paths: scope, tags: [name],
          lesson: "同一文件范围多次未通过 #{name}。请复现问题、确认根因并补充可验证的改进措施。",
          target: "check", trigger: "friction", automatic: true
        )
        next unless note.fetch("status") == "proposed"

        @reporter.add("WARN", "knowledge-proposed", "#{note.fetch('id')} #{name} (review required)")
      end
    rescue Knowledge::Error, SystemCallError, IOError, ArgumentError
      @reporter.add("WARN", "knowledge", "Knowledge feedback unavailable. Run ./Scripts/ai-workflow knowledge check")
    end

    private

    # 从 Git 返回的路径中排除私有目录、已删除文件、符号链接及异常文件名。
    def eligible_paths(paths)
      paths.select do |path|
        next false unless path.valid_encoding? && path.match?(%r{\A[[:alnum:]_][[:alnum:]_+ .()@/-]{0,218}\z})
        next false if path.split("/").any? { |part| part.start_with?(".") }

        source = File.join(@root, path)
        !File.symlink?(source) && File.file?(source)
      end.uniq.sort.first(PATH_LIMIT)
    end

    # 事务内只更新指纹，释放历史锁后再写候选；同次命中多行只计一次。
    def recurring(knowledge, scopes)
      knowledge.update_history do |history|
        repeated = scopes.select do |name, paths|
          key = Digest::SHA256.hexdigest([name, *paths].join("\0"))
          seen = history.key?(key)
          history.delete(key)
          history[key] = true
          seen
        end
        history.shift while history.size > HISTORY_LIMIT
        repeated
      end
    end
  end
end
