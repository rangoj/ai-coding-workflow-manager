# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tempfile"
require "yaml"

module AIWorkflow
  # 团队 Markdown 随仓库共享。隔离旧版记录、候选与失败统计，防止自动发布。
  class KnowledgeStore
    class Error < StandardError; end
    class Conflict < Error; end

    # 运行时目录不受安装清单管理，升级或卸载时保留。
    DIRECTORY = ".ai-workflow/knowledge"
    # 团队目录只接收经过复核的记录。
    TEAM = "#{DIRECTORY}/team"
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
      @team = File.join(@root, TEAM)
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

    # 同时检查现有文件和本次写入目标，拒绝追踪草稿或忽略团队记录的配置。
    def ensure_layout!(id = nil)
      resolve(TEAM)
      raise Error, "Invalid knowledge ID" if id && !ID.match?(id)
      raise Error, "Expected team knowledge directory" if File.exist?(@team) && !File.directory?(@team)
      tracked, _, status = Open3.capture3("git", "-C", @root, "ls-files", "-z", "--", DIRECTORY)
      unless status.success? && tracked.split("\0").all? { |path| path.match?(%r{\A#{Regexp.escape(TEAM)}/KB-[a-f0-9]{12}\.md\z}) }
        raise Error, "Drafts and knowledge history must be untracked"
      end

      names = note_names
      names |= ["#{id || 'KB-000000000000'}.md"]
      drafts = names.map { |name| "#{DIRECTORY}/#{name}" } << "#{DIRECTORY}/.history.json"
      team = names.map { |name| "#{TEAM}/#{name}" }
      input = (drafts + team).join("\0") + "\0"
      ignored, _, status = Open3.capture3("git", "-C", @root, "check-ignore", "--no-index", "-z", "--stdin", stdin_data: input)
      unless status.success? && ignored.split("\0").sort == drafts.sort
        raise Error, "Review .ai-workflow/.gitignore: expose team notes only, ignore drafts and history"
      end
    end

    # 同名草稿与团队条目按冲突处理，不能让其中一份静默覆盖另一份。
    def note_names
      [@dir, @team].flat_map do |directory|
        File.directory?(directory) ? Dir.children(directory).grep(/\AKB-.*\.md\z/) : []
      end.uniq.sort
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
    def exclusive(id = nil)
      ensure_layout!(id)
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
      Tempfile.create(".kb-", File.dirname(path)) do |tmp|
        tmp.write(text)
        tmp.flush
        File.rename(tmp.path, path)
      end
    end

    # 仅接受本工具生成的编号。
    def note_path(id)
      raise Error, "Invalid knowledge ID" unless id.is_a?(String) && ID.match?(id)
      draft = File.join(@dir, "#{id}.md")
      team = File.join(@team, "#{id}.md")
      return draft unless File.exist?(team) || File.symlink?(team)
      raise Conflict, "Conflicting team and draft knowledge: #{id}" if File.exist?(draft) || File.symlink?(draft)
      team
    end

    # 旧版已核验记录仍在私有位置，必须重新核对才能向团队复用。
    def shared?(id)
      File.dirname(note_path(id)) == @team
    end

    # 安全读取 Markdown 的 YAML 元数据与可编辑正文。
    def read_note(id)
      text = read_local(note_path(id))
      header, separator, lesson = text.partition("\n---\n")
      raise Error, "Invalid Markdown header" if separator.empty? || !header.start_with?("---\n")
      data = YAML.safe_load(header, permitted_classes: [], aliases: false)
      raise Error, "Invalid knowledge metadata" unless data.is_a?(Hash) && data["id"] == id
      raise Error, "Unexpected team draft" if data["status"] == "proposed" && shared?(id)
      data.merge("lesson" => lesson.strip)
    rescue Psych::Exception, SystemCallError, ArgumentError
      raise Error, "Unreadable knowledge entry"
    end

    # 只读模式逐条隔离异常，保留其他安全条目的可用性。
    def each_note
      @issues.clear
      return unless File.exist?(resolve(DIRECTORY))
      ensure_layout!
      note_names.each do |name|
        id = name.delete_suffix(".md")
        begin
          yield read_note(id)
        rescue Conflict => e
          @issues << e.message
        rescue Error
          @issues << "Invalid knowledge entry: #{ID.match?(id) ? id : 'unknown ID'}"
        end
      end
    rescue SystemCallError => e
      raise Error, "Knowledge unavailable (#{e.class})"
    end

    # 先写入带新证据的团队条目，成功后才移除原草稿。普通编辑保持原位置。
    def write_note(note, publish: false)
      old = note_path(note.fetch("id"))
      path = old
      if publish
        FileUtils.mkdir_p(@team, mode: 0o700)
        path = File.join(@team, File.basename(old))
      end
      header = YAML.dump(note.reject { |key, _| key == "lesson" })
      atomic_write(path, "#{header}---\n\n#{note.fetch('lesson')}\n")
      File.delete(old) if path != old
      note
    end
  end
end
