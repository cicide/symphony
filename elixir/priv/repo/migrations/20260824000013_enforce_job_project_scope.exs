defmodule SymphonyElixir.Repo.Migrations.EnforceJobProjectScope do
  use Ecto.Migration

  def up do
    create(unique_index(:work_items, [:id, :project_id], name: :work_items_id_project_id_index))

    create(unique_index(:repositories, [:id, :project_id], name: :repositories_id_project_id_index))

    alter table(:jobs) do
      add(:project_id, :binary_id)
    end

    execute("""
    UPDATE public.jobs AS job
       SET project_id = work_item.project_id
      FROM public.work_items AS work_item
     WHERE work_item.id = job.work_item_id
    """)

    execute("""
    DO $block$
    BEGIN
      IF EXISTS (
        SELECT 1
          FROM public.jobs AS job
          JOIN public.work_items AS work_item ON work_item.id = job.work_item_id
          JOIN public.repositories AS repository ON repository.id = job.repository_id
         WHERE job.project_id IS NULL
            OR work_item.project_id IS DISTINCT FROM repository.project_id
            OR job.project_id IS DISTINCT FROM repository.project_id
      ) THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'existing jobs cross project boundaries';
      END IF;
    END;
    $block$;
    """)

    alter table(:jobs) do
      modify(:project_id, :binary_id, null: false)
    end

    create(index(:jobs, [:project_id]))

    execute("""
    ALTER TABLE public.jobs
      ADD CONSTRAINT jobs_project_id_fkey
      FOREIGN KEY (project_id)
      REFERENCES public.projects(id)
      ON DELETE CASCADE
    """)

    execute("""
    ALTER TABLE public.jobs
      ADD CONSTRAINT jobs_work_item_project_fkey
      FOREIGN KEY (work_item_id, project_id)
      REFERENCES public.work_items(id, project_id)
      ON DELETE CASCADE
    """)

    execute("""
    ALTER TABLE public.jobs
      ADD CONSTRAINT jobs_repository_project_fkey
      FOREIGN KEY (repository_id, project_id)
      REFERENCES public.repositories(id, project_id)
      ON DELETE RESTRICT
    """)
  end

  def down do
    execute("ALTER TABLE public.jobs DROP CONSTRAINT IF EXISTS jobs_repository_project_fkey")
    execute("ALTER TABLE public.jobs DROP CONSTRAINT IF EXISTS jobs_work_item_project_fkey")
    execute("ALTER TABLE public.jobs DROP CONSTRAINT IF EXISTS jobs_project_id_fkey")

    drop_if_exists(index(:jobs, [:project_id]))

    alter table(:jobs) do
      remove(:project_id)
    end

    drop_if_exists(index(:repositories, [:id, :project_id], name: :repositories_id_project_id_index))
    drop_if_exists(index(:work_items, [:id, :project_id], name: :work_items_id_project_id_index))
  end
end
