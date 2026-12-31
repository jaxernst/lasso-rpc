defmodule LassoShared.ProjectTest do
  use ExUnit.Case, async: false

  test "the shared project carries Lasso's version" do
    config =
      Mix.Project.in_project(:lasso_shared, "lasso_shared", fn _ -> Mix.Project.config() end)

    assert config[:version] == Mix.Project.config()[:version]
  end
end
