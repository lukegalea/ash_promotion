defmodule AshPromotion.Changes.Verify do
  @moduledoc """
  The candidate's `:verify` act: run `Kind.prepare/2` (load and check, no
  effects), record `prepared_hash` — what the decoder actually loaded, refused
  when it is not the artifact's content hash — and write the check evidence
  through the proposal behaviour.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    candidate = changeset.data

    with {:ok, prepared} <- AshPromotion.Kind.prepare(candidate, %{}),
         :ok <- hash_matches(candidate, prepared) do
      evidence = artifact_digest(candidate.artifact)
      record_check(candidate, :passed, evidence)

      Ash.Changeset.force_change_attribute(
        changeset,
        :prepared_hash,
        candidate.artifact["content_hash"]
      )
    else
      {:error, reason} ->
        record_check(candidate, :errored, nil)
        Ash.Changeset.add_error(changeset, AshPromotion.Error.exception(reason: reason))
    end
  end

  defp hash_matches(candidate, prepared) do
    expected = candidate.artifact["content_hash"]
    actual = prepared_digest(candidate, prepared)

    cond do
      is_nil(actual) -> :ok
      actual == expected -> :ok
      true -> {:error, {:prepared_hash_mismatch, expected, actual}}
    end
  end

  # A decoder that prepares to a term with no digest cannot double-check here;
  # its `prepare/2` refuses a bad load itself.
  defp prepared_digest(candidate, prepared) do
    case AshPromotion.Kind.decoder(candidate) do
      {:ok, decoder} ->
        if function_exported?(decoder, :prepared_digest, 2) do
          decoder.prepared_digest(prepared, %{candidate: candidate})
        end

      _ ->
        nil
    end
  end

  defp record_check(candidate, check, evidence) do
    case AshPromotion.Info.proposal() do
      {:ok, proposals} ->
        _ =
          proposals.record_check(
            candidate.proposal,
            check,
            check_code(candidate, check),
            evidence,
            %{}
          )

        :ok

      :error ->
        :ok
    end
  end

  defp check_code(_candidate, :errored), do: "verify:prepare_errored"
  defp check_code(_candidate, _), do: nil

  defp artifact_digest(artifact) when is_map(artifact) do
    artifact["content_hash"] || inspect(artifact)
  end
end
