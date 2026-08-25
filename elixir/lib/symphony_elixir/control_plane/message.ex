defmodule SymphonyElixir.ControlPlane.Message do
  @moduledoc """
  Durable coordination messages exchanged by users, workers, and runs.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias SymphonyElixir.ControlPlane.Job
  alias SymphonyElixir.ControlPlane.Run
  alias SymphonyElixir.ControlPlane.SecretGuard

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "messages" do
    field(:sender, :string)
    field(:recipient, :string)
    field(:kind, Ecto.Enum, values: [:coordination, :status, :question, :answer, :system], default: :coordination)
    field(:body, :string)
    field(:payload, :map, default: %{})
    field(:client_message_id, :string)
    field(:delivered_at, :utc_datetime_usec)
    field(:read_at, :utc_datetime_usec)

    belongs_to(:job, Job)
    belongs_to(:run, Run)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(message, attrs) do
    message
    |> cast(attrs, [
      :job_id,
      :run_id,
      :sender,
      :recipient,
      :kind,
      :body,
      :payload,
      :client_message_id,
      :delivered_at,
      :read_at
    ])
    |> validate_required([:job_id, :sender, :recipient, :kind, :body, :payload])
    |> validate_length(:sender, min: 1, max: 200)
    |> validate_length(:recipient, min: 1, max: 200)
    |> validate_length(:body, min: 1, max: 8_000)
    |> validate_change(:body, fn :body, body ->
      if byte_size(body) <= 8_000, do: [], else: [body: "must be at most 8000 bytes"]
    end)
    |> validate_length(:client_message_id, max: 36)
    |> validate_format(:sender, ~r/\A[A-Za-z0-9][A-Za-z0-9@._:+\/-]{0,199}\z/)
    |> validate_format(:recipient, ~r/\A[A-Za-z0-9][A-Za-z0-9@._:+\/-]{0,199}\z/)
    |> validate_format(
      :client_message_id,
      ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
    )
    |> validate_body_secret_material()
    |> SecretGuard.validate_json(:payload)
    |> foreign_key_constraint(:job_id)
    |> foreign_key_constraint(:run_id)
    |> unique_constraint([:run_id, :client_message_id], name: :messages_run_client_id_unique)
    |> unique_constraint(:client_message_id, name: :messages_operator_client_id_unique)
    |> check_constraint(:client_message_id, name: :messages_client_message_id_check)
  end

  defp validate_body_secret_material(changeset) do
    validate_change(changeset, :body, fn :body, body ->
      if is_nil(SecretGuard.secret_material_path(body)),
        do: [],
        else: [body: "must not contain secret material"]
    end)
  end
end
