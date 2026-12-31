defmodule AshPromotion.Kind.Beam.Builder do
  @moduledoc """
  The host seam that puts a candidate's code where the Beam decoder prepares
  against it: a `:peer` node booted from a build of the artifact's `ref`
  (the ZINC shape — the worktree build is the image). `config :ash_promotion,
  beam_builder: Module`.

  `build/2` owns the build and the boot: compile the `ref`, start the peer
  with the build's beam directory on its code path (`-pa`), and return the
  node. The code path matters: the decoder pulls the bytes with
  `:code.get_object_code/1`, which resolves the object file through the
  peer's code path, not the loaded filename. The decoder then
  verifies what the builder produced (`:code.is_loaded/1`, the module's md5
  against the artifact's content hash) — a peer that does not hold the
  candidate's bytes is refused at prepare, never remembered broken. A
  candidate's code never displaces current in the host VM before its
  promotion: it runs in the peer until `activate/2` pulls the bytes over.
  """

  @doc "Boots the peer holding `candidate`'s module, built from its `ref`."
  @callback build(candidate :: Ash.Resource.record(), ctx :: map()) ::
              {:ok, %{node: node(), dir: Path.t()}} | {:error, reason :: term()}
end
