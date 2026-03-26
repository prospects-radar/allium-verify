# frozen_string_literal: true

module Allium
  module Formatters
    def self.for(name)
      case name.to_s
      when "progress"      then Progress.new
      when "documentation" then Documentation.new
      when "summary"       then Summary.new
      else raise ArgumentError, "Unknown format: #{name}. Choose from: progress, documentation, summary"
      end
    end

    # ── ANSI color helpers ─────────────────────────────────────────────────────

    module Color
      GREEN  = "\e[32m"
      RED    = "\e[31m"
      GRAY   = "\e[90m"
      YELLOW = "\e[33m"
      RESET  = "\e[0m"

      def colorize(text, color)
        return text unless tty?
        code = { green: GREEN, red: RED, gray: GRAY, yellow: YELLOW }[color]
        return text unless code
        "#{code}#{text}#{RESET}"
      end
    end

    # ── Spinner ────────────────────────────────────────────────────────────────

    module Spinner
      FRAMES = %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏].freeze

      def start_spinner(line)
        return unless tty?
        @spinner_line    = line
        @spinner_running = true
        print @spinner_line
        $stdout.flush
        @spinner_thread = Thread.new do
          frame = 1
          while @spinner_running
            sleep 0.08
            break unless @spinner_running
            new_line = line.sub(/\A([ \t]*)#{Regexp.escape(FRAMES[(frame - 1) % FRAMES.length])}/, "\\1#{FRAMES[frame % FRAMES.length]}")
            print "\r#{new_line}" if @spinner_running
            $stdout.flush
            frame += 1
          end
        end
      end

      def stop_spinner
        return unless @spinner_thread
        @spinner_running = false
        @spinner_thread.join(0.3)
        @spinner_thread = nil
        # Erase the spinner line
        print "\r#{' ' * [(@spinner_line || "").length + 5, 120].max}\r"
      end

      def tty?
        $stdout.tty?
      end
    end

    # ── Shared failure/error output ────────────────────────────────────────────

    module SummaryHelpers
      private

      def print_failures_and_errors(results)
        failures = results.select { |r| r.status == :fail }
        errors   = results.select { |r| r.status == :error }

        unless failures.empty?
          puts ""
          puts "Failures:"
          failures.each_with_index do |r, idx|
            puts ""
            puts "  #{idx + 1}) #{failure_heading(r)}"
            puts "     #{spec_location(r)}"
            r.failures.each_with_index do |f, i|
              break if i >= 3
              puts "     #{f[:message]}"
            end
            puts "     ... and #{r.failures.length - 3} more" if r.failures.length > 3
          end
        end

        unless errors.empty?
          puts ""
          puts "Errors:"
          errors.each_with_index do |r, idx|
            puts ""
            puts "  #{idx + 1}) #{failure_heading(r)}"
            puts "     #{spec_location(r)}"
            puts "     #{r.error}"
            if r.backtrace&.any?
              r.backtrace.first(3).each { |line| puts "       #{line}" }
            end
          end
        end
      end

      def summary_line(results)
        non_info = results.reject { |r| %i[rule_acknowledged rule_skipped].include?(r.test_type) }
        rules_ack  = results.count { |r| r.test_type == :rule_acknowledged }
        rules_skip = results.count { |r| r.test_type == :rule_skipped }
        passed  = non_info.count { |r| r.status == :pass }
        failed  = non_info.count { |r| r.status == :fail }
        errored = non_info.count { |r| r.status == :error }
        skipped = non_info.count { |r| r.status == :skip }
        total   = non_info.length
        line    = "#{total} tests, #{passed} passed, #{failed} failed, #{errored} errors, #{skipped} skipped"
        line   += ", #{rules_skip} rules skipped" if rules_skip > 0
        line   += ", #{rules_ack} rules acknowledged" if rules_ack > 0
        line
      end

      # "action-framework.allium:42"
      def spec_location(result)
        file        = File.basename(result.spec_file)
        line_suffix = result.spec_line ? ":#{result.spec_line}" : ""
        "#{file}#{line_suffix}"
      end

      # "ActionRule > action_type enum values don't match Rails model"
      def failure_heading(result)
        group = test_group(result)
        desc  = test_description(result)
        group ? "#{group} > #{desc}" : desc
      end

      # Extract the entity/section name from a result.
      # Results with the same group are shown under a single heading.
      def test_group(result)
        case result.test_type
        when :config          then nil
        when :enum_spec       then result.test_name[/^enum (\S+)\./, 1]
        when :rule_field      then result.test_name[/^(rule \S+):/, 1]
        when :rule_skipped    then result.test_name[/^(rule \S+)$/, 1]
        when :rule_acknowledged then result.test_name[/^(rule \S+)$/, 1]
        when :ensures_postcond, :rule_execution, :service_execution,
             :let_eval, :for_loop, :state_transition, :validation,
             :validation_pos
          result.test_name[/^(rule \w+)/, 1]
        when :parse_error     then nil
        else
          result.test_name.split(".", 2).first
        end
      end

      # Short human-readable description of what this test verifies.
      def test_description(result)
        name = result.test_name
        case result.test_type
        when :config
          name.sub(/^config\./, "config ")
        when :enum_alignment
          field = name[/\.([^.]+) enum$/, 1] || name
          "#{field} enum values match Rails model"
        when :enum_spec
          name.sub(/^enum /, "")
        when :association
          field = name[/\.([^.]+) association$/, 1] || name
          "has association :#{field}"
        when :projection
          field = name[/\.([^.]+) projection$/, 1] || name
          "scope :#{field} exists"
        when :derived_rails
          field = name[/\.(.+)$/, 1] || name
          "#{field} method returns expected type (verified against Rails model)"
        when :derived_spec
          field = name[/\.(.+)$/, 1] || name
          "#{field} expression evaluates to expected type (spec-only)"
        when :derived_oracle
          # "Company.enrichment_complete: tech_stack.count > 0 and ..." → show the expression
          name[/^\w+\.(.+)$/, 1] || name
        when :rule_field
          if (m = name.match(/^rule (\S+): (\S+)\.(.+)$/))
            "triggers on #{m[2]}.#{m[3]}"
          else
            name
          end
        when :ensures_postcond
          # "rule SkipProspect: ensures skipped" → "ensures skipped"
          name[/^rule \w+: (.+)$/, 1] || name
        when :rule_execution
          # "rule FollowProspect: execution" → "execution"
          name[/^rule \w+: (.+)$/, 1] || name
        when :service_execution
          # "rule DiscoverProspectsForProduct: service execution" → "service execution"
          name[/^rule \w+: (.+)$/, 1] || name
        when :rule_skipped
          reason = result.respond_to?(:error) ? result.error : nil
          reason ? "skipped: #{reason}" : "skipped"
        when :rule_acknowledged
          "rule not yet directly verifiable"
        when :parse_error
          "spec file could not be parsed"
        else
          name
        end
      end
    end

    # ── Progress formatter ─────────────────────────────────────────────────────
    # One character per test. On a TTY: spinner while running, colored dot/F at end.
    # Failures and errors are shown in full at the end.

    class Progress
      include Color
      include Spinner
      include SummaryHelpers

      def on_start(start)
        return unless tty?
        start_spinner("#{FRAMES[0]}")
      end

      def on_result(result)
        if tty?
          stop_spinner
          char, color = case result.status
                        when :pass  then [".", :green]
                        when :fail  then ["F", :red]
                        when :error then ["E", :red]
                        when :skip  then ["S", :gray]
                        else             ["?", nil]
                        end
          print colorize(char, color)
        else
          char = case result.status
                 when :pass  then "."
                 when :fail  then "F"
                 when :error then "E"
                 when :skip  then "S"
                 else "?"
                 end
          print char
        end
        $stdout.flush
      end

      def finish(results, elapsed)
        puts ""
        print_failures_and_errors(results)
        puts ""
        puts summary_line(results)
        puts "Finished in #{elapsed.round(2)}s"
      end
    end

    # ── Documentation formatter ────────────────────────────────────────────────
    # RSpec-style hierarchical output grouped by spec file and entity.
    # On a TTY: spinner while each test runs, colored ✓/✗ when done.

    class Documentation
      include Color
      include Spinner
      include SummaryHelpers

      PASS_MARK = "✓".freeze
      FAIL_MARK = "✗".freeze
      SKIP_MARK = "○".freeze
      ERR_MARK  = "!".freeze

      def initialize
        @current_file  = nil
        @current_group = nil
      end

      # Called before each test begins — prints section headers and starts spinner.
      def on_start(start)
        print_section_headers(start)
        return unless tty?
        desc = test_description(start)
        start_spinner("    #{FRAMES[0]} #{desc}")
      end

      def on_result(result)
        stop_spinner if tty?
        print_section_headers(result)

        mark, color = case result.status
                      when :pass  then [PASS_MARK, :green]
                      when :fail  then [FAIL_MARK, :red]
                      when :skip  then [SKIP_MARK, :gray]
                      when :error then [ERR_MARK,  :red]
                      else             ["?",        nil]
                      end

        desc   = test_description(result)
        suffix = build_suffix(result)

        line = "    #{colorize(mark, color)} #{desc}#{suffix}"
        puts line

        if result.status == :fail
          result.failures.first(3).each do |f|
            puts "        #{colorize(f[:message], :red)}"
          end
          puts "        ... and #{result.failures.length - 3} more" if result.failures.length > 3
        elsif result.status == :error
          puts "        #{colorize(result.error, :red)}"
        end
      end

      def finish(results, elapsed)
        print_failures_and_errors(results)
        puts ""
        puts summary_line(results)
        puts "Finished in #{elapsed.round(2)}s"
      end

      private

      ENTITY_TEST_TYPES = %i[enum_alignment enum_spec association projection derived_rails derived_spec].freeze
      RULE_TEST_TYPES   = %i[rule_field rule_acknowledged rule_skipped ensures_postcond rule_execution
                             service_execution let_eval for_loop state_transition
                             validation validation_pos].freeze

      def print_section_headers(item)
        file  = File.basename(item.spec_file)
        group = test_group(item)

        if file != @current_file
          puts "" if @current_file
          puts file
          @current_file  = file
          @current_group = nil
        end

        if group != @current_group
          if group
            label = if ENTITY_TEST_TYPES.include?(item.test_type)
                      "#{group} (entity)"
                    elsif RULE_TEST_TYPES.include?(item.test_type)
                      "#{group.sub(/^rule /, '')} (rule)"
                    else
                      group
                    end
            puts "  #{label}"
          end
          @current_group = group
        end
      end

      def build_suffix(result)
        suffix = +""
        suffix << "  (#{result.iterations} iterations)" if result.iterations > 1
        case result.status
        when :fail  then suffix << "  #{colorize('FAILED',  :red)}"
        when :error then suffix << "  #{colorize('ERROR',   :red)}"
        when :skip
          unless result.test_type == :rule_acknowledged
            reason = result.respond_to?(:error) ? result.error : nil
            label  = reason ? "skipped: \#{reason}" : "skipped"
            suffix << "  \#{colorize(label, :gray)}"
          end
        end
        suffix
      end
    end

    # ── Summary formatter ──────────────────────────────────────────────────────
    # Silent during the run — prints only failures/errors and the summary line.

    class Summary
      include SummaryHelpers

      def on_start(_start)
        # no real-time output
      end

      def on_result(_result)
        # no real-time output
      end

      def finish(results, elapsed)
        print_failures_and_errors(results)
        puts ""
        puts summary_line(results)
        puts "Finished in #{elapsed.round(2)}s"
      end
    end
  end
end
