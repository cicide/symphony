defmodule SymphonyElixir.Linear.InboundConfig do
  @moduledoc """
  Validates one project's bounded Linear inbound-sync policy.

  Configuration is stored in `projects.settings["linear_sync"]`; credentials
  are deliberately excluded and remain coordinator environment variables.
  """

  alias SymphonyElixir.ControlPlane.Capability
  alias SymphonyElixir.ControlPlane.Project

  @maximum_filter_values 100
  @maximum_repository_routes 50
  @safe_repository ~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/
  @reasoning_efforts ~w(minimal low medium high xhigh max ultra)

  @type t :: %__MODULE__{
          project_id: Ecto.UUID.t(),
          project_slug: String.t(),
          allowed_states: MapSet.t(String.t()),
          allowed_labels: MapSet.t(String.t()),
          terminal_states: MapSet.t(String.t()),
          default_repository: String.t() | nil,
          repository_routes: %{optional(String.t()) => String.t()},
          required_capabilities: [String.t()],
          capabilities_by_label: %{optional(String.t()) => [String.t()]},
          network_access: boolean(),
          model: String.t() | nil,
          reasoning_effort: String.t() | nil
        }

  defstruct [
    :project_id,
    :project_slug,
    :default_repository,
    :model,
    :reasoning_effort,
    allowed_states: MapSet.new(),
    allowed_labels: MapSet.new(),
    terminal_states: MapSet.new(),
    repository_routes: %{},
    required_capabilities: [],
    capabilities_by_label: %{},
    network_access: false
  ]

  @spec from_project(Project.t()) :: {:ok, t()} | :disabled | {:error, :invalid_linear_sync_config}
  def from_project(%Project{id: project_id, settings: settings}) when is_map(settings) do
    case Map.get(settings, "linear_sync") do
      %{"enabled" => true} = raw -> parse(project_id, settings, raw)
      _configuration -> :disabled
    end
  end

  @spec eligible?(t(), map()) :: boolean()
  def eligible?(%__MODULE__{} = config, issue) when is_map(issue) do
    nonterminal?(config, issue) and state_allowed?(config, issue) and
      labels_allowed?(config, issue) and not blocked?(config, issue)
  end

  @spec blocked?(t(), map()) :: boolean()
  def blocked?(%__MODULE__{} = config, issue) when is_map(issue) do
    issue
    |> Map.get(:blockers, [])
    |> Enum.any?(fn blocker -> not terminal_blocker?(config, blocker) end)
  end

  @spec terminal?(t(), map()) :: boolean()
  def terminal?(%__MODULE__{} = config, issue) when is_map(issue) do
    state = Map.get(issue, :state, %{})
    state_type = normalize_name(Map.get(state, "type"))
    state_name = normalize_name(Map.get(state, "name"))

    state_type in ["completed", "canceled"] or MapSet.member?(config.terminal_states, state_name)
  end

  @spec repositories_for(t(), map()) :: [String.t()]
  def repositories_for(%__MODULE__{} = config, issue) when is_map(issue) do
    routed =
      issue
      |> Map.get(:labels, [])
      |> Enum.map(&normalize_name/1)
      |> Enum.flat_map(fn label ->
        case Map.fetch(config.repository_routes, label) do
          {:ok, repository} -> [repository]
          :error -> []
        end
      end)
      |> Enum.uniq()

    case {routed, config.default_repository} do
      {[], repository} when is_binary(repository) -> [repository]
      {repositories, _default} -> repositories
    end
  end

  @spec capabilities_for(t(), map()) :: [String.t()]
  def capabilities_for(%__MODULE__{} = config, issue) when is_map(issue) do
    routed_capabilities =
      issue
      |> Map.get(:labels, [])
      |> Enum.map(&normalize_name/1)
      |> Enum.flat_map(&Map.get(config.capabilities_by_label, &1, []))

    Enum.uniq(config.required_capabilities ++ routed_capabilities)
  end

  defp parse(project_id, project_settings, raw) do
    with {:ok, project_slug} <-
           required_string(Map.get(raw, "project_slug") || Map.get(project_settings, "linear_project_slug"), 128),
         {:ok, allowed_states} <- normalized_set(Map.get(raw, "allowed_states", [])),
         {:ok, allowed_labels} <- normalized_set(Map.get(raw, "allowed_labels", [])),
         {:ok, terminal_states} <- normalized_set(Map.get(raw, "terminal_states", [])),
         {:ok, default_repository} <- optional_repository(Map.get(raw, "default_repository")),
         {:ok, repository_routes} <- repository_routes(Map.get(raw, "repository_routes", %{})),
         {:ok, required_capabilities} <- capabilities(Map.get(raw, "required_capabilities", [])),
         {:ok, capabilities_by_label} <- capabilities_by_label(Map.get(raw, "capabilities_by_label", %{})),
         {:ok, network_access} <- boolean(Map.get(raw, "network_access", false)),
         {:ok, model} <- optional_string(Map.get(raw, "model"), 100),
         {:ok, reasoning_effort} <- reasoning_effort(Map.get(raw, "reasoning_effort")) do
      {:ok,
       %__MODULE__{
         project_id: project_id,
         project_slug: project_slug,
         allowed_states: allowed_states,
         allowed_labels: allowed_labels,
         terminal_states: terminal_states,
         default_repository: default_repository,
         repository_routes: repository_routes,
         required_capabilities: required_capabilities,
         capabilities_by_label: capabilities_by_label,
         network_access: network_access,
         model: model,
         reasoning_effort: reasoning_effort
       }}
    else
      {:error, _reason} -> {:error, :invalid_linear_sync_config}
    end
  end

  defp state_allowed?(config, issue) do
    MapSet.size(config.allowed_states) == 0 or
      MapSet.member?(config.allowed_states, issue |> Map.get(:state, %{}) |> Map.get("name") |> normalize_name())
  end

  defp labels_allowed?(config, issue) do
    issue_labels = issue |> Map.get(:labels, []) |> Enum.map(&normalize_name/1) |> MapSet.new()
    MapSet.size(config.allowed_labels) == 0 or not MapSet.disjoint?(config.allowed_labels, issue_labels)
  end

  defp nonterminal?(config, issue), do: not terminal?(config, issue)

  defp terminal_blocker?(config, blocker) do
    state = Map.get(blocker, "state", %{})
    state_type = normalize_name(Map.get(state, "type"))
    state_name = normalize_name(Map.get(state, "name"))

    state_type in ["completed", "canceled"] or MapSet.member?(config.terminal_states, state_name)
  end

  defp normalized_set(values) when is_list(values) and length(values) <= @maximum_filter_values do
    with {:ok, normalized} <- string_list(values, 255) do
      {:ok, normalized |> Enum.map(&normalize_name/1) |> MapSet.new()}
    end
  end

  defp normalized_set(_values), do: {:error, :invalid_filter}

  defp repository_routes(routes) when is_map(routes) and map_size(routes) <= @maximum_repository_routes do
    Enum.reduce_while(routes, {:ok, %{}}, fn {label, repository}, {:ok, acc} ->
      with {:ok, label} <- required_string(label, 255),
           {:ok, repository} <- required_repository(repository) do
        {:cont, {:ok, Map.put(acc, normalize_name(label), repository)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp repository_routes(_routes), do: {:error, :invalid_repository_routes}

  defp capabilities_by_label(values) when is_map(values) and map_size(values) <= @maximum_filter_values do
    Enum.reduce_while(values, {:ok, %{}}, fn {label, raw_capabilities}, {:ok, acc} ->
      with {:ok, label} <- required_string(label, 255),
           {:ok, parsed_capabilities} <- capabilities(raw_capabilities) do
        {:cont, {:ok, Map.put(acc, normalize_name(label), parsed_capabilities)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp capabilities_by_label(_values), do: {:error, :invalid_capabilities_by_label}

  defp capabilities(values) when is_list(values) and length(values) <= @maximum_filter_values do
    Capability.normalize_list(values, @maximum_filter_values)
  end

  defp capabilities(_values), do: {:error, :invalid_capabilities}

  defp string_list(values, maximum) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case required_string(value, maximum) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      error -> error
    end
  end

  defp required_repository(value) do
    with {:ok, repository} <- required_string(value, 255),
         true <- Regex.match?(@safe_repository, repository) do
      {:ok, repository}
    else
      _error -> {:error, :invalid_repository}
    end
  end

  defp optional_repository(nil), do: {:ok, nil}
  defp optional_repository(value), do: required_repository(value)

  defp required_string(value, maximum) when is_binary(value) do
    normalized = String.trim(value)

    if normalized != "" and byte_size(normalized) <= maximum do
      {:ok, normalized}
    else
      {:error, :invalid_string}
    end
  end

  defp required_string(_value, _maximum), do: {:error, :invalid_string}

  defp optional_string(nil, _maximum), do: {:ok, nil}
  defp optional_string(value, maximum), do: required_string(value, maximum)

  defp boolean(value) when is_boolean(value), do: {:ok, value}
  defp boolean(_value), do: {:error, :invalid_boolean}

  defp reasoning_effort(nil), do: {:ok, nil}

  defp reasoning_effort(value) when value in @reasoning_efforts, do: {:ok, value}
  defp reasoning_effort(_value), do: {:error, :invalid_reasoning_effort}

  defp normalize_name(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize_name(_value), do: ""
end
