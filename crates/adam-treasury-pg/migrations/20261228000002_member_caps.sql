-- A cap for every member of an owner, and what each member spent (ADR 0001, amended 2026-12-28).
--
-- `ob_member_cap` holds one member's cap, so a member nobody set one for had none until somebody did. An owner whose members come
-- and go can now give a default: it holds for each member with no cap of their own, from their first call on.

CREATE TABLE ob_default_member_cap (
    owner    text NOT NULL,
    currency smallint NOT NULL,
    cap      bigint NOT NULL,
    PRIMARY KEY (owner, currency),
    CONSTRAINT ob_default_member_cap_owner CHECK (ob_is_id(owner, 255)),
    CONSTRAINT ob_default_member_cap_currency CHECK (currency > 0),
    CONSTRAINT ob_default_member_cap_cap CHECK (cap >= 0)
);

-- Sets the default, or with no cap removes it. `plpgsql`: it raises OB003 and OB009, as `ob_set_member_cap` does.
CREATE FUNCTION ob_set_default_member_cap(p_owner text, p_currency smallint, p_cap bigint, p_config jsonb) RETURNS void
    LANGUAGE plpgsql AS $$
BEGIN
    IF ob_currency_code(p_config, p_currency) IS NULL THEN
        RAISE EXCEPTION 'a currency the operator has not named' USING ERRCODE = 'OB003';
    END IF;
    IF p_cap < 0 THEN
        RAISE EXCEPTION 'a cap cannot be negative' USING ERRCODE = 'OB009';
    END IF;
    IF p_cap IS NULL THEN
        DELETE FROM ob_default_member_cap d WHERE d.owner = p_owner AND d.currency = p_currency;
    ELSE
        INSERT INTO ob_default_member_cap (owner, currency, cap) VALUES (p_owner, p_currency, p_cap)
            ON CONFLICT (owner, currency) DO UPDATE SET cap = excluded.cap;
    END IF;
END
$$;

-- What each member spent for an owner in a UTC month, most first: the numbers `ob_allowed` holds against their caps. Plain SQL.
CREATE FUNCTION ob_member_usage(p_owner text, p_currency smallint, p_year integer, p_month integer)
    RETURNS TABLE (o_member text, o_amount bigint)
    LANGUAGE sql STABLE
BEGIN ATOMIC
    SELECT o.member, ob_clamp(sum(o.amount))
    FROM ob_event_outcome o
    WHERE o.state = 'applied' AND o.owner = p_owner AND o.currency = p_currency
      AND o.occurred_at >= make_date(p_year, p_month, 1)::timestamp AT TIME ZONE 'UTC'
      AND o.occurred_at < (make_date(p_year, p_month, 1) + interval '1 month') AT TIME ZONE 'UTC'
    GROUP BY o.member
    ORDER BY sum(o.amount) DESC, o.member;
END;

-- `ob_config_gaps`, again: a default's currency is one in use.
CREATE OR REPLACE FUNCTION ob_config_gaps(p_config jsonb) RETURNS TABLE (o_kind text, o_number integer)
    LANGUAGE sql STABLE
BEGIN ATOMIC
    SELECT 'currency', n.number::integer
    FROM (SELECT a.currency AS number FROM ob_account a
          UNION SELECT b.currency FROM ob_balance b
          UNION SELECT m.currency FROM ob_member_cap m
          UNION SELECT d.currency FROM ob_default_member_cap d
          UNION SELECT t.currency FROM ob_top_up t
          UNION SELECT e.currency FROM ob_usage_event e WHERE e.state = 'received') n
    WHERE ob_currency_code(p_config, n.number) IS NULL
    UNION ALL
    SELECT 'label', n.number::integer
    FROM (SELECT a.label AS number FROM ob_account a
          UNION SELECT t.label FROM ob_top_up t) n
    WHERE NOT ob_label_listed(p_config, n.number)
    ORDER BY 1, 2;
END;

-- `ob_allowed` (migration `…20261210000001`), again: a member with no cap of their own has the owner's default. Nothing else changes.
CREATE OR REPLACE FUNCTION ob_allowed(p_owner text, p_currency smallint, p_member text, p_at_micros bigint, p_debt_limit ob_comparison, p_balance ob_comparison, p_member_cap ob_comparison)
 RETURNS TABLE(o_refused text, o_balance bigint, o_available bigint, o_debt bigint, o_debt_limit bigint, o_past_limit boolean, o_member_spent bigint, o_member_cap bigint, o_member_remaining bigint)
 LANGUAGE sql STABLE
BEGIN ATOMIC
 WITH x AS MATERIALIZED (
    SELECT ob_allowed.p_debt_limit AS debt_mode, ob_allowed.p_balance AS balance_mode, ob_allowed.p_member_cap AS cap_mode,
             COALESCE(( SELECT sum(l.remaining) AS sum
                    FROM (ob_lot l
                      JOIN ob_account a ON ((a.account_id = l.account_id)))
                   WHERE ((a.owner = ob_allowed.p_owner) AND (a.currency = ob_allowed.p_currency) AND (l.remaining > 0) AND ((l.not_before IS NULL) OR (l.not_before <= ob_ts(ob_allowed.p_at_micros))) AND ((l.expires_at IS NULL) OR (l.expires_at > ob_ts(ob_allowed.p_at_micros))))), (0)::numeric) AS available,
             COALESCE(( SELECT b.debt
                    FROM ob_balance b
                   WHERE ((b.owner = ob_allowed.p_owner) AND (b.currency = ob_allowed.p_currency))), (0)::bigint) AS debt,
             ( SELECT b.debt_limit
                    FROM ob_balance b
                   WHERE ((b.owner = ob_allowed.p_owner) AND (b.currency = ob_allowed.p_currency))) AS debt_limit,
             COALESCE(( SELECT m.cap
                    FROM ob_member_cap m
                   WHERE ((m.owner = ob_allowed.p_owner) AND (m.currency = ob_allowed.p_currency) AND (m.member = ob_allowed.p_member))),
                      ( SELECT d.cap
                    FROM ob_default_member_cap d
                   WHERE ((d.owner = ob_allowed.p_owner) AND (d.currency = ob_allowed.p_currency)))) AS cap,
             COALESCE(( SELECT sum(o.amount) AS sum
                    FROM ob_event_outcome o
                   WHERE ((o.state = 'applied'::text) AND (o.owner = ob_allowed.p_owner) AND (o.currency = ob_allowed.p_currency) AND (o.member = ob_allowed.p_member) AND (o.occurred_at >= date_trunc('month'::text, ob_ts(ob_allowed.p_at_micros), 'UTC'::text)) AND (o.occurred_at < (date_trunc('month'::text, ob_ts(ob_allowed.p_at_micros), 'UTC'::text) + '1 mon'::interval)))), (0)::numeric) AS spent
 )
 SELECT
         CASE
             WHEN ob_reached(x.debt_mode, (x.debt)::numeric, (x.debt_limit)::numeric) THEN 'debt_limit'::text
             WHEN ob_reached(x.balance_mode, (x.debt)::numeric, x.available) THEN 'balance'::text
             WHEN ob_reached(x.cap_mode, x.spent, (x.cap)::numeric) THEN 'member_cap'::text
             ELSE NULL::text
         END AS "case",
     ob_clamp((x.available - (x.debt)::numeric)) AS ob_clamp,
     ob_clamp(x.available) AS ob_clamp,
     x.debt,
     x.debt_limit,
     (EXISTS ( SELECT 1
            FROM ob_past_debt_limit p
           WHERE ((p.owner = ob_allowed.p_owner) AND (p.currency = ob_allowed.p_currency)))) AS "exists",
     ob_clamp(x.spent) AS ob_clamp,
     x.cap,
     ob_clamp(((x.cap)::numeric - x.spent)) AS ob_clamp
    FROM x;
END;

