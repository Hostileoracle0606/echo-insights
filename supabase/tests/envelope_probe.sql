-- Envelope probe (NOT part of the pgTAP suite: it lives outside tests/database).
-- Feeds one envelope through the same checks the server applies to a record:
-- _enc_envelope_ok (version byte = 1, length 45..cap) and _enc_envelope_key
-- (the key id at bytes 1-16). It never decrypts anything.
--
-- Run against the LOCAL stack only (supabase start), e.g.:
--   psql "postgresql://postgres:postgres@127.0.0.1:54322/postgres" \
--     -v env_b64='<base64 of the envelope>' \
--     -v key_id='<uuid the envelope should name>' \
--     -v kind='entry' \
--     -f supabase/tests/envelope_probe.sql
-- kind is one of: turn entry entity relation follow_up asked_question
-- notebook brief forget_entry card brief_audio embedding.
-- Via docker (no local psql needed), against the local stack's DB container:
--   docker exec -i supabase_db_bjoevzvsdlhlcjywpyfx psql -U postgres \
--     -v env_b64='...' -v key_id='...' -v kind=entry < supabase/tests/envelope_probe.sql
-- Without the variables it prints a TAP skip line, so `supabase test db` (which
-- scans this folder) passes over it.
-- Output: envelope_len, cap, shape_ok (version + length), key_in_envelope,
-- key_matches. All three of shape_ok / key_matches must be true.
-- Envelope layout: [0]=1, [1..16]=key_id, [17..28]=nonce, ciphertext, 16-byte tag.

\if :{?env_b64}
with p as (
  select decode(:'env_b64', 'base64') as env,
         :'key_id'::uuid as key_id,
         public._enc_cap(:'kind') as cap
)
select octet_length(env)                          as envelope_len,
       cap,
       public._enc_envelope_ok(env, cap)          as shape_ok,
       public._enc_envelope_key(env)              as key_in_envelope,
       public._enc_envelope_key(env) = key_id     as key_matches
  from p;
\else
\echo 1..0 # SKIP envelope_probe.sql needs -v env_b64=... -v key_id=... -v kind=...
\endif
