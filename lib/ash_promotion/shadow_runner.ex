defmodule AshPromotion.ShadowRunner do
  @moduledoc """
  The shadow replay: for each `SeamRow` in the run's journal range —

    1. **baseline control** (ADR 0077): re-evaluate the *current* candidate and
       compare with the recorded result; a mismatch is `unreproducible`, and an
       unreproducible row is never compared. A slot promoting for the first
       time has no current candidate — the recorded history itself is then the
       baseline;
    2. evaluate the candidate on the request; classify
       `agree | diverge | unknown_current | unknown_candidate | errored`;
    3. `complete: true` unless the row count is short of the journal (then
       `complete: false`, `gate: :inconclusive` — errored is never counted as
       failed).

  Gate: `claim: :equivalent` fails when a case diverged or the candidate was
  unknown where the current one answered, is inconclusive when a case errored
  (it was never compared), and otherwise passes once `acceptance.min_cases`
  cases agree. `claim: :improves` is inconclusive when a case errored, and
  otherwise passes iff the held-out verdict recorded on the acceptance is met,
  every divergence class has the person's acknowledged review, and `min_cases`
  is met. Over a journal that holds rows, `min_cases` is never less than one.

  An empty journal (the slot had no rows when the run was opened) has nothing to
  compare, and an `:equivalent` run over it passes unless the acceptance states
  `min_cases`. That is deliberate: it is how a new slot's first candidate is
  promoted. The pass says nothing about the candidate's answers; `counts["n"]` is
  `0`, and the person approving is the check.
  """

  alias AshPromotion.{Info, Packet}

  @spec replay(Ash.Resource.record(), keyword()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def replay(shadow_run, _opts \\ []) do
    slot = Ash.get!(Info.slot(), shadow_run.slot_id, authorize?: false)
    candidate = Ash.get!(Info.candidate(), shadow_run.candidate_id, authorize?: false)

    with {:ok, candidate_prepared} <- AshPromotion.Kind.prepare(candidate, slot: slot),
         {:ok, candidate_decoder} <- AshPromotion.Kind.decoder(candidate),
         {:ok, baseline} <- baseline(slot),
         {:ok, rows} <- rows(slot, shadow_run.journal) do
      counts = empty_counts()

      {examples, counts, rows_consumed} =
        walk(rows, slot, baseline, candidate_decoder, candidate_prepared, counts)

      counts = Map.put(counts, :n, rows_consumed)
      gate = gate(candidate, counts)
      complete = rows_consumed == Map.get(shadow_run.journal || %{}, "n", rows_consumed)
      journal = Map.put(shadow_run.journal || %{}, "digest", journal_digest(rows))

      Ash.update(
        shadow_run,
        %{
          counts: counts,
          examples: examples,
          gate: gate,
          gate_reasons: reasons(candidate, counts, complete),
          complete: complete,
          journal: journal
        },
        action: :complete,
        authorize?: false
      )
    else
      {:error, reason} ->
        Ash.update(shadow_run, %{gate_reasons: [inspect(reason)]},
          action: :fail,
          authorize?: false
        )
    end
  end

  @doc "The canonical digest of a seam range (I3's journal key)."
  @spec journal_digest([Ash.Resource.record()]) :: String.t()
  def journal_digest(rows) do
    payload =
      rows
      |> Enum.map(fn row ->
        %{"seq" => row.seq, "request" => row.request, "result" => row.result}
      end)
      |> Jcs.encode()

    :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)
  end

  # The baseline control: the current candidate re-evaluated against the
  # recorded results. A slot promoting for the first time has no current
  # candidate — the recorded history itself is then the baseline (ADR 0077:
  # a candidate is judged against recorded history), so rows compare the
  # candidate's answers against what the row recorded.
  defp baseline(slot) do
    case slot.current_candidate_id &&
           Ash.get(Info.candidate(), slot.current_candidate_id, authorize?: false) do
      {:ok, current} ->
        with {:ok, prepared} <- AshPromotion.Kind.prepare(current, slot: slot),
             {:ok, decoder} <- AshPromotion.Kind.decoder(current) do
          {:ok, %{decoder: decoder, prepared: prepared}}
        end

      _ ->
        {:ok, nil}
    end
  end

  # The recorded answer of a seam row, as the baseline reads it.
  defp recorded_answer(row) do
    result = row.result || %{}

    case result["status"] do
      "answered" -> {:ok, result["value"]}
      "unknown" -> :unknown
      _ -> {:error, :recorded_errored}
    end
  end

  defp rows(_slot, nil), do: {:error, {:no_journal, :empty}}

  defp rows(slot, journal) do
    with {:error, :missing_bounds} <- AshPromotion.SeamRange.rows(slot.id, journal) do
      {:error, {:no_journal, :missing_bounds}}
    end
  end

  defp walk(rows, slot, baseline, candidate_decoder, candidate_prepared, counts) do
    Enum.reduce(rows, {%{diverge: [], unreproducible: []}, counts, 0}, fn row,
                                                                          {examples, counts, n} ->
      {verdict, counts} =
        classify(row, slot, baseline, candidate_decoder, candidate_prepared, counts)

      examples = record_example(examples, verdict, row)
      {examples, counts, n + 1}
    end)
    |> then(fn {examples, counts, n} ->
      capped = %{
        diverge: Enum.take(examples.diverge, 50),
        unreproducible: Enum.take(examples.unreproducible, 50)
      }

      {capped, counts, n}
    end)
  end

  defp record_example(examples, verdict, row) do
    case verdict do
      :diverge -> Map.update!(examples, :diverge, &[row.request_id | &1])
      :unreproducible -> Map.update!(examples, :unreproducible, &[row.request_id | &1])
      _ -> examples
    end
  end

  defp classify(row, slot, baseline, candidate_decoder, candidate_prepared, counts) do
    packet = %Packet{
      request_id: row.request_id,
      slot_key: slot.key,
      epoch: row.epoch,
      candidate_id: nil,
      artifact_digest: "replay",
      needs: [],
      payload: row.request
    }

    candidate_answer = evaluate(candidate_decoder, candidate_prepared, packet)

    if errored?(candidate_answer) do
      {:errored, bump(counts, :errored)}
    else
      baseline_answer =
        if is_nil(baseline),
          do: recorded_answer(row),
          else: evaluate(baseline.decoder, baseline.prepared, packet)

      cond do
        not is_nil(baseline) and not reproduces?(baseline_answer, row) ->
          # ADR 0077 rule 3: a row the current candidate no longer reproduces is
          # never compared — the recorded result is the truth the candidate is
          # measured on. A recorded `unknown` the current still produces IS
          # reproduced (the record and the behaviour agree).
          {:unreproducible, bump(counts, :unreproducible)}

        errored?(baseline_answer) ->
          # A recorded-errored row (the recorded history's own error) is
          # uninformative: nothing to contradict, nothing to learn.
          {:agree, bump(counts, :agree)}

        true ->
          compare(baseline_answer, candidate_answer, counts)
      end
    end
  end

  defp evaluate(decoder, prepared, packet) do
    decoder.evaluate(prepared, packet, %{replay: true})
  rescue
    e -> {:error, Exception.format(:error, e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # ADR 0077 rule 3 helper: did the current candidate still produce what the
  # row recorded? A recorded `unknown` the current still produces IS reproduced
  # (the record and the behaviour agree), so the residual share is measurable.
  defp reproduces?({:ok, value}, row) do
    result = row.result || %{}
    recorded = result["value"]

    result["status"] == "answered" and equal?(value, recorded)
  end

  defp reproduces?(:unknown, row) do
    (row.result || %{})["status"] == "unknown"
  end

  defp reproduces?(_, _), do: false

  defp errored?({:error, _}), do: true
  defp errored?(_), do: false

  # The seam row stores non-plain values inspected; compare against both the
  # raw and the stringified form.
  defp equal?(value, recorded) do
    value == recorded or value == stringified(recorded) or inspect(value) == recorded
  end

  defp stringified(value) when is_atom(value) and not is_boolean(value), do: Atom.to_string(value)
  defp stringified(_), do: nil

  defp compare(:unknown, :unknown, counts), do: {:agree, bump(counts, :agree)}

  defp compare(:unknown, {:ok, _}, counts),
    do: {:unknown_current, bump(counts, :unknown_current)}

  defp compare({:ok, _}, :unknown, counts),
    do: {:unknown_candidate, bump(counts, :unknown_candidate)}

  defp compare({:ok, recorded}, {:ok, value}, counts) do
    if equal?(value, recorded) do
      {:agree, bump(counts, :agree)}
    else
      {:diverge, bump(counts, :diverge)}
    end
  end

  defp bump(counts, key), do: Map.update!(counts, key, &(&1 + 1))

  defp empty_counts do
    %{
      n: 0,
      agree: 0,
      diverge: 0,
      unknown_current: 0,
      unknown_candidate: 0,
      unreproducible: 0,
      errored: 0
    }
  end

  defp gate(candidate, counts) do
    acceptance = candidate.acceptance || %{}

    if candidate.claim == :equivalent do
      equivalent_gate(acceptance, counts)
    else
      improves_gate(acceptance, counts)
    end
  end

  # An errored case was never compared, so a run that holds one proves nothing
  # about equivalence either way: inconclusive, unless a compared case already
  # disproved it. An unknown where the current candidate answered is not the same
  # behaviour, so it disproves it.
  defp equivalent_gate(acceptance, counts) do
    cond do
      counts.diverge > 0 or counts.unknown_candidate > 0 -> :fail
      counts.errored > 0 -> :inconclusive
      counts.agree >= min_cases(acceptance, counts) -> :pass
      true -> :fail
    end
  end

  defp improves_gate(acceptance, counts) do
    held_out = acceptance["held_out"] || %{}

    cond do
      counts.errored > 0 ->
        :inconclusive

      to_string(held_out["verdict"]) in ["better", "equal"] and
        (acceptance["review_divergence"] == true or counts.diverge == 0) and
          counts.agree >= min_cases(acceptance, counts) ->
        :pass

      true ->
        :fail
    end
  end

  # The fewest agreeing cases that pass: what the acceptance states, and never
  # fewer than one once the journal holds a row. An empty journal (a slot's first
  # candidate) has nothing to agree with and passes unless the acceptance asks
  # for cases.
  defp min_cases(acceptance, counts) do
    stated = acceptance["min_cases"] || 0
    if counts.n > 0, do: max(stated, 1), else: stated
  end

  defp reasons(_candidate, _counts, false), do: ["incomplete: row count short of the journal"]

  defp reasons(candidate, counts, true) do
    equivalent? = candidate.claim == :equivalent
    min_cases = min_cases(candidate.acceptance || %{}, counts)

    [
      {counts.diverge > 0, "diverged: #{counts.diverge}"},
      {counts.errored > 0, "errored: #{counts.errored} (never compared)"},
      {equivalent? and counts.unknown_candidate > 0,
       "unknown where the current candidate answered: #{counts.unknown_candidate}"},
      {counts.agree < min_cases, "agreed: #{counts.agree} of the #{min_cases} required"},
      {equivalent? and counts.unreproducible > 0,
       "unreproducible: #{counts.unreproducible} (excluded from the compare)"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end
end
