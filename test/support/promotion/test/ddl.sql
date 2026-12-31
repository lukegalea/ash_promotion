-- The test host's schema, brought up once by Promotion.Test.Repo.ensure_schema/0.
CREATE TABLE IF NOT EXISTS test_slots (
  id uuid PRIMARY KEY,
  key text NOT NULL,
  title text,
  contract jsonb,
  contract_digest text NOT NULL,
  residual_route jsonb,
  epoch bigint NOT NULL DEFAULT 0,
  current_candidate_id uuid,
  shadow_candidate_id uuid,
  shadow_run_id uuid,
  retired_candidate_id uuid,
  journal jsonb,
  guard jsonb,
  reading jsonb,
  drift_max double precision,
  inserted_at timestamp NOT NULL DEFAULT now(),
  updated_at timestamp NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS test_slots_unique_key ON test_slots (key);

CREATE TABLE IF NOT EXISTS test_candidates (
  id uuid PRIMARY KEY,
  slot_id uuid NOT NULL,
  sequence bigint NOT NULL,
  kind text NOT NULL,
  artifact jsonb NOT NULL,
  claim text NOT NULL,
  decoder text,
  decoder_opts jsonb,
  proposal jsonb NOT NULL,
  parent_candidate_id uuid,
  manifest_digest text,
  needs jsonb,
  acceptance jsonb,
  prepared_hash text,
  promoted_by_id uuid,
  promoted_at timestamp,
  released_at timestamp,
  status text NOT NULL,
  inserted_at timestamp NOT NULL DEFAULT now(),
  updated_at timestamp NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS test_candidates_unique_sequence ON test_candidates (slot_id, sequence);

CREATE TABLE IF NOT EXISTS test_shadow_runs (
  id uuid PRIMARY KEY,
  slot_id uuid NOT NULL,
  candidate_id uuid NOT NULL,
  candidate_hash text NOT NULL,
  contract_digest text NOT NULL,
  journal jsonb,
  mode text NOT NULL,
  counts jsonb,
  examples jsonb,
  gate text,
  gate_reasons jsonb,
  complete boolean NOT NULL DEFAULT false,
  run_id uuid,
  inserted_at timestamp NOT NULL DEFAULT now(),
  updated_at timestamp NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS test_shadow_runs_identity ON test_shadow_runs (candidate_id, candidate_hash);

CREATE TABLE IF NOT EXISTS test_seam_rows (
  id uuid PRIMARY KEY,
  slot_id uuid NOT NULL,
  epoch bigint NOT NULL,
  seq bigint NOT NULL,
  request_id uuid NOT NULL,
  request jsonb NOT NULL,
  result jsonb NOT NULL,
  candidate_id uuid NOT NULL,
  shadow jsonb,
  latency_us bigint,
  recorded_at timestamp NOT NULL,
  inserted_at timestamp NOT NULL DEFAULT now(),
  updated_at timestamp NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS test_seam_rows_unique_position ON test_seam_rows (slot_id, epoch, seq);
