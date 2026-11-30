-- The n-th id after `base` (n = 0 is `base` itself): its random tail stepped,
-- as cid_rev_after steps a floor's within one microsecond. A push records a
-- commit's changes a batch a statement (api.recordChanges): the batch's
-- first id is minted by cid_rev_after, above the branch's last revision, and
-- the rest follow it in the changes' order. The ids stay the database's to
-- mint (invariant 3): the server passes none, only the order of its rows.
CREATE FUNCTION cid_rev_step(base uuid, n bigint) RETURNS uuid LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT encode(overlay(uuid_send(base) PLACING
    int8send(('x' || encode(substring(uuid_send(base) FROM 9 FOR 8), 'hex'))::bit(64)::bigint + n) FROM 9 FOR 8), 'hex')::uuid
$$;
