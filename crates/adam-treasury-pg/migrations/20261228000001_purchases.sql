-- A purchase (ADR 0003, amended 2026-12-28): a payment of one amount that credits another, which may expire. A plan sold for
-- a price that includes a tax or a service is one: the payer pays the price, and the owner may spend the credit, until its end.
--
-- `ob_top_up` gains the two terms. `credit` is what the owner is credited, NULL for a top-up, which credits its amount.
-- `credit_expires_at` is when the credited lot stops being drawable, NULL for never. Both are pinned when the payment is
-- asked for, like the other terms. The payment read back is still compared with `amount`, and with nothing new.
--
-- A refund or a chargeback of a purchase takes back the same share of the credit as it gave back of the price: all of it for all
-- of it. `ob_reverse` works that out, so its caller still names the money that moved.

ALTER TABLE ob_top_up
    ADD COLUMN credit bigint,
    ADD COLUMN credit_expires_at timestamptz,
    ADD CONSTRAINT ob_top_up_credit CHECK (credit > 0);

-- The guard, replaced: the two terms never change either. A payment settled before it was recorded gets them with its key.
CREATE OR REPLACE FUNCTION ob_top_up_guard() RETURNS trigger
    LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP <> 'UPDATE' THEN
        RAISE EXCEPTION 'ob_top_up: only a pending top-up may be read or closed; % refused', TG_OP
            USING ERRCODE = 'OB901';
    END IF;
    IF OLD.state = 'mismatched' AND OLD.mismatch_field = 'unrecorded' AND OLD.idem_key IS NULL
       AND NEW.state = 'pending' AND NEW.mismatch_field IS NULL AND NEW.idem_key IS NOT NULL
       AND (NEW.payment_id, NEW.owner, NEW.currency, NEW.label, NEW.amount, NEW.created_at,
            NEW.resolved_at, NEW.resolved_by)
           IS NOT DISTINCT FROM
           (OLD.payment_id, OLD.owner, OLD.currency, OLD.label, OLD.amount, OLD.created_at,
            OLD.resolved_at, OLD.resolved_by) THEN
        RETURN NEW;
    END IF;
    IF OLD.state = 'mismatched' AND NEW.state IN ('resolved_credited', 'resolved_dismissed')
       AND (NEW.payment_id, NEW.idem_key, NEW.owner, NEW.currency, NEW.label, NEW.amount,
            NEW.credit, NEW.credit_expires_at, NEW.created_at,
            NEW.mismatch_field, NEW.last_read_at)
           IS NOT DISTINCT FROM
           (OLD.payment_id, OLD.idem_key, OLD.owner, OLD.currency, OLD.label, OLD.amount,
            OLD.credit, OLD.credit_expires_at, OLD.created_at,
            OLD.mismatch_field, OLD.last_read_at)
       AND OLD.resolved_at IS NULL AND OLD.resolved_by IS NULL
       AND NEW.resolved_at IS NOT NULL AND NEW.resolved_by IS NOT NULL
       AND (NEW.state = 'resolved_dismissed' OR OLD.idem_key IS NOT NULL) THEN
        RETURN NEW;
    END IF;
    IF (NEW.payment_id, NEW.idem_key, NEW.owner, NEW.currency, NEW.label, NEW.amount,
            NEW.credit, NEW.credit_expires_at, NEW.created_at,
        NEW.resolved_at, NEW.resolved_by)
          IS DISTINCT FROM
          (OLD.payment_id, OLD.idem_key, OLD.owner, OLD.currency, OLD.label, OLD.amount,
            OLD.credit, OLD.credit_expires_at, OLD.created_at,
           OLD.resolved_at, OLD.resolved_by)
       OR OLD.state NOT IN ('pending', 'expired')
       OR (OLD.state = 'expired' AND NEW.state NOT IN ('credited', 'canceled', 'mismatched'))
       OR NEW.state IN ('resolved_credited', 'resolved_dismissed')
       OR (NEW.state = 'pending' AND NEW.mismatch_field IS NOT NULL) THEN
        RAISE EXCEPTION 'ob_top_up: only a pending top-up may be read or closed; % refused', TG_OP
            USING ERRCODE = 'OB901';
    END IF;
    RETURN NEW;
END
$$;

-- `ob_record_top_up` with the two terms, last and with a default, so the release before keeps working beside this one.
DROP FUNCTION ob_record_top_up(text, text, text, smallint, smallint, bigint);
CREATE FUNCTION ob_record_top_up(p_payment_id text, p_key text, p_owner text, p_currency smallint, p_label smallint, p_amount bigint,
                                 p_credit bigint DEFAULT NULL, p_credit_expires_micros bigint DEFAULT NULL)
 RETURNS boolean
 LANGUAGE plpgsql AS $$
DECLARE
    v_expires  timestamptz := ob_ts(p_credit_expires_micros);
    v_inserted boolean;
    v_stored   ob_top_up%ROWTYPE;
BEGIN
    IF p_amount IS NULL OR p_amount <= 0 OR p_credit <= 0 THEN
        RAISE EXCEPTION 'the amount of a top-up is positive' USING ERRCODE = 'OB009';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM ob_account a
                   WHERE a.owner = p_owner AND a.currency = p_currency AND a.label = p_label) THEN
        RAISE EXCEPTION 'no such account' USING ERRCODE = 'OB002';
    END IF;
    INSERT INTO ob_top_up (payment_id, idem_key, owner, currency, label, amount, credit, credit_expires_at)
        VALUES (p_payment_id, p_key, p_owner, p_currency, p_label, p_amount, p_credit, v_expires)
        ON CONFLICT (payment_id) DO NOTHING
        RETURNING true INTO v_inserted;
    IF v_inserted THEN
        RETURN false;
    END IF;
    SELECT t.* INTO v_stored FROM ob_top_up t WHERE t.payment_id = p_payment_id FOR UPDATE;
    IF v_stored.state = 'mismatched' AND v_stored.mismatch_field = 'unrecorded' AND v_stored.idem_key IS NULL
       AND (v_stored.owner, v_stored.currency, v_stored.label, v_stored.amount)
           IS NOT DISTINCT FROM (p_owner, p_currency, p_label, p_amount) THEN
        UPDATE ob_top_up SET idem_key = p_key, state = 'pending', mismatch_field = NULL, last_read_at = NULL,
                             credit = p_credit, credit_expires_at = v_expires
            WHERE payment_id = p_payment_id;
        RETURN false;
    END IF;
    IF (v_stored.idem_key, v_stored.owner, v_stored.currency, v_stored.label, v_stored.amount, v_stored.credit,
        v_stored.credit_expires_at)
       IS DISTINCT FROM (p_key, p_owner, p_currency, p_label, p_amount, p_credit, v_expires) THEN
        RAISE EXCEPTION 'the payment was already recorded as another top-up' USING ERRCODE = 'OB011';
    END IF;
    RETURN true;
END
$$;

-- `ob_settle_top_up` and `ob_resolve_top_up`, replaced with the same signatures: what is credited is the recorded credit.
CREATE OR REPLACE FUNCTION ob_settle_top_up(p_payment_id text, p_status text, p_owner text, p_currency smallint, p_label smallint, p_amount bigint, p_unrecorded text, p_config jsonb)
 RETURNS TABLE(o_outcome text, o_field text, o_account_id text, o_txn_id uuid, o_replayed boolean, o_repaid bigint, o_debt_added bigint, o_marked boolean)
 LANGUAGE plpgsql AS $$
DECLARE
    v_top      ob_top_up%ROWTYPE;
    v_field    text;
    v_inserted boolean;
    v_fits     boolean;
BEGIN
    IF p_status IS NULL OR p_status NOT IN ('pending', 'succeeded', 'canceled')
       OR p_unrecorded IS NULL OR p_unrecorded NOT IN ('refuse', 'credit') THEN
        RAISE EXCEPTION 'ob_settle_top_up: a status or a policy that is not one' USING ERRCODE = 'OB900';
    END IF;
    SELECT t.* INTO v_top FROM ob_top_up t WHERE t.payment_id = p_payment_id FOR UPDATE;

    IF NOT FOUND THEN
        IF p_status = 'canceled' THEN
            RETURN QUERY SELECT 'canceled', NULL::text, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint, false;
        ELSIF p_status = 'pending' THEN
            RETURN QUERY SELECT 'pending', NULL::text, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint, false;
        ELSIF p_owner IS NULL OR p_label IS NULL THEN
            RETURN QUERY SELECT 'not_ours', NULL::text, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint, false;
        ELSIF p_unrecorded = 'refuse' THEN
            v_fits := ob_is_id(p_payment_id, 255) AND ob_is_id(p_owner, 255) AND p_amount > 0
                      AND p_currency > 0 AND p_label > 0;
            IF v_fits THEN
                INSERT INTO ob_top_up (payment_id, idem_key, owner, currency, label, amount, state, mismatch_field,
                                       last_read_at)
                    VALUES (p_payment_id, NULL, p_owner, p_currency, p_label, p_amount, 'mismatched', 'unrecorded',
                            clock_timestamp())
                    ON CONFLICT (payment_id) DO NOTHING
                    RETURNING true INTO v_inserted;
            END IF;
            -- Another call recorded it first: it is not this call's mark.
            RETURN QUERY SELECT 'mismatch', 'unrecorded', NULL::text, NULL::uuid, false, 0::bigint, 0::bigint,
                                (v_inserted IS NOT NULL OR NOT v_fits);
        ELSE
            RETURN QUERY SELECT 'credited', NULL::text, c.o_account_id, c.o_txn_id, c.o_replayed, c.o_repaid,
                                c.o_debt_added, false
                FROM ob_credit('payment', p_payment_id, NULL, p_owner, p_currency, p_label, p_amount, NULL, p_config) c;
        END IF;
        RETURN;
    END IF;

    IF v_top.state IN ('mismatched', 'resolved_dismissed') THEN
        RETURN QUERY SELECT 'mismatch', v_top.mismatch_field, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint,
                            false;
        RETURN;
    END IF;
    IF v_top.state = 'canceled' THEN
        RETURN QUERY SELECT 'canceled', NULL::text, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint, false;
        RETURN;
    END IF;
    IF v_top.state IN ('credited', 'resolved_credited') THEN
        -- Booked already: the credit of the recorded terms answers again as a replay.
        RETURN QUERY SELECT 'credited', NULL::text, c.o_account_id, c.o_txn_id, c.o_replayed, c.o_repaid,
                            c.o_debt_added, false
            FROM ob_credit('payment', v_top.payment_id, NULL, v_top.owner, v_top.currency, v_top.label,
                           coalesce(v_top.credit, v_top.amount), ob_micros(v_top.credit_expires_at), p_config) c;
        RETURN;
    END IF;

    -- Pending, or expired (not read any more, but still settled by a webhook or an operator).
    IF p_status = 'canceled' THEN
        UPDATE ob_top_up SET state = 'canceled', last_read_at = clock_timestamp()
            WHERE payment_id = v_top.payment_id;
        RETURN QUERY SELECT 'canceled', NULL::text, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint, false;
        RETURN;
    END IF;
    v_field := CASE
        WHEN p_owner IS DISTINCT FROM v_top.owner THEN 'owner'
        WHEN p_label IS DISTINCT FROM v_top.label THEN 'label'
        WHEN p_currency IS DISTINCT FROM v_top.currency THEN 'currency'
        WHEN p_amount IS DISTINCT FROM v_top.amount THEN 'amount'
    END;
    IF v_field IS NOT NULL THEN
        UPDATE ob_top_up SET state = 'mismatched', mismatch_field = v_field, last_read_at = clock_timestamp()
            WHERE payment_id = v_top.payment_id;
        RETURN QUERY SELECT 'mismatch', v_field, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint, true;
        RETURN;
    END IF;
    IF p_status = 'pending' THEN
        IF v_top.state = 'pending' THEN
            UPDATE ob_top_up SET last_read_at = clock_timestamp() WHERE payment_id = v_top.payment_id;
        END IF;
        RETURN QUERY SELECT 'pending', NULL::text, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint, false;
        RETURN;
    END IF;
    -- Succeeded and agreeing: book the recorded terms.
    RETURN QUERY SELECT 'credited', NULL::text, c.o_account_id, c.o_txn_id, c.o_replayed, c.o_repaid,
                        c.o_debt_added, false
        FROM ob_credit('payment', v_top.payment_id, NULL, v_top.owner, v_top.currency, v_top.label,
                       coalesce(v_top.credit, v_top.amount), ob_micros(v_top.credit_expires_at), p_config) c;
    UPDATE ob_top_up SET state = 'credited', last_read_at = clock_timestamp() WHERE payment_id = v_top.payment_id;
END
$$;

CREATE OR REPLACE FUNCTION ob_resolve_top_up(p_payment_id text, p_outcome text, p_by text, p_config jsonb)
 RETURNS TABLE(o_outcome text, o_field text, o_account_id text, o_txn_id uuid, o_replayed boolean, o_repaid bigint, o_debt_added bigint)
 LANGUAGE plpgsql AS $$
DECLARE
    v_top ob_top_up%ROWTYPE;
BEGIN
    IF p_outcome IS NULL OR p_outcome NOT IN ('credit_recorded', 'dismiss') OR p_by IS NULL
       OR NOT ob_is_id(p_by, 255) THEN
        RAISE EXCEPTION 'ob_resolve_top_up: an outcome or an operator that is not one' USING ERRCODE = 'OB900';
    END IF;
    SELECT t.* INTO v_top FROM ob_top_up t WHERE t.payment_id = p_payment_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'no such payment' USING ERRCODE = 'OB007';
    END IF;

    IF v_top.state IN ('resolved_credited', 'resolved_dismissed') THEN
        IF (v_top.state = 'resolved_credited') <> (p_outcome = 'credit_recorded') THEN
            RAISE EXCEPTION 'the top-up was resolved the other way' USING ERRCODE = 'OB013';
        END IF;
        IF v_top.state = 'resolved_credited' THEN
            RETURN QUERY SELECT 'credit_recorded', v_top.mismatch_field, c.o_account_id, c.o_txn_id, c.o_replayed,
                                c.o_repaid, c.o_debt_added
                FROM ob_credit('payment', v_top.payment_id, NULL, v_top.owner, v_top.currency, v_top.label,
                               coalesce(v_top.credit, v_top.amount), ob_micros(v_top.credit_expires_at), p_config) c;
        ELSE
            RETURN QUERY SELECT 'dismiss', v_top.mismatch_field, NULL::text, NULL::uuid, true, 0::bigint,
                                0::bigint;
        END IF;
        RETURN;
    END IF;
    IF v_top.state <> 'mismatched' THEN
        RAISE EXCEPTION 'the top-up is not mismatched' USING ERRCODE = 'OB012';
    END IF;

    IF p_outcome = 'dismiss' THEN
        UPDATE ob_top_up SET state = 'resolved_dismissed', resolved_at = clock_timestamp(), resolved_by = p_by
            WHERE payment_id = v_top.payment_id;
        RETURN QUERY SELECT 'dismiss', v_top.mismatch_field, NULL::text, NULL::uuid, false, 0::bigint, 0::bigint;
        RETURN;
    END IF;
    IF v_top.idem_key IS NULL THEN
        RAISE EXCEPTION 'no top-up was recorded for the payment: only a dismissal' USING ERRCODE = 'OB014';
    END IF;
    RETURN QUERY SELECT 'credit_recorded', v_top.mismatch_field, c.o_account_id, c.o_txn_id, c.o_replayed,
                        c.o_repaid, c.o_debt_added
        FROM ob_credit('payment', v_top.payment_id, NULL, v_top.owner, v_top.currency, v_top.label,
                       coalesce(v_top.credit, v_top.amount), ob_micros(v_top.credit_expires_at), p_config) c;
    UPDATE ob_top_up SET state = 'resolved_credited', resolved_at = clock_timestamp(), resolved_by = p_by
        WHERE payment_id = v_top.payment_id;
END
$$;

-- `ob_reverse`, replaced with the same signature: a purchase's reversal is a share of its credit.
CREATE OR REPLACE FUNCTION ob_reverse(p_kind text, p_reversal_id text, p_payment_id text, p_amount bigint)
    RETURNS TABLE (o_account_id text, o_txn_id uuid, o_replayed boolean, o_repaid bigint, o_debt_added bigint)
    LANGUAGE plpgsql AS $$
DECLARE
    v_account        ob_account%ROWTYPE;
    v_txn            uuid := uuidv7();
    v_inserted       boolean;
    v_stored_payment text;
    v_stored_amount  bigint;
    v_stored_txn     uuid;
    v_lot            uuid;
    v_lot_remaining  bigint;
    v_taken          bigint;
    v_amount         bigint;
BEGIN
    IF p_kind IS NULL OR p_kind NOT IN ('refund', 'chargeback') OR p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'a reversal takes back a positive amount' USING ERRCODE = 'OB009';
    END IF;
    SELECT a.* INTO v_account
    FROM ob_credit c JOIN ob_account a ON a.account_id = c.account_id
    WHERE c.source = 'payment' AND c.credit_id = p_payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'no such payment' USING ERRCODE = 'OB007';
    END IF;
    -- What the reversal takes back: the money that moved, or for a purchase the same share of its credit, rounded down and
    -- never nothing. The cap below is on the credit.
    SELECT greatest(1, trunc(p_amount::numeric * t.credit / t.amount))::bigint INTO v_amount
    FROM ob_top_up t WHERE t.payment_id = p_payment_id AND t.credit IS NOT NULL;
    v_amount := coalesce(v_amount, p_amount);
    PERFORM 1 FROM ob_balance b WHERE b.owner = v_account.owner AND b.currency = v_account.currency FOR UPDATE;

    INSERT INTO ob_reversal AS r (kind, reversal_id, payment_id, amount, txn_id)
        VALUES (p_kind, p_reversal_id, p_payment_id, v_amount, v_txn)
        ON CONFLICT (kind, reversal_id) DO SELECT
        RETURNING old.reversal_id IS NULL, new.payment_id, new.amount, new.txn_id
        INTO v_inserted, v_stored_payment, v_stored_amount, v_stored_txn;
    IF NOT v_inserted THEN
        IF v_stored_payment = p_payment_id AND v_stored_amount = v_amount THEN
            RETURN QUERY SELECT v_account.account_id, v_stored_txn, true, 0::bigint, 0::bigint;
            RETURN;
        END IF;
        RAISE EXCEPTION 'the reversal id was already booked with other terms' USING ERRCODE = 'OB001';
    END IF;

    INSERT INTO ob_txn (txn_id, kind, currency) VALUES (v_txn, 'reversal', v_account.currency);
    SELECT l.lot_id, l.remaining INTO v_lot, v_lot_remaining
    FROM ob_lot l WHERE l.source = 'payment' AND l.credit_id = p_payment_id;
    v_taken := least(v_amount, v_lot_remaining);
    IF v_taken > 0 THEN
        UPDATE ob_lot l SET remaining = l.remaining - v_taken WHERE l.lot_id = v_lot;
        INSERT INTO ob_entry (txn_id, currency, book, owner, account_id, lot_id, amount)
            VALUES (v_txn, v_account.currency, 'lot', v_account.owner, v_account.account_id, v_lot, -v_taken);
    END IF;
    -- What was already spent is debt: the balance may go below zero.
    PERFORM ob_add_debt(v_txn, v_account.owner, v_account.currency, v_amount - v_taken);
    INSERT INTO ob_entry (txn_id, currency, book, owner, account_id, lot_id, amount)
        VALUES (v_txn, v_account.currency, 'payment', NULL, NULL, NULL, v_amount);
    RETURN QUERY SELECT v_account.account_id, v_txn, false, 0::bigint, v_amount - v_taken;
END
$$;
