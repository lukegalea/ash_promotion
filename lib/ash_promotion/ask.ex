defmodule AshPromotion.Ask do
  @moduledoc false

  require Logger
  # The dispatch behind `AshPromotion.ask/3`: pointer read → packet → current
  # evaluation → residual routing on unknown → seam journal + shadow lane.

  alias AshPromotion.{Counters, Info, Packet, Pointer, Result, Telemetry}

  @spec ask(String.t() | atom(), map(), keyword()) ::
          {:ok, Result.t()} | {:error, term()}
  def ask(slot_key, request, opts) do
    slot_key = to_string(slot_key)
    request_id = Ash.UUID.generate()
    started = System.monotonic_time(:microsecond)

    case pointer(slot_key) do
      {:ok, pointer} ->
        Telemetry.ask_start(pointer, request_id)

        result = serve(pointer, request, request_id, started, opts)
        Telemetry.ask_stop(pointer, request_id, result)

        {:ok, result}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp pointer(slot_key) do
    with :error <- Pointer.get(slot_key) do
      case Pointer.load(slot_key) do
        {:ok, pointer} ->
          Pointer.put(pointer)
          {:ok, pointer}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp serve(pointer, request, request_id, started, opts) do
    payload = Map.new(request || %{})

    packet = %Packet{
      request_id: request_id,
      slot_key: pointer.slot_key,
      epoch: pointer.epoch,
      candidate_id: pointer.candidate_id,
      artifact_digest: artifact_digest(pointer),
      needs: pointer_artifact_needs(pointer),
      payload: payload
    }

    Counters.enter(pointer.candidate_id)

    outcome =
      try do
        evaluate_current(pointer, packet)
      after
        Counters.leave(pointer.candidate_id)
      end

    latency_us = System.monotonic_time(:microsecond) - started
    {status, value, residual} = route(pointer, packet, outcome)

    result = %Result{
      request_id: request_id,
      slot_key: pointer.slot_key,
      epoch: pointer.epoch,
      candidate_id: pointer.candidate_id,
      artifact: pointer_artifact(pointer),
      status: status,
      value: value,
      residual: residual,
      latency_us: latency_us
    }

    journal(pointer, packet, result, opts)
    result
  end

  defp evaluate_current(pointer, packet) do
    if is_nil(pointer.decoder) or is_nil(pointer.prepared) do
      {:error, {:slot_not_serving, pointer.slot_key}}
    else
      pointer.decoder.evaluate(pointer.prepared, packet, %{
        slot_key: pointer.slot_key,
        decoder_opts: pointer.decoder_opts || %{}
      })
    end
  end

  # I9: the adapter's :unknown is never coerced — it routes through the slot's
  # residual route, whose answer (or lack of one) is the caller's answer.
  defp route(pointer, packet, outcome) do
    case outcome do
      {:ok, value} ->
        {:answered, value, nil}

      :unknown ->
        residual = AshPromotion.Info.residual!()
        ctx = %{slot_key: pointer.slot_key, epoch: pointer.epoch, route: pointer.residual_route}

        case residual.route(pointer.residual_route, packet, ctx) do
          {:answered, value, ref} -> {:answered, value, ref}
          {:unknown, ref} -> {:unknown, nil, ref}
          {:error, reason} -> {:refused, nil, {:residual_error, reason}}
          other -> {:refused, nil, {:residual_bad_return, other}}
        end

      {:error, reason} ->
        {:refused, nil, {:evaluate_error, reason}}

      other ->
        {:refused, nil, {:decoder_bad_return, other}}
    end
  end

  defp journal(pointer, packet, result, opts) do
    record? = Keyword.get(opts, :record?, journal_record?(pointer))
    force_shadow? = Keyword.get(opts, :shadow?, false)

    if record? and sampled?(pointer) do
      row = Info.seam_row()

      attrs = %{
        slot_id: pointer.slot_id,
        epoch: pointer.epoch,
        seq: Counters.next_seq(pointer.slot_id, pointer.epoch),
        request_id: packet.request_id,
        request: packet.payload,
        result: %{
          "status" => to_string(result.status),
          "value" => safe_value(result.value),
          "residual" => residual_ref(result.residual)
        },
        candidate_id: pointer.candidate_id,
        latency_us: result.latency_us
      }

      case Ash.create(row, attrs, authorize?: false) do
        {:ok, seam_row} ->
          maybe_shadow(pointer, seam_row, packet, result, force_shadow?)

        {:error, reason} ->
          Logger.warning("ash_promotion: seam row refused: #{inspect(reason)}")

          :telemetry.execute([:ash_promotion, :ask, :exception], %{}, %{
            slot_key: pointer.slot_key,
            request_id: packet.request_id,
            stage: :journal,
            reason: inspect(reason)
          })

          :ok
      end
    else
      :ok
    end
  end

  # I8: the shadow evaluates the same packet AFTER the caller's answer exists,
  # never serves, and writes only to the row's shadow lane.
  defp maybe_shadow(pointer, seam_row, packet, result, force_shadow?) do
    if shadow_lane?(pointer, force_shadow?) do
      diff = run_shadow(pointer, seam_row, packet, result)
      Telemetry.shadow_diff(pointer, packet.request_id, diff["diff"] == true)
    end

    :ok
  end

  defp shadow_lane?(pointer, force_shadow?) do
    live_shadow? = pointer.live_shadow? || false
    shadow_decoder = pointer.shadow_decoder

    (force_shadow? or not is_nil(pointer.shadow_candidate_id)) and live_shadow? and
      not is_nil(shadow_decoder) and not is_nil(pointer.shadow_prepared)
  end

  defp run_shadow(pointer, seam_row, packet, result) do
    Counters.enter(pointer.shadow_candidate_id)

    shadow_outcome =
      try do
        pointer.shadow_decoder.evaluate(pointer.shadow_prepared, packet, %{
          shadow: true,
          decoder_opts: pointer.shadow_decoder_opts || %{}
        })
      after
        Counters.leave(pointer.shadow_candidate_id)
      end

    agree? = agrees?(pointer, packet, result, shadow_outcome)
    diff = shadow_diff(shadow_outcome, agree?)

    _ =
      Ash.update(
        seam_row,
        %{shadow: %{"candidate_id" => pointer.shadow_candidate_id, "result" => diff}},
        action: :attach_shadow,
        authorize?: false
      )

    diff
  end

  defp agrees?(pointer, packet, result, shadow_outcome) do
    pointer.decoder &&
      function_exported?(pointer.decoder, :agree?, 3) &&
      pointer.decoder.agree?(
        caller_decoder_value(result),
        shadow_value(shadow_outcome),
        %{shadow: true}
      )
  end

  defp shadow_diff(shadow_outcome, agree?) do
    case shadow_outcome do
      {:ok, value} ->
        %{"status" => "answered", "value" => safe_value(value), "diff" => agree? == false}

      :unknown ->
        %{"status" => "unknown", "value" => nil, "diff" => false}

      {:error, reason} ->
        %{"status" => "errored", "value" => nil, "diff" => false, "error" => inspect(reason)}

      other ->
        %{"status" => "errored", "value" => nil, "diff" => false, "error" => inspect(other)}
    end
  end

  # The current candidate's value for the agree? comparison, re-read from the
  # decoder with the same packet: an agree? that needs the current answer gets
  # the real one, never the caller's wrapped result.
  # What the current decoder itself answered: the caller's value when it
  # settled the ask; :unknown when the residual route answered instead. The
  # shadow compares against the decoder's answer, never the residual's.
  defp caller_decoder_value(%AshPromotion.Result{status: :answered, residual: nil, value: value}),
    do: value

  defp caller_decoder_value(%AshPromotion.Result{}), do: :unknown

  defp shadow_value({:ok, value}), do: value
  defp shadow_value(_), do: nil

  defp sampled?(pointer) do
    sample = pointer.journal["sample"] || pointer.journal[:sample] || 1.0
    sample >= 1.0 or :rand.uniform() < sample
  end

  defp journal_record?(pointer) do
    record = pointer.journal["record"] || pointer.journal[:record]
    record != false
  end

  defp pointer_artifact(pointer), do: pointer.artifact || %{}

  defp pointer_artifact_needs(_pointer), do: []

  defp artifact_digest(pointer) do
    case pointer.artifact do
      %{"content_hash" => hash} -> hash
      _ -> "unknown"
    end
  end

  defp residual_ref(nil), do: nil
  defp residual_ref(ref), do: safe_value(ref)

  defp safe_value(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_atom(value),
       do: value

  defp safe_value(value), do: inspect(value)
end
