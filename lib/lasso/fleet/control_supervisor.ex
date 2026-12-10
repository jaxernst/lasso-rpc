defmodule Lasso.Fleet.ControlSupervisor do
  @moduledoc false

  @spec child_spec({atom(), [Supervisor.child_spec() | module() | {module(), term()}]}) ::
          Supervisor.child_spec()
  def child_spec({name, children}) do
    # Exhaustion stops this control worker without charging routing's restart budget.
    %{
      id: name,
      start: {Supervisor, :start_link, [children, [name: name, strategy: :one_for_one]]},
      restart: :temporary,
      type: :supervisor
    }
  end
end
