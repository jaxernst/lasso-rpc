defmodule Lasso.Test.Differential.Variant do
  @moduledoc """
  Loads another build's application modules before the application starts.

  A variant directory holds the `ebin` and `consolidated` beams of one build, limited to
  modules compiled from `lib/`. Test support always comes from the running build, so the
  recorder, the fake upstreams and the scenarios are identical across variants.
  """

  def prepare do
    if dir = present(System.get_env("LASSO_DIFF_VARIANT")) do
      if List.keymember?(Application.started_applications(), :lasso, 0),
        do: raise("a variant must load before the application starts; run with --no-start")

      load!(dir)
    end

    if file = present(System.get_env("LASSO_DIFF_TRACE")) do
      Lasso.Test.Differential.Recorder.start()

      ExUnit.after_suite(fn _ ->
        File.write!(file, :erlang.term_to_binary(Lasso.Test.Differential.Recorder.collect()))
      end)
    end

    :ok
  end

  defp present(value) when value in [nil, ""], do: nil
  defp present(value), do: value

  def load!(dir) do
    for folder <- ["ebin", "consolidated"],
        file <- Path.wildcard(Path.join([dir, folder, "*.beam"])) do
      module = file |> Path.basename(".beam") |> String.to_atom()
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, String.to_charlist(file), File.read!(file))
    end

    :ok
  end
end
