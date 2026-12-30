defmodule Fleet.Credentials.Shell do
  @moduledoc """
  Runs external commands with an output cap and an absolute receive deadline, avoiding
  unbounded waits in bootstrap, pod and poller callers. This common credentials dependency
  keeps bootstrap independent of workflow/spawner compilation.

  Linux setsid -w isolates the command in a group of its own, led by a guard shell (setsid
  execs it in place or forks it, depending on the port driver's initial group; it leads the
  group either way). The guard ends the group, TERM then KILL, when the port closes: the
  command ended, the deadline or the output cap closed it, the process waiting for it died, or
  the node did. A pod killed during a clone takes its clone with it, a script's cleanup trap
  runs, and nothing left in the group outlives the port. Killing only the parent could leave
  credential-bearing helpers running. The command reads /dev/null, never the port. A command
  that vanished or lost its execute bit after resolution is reported by the guard's shell, in
  the output (`lcars-shell: ...`), with status 126 or 127.

  Teardown is asynchronous and best effort: the caller does not wait for proof of death, and
  descendants that leave the group survive (a daemon makes its own session; a sandbox that does
  follows its bwrap through --die-with-parent). This is not process-tree containment.

  Output does not rearm the deadline. It starts after launch setup; auth resolution and cleanup
  are outside it, and queued port messages can still be handled after it expires. The output cap
  bounds accumulated bytes, not transient chunks, mailbox backlog or total BEAM memory.

  git/2 adds ForgeAuth env unless explicitly supplied; run/3 does not. Env pairs modify the
  inherited environment, so env: [] is not an empty environment; a pair whose value is false
  removes that variable from what the command inherits. Neither function automatically
  adds git_safe_config_args/0: callers compose those flags for every Git of the engine.
  Match result errors explicitly and inspect the exit code even on {:ok, {output, code}}.
  """

  @default_timeout_ms 30_000
  # Time limits do not bound output volume; larger flows need streaming rather than this buffer.
  @default_max_output_bytes 8_388_608

  @type result ::
          {:ok, {String.t(), non_neg_integer()}}
          | {:error, {:timeout, pos_integer()}}
          | {:error, {:output_overflow, pos_integer(), pos_integer()}}
          | {:error, {:exit, term()}}
          | {:error, {:bad_opt, term()}}

  # Caller-composed overrides for hooks, index fsmonitor, SSH command, external diff, global
  # attributes, commit signing, credential prompts and submodule recursion. These are not a
  # complete Git sandbox: a repository's own .git/config can still name textconv, filter or
  # receive-pack commands, which no -c override can list, and the local transport drops -c for the
  # repository it pushes to. So Git never runs on the host in a repository a pod can write: the
  # engine reads it through a sandboxed upload-pack or runs Git there in a sandbox that sees only
  # it (`Fleet.PodRepo`); UntrustedRepo.check/1 is a first refusal before either.
  @git_safe_config_args [
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "core.fsmonitor=",
    "-c",
    "core.sshCommand=",
    "-c",
    "diff.external=",
    "-c",
    "core.attributesFile=/dev/null",
    "-c",
    "commit.gpgSign=false",
    "-c",
    "tag.gpgSign=false",
    "-c",
    "credential.helper=",
    "-c",
    "core.askPass=",
    "-c",
    "fetch.recurseSubmodules=false",
    "-c",
    "submodule.recurse=false",
    # Replacement objects would let a repository show one history and push another.
    "-c",
    "core.useReplaceRefs=false",
    # No template directory in the clones the engine makes: a host template with symlinked hooks
    # would make every fresh clone fail its admission check. The trailer hook is installed after.
    "-c",
    "init.templateDir="
  ]

  @doc """
  Returns shared -c overrides for the engine's Git. Callers must prepend them; git/2 does not.
  They do not cover a pod-written .git/config (textconv, filters, receive-pack): such a
  repository is never Git's working place on the host (`Fleet.PodRepo`).
  """
  @spec git_safe_config_args() :: [String.t()]
  def git_safe_config_args, do: @git_safe_config_args

  @doc """
  Runs Git with merged stdout/stderr. Options are timeout_ms (default #{@default_timeout_ms}),
  max_output_bytes (default #{@default_max_output_bytes}), cd, and env.
  Timeout/output limits must be positive integers. Timeout/overflow closes the port (the guard
  ends the group) and returns a typed error; non-zero command exits remain {:ok, {output, code}}.

  Missing env uses ForgeAuth.git_env/0 (terminal anti-prompt plus optional auth). Supplying env,
  including [], bypasses that default but retains inherited process variables. Default auth
  resolution precedes run/3's deadline and may degrade on errors; auth-required callers should
  resolve ForgeAuth.git_env_result/0 explicitly. See the module's timing and containment limits.
  """
  @spec git([String.t()], keyword()) :: result()
  def git(args, opts \\ []) when is_list(args) do
    env = Keyword.get_lazy(opts, :env, &Fleet.Credentials.ForgeAuth.git_env/0)

    # Never a lazy fetch: the engine's partial copies of the forge are filled explicitly
    # (`Fleet.PodRepo.Fetch`), and a repository that declares one would turn a plain object read
    # into a transfer run with that repository's configuration.
    # No template from the host environment either (init.templateDir= is in the safe args, and
    # GIT_TEMPLATE_DIR would override it). A malformed env stays run/3's typed refusal.
    env =
      if is_list(env),
        do: env ++ [{"GIT_NO_LAZY_FETCH", "1"}, {"GIT_TEMPLATE_DIR", ""}],
        else: env

    run("git", args, Keyword.put(opts, :env, env))
  end

  @doc """
  Runs cmd/args via setsid and a port, using git/2's options without default ForgeAuth env.
  Requires binary cmd, a list of binary args and keyword options. Unknown keys and invalid
  supported values return bad_opt; malformed option containers/conversions can still raise.
  Error details may contain supplied option values, including env: do not assume they are redacted.
  Missing executables and caught port-open failures return exit errors.
  """
  @spec run(String.t(), [String.t()], keyword()) :: result()
  def run(cmd, args, opts \\ []) when is_binary(cmd) and is_list(args) do
    with {:ok, timeout_ms, max_output_bytes, env, cd} <- parse_run(args, opts),
         {:ok, exe, setsid} <- resolve_executables(cmd) do
      launch(setsid, exe, args, {timeout_ms, max_output_bytes, env, cd})
    end
  end

  # The guard's shell by its path, never found through the PATH of the environment.
  @sh "/bin/sh"

  # Require setsid and the guard's shell rather than silently launching without an isolated group.
  defp resolve_executables(cmd) do
    case {System.find_executable(cmd), System.find_executable("setsid"), File.regular?(@sh)} do
      {nil, _, _} -> {:error, {:exit, {:enoent, cmd}}}
      {_exe, nil, _} -> {:error, {:exit, {:enoent, "setsid"}}}
      {_exe, _, false} -> {:error, {:exit, {:enoent, @sh}}}
      {exe, setsid, true} -> {:ok, exe, {setsid, @sh}}
    end
  end

  # The command runs under a guard shell, leader of the setsid group, in the foreground: an
  # asynchronous command of a shell without job control would inherit SIGINT and SIGQUIT ignored.
  # Only the BEAM holds the write end of the port's stdin, and it closes it when the port closes:
  # the command ended, the caller closed it, the process waiting for it died, or the node did. A
  # watcher, in the group and deaf to TERM, waits for that end of file, then sends the group TERM
  # (a script's cleanup trap runs) and KILL a second later; without the second when the guard has
  # already exited (a normal end, where only leftovers remain). It lives until the port closes, so
  # a descendant left in the group after the command, or holding its output, does not outlive the
  # port either. The
  # command reads /dev/null (nothing is ever written to the port). The guard's own stderr goes to
  # /dev/null, the command keeps the port's: dash reports a job killed by a signal on its stderr,
  # and that line would join the command's output. Hence a subshell: dash applies a simple
  # command's redirections in the parent while it waits, a subshell's in the child. The final
  # exit keeps the subshell forked, so the guard never becomes the command, whose children the
  # watcher would then be.
  @guard """
  exec 3<&0 0</dev/null 4>&2 2>/dev/null
  { trap '' TERM
    while read -r _ <&3; do :; done
    kill -s TERM -- -$$
    if kill -0 "$$"; then /bin/sleep 1; fi
    kill -s KILL -- -$$
  } >/dev/null 4>&- &
  exec 3<&-
  ( exec "$@" ) 2>&4 4>&-
  exit "$?"
  """

  # -w keeps a forking setsid wrapper alive until the guard ends: its exit status is the command's.
  defp launch({setsid, sh}, exe, args, {timeout_ms, max_output_bytes, env, cd}) do
    port_opts =
      [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        {:args, ["-w", sh, "-c", @guard, "lcars-shell", exe | args]},
        {:env, to_charlist_env(env)}
      ]
      |> maybe_put_cd(cd)

    with {:ok, port} <- safe_port_open(setsid, port_opts) do
      # Compute once so sparse progress output cannot rearm an idle timeout.
      deadline = System.monotonic_time(:millisecond) + timeout_ms
      collect(port, timeout_ms, deadline, [], 0, max_output_bytes)
    end
  end

  @run_opts [:timeout_ms, :max_output_bytes, :env, :cd]

  # Reject unknown keys such as timeout (instead of timeout_ms), or a caller's intended
  # deadline silently becomes the default. Keyword structure itself is an input precondition.
  defp parse_run(args, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    max_output_bytes = Keyword.get(opts, :max_output_bytes, @default_max_output_bytes)
    env = Keyword.get(opts, :env, [])
    cd = Keyword.get(opts, :cd)

    # Name all unrecognised settings before diagnosing values of recognised ones.
    case Enum.uniq(Keyword.keys(opts)) -- @run_opts do
      [] ->
        with :ok <- valide(Enum.all?(args, &is_binary/1), :args),
             :ok <- valide(entier_positif?(timeout_ms), {:timeout_ms, timeout_ms}),
             :ok <-
               valide(entier_positif?(max_output_bytes), {:max_output_bytes, max_output_bytes}),
             :ok <- valide(paires_de_binaires?(env), {:env, env}),
             :ok <- valide(is_nil(cd) or is_binary(cd), {:cd, cd}) do
          {:ok, timeout_ms, max_output_bytes, env, cd}
        end

      unknown ->
        {:error, {:bad_opt, {:unknown, unknown}}}
    end
  end

  defp valide(true, _quoi), do: :ok
  defp valide(false, quoi), do: {:error, {:bad_opt, quoi}}

  defp entier_positif?(v), do: is_integer(v) and v > 0

  # A value is a string, or false to remove the variable from the inherited environment.
  defp paires_de_binaires?(env) do
    is_list(env) and
      Enum.all?(env, &match?({k, v} when is_binary(k) and (is_binary(v) or v == false), &1))
  end

  # `Port.open` can still raise (badarg on a malformed spec/opts that slipped past the parse) → keep the
  # `result()` contract intact rather than crash the caller.
  defp safe_port_open(exe, port_opts) do
    {:ok, Port.open({:spawn_executable, exe}, port_opts)}
  rescue
    e -> {:error, {:exit, {:port_open, Exception.message(e)}}}
  catch
    kind, reason -> {:error, {:exit, {:port_open, {kind, reason}}}}
  end

  # Absolute remaining wait, not a fresh idle interval. Even after 0, receive handles matching
  # queued messages first, so a busy mailbox can delay timeout or deliver a late exit_status.
  defp collect(port, timeout_ms, deadline, acc, bytes, max_bytes) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        # Count the received chunk before retaining it; reported bytes may exceed the cap.
        bytes = bytes + byte_size(data)

        if bytes > max_bytes do
          safe_close(port)
          {:error, {:output_overflow, bytes, max_bytes}}
        else
          collect(port, timeout_ms, deadline, [data | acc], bytes, max_bytes)
        end

      {^port, {:exit_status, code}} ->
        {:ok, {acc |> Enum.reverse() |> IO.iodata_to_binary(), code}}
    after
      remaining ->
        safe_close(port)
        {:error, {:timeout, timeout_ms}}
    end
  end

  # Closing the port is the teardown: the guard's watcher sees end of file and ends the group,
  # TERM then KILL, without the caller waiting for proof of death. No pid is signalled from
  # here, so none that the system may have reused since.
  defp safe_close(port) do
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  # Port env pairs use charlists; the public API accepts binaries. false stays false: the port
  # removes that variable.
  defp to_charlist_env(env) do
    Enum.map(env, fn
      {k, false} -> {to_charlist(k), false}
      {k, v} -> {to_charlist(k), to_charlist(v)}
    end)
  end

  defp maybe_put_cd(opts, nil), do: opts
  defp maybe_put_cd(opts, cd), do: [{:cd, to_charlist(cd)} | opts]
end
