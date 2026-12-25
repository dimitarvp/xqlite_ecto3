# The refusal has to come from the system, and only Linux lets one process lower the
# memory limit of another while it runs.
if :os.type() == {:unix, :linux} do
  defmodule XqliteEcto3.LargeStackRefusedTest do
    @moduledoc """
    A VM thread asks the system for its large stack on the first call it runs, and the calls
    of one statement can run on several threads. Under a limit on the writable memory of the
    OS process some threads have a stack and the others are refused one. In this VM the test
    helper's pool has given every thread its stack, so the writes run in a VM of their own.
    """
    use ExUnit.Case, async: true

    @tag :tmp_dir
    test "a write answers its row count or the refusal, never 0 rows", %{tmp_dir: dir} do
      code_paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      {:ok, vm, _node} = :peer.start_link(%{connection: :standard_io, args: code_paths})
      {:ok, _} = :peer.call(vm, :application, :ensure_all_started, [:xqlite_ecto3])
      answers = :peer.call(vm, XqliteEcto3.WritesUnderMemoryLimit, :answers, [dir], 120_000)
      :ok = :peer.stop(vm)
      assert answers == [1, :cannot_allocate_stack]
    end
  end
end
