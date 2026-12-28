# frozen_string_literal: true

module AIWorkflow
  # 对已验证且未失效的知识做本地检索，避免将整库送入模型。
  module KnowledgeSearch
    # 常见请求词无法区分模块，单独命中时不应触发回忆。
    STOP_WORDS = %w[the for and from that with this fix add change update
                    修改 优化 问题 解决 修复 增加 添加 这个 功能 代码 如何 需要 检查].freeze

    # 精确文件优先于标签、标题和正文。同分按 ID 排序，保证重复查询结果稳定。
    def self.rank(records, query:, paths:, limit: 3)
      text = query.to_s[0, 4096].downcase
      words = terms(text)
      matches = []
      records.each do |entry|
        files = entry.fetch("paths")
        score = 0
        score += 100 if !(files & paths).empty? || files.any? { |path| mentions_path?(text, path.downcase) }
        score += 8 * (words & terms(entry.fetch("tags").join(" "))).length
        score += 4 * (words & terms(entry.fetch("title"))).length
        score += (words & terms(entry.fetch("lesson"))).length
        matches << [score, entry] if score.positive?
      end
      matches.sort_by { |score, entry| [-score, entry.fetch("id")] }.first(limit).map(&:last)
    end

    # 限定完整相对路径，避免命中另一个目录、备份文件或普通单词中的短文件名。
    def self.mentions_path?(text, path)
      return false if path.empty? || !text.include?(path)
      text.match?(%r{(?<![a-z0-9_./-])(?:\./)?#{Regexp.escape(path)}(?![a-z0-9_./-])})
    end

    # 中文按相邻双字匹配，英文保留完整词边界，避免 BLE 匹配到 TableView。
    def self.terms(text)
      tokens = text.downcase.scan(/[a-z0-9]{2,}|\p{Han}{2,}/).flat_map do |word|
        word.match?(/\p{Han}/) ? word.chars.each_cons(2).map(&:join) : word
      end
      tokens.uniq - STOP_WORDS
    end
    private_class_method :terms, :mentions_path?
  end
end
