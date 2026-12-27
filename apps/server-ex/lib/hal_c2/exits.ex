defmodule HalC2.Exits do
  @moduledoc "For a process that traps exits only while it runs something."

  @doc """
  Takes the exits that came as messages meanwhile, called once the process no longer
  traps them. A process that ended well is dropped, as it would have been untrapped;
  the first that failed is returned, for the caller to stop on.
  """
  @spec untrapped() :: :ok | {:failed, term}
  def untrapped do
    receive do
      {:EXIT, _from, :normal} -> untrapped()
      {:EXIT, _from, reason} -> {:failed, reason}
    after
      0 -> :ok
    end
  end
end
