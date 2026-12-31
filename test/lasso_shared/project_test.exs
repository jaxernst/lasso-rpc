defmodule LassoShared.ProjectTest do
  use ExUnit.Case, async: false

  test "the shared project carries Lasso's version and builds without the rest of the repository" do
    config =
      Mix.Project.in_project(:lasso_shared, "lasso_shared", fn _ -> Mix.Project.config() end)

    assert config[:version] == Mix.Project.config()[:version]
    assert Enum.all?(config[:deps], &match?({_app, requirement} when is_binary(requirement), &1))
  end
end
