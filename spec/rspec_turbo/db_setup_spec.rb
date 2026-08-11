# frozen_string_literal: true

require "tmpdir"
require "fileutils"

RSpec.describe RSpecTurbo::DbSetup do
  # The fingerprinted paths are relative to the working directory, and the
  # marker lands under Config.log_dir, which is relative too — so a tmpdir plus
  # chdir gives both a scratch app layout and a scratch marker directory.
  around do |example|
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("db")
        example.run
      end
    end
  end

  def fingerprint(workers: 2)
    described_class.new(workers).send(:schema_fingerprint)
  end

  describe "#schema_fingerprint" do
    context "with a :sql-format app (db/structure.sql, no db/schema.rb)" do
      before { File.write("db/structure.sql", "CREATE TABLE users ();") }

      it "changes when structure.sql changes" do
        before_migration = fingerprint

        File.write("db/structure.sql", "CREATE TABLE users (); CREATE TABLE posts ();")

        expect(fingerprint).not_to eq(before_migration)
      end

      it "is stable when nothing changes" do
        expect(fingerprint).to eq(fingerprint)
      end

      it "changes when a multi-database structure file changes" do
        File.write("db/analytics_structure.sql", "CREATE TABLE events ();")
        before_migration = fingerprint

        File.write("db/analytics_structure.sql", "CREATE TABLE events (id int);")

        expect(fingerprint).not_to eq(before_migration)
      end

      it "changes when a multi-database structure file appears" do
        before_adding = fingerprint

        File.write("db/analytics_structure.sql", "CREATE TABLE events ();")

        expect(fingerprint).not_to eq(before_adding)
      end
    end

    context "with a :ruby-format app (db/schema.rb)" do
      before { File.write("db/schema.rb", "ActiveRecord::Schema.define(version: 1) {}") }

      it "changes when schema.rb changes" do
        before_migration = fingerprint

        File.write("db/schema.rb", "ActiveRecord::Schema.define(version: 2) {}")

        expect(fingerprint).not_to eq(before_migration)
      end
    end

    it "changes when db/seeds.rb changes" do
      File.write("db/schema.rb", "ActiveRecord::Schema.define(version: 1) {}")
      File.write("db/seeds.rb", "User.create!")
      before_edit = fingerprint

      File.write("db/seeds.rb", "User.create!(name: 'a')")

      expect(fingerprint).not_to eq(before_edit)
    end

    it "does not collide when two apps differ only in which schema file holds the content" do
      File.write("db/schema.rb", "same bytes")
      ruby_format = fingerprint

      FileUtils.rm("db/schema.rb")
      File.write("db/structure.sql", "same bytes")

      # The path name is hashed before its contents, which is what keeps these
      # apart despite identical bytes.
      expect(fingerprint).not_to eq(ruby_format)
    end

    it "is independent of the worker count" do
      File.write("db/structure.sql", "CREATE TABLE users ();")

      expect(fingerprint(workers: 2)).to eq(fingerprint(workers: 7))
    end
  end

  describe "#marker_path" do
    it "encodes the worker count, so a different -j does not reuse the cache" do
      File.write("db/structure.sql", "CREATE TABLE users ();")

      two = described_class.new(2).send(:marker_path)
      seven = described_class.new(7).send(:marker_path)

      expect(two).not_to eq(seven)
      expect(two).to end_with("slots-2-schema-#{fingerprint}")
    end
  end

  describe "#cached?" do
    it "is false until the marker for this schema and worker count exists" do
      File.write("db/structure.sql", "CREATE TABLE users ();")
      setup = described_class.new(2)

      expect(setup.cached?).to be(false)

      setup.send(:write_marker)

      expect(setup.cached?).to be(true)
    end

    it "goes stale when structure.sql changes" do
      File.write("db/structure.sql", "CREATE TABLE users ();")
      described_class.new(2).send(:write_marker)

      File.write("db/structure.sql", "CREATE TABLE users (); CREATE TABLE posts ();")

      expect(described_class.new(2).cached?).to be(false)
    end
  end

  describe "#setup_command" do
    it "seeds by default" do
      command = described_class.new(2).send(:setup_command)

      expect(command).to eq(
        ["bundle", "exec", "rails", "db:drop", "db:create", "db:schema:load", "db:seed"]
      )
    end

    it "drops db:seed when RSPEC_TURBO_SKIP_SEED is set, leaving the rest intact" do
      command = with_env("RSPEC_TURBO_SKIP_SEED" => "1") do
        described_class.new(2).send(:setup_command)
      end

      expect(command).to eq(
        ["bundle", "exec", "rails", "db:drop", "db:create", "db:schema:load"]
      )
    end

    it "treats an unset or falsey flag as seeding" do
      %w[0 false no].each do |value|
        command = with_env("RSPEC_TURBO_SKIP_SEED" => value) do
          described_class.new(2).send(:setup_command)
        end

        expect(command).to include("db:seed"), "expected #{value.inspect} to keep db:seed"
      end
    end
  end

  def with_env(vars)
    previous = vars.transform_values { |_| nil }.merge(ENV.slice(*vars.keys))
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
