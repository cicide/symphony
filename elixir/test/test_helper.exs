ExUnit.start()
Code.require_file("support/data_case.exs", __DIR__)
Code.require_file("support/snapshot_support.exs", __DIR__)
Code.require_file("support/test_support.exs", __DIR__)

# Tests must also be bootable against a truly empty PostgreSQL database. Run
# the same release-safe migration entrypoint before touching tables introduced
# by migrations.
:ok = SymphonyElixir.ControlPlane.Migrations.migrate()

# Production bootstraps in recovery maintenance and must be resumed explicitly.
# The test database is made operational once outside per-test sandbox
# transactions; recovery-specific tests transition their isolated copy back to
# maintenance as part of the assertion.
SymphonyElixir.ControlPlane.SystemState
|> SymphonyElixir.Repo.update_all(
  set: [
    maintenance_mode: false,
    provider_writes_disabled: false,
    recovery_required: false,
    fencing_epoch: 1,
    recovery_started_epoch: 0,
    fencing_epoch_bumped_at: DateTime.utc_now(),
    updated_at: DateTime.utc_now()
  ]
)
