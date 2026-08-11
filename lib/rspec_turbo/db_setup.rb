# frozen_string_literal: true

require "digest"
require "fileutils"

module RSpecTurbo
  # Ensures N test databases exist, one per worker slot, by spawning a Rails
  # db setup process per slot (each with its own TEST_ENV_NUMBER).
  #
  # The result is cached by a fingerprint of the app's schema and seed files
  # plus the worker count, so repeat runs skip setup entirely. Set
  # RSPEC_TURBO_FORCE_SETUP=1 to force recreation.
  class DbSetup
    # Which schema file is authoritative depends on the app's
    # ActiveRecord::Base.schema_format: a :ruby app keeps db/schema.rb, a :sql
    # app keeps db/structure.sql, and a multi-database :sql app adds one
    # db/<name>_structure.sql per extra database.
    #
    # We cannot read schema_format to pick between them — the orchestrator
    # never boots Rails (see lib/rspec_turbo.rb), so the format is simply not
    # knowable here. Fingerprinting every candidate makes that unnecessary: a
    # file that does not exist hashes as "" and contributes nothing, so hashing
    # all of them is equivalent to hashing only the one that applies. Without
    # the structure.sql entries, a :sql app's test databases went stale after
    # every migration, because the only file that changed was not being hashed.
    FINGERPRINT_FILES = ["db/schema.rb", "db/structure.sql", "db/seeds.rb"].freeze
    MULTI_DB_STRUCTURE_GLOB = "db/*_structure.sql"
    SETUP_COMMAND = ["bundle", "exec", "rails", "db:drop", "db:create", "db:schema:load", "db:seed"].freeze

    def initialize(num_workers, force: Config.force_setup?)
      @n = num_workers
      @force = force
    end

    def run!
      return true if !@force && cached?

      FileUtils.mkdir_p(Config.log_dir, mode: 0o700)
      failed = wait_all(spawn_all)

      return write_marker && true if failed.empty?

      failed.each { |worker| show_log(worker) }
      false
    end

    def cached? = File.exist?(marker_path)

    private

    # A suite that seeds itself — an RSpec before(:suite) calling
    # Rails.application.load_seed, say — pays for seeding twice: once here, and
    # again in every worker process. RSPEC_TURBO_SKIP_SEED=1 lets those apps
    # drop this half. It stays opt-in because an app that does not seed itself
    # needs db:seed to run here.
    def setup_command
      return SETUP_COMMAND unless Config.skip_seed?

      SETUP_COMMAND - ["db:seed"]
    end

    def spawn_all
      (1..@n).map do |slot|
        log = Config.setup_log_path(slot)
        pid = Process.spawn(
          {
            "TEST_ENV_NUMBER" => slot.to_s,
            "RAILS_ENV" => "test",
            # db:drop runs db:check_protected_environments, which raises
            # NoEnvironmentInSchemaError when a DB has no environment metadata.
            # We always operate on the test DBs, so skip that production guard.
            "DISABLE_DATABASE_ENVIRONMENT_CHECK" => "1"
          },
          *setup_command,
          out: log, err: [:child, :out]
        )

        {pid: pid, slot: slot, log: log}
      end
    end

    def wait_all(workers)
      workers.filter_map do |worker|
        _, status = Process.waitpid2(worker[:pid])

        status.success? ? nil : worker
      end
    end

    def show_log(worker)
      return unless File.exist?(worker[:log])

      warn "\n── slot #{worker[:slot]} output ──"
      warn File.read(worker[:log]).lines.last(15).join
    end

    def write_marker
      FileUtils.mkdir_p(Config.setup_marker_dir)
      FileUtils.touch(marker_path)
    end

    def marker_path
      File.join(Config.setup_marker_dir, "slots-#{@n}-schema-#{schema_fingerprint}")
    end

    # Sorted so the digest does not depend on Dir's traversal order.
    def fingerprint_files
      (FINGERPRINT_FILES + Dir[MULTI_DB_STRUCTURE_GLOB].sort).uniq
    end

    def schema_fingerprint
      digest = Digest::SHA256.new

      fingerprint_files.each do |path|
        digest.update(path)
        digest.update(File.exist?(path) ? File.read(path) : "")
      end

      digest.hexdigest[0, 12]
    end
  end
end
