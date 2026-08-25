defmodule SymphonyElixir.ContainerDeploymentContractTest do
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  test "compose separates bootstrap, migration, and application database authority" do
    compose = read!("compose.yaml")
    secrets = read!("compose.secrets.yaml.example")
    init_roles = read!("docker/postgres-init-roles.sh")

    assert compose =~ "POSTGRES_USER: ${POSTGRES_ADMIN_USER:-symphony_bootstrap_admin}"
    assert compose =~ "POSTGRES_MIGRATION_USER:-symphony_migrator"
    assert compose =~ "POSTGRES_APP_USER:-symphony_app"

    assert service(compose, "coordinator") =~
             "DATABASE_URL_FILE: /run/secrets/app_database_url"

    refute service(compose, "coordinator") =~ "migration_database_url"

    assert service(compose, "migrator") =~
             "DATABASE_URL_FILE: /run/secrets/migration_database_url"

    assert service(compose, "migrator") =~
             "SYMPHONY_APP_ROLE: ${POSTGRES_APP_USER:-symphony_app}"

    assert service(compose, "maintenance") =~
             "SYMPHONY_APP_ROLE: ${POSTGRES_APP_USER:-symphony_app}"

    assert secrets =~ "postgres_admin_password"
    assert secrets =~ "postgres_migration_password"
    assert secrets =~ "postgres_app_password"
    assert secrets =~ "app_database_url"
    assert secrets =~ "migration_database_url"

    assert init_roles =~ "NOSUPERUSER NOCREATEDB NOCREATEROLE"
    assert init_roles =~ "{0,62}"
    assert init_roles =~ "ALTER DATABASE :\"database_name\" OWNER TO :\"migration_role\""
    assert init_roles =~ "GRANT CONNECT ON DATABASE :\"database_name\" TO :\"app_role\""
    assert init_roles =~ "GRANT USAGE ON TYPE %I.%I TO %I"
    assert init_roles =~ "type_entry.typelem = 0"
    assert init_roles =~ "ALTER DEFAULT PRIVILEGES FOR ROLE :\"migration_role\""

    assert init_roles =~
             "REVOKE ALL PRIVILEGES ON TABLE %I.%I FROM PUBLIC, %I"

    assert init_roles =~ "to_regclass('public.schema_migrations') IS NOT NULL"
    refute init_roles =~ "GRANT CREATE ON SCHEMA public TO :\"app_role\""
  end

  test "runtime role is denied every migration-ledger privilege" do
    migration =
      read!("priv/repo/migrations/20260824000017_revoke_schema_migration_runtime_privileges.exs")

    assert migration =~ "PostgresIdentifier.quote!(app_role, \"SYMPHONY_APP_ROLE\")"

    assert migration =~
             ~S(REVOKE ALL PRIVILEGES ON TABLE "public"."schema_migrations")

    assert migration =~ ~S(FROM PUBLIC, #{quoted_app_role})
    assert migration =~ "SYMPHONY_APP_ROLE is required"
    refute migration =~ ~s(FROM PUBLIC, "symphony_app")
  end

  test "migration and recovery containers are data-only and credential-minimal" do
    compose = read!("compose.yaml")

    for name <- ["migrator", "maintenance"] do
      body = service(compose, name)

      assert body =~ "SYMPHONY_RUNTIME_MODE: maintenance"
      assert body =~ "disable: true"
      assert body =~ "- data"
      refute body =~ "- edge"
      refute body =~ "GITHUB_"
      refute body =~ "LINEAR_API_KEY"
      refute body =~ "SLACK_"
      refute body =~ "SYMPHONY_OPERATOR_"
      refute body =~ "SYMPHONY_SECRET_KEY_BASE"
    end

    assert service(compose, "coordinator") =~ "condition: service_completed_successfully"
    assert service(compose, "archive-validator") =~ "network_mode: none"
    assert read!("config/runtime.exs") =~ ~s("maintenance" -> :maintenance)
  end

  test "entrypoint does not migrate and rejects ambiguous secret sources" do
    entrypoint = read!("docker/entrypoint.sh")

    refute entrypoint =~ "Migrations.migrate"
    assert entrypoint =~ "cannot both be present"
    assert entrypoint =~ "Maintenance mode requires an explicit mix run --no-start command"
  end

  test "backup output uses exclusive staging and refuses overwrite" do
    backup = read!("docker/postgres-backup.sh")

    assert backup =~ ~s(mktemp "/backup/.${archive_name}.partial.XXXXXX")
    assert backup =~ "mv -n"
    assert backup =~ "Refusing to overwrite existing archive"
    assert backup =~ "^[A-Za-z0-9][A-Za-z0-9._-]{0,126}$"
  end

  test "deployment inputs and daemon logs are bounded" do
    compose = read!("compose.yaml")
    dockerfile = read!("Dockerfile")

    assert compose =~ "pull_policy: never"
    assert compose =~ "pull_policy: missing"
    assert compose =~ "driver: local"
    assert compose =~ "max-size:"
    assert compose =~ "max-file:"
    assert compose =~ "SYMPHONY_TASK_CPUS:-1.0"
    assert compose =~ "SYMPHONY_TASK_MEMORY_LIMIT:-1g"
    assert service(compose, "backup") =~ "POSTGRES_TOOL_CPUS:-1.0"
    assert service(compose, "backup") =~ "POSTGRES_TOOL_MEMORY_LIMIT:-1g"
    assert service(compose, "archive-validator") =~ "POSTGRES_TOOL_CPUS:-1.0"
    assert service(compose, "archive-validator") =~ "POSTGRES_TOOL_MEMORY_LIMIT:-1g"
    refute compose =~ "size=16m"

    assert dockerfile =~
             "# syntax=docker/dockerfile:1.7.0@sha256:dbbd5e059e8a07ff7ea6233b213b36aa516b4c53c645f1817a4dd18b83cbea56"

    assert dockerfile =~ "ARG HEX_VERSION=2.2.1"
    refute dockerfile =~ ~s(VOLUME ["/var/log/symphony"])
  end

  test "raw coordinator HTTP publication is unconditionally loopback-only" do
    compose = read!("compose.yaml")
    coordinator = service(compose, "coordinator")

    assert coordinator =~ ~s("127.0.0.1:${SYMPHONY_PORT:-4000}:${SYMPHONY_PORT:-4000}")
    refute compose =~ "SYMPHONY_BIND_ADDRESS"
  end

  test "compose examples contain no direct secret values" do
    deployment_text = read!("compose.yaml") <> read!("compose.secrets.yaml.example")

    for variable <- [
          "POSTGRES_PASSWORD",
          "DATABASE_URL",
          "GITHUB_APP_PRIVATE_KEY",
          "LINEAR_API_KEY",
          "SLACK_WEBHOOK_URL",
          "SYMPHONY_OPERATOR_PASSWORD",
          "SYMPHONY_SECRET_KEY_BASE"
        ] do
      refute deployment_text =~ Regex.compile!("(?m)^\\s+#{variable}:")
    end
  end

  test "runbook keeps failed migration latch reconciliation explicit and fenced" do
    runbook = File.read!(Path.expand("../docs/local-control-plane-runbook.md", @root))

    assert runbook =~ "mix symphony.recovery.reconcile_migration"
    assert runbook =~ "--expected-epoch CURRENT_POSITIVE_EPOCH"
    assert runbook =~ "--confirm-control-plane-stopped"
    assert runbook =~ "--confirm-schema-and-backup-reconciled"
    assert runbook =~ "--confirm-clear-migration-latch"
    assert runbook =~ "Never replace this procedure with a raw SQL"
  end

  test "restore drill labels exact isolated objects before verified cleanup" do
    runbook = File.read!(Path.expand("../docs/local-control-plane-runbook.md", @root))

    assert runbook =~ "Exact restore-container name already exists; it will not be touched"
    assert runbook =~ "Exact restore-volume name already exists; it will not be touched"
    assert runbook =~ "docker volume create --label $RestoreLabel"
    assert runbook =~ "--network none --name $RestoreContainer --label $RestoreLabel"
    assert runbook =~ "--user 999:999 --read-only --cap-drop ALL"
    assert runbook =~ "--security-opt no-new-privileges=true"
    assert runbook =~ "--cpus 2 --memory 2g --memory-swap 2g --pids-limit 256"
    assert runbook =~ "--log-driver local --log-opt max-size=10m --log-opt max-file=3"
    assert runbook =~ "$CleanupContainerLabel -cne $BackupId"
    assert runbook =~ "$CleanupVolumeLabel -cne $BackupId"
    assert runbook =~ "never delete a path discovered by enumeration"
  end

  test "role-split restore separates mutable DML from append-only audit denial probes" do
    runbook = File.read!(Path.expand("../docs/local-control-plane-runbook.md", @root))

    [dml_probe] =
      Regex.run(
        ~r/\$AppDmlSql = @"\n(?<probe>.*?)\n"@\.Trim\(\)/ms,
        runbook,
        capture: :all_names
      )

    assert dml_probe =~ "INSERT INTO projects"
    assert dml_probe =~ "UPDATE projects"
    assert dml_probe =~ "DELETE FROM projects"
    refute dml_probe =~ "audit_events"

    assert runbook =~ "UPDATE public.audit_events SET actor = actor"
    assert runbook =~ "DELETE FROM public.audit_events"
    assert runbook =~ "TRUNCATE TABLE public.audit_events"
    assert runbook =~ "AuditMarkerAfterMutationLines"
    assert runbook =~ "Denied audit mutations changed representative append-only evidence"
  end

  test "role-split restore re-hardens and verifies the migration ledger" do
    runbook = File.read!(Path.expand("../docs/local-control-plane-runbook.md", @root))

    assert runbook =~
             ~S(REVOKE ALL PRIVILEGES ON TABLE public.schema_migrations FROM PUBLIC, :\"app_role\")

    assert runbook =~ ~S(--username "$SYMPHONY_MIGRATION_ROLE")
    assert runbook =~ "has_table_privilege("

    for privilege <- ~w(SELECT INSERT UPDATE DELETE TRUNCATE REFERENCES TRIGGER MAINTAIN) do
      assert runbook =~ "'#{privilege}'"
    end

    assert runbook =~
             "Application role retains a privilege on public.schema_migrations"
  end

  test "restore and failover guidance fences the old database primary" do
    runbook = File.read!(Path.expand("../docs/local-control-plane-runbook.md", @root))
    architecture = File.read!(Path.expand("../docs/local-control-plane.md", @root))
    checklist = File.read!(Path.expand("../docs/routeplanner-pilot-checklist.md", @root))

    for document <- [runbook, architecture, checklist] do
      assert document =~ "advisory locks"
      assert document =~ ~r/old PostgreSQL\s+endpoint/
      assert document =~ ~r/old coordinator/
      assert document =~ "split-brain"
    end

    assert runbook =~ ~r/[Bb]efore exposing a restored or cloned\s+replacement/
    assert runbook =~ "including LAN and VPN paths"
  end

  test "unclean database restart documents bounded runtime quiescence" do
    runbook = File.read!(Path.expand("../docs/local-control-plane-runbook.md", @root))
    architecture = File.read!(Path.expand("../docs/local-control-plane.md", @root))
    checklist = File.read!(Path.expand("../docs/routeplanner-pilot-checklist.md", @root))

    for document <- [runbook, architecture, checklist] do
      assert document =~ "660"
      assert document =~ "quiescence"
    end

    assert runbook =~ "runtime_quiescence_required"
    assert runbook =~ "runtime_generation"
    assert runbook =~ "After the bound"
  end

  defp read!(relative), do: File.read!(Path.join(@root, relative))

  defp service(compose, name) do
    pattern = ~r/^  #{Regex.escape(name)}:\n(?<body>.*?)(?=^  [a-z][a-z0-9_-]*:\n|^volumes:)/ms

    case Regex.named_captures(pattern, compose) do
      %{"body" => body} -> body
      nil -> flunk("service #{name} was not found in compose.yaml")
    end
  end
end
