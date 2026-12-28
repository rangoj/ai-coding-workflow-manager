# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tempfile"
require "yaml"

module AIWorkflow
  # 只在本地忽略的知识目录内操作。Markdown 是唯一记录源，索引按需在内存中建立。
  class KnowledgeStore
    class Error < StandardError; end

    # 运行时目录不受安装清单管理，升级或卸载时保留。
    DIRECTORY = ".ai-workflow/knowledge"
    # 固定编号避免把用户传来的标识解析为任意文件名。
    ID = /\AKB-[a-f0-9]{12}\z/
    # 限制单条记录和失败统计的解析开销。
    MAX_BYTES = 32 * 1024

    # 聚合格式损坏等诊断，只展示编号，不回显出错的正文。
    attr_reader :issues

    # 固定项目根目录，查阅空库时不创建任何文件。
    def initialize(root)
      @root = File.realpath(root)
      @dir = File.join(@root, DIRECTORY)
      @issues = []
    end

    # 在同一把锁内更新有限的复现计数，避免并行验证丢失记录。
    def update_history
      exclusive do
        path = File.join(@dir, ".history.json")
        history = read_history
        result = yield history
        atomic_write(path, JSON.generate(history))
        result
      end
    end

    private

    # 历史文件只接受由验证器写入的匿名指纹，异常时保留原文件供排查。
    def read_history
      path = File.join(@dir, ".history.json")
      return {} unless File.exist?(path) || File.symlink?(path)
      data = JSON.parse(read_local(path))
      unless data.is_a?(Hash) && data.all? { |key, value| key.match?(/\A[a-f0-9]{64}\z/) && value == true }
        raise Error, "Invalid knowledge history"
      end
      data
    rescue JSON::ParserError, SystemCallError
      raise Error, "Invalid knowledge history"
    end

    # 只允许项目相对路径，不接受目录穿越或 Git 元数据。
    def path_parts(relative)
      parts = relative.split("/", -1)
      if relative.empty? || relative.include?("\\") || parts.any? { |part| ["", ".", "..", ".git"].include?(part.downcase) }
        raise Error, "Expected a project-relative file path"
      end
      parts
    end

    # 按层检查，禁止通过上层目录的软链接访问项目外文件。
    def resolve(relative)
      path_parts(relative).reduce(@root) do |parent, part|
        path = File.join(parent, part)
        raise Error, "Symlink in knowledge path" if File.symlink?(path)
        path
      end
    end

    # 先核对忽略与追踪状态。禁用跟踪内容召回，避免从仓库分发未经本机核验的经验。
    def ensure_private!
      resolve(DIRECTORY)
      ignored = system("git", "-C", @root, "check-ignore", "-q", "--no-index", "--", "#{DIRECTORY}/",
                       out: File::NULL, err: File::NULL)
      raise Error, "Knowledge must be Git-ignored locally" unless ignored
      files, _, status = Open3.capture3("git", "-C", @root, "ls-files", "-z", "--", DIRECTORY)
      raise Error, "Knowledge must be untracked" unless status.success? && files.empty?
    end

    # 只读取单链接普通文件，损坏或超限时拒绝处理。
    def read_local(path)
      stat = File.lstat(path)
      raise Error, "Unsafe knowledge file" unless stat.file? && stat.nlink == 1 && stat.size <= MAX_BYTES
      text = File.binread(path, MAX_BYTES + 1).to_s.force_encoding("UTF-8")
      raise Error, "Invalid knowledge text" unless text.valid_encoding? && text.bytesize <= MAX_BYTES
      text
    end

    # 写入前检查根目录，以目录锁串行化同一项目中的读改写操作。
    def exclusive
      ensure_private!
      FileUtils.mkdir_p(@dir, mode: 0o700)
      File.open(@dir, "r") do |directory|
        raise Error, "Cannot lock knowledge directory" unless directory.flock(File::LOCK_EX)
        yield
      end
    rescue SystemCallError => e
      raise Error, "Knowledge storage unavailable (#{e.class})"
    end

    # 临时文件与目标处在同一目录，避免读者看到半条记录。
    def atomic_write(path, text)
      raise Error, "Knowledge file too large" if text.bytesize > MAX_BYTES
      Tempfile.create(".kb-", @dir) do |tmp|
        tmp.write(text)
        tmp.flush
        File.rename(tmp.path, path)
      end
    end

    # 仅接受本工具生成的编号。
    def note_path(id)
      raise Error, "Invalid knowledge ID" unless id.is_a?(String) && ID.match?(id)
      File.join(@dir, "#{id}.md")
    end

    # 安全读取 Markdown 的 YAML 元数据与可编辑正文。
    def read_note(id)
      text = read_local(note_path(id))
      header, separator, lesson = text.partition("\n---\n")
      raise Error, "Invalid Markdown header" if separator.empty? || !header.start_with?("---\n")
      data = YAML.safe_load(header, permitted_classes: [], aliases: false)
      raise Error, "Invalid knowledge metadata" unless data.is_a?(Hash) && data["id"] == id
      data.merge("lesson" => lesson.strip)
    rescue Psych::Exception, SystemCallError, ArgumentError
      raise Error, "Unreadable knowledge entry"
    end

    # 只读模式逐条隔离异常，保留其他安全条目的可用性。
    def each_note
      @issues.clear
      return unless File.exist?(resolve(DIRECTORY))
      ensure_private!
      Dir.children(@dir).sort.each do |name|
        next unless name.start_with?("KB-") && name.end_with?(".md")
        id = name.delete_suffix(".md")
        begin
          yield read_note(id)
        rescue Error
          @issues << "Invalid knowledge entry: #{ID.match?(id) ? id : 'unknown ID'}"
        end
      end
    rescue SystemCallError => e
      raise Error, "Knowledge unavailable (#{e.class})"
    end

    # 序列化元数据和正文，不保存查询、会话或源代码。
    def write_note(note)
      header = YAML.dump(note.reject { |key, _| key == "lesson" })
      atomic_write(note_path(note.fetch("id")), "#{header}---\n\n#{note.fetch('lesson')}\n")
      note
    end
  end
end
