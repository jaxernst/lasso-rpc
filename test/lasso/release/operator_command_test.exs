defmodule Lasso.Release.OperatorCommandTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    lasso = Path.join(tmp_dir, "lasso")
    runtime = Path.join(tmp_dir, "lasso-runtime")
    File.cp!("rel/operator-lasso", lasso)

    File.write!(runtime, ~S"""
    #!/bin/sh
    printf '%s %s' "$*" "${RELEASE_COOKIE-unset}"
    """)

    File.chmod!(lasso, 0o755)
    File.chmod!(runtime, 0o755)
    %{lasso: lasso, runtime: runtime, stderr: Path.join(tmp_dir, "stderr")}
  end

  test "prefixes a cookie that erl would parse as a flag for every command", ctx do
    for cookie <- [
          "+n" <> String.duplicate("a1", 21) <> "=",
          "-name" <> String.duplicate("f", 32)
        ],
        {command, forwarded} <- [
          {["start"], "start"},
          {["remote"], "remote"},
          {["check-config"], "eval Lasso.Operator.Commands.check_config!()"},
          {["check-config", "--expand"],
           "eval Lasso.Operator.Commands.check_config!(expand: true)"},
          {["reload"], "rpc Lasso.Operator.Commands.reload!()"}
        ] do
      {stdout, warning} = run(ctx, command, cookie)
      assert stdout == "#{forwarded} lasso#{cookie}"
      assert warning =~ "RELEASE_COOKIE starts with '+' or '-'"
      refute warning =~ cookie
    end
  end

  test "leaves other cookies and the release default untouched", ctx do
    for cookie <- [String.duplicate("0f", 32), "abc+def", "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"] do
      assert {"start " <> ^cookie, ""} = run(ctx, ["start"], cookie)
    end

    assert {"start unset", ""} = run(ctx, ["start"], nil)
  end

  @cluster_env [
    {"CLUSTER_DNS_QUERY", "lasso.internal"},
    {"CLUSTER_NODE_BASENAME", "lasso"},
    {"RELEASE_DISTRIBUTION", "name"}
  ]

  test "without a cookie, a node configured to cluster starts alone and says why", ctx do
    write_env_runtime(ctx)

    assert {"start none unset unset", warning, 0} =
             run_status(ctx, ["start"], nil, @cluster_env)

    assert warning =~ "RELEASE_COOKIE is not set, so this node runs alone"
    assert {"start none unset unset", "", 0} = run_status(ctx, ["start"], nil)

    assert {"eval Lasso.Operator.Commands.check_config!() none unset unset", "", 0} =
             run_status(ctx, ["check-config"], nil, @cluster_env)
  end

  test "with a cookie, distribution and clustering settings reach the release", ctx do
    write_env_runtime(ctx)
    cookie = String.duplicate("0f", 32)

    assert {"start name lasso.internal lasso", "", 0} =
             run_status(ctx, ["start"], cookie, @cluster_env)

    assert {"start unset unset unset", "", 0} = run_status(ctx, ["start"], cookie)
  end

  test "without a cookie, commands that reach the running node explain and fail", ctx do
    for command <- [["reload"], ["rpc", "IO.puts(node())"], ["remote"], ["restart"], ["pid"]] do
      assert {"", stderr, 1} = run_status(ctx, command, nil, @cluster_env)
      assert stderr =~ "'#{hd(command)}' reaches the running node over Erlang distribution"
      assert stderr =~ "RELEASE_COOKIE is not set"
    end
  end

  test "without a cookie, stop says first how to stop the node that is running", ctx do
    assert {"", stderr, 1} = run_status(ctx, ["stop"], nil, @cluster_env)
    assert String.starts_with?(stderr, "lasso: to stop this node, press Ctrl-C twice")
    assert stderr =~ "SIGTERM"
    assert stderr =~ "RELEASE_COOKIE is not set"
  end

  test "without a cookie, stop makes no claim about the running node and names what it needs",
       ctx do
    assert {"", stderr, 1} = run_status(ctx, ["stop"], nil)
    refute stderr =~ "distribution is off"
    assert stderr =~ "If the node was started with RELEASE_COOKIE, run 'stop' with the same value"

    for name <- ["RELEASE_COOKIE", "LASSO_NODE_ID", "SECRET_KEY_BASE"] do
      assert [_, setup] = String.split(stderr, "Otherwise")
      assert setup =~ name
    end
  end

  test "with a cookie, stop reaches the release", ctx do
    cookie = String.duplicate("0f", 32)
    assert {"stop " <> ^cookie, "", 0} = run_status(ctx, ["stop"], cookie)
  end

  @help_aliases ["--help", "-h", "help"]

  test "help lists Lasso's commands before the release's and succeeds", ctx do
    File.write!(ctx.runtime, ~S"""
    #!/bin/sh
    if [ "$#" -ne 0 ]; then
      echo "ERROR: Unknown command $1" >&2
      exit 1
    fi
    echo "Usage: $(basename "$0") COMMAND [ARGS]

        remote         Connects to the running system via a remote shell" >&2
    """)

    for flag <- @help_aliases do
      {stdout, ""} = run(ctx, [flag], nil)
      [lasso, release] = String.split(stdout, "Release commands:")
      for command <- ~w(start check-config reload version), do: assert(lasso =~ command)
      assert release =~ "Usage: lasso COMMAND [ARGS]"
      assert release =~ "remote"
      refute stdout =~ "lasso-runtime"
      refute stdout =~ "Unknown command"
    end
  end

  test "help reports a failing release script unchanged with its status", ctx do
    File.write!(ctx.runtime, ~S"""
    #!/bin/sh
    echo "Usage: $(basename "$0") COMMAND [ARGS]" >&2
    echo "$(basename "$0"): could not locate the runtime" >&2
    exit 7
    """)

    for flag <- @help_aliases do
      assert {"", stderr, 7} = run_status(ctx, [flag], nil)

      assert stderr ==
               "Usage: lasso-runtime COMMAND [ARGS]\nlasso-runtime: could not locate the runtime\n"
    end
  end

  defp run(ctx, command, cookie) do
    {stdout, stderr, 0} = run_status(ctx, command, cookie)
    {stdout, stderr}
  end

  defp write_env_runtime(ctx) do
    File.write!(ctx.runtime, ~S"""
    #!/bin/sh
    printf '%s %s %s %s' "$*" "${RELEASE_DISTRIBUTION-unset}" "${CLUSTER_DNS_QUERY-unset}" "${CLUSTER_NODE_BASENAME-unset}"
    """)
  end

  defp run_status(ctx, command, cookie, env \\ []) do
    {stdout, status} =
      System.cmd(
        "sh",
        [
          "-c",
          ~S(lasso="$1"; err="$2"; shift 2; "$lasso" "$@" 2>"$err"),
          "sh",
          ctx.lasso,
          ctx.stderr | command
        ],
        env:
          Map.to_list(
            Map.merge(
              %{
                "RELEASE_COOKIE" => cookie,
                "RELEASE_DISTRIBUTION" => nil,
                "CLUSTER_DNS_QUERY" => nil,
                "CLUSTER_NODE_BASENAME" => nil
              },
              Map.new(env)
            )
          )
      )

    {stdout, File.read!(ctx.stderr), status}
  end
end
