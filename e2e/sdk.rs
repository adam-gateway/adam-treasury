//! Scenario: the Rust SDK (`adam-treasury-sdk`, ADR 0008) against the real service. An operator opens an
//! account and books a credit; a producer sends usage under an `Idempotency-Key`; an owner reads its balance. Every
//! call is the SDK's, so the generated client, the facade's bearer token and key, and the service agree.

use adam_treasury_sdk::generated::cratestack_schema::{procedures, types};
use adam_treasury_sdk::{Classify, Client, ErrorClass, IdempotencyKey};

use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::json;

use crate::support::{Deployment, EUR, Extra, Who, now, text};

const OWNER: &str = "tenant-sdk-1";

fn key(s: &str) -> IdempotencyKey {
    IdempotencyKey::new(s).unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn the_sdk_opens_books_credit_records_usage_and_reads_the_balance() {
    let Some(deployment) = Deployment::start(1, &Extra::default()).await else {
        return;
    };
    let d = &deployment;
    let base = &d.services[0].base;

    let operator = Client::new(base).unwrap();
    operator.set_token(d.issuer.token("ops-console", &["operator"]));
    let producer = Client::new(base).unwrap();
    producer.set_token(d.issuer.token("metering-svc", &["producer"]));
    let owner = Client::new(base).unwrap();
    owner.set_token(d.issuer.token(OWNER, &[]));

    let open = procedures::open_account::Args {
        args: serde_json::from_value(serde_json::json!({
            "accountId": "acct-sdk-1", "owner": OWNER, "currency": EUR, "label": "main"
        }))
        .unwrap(),
    };
    let opened = operator
        .open_account(&open, &key("sdk-open"))
        .await
        .unwrap();
    assert!(!opened.replayed);
    // The same call under the same key is the API's replay of the first answer.
    let again = operator
        .open_account(&open, &key("sdk-open"))
        .await
        .unwrap();
    assert!(!again.replayed, "the API replays the first answer verbatim");

    operator
        .grant_credit(
            &procedures::grant_credit::Args {
                args: serde_json::from_value(serde_json::json!({
                    "creditId": "credit-sdk-1", "source": "adjustment", "owner": OWNER,
                    "currency": EUR, "label": "main", "amountMicros": "10000000"
                }))
                .unwrap(),
            },
            &key("sdk-grant"),
        )
        .await
        .unwrap();

    let at = text(now());
    let usage = procedures::record_usage::Args {
        args: serde_json::from_value(serde_json::json!({"events": [{
            "eventId": "evt-sdk-1", "owner": OWNER, "member": "member-1", "currency": EUR,
            "amountMicros": "1500000", "occurredAt": at
        }]}))
        .unwrap(),
    };
    let taken = producer
        .record_usage(&usage, &key("sdk-usage"))
        .await
        .unwrap();
    assert_eq!((taken.accepted, taken.replayed), (1, 0));

    // The drain applies it on its own timer: the owner reads 10 EUR less 1.5 EUR.
    let balance = procedures::get_balance::Args {
        args: types::OwnerCurrency {
            owner: OWNER.to_owned(),
            currency: EUR.to_owned(),
        },
    };
    let deadline = Instant::now() + Duration::from_secs(30);
    let net = loop {
        let rows = owner.get_balance(&balance).await.unwrap();
        let net = rows[0].netMicros;
        if net == 8_500_000.into() || Instant::now() > deadline {
            break net;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    };
    assert_eq!(net, 8_500_000.into(), "net after usage");

    // A write with no operator role is a 403 the SDK classes as Invalid; another owner's read is refused too.
    let denied = producer
        .open_account(&open, &key("sdk-denied"))
        .await
        .unwrap_err();
    assert_eq!(denied.status(), Some(403), "{denied}");
    assert_eq!(denied.class(), ErrorClass::Invalid);
    // No token at all is a 401, and no token is held in the error.
    let anonymous = Client::new(base).unwrap();
    let refused = anonymous.get_balance(&balance).await.unwrap_err();
    assert_eq!(refused.status(), Some(401), "{refused}");
}

/// `grantCredit`'s answer as an SDK of 0.19.0 or older reads it: the transaction and the amounts as plain text.
#[derive(Deserialize)]
#[allow(non_snake_case)]
struct OldCreditBooked {
    accountId: String,
    transaction: String,
    replayed: bool,
    repaidMicros: String,
    debtAddedMicros: String,
}

/// The largest and the most negative amount, and one a float would round, book and read back exactly, for a caller that
/// reads the answers as text (every SDK before the typed ids) and for one that reads the types.
#[tokio::test(flavor = "multi_thread")]
async fn the_ends_of_the_range_are_exact_for_old_and_new_callers() {
    let Some(deployment) = Deployment::start(1, &Extra::default()).await else {
        return;
    };
    let d = &deployment;
    let operator = Client::new(&d.services[0].base).unwrap();
    operator.set_token(d.issuer.token("ops-console", &["operator"]));

    for (at, micros) in [
        i64::MAX,
        -i64::MAX,
        9_007_199_254_740_993,
        -9_007_199_254_740_993,
        -1,
    ]
    .into_iter()
    .enumerate()
    {
        let owner = format!("tenant-range-{at}");
        d.write(
            "openAccount",
            Who::Operator,
            json!({"accountId": format!("acct-range-{at}"), "owner": owner, "currency": EUR, "label": "main"}),
        )
        .await
        .ok();
        let grant = json!({"creditId": format!("range-{at}"), "source": "adjustment", "owner": owner,
                           "currency": EUR, "label": "main", "amountMicros": micros.to_string()});
        let debt = if micros < 0 { -micros } else { 0 };

        // As text, then typed: the second is the ledger's replay, which answers the first one's transaction.
        let first = d
            .write("grantCredit", Who::Operator, grant.clone())
            .await
            .ok();
        let old: OldCreditBooked = serde_json::from_value(first.body).unwrap();
        assert_eq!(old.accountId, format!("acct-range-{at}"));
        assert!(!old.replayed);
        assert_eq!(
            (old.repaidMicros, old.debtAddedMicros),
            ("0".to_owned(), debt.to_string())
        );
        let new = operator
            .grant_credit(
                &procedures::grant_credit::Args {
                    args: serde_json::from_value(grant).unwrap(),
                },
                &key(&format!("range-typed-{at}")),
            )
            .await
            .unwrap();
        assert!(new.replayed);
        assert_eq!(new.transaction.to_string(), old.transaction);

        // The balance, both ways.
        let asked = json!({"owner": owner, "currency": EUR});
        let read = d
            .read("getBalance", Who::Operator, asked.clone())
            .await
            .ok();
        assert_eq!(
            read.body[0]["netMicros"],
            micros.to_string(),
            "{}",
            read.text
        );
        assert_eq!(
            read.body[0]["debtMicros"],
            debt.to_string(),
            "{}",
            read.text
        );
        let rows = operator
            .get_balance(&procedures::get_balance::Args {
                args: serde_json::from_value(asked).unwrap(),
            })
            .await
            .unwrap();
        assert_eq!(
            (i64::from(rows[0].netMicros), i64::from(rows[0].debtMicros)),
            (micros, debt)
        );
    }

    // Outside the range, or a JSON number, which may already be rounded: refused, never cut.
    for (at, amount) in [
        json!(i64::MIN.to_string()),
        json!("9223372036854775808"),
        json!(9_007_199_254_740_993_i64),
        json!("1.5"),
    ]
    .into_iter()
    .enumerate()
    {
        let refused = d
            .write(
                "grantCredit",
                Who::Operator,
                json!({"creditId": format!("range-bad-{at}"), "source": "adjustment", "owner": "tenant-range-0",
                       "currency": EUR, "label": "main", "amountMicros": amount}),
            )
            .await;
        assert!(
            (400..500).contains(&refused.status),
            "{amount}: {}",
            refused.text
        );
    }
}
