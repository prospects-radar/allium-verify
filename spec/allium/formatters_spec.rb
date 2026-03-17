# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::Formatters do
  describe ".for" do
    it "returns a Progress formatter" do
      expect(described_class.for("progress")).to be_a(Allium::Formatters::Progress)
    end

    it "returns a Documentation formatter" do
      expect(described_class.for("documentation")).to be_a(Allium::Formatters::Documentation)
    end

    it "returns a Summary formatter" do
      expect(described_class.for("summary")).to be_a(Allium::Formatters::Summary)
    end

    it "accepts symbol input" do
      expect(described_class.for(:progress)).to be_a(Allium::Formatters::Progress)
    end

    it "raises ArgumentError for unknown format" do
      expect { described_class.for("unknown") }.to raise_error(ArgumentError, /Unknown format/)
    end
  end

  # Stub result object that mimics the structure expected by formatters
  def make_result(status:, test_name:, test_type:, spec_file: "test.allium", spec_line: 1, failures: [], error: nil, iterations: 1, backtrace: nil)
    double(
      :result,
      status: status,
      test_name: test_name,
      test_type: test_type,
      spec_file: spec_file,
      spec_line: spec_line,
      failures: failures,
      error: error,
      iterations: iterations,
      backtrace: backtrace
    )
  end

  shared_examples "a formatter" do |formatter_class|
    let(:formatter) { formatter_class.new }

    describe "#on_start" do
      it "does not raise" do
        result = make_result(status: :pass, test_name: "Foo.bar", test_type: :derived_rails)
        expect { formatter.on_start(result) }.not_to raise_error
      end
    end

    describe "#on_result" do
      it "handles a passing result without raising" do
        result = make_result(status: :pass, test_name: "Foo.bar", test_type: :derived_rails)
        expect { formatter.on_result(result) }.not_to raise_error
      end

      it "handles a failing result without raising" do
        result = make_result(
          status: :fail,
          test_name: "Foo.bar",
          test_type: :derived_rails,
          failures: [{ message: "expected true but got false" }]
        )
        expect { formatter.on_result(result) }.not_to raise_error
      end

      it "handles an error result without raising" do
        result = make_result(
          status: :error,
          test_name: "Foo.bar",
          test_type: :derived_rails,
          error: "NoMethodError: undefined method",
          backtrace: ["lib/foo.rb:10"]
        )
        expect { formatter.on_result(result) }.not_to raise_error
      end

      it "handles a skipped result without raising" do
        result = make_result(status: :skip, test_name: "Foo.bar", test_type: :derived_rails)
        expect { formatter.on_result(result) }.not_to raise_error
      end
    end

    describe "#finish" do
      it "outputs a summary line" do
        results = [
          make_result(status: :pass, test_name: "A.x", test_type: :derived_rails),
          make_result(status: :fail, test_name: "B.y", test_type: :enum_alignment,
                      failures: [{ message: "mismatch" }]),
          make_result(status: :skip, test_name: "C.z", test_type: :config)
        ]
        output = StringIO.new
        allow($stdout).to receive(:puts) { |s| output.puts(s) }
        allow($stdout).to receive(:print) { |s| output.print(s) }
        formatter.finish(results, 1.5)
      end
    end
  end

  describe Allium::Formatters::Summary do
    include_examples "a formatter", Allium::Formatters::Summary

    it "produces summary line with correct counts" do
      formatter = described_class.new
      results = [
        make_result(status: :pass, test_name: "A.x", test_type: :derived_rails),
        make_result(status: :pass, test_name: "A.y", test_type: :derived_rails),
        make_result(status: :fail, test_name: "B.z", test_type: :enum_alignment,
                    failures: [{ message: "bad" }]),
        make_result(status: :error, test_name: "C.w", test_type: :config, error: "boom"),
        make_result(status: :skip, test_name: "D.v", test_type: :association)
      ]

      output_lines = []
      allow(formatter).to receive(:puts) { |s| output_lines << s.to_s }
      allow(formatter).to receive(:print) { }

      formatter.finish(results, 2.0)

      summary = output_lines.find { |l| l.include?("tests") }
      expect(summary).to include("5 tests")
      expect(summary).to include("2 passed")
      expect(summary).to include("1 failed")
      expect(summary).to include("1 errors")
      expect(summary).to include("1 skipped")
    end
  end

  describe Allium::Formatters::Progress do
    include_examples "a formatter", Allium::Formatters::Progress
  end

  describe Allium::Formatters::Documentation do
    include_examples "a formatter", Allium::Formatters::Documentation

    it "tracks current file and group" do
      formatter = described_class.new
      expect(formatter.instance_variable_get(:@current_file)).to be_nil
      expect(formatter.instance_variable_get(:@current_group)).to be_nil
    end
  end
end
