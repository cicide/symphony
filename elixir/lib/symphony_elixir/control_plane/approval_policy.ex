defmodule SymphonyElixir.ControlPlane.ApprovalPolicy do
  @moduledoc """
  Defines the operations that always require an explicit human approval.
  """

  @typed_actions [:merge, :deploy, :destructive, :secret_change]
  @kind_actions Map.new(@typed_actions, &{&1, &1})

  @type action :: :merge | :deploy | :destructive | :secret_change
  @type job_kind :: :agent | :sync | :merge | :deploy | :destructive | :secret_change | :notification

  @spec actions() :: [action()]
  def actions, do: @typed_actions

  @spec required_action(job_kind() | String.t()) :: action() | nil
  def required_action(kind) when is_binary(kind) do
    Enum.find(@typed_actions, &(Atom.to_string(&1) == kind))
  end

  def required_action(kind) when is_atom(kind), do: Map.get(@kind_actions, kind)

  @spec protected?(job_kind() | String.t()) :: boolean()
  def protected?(kind), do: not is_nil(required_action(kind))
end
