# frozen_string_literal: true

require "optparse"
require_relative "knowledge"

module AIWorkflow
  # 团队知识的读写入口，默认检索仅显示当前有效的结论。
  class KnowledgeCommand
    # 对外提供与工作流相同的退出码约定。
    HELP = <<~TEXT
      ./Scripts/ai-workflow knowledge COMMAND
        add --title TEXT --lesson TEXT --path FILE ... --target agents|module|skill|check
            [--tag TEXT ...] [--trigger fact|friction|defect]
        verify ID --evidence TEXT [--lesson TEXT] [--target TARGET]
            Recheck private 4.x notes before verify. Verified notes and evidence are Git-visible.
        search [TEXT] [--path FILE ...]   Current verified matches only (up to 3)
        list | show ID | retire ID
        check                             1 invalid records, 3 stale records
    TEXT

    # 复用主命令的项目根目录和输出流。
    def initialize(root, output)
      @knowledge = Knowledge.new(root)
      @output = output
    end

    # 每个操作只接受相关参数，避免忽略用户提供的复核条件。
    def run(args)
      args.map! { |value| value.dup.force_encoding("UTF-8") }
      raise Knowledge::Error, "Expected UTF-8 arguments" unless args.all?(&:valid_encoding?)
      command = args.shift
      case command
      when "add"
        opts = parse(args, %w[title lesson path tag target trigger])
        expect_count(args, 0)
        print_note(@knowledge.add(**{ paths: [], title: nil, lesson: nil, target: nil }.merge(opts)))
      when "verify"
        opts = parse(args, %w[evidence lesson target])
        expect_count(args, 1)
        print_note(@knowledge.verify(args.first, **{ evidence: nil }.merge(opts)))
        @output.puts "Review shared note and evidence before commit: #{Knowledge::TEAM}/#{args.first}.md"
      when "retire"
        expect_count(args, 1)
        print_note(@knowledge.retire(args.first))
      when "show"
        expect_count(args, 1)
        note = @knowledge.records.find { |entry| entry["id"] == args.first }
        raise Knowledge::Error, "Knowledge entry unavailable" unless note
        @output.puts JSON.pretty_generate(note)
      when "search"
        opts = parse(args, %w[path])
        paths = opts.fetch(:paths, [])
        raise Knowledge::Error, "Supply search text or --path" if paths.empty? && args.join.strip.empty?
        @knowledge.search(query: args.join(" "), paths: paths).each { |note| print_note(note, detail: true) }
      when "list", "check"
        expect_count(args, 0)
        notes = @knowledge.records
        notes.each { |note| print_note(note) } if command == "list"
        if command == "check"
          invalid = @knowledge.issues
          stale = notes.select { |note| note["status"] == "stale" }
          @output.puts "entries=#{notes.size} invalid=#{invalid.size} stale=#{stale.size}"
          stale.each { |note| print_note(note) }
          invalid.each { |issue| @output.puts issue }
          return 1 unless invalid.empty?
          return 3 unless stale.empty?
        end
      when nil, "--help", "-h", "help"
        @output.puts HELP
      else
        raise Knowledge::Error, "Unknown knowledge command"
      end
      @knowledge.issues.each { |issue| @output.puts "[WARN] #{issue}" }
      0
    end

    private

    # 列表和搜索结果不输出原始证据。
    def print_note(note, detail: false)
      @output.puts "#{note['id']} [#{note['status']}] #{note['target']} · #{note['title']}"
      @output.puts "  #{note['lesson']} (#{note['paths'].join(', ')})" if detail
    end

    # 拒绝缺少或多余的标识符。
    def expect_count(args, count)
      raise Knowledge::Error, "Unexpected arguments or missing ID" unless args.size == count
    end

    # 可重复的路径与标签合并为数组。
    def parse(args, names)
      values = {}
      parser = OptionParser.new do |opts|
        names.each do |name|
          opts.on("--#{name} VALUE") do |value|
            if %w[path tag].include?(name)
              (values["#{name}s".to_sym] ||= []) << value
            else
              values[name.to_sym] = value
            end
          end
        end
      end
      parser.parse!(args)
      values
    end
  end
end
