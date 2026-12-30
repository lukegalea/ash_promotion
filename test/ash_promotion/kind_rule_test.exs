defmodule AshPromotion.KindRuleTest do
  @moduledoc """
  The rule decoder: prepare decodes the locator's bundle through the IR's own
  checker and demands its content hash; evaluate maps the bundle's overall
  outcome through the decoder's outcome map (an `unknown` passes through
  untouched — I9); `agree?/3` is equality.

  The whole file is conditional on `ash_rules` being loaded: the package's
  optional dependencies are optional, and a host without them still compiles
  and tests the rest of the suite.
  """

  use Promotion.Test.DataCase, async: false

  if Code.ensure_loaded?(AshRules.Ir) do
    @outcome_map %{"noncompliant" => "review", "compliant" => "routine"}

    describe "prepare/2" do
      test "decodes the locator's bundle and matches the artifact's content hash" do
        candidate = rule_candidate()

        assert {:ok, prepared} = AshPromotion.Kind.Rule.prepare(candidate, %{})
        assert prepared.hash == AshRules.Ir.Bundle.content_hash(prepared.bundle)
        assert prepared.hash == candidate.artifact["content_hash"]
      end

      test "a bundle whose hash does not match the artifact is refused, never loaded" do
        candidate = rule_candidate(hash: "stale-hash")

        assert {:error, {:prepared_hash_mismatch, "stale-hash", actual}} =
                 AshPromotion.Kind.Rule.prepare(candidate, %{})

        assert is_binary(actual)
      end

      test "a bundle that does not verify is refused, never remembered broken" do
        rule = Map.delete(hd(bundle()["rules"]), "severity")
        candidate = rule_candidate(bundle: Map.put(bundle(), "rules", [rule]))

        assert {:error, refusal} = AshPromotion.Kind.Rule.prepare(candidate, %{})
        assert is_binary(refusal) or is_list(refusal)
      end
    end

    describe "evaluate/3" do
      test "a fired rule maps through the outcome map" do
        {:ok, prepared} = AshPromotion.Kind.Rule.prepare(rule_candidate(), %{})

        payload = %{"premium" => true, "escalated" => true, "high_value" => true}

        assert AshPromotion.Kind.Rule.evaluate(prepared, packet(payload), ctx()) ==
                 {:ok, "review"}
      end

      test "a compliant rule maps through the outcome map" do
        {:ok, prepared} = AshPromotion.Kind.Rule.prepare(rule_candidate(), %{})

        payload = %{"premium" => true, "escalated" => false, "high_value" => false}

        assert AshPromotion.Kind.Rule.evaluate(prepared, packet(payload), ctx()) ==
                 {:ok, "routine"}
      end

      test "a fact absent with missing: :unknown stays unknown (I9)" do
        {:ok, prepared} = AshPromotion.Kind.Rule.prepare(rule_candidate(), %{})

        payload = %{"premium" => true, "escalated" => false}

        assert AshPromotion.Kind.Rule.evaluate(prepared, packet(payload), ctx()) == :unknown
      end

      test "an unmapped known outcome is refused, never coerced to a default" do
        {:ok, prepared} =
          AshPromotion.Kind.Rule.prepare(rule_candidate(bundle: all_false_bundle()), %{})

        assert {:error, {:unmapped_outcome, :not_applicable}} =
                 AshPromotion.Kind.Rule.evaluate(prepared, packet(%{}), ctx())
      end
    end

    test "agree?/3 is equality" do
      assert AshPromotion.Kind.Rule.agree?("routine", "routine", %{})
      refute AshPromotion.Kind.Rule.agree?("routine", "review", %{})
    end
  end

  # A minimal bundle in the IR's JSON shape: one rule that fires
  # (:noncompliant) exactly when a premium is escalated, and one rule whose
  # `high_value` fact has `missing: :unknown` absence semantics.
  defp bundle do
    %{
      "revision" => "1",
      "fact_schema_revision" => "1",
      "combining" => "deny_overrides",
      "fact_schema" => [
        %{"name" => "premium", "type" => "boolean"},
        %{"name" => "escalated", "type" => "boolean"},
        %{"name" => "high_value", "type" => "boolean", "missing" => "unknown"}
      ],
      "rules" => [
        %{
          "id" => "route.premium",
          "name" => "Premium routes to review",
          "revision" => "1",
          "severity" => "medium",
          "applicability" => [predicate("premium", true)],
          "failure_conditions" => [predicate("escalated", true)],
          "outcome" => %{"outcome" => "noncompliant", "gap" => "route.premium"},
          "controls" => [],
          "evidence" => []
        },
        %{
          "id" => "route.high_value",
          "name" => "High value routes to review",
          "revision" => "1",
          "severity" => "low",
          "applicability" => [predicate("high_value", true)],
          "failure_conditions" => [],
          "outcome" => %{"outcome" => "noncompliant", "gap" => "route.high_value"},
          "controls" => [],
          "evidence" => []
        }
      ]
    }
  end

  # A single-rule bundle whose only fact has the default `missing: :false`
  # semantics: with no facts supplied the rule is :not_applicable.
  defp all_false_bundle do
    %{
      "revision" => "1",
      "fact_schema_revision" => "1",
      "combining" => "deny_overrides",
      "fact_schema" => [%{"name" => "premium", "type" => "boolean"}],
      "rules" => [
        %{
          "id" => "route.premium",
          "name" => "Premium routes to review",
          "revision" => "1",
          "severity" => "medium",
          "applicability" => [predicate("premium", true)],
          "failure_conditions" => [],
          "outcome" => %{"outcome" => "noncompliant", "gap" => "route.premium"},
          "controls" => [],
          "evidence" => []
        }
      ]
    }
  end

  defp predicate(name, value) do
    %{"op" => "has", "subject" => "subject", "name" => name, "value" => value}
  end

  defp rule_candidate(opts \\ []) do
    bundle = opts[:bundle] || bundle()

    hash =
      opts[:hash] ||
        case AshRules.Ir.decode(Jason.encode!(bundle)) do
          {:ok, decoded} -> AshRules.Ir.Bundle.content_hash(decoded)
          _ -> "undecodable"
        end

    %{
      artifact: %{
        "type" => "rule_set",
        "key" => "rule.slot",
        "version" => 1,
        "content_hash" => hash,
        "locator" => %{"bundle_json" => Jason.encode!(bundle)}
      }
    }
  end

  defp ctx do
    %{decoder_opts: %{"outcome_map" => @outcome_map}}
  end

  defp packet(payload) do
    %AshPromotion.Packet{
      request_id: Ash.UUID.generate(),
      slot_key: "rule.slot",
      epoch: 1,
      candidate_id: Ash.UUID.generate(),
      artifact_digest: "digest",
      needs: [],
      payload: payload
    }
  end
end
