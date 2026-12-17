CREATE TABLE IF NOT EXISTS penpal_credit_wallet (
    principal TEXT PRIMARY KEY,
    balance INTEGER NOT NULL DEFAULT 0 CHECK (balance >= 0)
);

CREATE TABLE IF NOT EXISTS penpal_credit_purchases (
    transaction_id TEXT PRIMARY KEY,
    principal TEXT NOT NULL,
    product_id TEXT NOT NULL,
    credits INTEGER NOT NULL CHECK (credits > 0),
    purchased_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS penpal_credit_purchases_principal
    ON penpal_credit_purchases (principal, purchased_at_ms);

CREATE TRIGGER IF NOT EXISTS penpal_credit_purchase_grant
AFTER INSERT ON penpal_credit_purchases
BEGIN
    INSERT INTO penpal_credit_wallet (principal, balance)
    VALUES (NEW.principal, NEW.credits)
    ON CONFLICT (principal) DO UPDATE
    SET balance = penpal_credit_wallet.balance + excluded.balance;
END;
