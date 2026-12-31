defmodule AshPromotion.KindFpgaTest do
  @moduledoc """
  The FPGA decoder: prepare decodes the locator's image, demands its content
  hash and pins the outcome codes; evaluate packs the packet through the
  wire, asks the device on the candidate's bank and maps the three statuses
  (answered → outcome code → outcome map, unknown passes through — I9,
  refused → `{:error, :refused_by_device}`); a completion from another
  generation is `{:stale_generation, gen}`, never retried; references are
  the bank's in-flight count; release is the device's soft purge.
  """

  use Promotion.Test.DataCase, async: false

  alias AshPromotion.Device
  alias AshPromotion.Device.Sim
  alias AshPromotion.Fpga.Image
  alias AshPromotion.Fpga.Wire
  alias AshPromotion.Kind.Fpga
  alias AshRules.Ir.Bundle
  alias AshRules.Ir.Fact
  alias AshRules.Ir.OutcomeDeclaration
  alias AshRules.Ir.Predicate
  alias AshRules.Ir.Rule

  @outcome_map %{
    "noncompliant" => "review",
    "compliant" => "routine",
    "not_applicable" => "routine"
  }
  @codes %{"noncompliant" => 2, "compliant" => 1, "not_applicable" => 0}

  if Code.ensure_loaded?(AshRules.Ir) do
    setup do
      {:ok, handle} = Device.open()
      %{handle: handle}
    end

    describe "prepare/2" do
      test "decodes the image, demands its hash and reports the digest" do
        image = boolean_image()
        candidate = candidate(image)

        assert {:ok, prepared} = Fpga.prepare(candidate, %{})
        assert prepared.hash == Image.sha256(image)
        assert prepared.hash == candidate.artifact["content_hash"]
        assert prepared.bank == 0
        assert prepared.generation == Device.status().generation
        assert Fpga.prepared_digest(prepared, %{}) == prepared.hash
      end

      test "a missing locator and a wrong hash are refused" do
        image = boolean_image()

        assert {:error, {:artifact_missing_locator, "image"}} =
                 Fpga.prepare(candidate(image, locator: %{}), %{})

        assert {:error, {:prepared_hash_mismatch, "deadbeef", actual}} =
                 Fpga.prepare(candidate(image, content_hash: "deadbeef"), %{})

        assert actual == Image.sha256(image)
      end

      test "outcome codes that disagree with the image are refused" do
        image = boolean_image()

        assert {:error, {:outcome_codes_mismatch, _, _, _}} =
                 Fpga.prepare(candidate(image, outcome_codes: %{"noncompliant" => 9}), %{})
      end

      test "bytes that are not an image are refused" do
        junk = Base.encode64("not an image at all")

        candidate = %{
          artifact: %{
            "content_hash" => Image.sha256("not an image at all"),
            "locator" => %{"image" => junk}
          },
          decoder_opts: %{}
        }

        assert {:error, {:bad_image, :malformed}} = Fpga.prepare(candidate, %{})
      end
    end

    describe "evaluate/3" do
      test "status 0 maps the outcome code through the outcome map" do
        image = boolean_image()
        candidate = candidate(image)
        assert {:ok, prepared} = Fpga.prepare(candidate, %{})
        load(prepared)

        packet = packet(%{"flag" => true})

        assert {:ok, "review"} =
                 Fpga.evaluate(prepared, packet, %{decoder_opts: candidate.decoder_opts})

        # flag false → compliant → routine
        assert {:ok, "routine"} =
                 Fpga.evaluate(prepared, packet(%{"flag" => false}), %{
                   decoder_opts: candidate.decoder_opts
                 })

        # an unmapped slot outcome is refused, never coerced (I9's complement)
        assert {:error, {:unmapped_outcome, "noncompliant"}} =
                 Fpga.evaluate(prepared, packet, %{decoder_opts: %{"outcome_map" => %{}}})
      end

      test "status 1 (a maybe row) passes through as :unknown" do
        image = maybe_image()
        candidate = candidate(image)
        assert {:ok, prepared} = Fpga.prepare(candidate, %{})
        load(prepared)

        assert :unknown =
                 Fpga.evaluate(prepared, packet(%{}), %{decoder_opts: candidate.decoder_opts})
      end

      test "status 2 (an unloaded bank) is refused by the device" do
        image = boolean_image()
        candidate = candidate(image)
        assert {:ok, prepared} = Fpga.prepare(candidate, %{})

        assert {:error, :refused_by_device} =
                 Fpga.evaluate(prepared, packet(%{"flag" => true}), %{
                   decoder_opts: candidate.decoder_opts
                 })
      end

      test "a completion from another generation is stale, never answered" do
        image = boolean_image()
        candidate = candidate(image)
        assert {:ok, prepared} = Fpga.prepare(candidate, %{})
        load(prepared)

        # a fresh boot of the fabric: same bytes, new generation
        {:ok, _new} = Device.open()
        load(prepared)

        assert {:error, {:stale_generation, gen}} =
                 Fpga.evaluate(prepared, packet(%{"flag" => true}), %{
                   decoder_opts: candidate.decoder_opts
                 })

        assert gen == Device.status().generation
        assert gen != prepared.generation
      end

      test "bank comes from decoder_opts: bank 0 stays empty while bank 1 serves" do
        image0 = boolean_image()
        candidate0 = candidate(image0, bank: 0)
        assert {:ok, prepared0} = Fpga.prepare(candidate0, %{})

        image1 = boolean_image()
        candidate1 = candidate(image1, bank: 1)
        assert {:ok, prepared1} = Fpga.prepare(candidate1, %{})

        # only bank 1 is loaded: the decoder must route by its own bank
        load(prepared1)

        assert {:ok, "review"} =
                 Fpga.evaluate(prepared1, packet(%{"flag" => true}), %{
                   decoder_opts: candidate1.decoder_opts
                 })

        assert {:error, :refused_by_device} =
                 Fpga.evaluate(prepared0, packet(%{"flag" => true}), %{
                   decoder_opts: candidate0.decoder_opts
                 })
      end
    end

    describe "activate/2" do
      test "switches the bank on the device and keeps the generation" do
        image = boolean_image()
        candidate = candidate(image)
        assert {:ok, prepared} = Fpga.prepare(candidate, %{})
        load(prepared)

        assert :ok = Fpga.activate(prepared, %{})
        assert %{epoch: 1} = Device.status()
      end

      test "a device rebooted between prepare and activate is drift, refused" do
        image = boolean_image()
        candidate = candidate(image)
        assert {:ok, prepared} = Fpga.prepare(candidate, %{})

        {:ok, _new} = Device.open()
        load(prepared)

        assert {:error, {:stale_generation, _gen}} = Fpga.activate(prepared, %{})
      end
    end

    describe "references/2 and release/2" do
      test "references are the bank's in-flight count; release refuses while parked" do
        image = boolean_image()
        candidate = candidate(image)
        assert {:ok, prepared} = Fpga.prepare(candidate, %{})
        load(prepared)

        assert Fpga.references(prepared, %{}) == 0

        {:ok, {_module, sim}} = Device.device()

        Sim.park(sim, 0, fn ->
          assert Fpga.references(prepared, %{}) == 1
          assert {:error, :in_flight} = Fpga.release(prepared, %{})
        end)

        assert :ok = Fpga.release(prepared, %{})

        # the bank is released: evaluations refuse until it is loaded again
        assert {:error, :refused_by_device} =
                 Fpga.evaluate(prepared, packet(%{"flag" => true}), %{
                   decoder_opts: candidate.decoder_opts
                 })
      end
    end

    test "agree?/3 is equality and live_shadow? is true (the inactive bank)" do
      assert Fpga.agree?("review", "review", %{})
      refute Fpga.agree?("review", "routine", %{})
      assert Fpga.live_shadow?() == true
    end

    # --- builders --------------------------------------------------------------

    defp boolean_image do
      facts = [Fact.new("flag", :boolean)]

      rule =
        Rule.new(
          id: "r0",
          name: "flag rule",
          revision: "1",
          severity: :medium,
          applicability: [],
          failure_conditions: [
            %Predicate{op: :has, subject: "subject", name: "flag", value: true}
          ],
          outcome: OutcomeDeclaration.new(:noncompliant, "gap"),
          controls: [],
          evidence: []
        )

      bundle = Bundle.new([rule], facts, combining: :first_applicable)
      {:ok, image} = Image.lower(bundle, outcome_codes: @codes)
      image
    end

    # A `missing: :unknown` field the lowering refuses but the wire carries:
    # an absent field is unknown, the row is maybe, nothing matches -> status 1.
    defp maybe_image do
      %Wire{
        fields: [%{index: 0, name: "amount", width: 32, kind: 0x80, valid_index: 0}],
        symbols: [],
        outcomes: ["not_applicable", "compliant", "noncompliant"],
        rows: [%{priority: 0, outcome: 1, comparators: [{0, 0, 5}]}],
        default_outcome: 0
      }
      |> then(fn image ->
        {:ok, bytes} = Wire.encode_image(image)
        bytes
      end)
    end

    defp candidate(image, opts \\ []) do
      locator = %{"image" => Base.encode64(image)}
      content_hash = Keyword.get(opts, :content_hash, Image.sha256(image))
      bank = Keyword.get(opts, :bank, 0)
      outcome_codes = Keyword.get(opts, :outcome_codes, @codes)

      %{
        artifact: %{
          "type" => "table_image",
          "key" => "test.slot",
          "version" => 1,
          "content_hash" => content_hash,
          "locator" => locator
        },
        decoder_opts: %{
          "outcome_codes" => outcome_codes,
          "outcome_map" => @outcome_map,
          "bank" => bank
        }
      }
    end

    defp load(prepared), do: {:ok, _} = Device.load(prepared.bank, prepared.image)

    defp wire_words(image, payload) do
      {:ok, parsed} = Wire.decode_image(image)
      {:ok, words} = Wire.encode_packet(parsed, payload)
      words
    end

    defp packet(payload) do
      %AshPromotion.Packet{
        request_id: "req",
        slot_key: "test.slot",
        epoch: 0,
        candidate_id: "cand",
        artifact_digest: "digest",
        needs: [],
        payload: payload
      }
    end
  end
end
