#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "pathname"
require "yaml"

module AIWorkflowManager
  # 5.x 只提供 Git 团队工作流，项目提交清单和模板，原始运行数据留在工作树。
  VERSION = "5.0.0"
  MANIFEST = ".ai-workflow/install-manifest.yml"
  CONFIG = ".ai-workflow/config.yml"
  IGNORE = ".ai-workflow/.gitignore"
  KNOWLEDGE = ".ai-workflow/knowledge"
  LOGS = ".ai-workflow/logs"
  AGENTS = "AGENTS.md"
  PROJECT_DATA = [CONFIG, ".ai-workflow/generated-files.yml", ".ai-workflow/allowlists/debug-code.txt",
                  ".ai-workflow/allowlists/secret-scan.txt"].freeze
  TEAM_NOTE = %r{\A\.ai-workflow/knowledge/team/KB-[a-f0-9]{12}\.md\z}
  PRIVATE_PROBES = ["#{LOGS}/project-1.log", "#{KNOWLEDGE}/.history.json", "#{KNOWLEDGE}/KB-000000000000.md"].freeze
  TEAM_PROBES = [
    "openspec/config.yaml", "openspec/changes/team-audit/proposal.md",
    ".agents/skills/openspec-audit/SKILL.md", ".agents/skills/.openspec-target",
    "#{KNOWLEDGE}/team/KB-000000000000.md"
  ].freeze
  RETIRED_MANAGED_PATHS = [].freeze
  DEPRECATED_OPENSPEC_SKILLS = %w[openspec-verify-change].freeze
  # 仅用于识别和删除 4.x 遗留的排除块。
  LOCAL_EXCLUDE_BEGIN = "# BEGIN ai-coding-workflow-manager (local)"
  # 本机排除块结束标记，用于无损清理用户规则。
  LOCAL_EXCLUDE_END = "# END ai-coding-workflow-manager (local)"
  LEGACY_EXCLUDE_BEGIN = "# BEGIN ai-coding-workflow-manager (personal)"
  LEGACY_EXCLUDE_END = "# END ai-coding-workflow-manager (personal)"

  class Error < StandardError; end

  class CLI
    def initialize(skill_root: File.expand_path("..", __dir__), output: $stdout, error: $stderr)
      @skill_root = skill_root
      @output = output
      @error = error
    end

    def run(argv)
      operation = argv.shift
      return help(0) if %w[-h --help help].include?(operation)
      raise Error, "Expected install, update, audit, or uninstall" unless %w[install update audit uninstall].include?(operation)

      options = parse(argv, operation)
      root = git_root(options.fetch(:target))
      case operation
      when "install" then install(root)
      when "update" then update(root)
      when "audit" then audit(root)
      when "uninstall" then uninstall(root, apply: options[:apply])
      end
    rescue Error, OptionParser::ParseError => e
      @error.puts "[FAIL] #{e.message}"
      2
    end

    private

    # 安装只创建可提交的团队文件。旧版隔离模式不得静默变为发布操作。
    def parse(argv, operation)
      options = { apply: false, team: false }
      parser = OptionParser.new do |opts|
        opts.on("--target PATH") { |value| options[:target] = value }
        opts.on("--team") { options[:team] = true }
        opts.on("--local") { raise Error, "--local was removed. Review team sharing, then use install --team or update" }
        opts.on("--portable") { raise Error, "Use install --team" }
        opts.on("--apply") { options[:apply] = true }
      end
      parser.parse!(argv)
      raise Error, "Unexpected arguments: #{argv.join(' ')}" unless argv.empty?
      raise Error, "--target is required" unless options[:target]
      raise Error, "--team is valid only for install" if operation != "install" && options[:team]
      raise Error, "--apply is valid only for uninstall" if operation != "uninstall" && options[:apply]
      options
    end

    # 提示团队共享和 Git 索引边界。
    def help(code)
      @output.puts <<~TEXT
        Usage:
          ruby scripts/workflow_manager.rb install --target PATH [--team]
          ruby scripts/workflow_manager.rb update --target PATH
          ruby scripts/workflow_manager.rb audit --target PATH
          ruby scripts/workflow_manager.rb uninstall --target PATH [--apply]

        Team workflow definitions, OpenSpec and verified knowledge travel through Git.
        Review changes before committing. No command stages, commits or pushes.
        Update migrates 4.x exclusions. Drafts and logs remain ignored.
        Uninstall previews worktree deletions by default, preserving user data.
      TEXT
      code
    end

    def git_root(target)
      expanded = File.expand_path(target)
      raise Error, "Target does not exist: #{expanded}" unless File.directory?(expanded)

      stdout, stderr, status = Open3.capture3("git", "-C", expanded, "rev-parse", "--show-toplevel")
      raise Error, "Target is not a Git repository: #{stderr.strip}" unless status.success?

      root = File.realpath(stdout.strip)
      raise Error, "Target must be the Git root: #{root}" unless File.realpath(expanded) == root
      root
    end

    def asset_root
      File.join(@skill_root, "assets", "generic")
    end

    # 即使模板目录被用来调试，也不能把其中的个人知识复制给其他项目。
    def asset_paths
      paths = Dir.glob(File.join(asset_root, "**", "*"), File::FNM_DOTMATCH)
      paths.map { |path| path.delete_prefix("#{asset_root}/") }.reject do |relative|
        relative == MANIFEST || relative.start_with?("#{KNOWLEDGE}/", "#{LOGS}/") || [KNOWLEDGE, LOGS].include?(relative)
      end.select { |relative| File.file?(File.join(asset_root, relative)) }.sort
    end

    # 入口使用首次安装的名称，与本机克隆位置无关。
    def desired_content(relative, root, project_name = File.basename(root))
      content = File.binread(File.join(asset_root, relative))
      return content.gsub("{{PROJECT_NAME}}") { project_name.b } if relative == AGENTS
      return content unless relative == CONFIG

      data = YAML.safe_load(content, permitted_classes: [], aliases: false)
      data["project"]["name"] = project_name
      data["doctor"]["required_paths"] = Array(data["doctor"]["required_paths"]) | [AGENTS]
      YAML.dump(data)
    end

    # 安装前检查所有权及冲突。既有项目入口永远归项目所有。
    def install(root)
      raise Error, "Workflow already has a manifest; use update" if path_entry_exists?(File.join(root, MANIFEST))
      ensure_exclude_safe!(root)
      install_paths = asset_paths
      agents = File.join(root, AGENTS)
      tracked = git_nul(root, "ls-files", "-z", "--", *(install_paths + [MANIFEST]))
      staged = staged_paths(root, install_paths + [MANIFEST])
      if File.symlink?(agents)
        raise Error, "Installation stopped before changes; #{AGENTS} must not be a symlink"
      elsif File.file?(agents)
        install_paths -= [AGENTS]
        @output.puts "[WARN] preserved existing #{AGENTS}"
      elsif File.exist?(agents)
        raise Error, "Installation stopped before changes; #{AGENTS} exists but is not a file"
      elsif (tracked | staged).include?(AGENTS)
        raise Error, "Installation stopped before changes; tracked #{AGENTS} is missing from the working tree"
      end

      ensure_no_symlink_components!(root, install_paths + [MANIFEST])
      ensure_runtime_safe!(root)
      conflicts = (tracked | staged) & (install_paths + [MANIFEST])
      # 卸载保留这份保护规则。重装可以复用原件，下面仍会拒绝内容不同的文件。
      conflicts.delete(IGNORE) if File.file?(File.join(root, IGNORE)) && !staged.include?(IGNORE)
      conflicts |= install_paths.select do |relative|
        path = File.join(root, relative)
        File.exist?(path) && (!File.file?(path) || File.binread(path) != desired_content(relative, root).b)
      end
      unless conflicts.empty?
        conflicts.each { |path| @error.puts "[FAIL] conflict #{path}" }
        raise Error, "Installation stopped before changes; reconcile conflicts explicitly"
      end

      checksums = {}
      install_paths.each do |relative|
        target = File.join(root, relative)
        unless File.file?(target)
          FileUtils.mkdir_p(File.dirname(target))
          File.binwrite(target, desired_content(relative, root))
          @output.puts "[PASS] installed #{relative}"
        end
        FileUtils.chmod(0o755, target) if relative == "Scripts/ai-workflow"
        checksums[relative] = sha(target)
      end
      write_manifest(root, checksums, File.basename(root))
      finish_install(root)
    end

    # 先写入项目内的运行数据忽略规则，再移除旧版本专用排除块。
    def finish_install(root)
      if local_exclude_present?(root) || legacy_exclude_present?(root)
        remove_manager_exclude_blocks(root)
        @output.puts "[WARN] removed legacy workflow exclusions. Review config, OpenSpec and instructions before sharing"
      end
      tests_ok = run_workflow_tests(root)
      audit_code = audit(root)
      return 1 unless tests_ok && audit_code.zero?

      @output.puts "[PASS] team workflow ready for Git review. No changes staged or committed"
      0
    end

    # 只升级原清单拥有且未被定制的模板，先计算全部写入，再检查冲突和暂存状态。
    def update(root)
      ensure_no_symlink_components!(root, [MANIFEST])
      manifest = read_manifest(root)
      ensure_exclude_safe!(root)
      paths = asset_paths
      ensure_no_symlink_components!(root, paths)
      ensure_runtime_safe!(root)
      old = manifest.fetch("files")
      project_name = manifest.fetch("project_name", File.basename(root))
      tracked = git_nul(root, "ls-files", "-z", "--", *paths)
      staged = staged_paths(root, paths + [MANIFEST])
      migrated_config = migrated_config_content(root)
      hashes = old.dup
      writes = {}
      conflicts = []
      paths.each do |relative|
        target = File.join(root, relative)
        if !File.exist?(target) && (tracked.include?(relative) || staged.include?(relative))
          @output.puts "[WARN] tracked #{relative} is missing"
          conflicts << relative
          next
        end
        if File.exist?(target) && !File.file?(target)
          conflicts << relative
          next
        end
        if relative == AGENTS && !old.key?(AGENTS) && File.file?(target)
          @output.puts "[WARN] preserved existing #{AGENTS}"
          next
        end
        source = desired_content(relative, root, project_name)
        current = File.file?(target) ? File.binread(target) : nil
        if relative == CONFIG && current
          writes[relative] = migrated_config unless current == migrated_config.b
          next
        end
        if current && !old.key?(relative) && tracked.include?(relative)
          conflicts << relative
          next
        end
        if current && current != source.b && sha(target) != old[relative]
          if relative == AGENTS && old.key?(AGENTS)
            prefix = agents_contract_prefixes(root, project_name).find { |candidate| current.start_with?(candidate.b) }
            if prefix
              if prefix.include?("installed workflow definitions are personal")
                writes[AGENTS] = source.b + current.delete_prefix(prefix.b)
                hashes[AGENTS] = Digest::SHA256.hexdigest(source)
              end
              @output.puts "[WARN] preserved adapted #{AGENTS}"
              next
            end
            @output.puts "[WARN] adapted #{AGENTS} is missing required workflow contract markers"
          elsif PROJECT_DATA.include?(relative) && old.key?(relative)
            @output.puts "[WARN] preserved project configuration #{relative}"
            next
          else
            @output.puts "[WARN] preserved locally modified #{relative}"
          end
          conflicts << relative
          next
        end
        writes[relative] = source unless current == source.b
        hashes[relative] = Digest::SHA256.hexdigest(source)
      end

      conflicts |= staged & writes.keys
      expected = manifest_content(hashes, project_name)
      write_manifest_file = File.binread(File.join(root, MANIFEST)) != expected.b
      conflicts << MANIFEST if staged.include?(MANIFEST) && write_manifest_file
      unless conflicts.empty?
        @error.puts "[FAIL] update stopped before changes; conflicts: #{conflicts.uniq.join(', ')}"
        return 1
      end
      writes.each do |relative, content|
        target = File.join(root, relative)
        FileUtils.mkdir_p(File.dirname(target))
        File.binwrite(target, content)
        @output.puts "[PASS] updated #{relative}"
      end
      FileUtils.chmod(0o755, File.join(root, "Scripts/ai-workflow")) unless staged.include?("Scripts/ai-workflow")
      write_manifest(root, hashes, project_name) if write_manifest_file
      finish_install(root)
    end

    # 可共享文件允许已跟踪、已暂存、尚待提交，不能依赖仅在本机生效的排除规则。
    def audit(root)
      ensure_no_symlink_components!(root, [MANIFEST])
      manifest = read_manifest(root)
      ensure_exclude_safe!(root)
      owned = manifest.fetch("files")
      ensure_no_symlink_components!(root, owned.keys + [AGENTS, IGNORE])
      failed = false
      failed |= report_check(manifest["mode"] == "team", "team manifest", "run update to migrate the workflow")
      missing_owners = asset_paths - owned.keys - [AGENTS]
      failed |= report_check(missing_owners.empty?, "complete team manifest", missing_owners.join(", "))
      issue = runtime_issue(root, check_ignore: true)
      failed |= report_check(issue.nil?, "drafts and logs are private", issue)
      integration_symlinks = tree_symlinks(root, %w[openspec .agents/skills])
      failed |= report_check(
        integration_symlinks.empty?, "OpenSpec trees contain no symlinks", integration_symlinks.join(", ")
      )
      integration = integration_symlinks.empty? ? integration_files(root) : []
      files = owned.keys | [MANIFEST, AGENTS] | integration
      missing = files.reject { |path| File.file?(File.join(root, path)) }
      failed |= report_check(missing.empty?, "managed files exist", missing.join(", "))
      drift = owned.keys.select do |path|
        target = File.join(root, path)
        File.file?(target) && sha(target) != owned.fetch(path)
      end
      (drift & PROJECT_DATA).each { |path| @output.puts "[WARN] project configuration differs from installed baseline: #{path}" }
      drift -= PROJECT_DATA
      if drift.include?(AGENTS) && valid_agents_contract?(File.join(root, AGENTS), root, manifest["project_name"])
        drift.delete(AGENTS)
        @output.puts "[WARN] generated #{AGENTS} was adapted after installation"
      end
      failed |= report_check(drift.empty?, "managed implementation checksums", drift.join(", "))

      # 已报告目录异常时不再探测其子项，Git 无法穿过符号链接检查忽略规则。
      probes = integration_symlinks.empty? && issue.nil? ? TEAM_PROBES : []
      ignored = ignored_paths(root, files | probes)
      if !owned.key?(AGENTS) && ignored.delete(AGENTS)
        @output.puts "[WARN] project-owned AGENTS.md is ignored. Teammates need project instructions"
      end
      failed |= report_check(ignored.empty?, "workflow files are Git-visible", ignored.join(", "))
      failed |= report_check(!local_exclude_present?(root) && !legacy_exclude_present?(root),
                             "legacy personal exclusion is absent", "run update to remove old manager blocks")
      executable = File.executable?(File.join(root, "Scripts/ai-workflow"))
      failed |= report_check(executable, "Scripts/ai-workflow is executable", "chmod +x required")
      failed |= !syntax_checks(root) if missing.empty?
      @output.puts(failed ? "[FAIL] audit" : "[PASS] audit")
      failed ? 1 : 0
    end

    # 卸载只在工作树中体现删除。暂存内容、定制文件、知识和运行时忽略规则均保留。
    def uninstall(root, apply: false)
      ensure_no_symlink_components!(root, [MANIFEST])
      ensure_exclude_safe!(root) if apply
      manifest = read_manifest(root)
      owned = manifest.fetch("files")
      ensure_no_symlink_components!(root, owned.keys)
      staged = staged_paths(root, owned.keys + [MANIFEST])
      changed = git_nul(root, "diff", "--name-only", "-z", "--", *(owned.keys + [MANIFEST]))
      keep = staged | changed | [IGNORE]
      removable = []
      owned.each do |relative, expected|
        target = File.join(root, relative)
        next unless path_entry_exists?(target)
        if !keep.include?(relative) && File.file?(target) && sha(target) == expected
          removable << relative
        else
          @output.puts "[WARN] preserve modified or protected #{relative}"
        end
      end
      if keep.include?(MANIFEST)
        @output.puts "[WARN] preserve Git-owned #{MANIFEST}"
      else
        removable << MANIFEST
      end
      removable.each { |path| @output.puts "[PASS] #{apply ? 'remove' : 'would remove'} #{path}" }
      @output.puts "[WARN] preserve external OpenSpec files" unless integration_files(root).empty?
      @output.puts "[WARN] preserve project knowledge in #{KNOWLEDGE}" if path_entry_exists?(File.join(root, KNOWLEDGE))
      unless apply
        @output.puts "[WARN] dry run only; use --apply to remove checksum-matching files"
        return 0
      end

      removable.each { |relative| FileUtils.rm_f(File.join(root, relative)) }
      prune_empty_directories(root)
      @output.puts "[PASS] uninstall applied. Review worktree deletions. The Git index was preserved"
      0
    end

    def read_manifest(root)
      path = File.join(root, MANIFEST)
      raise Error, "Missing #{MANIFEST}; install first" unless File.file?(path)
      data = YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
      validate_manifest!(data)
      data
    rescue Psych::Exception => e
      raise Error, "Invalid manifest: #{e.message}"
    end

    # 清单记录初次安装的项目名。克隆目录改名不会反复改写入口和清单。
    def manifest_content(checksums, project_name)
      data = { "version" => 1, "manager_version" => VERSION, "mode" => "team",
               "project_name" => project_name, "files" => checksums.sort.to_h }
      validate_manifest!(data)
      YAML.dump(data)
    end

    # 写入随业务代码评审的团队清单。
    def write_manifest(root, checksums, project_name)
      File.write(File.join(root, MANIFEST), manifest_content(checksums, project_name))
    end

    def validate_manifest!(data)
      unless data.is_a?(Hash) && data["version"] == 1 && data["files"].is_a?(Hash)
        raise Error, "Invalid manifest: expected version 1 with a files mapping"
      end

      if data.key?("project_name") && (!data["project_name"].is_a?(String) || data["project_name"].empty? || data["project_name"].match?(/[[:cntrl:]\/]/))
        raise Error, "Invalid manifest: invalid project_name"
      end
      allowed = asset_paths | RETIRED_MANAGED_PATHS
      data.fetch("files").each do |relative, checksum|
        unless safe_relative_path?(relative)
          raise Error, "Invalid manifest: unsafe managed path #{relative.inspect}"
        end
        unless allowed.include?(relative)
          raise Error, "Invalid manifest: unknown managed path #{relative}"
        end
        unless checksum.is_a?(String) && checksum.match?(/\A[0-9a-f]{64}\z/)
          raise Error, "Invalid manifest: invalid checksum for #{relative}"
        end
      end
    end

    def safe_relative_path?(relative)
      return false unless relative.is_a?(String) && !relative.empty? && relative.valid_encoding?
      return false if relative.include?("\0") || relative.include?("\\")

      path = Pathname.new(relative)
      components = relative.split("/", -1)
      !path.absolute? && components.none?(&:empty?) &&
        components.none? { |component| %w[. ..].include?(component) } &&
        components.first != ".git"
    end

    def migrated_config_content(root)
      path = File.join(root, CONFIG)
      raise Error, "Missing #{CONFIG}" unless File.file?(path) && !File.symlink?(path)

      data = YAML.safe_load(File.read(path), permitted_classes: [], aliases: false) || {}
      defaults = YAML.safe_load(File.read(File.join(asset_root, CONFIG)), permitted_classes: [], aliases: false)
      raise Error, "Cannot migrate #{CONFIG}: root must be a mapping" unless data.is_a?(Hash)
      raise Error, "Cannot migrate #{CONFIG}: doctor must be a mapping" unless data["doctor"].nil? || data["doctor"].is_a?(Hash)
      raise Error, "Cannot migrate #{CONFIG}: integrations must be a mapping" unless data["integrations"].nil? || data["integrations"].is_a?(Hash)
      original = YAML.dump(data)
      data["doctor"] ||= {}
      data["doctor"]["required_paths"] = Array(data["doctor"]["required_paths"]) | [AGENTS]
      data["doctor"]["required_commands"] = Array(data["doctor"]["required_commands"])
      data["integrations"] ||= {}
      defaults.fetch("integrations").each do |name, default_config|
        if data["integrations"].key?(name) && !data["integrations"][name].is_a?(Hash)
          raise Error, "Cannot migrate #{CONFIG}: integrations.#{name} must be a mapping"
        end
        data["integrations"][name] ||= {}
        default_config.each do |key, value|
          data["integrations"][name][key] = value unless data["integrations"][name].key?(key)
        end
      end
      openspec = data.fetch("integrations").fetch("openspec")
      unless openspec["required"]
        data["doctor"]["required_commands"] -= %w[node openspec]
      end
      current_skills = Array(openspec["required_skills"]) - DEPRECATED_OPENSPEC_SKILLS
      openspec["required_skills"] = current_skills | Array(defaults.dig("integrations", "openspec", "required_skills"))
      migrated = YAML.dump(data)
      original == migrated ? File.read(path) : migrated
    rescue Psych::SyntaxError => e
      raise Error, "Cannot migrate #{CONFIG}: #{e.message}"
    end

    def integration_files(root)
      patterns = [
        File.join(root, "openspec", "**", "*"),
        File.join(root, ".agents", "skills", "openspec-*", "**", "*"),
        File.join(root, ".agents", "skills", ".openspec-target")
      ]
      patterns.flat_map { |pattern| Dir.glob(pattern, File::FNM_DOTMATCH) }
        .reject { |path| %w[. ..].include?(File.basename(path)) }
        .select { |path| File.file?(path) }
        .map { |path| path.delete_prefix("#{root}/") }.sort
    end

    # 暂存的删除也属于用户改动，禁止安装器在原路径重新写入。
    def staged_paths(root, paths)
      git_nul(root, "diff", "--cached", "--name-only", "--no-renames", "-z", "--", *paths)
    end

    # 批量查询 Git 有效的忽略规则。已跟踪文件即使匹配本机全局规则仍然可共享。
    def ignored_paths(root, paths)
      out, err, status = Open3.capture3("git", "-C", root, "check-ignore", "-z", "--stdin",
                                        stdin_data: paths.join("\0") + "\0")
      raise Error, "Git check-ignore failed: #{err.strip}" unless [0, 1].include?(status.exitstatus)
      out.split("\0")
    end

    # 在移除历史排除块之前确认没有把未审核的知识或验证日志加入索引。
    def ensure_runtime_safe!(root)
      issue = runtime_issue(root)
      raise Error, issue if issue
    end

    # 只有 team 下的知识文档可以提交。旧版个人记录、草稿和日志必须受保护。
    def runtime_issue(root, check_ignore: false)
      trees = [KNOWLEDGE, LOGS]
      links = tree_symlinks(root, trees.dup)
      return "symlink in runtime data: #{links.join(', ')}" unless links.empty?
      (trees + ["#{KNOWLEDGE}/team"]).each do |relative|
        path = File.join(root, relative)
        return "#{relative} must be a directory" if File.exist?(path) && !File.directory?(path)
      end
      tracked = git_nul(root, "ls-files", "-z", "--", *trees)
      unexpected = tracked.reject { |relative| TEAM_NOTE.match?(relative) }
      return "tracked private runtime files: #{unexpected.join(', ')}" unless unexpected.empty?
      return unless check_ignore

      visible = git_nul(root, "ls-files", "--others", "--exclude-standard", "-z", "--", *trees)
      visible.reject! { |relative| TEAM_NOTE.match?(relative) }
      visible |= PRIVATE_PROBES - ignored_paths(root, PRIVATE_PROBES)
      return "unignored runtime files: #{visible.join(', ')}" unless visible.empty?
      team_dir = File.join(root, KNOWLEDGE, "team")
      return unless File.directory?(team_dir)
      notes = Dir.children(team_dir).map { |name| "#{KNOWLEDGE}/team/#{name}" }.grep(TEAM_NOTE)
      hidden = ignored_paths(root, notes) unless notes.empty?
      "ignored team knowledge: #{hidden.join(', ')}" if hidden && !hidden.empty?
    end

    # 只遍历真实目录，查找不归安装清单管理的外部数据树中的符号链接。
    def tree_symlinks(root, pending)
      found = symlink_components(root, pending)
      pending.reject! { |path| found.any? { |link| path == link || path.start_with?("#{link}/") } }
      until pending.empty?
        relative = pending.pop
        path = File.join(root, relative)
        next unless path_entry_exists?(path)
        if File.symlink?(path)
          found << relative
          next
        end
        next unless File.directory?(path)

        Dir.children(path).each do |child|
          pending << File.join(relative, child)
        end
      end
      found.sort
    rescue Errno::EACCES => e
      raise Error, "Cannot inspect local integration tree: #{e.message}"
    end

    # 通过 Git 解析私有元数据位置，同时支持普通仓库和 linked worktree。
    def exclude_path(root)
      stdout, stderr, status = Open3.capture3("git", "-C", root, "rev-parse", "--git-path", "info/exclude")
      raise Error, "Cannot resolve Git exclude path: #{stderr.strip}" unless status.success? && !stdout.strip.empty?
      File.expand_path(stdout.strip, root)
    end

    def path_entry_exists?(path)
      File.exist?(path) || File.symlink?(path)
    end

    # 只有完整的入口模板及其末尾追加的项目说明可作为已适配状态。
    def valid_agents_contract?(path, root, project_name)
      return false unless File.file?(path) && !File.symlink?(path)
      source = File.binread(path)
      agents_contract_prefixes(root, project_name).any? { |prefix| source.start_with?(prefix.b) }
    rescue Errno::EACCES, Errno::ENOENT
      false
    end

    # 升级历史本机入口时只替换受管前缀，保留项目追加内容。
    def agents_contract_prefixes(root, project_name)
      current = desired_content(AGENTS, root, project_name || File.basename(root))
      team_intro = "project did not already provide `AGENTS.md`. Keep it in Git with the other\nworkflow definitions so every device receives the same collaboration contract."
      local_intro = "project did not already provide `AGENTS.md`. This generated entry and the other\ninstalled workflow definitions are personal files excluded through\n`.git/info/exclude`. Do not add them to project commits; other team members\ninstall their own workflow. Preserve an existing project-owned `AGENTS.md`."
      legacy = current.sub(team_intro, local_intro)
      old_comments = <<~TEXT.chomp
        Follow the Chinese comments contract in `WORKFLOW.md` for newly added or
        modified code. Every newly added or modified type member property requires a
        concise Chinese documentation comment, even when its name and type are
        self-explanatory. This is not a requirement to comment every method or narrate
        straightforward implementation code.
      TEXT
      legacy_properties = current.sub(/(?<=## Code Comments\n\n).*?(?=\n\n## Specification And Method)/m, old_comments)
      [current, legacy, legacy_properties].flat_map do |template|
        [template, template.sub(/\n## Code Comments\n.*?(?=\n## Specification And Method)/m, "")]
      end.uniq
    end

    def ensure_no_symlink_components!(root, relatives)
      offenders = symlink_components(root, relatives)
      return if offenders.empty?

      raise Error, "Installation stopped before changes; symlink in managed path: #{offenders.uniq.join(', ')}"
    end

    def symlink_components(root, relatives)
      relatives.each_with_object([]) do |relative, found|
        current = root
        offender = nil
        relative.split(File::SEPARATOR).each do |component|
          current = File.join(current, component)
          if File.symlink?(current)
            offender = current.delete_prefix("#{root}/")
            break
          end
        end
        found << offender if offender
      end
    end

    # 拒绝符号链接或损坏的标记块，避免改写仓库外的用户文件。
    def ensure_exclude_safe!(root)
      path = exclude_path(root)
      current = path
      loop do
        raise Error, "Git exclude path must not be a symlink: #{current}" if File.symlink?(current)
        break if File.dirname(current) == current
        current = File.dirname(current)
      end
      raise Error, "Git exclude path must be a regular file" if File.exist?(path) && !File.file?(path)
      without_manager_exclude_blocks(File.read(path)) if File.file?(path)
    end

    # 定位旧个人模式，不修改用户写入的其他规则。
    def legacy_exclude_present?(root)
      path = exclude_path(root)
      File.file?(path) && File.readlines(path, chomp: true).include?(LEGACY_EXCLUDE_BEGIN)
    end

    # 识别 4.x 版本的本机模式标记。
    def local_exclude_present?(root)
      path = exclude_path(root)
      File.file?(path) && File.readlines(path, chomp: true).include?(LOCAL_EXCLUDE_BEGIN)
    end

    # 从文本移除完整管理块，保留用户自行维护的所有其他规则。
    def without_manager_exclude_blocks(content)
      endings = { LOCAL_EXCLUDE_BEGIN => LOCAL_EXCLUDE_END, LEGACY_EXCLUDE_BEGIN => LEGACY_EXCLUDE_END }
      closing = nil
      seen = []
      kept = String.new
      message = "Invalid workflow exclude block; reconcile it before changes"
      content.each_line do |line|
        marker = line.chomp
        if endings.key?(marker)
          raise Error, message if closing || seen.include?(marker)
          seen << marker
          closing = endings.fetch(marker)
        elsif endings.value?(marker)
          raise Error, message unless marker == closing
          closing = nil
        elsif !closing
          kept << line
        end
      end
      raise Error, message if closing
      kept
    end

    # 仅在迁移旧安装时清除管理块。
    def remove_manager_exclude_blocks(root)
      ensure_exclude_safe!(root)
      path = exclude_path(root)
      return unless File.file?(path)
      # info/exclude 在多个工作树之间共享。先完成各自的目录保护，再解除旧规则。
      git_nul(root, "worktree", "list", "--porcelain", "-z").grep(/\Aworktree /).each do |entry|
        tree = entry.delete_prefix("worktree ")
        next unless File.directory?(tree) && !File.identical?(tree, root)
        ensure_no_symlink_components!(tree, [IGNORE])
        next unless [KNOWLEDGE, LOGS].any? { |dir| path_entry_exists?(File.join(tree, dir)) }
        guard = File.join(tree, IGNORE)
        next if File.file?(guard) && File.binread(guard) == desired_content(IGNORE, tree)

        raise Error, "Kept legacy exclusions. Protect private data in worktree #{tree} with #{IGNORE}, then rerun update"
      end
      File.write(path, without_manager_exclude_blocks(File.read(path)))
    end

    def syntax_checks(root)
      ok = true
      Dir.glob(File.join(root, "{Scripts/ai_workflow,.codex/hooks}", "**", "*.rb")).sort.each do |path|
        _stdout, stderr, status = Open3.capture3("/usr/bin/ruby", "-c", path)
        ok &= !report_check(status.success?, "Ruby syntax #{path.delete_prefix("#{root}/")}", stderr.strip)
      end
      begin
        JSON.parse(File.read(File.join(root, ".codex/hooks.json")))
        report_check(true, "hooks JSON", "")
      rescue JSON::ParserError, Errno::ENOENT => e
        ok = false
        report_check(false, "hooks JSON", e.message)
      end
      %w[.ai-workflow/config.yml .ai-workflow/generated-files.yml].each do |relative|
        begin
          YAML.safe_load(File.read(File.join(root, relative)), permitted_classes: [], aliases: false)
          report_check(true, "YAML #{relative}", "")
        rescue Psych::SyntaxError, Errno::ENOENT => e
          ok = false
          report_check(false, "YAML #{relative}", e.message)
        end
      end
      ok
    end

    def report_check(condition, name, detail)
      if condition
        @output.puts "[PASS] #{name}"
        false
      else
        @error.puts "[FAIL] #{name}#{detail.empty? ? '' : ": #{detail}"}"
        true
      end
    end

    def run_workflow_tests(root)
      stdout, stderr, status = Open3.capture3("ruby", "Scripts/ai_workflow_test.rb", chdir: root)
      stream = status.success? ? @output : @error
      stream.puts(status.success? ? "[PASS] workflow tests" : "[FAIL] workflow tests")
      stream.puts((stdout + stderr).lines.last(4).join) unless status.success?
      status.success?
    end

    def git_nul(root, *arguments)
      stdout, stderr, status = Open3.capture3("git", "-C", root, *arguments)
      raise Error, "Git failed: #{stderr.strip}" unless status.success?
      stdout.split("\0").reject(&:empty?)
    end

    def sha(path)
      Digest::SHA256.file(path).hexdigest
    end

    def prune_empty_directories(root)
      %w[Scripts/ai_workflow_tests Scripts/ai_workflow Scripts .codex/hooks .codex/agents .codex .ai-workflow/allowlists .ai-workflow/templates .ai-workflow].each do |relative|
        path = File.join(root, relative)
        Dir.rmdir(path) if File.directory?(path) && Dir.children(path).empty?
      rescue SystemCallError
        next
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  exit AIWorkflowManager::CLI.new.run(ARGV)
end
