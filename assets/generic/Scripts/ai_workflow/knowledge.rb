# frozen_string_literal: true

require "digest"
require "time"
require_relative "knowledge_store"
require_relative "knowledge_search"

module AIWorkflow
  # 核验是对复盘结论和依据的确认。文件摘要仅用于发现后续变化，不代表自动验证业务语义。
  class Knowledge < KnowledgeStore
    # 对应项目规则、模块文档、可复用流程和可执行检查四种沉淀去向。
    TARGETS = %w[agents module skill check].freeze
    # 复盘触发原因分别为重复阻力、漏检缺陷和稳定事实。
    TRIGGERS = %w[friction defect fact].freeze
    # 防止常见凭据进入索引或上下文，仍需人工脱敏。
    SENSITIVE = %r{-----BEGIN[^\n]*PRIVATE KEY-----|\bAKIA[A-Z0-9]{16}\b|\b(?:sk-|gh[pousr]_|github_pat_|Bearer\s+)[A-Za-z0-9._~+/=-]{12,}|(?:password|token|api[_-]?key|secret)["']?\s*[:=]\s*\S+}i

    # 同一标题与文件范围对应一条记录。重复提交幂等，冲突不得覆盖已有知识。
    def add(title:, lesson:, paths:, target:, tags: [], trigger: "fact", automatic: false)
      note = {
        "title" => title.to_s.strip, "lesson" => lesson.to_s.strip, "paths" => paths.uniq.sort,
        "tags" => tags.uniq.sort, "target" => target, "trigger" => trigger,
        "status" => "proposed", "automatic" => automatic
      }
      note["id"] = identifier(note)
      validate!(note)
      exclusive(note["id"]) do
        path = note_path(note["id"])
        if File.exist?(path) || File.symlink?(path)
          old = with_freshness(validate!(read_note(note["id"])))
          same = %w[title paths lesson tags target trigger].all? { |key| note[key] == old[key] }
          raise Error, "Conflicting knowledge: review #{note['id']}" unless same || automatic
          next old
        end
        write_note(note)
      end
    end

    # 只有核对证据后才能提升或重新验证。自动发现的现象还需明确写出经验。
    def verify(id, evidence:, lesson: nil, target: nil)
      exclusive(id) do
        note = read_note(id)
        validate!(note)
        raise Error, "Deprecated knowledge cannot be verified" if note["status"] == "deprecated"
        if note["automatic"] && note["status"] == "proposed" && (lesson.to_s.strip.empty? || lesson.strip == note["lesson"])
          raise Error, "Supply a reviewed --lesson for automatic proposals"
        end
        note["lesson"] = lesson.strip if lesson
        note["target"] = target if target
        note["evidence"] = evidence.to_s.strip
        note["status"] = "verified"
        note["verified_at"] = Time.now.utc.iso8601
        note["sources"] = note["paths"].map { |path| fingerprint(path) }
        note["digest"] = digest(note)
        validate!(note)
        write_note(note, publish: true)
      end
    end

    # 保留废弃记录，避免重复失败再次生成同一条建议。
    def retire(id)
      exclusive(id) do
        note = read_note(id)
        validate!(note)
        note["status"] = "deprecated"
        write_note(note)
      end
    end

    # 列表用于复盘和体检，按当前关联文件内容动态计算失效状态。
    def records
      notes = []
      each_note { |note| notes << with_freshness(validate!(note)) }
      begin
        read_history
      rescue Error
        @issues << "Invalid knowledge history (.history.json)"
      end
      notes
    end

    # 先按文本和路径筛选，再对候选来源做摘要比对，避免每次提问扫描全项目源码。
    def search(query:, paths: [], limit: 3)
      notes = []
      each_note do |note|
        validate!(note)
        notes << note if note["status"] == "verified"
      end
      ranked = KnowledgeSearch.rank(notes, query: query, paths: paths, limit: notes.length)
      ranked.lazy.select { |note| current?(note) }.first(limit)
    end

    # 验证时只检查改动涉及的知识，待复盘或过期的记录仅返回编号和状态。
    def references(paths, limit: 3)
      matches = []
      each_note do |note|
        validate!(note)
        next if note["status"] == "deprecated" || (note["paths"] & paths).empty?
        item = with_freshness(note)
        keys = item["status"] == "verified" ? %w[id status title] : %w[id status]
        matches << item.slice(*keys)
      end
      matches.first(limit)
    end

    private

    # 稳定编号不依赖 Git 提交号，工作区内同名不同文件可分别记录。
    def identifier(note)
      "KB-" + Digest::SHA256.hexdigest(JSON.generate([note["title"], note["paths"]]))[0, 12]
    rescue JSON::GeneratorError, EncodingError
      raise Error, "Invalid text encoding"
    end

    # 校验所有将被读取或用于检索的文本，错误消息不得包含原始输入。
    def text!(value, limit)
      unless value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
             value.length.between?(1, limit) &&
             !value.strip.empty? && !value.match?(/[[:cntrl:]]/) && !SENSITIVE.match?(value)
        raise Error, "Missing, oversized or sensitive knowledge field"
      end
    end

    # 不接受外来记录中伪造的状态、未知字段或任意来源路径。
    def validate!(note)
      allowed = %w[id title lesson tags paths target trigger automatic status evidence sources verified_at digest]
      raise Error, "Invalid knowledge metadata" unless (note.keys - allowed).empty? &&
        TARGETS.include?(note["target"]) && TRIGGERS.include?(note["trigger"]) &&
        [true, false].include?(note["automatic"]) && %w[proposed verified deprecated].include?(note["status"])
      text!(note["title"], 160)
      text!(note["lesson"], 1500)
      raise Error, "Expected up to 12 tags" unless note["tags"].is_a?(Array) && note["tags"].length <= 12
      note["tags"].each { |tag| text!(tag, 64) }
      paths = note["paths"]
      raise Error, "Supply 1 to 12 --path files" unless paths.is_a?(Array) && paths.length.between?(1, 12)
      paths.each do |path|
        text!(path, 500)
        raise Error, "Cannot reference knowledge itself" if path.downcase.start_with?("#{DIRECTORY}/")
        path_parts(path)
      end
      raise Error, "Invalid knowledge ID" unless identifier(note) == note["id"]
      proof = %w[evidence verified_at sources digest]
      return note if note["status"] != "verified" && (note.keys & proof).empty?
      text!(note["evidence"], 1000)
      text!(note["verified_at"], 40)
      unless note["sources"].is_a?(Array) && note["sources"].size == paths.size &&
             (note["sources"] + [note["digest"]]).all? { |value| value.is_a?(String) && value.match?(/\A[a-f0-9]{64}\z/) }
        raise Error, "Invalid source fingerprints"
      end
      note
    end

    # 文件指纹绑定核验时的工作树，包括尚未提交的改动。
    def fingerprint(path)
      absolute = resolve(path)
      raise Error, "Source must be a regular project file" unless File.file?(absolute)
      Digest::SHA256.file(absolute).hexdigest
    end

    # 正文、标签、证据或路径修改后均需复核，不信任原有的 verified 标志。
    def digest(note)
      Digest::SHA256.hexdigest(JSON.generate(note.reject { |key, _| key == "digest" }.sort))
    end

    # 缺失、改动或变为链接均视为失效，不阻塞其他条目。
    def current?(note)
      return false unless shared?(note["id"]) && digest(note) == note["digest"]
      note["paths"].zip(note["sources"]).all? { |path, sha| fingerprint(path) == sha }
    rescue Error, SystemCallError
      false
    end

    # 过期状态仅在读取时推导，不改写原始证据。
    def with_freshness(note)
      note["status"] = "stale" if note["status"] == "verified" && !current?(note)
      note
    end
  end
end
